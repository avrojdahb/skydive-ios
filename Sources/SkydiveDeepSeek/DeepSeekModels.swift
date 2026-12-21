import Foundation

/// Recursive Sendable JSON representation for DeepSeek function schemas and tool arguments.
public enum DeepSeekJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case integer(Int)
    case number(Double)
    case bool(Bool)
    case array([DeepSeekJSONValue])
    case object([String: DeepSeekJSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .integer(int)
        } else if let double = try? container.decode(Double.self) {
            self = .number(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([DeepSeekJSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: DeepSeekJSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .integer(let v): try container.encode(v)
        case .number(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .number(let d): return d
        case .integer(let i): return Double(i)
        default: return nil
        }
    }

    public var intValue: Int? {
        switch self {
        case .integer(let i): return i
        case .number(let d) where d.isFinite && d.rounded() == d: return Int(d)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var objectValue: [String: DeepSeekJSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }
}

/// Vision detail level per https://api-docs.deepseek.com/guides/vision/.
public enum DeepSeekImageDetail: String, Codable, Sendable {
    case low
    case high
    case original
    case auto
}

/// Multimodal message content part for OpenAI-compatible Chat Completions.
public enum DeepSeekContentPart: Codable, Equatable, Sendable {
    case text(String)
    case imageURL(url: String, detail: DeepSeekImageDetail? = nil)

    private enum CodingKeys: String, CodingKey {
        case type, text
        case imageURL = "image_url"
    }

    private struct ImageURLPayload: Codable, Equatable, Sendable {
        let url: String
        let detail: DeepSeekImageDetail?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "text":
            self = .text(try container.decode(String.self, forKey: .text))
        case "image_url":
            let payload = try container.decode(ImageURLPayload.self, forKey: .imageURL)
            self = .imageURL(url: payload.url, detail: payload.detail)
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unsupported content part type: \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let value):
            try container.encode("text", forKey: .type)
            try container.encode(value, forKey: .text)
        case .imageURL(let url, let detail):
            try container.encode("image_url", forKey: .type)
            try container.encode(ImageURLPayload(url: url, detail: detail), forKey: .imageURL)
        }
    }

    public static func inlineImage(data: Data, mimeType: String, detail: DeepSeekImageDetail? = .high) -> Self {
        .imageURL(url: "data:\(mimeType);base64,\(data.base64EncodedString())", detail: detail)
    }
}

public enum DeepSeekMessageContent: Codable, Equatable, Sendable {
    case text(String)
    case parts([DeepSeekContentPart])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            self = .text(string)
        } else if let parts = try? container.decode([DeepSeekContentPart].self) {
            self = .parts(parts)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected string or content part array")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let s): try container.encode(s)
        case .parts(let parts): try container.encode(parts)
        }
    }

    public var plainText: String {
        switch self {
        case .text(let s): return s
        case .parts(let parts):
            return parts.compactMap { part in
                if case .text(let t) = part { return t }
                return nil
            }.joined(separator: "\n")
        }
    }

    public var containsImage: Bool {
        guard case .parts(let parts) = self else { return false }
        return parts.contains { if case .imageURL = $0 { return true }; return false }
    }
}

public struct DeepSeekFunctionCall: Codable, Equatable, Sendable {
    public let name: String
    public let arguments: String

    public init(name: String, arguments: String) {
        self.name = name
        self.arguments = arguments
    }
}

public struct DeepSeekToolCall: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let type: String
    public let function: DeepSeekFunctionCall

    public init(id: String, type: String = "function", function: DeepSeekFunctionCall) {
        self.id = id
        self.type = type
        self.function = function
    }
}

public struct DeepSeekMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        case system
        case user
        case assistant
        case tool
    }

    public let role: Role
    public var content: DeepSeekMessageContent?
    /// Required by DeepSeek Thinking Mode when `tools` is supplied: must be passed back
    /// on every prior assistant turn, even turns without tool calls.
    public var reasoningContent: String?
    public var toolCalls: [DeepSeekToolCall]?
    public var toolCallID: String?
    public var name: String?

    private enum CodingKeys: String, CodingKey {
        case role, content, name
        case reasoningContent = "reasoning_content"
        case toolCalls = "tool_calls"
        case toolCallID = "tool_call_id"
    }

    public init(
        role: Role,
        content: DeepSeekMessageContent? = nil,
        reasoningContent: String? = nil,
        toolCalls: [DeepSeekToolCall]? = nil,
        toolCallID: String? = nil,
        name: String? = nil
    ) {
        self.role = role
        self.content = content
        self.reasoningContent = reasoningContent
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.name = name
    }

    public static func system(_ text: String) -> Self {
        DeepSeekMessage(role: .system, content: .text(text))
    }

    public static func user(_ text: String) -> Self {
        DeepSeekMessage(role: .user, content: .text(text))
    }

    public static func user(parts: [DeepSeekContentPart]) -> Self {
        DeepSeekMessage(role: .user, content: .parts(parts))
    }

    public static func assistant(
        content: String?,
        reasoningContent: String? = nil,
        toolCalls: [DeepSeekToolCall]? = nil
    ) -> Self {
        DeepSeekMessage(
            role: .assistant,
            content: content.map { .text($0) } ?? .text(""),
            reasoningContent: reasoningContent,
            toolCalls: (toolCalls?.isEmpty == false) ? toolCalls : nil
        )
    }

    public static func toolResult(toolCallID: String, content: String) -> Self {
        DeepSeekMessage(role: .tool, content: .text(content), toolCallID: toolCallID)
    }
}

public struct DeepSeekFunctionSchema: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let parameters: DeepSeekJSONValue
    public let strict: Bool?

    public init(name: String, description: String, parameters: DeepSeekJSONValue, strict: Bool? = nil) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.strict = strict
    }
}

public struct DeepSeekToolDefinition: Codable, Equatable, Sendable {
    public let type: String
    public let function: DeepSeekFunctionSchema

    public init(function: DeepSeekFunctionSchema) {
        self.type = "function"
        self.function = function
    }
}

public struct DeepSeekThinkingConfig: Codable, Equatable, Sendable {
    public let type: String

    public static let enabled = DeepSeekThinkingConfig(type: "enabled")
    public static let disabled = DeepSeekThinkingConfig(type: "disabled")

    public init(type: String) { self.type = type }
}

public struct DeepSeekStreamOptions: Codable, Equatable, Sendable {
    public let includeUsage: Bool

    private enum CodingKeys: String, CodingKey {
        case includeUsage = "include_usage"
    }

    public init(includeUsage: Bool = true) { self.includeUsage = includeUsage }
}

public struct DeepSeekChatRequest: Encodable, Equatable, Sendable {
    public let model: String
    public let messages: [DeepSeekMessage]
    public let tools: [DeepSeekToolDefinition]?
    public let toolChoice: String?
    public let thinking: DeepSeekThinkingConfig
    public let reasoningEffort: String?
    public let stream: Bool
    public let streamOptions: DeepSeekStreamOptions?
    public let maxTokens: Int?
    public let topP: Double?
    public let userID: String?

    private enum CodingKeys: String, CodingKey {
        case model, messages, tools, thinking, stream
        case toolChoice = "tool_choice"
        case reasoningEffort = "reasoning_effort"
        case streamOptions = "stream_options"
        case maxTokens = "max_tokens"
        case topP = "top_p"
        case userID = "user_id"
    }

    public init(
        model: String = DeepSeekConfiguration.defaultModel,
        messages: [DeepSeekMessage],
        tools: [DeepSeekToolDefinition]? = nil,
        toolChoice: String? = nil,
        effort: DeepSeekReasoningEffort = .low,
        stream: Bool = false,
        maxTokens: Int? = 4096,
        topP: Double? = nil,
        userID: String? = nil
    ) {
        self.model = model
        self.messages = messages
        self.tools = (tools?.isEmpty == false) ? tools : nil
        self.toolChoice = (tools?.isEmpty == false) ? toolChoice : nil
        self.thinking = effort.thinkingEnabled ? .enabled : .disabled
        self.reasoningEffort = effort.apiReasoningEffort
        self.stream = stream
        self.streamOptions = stream ? DeepSeekStreamOptions(includeUsage: true) : nil
        self.maxTokens = maxTokens
        // Per DeepSeek Thinking Mode docs: deepseek-flash top_p only takes effect in thinking mode in [0.95, 1.0].
        if effort.thinkingEnabled, let topP {
            self.topP = min(1.0, max(0.95, topP))
        } else {
            self.topP = nil
        }
        self.userID = userID
    }
}

public struct DeepSeekUsageResponse: Codable, Equatable, Sendable {
    public struct PromptDetails: Codable, Equatable, Sendable {
        public let cachedTokens: Int?
        private enum CodingKeys: String, CodingKey {
            case cachedTokens = "cached_tokens"
        }
        public init(cachedTokens: Int? = nil) { self.cachedTokens = cachedTokens }
    }

    public struct CompletionDetails: Codable, Equatable, Sendable {
        public let reasoningTokens: Int?
        private enum CodingKeys: String, CodingKey {
            case reasoningTokens = "reasoning_tokens"
        }
        public init(reasoningTokens: Int? = nil) { self.reasoningTokens = reasoningTokens }
    }

    public struct OpenCodeTokens: Codable, Equatable, Sendable {
        public let input: Int?
        public let output: Int?
        public let reasoning: Int?
        public let cacheRead: Int?

        private enum CodingKeys: String, CodingKey {
            case input, output, reasoning
            case cacheRead = "cache_read"
        }

        public init(input: Int? = nil, output: Int? = nil, reasoning: Int? = nil, cacheRead: Int? = nil) {
            self.input = input
            self.output = output
            self.reasoning = reasoning
            self.cacheRead = cacheRead
        }
    }

    public struct OpenCodeBilling: Codable, Equatable, Sendable {
        public let billingSource: String?
        public let listCost: Double?
        public let allowance: Double?
        public let tokens: OpenCodeTokens?

        private enum CodingKeys: String, CodingKey {
            case billingSource = "billing_source"
            case listCost = "list_cost"
            case allowance
            case tokens
        }

        public init(
            billingSource: String? = nil,
            listCost: Double? = nil,
            allowance: Double? = nil,
            tokens: OpenCodeTokens? = nil
        ) {
            self.billingSource = billingSource
            self.listCost = listCost
            self.allowance = allowance
            self.tokens = tokens
        }
    }

    public let promptTokens: Int
    public let completionTokens: Int
    public let totalTokens: Int
    public let promptCacheHitTokens: Int?
    public let promptCacheMissTokens: Int?
    public let promptTokensDetails: PromptDetails?
    public let completionTokensDetails: CompletionDetails?
    public let cost: Double?
    public let opencode: OpenCodeBilling?

    private enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
        case promptCacheHitTokens = "prompt_cache_hit_tokens"
        case promptCacheMissTokens = "prompt_cache_miss_tokens"
        case promptTokensDetails = "prompt_tokens_details"
        case completionTokensDetails = "completion_tokens_details"
        case cost
        case opencode
    }

    public var effectiveCacheHitTokens: Int {
        promptCacheHitTokens ?? promptTokensDetails?.cachedTokens ?? opencode?.tokens?.cacheRead ?? 0
    }

    public var effectiveReasoningTokens: Int {
        completionTokensDetails?.reasoningTokens ?? opencode?.tokens?.reasoning ?? 0
    }

    public init(
        promptTokens: Int,
        completionTokens: Int,
        totalTokens: Int,
        promptCacheHitTokens: Int? = nil,
        promptCacheMissTokens: Int? = nil,
        promptTokensDetails: PromptDetails? = nil,
        completionTokensDetails: CompletionDetails? = nil,
        cost: Double? = nil,
        opencode: OpenCodeBilling? = nil
    ) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens
        self.promptCacheHitTokens = promptCacheHitTokens
        self.promptCacheMissTokens = promptCacheMissTokens
        self.promptTokensDetails = promptTokensDetails
        self.completionTokensDetails = completionTokensDetails
        self.cost = cost
        self.opencode = opencode
    }
}

public struct DeepSeekChatResponse: Decodable, Equatable, Sendable {
    public struct Choice: Decodable, Equatable, Sendable {
        public struct ResponseMessage: Decodable, Equatable, Sendable {
            public let role: String
            public let content: String?
            public let reasoningContent: String?
            public let toolCalls: [DeepSeekToolCall]?

            private enum CodingKeys: String, CodingKey {
                case role, content
                case reasoningContent = "reasoning_content"
                case toolCalls = "tool_calls"
            }
        }

        public let index: Int
        public let message: ResponseMessage
        public let finishReason: String?

        private enum CodingKeys: String, CodingKey {
            case index, message
            case finishReason = "finish_reason"
        }
    }

    public let id: String?
    public let model: String?
    public let choices: [Choice]
    public let usage: DeepSeekUsageResponse?
}

/// Complete normalized turn produced by either streaming or non-streaming Chat Completions.
public struct DeepSeekAssistantTurn: Equatable, Sendable {
    public let id: String?
    public let model: String?
    public let content: String
    public let reasoningContent: String?
    public let toolCalls: [DeepSeekToolCall]
    public let finishReason: String?
    public let usage: DeepSeekUsageResponse?
    public let latencyMs: Int

    public init(
        id: String? = nil,
        model: String? = nil,
        content: String,
        reasoningContent: String? = nil,
        toolCalls: [DeepSeekToolCall] = [],
        finishReason: String? = nil,
        usage: DeepSeekUsageResponse? = nil,
        latencyMs: Int = 0
    ) {
        self.id = id
        self.model = model
        self.content = content
        self.reasoningContent = reasoningContent
        self.toolCalls = toolCalls
        self.finishReason = finishReason
        self.usage = usage
        self.latencyMs = latencyMs
    }

    /// Converts this turn into an assistant message suitable for appending to conversation history,
    /// preserving `reasoning_content` as required by DeepSeek Thinking Mode with tool calling.
    public func asHistoryMessage() -> DeepSeekMessage {
        DeepSeekMessage.assistant(
            content: content,
            reasoningContent: reasoningContent,
            toolCalls: toolCalls.isEmpty ? nil : toolCalls
        )
    }
}

/// Incremental SSE streaming event emitted while DeepSeek generates a response.
public enum DeepSeekStreamEvent: Equatable, Sendable {
    case reasoningDelta(String)
    case contentDelta(String)
    case toolCallDelta(index: Int, id: String?, name: String?, argumentsFragment: String?)
    case usage(DeepSeekUsageResponse)
    case finished(reason: String?)
}

/// Stateful SSE line parser supporting DeepSeek keep-alive comments (`: keep-alive`),
/// empty lines, streamed `reasoning_content`, streamed `tool_calls` assembly, and `[DONE]`.
public struct DeepSeekSSEAccumulator: Sendable {
    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                struct ToolCallDelta: Decodable {
                    struct FunctionDelta: Decodable {
                        let name: String?
                        let arguments: String?
                    }
                    let index: Int
                    let id: String?
                    let type: String?
                    let function: FunctionDelta?
                }
                let role: String?
                let content: String?
                let reasoningContent: String?
                let toolCalls: [ToolCallDelta]?

                private enum CodingKeys: String, CodingKey {
                    case role, content
                    case reasoningContent = "reasoning_content"
                    case toolCalls = "tool_calls"
                }
            }
            let index: Int?
            let delta: Delta?
            let finishReason: String?

            private enum CodingKeys: String, CodingKey {
                case index, delta
                case finishReason = "finish_reason"
            }
        }
        struct InlineError: Decodable {
            let message: String?
            let code: String?
        }

        let id: String?
        let model: String?
        let choices: [Choice]?
        let usage: DeepSeekUsageResponse?
        let error: InlineError?
    }

    private struct PartialToolCall {
        var id: String = ""
        var type: String = "function"
        var name: String = ""
        var arguments: String = ""
    }

    private var responseID: String?
    private var model: String?
    private var content = ""
    private var reasoning = ""
    private var sawReasoning = false
    private var toolCallsByIndex: [Int: PartialToolCall] = [:]
    private var finishReason: String?
    private var usage: DeepSeekUsageResponse?
    public private(set) var completed = false

    public init() {}

    /// Processes a single SSE line. Returns zero or more parsed events, or throws on inline API errors / malformed JSON.
    public mutating func consume(line rawLine: String) throws -> [DeepSeekStreamEvent] {
        let line = rawLine.trimmingCharacters(in: .newlines)
        // Per DeepSeek Rate Limit & Keep-Alive docs, ignore empty lines and `: keep-alive` comments.
        if line.isEmpty || line.hasPrefix(":") {
            return []
        }
        guard line.hasPrefix("data:") else {
            return []
        }
        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" {
            completed = true
            return [.finished(reason: finishReason)]
        }
        guard let data = payload.data(using: .utf8) else {
            throw DeepSeekError.invalidResponse("Non-UTF8 SSE payload")
        }
        let chunk: Chunk
        do {
            chunk = try JSONDecoder().decode(Chunk.self, from: data)
        } catch {
            throw DeepSeekError.invalidResponse("Malformed SSE JSON chunk")
        }
        if let err = chunk.error {
            throw DeepSeekError.serverError(statusCode: 500, message: err.message ?? err.code ?? "Stream error")
        }
        if let id = chunk.id { responseID = id }
        if let m = chunk.model { model = m }

        var events: [DeepSeekStreamEvent] = []
        if let usage = chunk.usage {
            self.usage = usage
            events.append(.usage(usage))
        }
        if let choice = chunk.choices?.first {
            if let delta = choice.delta {
                if let r = delta.reasoningContent, !r.isEmpty {
                    sawReasoning = true
                    reasoning += r
                    events.append(.reasoningDelta(r))
                }
                if let c = delta.content, !c.isEmpty {
                    content += c
                    events.append(.contentDelta(c))
                }
                if let deltas = delta.toolCalls {
                    for tc in deltas {
                        var current = toolCallsByIndex[tc.index] ?? PartialToolCall()
                        if let id = tc.id, !id.isEmpty { current.id = id }
                        if let type = tc.type, !type.isEmpty { current.type = type }
                        if let name = tc.function?.name, !name.isEmpty { current.name += name }
                        if let args = tc.function?.arguments, !args.isEmpty { current.arguments += args }
                        toolCallsByIndex[tc.index] = current
                        events.append(.toolCallDelta(
                            index: tc.index,
                            id: tc.id,
                            name: tc.function?.name,
                            argumentsFragment: tc.function?.arguments
                        ))
                    }
                }
            }
            if let reason = choice.finishReason {
                finishReason = reason
            }
        }
        return events
    }

    public func finalize(latencyMs: Int) -> DeepSeekAssistantTurn {
        let assembledTools = toolCallsByIndex.keys.sorted().compactMap { index -> DeepSeekToolCall? in
            guard let partial = toolCallsByIndex[index], !partial.name.isEmpty else { return nil }
            let id = partial.id.isEmpty ? "call_\(index)" : partial.id
            return DeepSeekToolCall(
                id: id,
                type: partial.type,
                function: DeepSeekFunctionCall(name: partial.name, arguments: partial.arguments)
            )
        }
        return DeepSeekAssistantTurn(
            id: responseID,
            model: model,
            content: content,
            reasoningContent: sawReasoning ? reasoning : nil,
            toolCalls: assembledTools,
            finishReason: finishReason,
            usage: usage,
            latencyMs: latencyMs
        )
    }
}

/// Response from POST https://api.deepseek.com/v1/tools/asr.
public struct DeepSeekASRResponse: Codable, Equatable, Sendable {
    public let requestID: String
    public let text: String
    public let durationMs: Int

    private enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case text
        case durationMs = "duration_ms"
    }

    public init(requestID: String, text: String, durationMs: Int) {
        self.requestID = requestID
        self.text = text
        self.durationMs = durationMs
    }
}

/// Result returned by `DeepSeekAPIClient.testConnection()`.
public struct DeepSeekConnectionTestResult: Equatable, Sendable {
    public let model: String
    public let latencyMs: Int
    public let responsePreview: String

    public init(model: String, latencyMs: Int, responsePreview: String) {
        self.model = model
        self.latencyMs = latencyMs
        self.responsePreview = responsePreview
    }
}
