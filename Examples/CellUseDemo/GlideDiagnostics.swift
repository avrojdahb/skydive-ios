import Foundation
import SkydiveDeepSeek

// Keep timings, app build, token counters and fixed categories only.
// Never store screenshots, audio recordings, transcripts, typed text, replies, or API keys.
struct GlideReport: Codable, Sendable {
    enum End: String, Codable {
        case stopped, setupInterrupted, connectionFailed, phoneDisconnected, channelClosed
        case serviceEnded, serviceError, confirmation, safetyBlocked, hangup, invalidEvent, replyFailed
        case loopDetected, budgetReached
    }
    enum Kind: String, Codable {
        case launch, shortcut, home, move, click, drag, hold, scroll, hotkey, press, text, release
        case wait, sleep, inspect, confirm, hangup, feedback, askUser, finish, unknown
        init(command: String?) {
            guard let command else { self = .unknown; return }
            if command.hasPrefix("computer.") {
                self = Kind(rawValue: String(command.dropFirst(9))) ?? .unknown
                return
            }
            switch command {
            case "tap": self = .click
            case "swipe": self = .drag
            case "scroll": self = .scroll
            case "type_text": self = .text
            case "press_home": self = .home
            case "open_app": self = .launch
            case "inspect_screen": self = .inspect
            case "wait": self = .wait
            case "ask_user": self = .askUser
            case "respond": self = .feedback
            case "finish_task": self = .finish
            default: self = Kind(rawValue: command) ?? .unknown
            }
        }
    }
    enum Result: String, Codable {
        case accepted, processed, ended, paused, oldView, frameTimeout, screenChanged, safetyCheck
        case controlChanged, unreadable
        case inputUnavailable, invalidAction, unsupported, deliveryFailed, contextChanged
    }
    enum LinkPath: String, Codable {
        var blocksRepeat: Bool { self == .serviceUnavailable || self == .launchRejected }
        var needsVerification: Bool { self == .launchTimeout || self == .launchExpired || self == .launchRejected }
        case alarmShortcut
        case paired, serviceUnavailable, launchRejected, launchTimeout, launchExpired
        case spotlightFallback
        case foreground, background, foregroundUnknown, backgroundUnknown
        case foregroundUniversal, backgroundUniversal
        var label: String {
            switch self {
            case .alarmShortcut: "Alarm shortcut"
            case .paired: "Paired launch accepted"
            case .serviceUnavailable: "App service unavailable"
            case .launchRejected: "App service declined or couldn’t confirm the launch"
            case .launchTimeout: "App service timed out"
            case .launchExpired: "Launch request expired"
            case .spotlightFallback: "Home + Spotlight launch"
            case .foreground: "Foreground · registered link"
            case .background: "Background · registered link"
            case .foregroundUnknown: "Foreground · unrecognized link"
            case .backgroundUnknown: "Background · unrecognized link"
            case .foregroundUniversal: "Foreground · universal link fallback"
            case .backgroundUniversal: "Background · universal link fallback"
            }
        }
    }
    enum Scroll: String, Codable { case fineUp, fineDown, normalUp, normalDown, largeUp, largeDown, horizontal }
    enum Notice: String, Codable { case help, progress, done, reply, cleared }
    struct Action: Codable {
        let atMs: Int
        let durationMs: Int
        let kind: Kind
        let result: Result
        var scroll: Scroll?
        var notice: Notice?
        var islandRequested: Bool?
        var screenMs: Int?
        var queueMs: Int?
        var batch: Int?
        var timedOut: Bool?
        var link: LinkPath?
        var pickupMs: Int?
        var serviceMs: Int?
    }
    struct DeepSeekSummary: Codable, Sendable {
        var model: String = DeepSeekConfiguration.defaultModel
        var modelVersion: String = DeepSeekConfiguration.modelVersion
        var reasoningEffort: String = DeepSeekReasoningEffort.low.rawValue
        var voiceProvider: String = VoiceProviderMode.deepseekAll.rawValue
        var promptTokens: Int = 0
        var completionTokens: Int = 0
        var cacheHitTokens: Int = 0
        var reasoningTokens: Int = 0
        var asrBilledSeconds: Int = 0
        var ttsBilledCharacters: Int = 0
        var apiRequests: Int = 0
        var failedAPIRequests: Int = 0
        var averageAPILatencyMs: Int = 0
        var estimatedCostUSD: Double = 0
    }
    // Never persist event identifiers, free-form messages or server payloads.
    var serviceCode: String?
    var errorReferencesLastReply: Bool?
    var errorAfterReplyMs: Int?
    var errorQueueMs: Int?
    var startedAt: Date?
    var build: String?
    var deepSeek: DeepSeekSummary?
    struct Performance: Codable {
        var rendered = 0, skipped = 0, renderMs = 0
        var batches = 0, frameWaitMs = 0, commandMs = 0, sleepMs = 0
        var inputFrames: Int?
        var deliveredFrames: Int?
        var microphoneSignal: Bool?
        var inputMuted: Bool?
        var builtInInput: Bool?
        var recordingOnlySignal: Bool?
        var inputStatus: Int32?
        var audioPackets: Int?
        var videoPackets: Int?
        var audioSampleMs: Int?
        var signalDetected: Bool?
        var audioRestarts: Int?
        var tapFrames: Int?
        var tapDelayMs: Int?
        var movingFrames: Int?
        var settleLimitHits: Int?
        var navigationFrames: Int?
        var navigationDelayMs: Int?
        var navigationTimeouts: Int?
        var firstInputMs: Int?
        var lastInputMs: Int?
        var inputSpanMs: Int? {
            guard let firstInputMs, let lastInputMs, lastInputMs > firstInputMs else { return nil }
            return lastInputMs - firstInputMs
        }
    }
    var performance: Performance?
    var end: End?
    var durationMs = 0, sharingMs = 0, frames = 0, maxFrameAgeMs = 0
    var connectionMs: Int?
    var phoneSetupMs: Int?
    var firstSoundMs: Int?
    var frameAgeTotalMs = 0, interruptions = 0, pauses = 0, stalls = 0
    var accepted = 0, declined = 0, omitted = 0
    var actions = [Action]()
    var fps: Double { sharingMs > 0 ? Double(frames) * 1000 / Double(sharingMs) : 0 }
    var meanFrameAgeMs: Int { frames > 0 ? frameAgeTotalMs / frames : 0 }
    var actionSuccessRate: Double? {
        let total = accepted + declined
        guard total > 0 else { return nil }
        return Double(accepted) / Double(total)
    }
}

@MainActor final class GlideDiagnostics {
    private let file: URL
    private let store = DiagnosticsStore()
    private var lastReply: (id: String, sent: Double)?
    private var report = GlideReport()
    private var origin = 0.0, lastWrite = 0.0
    private var sharingSince: Int?
    private var stalled = false
    private var elapsed: Int { Int((ProcessInfo.processInfo.systemUptime - origin) * 1000) }

    private static func defaultDirectory() -> URL {
        #if canImport(Darwin)
        URL.applicationSupportDirectory.appendingPathComponent("Glide", isDirectory: true)
        #else
        FileManager.default.temporaryDirectory.appendingPathComponent("Glide", isDirectory: true)
        #endif
    }

    init(directory: URL = GlideDiagnostics.defaultDirectory()) {
        file = directory.appendingPathComponent("last-run.json")
    }

    func sentReply(id: String, at time: Double) {
        lastReply = (id, time)
    }

    func recordDeepSeekUsage(
        _ ledger: DeepSeekUsageLedger,
        model: String = DeepSeekConfiguration.defaultModel,
        effort: DeepSeekReasoningEffort,
        voiceProvider: VoiceProviderMode
    ) {
        report.deepSeek = GlideReport.DeepSeekSummary(
            model: model,
            modelVersion: DeepSeekConfiguration.modelVersion,
            reasoningEffort: effort.rawValue,
            voiceProvider: voiceProvider.rawValue,
            promptTokens: ledger.promptTokens,
            completionTokens: ledger.completionTokens,
            cacheHitTokens: ledger.cacheHitTokens,
            reasoningTokens: ledger.reasoningTokens,
            asrBilledSeconds: ledger.asrBilledSeconds,
            ttsBilledCharacters: ledger.ttsBilledCharacters,
            apiRequests: ledger.requestCount,
            failedAPIRequests: ledger.failedRequestCount,
            averageAPILatencyMs: ledger.averageLatencyMs,
            estimatedCostUSD: ledger.estimatedCostUSD
        )
        save()
    }

    func serviceError(code: String, arrival: Double) {
        let known: Set<String> = [
            "unauthorized", "insufficient_balance", "forbidden", "rate_limited", "bad_request",
            "request_timeout", "payload_too_large", "server_error", "network_failure",
            "invalid_response", "tts_stream_error", "invalid_event"
        ]
        report.serviceCode = known.contains(code) ? code : "unclassified"
        report.errorQueueMs = max(0, Int((ProcessInfo.processInfo.systemUptime - arrival) * 1000))
    }

    func load() -> GlideReport? {
        store.drain()
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(GlideReport.self, from: data)
    }

    private var archives: [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: file.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        )) ?? []
        return urls.filter { $0.lastPathComponent.hasPrefix("session-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func history() -> [GlideReport] {
        store.drain()
        return ([file] + archives).prefix(20).compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  var record = try? JSONDecoder().decode(GlideReport.self, from: data) else { return nil }
            if record.startedAt == nil {
                record.startedAt = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            return record
        }
    }

    private func archiveLast() {
        store.drain()
        let fs = FileManager.default
        guard fs.fileExists(atPath: file.path) else { return }
        let next = (archives.first.flatMap { Int($0.deletingPathExtension().lastPathComponent.dropFirst(8)) } ?? 0) + 1
        let path = file.deletingLastPathComponent().appendingPathComponent(String(format: "session-%012ld.json", next))
        do {
            try fs.copyItem(at: file, to: path)
            for older in archives.dropFirst(19) { try fs.removeItem(at: older) }
        } catch {
            print("Could not archive the previous run.")
        }
    }

    func delete() throws {
        let items = archives + [file]
        try store.clearSync {
            for item in items where FileManager.default.fileExists(atPath: item.path) {
                try FileManager.default.removeItem(at: item)
            }
        }
    }

    func start(at uptime: Double, tappedAt: Double? = nil) {
        archiveLast()
        lastReply = nil
        origin = uptime
        report = GlideReport()
        report.startedAt = Date()
        report.build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        report.performance = .init()
        report.performance?.movingFrames = 0
        report.performance?.settleLimitHits = 0
        report.performance?.tapFrames = 0
        report.performance?.tapDelayMs = 0
        if let tappedAt { report.phoneSetupMs = max(0, Int((uptime - tappedAt) * 1000)) }
        sharingSince = nil
        stalled = false
        lastWrite = ProcessInfo.processInfo.systemUptime
        persistSync(report)
    }

    func connected() { report.connectionMs = elapsed }

    func firstSound() {
        if report.firstSoundMs == nil, let setup = report.phoneSetupMs {
            report.firstSoundMs = setup + elapsed
        }
    }

    func interruption() { report.interruptions += 1; save() }

    func sharing(_ on: Bool) {
        if on {
            sharingSince = elapsed
        } else if let start = sharingSince {
            report.sharingMs += elapsed - start
            sharingSince = nil
            report.pauses += 1
            save()
        }
    }

    func tick(unavailable: Bool) {
        if unavailable && !stalled && sharingSince != nil { report.stalls += 1 }
        stalled = unavailable
        if ProcessInfo.processInfo.systemUptime - lastWrite >= 5 { save() }
    }

    func route(muted: Bool, builtIn: Bool, recordingOnly: Bool, signal: Bool) {
        if report.performance?.inputMuted != true { report.performance?.inputMuted = muted }
        report.performance?.builtInInput = builtIn
        if recordingOnly && report.performance?.recordingOnlySignal != true {
            report.performance?.recordingOnlySignal = signal
        }
    }

    func input(frames: Int, forwarded: Int, signal: Bool, status: Int32) {
        let prior = report.performance?.inputFrames ?? 0
        let sent = report.performance?.deliveredFrames ?? 0
        report.performance?.inputFrames = max(prior, frames)
        report.performance?.deliveredFrames = max(sent, forwarded)
        if report.performance?.microphoneSignal != true { report.performance?.microphoneSignal = signal }
        if status != 0 { report.performance?.inputStatus = status }
    }

    func restartedAudio() {
        let count = report.performance?.audioRestarts ?? 0
        report.performance?.audioRestarts = count + 1
    }

    private func markScreen(delay: TimeInterval? = nil) {
        guard let index = report.actions.lastIndex(where: { $0.result == .accepted || $0.link?.needsVerification == true }) else { return }
        if let delay { report.actions[index].screenMs = Int(max(0, delay) * 1000) }
        else { report.actions[index].timedOut = true }
    }

    func tapFrame(delay: TimeInterval) {
        markScreen(delay: delay)
        report.performance?.tapFrames? += 1
        report.performance?.tapDelayMs? += Int(delay * 1000)
    }

    func render(since start: Double, skipped: Bool, moving: Bool = false, settleLimit: Bool = false) {
        if settleLimit { report.performance?.settleLimitHits? += 1 }
        if moving { report.performance?.movingFrames? += 1 }
        report.performance?.rendered += 1
        report.performance?.renderMs += Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        if skipped && !moving { report.performance?.skipped += 1 }
    }

    func navigationFrame(delay: TimeInterval) {
        markScreen(delay: delay)
        guard var perf = report.performance else { return }
        perf.navigationFrames = (perf.navigationFrames ?? 0) + 1
        perf.navigationDelayMs = (perf.navigationDelayMs ?? 0) + Int(max(0, delay) * 1000)
        report.performance = perf
    }

    func navigationTimeout() {
        markScreen()
        let count = report.performance?.navigationTimeouts ?? 0
        report.performance?.navigationTimeouts = count + 1
    }

    func batch() { report.performance?.batches += 1 }

    func frameWait(since start: Double) {
        report.performance?.frameWaitMs += Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }

    func frame(age: TimeInterval) {
        let ms = Int(max(0, age) * 1000)
        report.frames += 1
        report.frameAgeTotalMs += ms
        report.maxFrameAgeMs = max(ms, report.maxFrameAgeMs)
    }

    func record(
        _ kind: GlideReport.Kind,
        _ result: GlideReport.Result,
        since start: Double,
        arrival: Double? = nil,
        scroll: GlideReport.Scroll? = nil,
        notice: GlideReport.Notice? = nil,
        islandRequested: Bool? = nil,
        link: GlideReport.LinkPath? = nil,
        pickupMs: Int? = nil,
        serviceMs: Int? = nil
    ) {
        let at = Int((start - origin) * 1000)
        let end = elapsed
        report.performance?.commandMs += end - at
        if (kind == .sleep || kind == .wait) && result == .processed {
            report.performance?.sleepMs += end - at
        }
        switch result {
        case .accepted:
            report.accepted += 1
            if report.performance?.firstInputMs == nil { report.performance?.firstInputMs = at }
            report.performance?.lastInputMs = end
        case .processed, .ended: break
        default: report.declined += 1
        }
        if report.actions.count >= 512 { report.actions.removeFirst(); report.omitted += 1 }
        report.actions.append(.init(
            atMs: at,
            durationMs: end - at,
            kind: kind,
            result: result,
            scroll: scroll,
            notice: notice,
            islandRequested: islandRequested,
            queueMs: arrival.map { max(0, Int((start - $0) * 1000)) },
            batch: report.performance?.batches,
            link: link,
            pickupMs: pickupMs,
            serviceMs: serviceMs
        ))
    }

    func finish(_ reason: GlideReport.End) {
        report.end = reason
        report.durationMs = elapsed
        if let start = sharingSince { report.sharingMs += report.durationMs - start }
        sharingSince = nil
        persistSync(report)
    }

    private func save() {
        lastWrite = ProcessInfo.processInfo.systemUptime
        var snapshot = report
        snapshot.durationMs = elapsed
        if let start = sharingSince { snapshot.sharingMs += snapshot.durationMs - start }
        store.saveAsync(snapshot, to: file)
    }

    private func persistSync(_ snapshot: GlideReport) {
        store.saveSync(snapshot, to: file)
    }
}

private final class DiagnosticsStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "skydive.diagnostics.store", qos: .utility)
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var directoryPrepared = false

    func saveAsync(_ snapshot: GlideReport, to file: URL) {
        let ticket: UInt64 = lock.withLock {
            generation &+= 1
            return generation
        }
        queue.async {
            let latest = self.lock.withLock { self.generation }
            guard ticket == latest else { return }
            self.writeOnQueue(snapshot, to: file)
        }
    }

    func saveSync(_ snapshot: GlideReport, to file: URL) {
        lock.withLock { generation &+= 1 }
        queue.sync {
            self.writeOnQueue(snapshot, to: file)
        }
    }

    func clearSync(_ body: @Sendable () throws -> Void) throws {
        lock.withLock { generation &+= 1 }
        try queue.sync {
            self.directoryPrepared = false
            try body()
        }
    }

    func drain() {
        queue.sync {}
    }

    private func writeOnQueue(_ snapshot: GlideReport, to file: URL) {
        do {
            if !directoryPrepared {
                var directory = file.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var attributes = URLResourceValues()
                attributes.isExcludedFromBackup = true
                try directory.setResourceValues(attributes)
                directoryPrepared = true
            }
            let data = try JSONEncoder().encode(snapshot)
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: file, options: .atomic)
            #endif
        } catch {
            directoryPrepared = false
            print("Skydive could not save local diagnostics.")
        }
    }
}
