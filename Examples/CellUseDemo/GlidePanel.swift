import CellUse
import SkydiveDeepSeek
import SwiftUI

struct GlidePanel: View {
    let model: ProbeModel
    let account: GlideAccount?
    @State private var vision = true
    @State private var command = "Scroll down"
    @State private var overrideKey = ""
    @State private var maxActions = 15
    @State private var effort: DeepSeekReasoningEffort = .low
    @State private var confirm = false
    @FocusState private var editing: Bool

    init(model: ProbeModel, account: GlideAccount? = nil) {
        self.model = model
        self.account = account
        _maxActions = State(initialValue: account?.maxActionsPerTask ?? 15)
        _effort = State(initialValue: account?.reasoningEffort ?? .low)
    }

    private var hasKeyAvailable: Bool {
        if !overrideKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return account?.hasAPIKey == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Control mode", selection: $vision) {
                Text("Local").tag(false)
                Text("DeepSeek Vision").tag(true)
            }.pickerStyle(.segmented)

            Text("What should I do?").font(.title2.bold())
            TextField("Type or dictate a task", text: $command, axis: .vertical)
                .lineLimit(1...4)
                .focused($editing)
                .textFieldStyle(.roundedBorder)

            if vision {
                if account?.hasAPIKey == true {
                    Label("Using saved DeepSeek Keychain key (\(account?.maskedAPIKey ?? "••••"))", systemImage: "key.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    SecureField("DeepSeek API key (sk-…)", text: $overrideKey)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .textFieldStyle(.roundedBorder)
                        .privacySensitive()
                        .focused($editing)
                }
                HStack {
                    Picker("Effort", selection: $effort) {
                        ForEach(DeepSeekReasoningEffort.allCases) { level in
                            Text(level.displayName).tag(level)
                        }
                    }
                    .pickerStyle(.menu)
                    Spacer()
                    Stepper("Max \(maxActions) actions", value: $maxActions, in: 3...50)
                        .fixedSize()
                }
                Text("Sends compressed screenshots on demand to DeepSeek V4.1-Flash-1214 via \(activeProvider.displayName) (\(activeProvider.hostDisplayName)). Stops before sensitive or destructive actions.")
            } else {
                HStack {
                    ForEach(["Scroll down", "Tap General", "Type Hello"], id: \.self) { sample in
                        Button(sample) { command = sample }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                Text("Dictate Scroll up or down, Press home, Tap followed by a unique visible label, or Type followed by text (up to 32 printable ASCII characters). Screen images stay on this iPhone in Local mode.")
            }

            Text("Prepare the target app first. After starting, switch to it within 4 seconds. Return to Skydive to stop.")
                .font(.callout.bold())

            if let run = model.agentRun {
                Text("\(run.report.runner.status.rawValue.capitalized) · \(run.report.runner.acceptedInputCount) inputs accepted").bold()
                if let reason = run.report.runner.stopReason { Text(reason) }
                Text(model.glideStatus)
                Text("Close this sheet and reconnect to run another task.")
            } else {
                Button {
                    editing = false
                    confirm = true
                } label: {
                    Label("Start task", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isStartDisabled)
                if !model.canArmControlDemo {
                    Text("Return to phone setup to connect.").foregroundStyle(.secondary)
                }
            }
        }
        .font(.subheadline)
        .padding()
        .background(.indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
        .confirmationDialog(
            confirmationTitle,
            isPresented: $confirm,
            titleVisibility: .visible
        ) {
            Button("Start and switch apps") {
                startSelectedTask()
            }
        }
    }

    private var activeProvider: DeepSeekAPIProvider {
        let trimmed = overrideKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let inferred = DeepSeekAPIProvider.inferred(fromAPIKey: trimmed) {
            return inferred
        }
        return account?.apiProvider ?? .openCodeGo
    }

    private var confirmationTitle: String {
        vision
            ? "Send screenshots to \(activeProvider.displayName) and allow up to \(maxActions) actions?"
            : "Allow one action in the next app?"
    }

    private var isStartDisabled: Bool {
        guard model.canArmControlDemo else { return true }
        if vision {
            return !hasKeyAvailable || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } else {
            return GlideCommand.local(command) == nil && LabelAgent.label(command) == nil
        }
    }

    private func startSelectedTask() {
        if vision {
            let trimmedOverride = overrideKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let keyProvider: @Sendable () -> String?
            if !trimmedOverride.isEmpty {
                keyProvider = { trimmedOverride }
            } else {
                keyProvider = { DeepSeekKeychainVault().readAPIKey() }
            }
            model.armGlide(
                goal: command,
                apiKeyProvider: keyProvider,
                apiProvider: activeProvider,
                maximumActions: maxActions,
                maxDuration: Double(account?.maxTaskDurationSeconds ?? 90),
                effort: effort
            )
            overrideKey = ""
        } else {
            model.armGlide(goal: command, key: nil)
        }
    }
}
