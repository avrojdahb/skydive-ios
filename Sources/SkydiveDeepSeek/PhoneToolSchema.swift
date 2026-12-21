import CellUse
import Foundation

public enum ScrollDirection: String, Codable, CaseIterable, Sendable {
    case up
    case down
    case left
    case right
}

public enum ScrollMagnitude: String, Codable, CaseIterable, Sendable {
    case fine
    case normal
    case far

    /// Calibrated portrait screen fraction matching Skydive's native iOS gesture table.
    public var screenFraction: Double {
        switch self {
        case .fine: 0.08
        case .normal: 0.25
        case .far: 0.64
        }
    }

    public var durationSeconds: Double {
        switch self {
        case .fine, .normal: 0.23
        case .far: 0.30
        }
    }
}

/// Validated, structured action parsed from a DeepSeek V4.1-Flash-1214 tool call.
public enum AgentToolAction: Equatable, Sendable {
    case tap(x: Double, y: Double, targetDescription: String?, sensitive: Bool)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double, targetDescription: String?)
    case scroll(direction: ScrollDirection, magnitude: ScrollMagnitude)
    case typeText(text: String, sensitive: Bool)
    case pressHome
    case openApp(appName: String)
    case inspectScreen(reason: String?)
    case wait(seconds: Double, reason: String?)
    case askUser(question: String, requiresConfirmation: Bool, actionSummary: String?)
    case respond(message: String, speak: Bool)
    case finishTask(summary: String?, speak: Bool)

    public var toolName: String {
        switch self {
        case .tap: "tap"
        case .swipe: "swipe"
        case .scroll: "scroll"
        case .typeText: "type_text"
        case .pressHome: "press_home"
        case .openApp: "open_app"
        case .inspectScreen: "inspect_screen"
        case .wait: "wait"
        case .askUser: "ask_user"
        case .respond: "respond"
        case .finishTask: "finish_task"
        }
    }

    /// True if executing this tool mutates device UI state and therefore invalidates the current screenshot.
    public var isStateChanging: Bool {
        switch self {
        case .tap, .swipe, .scroll, .typeText, .pressHome, .openApp:
            return true
        case .inspectScreen, .wait, .askUser, .respond, .finishTask:
            return false
        }
    }

    /// Converts direct input/control actions into a validated `CellUse.PhoneAction`.
    public func toPhoneAction() -> PhoneAction? {
        switch self {
        case let .tap(x, y, _, _):
            return .tap(x: x, y: y)
        case let .swipe(fromX, fromY, toX, toY, duration, _):
            return .swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration)
        case let .scroll(direction, magnitude):
            switch direction {
            case .down:
                let d = magnitude.screenFraction
                return .swipe(fromX: 0.5, fromY: 0.5 + d / 2, toX: 0.5, toY: 0.5 - d / 2, duration: magnitude.durationSeconds)
            case .up:
                let d = magnitude.screenFraction
                return .swipe(fromX: 0.5, fromY: 0.5 - d / 2, toX: 0.5, toY: 0.5 + d / 2, duration: magnitude.durationSeconds)
            case .left:
                return .swipe(fromX: 0.80, fromY: 0.5, toX: 0.20, toY: 0.5, duration: 0.35)
            case .right:
                return .swipe(fromX: 0.20, fromY: 0.5, toX: 0.80, toY: 0.5, duration: 0.35)
            }
        case let .typeText(text, _):
            return .typeText(text)
        case .pressHome:
            return .pressHome
        case let .wait(seconds, _):
            return .wait(seconds: seconds)
        case .finishTask:
            return .finish
        case .openApp, .inspectScreen, .askUser, .respond:
            return nil
        }
    }

    /// Stable redacted fingerprint used by `LoopGuard` (never includes private typed text).
    public var loopFingerprint: String {
        switch self {
        case let .tap(x, y, _, _):
            return "tap:\(Int((x * 50).rounded())):\(Int((y * 50).rounded()))"
        case let .swipe(fx, fy, tx, ty, _, _):
            return "swipe:\(Int((fx * 20).rounded())):\(Int((fy * 20).rounded()))->\(Int((tx * 20).rounded())):\(Int((ty * 20).rounded()))"
        case let .scroll(direction, magnitude):
            return "scroll:\(direction.rawValue):\(magnitude.rawValue)"
        case let .typeText(text, _):
            return "type:len=\(text.utf8.count)"
        case .pressHome:
            return "press_home"
        case let .openApp(appName):
            return "open_app:\(appName.lowercased())"
        case .inspectScreen:
            return "inspect_screen"
        case let .wait(seconds, _):
            return "wait:\(Int((seconds * 10).rounded()))"
        case .askUser:
            return "ask_user"
        case .respond:
            return "respond"
        case .finishTask:
            return "finish_task"
        }
    }
}

public enum ToolValidationError: Error, LocalizedError, Equatable, Sendable {
    case unknownTool(String)
    case malformedArguments(String)
    case outOfBoundsCoordinates(String)
    case invalidSwipe(String)
    case invalidText(String)
    case invalidWait(String)
    case invalidAppName(String)
    case emptyMessage(String)

    public var errorDescription: String? {
        switch self {
        case .unknownTool(let name): "Unknown tool '\(name)'."
        case .malformedArguments(let msg): "Malformed tool arguments: \(msg)"
        case .outOfBoundsCoordinates(let msg): "Coordinates out of bounds: \(msg)"
        case .invalidSwipe(let msg): "Invalid swipe parameters: \(msg)"
        case .invalidText(let msg): "Invalid text input: \(msg)"
        case .invalidWait(let msg): "Invalid wait duration: \(msg)"
        case .invalidAppName(let msg): "Invalid app name: \(msg)"
        case .emptyMessage(let msg): "Missing message text: \(msg)"
        }
    }
}

/// Official DeepSeek function-calling tool catalog and strict validator for Skydive's iPhone agent.
public enum PhoneToolSchema {
    /// Complete set of 11 tools exposed to DeepSeek V4.1-Flash-1214.
    public static let allTools: [DeepSeekToolDefinition] = [
        tapTool,
        swipeTool,
        scrollTool,
        typeTextTool,
        pressHomeTool,
        openAppTool,
        inspectScreenTool,
        waitTool,
        askUserTool,
        respondTool,
        finishTaskTool
    ]

    /// Reduced set of direct `CellUse.PhoneAgent` tools (used in single-run `OnDeviceAgentRun` / `GlidePanel`).
    public static let runnerTools: [DeepSeekToolDefinition] = [
        tapTool,
        swipeTool,
        scrollTool,
        typeTextTool,
        pressHomeTool,
        waitTool,
        askUserTool,
        finishTaskTool
    ]

    public static let tapTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "tap",
        description: "Tap a single point on the portrait iPhone screen using normalized coordinates (0.0 to 1.0) from the top-left corner. Issue at most one tap per fresh screenshot.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "x": .object([
                    "type": .string("number"),
                    "description": .string("Normalized horizontal coordinate from left edge (0.01 to 0.99).")
                ]),
                "y": .object([
                    "type": .string("number"),
                    "description": .string("Normalized vertical coordinate from top edge (0.04 to 0.96).")
                ]),
                "target_description": .object([
                    "type": .string("string"),
                    "description": .string("Short plain-language description of the UI control being tapped (e.g. 'Calculator digit 7', 'Your Library tab').")
                ]),
                "sensitive": .object([
                    "type": .string("boolean"),
                    "description": .string("Set true if tapping this control could trigger a purchase, payment, deletion, message send, permission change, or irreversible action.")
                ])
            ]),
            "required": .array([.string("x"), .string("y")])
        ])
    ))

    public static let swipeTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "swipe",
        description: "Perform a continuous drag or swipe gesture between two normalized portrait coordinates. Use for sliders, dismissing sheets, Spotlight search (0.5, 0.30 -> 0.5, 0.77), or custom drags.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "from_x": .object(["type": .string("number"), "description": .string("Start X in [0.01, 0.99].")]),
                "from_y": .object(["type": .string("number"), "description": .string("Start Y in [0.04, 0.96].")]),
                "to_x": .object(["type": .string("number"), "description": .string("End X in [0.01, 0.99].")]),
                "to_y": .object(["type": .string("number"), "description": .string("End Y in [0.04, 0.96].")]),
                "duration": .object(["type": .string("number"), "description": .string("Gesture duration in seconds (0.2 to 1.0, default 0.35).")]),
                "target_description": .object(["type": .string("string"), "description": .string("Short description of what the swipe does.")])
            ]),
            "required": .array([.string("from_x"), .string("from_y"), .string("to_x"), .string("to_y")])
        ])
    ))

    public static let scrollTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "scroll",
        description: "Scroll a list or page by one calibrated step. Direction is the content direction to reveal ('down' reveals lower content, 'up' reveals higher content, 'left'/'right' pages horizontally).",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "direction": .object([
                    "type": .string("string"),
                    "enum": .array([.string("up"), .string("down"), .string("left"), .string("right")]),
                    "description": .string("Direction of content to reveal.")
                ]),
                "magnitude": .object([
                    "type": .string("string"),
                    "enum": .array([.string("fine"), .string("normal"), .string("far")]),
                    "description": .string("fine = 8% screen, normal = 25% screen, far = 64% screen.")
                ])
            ]),
            "required": .array([.string("direction"), .string("magnitude")])
        ])
    ))

    public static let typeTextTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "type_text",
        description: "Type 1 to 32 printable US-ASCII characters into an already focused text field. Does not press Return. Split longer text across multiple calls after verifying the updated screenshot.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "text": .object([
                    "type": .string("string"),
                    "description": .string("1 to 32 printable US-ASCII characters (codes 32..126, no newlines).")
                ]),
                "sensitive": .object([
                    "type": .string("boolean"),
                    "description": .string("Set true if the text involves credentials, payment info, or sensitive submission.")
                ])
            ]),
            "required": .array([.string("text")])
        ])
    ))

    public static let pressHomeTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "press_home",
        description: "Return to the iPhone Home Screen using the native hardware Home button command.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([:])
        ])
    ))

    public static let openAppTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "open_app",
        description: "Open an installed iPhone app by name (e.g. 'Calculator', 'Spotify', 'Settings', 'Notes', 'Clock', 'Maps'). Uses direct paired app launch when available, or navigates to Home and Spotlight Search.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "app_name": .object([
                    "type": .string("string"),
                    "description": .string("Installed app display name such as Calculator, Spotify, Settings, Notes, Clock, or Apple Maps.")
                ])
            ]),
            "required": .array([.string("app_name")])
        ])
    ))

    public static let inspectScreenTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "inspect_screen",
        description: "Capture a fresh screenshot of the current screen without performing any touch or keyboard input.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "reason": .object([
                    "type": .string("string"),
                    "description": .string("Brief reason why a fresh screen capture is needed.")
                ])
            ])
        ])
    ))

    public static let waitTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "wait",
        description: "Wait briefly (0.1 to 5.0 seconds) for an animation, app launch, or loading spinner to finish before inspecting a fresh screenshot.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "seconds": .object([
                    "type": .string("number"),
                    "description": .string("Seconds to wait, between 0.1 and 5.0.")
                ]),
                "reason": .object([
                    "type": .string("string"),
                    "description": .string("Brief reason for waiting.")
                ])
            ]),
            "required": .array([.string("seconds")])
        ])
    ))

    public static let askUserTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "ask_user",
        description: "Pause the task and ask the user a concise clarifying question or request explicit confirmation before any sensitive, financial, destructive, or irreversible action.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "question": .object([
                    "type": .string("string"),
                    "description": .string("Concise question for the user (lead with <= 50 characters for Dynamic Island).")
                ]),
                "requires_confirmation": .object([
                    "type": .string("boolean"),
                    "description": .string("True when asking for explicit confirmation before a sensitive or irreversible action.")
                ]),
                "action_summary": .object([
                    "type": .string("string"),
                    "description": .string("Short summary of the pending action awaiting confirmation.")
                ])
            ]),
            "required": .array([.string("question")])
        ])
    ))

    public static let respondTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "respond",
        description: "Deliver a spoken and Dynamic Island answer to the user's question or provide important information without terminating the live voice session.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "message": .object([
                    "type": .string("string"),
                    "description": .string("Concise, direct reply. Lead with a standalone answer in <= 50 characters for the Dynamic Island.")
                ]),
                "speak": .object([
                    "type": .string("boolean"),
                    "description": .string("Whether to speak the reply aloud (default true).")
                ])
            ]),
            "required": .array([.string("message")])
        ])
    ))

    public static let finishTaskTool = DeepSeekToolDefinition(function: DeepSeekFunctionSchema(
        name: "finish_task",
        description: "Mark the current user instruction complete after verifying the final result on a fresh screenshot. Keep the voice session alive for the next instruction.",
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "summary": .object([
                    "type": .string("string"),
                    "description": .string("Optional brief final answer or confirmation (omit for silent routine UI tasks the user can already see).")
                ]),
                "speak": .object([
                    "type": .string("boolean"),
                    "description": .string("Whether to speak the summary aloud (default true when summary is non-empty).")
                ])
            ])
        ])
    ))

    /// Parses and strictly validates a raw `DeepSeekToolCall` into an `AgentToolAction`.
    public static func parse(_ toolCall: DeepSeekToolCall) throws -> AgentToolAction {
        let name = toolCall.function.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArgs = toolCall.function.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let args: [String: DeepSeekJSONValue]
        if rawArgs.isEmpty {
            args = [:]
        } else {
            guard let data = rawArgs.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(DeepSeekJSONValue.self, from: data),
                  let object = decoded.objectValue else {
                throw ToolValidationError.malformedArguments("Arguments for '\(name)' are not a valid JSON object.")
            }
            args = object
        }

        func validX(_ v: Double?) -> Double? {
            guard let v, v.isFinite, (0.01...0.99).contains(v) else { return nil }
            return v
        }
        func validY(_ v: Double?) -> Double? {
            guard let v, v.isFinite, (0.04...0.96).contains(v) else { return nil }
            return v
        }

        switch name {
        case "tap":
            guard let x = validX(args["x"]?.doubleValue),
                  let y = validY(args["y"]?.doubleValue) else {
                throw ToolValidationError.outOfBoundsCoordinates("tap requires finite x in [0.01, 0.99] and y in [0.04, 0.96].")
            }
            let action = PhoneAction.tap(x: x, y: y)
            guard action.inputValidationError == nil else {
                throw ToolValidationError.outOfBoundsCoordinates("tap failed CellUse coordinate validation.")
            }
            return .tap(
                x: x,
                y: y,
                targetDescription: args["target_description"]?.stringValue,
                sensitive: args["sensitive"]?.boolValue ?? false
            )

        case "swipe":
            guard let fx = validX(args["from_x"]?.doubleValue),
                  let fy = validY(args["from_y"]?.doubleValue),
                  let tx = validX(args["to_x"]?.doubleValue),
                  let ty = validY(args["to_y"]?.doubleValue) else {
                throw ToolValidationError.outOfBoundsCoordinates("swipe endpoints must be within safe normalized bounds.")
            }
            let duration = args["duration"]?.doubleValue ?? 0.35
            let candidate = PhoneAction.swipe(fromX: fx, fromY: fy, toX: tx, toY: ty, duration: duration)
            guard candidate.inputValidationError == nil else {
                throw ToolValidationError.invalidSwipe("swipe endpoints must differ and duration must be in [0.2, 1.0].")
            }
            return .swipe(
                fromX: fx,
                fromY: fy,
                toX: tx,
                toY: ty,
                duration: duration,
                targetDescription: args["target_description"]?.stringValue
            )

        case "scroll":
            guard let dirRaw = args["direction"]?.stringValue?.lowercased(),
                  let direction = ScrollDirection(rawValue: dirRaw) else {
                throw ToolValidationError.malformedArguments("scroll requires direction in [up, down, left, right].")
            }
            let magRaw = args["magnitude"]?.stringValue?.lowercased() ?? "normal"
            guard let magnitude = ScrollMagnitude(rawValue: magRaw) else {
                throw ToolValidationError.malformedArguments("scroll magnitude must be fine, normal, or far.")
            }
            return .scroll(direction: direction, magnitude: magnitude)

        case "type_text":
            guard let text = args["text"]?.stringValue else {
                throw ToolValidationError.invalidText("type_text requires a string 'text' parameter.")
            }
            let candidate = PhoneAction.typeText(text)
            guard candidate.inputValidationError == nil else {
                throw ToolValidationError.invalidText("text must be 1..32 printable US-ASCII characters without newlines.")
            }
            return .typeText(text: text, sensitive: args["sensitive"]?.boolValue ?? false)

        case "press_home":
            return .pressHome

        case "open_app":
            guard let rawName = args["app_name"]?.stringValue else {
                throw ToolValidationError.invalidAppName("open_app requires 'app_name'.")
            }
            let cleaned = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned.count <= 64,
                  !cleaned.contains("://"),
                  cleaned.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                throw ToolValidationError.invalidAppName("app_name must be a plain app name without URL schemes or control characters.")
            }
            return .openApp(appName: cleaned)

        case "inspect_screen":
            return .inspectScreen(reason: args["reason"]?.stringValue)

        case "wait":
            let seconds = args["seconds"]?.doubleValue ?? 1.0
            guard seconds.isFinite, (0.1...5.0).contains(seconds) else {
                throw ToolValidationError.invalidWait("wait seconds must be finite in [0.1, 5.0].")
            }
            return .wait(seconds: seconds, reason: args["reason"]?.stringValue)

        case "ask_user":
            guard let q = args["question"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else {
                throw ToolValidationError.emptyMessage("ask_user requires a non-empty question.")
            }
            return .askUser(
                question: q,
                requiresConfirmation: args["requires_confirmation"]?.boolValue ?? false,
                actionSummary: args["action_summary"]?.stringValue
            )

        case "respond":
            guard let message = args["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
                throw ToolValidationError.emptyMessage("respond requires a non-empty message.")
            }
            return .respond(message: message, speak: args["speak"]?.boolValue ?? true)

        case "finish_task":
            let summary = args["summary"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = (summary?.isEmpty == false) ? summary : nil
            let defaultSpeak = cleaned != nil
            return .finishTask(summary: cleaned, speak: args["speak"]?.boolValue ?? defaultSpeak)

        default:
            throw ToolValidationError.unknownTool(name)
        }
    }
}

/// Enforces explicit user confirmation before sensitive, destructive, financial, or irreversible actions.
public enum ActionSafetyPolicy {
    public enum Verdict: Equatable, Sendable {
        case allow
        case requireConfirmation(reason: String, summary: String)
    }

    private static let sensitivePhrases: [(phrase: String, category: String)] = [
        ("purchase", "financial purchase"),
        ("buy now", "financial purchase"),
        ("pay now", "payment"),
        ("apple pay", "payment"),
        ("checkout", "payment or checkout"),
        ("place order", "order submission"),
        ("confirm payment", "payment"),
        ("transfer money", "financial transfer"),
        ("send money", "financial transfer"),
        ("wire transfer", "financial transfer"),
        ("delete", "deletion"),
        ("erase", "erasing data"),
        ("factory reset", "device reset"),
        ("reset all", "resetting settings"),
        ("uninstall", "removing an app"),
        ("remove account", "account removal"),
        ("sign out", "signing out"),
        ("log out", "signing out"),
        ("deactivate", "deactivating an account"),
        ("send email", "sending an email"),
        ("send message", "sending a message"),
        ("post publicly", "publishing content"),
        ("publish", "publishing content"),
        ("submit form", "submitting a form"),
        ("allow once", "changing permissions"),
        ("allow while using", "changing permissions"),
        ("grant permission", "changing permissions"),
        ("password", "entering credentials"),
        ("passcode", "entering a passcode"),
        ("credit card", "payment details"),
        ("cvv", "payment details"),
        ("ssn", "sensitive personal identifier")
    ]

    public static func evaluate(_ action: AgentToolAction, userConfirmedFingerprint: String? = nil) -> Verdict {
        if let confirmed = userConfirmedFingerprint, confirmed == action.loopFingerprint {
            return .allow
        }

        switch action {
        case let .tap(_, _, description, sensitive):
            if sensitive {
                let summary = description ?? "Tap sensitive control"
                return .requireConfirmation(reason: "This tap was flagged as sensitive or irreversible.", summary: summary)
            }
            if let description, let category = matchedSensitiveCategory(in: description) {
                return .requireConfirmation(
                    reason: "Confirm before \(category).",
                    summary: "Tap '\(description)'"
                )
            }
            return .allow

        case let .swipe(_, _, _, _, _, description):
            if let description, let category = matchedSensitiveCategory(in: description) {
                return .requireConfirmation(
                    reason: "Confirm before \(category).",
                    summary: description
                )
            }
            return .allow

        case let .typeText(text, sensitive):
            if sensitive {
                return .requireConfirmation(
                    reason: "Confirm before typing sensitive text.",
                    summary: "Type sensitive input"
                )
            }
            if let category = matchedSensitiveCategory(in: text) {
                return .requireConfirmation(
                    reason: "Confirm before entering text related to \(category).",
                    summary: "Type text"
                )
            }
            return .allow

        case .scroll, .pressHome, .openApp, .inspectScreen, .wait, .askUser, .respond, .finishTask:
            return .allow
        }
    }

    private static func matchedSensitiveCategory(in text: String) -> String? {
        let lower = text.lowercased()
        for entry in sensitivePhrases where lower.contains(entry.phrase) {
            return entry.category
        }
        return nil
    }
}

/// Detects repeated identical actions on unchanged screens and oscillating loops so the agent never loops infinitely.
public struct LoopGuard: Sendable {
    private struct Entry: Equatable {
        let fingerprint: String
        let screenHash: UInt64
    }

    private var entries: [Entry] = []
    public let maxSameActionOnSameScreen: Int
    public let maxIdenticalConsecutiveActions: Int

    public init(maxSameActionOnSameScreen: Int = 2, maxIdenticalConsecutiveActions: Int = 4) {
        self.maxSameActionOnSameScreen = max(1, maxSameActionOnSameScreen)
        self.maxIdenticalConsecutiveActions = max(2, maxIdenticalConsecutiveActions)
    }

    public mutating func reset() {
        entries.removeAll(keepingCapacity: true)
    }

    /// Returns a reason string if this action would form a loop; otherwise records it and returns nil.
    public mutating func checkAndRecord(action: AgentToolAction, screenHash: UInt64) -> String? {
        guard action.isStateChanging else { return nil }
        let entry = Entry(fingerprint: action.loopFingerprint, screenHash: screenHash)

        // 1. Check exact same action against exact same unchanged screen hash.
        let sameScreenRepeats = entries.suffix(6).filter { $0 == entry }.count
        if sameScreenRepeats >= maxSameActionOnSameScreen {
            return "Repeated identical action '\(action.toolName)' on an unchanged screen."
        }

        // 2. Check consecutive identical state-changing actions (even if clock/cursor blinks).
        var consecutive = 0
        for past in entries.reversed() {
            if past.fingerprint == entry.fingerprint {
                consecutive += 1
            } else {
                break
            }
        }
        if consecutive >= maxIdenticalConsecutiveActions {
            return "Repeated '\(action.toolName)' \(consecutive + 1) times consecutively without making progress."
        }

        // 3. Check 2-step oscillation (A, B, A, B on repeating screen hashes).
        if entries.count >= 3 {
            let n = entries.count
            if entries[n - 2] == entry && entries[n - 3] == entries[n - 1] && entries[n - 1] != entry {
                return "Detected repeating two-step action loop."
            }
        }

        entries.append(entry)
        if entries.count > 24 { entries.removeFirst() }
        return nil
    }

    /// Fast deterministic FNV-1a 64-bit hash for screenshot byte deduplication / loop checks.
    public static func hashScreenshot(_ data: Data) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        // Sample up to ~16 KB evenly across the buffer so hashing large images stays sub-millisecond.
        let step = max(1, data.count / 16_384)
        var index = data.startIndex
        while index < data.endIndex {
            hash ^= UInt64(data[index])
            hash = hash &* prime
            index = data.index(index, offsetBy: step, limitedBy: data.endIndex) ?? data.endIndex
        }
        return hash
    }
}
