import SwiftUI
import JuancodeCore
import JuancodeWire

extension SessionMeta {
    var headerModel: String? { usage?.model ?? pinnedModel }
    var headerUsage: SessionUsage? { hasRun ? usage : nil }
}

extension SessionUsage {
    var headerTokens: String { SessionUsageFormat.tokens(totalTokens) }
    var headerCost: String? { SessionUsageFormat.cost(costUsd) }
}

struct SessionPrButton: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta

    var body: some View {
        if let pr = model.openPr(forSession: meta) {
            Button {
                model.openGitHubForSession(meta)
            } label: {
                Label("#\(String(pr.number))", systemImage: "arrow.triangle.pull")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .help("Open PR #\(pr.number) \"\(pr.title)\" for this branch in juancode")
            .hintTarget { model.openGitHubForSession(meta) }
            .clickCursor()
        }
    }
}

/// Colour for a usage badge by how full the session's context window is
/// (juancode-lncw). Secondary until the warn line so the ordinary case stays quiet;
/// the tint IS the warning, there is no extra chrome.
private func pressureTint(_ pressure: ContextPressure) -> Color {
    switch pressure {
    case .ok: return .secondary
    case .handoff: return .purple
    case .warn: return .orange
    case .critical: return .red
    }
}

struct SessionUsageGroup: View {
    let meta: SessionMeta
    /// The handoff line the usage badge is tinted against (juancode-u5q).
    @AppStorage(contextHandoffTokensKey) private var handoffTokens = ContextPressure.defaultHandoffTokens

    /// Started time, tokens, cost and a context bar, one quiet group (session-header.fig).
    var body: some View {
        HStack(spacing: 6) {
            Text(SessionDateFormat.compact(msSinceEpoch: meta.createdAt))
                .help("Session started")
            if let u = meta.headerUsage {
                Text("· \(u.headerTokens)")
                if let cost = u.headerCost { Text("· \(cost)") }
                if let pct = u.contextPercent {
                    let pressure = u.contextPressure(handoffTokens: handoffTokens)
                    // A short filled bar, as in session-header.fig: green while there is room.
                    let tint = pressure == .ok ? Color.green : pressureTint(pressure)
                    HStack(spacing: 6) {
                        Capsule().fill(Color.primary.opacity(0.15))
                            .overlay(alignment: .leading) {
                                Capsule().fill(tint).frame(width: 28 * CGFloat(min(max(pct, 0), 100)) / 100)
                            }
                            .frame(width: 28, height: 4)
                        Text("\(pct)%")
                            .foregroundStyle(pressureTint(pressure))
                    }
                    .padding(.leading, 4)
                }
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        // A toolbar item truncates rather than grows: "5…" instead of "54%".
        .fixedSize()
        .help("Token usage" + (meta.usage?.costUsd != nil ? " · estimated cost" : "")
            + (SessionHandoff.hint(meta.usage, handoffTokens: handoffTokens).map { "\n" + $0 } ?? ""))
    }
}
