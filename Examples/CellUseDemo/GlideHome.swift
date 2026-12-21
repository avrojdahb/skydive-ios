import AVFoundation
import SkydiveDeepSeek
import SwiftUI

struct GlideHome: View {
    @State private var model = ProbeModel()
    @State private var account = GlideAccount()
    @State private var live = GlideLive()
    @AppStorage("glide.connectedOnce") private var returning = false
    @State private var reconnect: Task<Void, Never>?
    private var canStart: Bool { returning || model.phoneReady }
    @State private var settings = false
    @State private var setup = false
    @State private var apiKeySheet = false
    @AppStorage("skydive.shareConsent.v2") private var shareConsent = false
    @State private var share = false
    @State private var problem = ""
    @State private var showReply = false
    @State private var inbox = ReplyInbox.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric private var orbSize = 164.0
    private let ink = Color(red: 0.09, green: 0.16, blue: 0.26)
    private let blue = Color(red: 0.14, green: 0.35, blue: 0.88)

    private var title: String {
        if reconnect != nil { return "Getting ready…" }
        if live.connected {
            if let issue = live.issue { return issue.title }
            if live.paused { return "Paused" }
            if live.quietInput { return "No sound detected" }
            if live.pendingConfirmation != nil { return "Confirm action" }
            switch live.phase {
            case .thinking: return "Thinking…"
            case .executing: return "Working…"
            case .speaking: return "Speaking…"
            case .awaitingConfirmation: return "Confirm action"
            case .paused: return "Paused"
            case .listening, .idle:
                if let note = live.note {
                    switch note.kind {
                    case .reply: return "Reply"
                    case .done: return "Done"
                    case .help: return "Needs help"
                    case .progress: return "Working"
                    }
                }
                return live.audioReady ? "Listening" : "Connecting…"
            }
        }
        if live.active { return "Starting…" }
        if !account.hasAPIKey { return "Talk to your iPhone" }
        return canStart ? "Ready to dive?" : "Connect this iPhone"
    }

    private var subtitle: String {
        if reconnect != nil { return "Keep your iPhone upright while Skydive connects." }
        if let issue = live.issue { return issue.hint }
        if let pending = live.pendingConfirmation {
            return "\(pending.reason) (\(pending.summary))"
        }
        if live.active {
            if live.quietInput || live.paused { return live.message }
            return live.note?.text ?? live.message
        }
        if !account.hasAPIKey {
            return "Add your \(account.apiProvider.displayName) API key to control apps by voice with DeepSeek V4.1 Flash."
        }
        return canStart
            ? "Starting a session shares screenshots on demand with DeepSeek V4.1 Flash via \(account.apiProvider.displayName)."
            : "Set up screen sharing and touch control on this iPhone."
    }

    private var actionTitle: String {
        if reconnect != nil { return "Cancel" }
        if live.active { return "Stop session" }
        if !account.hasAPIKey { return "Add API key" }
        return canStart ? "Start session" : "Set up phone control"
    }

    private func handleShortcut() {
        guard phase == .active, SkydiveLaunch.shared.consume() else { return }
        guard !live.active, reconnect == nil, !setup, !apiKeySheet,
              !share, !inbox.presented else { return }
        if settings {
            settings = false
            problem = "Settings closed. Tap Start session when you’re ready."
            return
        }
        account.restoreIfNeeded()
        beginSharing()
    }

    private func beginSharing() {
        if !account.hasAPIKey { apiKeySheet = true }
        else if !canStart { setup = true }
        else if shareConsent { startSession() }
        else { share = true }
    }

    private func startSession() {
        guard reconnect == nil, !live.active, account.hasAPIKey else { return }
        problem = ""
        let tap = ProcessInfo.processInfo.systemUptime
        reconnect = Task { @MainActor in
            defer { reconnect = nil }
            do {
                guard !Task.isCancelled else { return }
                try await model.restorePhone()
                guard !Task.isCancelled, phase == .active, !model.backgrounded, account.hasAPIKey else {
                    if !model.closing { await model.stop() }
                    return
                }
                live.start(model, account, tappedAt: tap)
            } catch {
                guard !Task.isCancelled else { return }
                switch error as? GlideReconnectError {
                case .pairing, .choose: setup = true
                case .tunnel: problem = "Skydive couldn’t start its local VPN. Check for another active VPN and try again."
                case .network: problem = "Check Wi-Fi and Skydive’s Local Network permission, then try again."
                case .portrait: problem = "Hold your iPhone upright and tap Start again."
                case .busy: problem = "Phone control is busy. Try again in a moment."
                default:
                    switch model.lastFailure {
                    case .needsPairing, .corruptPairingRecord, .peerAuthenticationFailed:
                        problem = "Skydive couldn’t verify your pairing. Open Settings, then Phone control to pair again."
                    case .developerModeDisabled: problem = "Turn on Developer Mode in Settings under Privacy & Security."
                    case .deviceLocked: problem = "Unlock this iPhone and try again."
                    default: problem = "Skydive couldn’t reach this iPhone. Check Wi-Fi and tap Start to retry."
                    }
                }
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 690 || textSize >= .xxLarge
            let content = VStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image("SkydiveMark").resizable().frame(width: 23, height: 23)
                    Text("Skydive")
                }
                .font(.title2.bold())
                .padding(.top, compact ? 16 : 26)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .topLeading) {
                    if account.hasAPIKey {
                        Button { inbox.open() } label: {
                            Image(systemName: "bubble.left.and.text.bubble.right").font(.title3).padding(12)
                        }
                        .accessibilityLabel("Replies")
                        .padding(.top, 14)
                        .disabled(reconnect != nil)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    Button { settings = true } label: {
                        Image(systemName: "gearshape").font(.title3).padding(12)
                    }
                    .accessibilityLabel("Settings")
                    .padding(.top, 14)
                    .disabled(live.active || reconnect != nil)
                }

                Spacer(minLength: compact ? 12 : 30)

                let d = min(orbSize, geo.size.width * 0.46, geo.size.height * (compact ? 0.15 : 0.25))
                SkydiveBloom(
                    size: d,
                    listening: live.streaming,
                    visible: !setup && !settings && !apiKeySheet && !share
                )
                .scaleEffect(reduceMotion ? 1 : (live.streaming ? 1.055 : (live.active || reconnect != nil ? 0.96 : 1)))
                .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.19), value: live.streaming)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: live.active || reconnect != nil)

                Text(title)
                    .font(.system(size: 30, weight: .bold))
                    .tracking(-0.9)
                    .padding(.top, compact ? 16 : 40)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: title)

                Text(verbatim: subtitle)
                    .lineLimit(live.note == nil ? nil : 3)
                    .privacySensitive(live.note != nil)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: subtitle)
                    .font(.body)
                    .lineSpacing(3)
                    .foregroundStyle(ink.opacity(0.73))
                    .frame(maxWidth: 320)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)

                if live.note != nil && !live.quietInput && live.pendingConfirmation == nil {
                    Button("Read full message") {
                        if let saved = inbox.items.first, saved.note == live.note { inbox.open(saved.id) }
                        else { showReply = true }
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.top, 8)
                }

                if live.pendingConfirmation != nil {
                    HStack(spacing: 12) {
                        Button("Cancel", role: .destructive) {
                            live.confirmPendingAction(approved: false)
                        }
                        .buttonStyle(.bordered)
                        Button("Confirm & continue") {
                            live.confirmPendingAction(approved: true)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.top, 16)
                }

                if live.connected {
                    HStack(spacing: 12) {
                        Button {
                            if live.paused { live.resumeFromButton(model) } else { live.pause() }
                        } label: {
                            Label(
                                live.needsUnmute ? "Unmute & resume" : (live.paused ? "Resume" : "Pause"),
                                systemImage: live.paused ? "play.fill" : "pause.fill"
                            )
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18)
                            .frame(minHeight: 44)
                            .background(.white.opacity(0.88), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        if live.isTaskRunning || live.phase == .speaking {
                            Button {
                                live.interruptCurrentTask()
                            } label: {
                                Label("Interrupt", systemImage: "hand.raised.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: 44)
                                    .background(.orange.opacity(0.18), in: Capsule())
                                    .foregroundStyle(.orange)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 20)
                }

                if !live.active && reconnect == nil {
                    if !problem.isEmpty {
                        Text(problem).foregroundStyle(.red).padding(.top, 16)
                    } else if !live.message.isEmpty && account.hasAPIKey {
                        Text(live.message).font(.subheadline).foregroundStyle(.secondary).padding(.top, 14)
                    }
                }

                Spacer(minLength: compact ? 16 : 40)

                Button {
                    if let reconnect { reconnect.cancel() }
                    else if live.active { live.stop() }
                    else { beginSharing() }
                } label: {
                    HStack(spacing: 10) {
                        if live.active { Image(systemName: "stop.fill") }
                        else if reconnect == nil && account.hasAPIKey && canStart {
                            Image(systemName: "waveform").font(.title3.weight(.semibold))
                        }
                        Text(actionTitle).font(.headline)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20).padding(.vertical, 15)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .background {
                        Capsule().fill(LinearGradient(
                            colors: live.active
                                ? [Color(red: 0.85, green: 0.17, blue: 0.23), Color(red: 0.72, green: 0.08, blue: 0.17)]
                                : [Color(red: 0.07, green: 0.42, blue: 0.92), blue, Color(red: 0.18, green: 0.23, blue: 0.78)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                        .overlay(Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 1))
                        .shadow(color: (live.active ? Color.red : blue).opacity(0.20), radius: 14, y: 7)
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 380)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: live.active)

                if live.streaming {
                    let tokens = live.sessionUsage.totalTokens
                    let cost = String(format: "$%.4f", live.sessionUsage.estimatedCostUSD)
                    Label(
                        tokens > 0
                            ? "DeepSeek V4.1 Flash · \(tokens) tokens (\(cost))"
                            : "Powered by DeepSeek V4.1 Flash · On-demand screen sharing",
                        systemImage: "dot.radiowaves.left.and.right"
                    )
                    .font(.footnote)
                    .foregroundStyle(ink.opacity(0.75))
                    .padding(.top, 18)
                } else if !live.active && account.hasAPIKey && canStart && reconnect == nil {
                    Text("Pause or stop anytime · DeepSeek \(account.reasoningEffort.displayName)")
                        .font(.footnote)
                        .foregroundStyle(ink.opacity(0.67))
                        .padding(.top, 18)
                }

                Color.clear.frame(height: compact ? 12 : 30).accessibilityHidden(true)
            }
            .padding(.horizontal, 24)

            if textSize.isAccessibilitySize {
                ScrollView { content.frame(minHeight: geo.size.height) }
                    .scrollBounceBehavior(.basedOnSize)
            } else {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(ink)
        .tint(blue)
        .background(
            LinearGradient(
                colors: [Color(red: 0.88, green: 0.94, blue: 1), Color(red: 0.98, green: 0.99, blue: 1)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        )
        .preferredColorScheme(.light)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.75), trigger: live.connected) { was, now in !was && now }
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.85), trigger: live.connected) { was, now in was && !now }
        .onChange(of: live.note) { _, note in if note == nil { showReply = false } }
        .onChange(of: account.hasAPIKey) { _, hasKey in
            if !hasKey { inbox.presented = false; inbox.clear() }
        }
        .sheet(isPresented: $inbox.presented) { ReplyHistory(live: live, inbox: inbox) }
        .sheet(isPresented: $showReply) {
            NavigationStack {
                ScrollView {
                    Text(verbatim: live.note?.text ?? "").privacySensitive()
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                }
                .navigationTitle("Skydive")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { showReply = false } }
                .safeAreaInset(edge: .bottom) {
                    Button("Stop session", role: .destructive) { live.stop() }.padding()
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $settings) {
            SkydiveSettings(model: model, account: account, diagnostics: live.diagnostics)
                .onDisappear { if !account.hasAPIKey { problem = "" } }
        }
        .sheet(isPresented: $setup) {
            NavigationStack {
                PhoneSetup(model: model, account: account)
            }
        }
        .sheet(isPresented: $apiKeySheet) {
            DeepSeekAPIKeySetupSheet(account: account)
        }
        .alert("Share screen with \(account.apiProvider.displayName)?", isPresented: $share) {
            Button("Start listening") { shareConsent = true; startSession() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("When you tap Start or run the Start Skydive shortcut, screenshots during active tasks are sent directly to \(account.apiProvider.displayName) (\(account.apiProvider.hostDisplayName)) using DeepSeek V4.1 Flash. Screenshots and audio are never saved locally by default. Sharing continues until you Pause or Stop.")
        }
        .onChange(of: SkydiveLaunch.shared.pending, initial: true) { _, _ in handleShortcut() }
        .onChange(of: phase) { _, phase in
            if phase == .background { reconnect?.cancel(); live.background(true) }
            if phase == .active { account.restoreIfNeeded(); live.background(false) }
            model.sceneChanged(isBackground: phase == .background, streamingAudio: live.streaming)
            if phase == .active { handleShortcut() }
        }
    }
}

// MARK: - First-Run API Key Setup Sheet (OpenCode Go & Direct DeepSeek)

private struct DeepSeekAPIKeySetupSheet: View {
    @Bindable var account: GlideAccount
    @Environment(\.dismiss) private var dismiss
    @State private var draftKey = ""
    @State private var saveError = ""

    private var keyPlaceholder: String {
        account.apiProvider == .openCodeGo ? "oc_sk_… (OpenCode Go key)" : "sk-… (DeepSeek API key)"
    }

    private var providerFooter: String {
        if account.apiProvider == .openCodeGo {
            return "Stored in this iPhone’s Keychain (WhenUnlockedThisDeviceOnly). Connects directly to https://opencode.ai/inference/go/openai/v1 using deepseek-v4.1-flash (DeepSeek-V4.1-Flash-1214). In OpenCode Console → Settings → Privacy, select Global under Regions to enable DeepSeek V4.1 Flash."
        }
        return "Stored in this iPhone’s Keychain (WhenUnlockedThisDeviceOnly). Connects directly to https://api.deepseek.com using deepseek-flash (DeepSeek-V4.1-Flash-1214) with no intermediary server."
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Provider") {
                    Picker("Provider", selection: $account.apiProvider) {
                        ForEach(DeepSeekAPIProvider.allCases) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Model", value: "\(account.activeModelID) (V4.1-Flash-1214)")
                    LabeledContent("Endpoint", value: account.apiProvider.hostDisplayName)
                }

                Section {
                    SecureField(keyPlaceholder, text: $draftKey)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .privacySensitive()
                } header: {
                    Text("\(account.apiProvider.displayName) API Key")
                } footer: {
                    Text(providerFooter)
                }

                if !saveError.isEmpty {
                    Section {
                        Text(saveError).foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        saveError = ""
                        do {
                            try account.saveAPIKey(draftKey)
                            draftKey = ""
                            Task { await account.testConnection() }
                        } catch {
                            saveError = error.localizedDescription
                        }
                    } label: {
                        HStack {
                            Text("Save & Test Connection")
                            Spacer()
                            if account.testingConnection { ProgressView() }
                        }
                    }
                    .disabled(draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || account.testingConnection)

                    if let result = account.lastTestResult {
                        Label("Connected to \(result.model) (\(result.latencyMs) ms)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        if let goUsage = account.openCodeGoUsage, !goUsage.compactSummary.isEmpty {
                            LabeledContent("OpenCode Go quota", value: goUsage.compactSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if let testError = account.lastTestError {
                        Label(testError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("API Key Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if account.hasAPIKey {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.bold()
                    }
                }
            }
        }
    }
}

// MARK: - Settings

private struct SkydiveSettings: View {
    let model: ProbeModel
    @Bindable var account: GlideAccount
    let diagnostics: GlideDiagnostics
    @Environment(\.dismiss) private var dismiss
    @AppStorage("skydive.shareConsent.v2") private var consent = false
    @AppStorage("launch.disabled") private var launchDisabled = false
    @AppStorage("launch.alarmRoutine") private var alarmRoutine = false

    @State private var draftAPIKey = ""
    @State private var keyStatus = ""
    @State private var checkingPhone = false
    @State private var screenCheck = ""
    @State private var confirmClearKey = false
    @State private var confirmResetUsage = false
    @State private var keyError = false
    @State private var destination: Destination?

    private enum Destination: String, Identifiable {
        case phone, usage
        var id: String { rawValue }
    }

    private var availableAppleVoices: [AVSpeechSynthesisVoice] {
        let langPrefix = String((Locale.current.language.languageCode?.identifier ?? "en"))
        let matching = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(langPrefix) }
        return matching.isEmpty ? Array(AVSpeechSynthesisVoice.speechVoices().prefix(12)) : matching
    }

    private var apiKeyPrompt: String {
        if account.hasAPIKey {
            return "Replace \(account.apiProvider.displayName) API key"
        }
        return account.apiProvider == .openCodeGo
            ? "Enter OpenCode Go API key (oc_sk_…)"
            : "Enter DeepSeek API key (sk-…)"
    }

    private var apiFooterText: String {
        if account.apiProvider == .openCodeGo {
            return "Your OpenCode Go key stays in this iPhone’s Keychain and connects directly to https://opencode.ai/inference/go/openai/v1. Enable Global under OpenCode Console → Settings → Privacy → Regions for DeepSeek V4.1 Flash."
        }
        return "Your API key stays in this iPhone’s Keychain and is sent directly to https://api.deepseek.com."
    }

    private var voiceFooterText: String {
        if account.apiProvider == .openCodeGo {
            return "OpenCode Go uses Apple On-Device Speech for voice recognition and spoken replies at no extra API cost. Switch to Direct DeepSeek API above if you want DeepSeek’s /v1/tools/asr and /v1/tools/tts speech endpoints."
        }
        return "DeepSeek Speech uses /v1/tools/asr with on-device voice activity detection and /v1/tools/tts streaming audio. Switch to Apple On-Device Speech for local recognition and synthesis."
    }

    private func runPhoneCheck() async {
        defer { checkingPhone = false }
        screenCheck = "Checking screen capture…"
        do {
            try await model.restorePhone()
            try Task.checkCancellation()
            screenCheck = "Screen capture is working."
        } catch {
            screenCheck = "Couldn’t connect. Check Phone control and try again."
        }
        if !model.closing && (model.hasSession || model.connecting) { await model.stop() }
    }

    var body: some View {
        NavigationStack {
            Form {
                // 1. Provider, API Key & Connection Test
                Section {
                    Picker("Provider", selection: $account.apiProvider) {
                        ForEach(DeepSeekAPIProvider.allCases) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                    LabeledContent("Model", value: "\(account.activeModelID) (V4.1-Flash-1214)")
                    LabeledContent("Endpoint", value: account.apiProvider.hostDisplayName)
                    LabeledContent("Saved key", value: account.maskedAPIKey)
                    SecureField(apiKeyPrompt, text: $draftAPIKey)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .privacySensitive()

                    if !draftAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Save API key to Keychain") {
                            do {
                                try account.saveAPIKey(draftAPIKey)
                                draftAPIKey = ""
                                keyStatus = "API key saved securely in Keychain."
                            } catch {
                                keyStatus = error.localizedDescription
                            }
                        }
                    }

                    Button {
                        Task { await account.testConnection() }
                    } label: {
                        HStack {
                            Label("Test \(account.apiProvider.displayName) connection", systemImage: "bolt.horizontal.circle")
                            Spacer()
                            if account.testingConnection { ProgressView() }
                        }
                    }
                    .disabled(!account.hasAPIKey || account.testingConnection)

                    if let result = account.lastTestResult {
                        Label("Connected · \(result.model) · \(result.latencyMs) ms", systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.green)
                    } else if let error = account.lastTestError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    } else if !keyStatus.isEmpty {
                        Text(keyStatus).font(.subheadline).foregroundStyle(.secondary)
                    }

                    if account.apiProvider == .openCodeGo,
                       let goUsage = account.openCodeGoUsage,
                       !goUsage.compactSummary.isEmpty {
                        LabeledContent("Go quota used", value: goUsage.compactSummary)
                            .font(.subheadline)
                    }

                    if account.hasAPIKey {
                        Button("Remove API key", role: .destructive) { confirmClearKey = true }
                    }
                } header: {
                    Text("DeepSeek / OpenCode Go API")
                } footer: {
                    Text(apiFooterText)
                }

                // 2. Reasoning Effort & Execution Budgets
                Section {
                    Picker("Reasoning effort", selection: $account.reasoningEffort) {
                        ForEach(DeepSeekReasoningEffort.allCases) { level in
                            Text(level.displayName).tag(level)
                        }
                    }
                    Toggle("Adaptive effort", isOn: $account.adaptiveEffort)
                    Stepper("Max actions per task: \(account.maxActionsPerTask)", value: $account.maxActionsPerTask, in: 3...60, step: 1)
                    Picker("Max task duration", selection: $account.maxTaskDurationSeconds) {
                        Text("30 seconds").tag(30)
                        Text("60 seconds").tag(60)
                        Text("90 seconds").tag(90)
                        Text("2 minutes").tag(120)
                        Text("3 minutes").tag(180)
                    }
                } header: {
                    Text("Agent & Budgets")
                } footer: {
                    Text("Adaptive effort uses fast non-thinking responses for simple single-step queries and escalates to your selected reasoning effort for complex multi-step control.")
                }

                // 3. Voice Provider & Voice Selection
                Section {
                    if account.apiProvider.supportsDeepSeekNativeSpeech {
                        Picker("Voice provider", selection: $account.voiceProviderMode) {
                            ForEach(VoiceProviderMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                    } else {
                        LabeledContent("Voice provider", value: VoiceProviderMode.appleLocalOnly.displayName)
                    }

                    Toggle("Spoken replies", isOn: $account.spokenRepliesEnabled)

                    if account.spokenRepliesEnabled {
                        if account.effectiveVoiceProviderMode.usesDeepSeekTTS {
                            Picker("DeepSeek voice", selection: $account.deepSeekVoice) {
                                ForEach(DeepSeekVoice.allCases) { voice in
                                    Text(voice.displayName).tag(voice)
                                }
                            }
                        } else {
                            Picker("Apple voice", selection: $account.appleVoiceIdentifier) {
                                Text("System Default").tag("")
                                ForEach(availableAppleVoices, id: \.identifier) { voice in
                                    Text("\(voice.name) (\(voice.language))").tag(voice.identifier)
                                }
                            }
                        }
                    }

                    Toggle("Allow voice interruption (barge-in)", isOn: $account.allowBargeIn)

                    NavigationLink { MicrophoneCheck() } label: {
                        Label("Test microphone", systemImage: "mic")
                    }
                } header: {
                    Text("Voice")
                } footer: {
                    Text(voiceFooterText)
                }

                // 4. Phone Control, Action Button & Direct Launch
                Section("Phone Control") {
                    Button { destination = .phone } label: {
                        Label("Phone control & pairing", systemImage: "iphone")
                    }
                    NavigationLink {
                        Form {
                            Section("Set up the Action Button") {
                                Text("1. Open iPhone Settings and choose Action Button.")
                                Text("2. Swipe to Shortcut, then tap Choose a Shortcut.")
                                Text("3. Search for Start Skydive and select it.")
                            }
                            Section {
                                Text("Press and hold the Action Button to open Skydive. Unlock your iPhone if asked.")
                                Text("Once set up, this starts a DeepSeek-powered voice session using your sharing confirmation preference.")
                            }
                        }.navigationTitle("Action Button")
                    } label: {
                        Label("Action Button", systemImage: "button.vertical.left.press")
                    }
                    Toggle("Open apps directly", isOn: Binding(get: { !launchDisabled }, set: { launchDisabled = !$0 }))
                    if !launchDisabled { Toggle("Use my alarm shortcut", isOn: $alarmRoutine) }
                    Button { checkingPhone = true } label: {
                        HStack {
                            Label("Test phone control", systemImage: "checkmark.circle")
                            Spacer()
                            if checkingPhone { ProgressView() }
                        }
                    }
                    if !screenCheck.isEmpty {
                        Label(screenCheck, systemImage: "iphone").font(.subheadline)
                    }
                }

                // 5. Usage, Cost & Session History
                Section {
                    LabeledContent("Total tokens", value: account.cumulativeUsage.totalTokens.formatted())
                    LabeledContent("Prompt cache hits", value: account.cumulativeUsage.cacheHitTokens.formatted())
                    LabeledContent("Estimated API cost", value: String(format: "$%.4f", account.cumulativeUsage.estimatedCostUSD))
                    Button { destination = .usage } label: {
                        Label("Usage & session history", systemImage: "chart.bar")
                    }
                    if account.cumulativeUsage.totalTokens > 0 || account.cumulativeUsage.estimatedCostUSD > 0 {
                        Button("Reset cumulative usage", role: .destructive) { confirmResetUsage = true }
                    }
                } header: {
                    Text("Usage & Cost")
                } footer: {
                    Text("Estimated from official DeepSeek-V4.1-Flash-1214 peak/off-peak token rates and speech API billing.")
                }

                // 6. Privacy & Consent
                ReplyPreferences()

                Section {
                    if consent {
                        Button("Ask before sharing next time") { consent = false }
                    } else {
                        Label("Skydive will ask before sharing your screen on next session", systemImage: "hand.raised")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Screenshot Sharing Consent")
                } footer: {
                    Text("Skydive never saves screenshots, voice transcripts, or raw microphone recordings by default. Sensitive or irreversible actions require explicit confirmation.")
                }

                Section {
                    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
                    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
                    LabeledContent("Skydive", value: "\(version) (build \(build))")
                } footer: {
                    Text("Standalone DeepSeek V4.1-Flash-1214 iPhone assistant.")
                }
            }
            .disabled(checkingPhone)
            .interactiveDismissDisabled(checkingPhone)
            .task(id: checkingPhone) { if checkingPhone { await runPhoneCheck() } }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() }.disabled(checkingPhone) }
            .sheet(item: $destination) { item in
                switch item {
                case .phone: NavigationStack { PhoneSetup(model: model, account: account) }
                case .usage: RunDetails(diagnostics: diagnostics, account: account)
                }
            }
            .confirmationDialog("Remove saved DeepSeek API key?", isPresented: $confirmClearKey, titleVisibility: .visible) {
                Button("Remove API key", role: .destructive) {
                    do { try account.clearAPIKey(); consent = false; dismiss() }
                    catch { keyError = true }
                }
            }
            .confirmationDialog("Reset cumulative token and cost counters?", isPresented: $confirmResetUsage, titleVisibility: .visible) {
                Button("Reset counters", role: .destructive) { account.resetCumulativeUsage() }
            }
            .alert("Couldn’t remove API key", isPresented: $keyError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Unlock your iPhone and try again.")
            }
        }
        .multilineTextAlignment(.leading)
    }
}

// MARK: - Usage & Session History Details

private struct RunDetails: View {
    let diagnostics: GlideDiagnostics
    let account: GlideAccount
    @State private var history: [GlideReport] = []
    @State private var selected = 0
    @State private var confirmDelete = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    private func label(_ index: Int) -> String {
        let stamp = history[index].startedAt?.formatted(date: .abbreviated, time: .standard) ?? "Earlier run"
        return index == 0 ? "Latest · " + stamp : stamp
    }

    var body: some View {
        NavigationStack {
            List {
                if account.apiProvider == .openCodeGo, let goUsage = account.openCodeGoUsage {
                    Section("OpenCode Go Quota") {
                        if let rolling = goUsage.usage.rolling {
                            LabeledContent("5-hour rolling", value: "\(rolling.percent)% (\(rolling.status))")
                        }
                        if let weekly = goUsage.usage.weekly {
                            LabeledContent("Weekly", value: "\(weekly.percent)% (\(weekly.status))")
                        }
                        if let monthly = goUsage.usage.monthly {
                            LabeledContent("Monthly", value: "\(monthly.percent)% (\(monthly.status))")
                        }
                    }
                }

                Section("Cumulative DeepSeek Usage") {
                    LabeledContent("Provider", value: account.apiProvider.displayName)
                    LabeledContent("Total tokens", value: account.cumulativeUsage.totalTokens.formatted())
                    LabeledContent("Input / Cache hits", value: "\(account.cumulativeUsage.promptTokens.formatted()) / \(account.cumulativeUsage.cacheHitTokens.formatted())")
                    LabeledContent("Output / Reasoning", value: "\(account.cumulativeUsage.completionTokens.formatted()) / \(account.cumulativeUsage.reasoningTokens.formatted())")
                    LabeledContent("ASR audio billed", value: "\(account.cumulativeUsage.asrBilledSeconds) s")
                    LabeledContent("TTS characters billed", value: account.cumulativeUsage.ttsBilledCharacters.formatted())
                    LabeledContent("Estimated list value", value: String(format: "$%.4f", account.cumulativeUsage.estimatedCostUSD))
                }

                if history.indices.contains(selected) {
                    let run = history[selected]
                    Section("Session history") {
                        Picker("Run", selection: $selected) {
                            ForEach(history.indices, id: \.self) { i in Text(label(i)).tag(i) }
                        }.pickerStyle(.navigationLink)
                        if let build = run.build { LabeledContent("Build", value: build) }
                        LabeledContent("Actions delivered", value: String(run.accepted))
                        LabeledContent("Commands declined", value: String(run.declined))
                        if let rate = run.actionSuccessRate {
                            LabeledContent("Action success rate", value: rate.formatted(.percent.precision(.fractionLength(0...1))))
                        }
                        if let timeouts = run.performance?.navigationTimeouts {
                            LabeledContent("Screen update timeouts", value: String(timeouts))
                        }
                    }

                    if let ds = run.deepSeek {
                        Section("Session DeepSeek Metrics") {
                            LabeledContent("Model", value: "\(ds.model) (\(ds.modelVersion))")
                            LabeledContent("Reasoning effort", value: ds.reasoningEffort)
                            LabeledContent("Voice provider", value: ds.voiceProvider)
                            LabeledContent("Tokens (in / out)", value: "\(ds.promptTokens.formatted()) / \(ds.completionTokens.formatted())")
                            LabeledContent("Cache hit tokens", value: ds.cacheHitTokens.formatted())
                            LabeledContent("API requests / avg latency", value: "\(ds.apiRequests) · \(ds.averageAPILatencyMs) ms")
                            LabeledContent("Estimated session cost", value: String(format: "$%.4f", ds.estimatedCostUSD))
                        }
                    }

                    if let perf = run.performance {
                        Section("Performance") {
                            if let span = perf.inputSpanMs {
                                LabeledContent("First to last input", value: String(format: "%.2f s", Double(span) / 1000))
                            }
                            if let frames = perf.navigationFrames, frames > 0 {
                                LabeledContent("Screen update after navigation", value: "\((perf.navigationDelayMs ?? 0) / frames) ms avg")
                            }
                            if let taps = perf.tapFrames, taps > 0 {
                                LabeledContent("Screen update after tap", value: "\((perf.tapDelayMs ?? 0) / taps) ms avg")
                            }
                            if let signal = perf.microphoneSignal {
                                LabeledContent("Microphone signal", value: signal ? "Detected" : "Silent")
                            }
                            LabeledContent("Waiting for frames", value: "\(perf.frameWaitMs) ms")
                            LabeledContent("Average frame processing", value: "\(perf.renderMs / max(1, perf.rendered)) ms")
                            LabeledContent("Duplicate frames skipped", value: String(perf.skipped))
                        }
                    }

                    Section("Session") {
                        LabeledContent("End reason", value: run.end?.rawValue ?? "Incomplete report")
                        if let code = run.serviceCode {
                            LabeledContent("Service error", value: code)
                        }
                        LabeledContent("Duration", value: "\(run.durationMs / 1000) s")
                        if let ms = run.phoneSetupMs { LabeledContent("Phone setup", value: "\(ms) ms") }
                        if let ms = run.firstSoundMs { LabeledContent("Start to first sound", value: "\(ms) ms") }
                        if let ms = run.connectionMs { LabeledContent("Session start", value: "\(ms) ms") }
                        LabeledContent("Audio interruptions", value: String(run.interruptions))
                        LabeledContent("Average frame age", value: "\(run.meanFrameAgeMs) ms")
                        LabeledContent("Control stalls", value: String(run.stalls))
                    }

                    Section("Timeline · newest first") {
                        if run.omitted > 0 { Text("\(run.omitted) earlier events omitted") }
                        ForEach(run.actions.indices.reversed(), id: \.self) { i in
                            RunEventRow(action: run.actions[i])
                        }
                    }

                    Section {
                        Button("Delete history", role: .destructive) { confirmDelete = true }
                            .confirmationDialog("Delete all local session reports?", isPresented: $confirmDelete, titleVisibility: .visible) {
                                Button("Delete all reports", role: .destructive) {
                                    do { try diagnostics.delete(); dismiss() } catch { failed = true }
                                }
                            }
                        if failed { Text("Couldn’t delete the report.") }
                    } footer: {
                        Text("The last 20 runs stay on this iPhone. Reports contain timing, token counts, and action categories only—never screenshots, audio, transcripts, typed text, or replies.")
                    }
                } else {
                    Text("No report yet. Your next live session will save a report here.")
                }
            }
            .navigationTitle("Usage & history")
            .task {
                history = diagnostics.history()
                await account.refreshOpenCodeGoUsage()
            }
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

private struct RunEventRow: View {
    let action: GlideReport.Action
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(action.notice?.rawValue.capitalized ?? action.kind.rawValue.capitalized)
                    .font(.subheadline.weight(.medium))
                if let scroll = action.scroll { Text(scroll.rawValue).font(.caption) }
                Spacer()
                Text(String(format: "%.2f s", Double(action.atMs) / 1000)).monospacedDigit()
            }
            if action.notice == nil {
                Text("\(action.result.rawValue) · \(action.durationMs) ms")
                if let link = action.link { Text(link.label) }
                if let pickup = action.pickupMs, let service = action.serviceMs {
                    Text("Pickup \(pickup) ms · App service \(service) ms")
                }
                if let ms = action.screenMs { Text("Screen updated in \(ms) ms") }
                if action.timedOut == true { Text("Screen update timed out").foregroundStyle(.orange) }
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}
