import Foundation
import Security
import SkydiveDeepSeek

struct GlideError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Stores the DeepSeek API key exclusively in the iOS Keychain (`WhenUnlockedThisDeviceOnly`).
/// Never writes keys to UserDefaults, diagnostic files, or logs.
struct DeepSeekKeychainVault: Sendable {
    let service: String
    let account: String

    init(
        service: String = (Bundle.main.bundleIdentifier ?? "com.skydive.app") + ".deepseek",
        account: String = "api_key"
    ) {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    func readAPIKey() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return nil
        }
        return key
    }

    func saveAPIKey(_ rawKey: String) throws {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw GlideError("Enter a valid DeepSeek API key.")
        }
        let data = Data(key.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let addQuery = baseQuery.merging(attributes) { _, new in new }
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw GlideError("Unlock your iPhone to save your DeepSeek API key in Keychain.")
        }
    }

    func clearAPIKey() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GlideError("Couldn’t remove the saved DeepSeek API key. Unlock your iPhone and try again.")
        }
    }

    static func maskedPreview(_ key: String?) -> String {
        guard let key, !key.isEmpty else { return "Not configured" }
        if key.count <= 8 { return "••••••••" }
        return "\(key.prefix(4))••••\(key.suffix(4))"
    }
}

/// Manages OpenCode Go / DeepSeek API credentials, user preferences (provider, reasoning effort,
/// voice provider, budgets), connection testing, OpenCode Go quota meters, and local numeric token/cost accounting.
@MainActor @Observable final class GlideAccount {
    private enum Keys {
        static let apiProvider = "deepseek.apiProvider"
        static let reasoningEffort = "deepseek.reasoningEffort"
        static let adaptiveEffort = "deepseek.adaptiveEffort"
        static let voiceProvider = "deepseek.voiceProvider"
        static let deepSeekVoice = "deepseek.voice"
        static let appleVoiceID = "deepseek.appleVoiceID"
        static let spokenReplies = "deepseek.spokenReplies"
        static let allowBargeIn = "deepseek.allowBargeIn"
        static let maxActions = "deepseek.maxActions"
        static let maxDuration = "deepseek.maxDuration"
        static let baseURL = "deepseek.baseURL"
    }

    private let vault = DeepSeekKeychainVault()
    private let defaults = UserDefaults.standard
    private let usageFile = URL.applicationSupportDirectory.appending(path: "DeepSeek/usage-ledger.json")

    private(set) var hasAPIKey: Bool = false
    private(set) var maskedAPIKey: String = "Not configured"
    private(set) var testingConnection = false
    private(set) var lastTestResult: DeepSeekConnectionTestResult?
    private(set) var lastTestError: String?
    private(set) var openCodeGoUsage: OpenCodeGoUsageSnapshot?
    private(set) var cumulativeUsage = DeepSeekUsageLedger()

    /// Convenience alias used across views to check whether credentials are ready.
    var signedIn: Bool { hasAPIKey }

    var apiProvider: DeepSeekAPIProvider {
        didSet {
            defaults.set(apiProvider.rawValue, forKey: Keys.apiProvider)
            if oldValue != apiProvider {
                lastTestResult = nil
                lastTestError = nil
                if apiProvider == .openCodeGo {
                    // OpenCode Go does not serve DeepSeek's /v1/tools/asr or /v1/tools/tts; default safely to Apple Speech.
                    if voiceProviderMode.usesDeepSeekASR || voiceProviderMode.usesDeepSeekTTS {
                        voiceProviderMode = .appleLocalOnly
                    }
                } else {
                    openCodeGoUsage = nil
                }
            }
        }
    }

    var activeModelID: String {
        apiProvider.defaultModel
    }

    var effectiveVoiceProviderMode: VoiceProviderMode {
        apiProvider.supportsDeepSeekNativeSpeech ? voiceProviderMode : .appleLocalOnly
    }

    var reasoningEffort: DeepSeekReasoningEffort {
        didSet { defaults.set(reasoningEffort.rawValue, forKey: Keys.reasoningEffort) }
    }

    var adaptiveEffort: Bool {
        didSet { defaults.set(adaptiveEffort, forKey: Keys.adaptiveEffort) }
    }

    var voiceProviderMode: VoiceProviderMode {
        didSet { defaults.set(voiceProviderMode.rawValue, forKey: Keys.voiceProvider) }
    }

    var deepSeekVoice: DeepSeekVoice {
        didSet { defaults.set(deepSeekVoice.rawValue, forKey: Keys.deepSeekVoice) }
    }

    var appleVoiceIdentifier: String {
        didSet { defaults.set(appleVoiceIdentifier, forKey: Keys.appleVoiceID) }
    }

    var spokenRepliesEnabled: Bool {
        didSet { defaults.set(spokenRepliesEnabled, forKey: Keys.spokenReplies) }
    }

    var allowBargeIn: Bool {
        didSet { defaults.set(allowBargeIn, forKey: Keys.allowBargeIn) }
    }

    var maxActionsPerTask: Int {
        didSet {
            let clamped = max(3, min(60, maxActionsPerTask))
            if maxActionsPerTask != clamped { maxActionsPerTask = clamped }
            defaults.set(clamped, forKey: Keys.maxActions)
        }
    }

    var maxTaskDurationSeconds: Int {
        didSet {
            let clamped = max(20, min(240, maxTaskDurationSeconds))
            if maxTaskDurationSeconds != clamped { maxTaskDurationSeconds = clamped }
            defaults.set(clamped, forKey: Keys.maxDuration)
        }
    }

    init() {
        let d = UserDefaults.standard
        let resolvedProvider = d.string(forKey: Keys.apiProvider).flatMap(DeepSeekAPIProvider.init(rawValue:)) ?? .openCodeGo
        apiProvider = resolvedProvider
        reasoningEffort = d.string(forKey: Keys.reasoningEffort).flatMap(DeepSeekReasoningEffort.init(rawValue:)) ?? .low
        adaptiveEffort = d.object(forKey: Keys.adaptiveEffort) as? Bool ?? true
        let savedVoiceMode = d.string(forKey: Keys.voiceProvider).flatMap(VoiceProviderMode.init(rawValue:))
        if let savedVoiceMode {
            voiceProviderMode = resolvedProvider.supportsDeepSeekNativeSpeech ? savedVoiceMode : .appleLocalOnly
        } else {
            voiceProviderMode = resolvedProvider.defaultVoiceProviderMode
        }
        deepSeekVoice = d.string(forKey: Keys.deepSeekVoice).flatMap(DeepSeekVoice.init(rawValue:)) ?? .stella
        appleVoiceIdentifier = d.string(forKey: Keys.appleVoiceID) ?? ""
        spokenRepliesEnabled = d.object(forKey: Keys.spokenReplies) as? Bool ?? true
        allowBargeIn = d.object(forKey: Keys.allowBargeIn) as? Bool ?? true
        let savedActions = d.integer(forKey: Keys.maxActions)
        maxActionsPerTask = savedActions > 0 ? max(3, min(60, savedActions)) : 20
        let savedDuration = d.integer(forKey: Keys.maxDuration)
        maxTaskDurationSeconds = savedDuration > 0 ? max(20, min(240, savedDuration)) : 90

        restoreIfNeeded()
        loadCumulativeUsage()
    }

    func restoreIfNeeded() {
        let key = vault.readAPIKey()
        hasAPIKey = key != nil
        maskedAPIKey = DeepSeekKeychainVault.maskedPreview(key)
    }

    func saveAPIKey(_ key: String) throws {
        try vault.saveAPIKey(key)
        if let inferred = DeepSeekAPIProvider.inferred(fromAPIKey: key), apiProvider != inferred {
            apiProvider = inferred
        }
        lastTestResult = nil
        lastTestError = nil
        openCodeGoUsage = nil
        restoreIfNeeded()
    }

    func clearAPIKey() throws {
        try vault.clearAPIKey()
        lastTestResult = nil
        lastTestError = nil
        openCodeGoUsage = nil
        restoreIfNeeded()
    }

    func currentAPIKey() -> String? {
        vault.readAPIKey()
    }

    func makeClientConfiguration(sessionID: String = UUID().uuidString) -> DeepSeekConfiguration {
        let overrideURL = defaults.string(forKey: Keys.baseURL).flatMap(URL.init(string:))
        let baseURL = overrideURL ?? apiProvider.defaultBaseURL
        return DeepSeekConfiguration(
            provider: apiProvider,
            baseURL: baseURL,
            model: apiProvider.defaultModel,
            reasoningEffort: reasoningEffort,
            adaptiveEffort: adaptiveEffort,
            requestTimeout: apiProvider == .openCodeGo ? 60 : 45,
            sessionID: sessionID
        )
    }

    func makeTaskBudget() -> AutonomousTaskBudget {
        AutonomousTaskBudget(
            maxActions: maxActionsPerTask,
            maxDecisions: min(150, maxActionsPerTask + 10),
            maxDurationSeconds: TimeInterval(maxTaskDurationSeconds)
        )
    }

    func makeVoiceConfiguration() -> DeepSeekVoiceEngine.Configuration {
        DeepSeekVoiceEngine.Configuration(
            providerMode: effectiveVoiceProviderMode,
            deepSeekVoice: deepSeekVoice,
            appleVoiceIdentifier: appleVoiceIdentifier,
            spokenRepliesEnabled: spokenRepliesEnabled,
            allowBargeIn: allowBargeIn
        )
    }

    func makeAPIClient(sessionID: String = UUID().uuidString) -> DeepSeekAPIClient {
        let keychain = vault
        return DeepSeekAPIClient(
            configuration: makeClientConfiguration(sessionID: sessionID),
            apiKeyProvider: { keychain.readAPIKey() }
        )
    }

    func testConnection() async {
        guard !testingConnection else { return }
        testingConnection = true
        lastTestError = nil
        defer { testingConnection = false }

        let client = makeAPIClient()
        do {
            let result = try await client.testConnection()
            lastTestResult = result
            let usage = await client.usageLedger
            recordUsageDelta(usage)
            if apiProvider == .openCodeGo {
                openCodeGoUsage = try? await client.fetchOpenCodeGoUsage()
            }
        } catch {
            lastTestResult = nil
            lastTestError = error.localizedDescription
        }
    }

    func refreshOpenCodeGoUsage() async {
        guard hasAPIKey, apiProvider == .openCodeGo else { return }
        let client = makeAPIClient()
        if let snapshot = try? await client.fetchOpenCodeGoUsage() {
            openCodeGoUsage = snapshot
        }
    }

    func recordUsageDelta(_ sessionUsage: DeepSeekUsageLedger) {
        guard sessionUsage.requestCount > 0 || sessionUsage.asrBilledSeconds > 0 || sessionUsage.ttsBilledCharacters > 0 else {
            return
        }
        cumulativeUsage.merge(sessionUsage)
        persistCumulativeUsage()
    }

    func resetCumulativeUsage() {
        cumulativeUsage = DeepSeekUsageLedger()
        try? FileManager.default.removeItem(at: usageFile)
    }

    private func loadCumulativeUsage() {
        guard let data = try? Data(contentsOf: usageFile),
              let decoded = try? JSONDecoder().decode(DeepSeekUsageLedger.self, from: data) else { return }
        cumulativeUsage = decoded
    }

    private func persistCumulativeUsage() {
        do {
            var dir = usageFile.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dir.setResourceValues(values)
            let data = try JSONEncoder().encode(cumulativeUsage)
            #if os(iOS)
            try data.write(to: usageFile, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: usageFile, options: .atomic)
            #endif
        } catch {
            // Usage persistence errors never interrupt sessions.
        }
    }
}
