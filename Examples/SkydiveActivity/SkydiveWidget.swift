import ActivityKit
import SwiftUI
import WidgetKit

private struct Badge: View {
    let size: CGFloat
    var turns = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            SkydiveEmblem(size: size, compact: true)
                .rotationEffect(.degrees(reduceMotion ? 0 : Double(turns) * 36))
                .animation(reduceMotion ? nil : .smooth(duration: 0.46), value: turns)
            // Keep the original center aligned. Blend outside the cursor's
            // full radius so no rotated cursor edges peek through.
            SkydiveEmblem(size: size, compact: true)
                .mask {
                    RadialGradient(colors: [.black, .clear], center: .center,
                                   startRadius: size * 0.29, endRadius: size * 0.36)
                }
                .accessibilityHidden(true)
        }
    }
}

@main struct SkydiveWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SkydiveAttributes.self) { context in
            HStack(spacing: 14) {
                Badge(size: 48, turns: context.state.turns)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Skydive").font(.headline)
                        if let note = context.state.feedbackNote, note.needsAlert {
                            Text(context.state.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                    }
                    if let issue = context.state.issue {
                        Text(issue.title).font(.subheadline).foregroundStyle(.secondary)
                    } else if let note = context.state.feedbackNote, note.needsAlert {
                        Text(verbatim: note.text).font(.subheadline).lineLimit(3).privacySensitive()
                    } else {
                        Text(lockScreenSubtitle(for: context.state.phase))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.padding(18)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Badge(size: 40, turns: context.state.turns) }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 3) {
                        Text("Skydive").font(.headline)
                        Text(context.state.title).font(.caption).foregroundStyle(.secondary)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let issue = context.state.issue {
                            Text(issue.hint).font(.caption).foregroundStyle(.secondary)
                        }
                        if case .feedback(let note) = context.state.phase {
                            Text(verbatim: note.text)
                                .font(.subheadline).lineLimit(5).privacySensitive()
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else if context.state.phase == .confirming {
                            Text("Open Skydive or say confirm to continue.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    .padding(.horizontal, 8).padding(.bottom, 6)
                }
            } compactLeading: {
                Badge(size: 22, turns: context.state.turns)
            } compactTrailing: {
                if context.state.issue != nil {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                        .accessibilityLabel(context.state.title)
                } else if let note = context.state.feedbackNote, note.needsAlert {
                    HStack(spacing: 3) {
                        if note.kind == .done {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2).foregroundStyle(Color.green)
                        } else if note.kind == .help {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.caption2).foregroundStyle(Color.orange)
                        }
                        Text(verbatim: note.islandText)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .privacySensitive()
                    }
                    .accessibilityLabel(note.text)
                } else {
                    switch context.state.phase {
                    case .sharing, .feedback:
                        VoiceBars(levels: context.state.levels)
                    case .thinking:
                        Image(systemName: "sparkles")
                            .font(.caption2).foregroundStyle(.cyan)
                            .accessibilityLabel("Thinking")
                    case .executing:
                        Image(systemName: "hand.tap.fill")
                            .font(.caption2).foregroundStyle(.blue)
                            .accessibilityLabel("Executing action")
                    case .speaking:
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption2).foregroundStyle(.cyan)
                            .accessibilityLabel("Speaking")
                    case .confirming:
                        Image(systemName: "hand.raised.fill")
                            .font(.caption2).foregroundStyle(.orange)
                            .accessibilityLabel("Confirmation needed")
                    case .ready:
                        Image(systemName: "ellipsis")
                    case .paused:
                        Image(systemName: "pause.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } minimal: {
                if let note = context.state.feedbackNote, note.needsAlert {
                    let symbol = note.kind == .done ? "checkmark.circle.fill"
                        : (note.kind == .help ? "exclamationmark.circle.fill" : "bubble.left.fill")
                    let tint: Color = note.kind == .done ? .green
                        : (note.kind == .help ? .orange : .cyan)
                    Image(systemName: symbol)
                        .font(.caption2)
                        .foregroundStyle(tint)
                        .accessibilityLabel(note.text)
                } else if context.state.phase == .confirming {
                    Image(systemName: "hand.raised.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Confirmation needed")
                } else {
                    Badge(size: 22, turns: context.state.turns)
                }
            }
        }
    }

    private func lockScreenSubtitle(for phase: SkydiveAttributes.Phase) -> String {
        switch phase {
        case .ready: "Connecting to DeepSeek"
        case .sharing: "Listening with DeepSeek"
        case .thinking: "Thinking…"
        case .executing: "Controlling your iPhone…"
        case .speaking: "Speaking reply…"
        case .confirming: "Confirmation needed"
        case .paused: "Session paused"
        case .feedback(let note): note.text
        }
    }
}

private struct VoiceBars: View {
    let levels: [Int]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 2) {
            ForEach(levels.indices, id: \.self) { i in
                let taper = 1 - CGFloat(abs(i - 2)) * 0.16
                Capsule()
                    .fill(LinearGradient(colors: [Color(red: 0.72, green: 0.98, blue: 1), .cyan, .blue],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: 3, height: 3 + CGFloat(levels[i]) * 2 * taper)
            }
        }
        .frame(width: 27, height: 20)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: levels)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(levels.max() ?? 0) of 8")
    }
}
