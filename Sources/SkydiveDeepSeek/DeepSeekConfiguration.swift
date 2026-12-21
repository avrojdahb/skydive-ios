import Foundation

/// Reasoning mode & effort supported by DeepSeek-V4.1-Flash-1214 (`deepseek-flash`).
///
/// Verified against https://api-docs.deepseek.com/guides/thinking_mode/ (Dec 2026):
/// - `.none` sends `thinking: {"type": "disabled"}` and omits `reasoning_effort`.
/// - `.low`, `.high`, `.max` send `thinking: {"type": "enabled"}` and matching `reasoning_effort`.
public enum DeepSeekReasoningEffort: String, Codable, CaseIterable, Sendable, Identifiable {
    case none
    case low
    case high
    case max

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: "Fast (No Thinking)"
        case .low: "Low"
        case .high: "High"
        case .max: "Max"
        }
    }

    public var thinkingEnabled: Bool {
        self != .none
    }

    public var apiReasoningEffort: String? {
        switch self {
        case .none: nil
        case .low: "low"
        case .high: "high"
        case .max: "max"
        }
    }
}

/// Official DeepSeek TTS voices verified against https://api-docs.deepseek.com/guides/tts/.
public enum DeepSeekVoice: String, Codable, CaseIterable, Sendable, Identifiable {
    case stella
    case tide

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stella: "Stella (Female)"
        case .tide: "Tide (Male)"
        }
    }
}

/// Selectable voice pipeline provider for Skydive.
public enum VoiceProviderMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case deepseekAll
    case deepseekASRAppleTTS
    case appleSpeechDeepSeekTTS
    case appleLocalOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .deepseekAll: "DeepSeek Speech (ASR + TTS)"
        case .deepseekASRAppleTTS: "DeepSeek ASR + Apple Voice"
        case .appleSpeechDeepSeekTTS: "Apple Speech + DeepSeek TTS"
        case .appleLocalOnly: "Apple On-Device Speech"
        }
    }

    public var usesDeepSeekASR: Bool {
        self == .deepseekAll || self == .deepseekASRAppleTTS
    }

    public var usesDeepSeekTTS: Bool {
        self == .deepseekAll || self == .appleSpeechDeepSeekTTS
    }
}

/// Supported inference API providers for DeepSeek V4.1-Flash-1214.
public enum DeepSeekAPIProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case openCodeGo
    case directDeepSeek

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openCodeGo: "OpenCode Go"
        case .directDeepSeek: "DeepSeek API (Direct)"
        }
    }

    public var defaultBaseURL: URL {
        switch self {
        case .openCodeGo: URL(string: "https://opencode.ai/inference/go/openai/v1")!
        case .directDeepSeek: URL(string: "https://api.deepseek.com")!
        }
    }

    public var defaultModel: String {
        switch self {
        case .openCodeGo: "deepseek-v4.1-flash"
        case .directDeepSeek: "deepseek-flash"
        }
    }

    /// OpenCode Go requires a stable `x-opencode-session` header on every inference request
    /// (returns HTTP 400 MissingSessionID otherwise) and enables per-conversation routing & caching.
    public var requiresSessionHeader: Bool {
        self == .openCodeGo
    }

    /// DeepSeek's proprietary `/v1/tools/asr` and `/v1/tools/tts` endpoints only exist on `api.deepseek.com`.
    public var supportsDeepSeekNativeSpeech: Bool {
        self == .directDeepSeek
    }

    public var defaultVoiceProviderMode: VoiceProviderMode {
        switch self {
        case .openCodeGo: .appleLocalOnly
        case .directDeepSeek: .deepseekAll
        }
    }

    public var hostDisplayName: String {
        switch self {
        case .openCodeGo: "opencode.ai"
        case .directDeepSeek: "api.deepseek.com"
        }
    }

    public var goUsageURL: URL? {
        switch self {
        case .openCodeGo: URL(string: "https://opencode.ai/inference/go/v1/usage")
        case .directDeepSeek: nil
        }
    }

    /// Infers provider when a key uses an unmistakable provider prefix (e.g. `oc_sk_...` for OpenCode).
    public static func inferred(fromAPIKey rawKey: String) -> DeepSeekAPIProvider? {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("oc_") {
            return .openCodeGo
        }
        return nil
    }
}

/// Live quota meters returned by `GET https://opencode.ai/inference/go/v1/usage`.
public struct OpenCodeGoUsageSnapshot: Codable, Equatable, Sendable {
    public struct Meter: Codable, Equatable, Sendable {
        public let status: String
        public let percent: Int
        public let resetsAt: String?

        public init(status: String, percent: Int, resetsAt: String? = nil) {
            self.status = status
            self.percent = percent
            self.resetsAt = resetsAt
        }
    }

    public struct UsageMeters: Codable, Equatable, Sendable {
        public let rolling: Meter?
        public let weekly: Meter?
        public let monthly: Meter?

        public init(rolling: Meter? = nil, weekly: Meter? = nil, monthly: Meter? = nil) {
            self.rolling = rolling
            self.weekly = weekly
            self.monthly = monthly
        }
    }

    public let usage: UsageMeters

    public init(usage: UsageMeters) {
        self.usage = usage
    }

    public var compactSummary: String {
        var parts: [String] = []
        if let r = usage.rolling { parts.append("5h: \(r.percent)%") }
        if let w = usage.weekly { parts.append("7d: \(w.percent)%") }
        if let m = usage.monthly { parts.append("30d: \(m.percent)%") }
        return parts.joined(separator: " · ")
    }
}

/// Configuration for the DeepSeek V4.1-Flash-1214 API client (supports both OpenCode Go and Direct DeepSeek API).
public struct DeepSeekConfiguration: Codable, Equatable, Sendable {
    public static let defaultBaseURL = URL(string: "https://api.deepseek.com")!
    public static let openCodeGoBaseURL = URL(string: "https://opencode.ai/inference/go/openai/v1")!
    public static let defaultModel = "deepseek-flash"
    public static let openCodeGoDefaultModel = "deepseek-v4.1-flash"
    public static let modelVersion = "DeepSeek-V4.1-Flash-1214"

    public var provider: DeepSeekAPIProvider
    public var baseURL: URL
    public var model: String
    public var reasoningEffort: DeepSeekReasoningEffort
    public var adaptiveEffort: Bool
    public var requestTimeout: TimeInterval
    public var speechTimeout: TimeInterval
    public var maxRetries: Int
    public var maxTokens: Int
    public var userID: String?
    public var sessionID: String

    public init(
        provider: DeepSeekAPIProvider = .directDeepSeek,
        baseURL: URL? = nil,
        model: String? = nil,
        reasoningEffort: DeepSeekReasoningEffort = .low,
        adaptiveEffort: Bool = true,
        requestTimeout: TimeInterval = 45,
        speechTimeout: TimeInterval = 30,
        maxRetries: Int = 2,
        maxTokens: Int = 4096,
        userID: String? = nil,
        sessionID: String = UUID().uuidString
    ) {
        let resolvedBaseURL = baseURL ?? provider.defaultBaseURL
        let resolvedProvider: DeepSeekAPIProvider
        if provider == .directDeepSeek,
           let host = resolvedBaseURL.host?.lowercased(),
           host == "opencode.ai" || host.hasSuffix(".opencode.ai") {
            resolvedProvider = .openCodeGo
        } else {
            resolvedProvider = provider
        }
        self.provider = resolvedProvider
        self.baseURL = resolvedBaseURL
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (trimmedModel?.isEmpty == false) ? trimmedModel! : resolvedProvider.defaultModel
        self.reasoningEffort = reasoningEffort
        self.adaptiveEffort = adaptiveEffort
        self.requestTimeout = max(5, requestTimeout)
        self.speechTimeout = max(5, speechTimeout)
        self.maxRetries = max(0, min(5, maxRetries))
        self.maxTokens = max(64, min(384_000, maxTokens))
        self.userID = userID
        let trimmedSession = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessionID = trimmedSession.isEmpty ? UUID().uuidString : trimmedSession
    }

    public static func openCodeGo(
        model: String = DeepSeekConfiguration.openCodeGoDefaultModel,
        reasoningEffort: DeepSeekReasoningEffort = .low,
        adaptiveEffort: Bool = true,
        requestTimeout: TimeInterval = 60,
        maxRetries: Int = 2,
        maxTokens: Int = 4096,
        sessionID: String = UUID().uuidString
    ) -> DeepSeekConfiguration {
        DeepSeekConfiguration(
            provider: .openCodeGo,
            baseURL: DeepSeekConfiguration.openCodeGoBaseURL,
            model: model,
            reasoningEffort: reasoningEffort,
            adaptiveEffort: adaptiveEffort,
            requestTimeout: requestTimeout,
            maxRetries: maxRetries,
            maxTokens: maxTokens,
            sessionID: sessionID
        )
    }

    public var chatCompletionsURL: URL {
        endpointURL(path: "chat/completions")
    }

    public var asrURL: URL {
        endpointURL(path: "v1/tools/asr")
    }

    public var ttsHTTPURL: URL {
        endpointURL(path: "v1/tools/tts")
    }

    public var openCodeGoUsageURL: URL? {
        guard provider == .openCodeGo else { return nil }
        if let host = baseURL.host?.lowercased(), host == "opencode.ai" || host.hasSuffix(".opencode.ai") {
            return provider.goUsageURL
        }
        return endpointURL(path: "usage")
    }

    public func ttsWebSocketURL(
        voice: DeepSeekVoice,
        format: DeepSeekTTSStreamFormat = .pcm,
        filterMarkdown: Bool = true
    ) throws -> URL {
        guard var parts = URLComponents(url: endpointURL(path: "v1/tools/tts"), resolvingAgainstBaseURL: false) else {
            throw DeepSeekError.invalidBaseURL
        }
        if parts.scheme == "https" {
            parts.scheme = "wss"
        } else if parts.scheme == "http" {
            parts.scheme = "ws"
        }
        parts.queryItems = [
            URLQueryItem(name: "voice_id", value: voice.rawValue),
            URLQueryItem(name: "format", value: format.rawValue),
            URLQueryItem(name: "filter_markdown", value: filterMarkdown ? "true" : "false")
        ]
        guard let url = parts.url else { throw DeepSeekError.invalidBaseURL }
        return url
    }

    private func endpointURL(path: String) -> URL {
        var trimmed = baseURL.absoluteString
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        let suffix = path.hasPrefix("/") ? String(path.dropFirst()) : path
        // Avoid duplicating /v1 when caller sets baseURL ending with /v1
        if trimmed.hasSuffix("/v1"), suffix.hasPrefix("v1/") {
            let withoutV1 = String(suffix.dropFirst(3))
            return URL(string: "\(trimmed)/\(withoutV1)") ?? baseURL.appendingPathComponent(withoutV1)
        }
        return URL(string: "\(trimmed)/\(suffix)") ?? baseURL.appendingPathComponent(suffix)
    }
}

/// HTTP formats supported by POST /v1/tools/tts.
public enum DeepSeekTTSHTTPFormat: String, Codable, Sendable {
    case wav
    case pcm
}

/// WebSocket streaming formats supported by wss://api.deepseek.com/v1/tools/tts.
public enum DeepSeekTTSStreamFormat: String, Codable, Sendable {
    case pcm
    case opus
}

/// Typed API errors mapped to DeepSeek and OpenCode Go status codes.
/// Error messages never expose API keys or raw user screen/audio payloads.
public enum DeepSeekError: Error, LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case invalidBaseURL
    case invalidRequest(String)
    case unauthorized
    case insufficientBalance
    case forbidden(String)
    case badRequest(statusCode: Int, message: String)
    case requestTimeout
    case payloadTooLarge
    case rateLimited(retryAfterSeconds: TimeInterval?)
    case serverError(statusCode: Int, message: String)
    case networkFailure(String)
    case invalidResponse(String)
    case speechValidationFailed(String)
    case ttsStreamError(code: String, message: String)
    case cancelled

    public var isRetryable: Bool {
        switch self {
        case .requestTimeout, .rateLimited, .networkFailure:
            return true
        case .serverError(let code, _):
            return code == 500 || code == 502 || code == 503 || code == 504
        default:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            "Add your OpenCode Go or DeepSeek API key in Settings first."
        case .invalidBaseURL:
            "Invalid API base URL."
        case .invalidRequest(let detail):
            "Invalid API request: \(detail)"
        case .unauthorized:
            "API rejected your key (HTTP 401). Check your OpenCode Go or DeepSeek key in Settings."
        case .insufficientBalance:
            "Account balance or Go allowance is insufficient (HTTP 402). Check your plan or balance."
        case .forbidden(let detail):
            "Access denied (HTTP 403): \(detail)"
        case .badRequest(let code, let message):
            "API rejected the request (HTTP \(code)): \(message)"
        case .requestTimeout:
            "API request timed out (HTTP 408). Check your connection and try again."
        case .payloadTooLarge:
            "Upload exceeded the API size limit (HTTP 413)."
        case .rateLimited:
            "Rate limit reached (HTTP 429). Retrying shortly."
        case .serverError(let code, let message):
            "API server error (HTTP \(code)): \(message)"
        case .networkFailure(let detail):
            "Network error reaching API: \(detail)"
        case .invalidResponse(let detail):
            "Unexpected API response: \(detail)"
        case .speechValidationFailed(let detail):
            "Speech request validation failed: \(detail)"
        case .ttsStreamError(let code, let message):
            "Speech synthesis failed (\(code)): \(message)"
        case .cancelled:
            "Request cancelled."
        }
    }
}

/// Token & speech usage counters tracked in memory and persisted locally (counts only; no prompts or audio).
public struct DeepSeekUsageLedger: Codable, Equatable, Sendable {
    public var promptTokens: Int = 0
    public var completionTokens: Int = 0
    public var totalTokens: Int = 0
    public var cacheHitTokens: Int = 0
    public var cacheMissTokens: Int = 0
    public var reasoningTokens: Int = 0
    public var asrBilledSeconds: Int = 0
    public var ttsBilledCharacters: Int = 0
    public var requestCount: Int = 0
    public var failedRequestCount: Int = 0
    public var totalLatencyMs: Int = 0
    public var estimatedCostUSD: Double = 0

    public init() {}

    public var averageLatencyMs: Int {
        requestCount > 0 ? totalLatencyMs / requestCount : 0
    }

    public mutating func recordChatUsage(
        promptTokens: Int,
        completionTokens: Int,
        cacheHitTokens: Int,
        cacheMissTokens: Int,
        reasoningTokens: Int,
        latencyMs: Int,
        at date: Date = Date()
    ) {
        self.promptTokens += max(0, promptTokens)
        self.completionTokens += max(0, completionTokens)
        self.totalTokens += max(0, promptTokens) + max(0, completionTokens)
        let hit = max(0, cacheHitTokens)
        let miss = cacheMissTokens > 0 ? cacheMissTokens : max(0, promptTokens - hit)
        self.cacheHitTokens += hit
        self.cacheMissTokens += miss
        self.reasoningTokens += max(0, reasoningTokens)
        self.requestCount += 1
        self.totalLatencyMs += max(0, latencyMs)
        self.estimatedCostUSD += DeepSeekPricing.chatCostUSD(
            cacheHitTokens: hit,
            cacheMissTokens: miss,
            outputTokens: max(0, completionTokens),
            at: date
        )
    }

    public mutating func recordASR(durationMs: Int, usePromotionalRate: Bool = true) {
        let seconds = max(1, Int(ceil(Double(max(0, durationMs)) / 1000.0)))
        asrBilledSeconds += seconds
        estimatedCostUSD += DeepSeekPricing.asrCostUSD(billedSeconds: seconds, promotional: usePromotionalRate)
    }

    public mutating func recordTTS(text: String, usePromotionalRate: Bool = true) {
        let chars = DeepSeekPricing.ttsBilledCharacterCount(for: text)
        ttsBilledCharacters += chars
        estimatedCostUSD += DeepSeekPricing.ttsCostUSD(billedCharacters: chars, promotional: usePromotionalRate)
    }

    public mutating func recordFailure() {
        failedRequestCount += 1
    }

    public mutating func merge(_ other: DeepSeekUsageLedger) {
        promptTokens += other.promptTokens
        completionTokens += other.completionTokens
        totalTokens += other.totalTokens
        cacheHitTokens += other.cacheHitTokens
        cacheMissTokens += other.cacheMissTokens
        reasoningTokens += other.reasoningTokens
        asrBilledSeconds += other.asrBilledSeconds
        ttsBilledCharacters += other.ttsBilledCharacters
        requestCount += other.requestCount
        failedRequestCount += other.failedRequestCount
        totalLatencyMs += other.totalLatencyMs
        estimatedCostUSD += other.estimatedCostUSD
    }
}

/// Official DeepSeek-V4.1-Flash-1214 & Speech pricing verified from
/// https://api-docs.deepseek.com/quick_start/pricing/ (Dec 2026).
public enum DeepSeekPricing {
    /// Peak hours: 01:00–04:00 and 06:00–10:00 UTC, Monday through Friday.
    /// Weekends and all other hours are off-peak (50% off).
    public static func isPeakHour(at date: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let weekday = calendar.component(.weekday, from: date) // 1 = Sun, 7 = Sat
        guard (2...6).contains(weekday) else { return false }
        let hour = calendar.component(.hour, from: date)
        return (1..<4).contains(hour) || (6..<10).contains(hour)
    }

    public static func chatCostUSD(
        cacheHitTokens: Int,
        cacheMissTokens: Int,
        outputTokens: Int,
        at date: Date = Date()
    ) -> Double {
        let peak = isPeakHour(at: date)
        let hitRate = peak ? 0.006 : 0.003
        let missRate = peak ? 0.30 : 0.15
        let outputRate = peak ? 1.20 : 0.60
        return (Double(cacheHitTokens) * hitRate
                + Double(cacheMissTokens) * missRate
                + Double(outputTokens) * outputRate) / 1_000_000.0
    }

    /// DeepSeek TTS billing: a Chinese/CJK character counts as 2; any other character counts as 1.
    public static func ttsBilledCharacterCount(for text: String) -> Int {
        var total = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isCJK = (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x20000...0x2A6DF).contains(v)
                || (0xF900...0xFAFF).contains(v)
            total += isCJK ? 2 : 1
        }
        return total
    }

    public static func ttsCostUSD(billedCharacters: Int, promotional: Bool = true) -> Double {
        let perTenThousand = promotional ? 0.225 : 0.45
        return Double(max(0, billedCharacters)) * perTenThousand / 10_000.0
    }

    public static func asrCostUSD(billedSeconds: Int, promotional: Bool = true) -> Double {
        let perHour = promotional ? 0.058 : 0.116
        return Double(max(0, billedSeconds)) * perHour / 3600.0
    }
}
