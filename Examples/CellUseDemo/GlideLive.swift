import AVFoundation
import CellUse
import CellUseRuntime
import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia
import Foundation
import SkydiveDeepSeek
import UIKit
import UserNotifications

/// Standalone DeepSeek-powered live voice + autonomous screenshot-driven iPhone assistant session.
///
/// Architecture:
/// - Zero WebRTC or OpenAI dependencies.
/// - Runs 100% on-device after initial pairing, talking directly to official DeepSeek V4.1-Flash-1214 APIs.
/// - Never uploads screenshots when idle; captures, settles, compresses (JPEG), and uploads only during active tasks.
/// - Reuses Skydive's native DeviceHub screenshots, HID delivery (`PhoneInputDelivery`), `PairedLauncher`,
///   `SkydiveRenderer` frame deduplication & scroll-settling, `NavigationFeedback`, `SessionActivity` (Dynamic Island),
///   `ReplyInbox`, and `GlideDiagnostics`.
@MainActor @Observable final class GlideLive {
    private(set) var active = false
    private(set) var connected = false
    private(set) var paused = false
    private(set) var needsUnmute = false
    private(set) var message = ""
    private(set) var note: SessionNote?
    private(set) var phase: AssistantSessionPhase = .idle
    private(set) var pendingConfirmation: PendingConfirmationAction?
    private(set) var lastTranscript = ""
    private(set) var sessionUsage = DeepSeekUsageLedger()
    private(set) var inputs = 0
    private(set) var failedInputs = 0
    private(set) var audioReady = false
    private(set) var quietInput = false
    private(set) var issue: ControlIssue? {
        didSet { activity.setIssue(issue) }
    }

    var streaming: Bool { connected && armed }
    var isTaskRunning: Bool { activeTask != nil }

    @ObservationIgnored let diagnostics = GlideDiagnostics()
    @ObservationIgnored private let voice = DeepSeekVoiceEngine()
    @ObservationIgnored private let activity = SessionActivity()
    @ObservationIgnored private let frameGate = SignalGate()
    @ObservationIgnored private let launcher = PairedLauncher()

    @ObservationIgnored private var apiClient: DeepSeekAPIClient?
    @ObservationIgnored private var agentSession: DeepSeekAutonomousSession?
    @ObservationIgnored private weak var accountRef: GlideAccount?
    @ObservationIgnored private weak var frameModel: ProbeModel?
    @ObservationIgnored private var device: DeviceSession?

    @ObservationIgnored private var renderer: SkydiveRenderer?
    @ObservationIgnored private var feedback = NavigationFeedback()
    @ObservationIgnored private var failedLaunches = Set<QuickLaunch>()
    @ObservationIgnored private var originalSize = CGSize.zero
    @ObservationIgnored private var settledFrame: RemoteDisplayFrame?
    @ObservationIgnored private var settledFrameTime = Date.distantPast
    @ObservationIgnored private var lastAction = Date.distantPast
    @ObservationIgnored private var shareAfter = Date.distantFuture
    @ObservationIgnored private var armed = false
    @ObservationIgnored private var leftApp = false
    @ObservationIgnored private var scrollInFlight = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var transition = UUID()
    @ObservationIgnored private var origin = 0.0

    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var frameMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var voiceSyncTask: Task<Void, Never>?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var noteExpiry: Task<Void, Never>?
    @ObservationIgnored private var lastHelp: (text: String, time: Double)?
    @ObservationIgnored private var lastReplyAt = -Double.infinity
    @ObservationIgnored private var settledWaiters: [UUID: CheckedContinuation<RemoteDisplayFrame, Error>] = [:]

    // MARK: - Session Start / Pause / Resume / Stop

    func start(_ model: ProbeModel, _ account: GlideAccount, tappedAt: Double) {
        guard !active else { return }
        guard account.hasAPIKey else {
            message = "Add your DeepSeek API key in Settings first."
            return
        }
        guard model.canArmControlDemo, let session = model.session,
              let frame = model.latestFrame, frame.image.height > frame.image.width else {
            message = "Connect your iPhone in portrait first."
            return
        }

        active = true
        connected = false
        paused = false
        needsUnmute = false
        armed = false
        leftApp = false
        message = "Starting DeepSeek session…"
        phase = .idle
        pendingConfirmation = nil
        lastTranscript = ""
        sessionUsage = DeepSeekUsageLedger()
        inputs = 0
        failedInputs = 0
        audioReady = false
        quietInput = false
        issue = nil
        failedLaunches.removeAll()

        device = session
        frameModel = model
        accountRef = account
        origin = ProcessInfo.processInfo.systemUptime
        settledFrame = frame
        settledFrameTime = frame.metadata.receivedAt
        lastAction = .distantPast
        shareAfter = Date()
        originalSize = CGSize(width: frame.image.width, height: frame.image.height)
        feedback = NavigationFeedback()

        let renderWidth = ScreenshotEncoder.targetMaxWidth
        let safeWidth = max(1.0, originalSize.width)
        let renderHeight = max(2, 2 * Int((Double(renderWidth) * originalSize.height / safeWidth / 2.0).rounded()))
        renderer = SkydiveRenderer(width: renderWidth, height: renderHeight)

        let client = account.makeAPIClient()
        apiClient = client

        let launchDisabled = UserDefaults.standard.bool(forKey: "launch.disabled")
        let pairedApps = (!launchDisabled && skydive_launch_available()) ? ["Clock", "Spotify", "Apple Maps"] : []
        let executor = LivePhoneExecutor(owner: self)
        agentSession = DeepSeekAutonomousSession(
            client: client,
            executor: executor,
            budget: account.makeTaskBudget(),
            pairedLaunchApps: pairedApps
        )

        voice.configure(client: client, configuration: account.makeVoiceConfiguration())
        wireVoiceCallbacks(generationID: generation)

        diagnostics.start(at: origin, tappedAt: tappedAt)
        let sessionGen = generation

        runTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.voice.start()
                try Task.checkCancellation()
                guard self.generation == sessionGen else { return }

                self.activity.setBackgrounded(self.leftApp)
                self.activity.start()
                self.diagnostics.connected()
                self.connected = true
                self.armed = true
                self.phase = .listening
                self.diagnostics.sharing(true)
                self.activity.update(.sharing)
                self.activity.follow(self.voice.audio)
                self.message = "What would you like to do?"

                self.startFrameMonitor(model: model, generationID: sessionGen)
                self.startVoiceStateSync(generationID: sessionGen)
            } catch is CancellationError {
                return
            } catch {
                if self.generation == sessionGen {
                    self.stop(error.localizedDescription, .connectionFailed)
                }
            }
        }
    }

    func pause() {
        guard streaming else { return }
        interruptCurrentTask(silent: true)
        launcher.cancelLaunch()
        transition = UUID()
        armed = false
        paused = true
        phase = .paused
        frameGate.signal()
        shareAfter = .distantFuture
        settledFrameTime = .distantPast
        audioReady = false
        quietInput = false
        voice.pause()
        recordAudioInputDiagnostics()
        diagnostics.sharing(false)
        clearNotes()
        issue = nil
        activity.update(.paused)
        message = "Your screen and microphone are paused."
    }

    func resumeFromButton(_ model: ProbeModel) {
        guard paused else { return }
        if needsUnmute {
            do { try AVAudioApplication.shared.setInputMuted(false) }
            catch { message = "Couldn’t unmute Skydive."; return }
        }
        resume(model)
    }

    func resume(_ model: ProbeModel) {
        guard connected, !leftApp, !armed, !model.backgrounded,
              let device, model.session?.id == device.id else { return }
        transition = UUID()
        needsUnmute = false
        paused = false
        armed = true
        shareAfter = Date()
        settledFrameTime = .distantPast
        do {
            try voice.resume()
        } catch {
            stop(error.localizedDescription, .connectionFailed)
            return
        }
        diagnostics.sharing(true)
        issue = nil
        phase = .listening
        activity.ensureActive()
        activity.update(.sharing)
        activity.follow(voice.audio)
        message = "Listening…"
    }

    func background(_ value: Bool) {
        guard active, leftApp != value else { return }
        leftApp = value
        activity.setBackgrounded(value)
        guard connected else {
            if value { stop("Stay in Skydive while the session starts.", .setupInterrupted) }
            return
        }
        transition = UUID()
        frameGate.signal()
        if armed {
            shareAfter = Date().addingTimeInterval(0.25)
        }
        // If the 120s native capture session expired while backgrounded, auto-reconnect on return to Skydive.
        if !value, let model = frameModel, model.session == nil || model.session?.id != device?.id {
            let gen = generation
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                _ = await self.attemptDeviceReconnect(model: model, generationID: gen)
            }
        }
    }

    /// Cancels only the active DeepSeek request, TTS playback, and queued actions while staying connected.
    func interruptCurrentTask(silent: Bool = false) {
        activeTask?.cancel()
        activeTask = nil
        launcher.cancelLaunch()
        voice.cancelSpeechPlayback()
        if let device {
            Task { try? await device.command(.releaseAllInput) }
        }
        failPendingFrameWaiters(CancellationError())
        if connected && armed {
            phase = .listening
            activity.update(.sharing)
            if !silent {
                message = "Stopped current task. Listening…"
            }
        }
    }

    func stop(_ reason: String = "Session ended.", _ end: GlideReport.End = .stopped) {
        guard active else { return }
        let finishingAccount = accountRef
        let finishingClient = apiClient
        let currentUsage = sessionUsage

        generation = UUID()
        transition = UUID()
        activeTask?.cancel(); activeTask = nil
        runTask?.cancel(); runTask = nil
        frameMonitorTask?.cancel(); frameMonitorTask = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        voiceSyncTask?.cancel(); voiceSyncTask = nil
        launcher.cancelLaunch()
        failPendingFrameWaiters(CancellationError())

        recordAudioInputDiagnostics()
        voice.stop()
        clearNotes()

        if let device {
            Task { try? await device.command(.releaseAllInput) }
        }

        let failureIssue: ControlIssue? = switch end {
        case .phoneDisconnected: .disconnected
        case .channelClosed, .serviceEnded, .serviceError: .service
        case .confirmation: .confirmation
        default: nil
        }
        activity.end(issue: failureIssue)
        issue = nil
        pendingConfirmation = nil

        if let account = finishingAccount {
            diagnostics.recordDeepSeekUsage(
                currentUsage,
                model: account.activeModelID,
                effort: account.reasoningEffort,
                voiceProvider: account.effectiveVoiceProviderMode
            )
            account.recordUsageDelta(currentUsage)
        }
        if let finishingClient, let account = finishingAccount {
            Task { @MainActor in
                let finalLedger = await finishingClient.usageLedger
                if finalLedger.totalTokens > currentUsage.totalTokens || finalLedger.asrBilledSeconds > currentUsage.asrBilledSeconds || finalLedger.ttsBilledCharacters > currentUsage.ttsBilledCharacters {
                    var delta = DeepSeekUsageLedger()
                    delta.promptTokens = max(0, finalLedger.promptTokens - currentUsage.promptTokens)
                    delta.completionTokens = max(0, finalLedger.completionTokens - currentUsage.completionTokens)
                    delta.totalTokens = delta.promptTokens + delta.completionTokens
                    delta.cacheHitTokens = max(0, finalLedger.cacheHitTokens - currentUsage.cacheHitTokens)
                    delta.cacheMissTokens = max(0, finalLedger.cacheMissTokens - currentUsage.cacheMissTokens)
                    delta.reasoningTokens = max(0, finalLedger.reasoningTokens - currentUsage.reasoningTokens)
                    delta.asrBilledSeconds = max(0, finalLedger.asrBilledSeconds - currentUsage.asrBilledSeconds)
                    delta.ttsBilledCharacters = max(0, finalLedger.ttsBilledCharacters - currentUsage.ttsBilledCharacters)
                    delta.estimatedCostUSD = max(0, finalLedger.estimatedCostUSD - currentUsage.estimatedCostUSD)
                    account.recordUsageDelta(delta)
                }
            }
        }
        diagnostics.finish(end)

        needsUnmute = false
        active = false
        connected = false
        armed = false
        paused = false
        phase = .idle
        audioReady = false
        quietInput = false
        frameGate.signal()

        frameModel?.liveFrameSignal?.finish()
        frameModel?.liveFrameSignal = nil
        if let model = frameModel, let id = device?.id {
            // Stop local capture too. Leave the paired VPN available for quick reconnect.
            Task { @MainActor in
                guard !self.active, model.session?.id == id, !model.closing else { return }
                await model.stop()
            }
        }
        frameModel = nil
        device = nil
        renderer = nil
        agentSession = nil
        apiClient = nil
        accountRef = nil
        message = (end == .stopped || end == .hangup) ? "" : reason
    }

    // MARK: - User Instructions & Confirmation

    /// Submits a spoken or typed user instruction to the autonomous DeepSeek agent.
    func submitInstruction(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard streaming, !text.isEmpty, let agentSession else { return }

        // Handle explicit voice stop command immediately.
        let lower = text.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if ["stop skydive", "end session", "stop session", "hang up"].contains(lower) {
            stop("Voice session ended.", .hangup)
            return
        }
        if ["cancel", "stop that", "never mind"].contains(lower), isTaskRunning, pendingConfirmation == nil {
            interruptCurrentTask()
            Task { await self.voice.speak("Cancelled.") }
            return
        }

        // Cancel any previous in-flight task so the newest spoken instruction takes over immediately.
        if activeTask != nil {
            interruptCurrentTask(silent: true)
        }

        lastTranscript = text
        pendingConfirmation = nil
        let sessionGen = generation

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == sessionGen {
                    self.activeTask = nil
                }
            }
            do {
                let summary = try await agentSession.runInstruction(text) { [weak self] event in
                    await MainActor.run {
                        self?.handleAgentEvent(event, generationID: sessionGen)
                    }
                }
                guard !Task.isCancelled, self.generation == sessionGen else { return }
                self.pendingConfirmation = summary.pendingConfirmation
                await self.syncUsageFromClient()
            } catch is CancellationError {
                return
            } catch let dsError as DeepSeekError {
                guard self.generation == sessionGen else { return }
                self.diagnostics.serviceError(code: Self.errorCode(for: dsError), arrival: ProcessInfo.processInfo.systemUptime)
                let notice = dsError.localizedDescription
                self.display(SessionNote(.help, notice), isServerEvent: true)
                self.phase = .listening
                self.activity.update(.sharing)
                switch dsError {
                case .unauthorized, .insufficientBalance, .forbidden:
                    await self.voice.speak(notice)
                default:
                    await self.voice.speak("I hit a connection error. Please try again.")
                }
                await self.syncUsageFromClient()
            } catch {
                guard self.generation == sessionGen else { return }
                let notice = error.localizedDescription
                self.display(SessionNote(.help, notice), isServerEvent: true)
                self.phase = .listening
                self.activity.update(.sharing)
            }
        }
    }

    /// Resolves a pending sensitive/destructive action confirmation from UI buttons.
    func confirmPendingAction(approved: Bool) {
        guard streaming, let agentSession, pendingConfirmation != nil else { return }
        pendingConfirmation = nil
        let sessionGen = generation
        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == sessionGen { self.activeTask = nil }
            }
            do {
                let summary = try await agentSession.respondToConfirmation(approved: approved) { [weak self] event in
                    await MainActor.run {
                        self?.handleAgentEvent(event, generationID: sessionGen)
                    }
                }
                guard !Task.isCancelled, self.generation == sessionGen else { return }
                self.pendingConfirmation = summary.pendingConfirmation
                await self.syncUsageFromClient()
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == sessionGen else { return }
                self.display(SessionNote(.help, error.localizedDescription), isServerEvent: true)
                self.phase = .listening
                self.activity.update(.sharing)
            }
        }
    }

    // MARK: - Agent Events & Voice Callbacks

    private func handleAgentEvent(_ event: AgentSessionEvent, generationID: UUID) {
        guard generation == generationID, active else { return }
        switch event {
        case .phaseChanged(let nextPhase):
            phase = nextPhase
            switch nextPhase {
            case .listening:
                if note == nil { activity.update(audioReady ? .sharing : .ready) }
                if !paused && issue == nil { message = "What would you like to do?" }
            case .thinking:
                activity.update(.thinking)
                message = "Thinking with DeepSeek…"
            case .executing:
                activity.update(.executing)
            case .speaking:
                activity.update(.speaking)
            case .awaitingConfirmation:
                activity.update(.confirming)
            case .paused:
                activity.update(.paused)
            case .idle:
                activity.update(.ready)
            }

        case .statusUpdated(let status):
            message = status
            if let progressNote = SessionNote(.progress, status) {
                display(progressNote, isServerEvent: true)
            }

        case let .reply(text, speak):
            if let replyNote = SessionNote(.reply, text) {
                display(replyNote, isServerEvent: true)
                ReplyInbox.shared.receive(SavedReply(id: UUID(), date: Date(), note: replyNote))
            }
            if speak {
                phase = .speaking
                activity.update(.speaking)
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generationID else { return }
                    await self.voice.speak(text)
                    if self.generation == generationID && self.activeTask == nil && self.streaming {
                        self.phase = .listening
                        if self.note == nil { self.activity.update(.sharing) }
                    }
                }
            }

        case let .askUser(question, requiresConfirmation, _):
            let kind: SessionNote.Kind = .help
            if let helpNote = SessionNote(kind, question) {
                display(helpNote, isServerEvent: true)
                ReplyInbox.shared.receive(SavedReply(id: UUID(), date: Date(), note: helpNote))
            }
            if requiresConfirmation {
                phase = .awaitingConfirmation
                activity.update(.confirming)
            }
            Task { @MainActor [weak self] in
                guard let self, self.generation == generationID else { return }
                await self.voice.speak(question)
            }

        case let .actionExecuted(toolName, succeeded, _):
            if succeeded {
                activity.performedAction()
                lastHelp = nil
                if note?.kind == .help || note?.kind == .done { display(nil) }
            }
            diagnostics.batch()
            _ = toolName // Recorded with full timing inside executeAction(_:boundTo:)

        case let .taskCompleted(summary, _, stopReason):
            if let stopReason {
                if stopReason == "loopDetected" || stopReason == "actionLimit" || stopReason == "taskDurationLimit" {
                    if let summary, let helpNote = SessionNote(.help, summary) {
                        display(helpNote, isServerEvent: true)
                    }
                }
            }
            if pendingConfirmation == nil && streaming {
                phase = .listening
                if note == nil { activity.update(.sharing) }
            }
        }
    }

    private func wireVoiceCallbacks(generationID: UUID) {
        voice.onTranscript = { [weak self] transcript in
            guard let self, self.generation == generationID else { return }
            self.submitInstruction(transcript)
        }
        voice.onBargeIn = { [weak self] in
            guard let self, self.generation == generationID else { return }
            self.interruptCurrentTask(silent: true)
            self.message = "Listening…"
        }
        voice.onAudioMuted = { [weak self] in
            guard let self, self.generation == generationID else { return }
            self.pause()
            self.issue = .muted
            self.needsUnmute = true
            self.message = "Skydive’s microphone is muted."
        }
        voice.onAudioInterrupted = { [weak self] in
            guard let self, self.generation == generationID else { return }
            self.diagnostics.interruption()
            self.pause()
            self.issue = .interrupted
            self.message = ControlIssue.interrupted.hint
        }
        voice.onAudioRecovered = { [weak self] in
            guard let self, self.generation == generationID, let model = self.frameModel else { return }
            if self.paused && !self.leftApp {
                self.resume(model)
            } else if self.paused {
                // Resumed while in another app: keep active audio capture going seamlessly!
                self.paused = false
                self.armed = true
                self.issue = nil
                self.phase = .listening
                self.activity.update(.sharing)
            }
        }
        voice.onAudioFailed = { [weak self] reason in
            guard let self, self.generation == generationID else { return }
            self.stop(reason, .connectionFailed)
        }
    }

    private func startVoiceStateSync(generationID: UUID) {
        voiceSyncTask?.cancel()
        voiceSyncTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self, self.generation == generationID, self.active else { return }
                let nowReady = self.voice.audioReady
                if nowReady && !self.audioReady {
                    self.diagnostics.firstSound()
                    self.audioReady = true
                    self.quietInput = false
                    if self.note == nil && self.phase == .listening {
                        self.activity.update(.sharing)
                    }
                } else {
                    self.audioReady = nowReady
                    self.quietInput = self.voice.quietInput
                }
                self.recordAudioInputDiagnostics()
            }
        }
    }

    // MARK: - Native Screen Monitoring & Settling (Zero Idle Uploads!)

    private func startFrameMonitor(model: ProbeModel, generationID: UUID) {
        let (signals, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        model.liveFrameSignal = signal

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                signal.yield(())
                let fast = self.map { $0.feedback.pending != nil || !$0.settledWaiters.isEmpty || Date() <= $0.shareAfter } ?? false
                do {
                    try await Task.sleep(for: fast ? .milliseconds(50) : .milliseconds(250), clock: .continuous)
                } catch {
                    return
                }
            }
        }

        frameMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var processed = Date.distantPast
            var pacing = ScreenPacing()
            var wait = ControlWait()

            for await _ in signals {
                guard !Task.isCancelled, self.generation == generationID, self.active else { return }
                let frame = model.latestFrame
                let state = GlideControlState.evaluate(
                    sameDevice: self.device != nil && model.session?.id == self.device?.id,
                    channelOpen: self.connected,
                    background: self.streaming && self.leftApp == model.backgrounded && Date() > self.shareAfter,
                    inputReady: model.inputReady,
                    freshFrame: frame.map { self.isValidFrame($0) && $0.metadata.receivedAt > self.shareAfter } ?? false
                )

                if self.streaming && self.leftApp == model.backgrounded && Date() > self.shareAfter {
                    let reason: ControlIssue?
                    if self.quietInput { reason = .silent }
                    else if let frame, frame.metadata.orientation != .portrait { reason = .orientation }
                    else if !model.inputReady { reason = .touch }
                    else if state == .paused { reason = .screen }
                    else { reason = nil }
                    let currentIssue = wait.update(reason, now: ProcessInfo.processInfo.systemUptime)
                    if currentIssue != self.issue { self.issue = currentIssue }
                } else {
                    wait = ControlWait()
                }

                self.diagnostics.tick(
                    unavailable: state == .paused && self.streaming && Date() > self.shareAfter &&
                        self.leftApp == model.backgrounded && (frame == nil || frame.map(self.isValidFrame) == false)
                )

                switch state {
                case .disconnected:
                    guard self.connected else {
                        self.stop("Session closed.", .channelClosed)
                        return
                    }
                    let reconnected = await self.attemptDeviceReconnect(model: model, generationID: generationID)
                    if reconnected {
                        processed = .distantPast
                        continue
                    }
                    if self.leftApp {
                        // Stay alive in background until user returns to Skydive to re-establish local tunnel/capture.
                        self.issue = .disconnected
                        self.display(SessionNote(.help, "Phone capture expired. Open Skydive to reconnect."), isServerEvent: false)
                        try? await Task.sleep(for: .seconds(2))
                        continue
                    }
                    self.stop("Phone control disconnected.", .phoneDisconnected)
                    return

                case .paused:
                    if !model.inputReady || (frame != nil && frame?.metadata.orientation != .portrait) {
                        self.transition = UUID()
                        self.frameGate.signal()
                    }
                    self.settledFrameTime = .distantPast

                case .ready:
                    guard let f = frame, f.metadata.receivedAt > processed else { continue }
                    let stamp = f.metadata.receivedAt
                    let prior = model.previousFrameTime
                    let needsFrame = self.feedback.pending != nil || !self.settledWaiters.isEmpty || self.isTaskRunning

                    // Optimization: while idle with no active task, track freshness without running pixel diffs or encoding images!
                    if !needsFrame {
                        processed = stamp
                        self.settledFrame = f
                        self.settledFrameTime = stamp
                        self.diagnostics.frame(age: -stamp.timeIntervalSinceNow)
                        continue
                    }

                    guard !self.scrollInFlight, self.feedback.canSample(previous: prior, frame: stamp) else { continue }
                    let urgent = self.feedback.pending != nil || !self.settledWaiters.isEmpty
                    guard pacing.shouldRender(stamp, urgent: urgent) else { continue }

                    let started = ProcessInfo.processInfo.systemUptime
                    let before = self.transition
                    let pending = self.feedback.pending
                    let scroll = self.feedback.vertical ? pending : nil

                    guard let renderer = self.renderer else { continue }
                    let result = await renderer.prepare(
                        f.image,
                        time: stamp,
                        compareWith: nil,
                        scrollEnded: scroll,
                        tapTarget: self.feedback.target,
                        reference: self.settledFrameTime
                    )
                    guard !Task.isCancelled, before == self.transition, self.streaming,
                          model.inputReady, model.session?.id == self.device?.id,
                          self.isValidFrame(f), !self.scrollInFlight,
                          pending == self.feedback.pending, let result,
                          self.feedback.ready(previous: prior, frame: stamp, switchChanged: result.switchChanged) else { continue }

                    pacing.rendered(duplicate: result.duplicate)
                    if result.moving {
                        processed = stamp
                        self.diagnostics.render(since: started, skipped: true, moving: true)
                        continue
                    }

                    processed = stamp
                    self.settledFrame = f
                    self.settledFrameTime = stamp
                    self.diagnostics.render(since: started, skipped: false, settleLimit: result.settleLimitReached)
                    self.diagnostics.frame(age: -stamp.timeIntervalSinceNow)

                    if let lift = self.feedback.pending {
                        if self.feedback.tap {
                            self.diagnostics.tapFrame(delay: Date().timeIntervalSince(lift))
                        } else {
                            self.diagnostics.navigationFrame(delay: Date().timeIntervalSince(lift))
                        }
                        self.feedback.published(at: ProcessInfo.processInfo.systemUptime)
                    }

                    self.frameGate.signal()
                    self.resumeFrameWaiters(with: f)
                }
            }
        }
    }

    // MARK: - PhoneControlExecutor Implementation Bridge

    fileprivate func captureObservation(reason: String, waitForSettle: Bool) async throws -> ScreenCaptureObservation {
        try Task.checkCancellation()
        guard streaming, let model = frameModel, let device else {
            throw GlideError("Phone control session is not active.")
        }

        let waitStart = ProcessInfo.processInfo.systemUptime
        let frame: RemoteDisplayFrame

        if !waitForSettle,
           feedback.pending == nil,
           let current = settledFrame ?? model.latestFrame,
           isValidFrame(current) {
            frame = current
        } else {
            frame = try await waitForNextSettledFrame(timeoutSeconds: 3.5)
        }
        diagnostics.frameWait(since: waitStart)

        let cgImage = frame.image
        let encoded = await Task.detached(priority: .userInitiated) {
            ScreenshotEncoder.encodeJPEG(cgImage)
        }.value
        guard let encoded else {
            throw GlideError("Couldn’t compress the iPhone screenshot.")
        }

        let capturedUptime = ProcessInfo.processInfo.systemUptime - max(0, -frame.metadata.receivedAt.timeIntervalSinceNow)
        return ScreenCaptureObservation(
            runID: device.id.rawValue,
            width: frame.image.width,
            height: frame.image.height,
            capturedAt: capturedUptime,
            imageData: encoded.data,
            mimeType: encoded.mimeType,
            outsideApp: leftApp && model.backgrounded
        )
    }

    fileprivate func isObservationStillValid(_ observation: ScreenCaptureObservation) -> Bool {
        guard streaming, let model = frameModel, let device,
              model.session?.id == device.id, model.inputReady,
              let latest = model.latestFrame, isValidFrame(latest) else {
            return false
        }
        return latest.image.width == observation.width && latest.image.height == observation.height
    }

    fileprivate func executeToolAction(
        _ action: AgentToolAction,
        boundTo observation: ScreenCaptureObservation
    ) async throws -> PhoneControlExecutionOutcome {
        try Task.checkCancellation()
        guard streaming, let model = frameModel, let device,
              model.session?.id == device.id else {
            throw GlideError("Phone control disconnected.")
        }

        let began = ProcessInfo.processInfo.systemUptime
        let currentTransition = transition
        let actionKind = GlideReport.Kind(command: action.toolName)

        switch action {
        case .pressHome:
            guard model.inputReady, model.latestFrame.map(isValidFrame) == true else {
                diagnostics.record(.home, .inputUnavailable, since: began)
                return PhoneControlExecutionOutcome(succeeded: false, detail: "Home button unavailable right now.")
            }
            try await device.command(.buttonTap(.home))
            inputs += 1
            lastAction = Date()
            shareAfter = lastAction.addingTimeInterval(0.35)
            settledFrameTime = .distantPast
            feedback.began(at: lastAction)
            diagnostics.record(.home, .accepted, since: began)
            await waitForPostActionSettle()
            return PhoneControlExecutionOutcome(succeeded: true, detail: "Pressed Home button.", navigationTriggered: true)

        case let .openApp(appName):
            return try await executeOpenApp(appName: appName, device: device, model: model, began: began)

        case .tap, .swipe, .scroll, .typeText:
            // Never deliver touch or keyboard events onto Skydive's own listening screen.
            guard leftApp && model.backgrounded else {
                diagnostics.record(actionKind, .paused, since: began)
                return PhoneControlExecutionOutcome(
                    succeeded: false,
                    detail: "Currently inside Skydive. Call `open_app` or `press_home` first before tapping or typing."
                )
            }
            guard let phoneAction = action.toPhoneAction() else {
                diagnostics.record(actionKind, .invalidAction, since: began)
                return PhoneControlExecutionOutcome(succeeded: false, detail: "Invalid action parameters.")
            }
            guard model.inputReady, isObservationStillValid(observation) else {
                diagnostics.record(actionKind, .contextChanged, since: began)
                return PhoneControlExecutionOutcome(succeeded: false, detail: "Screen or touch context changed; inspect fresh screen.")
            }

            var tapPoint: CGPoint?
            var isTap = false
            var isVerticalScroll = false
            var isNav = false
            var scrollMetric: GlideReport.Scroll?

            switch action {
            case let .tap(x, y, _, _):
                isTap = true
                tapPoint = CGPoint(x: x, y: y)
            case let .scroll(direction, magnitude):
                isNav = true
                isVerticalScroll = (direction == .up || direction == .down)
                scrollMetric = Self.reportScroll(direction: direction, magnitude: magnitude)
            case let .swipe(fx, fy, tx, ty, _, _):
                isNav = true
                isVerticalScroll = abs(ty - fy) > abs(tx - fx)
            default:
                break
            }

            let size = originalSize
            scrollInFlight = (scrollMetric != nil)
            defer { scrollInFlight = false }

            do {
                let pace = isNav ? 1.0 : 0.65
                try await PhoneInputDelivery.deliver(
                    phoneAction,
                    settleVertical: isVerticalScroll,
                    contextIsValid: { [weak self] in
                        guard let self, self.transition == currentTransition, self.streaming,
                              self.leftApp, model.backgrounded, model.inputReady,
                              model.session?.id == device.id,
                              model.latestFrame.map(self.isValidFrame) == true else { return false }
                        return true
                    },
                    send: { event in
                        try await device.command(CellUseRuntime.nativeCommand(
                            event,
                            width: Int(size.width),
                            height: Int(size.height)
                        ))
                    },
                    sleep: { delay in
                        try await Task.sleep(for: .seconds(delay * pace))
                    }
                )
            } catch {
                failedInputs += 1
                diagnostics.record(actionKind, .deliveryFailed, since: began, scroll: scrollMetric)
                return PhoneControlExecutionOutcome(succeeded: false, detail: "Input delivery failed: \(error.localizedDescription)")
            }

            inputs += 1
            lastAction = Date()
            diagnostics.record(actionKind, .accepted, since: began, scroll: scrollMetric)

            if isTap || isNav {
                feedback.began(at: lastAction, vertical: isVerticalScroll, tap: isTap, target: tapPoint)
                await waitForPostActionSettle()
            } else {
                // Brief settle after typing so rendered text appears on the next screenshot.
                try? await Task.sleep(for: .milliseconds(220))
            }
            return PhoneControlExecutionOutcome(
                succeeded: true,
                detail: "Executed \(action.toolName) successfully.",
                navigationTriggered: isNav || isTap
            )

        default:
            return PhoneControlExecutionOutcome(succeeded: true, detail: "No native input needed.")
        }
    }

    /// Launches apps using paired AppService (`PairedLauncher`) for Clock/Spotify/Maps/Alarm Shortcut when available,
    /// and natively falls back to Home -> Spotlight Search -> type app name for Calculator, Settings, Notes, etc.
    private func executeOpenApp(
        appName: String,
        device: DeviceSession,
        model: ProbeModel,
        began: Double
    ) async throws -> PhoneControlExecutionOutcome {
        let lower = appName.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let launchDisabled = UserDefaults.standard.bool(forKey: "launch.disabled")
        let alarmRoutineEnabled = UserDefaults.standard.bool(forKey: "launch.alarmRoutine")

        let quickTarget: QuickLaunch?
        switch lower {
        case "clock", "alarms", "timer", "stopwatch": quickTarget = .clock
        case "spotify": quickTarget = .spotify
        case "maps", "apple maps": quickTarget = .maps
        case "skydive alarms", "alarm shortcut", "my alarm shortcut": quickTarget = .routine
        default: quickTarget = nil
        }

        if let quickTarget,
           quickTarget.permitted(
               disabled: launchDisabled,
               routineEnabled: alarmRoutineEnabled,
               outside: leftApp,
               attempted: failedLaunches
           ) {
            let sessionGen = generation
            let (opened, path) = try await launcher.openApp(quickTarget) { [weak self] in
                guard let self else { return false }
                return self.streaming && self.generation == sessionGen && model.session?.id == device.id
            }
            if path.blocksRepeat || quickTarget == .routine {
                failedLaunches.insert(quickTarget)
            }
            if opened {
                inputs += 1
                lastAction = Date()
                shareAfter = lastAction.addingTimeInterval(0.45)
                settledFrameTime = .distantPast
                feedback.began(at: lastAction)
                diagnostics.record(.launch, .accepted, since: began, link: path, pickupMs: launcher.pickupMs, serviceMs: launcher.serviceMs)
                await waitForPostActionSettle()
                return PhoneControlExecutionOutcome(
                    succeeded: true,
                    detail: "Launched \(appName) directly via paired app service. Verify the screen.",
                    navigationTriggered: true
                )
            } else {
                diagnostics.record(.launch, .deliveryFailed, since: began, link: path, pickupMs: launcher.pickupMs, serviceMs: launcher.serviceMs)
                // Fall through to Home + Spotlight fallback below!
            }
        }

        // Universal fallback for Calculator, Settings, Notes, and any other installed iPhone app:
        // Press Home -> wait -> swipe down for Spotlight -> type app name so DeepSeek can tap the exact icon.
        guard model.inputReady else {
            diagnostics.record(.launch, .inputUnavailable, since: began, link: .spotlightFallback)
            return PhoneControlExecutionOutcome(succeeded: false, detail: "Touch input unavailable for opening \(appName).")
        }

        try await device.command(.buttonTap(.home))
        inputs += 1
        lastAction = Date()
        shareAfter = lastAction.addingTimeInterval(0.45)
        try await Task.sleep(for: .milliseconds(650))
        try Task.checkCancellation()

        // Swipe down on the Home Screen to open iPhone Spotlight Search.
        let spotlightSwipe = PhoneAction.swipe(fromX: 0.5, fromY: 0.30, toX: 0.5, toY: 0.77, duration: 0.30)
        let size = originalSize
        try await PhoneInputDelivery.deliver(
            spotlightSwipe,
            contextIsValid: { [weak self] in
                guard let self else { return false }
                return self.streaming && model.inputReady && model.session?.id == device.id
            },
            send: { event in
                try await device.command(CellUseRuntime.nativeCommand(event, width: Int(size.width), height: Int(size.height)))
            }
        )
        try await Task.sleep(for: .milliseconds(450))
        try Task.checkCancellation()

        // Type the app name into Spotlight if valid US-ASCII <= 32 chars.
        let typeCandidate = PhoneAction.typeText(appName)
        if typeCandidate.inputValidationError == nil {
            try await PhoneInputDelivery.deliver(
                typeCandidate,
                contextIsValid: { [weak self] in
                    guard let self else { return false }
                    return self.streaming && model.inputReady && model.session?.id == device.id
                },
                send: { event in
                    try await device.command(CellUseRuntime.nativeCommand(event, width: Int(size.width), height: Int(size.height)))
                },
                sleep: { delay in
                    try await Task.sleep(for: .seconds(delay * 0.65))
                }
            )
            inputs += 1
        }

        lastAction = Date()
        settledFrameTime = .distantPast
        feedback.began(at: lastAction)
        diagnostics.record(.launch, .accepted, since: began, link: .spotlightFallback)
        await waitForPostActionSettle()
        return PhoneControlExecutionOutcome(
            succeeded: true,
            detail: "Opened Spotlight Search for '\(appName)'. Inspect the fresh screenshot and tap the matching app icon or Top Hit.",
            navigationTriggered: true
        )
    }

    // MARK: - Frame Waiting & Settling Helpers

    private func waitForPostActionSettle() async {
        let timeout = ContinuousClock.now.advanced(by: .milliseconds(2400))
        try? await frameGate.wait(until: timeout) { [weak self] in
            guard let self else { return false }
            return self.feedback.pending != nil && self.streaming
        }
        if feedback.pending != nil && streaming {
            diagnostics.navigationTimeout()
            feedback.published(at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func waitForNextSettledFrame(timeoutSeconds: Double) async throws -> RemoteDisplayFrame {
        let id = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000))) } catch { return }
            guard let self, let waiter = self.settledWaiters.removeValue(forKey: id) else { return }
            if let fallback = self.settledFrame ?? self.frameModel?.latestFrame, self.isValidFrame(fallback) {
                waiter.resume(returning: fallback)
            } else {
                waiter.resume(throwing: GlideError("Timed out waiting for a fresh iPhone screenshot."))
            }
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteDisplayFrame, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    self.settledWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.settledWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func resumeFrameWaiters(with frame: RemoteDisplayFrame) {
        guard !settledWaiters.isEmpty else { return }
        let waiters = settledWaiters
        settledWaiters.removeAll(keepingCapacity: true)
        for continuation in waiters.values {
            continuation.resume(returning: frame)
        }
    }

    private func failPendingFrameWaiters(_ error: Error) {
        guard !settledWaiters.isEmpty else { return }
        let waiters = settledWaiters
        settledWaiters.removeAll(keepingCapacity: true)
        for continuation in waiters.values {
            continuation.resume(throwing: error)
        }
    }

    private func isValidFrame(_ f: RemoteDisplayFrame) -> Bool {
        f.metadata.orientation == .portrait
            && f.image.width == Int(originalSize.width)
            && f.image.height == Int(originalSize.height)
            && (0...2.0).contains(-f.metadata.receivedAt.timeIntervalSinceNow)
    }

    // MARK: - Dynamic Island / Reply Display Helpers

    private func display(_ next: SessionNote?, isServerEvent: Bool = false) {
        guard streaming else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if ReplyPipeline.shouldIgnoreDisplay(
            incoming: next,
            current: note,
            isLocal: !isServerEvent,
            sinceLastServerReply: now - lastReplyAt
        ) { return }

        if let next, next.kind == .help, !isServerEvent {
            if let lastHelp, lastHelp.text == next.text, now - lastHelp.time < 15 { return }
            lastHelp = (next.text, now)
        }
        guard note != next || isServerEvent else { return }

        let start = ProcessInfo.processInfo.systemUptime
        noteExpiry?.cancel()
        note = next
        if let next, next.needsAlert, isServerEvent {
            lastReplyAt = start
        }

        var islandRequested: Bool?
        if let next {
            let hidePreview = UserDefaults.standard.bool(forKey: "replies.private")
            let preview = next.islandPreview(hidden: hidePreview)
            if next.needsAlert {
                let requested = activity.requestReply(preview, hidden: hidePreview)
                islandRequested = requested
                if !requested && leftApp {
                    deliverFallbackNotification(preview, hidden: hidePreview)
                }
            } else {
                activity.update(.feedback(preview))
            }
        } else {
            activity.update(audioReady ? .sharing : .ready)
        }

        diagnostics.record(
            .feedback,
            .processed,
            since: start,
            notice: next.flatMap { GlideReport.Notice(rawValue: $0.kind.rawValue) } ?? .cleared,
            islandRequested: islandRequested
        )

        guard let next else { return }
        let lifetime: Int = switch next.kind {
        case .reply: 24
        case .done, .help: 18
        case .progress: 5
        }
        noteExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(lifetime)) } catch { return }
            self?.display(nil)
        }
    }

    private func deliverFallbackNotification(_ preview: SessionNote, hidden: Bool) {
        let title = SessionActivity.alertTitle(for: preview.kind, hidden: hidden)
        let body = hidden ? "Open Skydive to read the reply." : preview.text
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            let status = settings.authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.interruptionLevel = .active
            let request = UNNotificationRequest(
                identifier: "skydive-reply-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
    }

    private func clearNotes() {
        lastHelp = nil
        lastReplyAt = -Double.infinity
        noteExpiry?.cancel()
        noteExpiry = nil
        note = nil
    }

    private func recordAudioInputDiagnostics() {
        let session = AVAudioSession.sharedInstance()
        diagnostics.route(
            muted: AVAudioApplication.shared.isInputMuted,
            builtIn: session.currentRoute.inputs.contains { $0.portType == .builtInMic },
            recordingOnly: session.category == .record,
            signal: voice.audio.hasSignal
        )
        diagnostics.input(
            frames: Int(voice.audio.inputFrames),
            forwarded: Int(voice.audio.deliveredFrames),
            signal: voice.audio.hasSignal,
            status: voice.audio.lastStatus
        )
    }

    private func syncUsageFromClient() async {
        guard let apiClient else { return }
        let updated = await apiClient.usageLedger
        sessionUsage = updated
        if let account = accountRef {
            diagnostics.recordDeepSeekUsage(
                updated,
                model: account.activeModelID,
                effort: account.reasoningEffort,
                voiceProvider: account.effectiveVoiceProviderMode
            )
        }
    }

    private static func reportScroll(direction: ScrollDirection, magnitude: ScrollMagnitude) -> GlideReport.Scroll {
        switch direction {
        case .left, .right: return .horizontal
        case .down:
            switch magnitude {
            case .fine: return .fineDown
            case .normal: return .normalDown
            case .far: return .largeDown
            }
        case .up:
            switch magnitude {
            case .fine: return .fineUp
            case .normal: return .normalUp
            case .far: return .largeUp
            }
        }
    }

    @ObservationIgnored private var reconnectingDevice = false

    private func attemptDeviceReconnect(model: ProbeModel, generationID: UUID) async -> Bool {
        guard !reconnectingDevice, generation == generationID, active else { return false }
        // Only auto-reconnect while foregrounded or if tunnel is already up; respect iOS background limits.
        guard !model.backgrounded else { return false }
        reconnectingDevice = true
        defer { reconnectingDevice = false }
        issue = .touch
        message = "Reconnecting phone control…"
        do {
            try await model.restorePhone()
            guard !Task.isCancelled, generation == generationID, active,
                  let freshSession = model.session, let freshFrame = model.latestFrame else {
                return false
            }
            device = freshSession
            originalSize = CGSize(width: freshFrame.image.width, height: freshFrame.image.height)
            settledFrame = freshFrame
            settledFrameTime = freshFrame.metadata.receivedAt
            transition = UUID()
            issue = nil
            message = "Phone control reconnected. Listening…"
            return true
        } catch {
            return false
        }
    }

    private static func errorCode(for error: DeepSeekError) -> String {
        switch error {
        case .unauthorized: "unauthorized"
        case .insufficientBalance: "insufficient_balance"
        case .forbidden: "forbidden"
        case .rateLimited: "rate_limited"
        case .badRequest: "bad_request"
        case .requestTimeout: "request_timeout"
        case .payloadTooLarge: "payload_too_large"
        case .serverError: "server_error"
        case .networkFailure: "network_failure"
        case .invalidResponse: "invalid_response"
        case .ttsStreamError: "tts_stream_error"
        default: "unclassified"
        }
    }
}

/// Bridges the portable `PhoneControlExecutor` protocol to `GlideLive` on `@MainActor`.
private final class LivePhoneExecutor: PhoneControlExecutor, @unchecked Sendable {
    private weak var owner: GlideLive?

    init(owner: GlideLive) {
        self.owner = owner
    }

    func captureFreshScreenshot(reason: String, waitForSettle: Bool) async throws -> ScreenCaptureObservation {
        guard let owner else { throw GlideError("Session ended.") }
        return try await owner.captureObservation(reason: reason, waitForSettle: waitForSettle)
    }

    func execute(_ action: AgentToolAction, boundTo observation: ScreenCaptureObservation) async throws -> PhoneControlExecutionOutcome {
        guard let owner else { throw GlideError("Session ended.") }
        return try await owner.executeToolAction(action, boundTo: observation)
    }

    func isFrameStillValid(_ observation: ScreenCaptureObservation) async -> Bool {
        guard let owner else { return false }
        return await owner.isObservationStillValid(observation)
    }
}
