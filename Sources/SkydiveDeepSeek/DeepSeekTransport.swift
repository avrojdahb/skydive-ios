import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Response envelope returned by `DeepSeekHTTPTransport`.
public struct DeepSeekHTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let data: Data

    public init(statusCode: Int, headers: [String: String] = [:], data: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.data = data
    }

    public func headerValue(_ name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.key.lowercased() == lower }?.value
    }
}

/// Streaming HTTP response abstraction yielding lines (SSE) or byte chunks.
public struct DeepSeekHTTPStreamResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let chunks: AsyncThrowingStream<Data, Error>

    public init(statusCode: Int, headers: [String: String] = [:], chunks: AsyncThrowingStream<Data, Error>) {
        self.statusCode = statusCode
        self.headers = headers
        self.chunks = chunks
    }

    public func headerValue(_ name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.key.lowercased() == lower }?.value
    }
}

/// Injectable HTTP transport so production code uses ephemeral URLSession and tests use deterministic mocks.
public protocol DeepSeekHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> DeepSeekHTTPResponse
    func stream(_ request: URLRequest) async throws -> DeepSeekHTTPStreamResponse
}

/// WebSocket message abstraction for DeepSeek streaming TTS (`wss://api.deepseek.com/v1/tools/tts`).
public enum DeepSeekWebSocketMessage: Equatable, Sendable {
    case text(String)
    case binary(Data)
}

public protocol DeepSeekWebSocketConnection: Sendable {
    func send(_ message: DeepSeekWebSocketMessage) async throws
    func receive() async throws -> DeepSeekWebSocketMessage
    func close() async
}

public protocol DeepSeekWebSocketTransport: Sendable {
    func connect(url: URL, headers: [String: String]) async throws -> any DeepSeekWebSocketConnection
}

/// Ephemeral URLSession-backed HTTP transport (never writes credentials, screenshots, or audio to disk caches).
public final class URLSessionDeepSeekTransport: DeepSeekHTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration? = nil) {
        let config = configuration ?? {
            let c = URLSessionConfiguration.ephemeral
            c.requestCachePolicy = .reloadIgnoringLocalCacheData
            c.urlCache = nil
            c.httpCookieAcceptPolicy = .never
            c.httpShouldSetCookies = false
            return c
        }()
        self.session = URLSession(configuration: config)
    }

    public func send(_ request: URLRequest) async throws -> DeepSeekHTTPResponse {
        try Task.checkCancellation()
        #if canImport(FoundationNetworking)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        continuation.resume(throwing: DeepSeekError.invalidResponse("Missing HTTP response"))
                        return
                    }
                    var headers: [String: String] = [:]
                    for (k, v) in http.allHeaderFields {
                        headers[String(describing: k)] = String(describing: v)
                    }
                    continuation.resume(returning: DeepSeekHTTPResponse(
                        statusCode: http.statusCode,
                        headers: headers,
                        data: data ?? Data()
                    ))
                }
                task.resume()
            }
        } onCancel: {
            // Task cancellation propagates once the handler resumes; ephemeral session cleans up on invalidation.
        }
        #else
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw DeepSeekError.invalidResponse("Missing HTTP response")
        }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            headers[String(describing: k)] = String(describing: v)
        }
        return DeepSeekHTTPResponse(statusCode: http.statusCode, headers: headers, data: data)
        #endif
    }

    public func stream(_ request: URLRequest) async throws -> DeepSeekHTTPStreamResponse {
        try Task.checkCancellation()
        #if canImport(FoundationNetworking)
        // Linux FoundationNetworking lacks URLSession.bytes(for:); emit the completed payload as a chunk stream.
        let response = try await send(request)
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            if !response.data.isEmpty {
                continuation.yield(response.data)
            }
            continuation.finish()
        }
        return DeepSeekHTTPStreamResponse(statusCode: response.statusCode, headers: response.headers, chunks: stream)
        #else
        let (bytes, response) = try await session.bytes(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw DeepSeekError.invalidResponse("Missing HTTP stream response")
        }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            headers[String(describing: k)] = String(describing: v)
        }
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let reader = Task {
                do {
                    var lineBuffer = Data()
                    for try await byte in bytes {
                        if Task.isCancelled {
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                        lineBuffer.append(byte)
                        if byte == 0x0A || lineBuffer.count >= 4096 {
                            continuation.yield(lineBuffer)
                            lineBuffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !lineBuffer.isEmpty {
                        continuation.yield(lineBuffer)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                reader.cancel()
            }
        }
        return DeepSeekHTTPStreamResponse(statusCode: http.statusCode, headers: headers, chunks: stream)
        #endif
    }
}

#if !canImport(FoundationNetworking)
/// Production Apple URLSessionWebSocketTask transport for `wss://api.deepseek.com/v1/tools/tts`.
public final class URLSessionDeepSeekWebSocketTransport: DeepSeekWebSocketTransport, @unchecked Sendable {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration? = nil) {
        let config = configuration ?? {
            let c = URLSessionConfiguration.ephemeral
            c.urlCache = nil
            c.httpCookieAcceptPolicy = .never
            c.httpShouldSetCookies = false
            return c
        }()
        self.session = URLSession(configuration: config)
    }

    public func connect(url: URL, headers: [String: String]) async throws -> any DeepSeekWebSocketConnection {
        var request = URLRequest(url: url, timeoutInterval: 30)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let task = session.webSocketTask(with: request)
        task.resume()
        return URLSessionWebSocketConnectionAdapter(task: task)
    }
}

private final class URLSessionWebSocketConnectionAdapter: DeepSeekWebSocketConnection, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func send(_ message: DeepSeekWebSocketMessage) async throws {
        try Task.checkCancellation()
        switch message {
        case .text(let s):
            try await task.send(.string(s))
        case .binary(let data):
            try await task.send(.data(data))
        }
    }

    func receive() async throws -> DeepSeekWebSocketMessage {
        try Task.checkCancellation()
        let msg = try await task.receive()
        switch msg {
        case .string(let s):
            return .text(s)
        case .data(let d):
            return .binary(d)
        @unknown default:
            throw DeepSeekError.invalidResponse("Unknown WebSocket frame type")
        }
    }

    func close() async {
        task.cancel(with: .normalClosure, reason: nil)
    }
}
#else
/// Linux placeholder WebSocket transport (unit tests inject deterministic mock WebSocket transports).
public final class URLSessionDeepSeekWebSocketTransport: DeepSeekWebSocketTransport, Sendable {
    public init() {}
    public func connect(url: URL, headers: [String: String]) async throws -> any DeepSeekWebSocketConnection {
        throw DeepSeekError.networkFailure("Live WebSocket transport requires Apple URLSessionWebSocketTask")
    }
}
#endif
