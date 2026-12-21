import CellUse
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import SkydiveDeepSeek

// MARK: - Deterministic Virtual iPhone Executor & SSE Helpers

private actor VirtualPhoneExecutor: PhoneControlExecutor {
    struct ExecutedStep: Equatable, Sendable {
        let action: AgentToolAction
        let observationID: UUID
    }

    var executed: [ExecutedStep] = []
    var captureCount = 0
    var currentScreenLabel = "Skydive Listening"
    var outsideApp = false
    var staleOnObservationIDs: Set<UUID> = []
    var shouldAdvanceScreenPerAction = true
    var failNextAction = false
    var customActionDelayMs: Int = 0
    private let runID = UUID()
    private var captureCounter = 0

    func setScreen(_ label: String, outsideApp: Bool = true) {
        currentScreenLabel = label
        self.outsideApp = outsideApp
    }

    func markStale(_ frameID: UUID) {
        staleOnObservationIDs.insert(frameID)
    }

    func setShouldAdvanceScreen(_ value: Bool) {
        shouldAdvanceScreenPerAction = value
    }

    func setCustomActionDelay(ms: Int) {
        customActionDelayMs = ms
    }

    func captureFreshScreenshot(reason: String, waitForSettle: Bool) async throws -> ScreenCaptureObservation {
        try Task.checkCancellation()
        captureCount += 1
        captureCounter += 1
        let tag = shouldAdvanceScreenPerAction ? "\(currentScreenLabel)#\(captureCounter)" : currentScreenLabel
        let bytes = Data(("FAKEJPEG:\(tag)").utf8)
        return ScreenCaptureObservation(
            runID: runID,
            width: 1179,
            height: 2556,
            capturedAt: ProcessInfo.processInfo.systemUptime,
            imageData: bytes,
            mimeType: "image/jpeg",
            outsideApp: outsideApp
        )
    }

    func execute(_ action: AgentToolAction, boundTo observation: ScreenCaptureObservation) async throws -> PhoneControlExecutionOutcome {
        try Task.checkCancellation()
        if customActionDelayMs > 0 {
            try await Task.sleep(for: .milliseconds(customActionDelayMs))
        }
        try Task.checkCancellation()

        if failNextAction {
            failNextAction = false
            return PhoneControlExecutionOutcome(succeeded: false, detail: "Simulated transient touch failure")
        }

        executed.append(ExecutedStep(action: action, observationID: observation.frameID))

        switch action {
        case let .openApp(name):
            outsideApp = true
            currentScreenLabel = "App:\(name)"
            return PhoneControlExecutionOutcome(succeeded: true, detail: "Opened \(name)", navigationTriggered: true)
        case .pressHome:
            outsideApp = true
            currentScreenLabel = "HomeScreen"
            return PhoneControlExecutionOutcome(succeeded: true, detail: "Returned to Home Screen", navigationTriggered: true)
        case let .tap(x, y, desc, _):
            if shouldAdvanceScreenPerAction {
                currentScreenLabel = "\(currentScreenLabel)->tap(\(desc ?? "\(Int(x*100)),\(Int(y*100))"))"
            }
            return PhoneControlExecutionOutcome(succeeded: true, detail: "Tapped \(desc ?? "target")", navigationTriggered: true)
        case let .scroll(dir, mag):
            if shouldAdvanceScreenPerAction {
                currentScreenLabel = "\(currentScreenLabel)->scroll(\(dir.rawValue):\(mag.rawValue))"
            }
            return PhoneControlExecutionOutcome(succeeded: true, detail: "Scrolled \(dir.rawValue)", navigationTriggered: true)
        case let .swipe(_, _, _, _, _, desc):
            if shouldAdvanceScreenPerAction {
                currentScreenLabel = "\(currentScreenLabel)->swipe(\(desc ?? "gesture"))"
            }
            return PhoneControlExecutionOutcome(succeeded: true, detail: "Swiped", navigationTriggered: true)
        case let .typeText(text, _):
            if shouldAdvanceScreenPerAction {
                currentScreenLabel = "\(currentScreenLabel)->typed(\(text))"
            }
            return PhoneControlExecutionOutcome(succeeded: true, detail: "Typed text")
        default:
            return PhoneControlExecutionOutcome(succeeded: true, detail: "OK")
        }
    }

    func isFrameStillValid(_ observation: ScreenCaptureObservation) async -> Bool {
        !staleOnObservationIDs.contains(observation.frameID)
    }
}

/// Builds a standards-compliant DeepSeek SSE response body for tool calls or final text.
private func makeSSEStream(
    statusCode: Int = 200,
    reasoning: String? = nil,
    content: String? = nil,
    toolCalls: [(id: String, name: String, arguments: String)] = [],
    promptTokens: Int = 500,
    completionTokens: Int = 40
) -> DeepSeekHTTPStreamResponse {
    var lines: [String] = [": keep-alive"]
    if let reasoning {
        let escaped = escapeJSON(reasoning)
        lines.append("data: {\"id\":\"cmpl_test\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"\(escaped)\"}}]}")
    }
    if let content {
        let escaped = escapeJSON(content)
        lines.append("data: {\"id\":\"cmpl_test\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\(escaped)\"}}]}")
    }
    for (idx, tc) in toolCalls.enumerated() {
        let args = escapeJSON(tc.arguments)
        lines.append("data: {\"id\":\"cmpl_test\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":\(idx),\"id\":\"\(tc.id)\",\"type\":\"function\",\"function\":{\"name\":\"\(tc.name)\",\"arguments\":\"\(args)\"}}]}}]}")
    }
    let finishReason = toolCalls.isEmpty ? "stop" : "tool_calls"
    lines.append("data: {\"id\":\"cmpl_test\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"\(finishReason)\"}],\"usage\":{\"prompt_tokens\":\(promptTokens),\"completion_tokens\":\(completionTokens),\"total_tokens\":\(promptTokens + completionTokens),\"prompt_cache_hit_tokens\":200,\"prompt_cache_miss_tokens\":\(max(0, promptTokens - 200))}}")
    lines.append("data: [DONE]")
    let payload = Data((lines.joined(separator: "\n") + "\n").utf8)

    let stream = AsyncThrowingStream<Data, Error> { continuation in
        continuation.yield(payload)
        continuation.finish()
    }
    return DeepSeekHTTPStreamResponse(statusCode: statusCode, headers: ["Content-Type": "text/event-stream"], chunks: stream)
}

private func escapeJSON(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
}

private func decodeRequestMessages(_ request: URLRequest) throws -> [[String: Any]] {
    let body = try #require(request.httpBody)
    let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    return try #require(root["messages"] as? [[String: Any]])
}

// MARK: - 1. Opening Calculator and Completing a Calculation (7 + 5 = 12)

@Test func workflowOpenCalculatorAndCompleteCalculation() async throws {
    let transport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(reasoning: "Open Calculator first.", toolCalls: [("c1", "open_app", "{\"app_name\":\"Calculator\"}")]) },
        { _ in makeSSEStream(reasoning: "Tap 7.", toolCalls: [("c2", "tap", "{\"x\":0.16,\"y\":0.62,\"target_description\":\"7\"}")]) },
        { _ in makeSSEStream(reasoning: "Tap +.", toolCalls: [("c3", "tap", "{\"x\":0.84,\"y\":0.78,\"target_description\":\"plus\"}")]) },
        { _ in makeSSEStream(reasoning: "Tap 5.", toolCalls: [("c4", "tap", "{\"x\":0.38,\"y\":0.70,\"target_description\":\"5\"}")]) },
        { _ in makeSSEStream(reasoning: "Tap =.", toolCalls: [("c5", "tap", "{\"x\":0.84,\"y\":0.86,\"target_description\":\"equals\"}")]) },
        { req in
            // Verify every prior assistant message preserved reasoning_content (DeepSeek Thinking Mode requirement)!
            let msgs = try decodeRequestMessages(req)
            let assistants = msgs.filter { $0["role"] as? String == "assistant" }
            #expect(assistants.count == 5)
            #expect(assistants.allSatisfy { ($0["reasoning_content"] as? String)?.isEmpty == false })
            return makeSSEStream(reasoning: "Display shows 12.", toolCalls: [("c6", "finish_task", "{\"summary\":\"7 plus 5 equals 12.\",\"speak\":true}")])
        }
    ])

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-only" }, http: transport, sleep: { _ in })
    let phone = VirtualPhoneExecutor()
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    let summary = try await session.runInstruction("Open Calculator and calculate 7 plus 5")
    #expect(summary.completed)
    #expect(summary.actionsSucceeded == 5)
    #expect(summary.finalMessage == "7 plus 5 equals 12.")

    let steps = await phone.executed
    #expect(steps.map(\.action.toolName) == ["open_app", "tap", "tap", "tap", "tap"])
    // Every action must be bound to a distinct fresh screenshot observation!
    #expect(Set(steps.map(\.observationID)).count == 5)
}

// MARK: - 2. Opening Spotify and Navigating to Your Library

@Test func workflowOpenSpotifyAndNavigateToYourLibrary() async throws {
    let transport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(reasoning: "Launch Spotify.", toolCalls: [("s1", "open_app", "{\"app_name\":\"Spotify\"}")]) },
        { _ in makeSSEStream(reasoning: "Tap Your Library tab at bottom right.", toolCalls: [("s2", "tap", "{\"x\":0.83,\"y\":0.92,\"target_description\":\"Your Library tab\"}")]) },
        { _ in makeSSEStream(reasoning: "Verified Your Library is visible.", toolCalls: [("s3", "finish_task", "{}")]) }
    ])

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-only" }, http: transport, sleep: { _ in })
    let phone = VirtualPhoneExecutor()
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    let summary = try await session.runInstruction("Open Spotify and go to Your Library")
    #expect(summary.completed)
    #expect(summary.actionsSucceeded == 2)
    let steps = await phone.executed
    #expect(steps[0].action == .openApp(appName: "Spotify"))
    #expect(steps[1].action == .tap(x: 0.83, y: 0.92, targetDescription: "Your Library tab", sensitive: false))
}

// MARK: - 3. Navigating Settings

@Test func workflowNavigateSettings() async throws {
    let transport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(reasoning: "Open Settings.", toolCalls: [("st1", "open_app", "{\"app_name\":\"Settings\"}")]) },
        { _ in makeSSEStream(reasoning: "Scroll down to find General.", toolCalls: [("st2", "scroll", "{\"direction\":\"down\",\"magnitude\":\"normal\"}")]) },
        { _ in makeSSEStream(reasoning: "Tap General.", toolCalls: [("st3", "tap", "{\"x\":0.45,\"y\":0.52,\"target_description\":\"General\"}")]) },
        { _ in makeSSEStream(reasoning: "Tap About.", toolCalls: [("st4", "tap", "{\"x\":0.45,\"y\":0.22,\"target_description\":\"About\"}")]) },
        { _ in makeSSEStream(reasoning: "Settings > General > About is open.", toolCalls: [("st5", "finish_task", "{\"summary\":\"Opened Settings About.\"}")]) }
    ])

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-only" }, http: transport, sleep: { _ in })
    let phone = VirtualPhoneExecutor()
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    let summary = try await session.runInstruction("Open Settings and go to General then About")
    #expect(summary.completed)
    #expect(summary.actionsSucceeded == 4)
    let steps = await phone.executed
    #expect(steps.map(\.action.toolName) == ["open_app", "scroll", "tap", "tap"])
}

// MARK: - 4. Scrolling Applications & Calibrated Mapping

@Test func workflowScrollingApplicationsAndCalibratedGeometry() async throws {
    let transport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(reasoning: "Scroll far down.", toolCalls: [("sc1", "scroll", "{\"direction\":\"down\",\"magnitude\":\"far\"}")]) },
        { _ in makeSSEStream(reasoning: "Fine scroll up.", toolCalls: [("sc2", "scroll", "{\"direction\":\"up\",\"magnitude\":\"fine\"}")]) },
        { _ in makeSSEStream(reasoning: "Done scrolling.", toolCalls: [("sc3", "finish_task", "{}")]) }
    ])

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-only" }, http: transport, sleep: { _ in })
    let phone = VirtualPhoneExecutor()
    await phone.setScreen("App:NewsFeed", outsideApp: true)
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    let summary = try await session.runInstruction("Scroll down a lot then nudge back up")
    #expect(summary.completed)
    let steps = await phone.executed
    #expect(steps.count == 2)

    guard case let .swipe(fx, fy, tx, ty, dur)? = steps[0].action.toPhoneAction() else {
        Issue.record("Expected swipe from scroll down")
        return
    }
    #expect(fx == 0.5 && tx == 0.5 && abs((fy - ty) - 0.64) < 0.001 && dur == 0.30)

    guard case let .swipe(_, fy2, _, ty2, _)? = steps[1].action.toPhoneAction() else {
        Issue.record("Expected swipe from scroll up")
        return
    }
    #expect(abs((ty2 - fy2) - 0.08) < 0.001)
}

// MARK: - 5. Entering Text into a Notes Draft

@Test func workflowEnterTextIntoNotesDraft() async throws {
    let transport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(reasoning: "Open Notes.", toolCalls: [("n1", "open_app", "{\"app_name\":\"Notes\"}")]) },
        { _ in makeSSEStream(reasoning: "Tap New Note button.", toolCalls: [("n2", "tap", "{\"x\":0.90,\"y\":0.92,\"target_description\":\"Compose note\"}")]) },
        { _ in makeSSEStream(reasoning: "Type grocery reminder.", toolCalls: [("n3", "type_text", "{\"text\":\"Buy coffee and oat milk\"}")]) },
        { _ in makeSSEStream(reasoning: "Verified text appears in Notes draft.", toolCalls: [("n4", "finish_task", "{\"summary\":\"Added your note.\"}")]) }
    ])

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-only" }, http: transport, sleep: { _ in })
    let phone = VirtualPhoneExecutor()
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    let summary = try await session.runInstruction("Open Notes and write Buy coffee and oat milk")
    #expect(summary.completed)
    let steps = await phone.executed
    #expect(steps.map(\.action.toolName) == ["open_app", "tap", "type_text"])
    #expect(steps[2].action == .typeText(text: "Buy coffee and oat milk", sensitive: false))
}

// MARK: - 6. Understanding Screenshots and Answering Questions (Zero UI Input)

@Test func workflowUnderstandScreenshotAndAnswerQuestion() async throws {
    let transport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(reasoning: "Reading weather widget on screen.", toolCalls: [("q1", "respond", "{\"message\":\"72°F and sunny in San Francisco.\",\"speak\":true}")]) }
    ])

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-only" }, http: transport, sleep: { _ in })
    let phone = VirtualPhoneExecutor()
    await phone.setScreen("Weather:72F_Sunny", outsideApp: true)
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    actor ReplyBox {
        var replies: [(String, Bool)] = []
        func add(_ t: String, _ s: Bool) { replies.append((t, s)) }
    }
    let replyBox = ReplyBox()

    let summary = try await session.runInstruction("What is the weather shown on my screen?") { event in
        if case let .reply(text, speak) = event {
            await replyBox.add(text, speak)
        }
    }

    #expect(summary.completed)
    #expect(summary.actionsAttempted == 0)
    let replies = await replyBox.replies
    #expect(replies.count == 1)
    #expect(replies[0].0 == "72°F and sunny in San Francisco.")
    #expect(replies[0].1 == true)
    #expect(await phone.executed.isEmpty)
}

// MARK: - 7. Completing Multi-Step Voice Instructions (ASR -> Autonomous Session -> TTS)

@Test func workflowMultiStepVoiceInstructionEndToEnd() async throws {
    let wav = WAVEncoder.encodeMono16BitPCM(samples: [Int16](repeating: 2500, count: 16_000), sampleRate: 16_000)
    let transport = MockHTTPTransport(
        handlers: [
            { req in
                #expect(req.url?.absoluteString == "https://api.deepseek.com/v1/tools/asr")
                return DeepSeekHTTPResponse(
                    statusCode: 200,
                    data: Data("{\"request_id\":\"asr_voice\",\"text\":\"Go home, open Clock, and tell me the next alarm\",\"duration_ms\":2300}".utf8)
                )
            }
        ],
        streamHandlers: [
            { _ in makeSSEStream(reasoning: "Press Home.", toolCalls: [("v1", "press_home", "{}")]) },
            { _ in makeSSEStream(reasoning: "Open Clock.", toolCalls: [("v2", "open_app", "{\"app_name\":\"Clock\"}")]) },
            { _ in makeSSEStream(reasoning: "Next alarm is 7:00 AM.", toolCalls: [("v3", "finish_task", "{\"summary\":\"Next alarm is 7:00 AM.\",\"speak\":true}")]) }
        ]
    )

    let ttsConn = MockWebSocketConnection(incoming: [
        .binary(Data([0x10, 0x00, 0x20, 0x00])),
        .text("{\"event\":\"finish\",\"code\":\"success\",\"message\":\"ok\"}")
    ])
    let wsTransport = MockWebSocketTransport(connection: ttsConn)

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-only" }, http: transport, webSocket: wsTransport, sleep: { _ in })
    let phone = VirtualPhoneExecutor()
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    // 1. Transcribe spoken utterance via DeepSeek ASR
    let asr = try await client.transcribeAudio(wavData: wav)
    // 2. Execute multi-step instruction autonomously
    let summary = try await session.runInstruction(asr.text)
    #expect(summary.completed)
    #expect(summary.actionsSucceeded == 2)
    let reply = try #require(summary.finalMessage)
    #expect(reply == "Next alarm is 7:00 AM.")

    // 3. Speak final response via DeepSeek WebSocket TTS
    let (chunks, sink) = AsyncStream<String>.makeStream()
    sink.yield(reply)
    sink.finish()
    actor AudioCounter { var bytes = 0; func add(_ n: Int) { bytes += n } }
    let audioCounter = AudioCounter()
    try await client.streamSpeechWebSocket(textChunks: chunks, voice: .stella) { data in
        await audioCounter.add(data.count)
    }
    #expect(await audioCounter.bytes == 4)
}

// MARK: - 8. Cancelling an Active Task

@Test func workflowCancelActiveTaskStopsPendingWorkImmediately() async throws {
    let transport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(reasoning: "Step 1 tap.", toolCalls: [("x1", "tap", "{\"x\":0.5,\"y\":0.5}")]) },
        { _ in
            try await Task.sleep(for: .seconds(5))
            return makeSSEStream(toolCalls: [("x2", "tap", "{\"x\":0.5,\"y\":0.6}")])
        }
    ])

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-only" }, http: transport, sleep: { _ in })
    let phone = VirtualPhoneExecutor()
    await phone.setScreen("ActiveApp", outsideApp: true)
    await phone.setCustomActionDelay(ms: 80)
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    let running = Task {
        try await session.runInstruction("Keep tapping through screens")
    }
    try await Task.sleep(for: .milliseconds(160))
    running.cancel()

    do {
        _ = try await running.value
        Issue.record("Expected cancellation error")
    } catch is CancellationError {
        // Expected cancellation
    } catch let error as DeepSeekError where error == .cancelled {
        // Also expected cancellation mapping
    } catch {
        Issue.record("Unexpected error on cancel: \(error)")
    }

    let steps = await phone.executed
    #expect(steps.count <= 1)
}

// MARK: - 9. Recovering from Network Failures

@Test func workflowRecoverFromTransientNetworkFailures() async throws {
    let transport = MockHTTPTransport(streamHandlers: [
        { _ in throw URLError(.networkConnectionLost) },
        { _ in DeepSeekHTTPStreamResponse(statusCode: 503, chunks: AsyncThrowingStream { $0.yield(Data("{\"error\":{\"message\":\"overloaded\"}}".utf8)); $0.finish() }) },
        { _ in makeSSEStream(reasoning: "Recovered after retry.", toolCalls: [("r1", "finish_task", "{\"summary\":\"Back online.\"}")]) }
    ])

    let client = DeepSeekAPIClient(
        configuration: DeepSeekConfiguration(maxRetries: 2),
        apiKeyProvider: { "sk-deepseek-only" },
        http: transport,
        sleep: { _ in }
    )
    let phone = VirtualPhoneExecutor()
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    let summary = try await session.runInstruction("Check my screen")
    #expect(summary.completed)
    #expect(summary.finalMessage == "Back online.")
    #expect(await transport.recordedRequests.count == 3)
}

// MARK: - 10. Rejecting Invalid API Responses & Invalid Tool Arguments

@Test func workflowRejectInvalidAPIResponsesAndMalformedToolCalls() async throws {
    // Part A: Malformed SSE JSON stream throws invalidResponse without crashing or delivering input.
    let badSSE = AsyncThrowingStream<Data, Error> { continuation in
        continuation.yield(Data("data: {broken json\n".utf8))
        continuation.finish()
    }
    let badTransport = MockHTTPTransport(streamHandlers: [
        { _ in DeepSeekHTTPStreamResponse(statusCode: 200, chunks: badSSE) }
    ])
    let badClient = DeepSeekAPIClient(configuration: DeepSeekConfiguration(maxRetries: 0), apiKeyProvider: { "sk-test" }, http: badTransport)
    let phoneA = VirtualPhoneExecutor()
    let sessionA = DeepSeekAutonomousSession(client: badClient, executor: phoneA)

    do {
        _ = try await sessionA.runInstruction("Tap something")
        Issue.record("Expected invalidResponse error")
    } catch let error as DeepSeekError {
        if case .invalidResponse = error {} else { Issue.record("Expected invalidResponse, got \(error)") }
    }
    #expect(await phoneA.executed.isEmpty)

    // Part B: Out-of-bounds tap coordinates and non-ASCII text are rejected by PhoneToolSchema and fed back safely.
    let selfCorrectTransport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(toolCalls: [("bad1", "tap", "{\"x\":1.5,\"y\":0.5}")]) },
        { _ in makeSSEStream(toolCalls: [("bad2", "type_text", "{\"text\":\"hello\\nworld\"}")]) },
        { _ in makeSSEStream(toolCalls: [("ok1", "finish_task", "{\"summary\":\"Recovered from invalid tool call.\"}")]) }
    ])
    let clientB = DeepSeekAPIClient(apiKeyProvider: { "sk-test" }, http: selfCorrectTransport)
    let phoneB = VirtualPhoneExecutor()
    let sessionB = DeepSeekAutonomousSession(client: clientB, executor: phoneB)

    let summaryB = try await sessionB.runInstruction("Test validation")
    #expect(summaryB.completed)
    #expect(await phoneB.executed.isEmpty)
}

// MARK: - 11. Preventing Stale-Screen Actions & Enforcing Single Action Per Screenshot

@Test func workflowPreventStaleScreenActionsAndParallelStateMutations() async throws {
    // Part A: Parallel state-changing tool calls against ONE screenshot — only the first executes!
    let parallelTransport = MockHTTPTransport(streamHandlers: [
        { _ in
            makeSSEStream(
                reasoning: "Try tapping twice.",
                toolCalls: [
                    ("p1", "tap", "{\"x\":0.2,\"y\":0.5,\"target_description\":\"first\"}"),
                    ("p2", "tap", "{\"x\":0.8,\"y\":0.5,\"target_description\":\"second_must_defer\"}")
                ]
            )
        },
        { req in
            // Verify BOTH tool_call_ids (p1 and p2) have matching tool result messages!
            let msgs = try decodeRequestMessages(req)
            let toolIDs = msgs.filter { $0["role"] as? String == "tool" }.compactMap { $0["tool_call_id"] as? String }
            #expect(toolIDs.contains("p1"))
            #expect(toolIDs.contains("p2"))
            return makeSSEStream(toolCalls: [("p3", "finish_task", "{}")])
        }
    ])

    let clientA = DeepSeekAPIClient(apiKeyProvider: { "sk-test" }, http: parallelTransport)
    let phoneA = VirtualPhoneExecutor()
    await phoneA.setScreen("App", outsideApp: true)
    let sessionA = DeepSeekAutonomousSession(client: clientA, executor: phoneA)

    let summaryA = try await sessionA.runInstruction("Tap button")
    #expect(summaryA.completed)
    let stepsA = await phoneA.executed
    #expect(stepsA.count == 1)
    #expect(stepsA[0].action == .tap(x: 0.2, y: 0.5, targetDescription: "first", sensitive: false))

    // Part B: Stale frame age rejects execution even when model returns a valid tap!
    actor AlwaysStaleExecutor: PhoneControlExecutor {
        var executedCount = 0
        func captureFreshScreenshot(reason: String, waitForSettle: Bool) async throws -> ScreenCaptureObservation {
            ScreenCaptureObservation(runID: UUID(), width: 1179, height: 2556, capturedAt: 0, imageData: Data([1, 2, 3]))
        }
        func execute(_ action: AgentToolAction, boundTo observation: ScreenCaptureObservation) async throws -> PhoneControlExecutionOutcome {
            executedCount += 1
            return PhoneControlExecutionOutcome(succeeded: true, detail: "Should never run")
        }
        func isFrameStillValid(_ observation: ScreenCaptureObservation) async -> Bool { false }
    }

    let staleTransport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(toolCalls: [("st1", "tap", "{\"x\":0.5,\"y\":0.5}")]) },
        { _ in makeSSEStream(toolCalls: [("st2", "finish_task", "{\"summary\":\"Stopped due to stale screen.\"}")]) }
    ])
    let clientB = DeepSeekAPIClient(apiKeyProvider: { "sk-test" }, http: staleTransport)
    let stalePhone = AlwaysStaleExecutor()
    let sessionB = DeepSeekAutonomousSession(client: clientB, executor: stalePhone)
    _ = try await sessionB.runInstruction("Tap center")
    #expect(await stalePhone.executedCount == 0)
}

// MARK: - 12. Operating Without an OpenAI Account + Sensitive Action Confirmation + Loop Guard

@Test func workflowSensitiveConfirmationLoopGuardAndNoOpenAIDependency() async throws {
    // Verify sensitive financial/destructive action pauses for explicit confirmation and only runs after approval.
    let confirmTransport = MockHTTPTransport(streamHandlers: [
        { req in
            // Confirm requests go strictly to api.deepseek.com with no OpenAI hosts or ChatGPT headers!
            #expect(req.url?.host == "api.deepseek.com")
            #expect(req.value(forHTTPHeaderField: "ChatGPT-Account-Id") == nil)
            return makeSSEStream(
                reasoning: "Tapping Pay Now button.",
                toolCalls: [("pay1", "tap", "{\"x\":0.5,\"y\":0.85,\"target_description\":\"Pay Now ($49.99)\",\"sensitive\":true}")]
            )
        },
        { _ in
            makeSSEStream(reasoning: "Payment completed after user confirmed.", toolCalls: [("pay2", "finish_task", "{\"summary\":\"Done.\"}")])
        }
    ])

    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-standalone" }, http: confirmTransport)
    let phone = VirtualPhoneExecutor()
    await phone.setScreen("Checkout", outsideApp: true)
    let session = DeepSeekAutonomousSession(client: client, executor: phone)

    let paused = try await session.runInstruction("Complete the checkout")
    #expect(!paused.completed)
    #expect(paused.stopReason == "confirmationRequired")
    #expect(paused.pendingConfirmation != nil)
    // Must NOT have tapped yet!
    #expect(await phone.executed.isEmpty)

    // Now user explicitly approves!
    let resumed = try await session.respondToConfirmation(approved: true)
    #expect(resumed.completed)
    #expect(await phone.executed.count == 1)

    // Verify LoopGuard stops repeated identical taps on an unchanged screen.
    let loopTransport = MockHTTPTransport(streamHandlers: [
        { _ in makeSSEStream(toolCalls: [("l1", "tap", "{\"x\":0.5,\"y\":0.5}")]) },
        { _ in makeSSEStream(toolCalls: [("l2", "tap", "{\"x\":0.5,\"y\":0.5}")]) },
        { _ in makeSSEStream(toolCalls: [("l3", "tap", "{\"x\":0.5,\"y\":0.5}")]) }
    ])
    let loopClient = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-standalone" }, http: loopTransport)
    let frozenPhone = VirtualPhoneExecutor()
    await frozenPhone.setScreen("FrozenScreen", outsideApp: true)
    await frozenPhone.setShouldAdvanceScreen(false)
    let loopSession = DeepSeekAutonomousSession(client: loopClient, executor: frozenPhone)

    let loopSummary = try await loopSession.runInstruction("Tap the stuck button")
    #expect(!loopSummary.completed)
    #expect(loopSummary.stopReason == "loopDetected")
    #expect(await frozenPhone.executed.count == 2)
}

// MARK: - 13. DeepSeekPhoneAgent Driving CellUse.PhoneActionRunner (>3 Actions + PressHome)

@Test func deepSeekPhoneAgentDrivesPhoneActionRunnerMultiStepBeyondThreeActions() async throws {
    let responses: [String] = [
        "{\"id\":\"r1\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"reasoning_content\":\"Home first\",\"tool_calls\":[{\"id\":\"tc1\",\"type\":\"function\",\"function\":{\"name\":\"press_home\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}",
        "{\"id\":\"r2\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"reasoning_content\":\"Tap 1\",\"tool_calls\":[{\"id\":\"tc2\",\"type\":\"function\",\"function\":{\"name\":\"tap\",\"arguments\":\"{\\\"x\\\":0.2,\\\"y\\\":0.5}\"}}]},\"finish_reason\":\"tool_calls\"}]}",
        "{\"id\":\"r3\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"reasoning_content\":\"Scroll\",\"tool_calls\":[{\"id\":\"tc3\",\"type\":\"function\",\"function\":{\"name\":\"scroll\",\"arguments\":\"{\\\"direction\\\":\\\"down\\\",\\\"magnitude\\\":\\\"normal\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}",
        "{\"id\":\"r4\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"reasoning_content\":\"Type\",\"tool_calls\":[{\"id\":\"tc4\",\"type\":\"function\",\"function\":{\"name\":\"type_text\",\"arguments\":\"{\\\"text\\\":\\\"DeepSeek\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}",
        "{\"id\":\"r5\",\"model\":\"deepseek-flash\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"reasoning_content\":\"Done\",\"tool_calls\":[{\"id\":\"tc5\",\"type\":\"function\",\"function\":{\"name\":\"finish_task\",\"arguments\":\"{\\\"summary\\\":\\\"Completed 4 actions\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}"
    ]

    let transport = MockHTTPTransport(handlers: responses.map { json in
        { _ in DeepSeekHTTPResponse(statusCode: 200, data: Data(json.utf8)) }
    })
    let client = DeepSeekAPIClient(apiKeyProvider: { "sk-deepseek-runner" }, http: transport)
    let agent = DeepSeekPhoneAgent(client: client, goal: "Run 4-step workflow", maximumActions: 10, effort: .low)

    var config = PhoneActionRunner.Configuration()
    config.initialDelay = 1
    config.requiredFrames = 1
    config.afterTapDelay = 0.5
    config.runTimeout = 60
    config.decisionTimeout = 15
    config.maximumDecisionFrameAge = 15
    var runner = PhoneActionRunner(configuration: config)
    runner.start(at: 0)

    var t = 1.0
    for step in 0..<5 {
        let frame = PhoneFrame(runID: runner.snapshot.runID, width: 1179, height: 2556, capturedAt: t, portrait: true)
        let offered = runner.offer(frame, inputReady: true, now: t)
        #expect(offered)
        let obs = PhoneObservation(
            frame: frame,
            screenshotPNG: Data("PNG-\(step)".utf8),
            decisionIndex: step,
            acceptedTapCount: runner.snapshot.acceptedTapCount,
            acceptedInputCount: runner.snapshot.acceptedInputCount
        )
        let decision = try await agent.nextAction(for: obs)
        t += 0.2
        let command = runner.resolve(decision, now: t)
        if step < 4 {
            let cmd = try #require(command)
            runner.acknowledge(command: cmd.id, accepted: true, now: t + 0.05)
        } else {
            #expect(command == nil)
        }
        t += 1.0
    }

    #expect(runner.snapshot.status == .completed)
    #expect(runner.snapshot.acceptedInputCount == 4)
    #expect(runner.snapshot.observations.map(\.actionKind) == ["pressHome", "tap", "swipe", "typeText", "finish"])
}
