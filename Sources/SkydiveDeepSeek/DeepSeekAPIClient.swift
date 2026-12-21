import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Production asynchronous client for the official DeepSeek V4.1-Flash-1214 API:
/// - Chat Completions (multimodal vision, function calling, thinking mode, reasoning effort, SSE streaming)
/// - Speech Recognition (POST /v1/tools/asr — non-streaming full-utterance WAV upload)
/// - Text-to-Speech (POST /v1/tools/tts and streaming WebSocket wss://api.deepseek.com/v1/tools/tts)
///
/// API keys are provided lazily by a `@Sendable` closure (e.g. reading from iOS Keychain) and are
/// never logged or persisted by this client.
public actor DeepSeekAPIClient {
    public static let maxASRBytes = 8 * 1024 * 1024 // 8 MiB per DeepSeek ASR docs
    public static let maxTTSBilledCharacters = 10_000
    public static let maxTTSBodyBytes = 64 * 1024 // 64 KiB per DeepSeek TTS docs

    private var configuration: DeepSeekConfiguration
    private var activeSessionID: String
    private let apiKeyProvider: @Sendable () -> String?
    private let http: any DeepSeekHTTPTransport
    private let webSocket: any DeepSeekWebSocketTransport
    private let clock: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public private(set) var usageLedger = DeepSeekUsageLedger()

    public init(
        configuration: DeepSeekConfiguration = DeepSeekConfiguration(),
        apiKeyProvider: @escaping @Sendable () -> String?,
        http: any DeepSeekHTTPTransport = URLSessionDeepSeekTransport(),
        webSocket: any DeepSeekWebSocketTransport = URLSessionDeepSeekWebSocketTransport(),
        clock: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .milliseconds(max(1, Int(seconds * 1000))))
        }
    ) {
        self.configuration = configuration
        self.activeSessionID = configuration.sessionID
        self.apiKeyProvider = apiKeyProvider
        self.http = http
        self.webSocket = webSocket
        self.clock = clock
        self.sleep = sleep
    }

    public func updateConfiguration(_ next: DeepSeekConfiguration) {
        self.configuration = next
        self.activeSessionID = next.sessionID
    }

    public func currentConfiguration() -> DeepSeekConfiguration {
        configuration
    }

    public func currentSessionID() -> String {
        activeSessionID
    }

    public func rotateSessionID(_ newID: String = UUID().uuidString) {
        let trimmed = newID.trimmingCharacters(in: .whitespacesAndNewlines)
        activeSessionID = trimmed.isEmpty ? UUID().uuidString : trimmed
    }

    public func resetUsageLedger() {
        usageLedger = DeepSeekUsageLedger()
    }

    public func restoreUsageLedger(_ ledger: DeepSeekUsageLedger) {
        usageLedger = ledger
    }

    private func applyStandardHeaders(
        to request: inout URLRequest,
        apiKey: String,
        contentType: String? = "application/json",
        accept: String = "application/json",
        includeSession: Bool = true
    ) {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        request.setValue(accept, forHTTPHeaderField: "Accept")
        // OpenCode Go docs require clients to identify with their own User-Agent rather than a generic SDK name.
        request.setValue("Skydive-iOS/1.0", forHTTPHeaderField: "User-Agent")
        if includeSession, configuration.provider.requiresSessionHeader {
            request.setValue(activeSessionID, forHTTPHeaderField: "x-opencode-session")
        }
    }

    // MARK: - Chat Completions (Non-Streaming)

    public func chatCompletion(_ requestPayload: DeepSeekChatRequest) async throws -> DeepSeekAssistantTurn {
        let key = try requireAPIKey()
        let body = try JSONEncoder().encode(requestPayload)
        var request = URLRequest(url: configuration.chatCompletionsURL, timeoutInterval: configuration.requestTimeout)
        request.httpMethod = "POST"
        request.httpBody = body
        applyStandardHeaders(to: &request, apiKey: key, contentType: "application/json", accept: "application/json")

        let started = clock()
        let response = try await executeWithRetry {
            try await self.http.send(request)
        }
        let latencyMs = max(0, Int(clock().timeIntervalSince(started) * 1000))

        // DeepSeek / OpenCode Go may send leading keep-alive blank lines before the JSON body.
        let trimmedData = Self.stripLeadingWhitespace(response.data)
        let decoded: DeepSeekChatResponse
        do {
            decoded = try JSONDecoder().decode(DeepSeekChatResponse.self, from: trimmedData)
        } catch {
            usageLedger.recordFailure()
            throw DeepSeekError.invalidResponse("Could not decode chat completion JSON")
        }

        guard let choice = decoded.choices.first else {
            usageLedger.recordFailure()
            throw DeepSeekError.invalidResponse("Chat completion returned no choices")
        }

        if let usage = decoded.usage {
            usageLedger.recordChatUsage(
                promptTokens: usage.promptTokens,
                completionTokens: usage.completionTokens,
                cacheHitTokens: usage.effectiveCacheHitTokens,
                cacheMissTokens: usage.promptCacheMissTokens ?? 0,
                reasoningTokens: usage.effectiveReasoningTokens,
                latencyMs: latencyMs,
                at: clock()
            )
        }

        return DeepSeekAssistantTurn(
            id: decoded.id,
            model: decoded.model,
            content: choice.message.content ?? "",
            reasoningContent: choice.message.reasoningContent,
            toolCalls: choice.message.toolCalls ?? [],
            finishReason: choice.finishReason,
            usage: decoded.usage,
            latencyMs: latencyMs
        )
    }

    // MARK: - Chat Completions (SSE Streaming)

    public func streamChatCompletion(
        _ requestPayload: DeepSeekChatRequest,
        onEvent: @escaping @Sendable (DeepSeekStreamEvent) async -> Void
    ) async throws -> DeepSeekAssistantTurn {
        let key = try requireAPIKey()
        let streamingPayload = DeepSeekChatRequest(
            model: requestPayload.model,
            messages: requestPayload.messages,
            tools: requestPayload.tools,
            toolChoice: requestPayload.toolChoice,
            effort: requestPayload.thinking.type == "disabled"
                ? .none
                : (requestPayload.reasoningEffort.flatMap(DeepSeekReasoningEffort.init(rawValue:)) ?? .high),
            stream: true,
            maxTokens: requestPayload.maxTokens,
            topP: requestPayload.topP,
            userID: requestPayload.userID
        )
        let body = try JSONEncoder().encode(streamingPayload)
        var request = URLRequest(url: configuration.chatCompletionsURL, timeoutInterval: configuration.requestTimeout)
        request.httpMethod = "POST"
        request.httpBody = body
        applyStandardHeaders(to: &request, apiKey: key, contentType: "application/json", accept: "text/event-stream")

        let started = clock()
        let streamResponse = try await executeStreamWithRetry {
            try await self.http.stream(request)
        }

        var accumulator = DeepSeekSSEAccumulator()
        var pendingBuffer = Data()

        do {
            for try await chunk in streamResponse.chunks {
                try Task.checkCancellation()
                pendingBuffer.append(chunk)
                while let newlineIndex = pendingBuffer.firstIndex(of: 0x0A) {
                    let lineData = pendingBuffer[..<newlineIndex]
                    pendingBuffer.removeSubrange(...newlineIndex)
                    let line = String(decoding: lineData, as: UTF8.self)
                    let events = try accumulator.consume(line: line)
                    for event in events {
                        await onEvent(event)
                    }
                }
            }
            if !pendingBuffer.isEmpty {
                let tail = String(decoding: pendingBuffer, as: UTF8.self)
                for event in try accumulator.consume(line: tail) {
                    await onEvent(event)
                }
            }
        } catch is CancellationError {
            throw DeepSeekError.cancelled
        } catch let err as DeepSeekError {
            usageLedger.recordFailure()
            throw err
        } catch {
            usageLedger.recordFailure()
            throw DeepSeekError.networkFailure(error.localizedDescription)
        }

        let latencyMs = max(0, Int(clock().timeIntervalSince(started) * 1000))
        let turn = accumulator.finalize(latencyMs: latencyMs)
        if let usage = turn.usage {
            usageLedger.recordChatUsage(
                promptTokens: usage.promptTokens,
                completionTokens: usage.completionTokens,
                cacheHitTokens: usage.effectiveCacheHitTokens,
                cacheMissTokens: usage.promptCacheMissTokens ?? 0,
                reasoningTokens: usage.effectiveReasoningTokens,
                latencyMs: latencyMs,
                at: clock()
            )
        }
        return turn
    }

    // MARK: - Connection Test & OpenCode Go Quota

    public func testConnection() async throws -> DeepSeekConnectionTestResult {
        let request = DeepSeekChatRequest(
            model: configuration.model,
            messages: [
                .system("Reply with OK."),
                .user("Ping")
            ],
            effort: .none,
            stream: false,
            maxTokens: 32,
            userID: configuration.userID
        )
        let turn = try await chatCompletion(request)
        let trimmed = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return DeepSeekConnectionTestResult(
            model: turn.model ?? configuration.model,
            latencyMs: turn.latencyMs,
            responsePreview: trimmed.isEmpty ? "OK" : trimmed
        )
    }

    /// Fetches rolling (5h), weekly, and monthly OpenCode Go quota percentages from
    /// `GET https://opencode.ai/inference/go/v1/usage` without consuming inference quota.
    public func fetchOpenCodeGoUsage() async throws -> OpenCodeGoUsageSnapshot {
        guard let url = configuration.openCodeGoUsageURL else {
            throw DeepSeekError.invalidRequest("OpenCode Go usage endpoint is only available when OpenCode Go is selected.")
        }
        let key = try requireAPIKey()
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        applyStandardHeaders(to: &request, apiKey: key, contentType: nil, accept: "application/json", includeSession: false)

        let response = try await executeWithRetry {
            try await self.http.send(request)
        }
        do {
            return try JSONDecoder().decode(OpenCodeGoUsageSnapshot.self, from: Self.stripLeadingWhitespace(response.data))
        } catch {
            throw DeepSeekError.invalidResponse("Could not decode OpenCode Go usage response")
        }
    }

    // MARK: - Speech Recognition (POST /v1/tools/asr — Direct DeepSeek API only)

    /// Transcribes a complete 16-bit PCM WAV or Ogg Opus buffer via `POST /v1/tools/asr`.
    /// Note: Per official DeepSeek ASR documentation, streaming recognition is not supported;
    /// callers must segment utterances locally via VAD/EOS first.
    public func transcribeAudio(wavData: Data, filename: String = "speech.wav") async throws -> DeepSeekASRResponse {
        guard configuration.provider.supportsDeepSeekNativeSpeech else {
            throw DeepSeekError.speechValidationFailed(
                "DeepSeek Speech (/v1/tools/asr) requires Direct DeepSeek API. Use Apple On-Device Speech with OpenCode Go."
            )
        }
        let key = try requireAPIKey()
        guard !wavData.isEmpty else {
            throw DeepSeekError.speechValidationFailed("Audio buffer is empty.")
        }
        guard wavData.count <= Self.maxASRBytes else {
            throw DeepSeekError.payloadTooLarge
        }
        guard WAVEncoder.isSupportedAudioPayload(wavData) else {
            throw DeepSeekError.speechValidationFailed("Audio must be 16-bit PCM WAV or Ogg Opus.")
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        let multipart = Self.buildMultipartBody(
            boundary: boundary,
            fieldName: "file",
            filename: filename,
            contentType: filename.lowercased().hasSuffix(".ogg") ? "audio/ogg" : "audio/wav",
            fileData: wavData
        )

        var request = URLRequest(url: configuration.asrURL, timeoutInterval: configuration.speechTimeout)
        request.httpMethod = "POST"
        request.httpBody = multipart
        applyStandardHeaders(
            to: &request,
            apiKey: key,
            contentType: "multipart/form-data; boundary=\(boundary)",
            accept: "application/json",
            includeSession: false
        )

        let response = try await executeWithRetry {
            try await self.http.send(request)
        }

        let decoded: DeepSeekASRResponse
        do {
            decoded = try JSONDecoder().decode(DeepSeekASRResponse.self, from: Self.stripLeadingWhitespace(response.data))
        } catch {
            usageLedger.recordFailure()
            throw DeepSeekError.invalidResponse("Could not decode DeepSeek ASR response")
        }
        usageLedger.recordASR(durationMs: decoded.durationMs)
        return decoded
    }

    // MARK: - Text-to-Speech (HTTP POST /v1/tools/tts)

    /// Synthesizes full text to `wav` or raw 24 kHz 16-bit mono `pcm` via `POST /v1/tools/tts`.
    public func synthesizeSpeechHTTP(
        text: String,
        voice: DeepSeekVoice = .stella,
        format: DeepSeekTTSHTTPFormat = .pcm,
        filterMarkdown: Bool = true
    ) async throws -> Data {
        guard configuration.provider.supportsDeepSeekNativeSpeech else {
            throw DeepSeekError.speechValidationFailed(
                "DeepSeek TTS (/v1/tools/tts) requires Direct DeepSeek API. Use Apple On-Device Speech with OpenCode Go."
            )
        }
        let key = try requireAPIKey()
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw DeepSeekError.speechValidationFailed("TTS text cannot be empty.")
        }
        let billedChars = DeepSeekPricing.ttsBilledCharacterCount(for: cleaned)
        guard billedChars <= Self.maxTTSBilledCharacters else {
            throw DeepSeekError.speechValidationFailed("TTS text exceeds 10,000 billed characters.")
        }

        struct TTSBody: Encodable {
            let text: String
            let voice_id: String
            let format: String
            let filter_markdown: Bool
        }
        let body = try JSONEncoder().encode(TTSBody(
            text: cleaned,
            voice_id: voice.rawValue,
            format: format.rawValue,
            filter_markdown: filterMarkdown
        ))
        guard body.count <= Self.maxTTSBodyBytes else {
            throw DeepSeekError.payloadTooLarge
        }

        var request = URLRequest(url: configuration.ttsHTTPURL, timeoutInterval: configuration.speechTimeout)
        request.httpMethod = "POST"
        request.httpBody = body
        applyStandardHeaders(to: &request, apiKey: key, contentType: "application/json", accept: "application/octet-stream", includeSession: false)

        let response = try await executeWithRetry {
            try await self.http.send(request)
        }
        guard !response.data.isEmpty else {
            throw DeepSeekError.invalidResponse("TTS returned empty audio payload")
        }
        usageLedger.recordTTS(text: cleaned)
        return response.data
    }

    // MARK: - Text-to-Speech (Streaming WebSocket wss://api.deepseek.com/v1/tools/tts)

    /// Streams text chunks over WebSocket to `wss://api.deepseek.com/v1/tools/tts` and delivers
    /// 24 kHz 16-bit signed mono PCM (or raw Opus) binary audio frames as they arrive.
    public func streamSpeechWebSocket(
        textChunks: AsyncStream<String>,
        voice: DeepSeekVoice = .stella,
        format: DeepSeekTTSStreamFormat = .pcm,
        filterMarkdown: Bool = true,
        onAudioChunk: @escaping @Sendable (Data) async -> Void
    ) async throws {
        guard configuration.provider.supportsDeepSeekNativeSpeech else {
            throw DeepSeekError.speechValidationFailed(
                "DeepSeek TTS (/v1/tools/tts) requires Direct DeepSeek API. Use Apple On-Device Speech with OpenCode Go."
            )
        }
        let key = try requireAPIKey()
        let url = try configuration.ttsWebSocketURL(voice: voice, format: format, filterMarkdown: filterMarkdown)
        let connection = try await webSocket.connect(url: url, headers: [
            "Authorization": "Bearer \(key)",
            "User-Agent": "Skydive-iOS/1.0"
        ])

        struct TextEvent: Encodable {
            let event: String
            let text: String
        }
        struct FinishTextEvent: Encodable {
            let event = "finish_text"
        }
        struct ServerFinishEvent: Decodable {
            let event: String?
            let code: String?
            let message: String?
        }

        var sentBilledChars = 0
        var sentUTF8Bytes = 0
        var sentText = ""

        let sender = Task {
            let encoder = JSONEncoder()
            for await chunk in textChunks {
                try Task.checkCancellation()
                guard !chunk.isEmpty else { continue }
                let chunkBilled = DeepSeekPricing.ttsBilledCharacterCount(for: chunk)
                let chunkBytes = chunk.utf8.count
                if sentBilledChars + chunkBilled > Self.maxTTSBilledCharacters || sentUTF8Bytes + chunkBytes > Self.maxTTSBodyBytes {
                    break
                }
                sentBilledChars += chunkBilled
                sentUTF8Bytes += chunkBytes
                sentText += chunk
                let json = String(decoding: try encoder.encode(TextEvent(event: "text", text: chunk)), as: UTF8.self)
                try await connection.send(.text(json))
            }
            let finishJSON = String(decoding: try encoder.encode(FinishTextEvent()), as: UTF8.self)
            try await connection.send(.text(finishJSON))
            return sentText
        }

        defer {
            sender.cancel()
        }

        do {
            var finishedCleanly = false
            while true {
                try Task.checkCancellation()
                let message = try await connection.receive()
                switch message {
                case .binary(let audioData):
                    if !audioData.isEmpty {
                        await onAudioChunk(audioData)
                    }
                case .text(let controlJSON):
                    if let data = controlJSON.data(using: .utf8),
                       let finish = try? JSONDecoder().decode(ServerFinishEvent.self, from: data),
                       finish.event == "finish" {
                        if finish.code == "success" {
                            finishedCleanly = true
                            break
                        } else {
                            throw DeepSeekError.ttsStreamError(
                                code: finish.code ?? "unknown",
                                message: finish.message ?? "TTS session failed"
                            )
                        }
                    }
                }
                if finishedCleanly { break }
            }
            let spoken = try await sender.value
            await connection.close()
            if !spoken.isEmpty {
                usageLedger.recordTTS(text: spoken)
            }
        } catch is CancellationError {
            sender.cancel()
            await connection.close()
            throw DeepSeekError.cancelled
        } catch let err as DeepSeekError {
            sender.cancel()
            await connection.close()
            usageLedger.recordFailure()
            throw err
        } catch {
            sender.cancel()
            await connection.close()
            usageLedger.recordFailure()
            throw DeepSeekError.networkFailure(error.localizedDescription)
        }
    }

    // MARK: - Helpers & Retry Logic

    private func requireAPIKey() throws -> String {
        guard let raw = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            throw DeepSeekError.missingAPIKey
        }
        return raw
    }

    private func executeWithRetry(
        _ operation: @escaping () async throws -> DeepSeekHTTPResponse
    ) async throws -> DeepSeekHTTPResponse {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                let response = try await operation()
                if (200...299).contains(response.statusCode) {
                    return response
                }
                let mapped = Self.mapHTTPError(
                    statusCode: response.statusCode,
                    headers: response.headers,
                    body: response.data
                )
                if mapped.isRetryable && attempt < configuration.maxRetries {
                    attempt += 1
                    try await sleep(retryDelay(for: mapped, attempt: attempt))
                    continue
                }
                usageLedger.recordFailure()
                throw mapped
            } catch is CancellationError {
                throw DeepSeekError.cancelled
            } catch let error as DeepSeekError {
                throw error
            } catch {
                let mapped = DeepSeekError.networkFailure(error.localizedDescription)
                if attempt < configuration.maxRetries {
                    attempt += 1
                    try await sleep(retryDelay(for: mapped, attempt: attempt))
                    continue
                }
                usageLedger.recordFailure()
                throw mapped
            }
        }
    }

    private func executeStreamWithRetry(
        _ operation: @escaping () async throws -> DeepSeekHTTPStreamResponse
    ) async throws -> DeepSeekHTTPStreamResponse {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                let response = try await operation()
                if (200...299).contains(response.statusCode) {
                    return response
                }
                var errorBody = Data()
                for try await chunk in response.chunks {
                    errorBody.append(chunk)
                    if errorBody.count > 16_384 { break }
                }
                let mapped = Self.mapHTTPError(
                    statusCode: response.statusCode,
                    headers: response.headers,
                    body: errorBody
                )
                if mapped.isRetryable && attempt < configuration.maxRetries {
                    attempt += 1
                    try await sleep(retryDelay(for: mapped, attempt: attempt))
                    continue
                }
                usageLedger.recordFailure()
                throw mapped
            } catch is CancellationError {
                throw DeepSeekError.cancelled
            } catch let error as DeepSeekError {
                throw error
            } catch {
                let mapped = DeepSeekError.networkFailure(error.localizedDescription)
                if attempt < configuration.maxRetries {
                    attempt += 1
                    try await sleep(retryDelay(for: mapped, attempt: attempt))
                    continue
                }
                usageLedger.recordFailure()
                throw mapped
            }
        }
    }

    private func retryDelay(for error: DeepSeekError, attempt: Int) -> TimeInterval {
        if case .rateLimited(let retryAfter?) = error, retryAfter > 0 {
            return min(15.0, retryAfter)
        }
        return min(8.0, pow(2.0, Double(attempt - 1)) * 0.6)
    }

    public static func mapHTTPError(statusCode: Int, headers: [String: String], body: Data) -> DeepSeekError {
        let extractedMessage = extractErrorMessage(from: body).map(redactSecrets)
        switch statusCode {
        case 400, 422:
            return .badRequest(statusCode: statusCode, message: extractedMessage ?? "Invalid request parameters")
        case 401:
            return .unauthorized
        case 402:
            return .insufficientBalance
        case 403:
            let base = extractedMessage ?? "Workspace or model access denied"
            let lower = base.lowercased()
            if lower.contains("region") || lower.contains("privacy") || lower.contains("global") || lower.contains("not enabled") || lower.contains("restricted") {
                return .forbidden("\(base). In OpenCode Console → Settings → Privacy, select Global under Regions to enable DeepSeek V4.1 Flash.")
            }
            return .forbidden(base)
        case 408:
            return .requestTimeout
        case 413:
            return .payloadTooLarge
        case 429:
            let retryAfter = headers.first { $0.key.lowercased() == "retry-after" }.flatMap { Double($0.value.trimmingCharacters(in: .whitespaces)) }
            return .rateLimited(retryAfterSeconds: retryAfter)
        case 500, 502, 503, 504:
            return .serverError(statusCode: statusCode, message: extractedMessage ?? "Temporary server error")
        default:
            return .serverError(statusCode: statusCode, message: extractedMessage ?? "Unexpected HTTP status \(statusCode)")
        }
    }

    private static func redactSecrets(_ text: String) -> String {
        var result = text
        for pattern in [#"oc_[A-Za-z0-9_\-]{6,}"#, #"sk-[A-Za-z0-9_\-]{6,}"#] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "[REDACTED]")
            }
        }
        return result
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        struct ErrorEnvelope: Decodable {
            struct Inner: Decodable {
                let message: String?
            }
            let error: Inner?
            let message: String?
        }
        let cleaned = stripLeadingWhitespace(data)
        if let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: cleaned) {
            return envelope.error?.message ?? envelope.message
        }
        let raw = String(decoding: cleaned, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : String(raw.prefix(240))
    }

    public static func stripLeadingWhitespace(_ data: Data) -> Data {
        guard let firstNonWhitespace = data.firstIndex(where: { byte in
            byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D
        }) else {
            return data
        }
        return data[firstNonWhitespace...]
    }

    public static func buildMultipartBody(
        boundary: String,
        fieldName: String,
        filename: String,
        contentType: String,
        fileData: Data
    ) -> Data {
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(filename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(contentType)\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }
}
