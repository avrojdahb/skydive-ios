import CellUse
import Foundation
import SkydiveDeepSeek
import Vision

enum GlideCommand {
    static func local(_ command: String) -> PhoneAction? {
        let raw = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = raw.lowercased().trimmingCharacters(in: .punctuationCharacters)
        switch words {
        case "scroll down", "scroll up":
            let start = words == "scroll down" ? 0.73 : 0.32
            return .swipe(fromX: 0.5, fromY: start, toX: 0.5, toY: 1.05 - start, duration: 0.5)
        case "go home", "press home", "home":
            return .pressHome
        default:
            guard raw.lowercased().hasPrefix("type ") else { return nil }
            let action = PhoneAction.typeText(String(raw.dropFirst(5)))
            return action.inputValidationError == nil ? action : nil
        }
    }
}

/// DeepSeek V4.1-Flash-1214 vision runner adapter for `CellUseRuntime` / `OnDeviceAgentRun`.
/// Replaces the original 3-action OpenAI Responses demo with full multi-step DeepSeek tool calling,
/// JPEG screenshot compression, safety confirmation blocking, and loop prevention.
actor GlideAgent: PhoneAgent {
    private let delegate: DeepSeekPhoneAgent
    private let client: DeepSeekAPIClient

    init(
        apiKeyProvider: @escaping @Sendable () -> String?,
        goal: String,
        provider: DeepSeekAPIProvider = .openCodeGo,
        maximumActions: Int = 15,
        effort: DeepSeekReasoningEffort = .low,
        update: @escaping @Sendable (String) async -> Void
    ) {
        let config = DeepSeekConfiguration(
            provider: provider,
            reasoningEffort: effort,
            requestTimeout: provider == .openCodeGo ? 60 : 45
        )
        let apiClient = DeepSeekAPIClient(configuration: config, apiKeyProvider: apiKeyProvider)
        self.client = apiClient
        self.delegate = DeepSeekPhoneAgent(
            client: apiClient,
            goal: goal,
            maximumActions: maximumActions,
            effort: effort,
            imageEncoder: { pngData in
                ScreenshotEncoder.compressPNGData(pngData)
            },
            update: update
        )
    }

    init(
        key: String,
        goal: String,
        provider: DeepSeekAPIProvider = .openCodeGo,
        maximumActions: Int = 15,
        effort: DeepSeekReasoningEffort = .low,
        update: @escaping @Sendable (String) async -> Void
    ) {
        self.init(
            apiKeyProvider: { key },
            goal: goal,
            provider: provider,
            maximumActions: maximumActions,
            effort: effort,
            update: update
        )
    }

    func nextAction(for observation: PhoneObservation) async throws -> PhoneDecision {
        try await delegate.nextAction(for: observation)
    }

    func usageLedger() async -> DeepSeekUsageLedger {
        await client.usageLedger
    }
}

struct LabelAgent: PhoneAgent {
    let target: String

    static func label(_ command: String) -> String? {
        let raw = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("tap ") else { return nil }
        let name = raw.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        return name.isEmpty ? nil : name
    }

    func nextAction(for observation: PhoneObservation) async throws -> PhoneDecision {
        if observation.acceptedInputCount > 0 { return PhoneDecision(observation: observation, action: .finish) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(data: observation.screenshotPNG, options: [:]).perform([request])
        try Task.checkCancellation()
        let matches = (request.results ?? []).filter { item in
            guard let candidate = item.topCandidates(1).first else { return false }
            return candidate.confidence >= 0.75 && candidate.string.lowercased() == target
        }
        guard matches.count == 1, let box = matches.first?.boundingBox,
              (0.06...0.94).contains(box.midY) else {
            return PhoneDecision(observation: observation, action: .finish)
        }
        return PhoneDecision(observation: observation, action: .tap(x: box.midX, y: 1 - box.midY))
    }
}
