import AVFoundation
import Foundation
import SkydiveDeepSeek
import Speech

/// Dedicated Swift 6 actor isolating VoiceActivityDetector state off the MainActor and off the real-time audio thread.
private actor VoiceVADWorker {
    private var vad: VoiceActivityDetector

    init(configuration: VoiceActivityDetector.Configuration = .init()) {
        self.vad = VoiceActivityDetector(configuration: configuration)
    }

    func reconfigure(_ configuration: VoiceActivityDetector.Configuration) {
        self.vad = VoiceActivityDetector(configuration: configuration)
    }

    func reset() {
        vad.reset()
    }

    func setAssistantSpeaking(_ speaking: Bool, now: Double) {
        vad.setAssistantSpeaking(speaking, now: now)
    }

    func processPCM48k(_ data: Data, sampleRate: Double, now: Double) -> VoiceActivityDetector.Event {
        let count = data.count / MemoryLayout<Int16>.size
        guard count > 0 else { return .none }
        let samples48k: [Int16] = data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            return Array(ptr.prefix(count))
        }
        let samples16k = WAVEncoder.resampleMono(
            samples: samples48k,
            from: max(8000, Int(sampleRate.rounded())),
            to: WAVEncoder.defaultASRSampleRate
        )
        return vad.process(samples: samples16k, now: now)
    }
}

/// Standalone native iOS voice pipeline supporting:
/// - DeepSeek Speech APIs (`POST /v1/tools/asr` non-streaming WAV + `wss://api.deepseek.com/v1/tools/tts` streaming PCM with HTTP fallback)
/// - Selectable Apple on-device Speech Recognition (`SFSpeechRecognizer`) and `AVSpeechSynthesizer`
/// - Continuous listening with VAD/EOS, Bluetooth & AirPods routing, interruption recovery,
///   barge-in interruption, and dual-layer self-transcription protection.
@MainActor @Observable final class DeepSeekVoiceEngine: NSObject {
    enum State: Equatable {
        case stopped
        case starting
        case listening
        case transcribing
        case speaking
        case paused
    }

    struct Configuration: Equatable, Sendable {
        var providerMode: VoiceProviderMode = .deepseekAll
        var deepSeekVoice: DeepSeekVoice = .stella
        var appleVoiceIdentifier: String = ""
        var spokenRepliesEnabled: Bool = true
        var allowBargeIn: Bool = true
    }

    private(set) var state: State = .stopped
    private(set) var livePartialTranscript = ""
    private(set) var audioReady = false
    private(set) var quietInput = false
    private(set) var activeInputRoute = ""
    private(set) var lastErrorMessage = ""

    @ObservationIgnored let audio = SkydiveAudio()

    @ObservationIgnored var onTranscript: ((String) -> Void)?
    @ObservationIgnored var onBargeIn: (() -> Void)?
    @ObservationIgnored var onAudioMuted: (() -> Void)?
    @ObservationIgnored var onAudioInterrupted: (() -> Void)?
    @ObservationIgnored var onAudioRecovered: (() -> Void)?
    @ObservationIgnored var onAudioFailed: ((String) -> Void)?

    @ObservationIgnored private var configuration = Configuration()
    @ObservationIgnored private weak var client: DeepSeekAPIClient?
    @ObservationIgnored private let vadWorker = VoiceVADWorker()
    @ObservationIgnored private var echoFilter = EchoTranscriptFilter()

    // Apple Speech components (used when providerMode uses local ASR/TTS)
    @ObservationIgnored private var speechRecognizer: SFSpeechRecognizer?
    @ObservationIgnored private var appleASRRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var appleASRTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var appleEOSTimer: Task<Void, Never>?
    @ObservationIgnored private var appleLatestTranscript = ""
    @ObservationIgnored private var applePCMFormat: AVAudioFormat?

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var speechContinuation: CheckedContinuation<Void, Never>?

    @ObservationIgnored private var pcmContinuation: AsyncStream<(Data, Double)>.Continuation?
    @ObservationIgnored private var pcmConsumerTask: Task<Void, Never>?
    @ObservationIgnored private var asrTask: Task<Void, Never>?
    @ObservationIgnored private var ttsTask: Task<Void, Never>?
    @ObservationIgnored private var healthMonitor: Task<Void, Never>?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var routeObserver: NSObjectProtocol?
    @ObservationIgnored private var isActiveSession = false
    @ObservationIgnored private var wasInterruptedWhileActive = false
    @ObservationIgnored private var generation = UUID()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func configure(client: DeepSeekAPIClient, configuration: Configuration) {
        self.client = client
        self.configuration = configuration
        var vadConfig = VoiceActivityDetector.Configuration()
        vadConfig.allowBargeIn = configuration.allowBargeIn
        let worker = vadWorker
        Task { await worker.reconfigure(vadConfig) }
    }

    // MARK: - Audio Session Configuration (AirPods / Bluetooth HFP + Background Keep-Alive)

    static func activateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .mixWithOthers]
            )
        } catch {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
            )
        }
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.01)
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
    }

    private func refreshActiveRouteLabel() {
        let inputs = AVAudioSession.sharedInstance().currentRoute.inputs
        activeInputRoute = inputs.first?.portName ?? "iPhone Microphone"
    }

    // MARK: - Lifecycle

    func start() async throws {
        guard !isActiveSession else { return }
        lastErrorMessage = ""
        state = .starting

        guard await AVAudioApplication.requestRecordPermission() else {
            state = .stopped
            throw GlideError("Allow microphone access for Skydive in Settings.")
        }
        try Task.checkCancellation()

        if !configuration.providerMode.usesDeepSeekASR {
            let speechStatus = await Self.requestSpeechRecognitionAuthorization()
            guard speechStatus == .authorized else {
                state = .stopped
                throw GlideError("Allow Speech Recognition in Settings, or switch Voice Provider to DeepSeek Speech.")
            }
        }
        try Task.checkCancellation()

        try Self.activateAudioSession()
        refreshActiveRouteLabel()

        isActiveSession = true
        generation = UUID()
        wasInterruptedWhileActive = false
        await vadWorker.reset()
        installAudioObservers()
        startPCMPipeline()

        guard audio.startCapture() else {
            stop()
            throw GlideError("Skydive couldn’t start the iPhone microphone.")
        }

        if !configuration.providerMode.usesDeepSeekASR {
            startAppleSpeechRecognition()
        }

        state = .listening
        startHealthMonitor()
    }

    func pause() {
        guard isActiveSession else { return }
        generation = UUID()
        cancelSpeechPlayback()
        stopPCMPipeline()
        asrTask?.cancel(); asrTask = nil
        stopAppleSpeechRecognition()
        healthMonitor?.cancel(); healthMonitor = nil
        audio.stopCapture()
        audioReady = false
        quietInput = false
        livePartialTranscript = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .paused
    }

    func resume() throws {
        guard isActiveSession else { return }
        try Self.activateAudioSession()
        refreshActiveRouteLabel()
        generation = UUID()
        let worker = vadWorker
        Task { await worker.reset() }
        startPCMPipeline()
        guard audio.startCapture() else {
            throw GlideError("Skydive couldn’t restart the microphone.")
        }
        if !configuration.providerMode.usesDeepSeekASR {
            startAppleSpeechRecognition()
        }
        state = .listening
        startHealthMonitor()
    }

    func stop() {
        isActiveSession = false
        generation = UUID()
        wasInterruptedWhileActive = false
        removeAudioObservers()
        cancelSpeechPlayback()
        stopPCMPipeline()
        asrTask?.cancel(); asrTask = nil
        stopAppleSpeechRecognition()
        healthMonitor?.cancel(); healthMonitor = nil
        audio.stopCapture()
        audioReady = false
        quietInput = false
        livePartialTranscript = ""
        state = .stopped
        try? AVAudioSession.sharedInstance().setPreferredInput(nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Spoken Replies (DeepSeek Streaming WebSocket TTS / HTTP Fallback / Apple AVSpeechSynthesizer)

    func speak(_ rawText: String) async {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isActiveSession, configuration.spokenRepliesEnabled, !text.isEmpty else { return }

        cancelSpeechPlayback()
        let now = ProcessInfo.processInfo.systemUptime
        echoFilter.recordSpoken(text, at: now)
        setAssistantSpeaking(true)
        state = .speaking

        let runToken = generation
        let playbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == runToken {
                    self.setAssistantSpeaking(false)
                    if self.state == .speaking && self.isActiveSession {
                        self.state = .listening
                    }
                }
            }

            if self.configuration.providerMode.usesDeepSeekTTS, let client = self.client {
                do {
                    try await self.speakWithDeepSeek(text: text, client: client)
                } catch is CancellationError {
                    self.audio.clearPlayback()
                } catch {
                    guard !Task.isCancelled, self.generation == runToken else { return }
                    await self.speakWithAppleSynthesizer(text: text)
                }
            } else {
                await self.speakWithAppleSynthesizer(text: text)
            }
        }
        ttsTask = playbackTask
        await playbackTask.value
    }

    func cancelSpeechPlayback() {
        ttsTask?.cancel()
        ttsTask = nil
        audio.clearPlayback()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        resumeSpeechContinuation()
        setAssistantSpeaking(false)
        if state == .speaking && isActiveSession {
            state = .listening
        }
    }

    private func resumeSpeechContinuation() {
        let cont = speechContinuation
        speechContinuation = nil
        cont?.resume()
    }

    private func speakWithDeepSeek(text: String, client: DeepSeekAPIClient) async throws {
        let voice = configuration.deepSeekVoice
        do {
            let (chunks, sink) = AsyncStream<String>.makeStream()
            for sentence in Self.splitIntoSpeechChunks(text) {
                sink.yield(sentence)
            }
            sink.finish()
            try await client.streamSpeechWebSocket(
                textChunks: chunks,
                voice: voice,
                format: .pcm,
                filterMarkdown: true
            ) { [weak self] pcm24k in
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.audio.enqueuePlaybackPCM24k(pcm24k)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let pcm24k = try await client.synthesizeSpeechHTTP(
                text: text,
                voice: voice,
                format: .pcm,
                filterMarkdown: true
            )
            try Task.checkCancellation()
            audio.enqueuePlaybackPCM24k(pcm24k)
        }

        while audio.isPlayingAudio {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private func speakWithAppleSynthesizer(text: String) async {
        guard !Task.isCancelled else { return }
        let utterance = AVSpeechUtterance(string: text)
        if !configuration.appleVoiceIdentifier.isEmpty,
           let customVoice = AVSpeechSynthesisVoice(identifier: configuration.appleVoiceIdentifier) {
            utterance.voice = customVoice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: Locale.current.identifier)
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                self.resumeSpeechContinuation()
                self.speechContinuation = continuation
                self.synthesizer.speak(utterance)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.synthesizer.stopSpeaking(at: .immediate)
                self?.resumeSpeechContinuation()
            }
        }
    }

    private func setAssistantSpeaking(_ speaking: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let worker = vadWorker
        Task { await worker.setAssistantSpeaking(speaking, now: now) }
        if speaking && !configuration.providerMode.usesDeepSeekASR {
            stopAppleSpeechRecognition()
        } else if !speaking && isActiveSession && state != .paused && !configuration.providerMode.usesDeepSeekASR {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(320))
                guard let self, self.isActiveSession, self.state != .paused, self.state != .speaking else { return }
                self.startAppleSpeechRecognition()
            }
        }
    }

    // MARK: - Non-Isolated Audio Callback -> AsyncStream -> VoiceVADWorker

    nonisolated private static func makePCMHandler(
        _ sink: AsyncStream<(Data, Double)>.Continuation
    ) -> SkydivePCMInputHandler {
        { data, sampleRate in
            sink.yield((data, sampleRate))
        }
    }

    private func startPCMPipeline() {
        stopPCMPipeline()
        let (stream, sink) = AsyncStream<(Data, Double)>.makeStream(bufferingPolicy: .bufferingNewest(64))
        pcmContinuation = sink
        audio.onPCMInput = Self.makePCMHandler(sink)

        let usesDeepSeekASR = configuration.providerMode.usesDeepSeekASR
        let worker = vadWorker
        let expectedGen = generation

        pcmConsumerTask = Task.detached(priority: .userInitiated) { [weak self] in
            for await (pcm48kData, sampleRate) in stream {
                if Task.isCancelled { return }
                if !usesDeepSeekASR {
                    await MainActor.run { [weak self] in
                        self?.appendPCMToAppleSpeech(pcm48kData, sampleRate: sampleRate)
                    }
                }
                let now = ProcessInfo.processInfo.systemUptime
                let event = await worker.processPCM48k(pcm48kData, sampleRate: sampleRate, now: now)
                switch event {
                case .none, .speechStarted:
                    break
                case .bargeInDetected:
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == expectedGen else { return }
                        self.cancelSpeechPlayback()
                        self.onBargeIn?()
                    }
                case let .utteranceCompleted(wavData, _):
                    guard usesDeepSeekASR else { continue }
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == expectedGen else { return }
                        self.transcribeWithDeepSeek(wavData: wavData, token: expectedGen)
                    }
                }
            }
        }
    }

    private func stopPCMPipeline() {
        audio.onPCMInput = nil
        pcmContinuation?.finish()
        pcmContinuation = nil
        pcmConsumerTask?.cancel()
        pcmConsumerTask = nil
    }

    private func transcribeWithDeepSeek(wavData: Data, token: UUID) {
        guard isActiveSession, state != .paused, let client else { return }
        asrTask?.cancel()
        state = .transcribing
        asrTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let response = try await client.transcribeAudio(wavData: wavData, filename: "utterance.wav")
                guard !Task.isCancelled, self.generation == token, self.isActiveSession, self.state != .paused else { return }
                let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
                self.state = .listening
                guard !text.isEmpty else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard !self.echoFilter.isLikelyEcho(text, at: now) else { return }
                self.livePartialTranscript = text
                self.onTranscript?(text)
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == token else { return }
                self.lastErrorMessage = error.localizedDescription
                if self.isActiveSession && self.state == .transcribing {
                    self.state = .listening
                }
            }
        }
    }

    // MARK: - Apple Speech Recognition (Selectable Local Provider)

    nonisolated private static func makeAppleRecognitionHandler(
        onResult: @escaping @Sendable (String, Bool, Bool) -> Void
    ) -> @Sendable (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        { result, error in
            let transcript = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isFinal = result?.isFinal ?? false
            let hasError = error != nil
            onResult(transcript, isFinal, hasError)
        }
    }

    private func startAppleSpeechRecognition() {
        stopAppleSpeechRecognition()
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current)
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else { return }
        speechRecognizer = recognizer
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        appleASRRequest = request
        appleLatestTranscript = ""
        applePCMFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)

        let token = generation
        let handler = Self.makeAppleRecognitionHandler { [weak self] transcript, isFinal, hasError in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.isActiveSession, self.state != .paused else { return }
                if !transcript.isEmpty {
                    self.appleLatestTranscript = transcript
                    self.livePartialTranscript = transcript
                    self.scheduleAppleEOSCommit(token: token)
                }
                if isFinal {
                    self.commitAppleTranscript(token: token)
                }
                if hasError && self.isActiveSession && self.state == .listening {
                    self.restartAppleRecognitionAfterPause(token: token)
                }
            }
        }
        appleASRTask = recognizer.recognitionTask(with: request, resultHandler: handler)
    }

    private func appendPCMToAppleSpeech(_ data: Data, sampleRate: Double) {
        let count = data.count / MemoryLayout<Int16>.size
        guard count > 0, let request = appleASRRequest, state == .listening else { return }
        let format: AVAudioFormat
        if let cached = applePCMFormat, abs(cached.sampleRate - sampleRate) < 1.0 {
            format = cached
        } else if let created = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) {
            applePCMFormat = created
            format = created
        } else {
            return
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let dst = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        let scale: Float = 1.0 / 32768.0
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                dst[i] = Float(src[i]) * scale
            }
        }
        request.append(buffer)
    }

    private func scheduleAppleEOSCommit(token: UUID) {
        appleEOSTimer?.cancel()
        appleEOSTimer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard let self, self.generation == token else { return }
            self.commitAppleTranscript(token: token)
        }
    }

    private func commitAppleTranscript(token: UUID) {
        appleEOSTimer?.cancel()
        appleEOSTimer = nil
        let transcript = appleLatestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        appleLatestTranscript = ""
        guard !transcript.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard !echoFilter.isLikelyEcho(transcript, at: now) else {
            restartAppleRecognitionAfterPause(token: token)
            return
        }
        onTranscript?(transcript)
        restartAppleRecognitionAfterPause(token: token)
    }

    private func restartAppleRecognitionAfterPause(token: UUID) {
        stopAppleSpeechRecognition()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, self.generation == token, self.isActiveSession,
                  self.state == .listening, !self.configuration.providerMode.usesDeepSeekASR else { return }
            self.startAppleSpeechRecognition()
        }
    }

    private func stopAppleSpeechRecognition() {
        appleEOSTimer?.cancel(); appleEOSTimer = nil
        appleASRRequest?.endAudio(); appleASRRequest = nil
        appleASRTask?.cancel(); appleASRTask = nil
        appleLatestTranscript = ""
    }

    nonisolated private static func requestSpeechRecognitionAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            // SFSpeechRecognizer.requestAuthorization invokes its completion block on a background TCC queue.
            // Marking both this helper nonisolated and the closure @Sendable prevents Swift 6's runtime
            // @MainActor executor assertion (_swift_task_checkIsolatedSwift / dispatch_assert_queue_fail).
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status)
            }
        }
    }

    // MARK: - Audio Health, Mute Detection & Interruption / Bluetooth Recovery

    private func startHealthMonitor() {
        healthMonitor?.cancel()
        audioReady = false
        quietInput = false
        let token = generation
        healthMonitor = Task { @MainActor [weak self] in
            guard let self else { return }
            var health = AudioHealth(now: ProcessInfo.processInfo.systemUptime)
            var syntheticPackets = 0
            while !Task.isCancelled && self.isActiveSession && self.generation == token && self.state != .paused {
                do { try await Task.sleep(for: .milliseconds(self.audioReady ? 500 : 150)) } catch { return }
                guard !Task.isCancelled, self.generation == token, self.isActiveSession, self.state != .paused else { return }

                if AVAudioApplication.shared.isInputMuted {
                    self.pause()
                    self.onAudioMuted?()
                    return
                }

                let frames = self.audio.inputFrames
                if frames > 0 { syntheticPackets += 1 }
                let counters = MediaCounters(
                    audioPackets: syntheticPackets,
                    videoPackets: 1,
                    reportsVideo: false,
                    sampledSeconds: Double(frames) / self.audio.sampleRate,
                    energy: self.audio.hasSignal ? 0.05 : 0.0,
                    rawSignal: self.audio.hasSignal,
                    deliveredFrames: frames
                )

                switch health.update(counters, now: ProcessInfo.processInfo.systemUptime) {
                case .pending:
                    break
                case .flowing:
                    if !self.audioReady {
                        self.audioReady = true
                        self.quietInput = false
                    }
                case .quiet:
                    if !self.quietInput {
                        self.audioReady = false
                        self.quietInput = true
                    }
                case .restart:
                    self.audioReady = false
                    self.quietInput = false
                    self.audio.stopCapture()
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, self.generation == token, self.isActiveSession else { return }
                    do {
                        try AVAudioSession.sharedInstance().setActive(false)
                        try Self.activateAudioSession()
                        guard self.audio.startCapture() else {
                            self.onAudioFailed?("The microphone stopped sending audio. Start a new session to retry.")
                            return
                        }
                    } catch {
                        self.onAudioFailed?("Couldn’t restart the microphone after silence.")
                        return
                    }
                case .stalled, .noVideo:
                    self.onAudioFailed?("The microphone stopped sending audio. Start a new session to retry.")
                    return
                }
            }
        }
    }

    private func installAudioObservers() {
        removeAudioObservers()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            guard let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            Task { @MainActor [weak self] in
                guard let self, self.isActiveSession else { return }
                switch type {
                case .began:
                    if self.state != .paused {
                        self.wasInterruptedWhileActive = true
                        self.pause()
                        self.onAudioInterrupted?()
                    }
                case .ended:
                    if self.wasInterruptedWhileActive && options.contains(.shouldResume) {
                        self.wasInterruptedWhileActive = false
                        if (try? self.resume()) != nil {
                            self.onAudioRecovered?()
                        }
                    }
                @unknown default:
                    break
                }
            }
        }

        routeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
            Task { @MainActor [weak self] in
                guard let self, self.isActiveSession else { return }
                self.refreshActiveRouteLabel()
                if self.state != .paused && (reason == .newDeviceAvailable || reason == .oldDeviceUnavailable) {
                    self.audio.stopCapture()
                    try? Self.activateAudioSession()
                    _ = self.audio.startCapture()
                }
            }
        }
    }

    private func removeAudioObservers() {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        interruptionObserver = nil
        routeObserver = nil
    }

    private static func splitIntoSpeechChunks(_ text: String) -> [String] {
        var chunks: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if (ch == "." || ch == "!" || ch == "?" || ch == "\n" || ch == "。" || ch == "！" || ch == "？"),
               current.count >= 16 {
                chunks.append(current)
                current = ""
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}

extension DeepSeekVoiceEngine: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.resumeSpeechContinuation()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.resumeSpeechContinuation()
        }
    }
}
