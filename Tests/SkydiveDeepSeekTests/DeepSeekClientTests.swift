import CellUse
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import SkydiveDeepSeek

// MARK: - Deterministic Mock Transports

actor MockHTTPTransport: DeepSeekHTTPTransport {
    typealias Handler = @Sendable (URLRequest) async throws -> DeepSeekHTTPResponse
    typealias StreamHandler = @Sendable (URLRequest) async throws -> DeepSeekHTTPStreamResponse

    var recordedRequests: [URLRequest] = []
    private var handlers: [Handler] = []
    private var streamHandlers: [StreamHandler] = []

    init(handlers: [Handler] = [], streamHandlers: [StreamHandler] = []) {
        self.handlers = handlers
        self.streamHandlers = streamHandlers
    }

    func enqueue(_ handler: @escaping Handler) {
        handlers.append(handler)
    }

    func enqueueStream(_ handler: @escaping StreamHandler) {
        streamHandlers.append(handler)
    }

    func send(_ request: URLRequest) async throws -> DeepSeekHTTPResponse {
        recordedRequests.append(request)
        guard !handlers.isEmpty else {
            throw DeepSeekError.networkFailure("No mock HTTP response queued")
        }
        let next = handlers.removeFirst()
        return try await next(request)
    }

    func stream(_ request: URLRequest) async throws -> DeepSeekHTTPStreamResponse {
        recordedRequests.append(request)
        guard !streamHandlers.isEmpty else {
            throw DeepSeekError.networkFailure("No mock stream response queued")
        }
        let next = streamHandlers.removeFirst()
        return try await next(request)
    }
}

actor MockWebSocketConnection: DeepSeekWebSocketConnection {
    var sentMessages: [DeepSeekWebSocketMessage] = []
    private var incoming: [DeepSeekWebSocketMessage]
    var closed = false

    init(incoming: [DeepSeekWebSocketMessage]) {
        self.incoming = incoming
    }

    func send(_ message: DeepSeekWebSocketMessage) async throws {
        sentMessages.append(message)
    }

    func receive() async throws -> DeepSeekWebSocketMessage {
        guard !incoming.isEmpty else {
            throw DeepSeekError.networkFailure("Mock WebSocket ended unexpectedly")
        }
        return incoming.removeFirst()
    }

    func close() async {
        closed = true
    }
}

actor MockWebSocketTransport: DeepSeekWebSocketTransport {
    var lastURL: URL?
    var lastHeaders: [String: String] = [:]
    let connection: MockWebSocketConnection

    init(connection: MockWebSocketConnection) {
        self.connection = connection
    }

    func connect(url: URL, headers: [String: String]) async throws -> any DeepSeekWebSocketConnection {
        lastURL = url
        lastHeaders = headers
        return connection
    }
}

// MARK: - API Schema, Streaming, Speech & Pricing Tests

@Test func deepSeekChatRequestEncodesOfficialThinkingAndVisionSchema() throws {
    let imageBytes = Data([0xFF, 0xD8, 0xFF, 0xE0])
    let history: [DeepSeekMessage] = [
        .system("System instructions"),
        .user(parts: [
            .text("Inspect this screenshot"),
            .inlineImage(data: imageBytes, mimeType: "image/jpeg", detail: .high)
        ]),
        .assistant(
            content: "",
            reasoningContent: "Looking at Calculator screen, 7 is at (0.2, 0.6).",
            toolCalls: [
                DeepSeekToolCall(id: "call_1", function: DeepSeekFunctionCall(name: "tap", arguments: "{\"x\":0.2,\"y\":0.6}"))
            ]
        ),
        .toolResult(toolCallID: "call_1", content: "{\"ok\":true}")
    ]

    let request = DeepSeekChatRequest(
        model: "deepseek-flash",
        messages: history,
        tools: PhoneToolSchema.allTools,
        toolChoice: "auto",
        effort: .high,
        stream: true,
        maxTokens: 2048,
        topP: 0.7 // Must clamp to 0.95 per DeepSeek V4.1-Flash thinking docs
    )
    let encoded = try JSONEncoder().encode(request)
    let json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])

    #expect(json["model"] as? String == "deepseek-flash")
    #expect((json["thinking"] as? [String: String])?["type"] == "enabled")
    #expect(json["reasoning_effort"] as? String == "high")
    #expect(json["stream"] as? Bool == true)
    #expect((json["stream_options"] as? [String: Bool])?["include_usage"] == true)
    #expect(json["top_p"] as? Double == 0.95)

    let messages = try #require(json["messages"] as? [[String: Any]])
    #expect(messages.count == 4)
    // Verify reasoning_content is preserved on prior assistant turn (prevents DeepSeek HTTP 400).
    #expect(messages[2]["reasoning_content"] as? String == "Looking at Calculator screen, 7 is at (0.2, 0.6).")
    let userContent = try #require(messages[1]["content"] as? [[String: Any]])
    #expect(userContent[1]["type"] as? String == "image_url")
    let imageObj = try #require(userContent[1]["image_url"] as? [String: Any])
    #expect((imageObj["url"] as? String)?.hasPrefix("data:image/jpeg;base64,") == true)
    #expect(imageObj["detail"] as? String == "high")

    // Verify non-thinking mode disables thinking and omits reasoning_effort & top_p.
    let fastRequest = DeepSeekChatRequest(messages: [.user("Hello")], effort: .none, topP: 0.98)
    let fastJSON = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(fastRequest)) as? [String: Any])
    #expect((fastJSON["thinking"] as? [String: String])?["type"] == "disabled")
    #expect(fastJSON["reasoning_effort"] == nil)
    #expect(fastJSON["top_p"] == nil)
}

@Test func sseAccumulatorHandlesKeepAliveCommentsReasoningAndChunkedToolCalls() throws {
    let lines = [
        "",
        ": keep-alive",
        "data: {\"id\":\"chatcmpl_1\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"Checking screen.\"}}]}",
        ": keep-alive",
        "data: {\"id\":\"chatcmpl_1\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\" Tapping 7.\"}}]}",
        "data: {\"id\":\"chatcmpl_1\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_abc\",\"type\":\"function\",\"function\":{\"name\":\"tap\",\"arguments\":\"{\\\"x\\\":0.2,\"}}]}}]}",
        "data: {\"id\":\"chatcmpl_1\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"y\\\":0.6}\"}}]},\"finish_reason\":\"tool_calls\"}]}",
        "data: {\"id\":\"chatcmpl_1\",\"model\":\"deepseek-flash\",\"choices\":[],\"usage\":{\"prompt_tokens\":1200,\"completion_tokens\":80,\"total_tokens\":1280,\"prompt_cache_hit_tokens\":800,\"prompt_cache_miss_tokens\":400,\"completion_tokens_details\":{\"reasoning_tokens\":50}}}",
        "data: [DONE]"
    ]

    var accumulator = DeepSeekSSEAccumulator()
    var eventCount = 0
    for line in lines {
        eventCount += try accumulator.consume(line: line).count
    }

    #expect(accumulator.completed)
    #expect(eventCount >= 6)
    let turn = accumulator.finalize(latencyMs: 320)
    #expect(turn.reasoningContent == "Checking screen. Tapping 7.")
    #expect(turn.toolCalls.count == 1)
    #expect(turn.toolCalls[0].id == "call_abc")
    #expect(turn.toolCalls[0].function.name == "tap")
    #expect(turn.toolCalls[0].function.arguments == "{\"x\":0.2,\"y\":0.6}")
    #expect(turn.usage?.promptCacheHitTokens == 800)
    #expect(turn.usage?.completionTokensDetails?.reasoningTokens == 50)
}

@Test func apiClientHandlesLeadingKeepAliveNewlinesAndRetriesTransient429And503() async throws {
    let transport = MockHTTPTransport(handlers: [
        { _ in DeepSeekHTTPResponse(statusCode: 429, headers: ["Retry-After": "0.01"], data: Data("{\"error\":{\"message\":\"rate limited\"}}".utf8)) },
        { _ in DeepSeekHTTPResponse(statusCode: 503, data: Data("{\"error\":{\"message\":\"overloaded\"}}".utf8)) },
        { req in
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer test-secret-key")
            #expect(req.url?.absoluteString == "https://api.deepseek.com/chat/completions")
            let body = "\n\n\n{\"id\":\"cmpl_ok\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"OK\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":2,\"total_tokens\":12,\"prompt_cache_hit_tokens\":0,\"prompt_cache_miss_tokens\":10}}"
            return DeepSeekHTTPResponse(statusCode: 200, data: Data(body.utf8))
        }
    ])

    let client = DeepSeekAPIClient(
        configuration: DeepSeekConfiguration(maxRetries: 2),
        apiKeyProvider: { "test-secret-key" },
        http: transport,
        sleep: { _ in }
    )

    let result = try await client.testConnection()
    #expect(result.model == "deepseek-flash")
    #expect(result.responsePreview == "OK")
    let count = await transport.recordedRequests.count
    #expect(count == 3)
    let usage = await client.usageLedger
    #expect(usage.promptTokens == 10 && usage.completionTokens == 2 && usage.requestCount == 1)
}

@Test func apiClientRejectsInvalidResponsesAndMapsAuthBalanceErrorsWithoutLeakingKey() async {
    let secret = "sk-super-secret-value-12345"
    let transport = MockHTTPTransport(handlers: [
        { _ in DeepSeekHTTPResponse(statusCode: 401, data: Data("{\"error\":{\"message\":\"invalid key\"}}".utf8)) },
        { _ in DeepSeekHTTPResponse(statusCode: 402, data: Data("{\"error\":{\"message\":\"no balance\"}}".utf8)) },
        { _ in DeepSeekHTTPResponse(statusCode: 200, data: Data("not-valid-json".utf8)) }
    ])
    let client = DeepSeekAPIClient(
        configuration: DeepSeekConfiguration(maxRetries: 0),
        apiKeyProvider: { secret },
        http: transport,
        sleep: { _ in }
    )

    do {
        _ = try await client.testConnection()
        Issue.record("Expected 401 unauthorized")
    } catch let error as DeepSeekError {
        #expect(error == .unauthorized)
        #expect(!(error.localizedDescription.contains(secret)))
    } catch {
        Issue.record("Unexpected error \(error)")
    }

    do {
        _ = try await client.testConnection()
        Issue.record("Expected 402 insufficient balance")
    } catch let error as DeepSeekError {
        #expect(error == .insufficientBalance)
    } catch {
        Issue.record("Unexpected error \(error)")
    }

    do {
        _ = try await client.testConnection()
        Issue.record("Expected invalidResponse")
    } catch let error as DeepSeekError {
        if case .invalidResponse = error {} else { Issue.record("Expected invalidResponse, got \(error)") }
    } catch {
        Issue.record("Unexpected error \(error)")
    }
}

@Test func deepSeekASRUploadeEncodesValidWAVAndParsesTranscript() async throws {
    let samples = [Int16](repeating: 1200, count: 16_000) // 1 second at 16 kHz
    let wav = WAVEncoder.encodeMono16BitPCM(samples: samples, sampleRate: 16_000)
    #expect(WAVEncoder.isSupportedAudioPayload(wav))
    #expect(wav.count == 44 + 32_000)

    let transport = MockHTTPTransport(handlers: [
        { req in
            #expect(req.url?.absoluteString == "https://api.deepseek.com/v1/tools/asr")
            #expect(req.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
            let body = try #require(req.httpBody)
            #expect(body.range(of: Data("name=\"file\"; filename=\"speech.wav\"".utf8)) != nil)
            return DeepSeekHTTPResponse(
                statusCode: 200,
                data: Data("{\"request_id\":\"asr_1\",\"text\":\"Open Spotify and go to Your Library\",\"duration_ms\":1400}".utf8)
            )
        }
    ])

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-test" }, http: transport, sleep: { _ in })
    let response = try await client.transcribeAudio(wavData: wav)
    #expect(response.text == "Open Spotify and go to Your Library")
    #expect(response.durationMs == 1400)
    let ledger = await client.usageLedger
    #expect(ledger.asrBilledSeconds == 2) // 1400ms rounds up to 2s per DeepSeek ASR billing rule
}

@Test func deepSeekTTSWebSocketStreamsPCMAndValidatesFinishFrame() async throws {
    let pcmChunk1 = Data([0x01, 0x02, 0x03, 0x04])
    let pcmChunk2 = Data([0x05, 0x06, 0x07, 0x08])
    let mockConn = MockWebSocketConnection(incoming: [
        .binary(pcmChunk1),
        .binary(pcmChunk2),
        .text("{\"event\":\"finish\",\"code\":\"success\",\"message\":\"ok\"}")
    ])
    let wsTransport = MockWebSocketTransport(connection: mockConn)
    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-test" }, webSocket: wsTransport)

    let (stream, continuation) = AsyncStream<String>.makeStream()
    continuation.yield("Hello ")
    continuation.yield("from Skydive.")
    continuation.finish()

    actor Collector {
        var bytes = Data()
        func append(_ d: Data) { bytes.append(d) }
    }
    let collector = Collector()

    try await client.streamSpeechWebSocket(textChunks: stream, voice: .tide, format: .pcm, filterMarkdown: true) { chunk in
        await collector.append(chunk)
    }

    let url = await wsTransport.lastURL
    #expect(url?.absoluteString == "wss://api.deepseek.com/v1/tools/tts?voice_id=tide&format=pcm&filter_markdown=true")
    let sent = await mockConn.sentMessages
    #expect(sent.count == 3)
    #expect(await collector.bytes == pcmChunk1 + pcmChunk2)
    let ledger = await client.usageLedger
    #expect(ledger.ttsBilledCharacters == DeepSeekPricing.ttsBilledCharacterCount(for: "Hello from Skydive."))
}

@Test func vadSegmentsUtterancesBlocksSelfTranscriptionAndSupportsBargeIn() {
    var vad = VoiceActivityDetector()
    let silence = [Int16](repeating: 0, count: 320) // 20 ms at 16 kHz
    let voice = [Int16](repeating: 4000, count: 320) // ~0.12 RMS
    let loudBargeIn = [Int16](repeating: 10000, count: 320) // ~0.30 RMS

    var now = 0.0
    // Baseline silence
    for _ in 0..<10 {
        #expect(vad.process(samples: silence, now: now) == .none)
        now += 0.02
    }

    // While assistant is speaking, normal voice level is ignored (self-transcription protection).
    vad.setAssistantSpeaking(true, now: now)
    for _ in 0..<20 {
        #expect(vad.process(samples: voice, now: now) == .none)
        now += 0.02
    }

    // Sustained loud user speech triggers barge-in.
    var bargedIn = false
    for _ in 0..<15 {
        if vad.process(samples: loudBargeIn, now: now) == .bargeInDetected {
            bargedIn = true
            break
        }
        now += 0.02
    }
    #expect(bargedIn)

    // Normal speech utterance + end-of-speech silence yields valid WAV buffer.
    var started = false
    for _ in 0..<25 {
        let ev = vad.process(samples: voice, now: now)
        if ev == .speechStarted { started = true }
        now += 0.02
    }
    #expect(started)

    var wavResult: Data?
    for _ in 0..<50 {
        if case .utteranceCompleted(let wav, _) = vad.process(samples: silence, now: now) {
            wavResult = wav
            break
        }
        now += 0.02
    }
    #expect(wavResult != nil)
    #expect(WAVEncoder.isSupportedAudioPayload(wavResult!))

    // Software echo filter blocks recently spoken assistant phrases.
    var echoFilter = EchoTranscriptFilter()
    echoFilter.recordSpoken("The calculator shows forty two.", at: 100)
    let echoMatch = echoFilter.isLikelyEcho("The calculator shows forty two", at: 102)
    let distinctSpeech = echoFilter.isLikelyEcho("Open Spotify and go to my library", at: 102)
    #expect(echoMatch)
    #expect(!distinctSpeech)
}

@Test func pricingReflectsPeakOffPeakAndCJKCharacterBilling() throws {
    // 2026-12-21 is Monday. 02:00 UTC is peak; 14:00 UTC is off-peak.
    var comps = DateComponents()
    comps.calendar = Calendar(identifier: .gregorian)
    comps.timeZone = TimeZone(secondsFromGMT: 0)
    comps.year = 2026; comps.month = 12; comps.day = 21; comps.hour = 2
    let peakDate = try #require(comps.date)
    comps.hour = 14
    let offPeakDate = try #require(comps.date)

    #expect(DeepSeekPricing.isPeakHour(at: peakDate))
    #expect(!DeepSeekPricing.isPeakHour(at: offPeakDate))

    let peakCost = DeepSeekPricing.chatCostUSD(cacheHitTokens: 0, cacheMissTokens: 1_000_000, outputTokens: 1_000_000, at: peakDate)
    let offPeakCost = DeepSeekPricing.chatCostUSD(cacheHitTokens: 0, cacheMissTokens: 1_000_000, outputTokens: 1_000_000, at: offPeakDate)
    #expect(abs(peakCost - 1.50) < 0.0001)
    #expect(abs(offPeakCost - 0.75) < 0.0001)

    // CJK characters count as 2, ASCII counts as 1.
    #expect(DeepSeekPricing.ttsBilledCharacterCount(for: "你好AB") == 6)
}

@Test func openCodeGoSendsRequiredSessionHeaderCustomUserAgentAndModelID() async throws {
    let transport = MockHTTPTransport()
    let sessionID = "skydive-session-test-123"
    let config = DeepSeekConfiguration.openCodeGo(sessionID: sessionID)
    #expect(config.provider == .openCodeGo)
    #expect(config.chatCompletionsURL.absoluteString == "https://opencode.ai/inference/go/openai/v1/chat/completions")
    #expect(config.model == "deepseek-v4.1-flash")
    #expect(DeepSeekAPIProvider.inferred(fromAPIKey: "oc_sk_live_abc123456") == .openCodeGo)

    let okPayload = """
    {
      "id": "chatcmpl-ocg-1",
      "model": "deepseek-v4.1-flash",
      "choices": [{"index": 0, "message": {"role": "assistant", "content": "OK"}, "finish_reason": "stop"}],
      "usage": {
        "prompt_tokens": 1200,
        "completion_tokens": 200,
        "total_tokens": 1400,
        "prompt_tokens_details": {"cached_tokens": 900},
        "cost": 0.0,
        "opencode": {
          "billing_source": "go",
          "list_cost": 0.00025,
          "allowance": 0.00025,
          "tokens": {"input": 300, "output": 200, "reasoning": 50, "cache_read": 900}
        }
      }
    }
    """
    await transport.enqueue { _ in
        DeepSeekHTTPResponse(statusCode: 200, headers: [:], data: Data(okPayload.utf8))
    }
    await transport.enqueueStream { _ in
        let sse = """
        data: {"id":"ocg-s1","model":"deepseek-v4.1-flash","choices":[{"index":0,"delta":{"content":"Ready"}}]}

        data: {"id":"ocg-s1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":100,"completion_tokens":10,"total_tokens":110,"prompt_tokens_details":{"cached_tokens":80}}}

        data: [DONE]

        """
        let stream = AsyncThrowingStream<Data, Error> { c in
            c.yield(Data(sse.utf8))
            c.finish()
        }
        return DeepSeekHTTPStreamResponse(statusCode: 200, headers: [:], chunks: stream)
    }

    let client = DeepSeekAPIClient(
        configuration: config,
        apiKeyProvider: { "oc_sk_test_secret_999" },
        http: transport
    )

    let ping = try await client.testConnection()
    #expect(ping.model == "deepseek-v4.1-flash")
    #expect(ping.responsePreview == "OK")

    let streamTurn = try await client.streamChatCompletion(
        DeepSeekChatRequest(model: config.model, messages: [.user("Hi")], effort: .low, stream: true)
    ) { _ in }
    #expect(streamTurn.content == "Ready")

    let requests = await transport.recordedRequests
    #expect(requests.count == 2)
    for req in requests {
        #expect(req.url?.absoluteString == "https://opencode.ai/inference/go/openai/v1/chat/completions")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer oc_sk_test_secret_999")
        #expect(req.value(forHTTPHeaderField: "User-Agent") == "Skydive-iOS/1.0")
        #expect(req.value(forHTTPHeaderField: "x-opencode-session") == sessionID)
    }

    let ledger = await client.usageLedger
    #expect(ledger.cacheHitTokens == 980)
    #expect(ledger.reasoningTokens == 50)
}

@Test func openCodeGoQuotaEndpointAndRegionForbiddenRedaction() async throws {
    let transport = MockHTTPTransport()
    let usageJSON = """
    {
      "usage": {
        "rolling": {"status": "ok", "percent": 18, "resetsAt": "2026-12-21T22:00:00.000Z"},
        "weekly": {"status": "ok", "percent": 7, "resetsAt": "2026-12-28T00:00:00.000Z"},
        "monthly": {"status": "ok", "percent": 4, "resetsAt": "2027-01-01T00:00:00.000Z"}
      }
    }
    """
    await transport.enqueue { _ in
        DeepSeekHTTPResponse(statusCode: 200, headers: [:], data: Data(usageJSON.utf8))
    }
    await transport.enqueue { _ in
        let body = #"{"type":"error","error":{"type":"permission_error","message":"Region restricted for key oc_sk_should_never_leak_12345"}}"#
        return DeepSeekHTTPResponse(statusCode: 403, headers: [:], data: Data(body.utf8))
    }

    let client = DeepSeekAPIClient(
        configuration: .openCodeGo(),
        apiKeyProvider: { "oc_sk_should_never_leak_12345" },
        http: transport
    )

    let snapshot = try await client.fetchOpenCodeGoUsage()
    #expect(snapshot.usage.rolling?.percent == 18)
    #expect(snapshot.usage.weekly?.percent == 7)
    #expect(snapshot.usage.monthly?.percent == 4)
    #expect(snapshot.compactSummary == "5h: 18% · 7d: 7% · 30d: 4%")

    let firstReq = await transport.recordedRequests.first
    #expect(firstReq?.url?.absoluteString == "https://opencode.ai/inference/go/v1/usage")
    #expect(firstReq?.httpMethod == "GET")
    #expect(firstReq?.value(forHTTPHeaderField: "Authorization") == "Bearer oc_sk_should_never_leak_12345")

    do {
        _ = try await client.testConnection()
        Issue.record("Expected HTTP 403 forbidden error")
    } catch let error as DeepSeekError {
        if case .forbidden(let detail) = error {
            #expect(detail.contains("Global"))
            #expect(!detail.contains("oc_sk_should_never_leak_12345"))
            #expect(detail.contains("[REDACTED]"))
        } else {
            Issue.record("Expected .forbidden, got \(error)")
        }
    }
}

@Test func openCodeGoGuardsNativeDeepSeekSpeechEndpoints() async {
    let transport = MockHTTPTransport()
    let client = DeepSeekAPIClient(
        configuration: .openCodeGo(),
        apiKeyProvider: { "oc_sk_test_only" },
        http: transport
    )

    let wav = WAVEncoder.encodeMono16BitPCM(samples: [100, -100, 100, -100], sampleRate: 16_000)
    do {
        _ = try await client.transcribeAudio(wavData: wav)
        Issue.record("Expected ASR to be rejected when provider is OpenCode Go")
    } catch let error as DeepSeekError {
        if case .speechValidationFailed(let msg) = error {
            #expect(msg.contains("Apple On-Device Speech"))
        } else {
            Issue.record("Unexpected error: \(error)")
        }
    } catch {
        Issue.record("Unexpected error type: \(error)")
    }

    do {
        _ = try await client.synthesizeSpeechHTTP(text: "Hello")
        Issue.record("Expected TTS to be rejected when provider is OpenCode Go")
    } catch let error as DeepSeekError {
        if case .speechValidationFailed = error {
            // Expected
        } else {
            Issue.record("Unexpected error: \(error)")
        }
    } catch {
        Issue.record("Unexpected error type: \(error)")
    }

    // Verify no network requests were attempted for unsupported native speech endpoints.
    let count = await transport.recordedRequests.count
    #expect(count == 0)
}

