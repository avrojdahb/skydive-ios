import ActivityKit

struct SkydiveAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: Phase = .ready
        var levels = [Int](repeating: 0, count: 5)
        var turns = 0
        var issue: ControlIssue?
        var title: String { issue?.title ?? phase.title }
        var sharingActive: Bool { phase.sharingActive }
        var feedbackNote: SessionNote? {
            if case .feedback(let note) = phase { return note }
            return nil
        }
    }

    enum Phase: Codable, Hashable {
        case ready
        case sharing
        case thinking
        case executing
        case speaking
        case confirming
        case paused
        case feedback(SessionNote)

        var title: String {
            switch self {
            case .ready: "Connecting"
            case .sharing: "Listening"
            case .thinking: "Thinking"
            case .executing: "Executing"
            case .speaking: "Speaking"
            case .confirming: "Confirm action"
            case .paused: "Paused"
            case .feedback(let note):
                switch note.kind {
                case .reply: "Reply"
                case .done: "Done"
                case .progress: "Working"
                case .help: "Needs help"
                }
            }
        }

        var sharingActive: Bool {
            switch self {
            case .sharing, .thinking, .executing, .speaking, .confirming, .feedback: true
            case .ready, .paused: false
            }
        }
    }
}
