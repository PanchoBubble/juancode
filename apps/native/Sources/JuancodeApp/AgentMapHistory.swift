import SwiftUI
import JuancodeCore

// The History panel for one hollow (juancode-l4im.8): everything that ever sat in it, live,
// needing you, settled and archived, each with its actions. Design: designs/pebbles-v2-fable.fig,
// frame 'Exit history'. Archive goes through `AppModel.archiveFromMap`, which refuses an open
// question or an unacknowledged failure whatever this view shows.

struct AgentMapHistoryPanel: View {
    @Environment(AppModel.self) private var model
    let title: String
    let history: MapHistory
    var selected: String?
    /// Select a pebble on the map (Answer shows its question card there).
    let select: (String) -> Void
    let close: () -> Void
    /// Repack every seat on the map; the owner's explicit action, never automatic.
    let tidy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("History · \(title)").font(.system(size: 13, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                Spacer()
                Text("\(history.count) sessions · \(history.archived.count) archived")
                    .font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                Button(action: close) { Image(systemName: "xmark") }.buttonStyle(.plain)
                    .foregroundStyle(AgentMapStyle.labelDim).clickCursor().help("Close History")
            }
            .padding(14)
            ScrollViewReader { reader in ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    section("Live", history.live.count, amber: false) { ForEach(history.live) { row($0) } }
                    section("Needs you", history.needsYou.count, amber: true) { ForEach(history.needsYou) { row($0) } }
                    section("Settled", history.settled.count, amber: false) { ForEach(history.settled) { row($0) } }
                    section("Archived by you", history.archived.count, amber: false) {
                        ForEach(history.archived, id: \.id) { archivedRow($0) }
                    }
                    Text("Resume reopens the same session in its seat. Archive hides the pebble, never the transcript. Tidy repacks seats.")
                        .font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 8)
                    Button("Tidy", action: tidy).controlSize(.small)
                        .help("Repack every seat on the map; kept seats are released")
                }
                .padding(.horizontal, 14).padding(.bottom, 14)
            }
            // Find opens History on a session kept off the field; bring its row into view.
            .onChange(of: selected, initial: true) { _, id in if let id { reader.scrollTo(id, anchor: .center) } }
            }
        }
        .frame(width: 340)
        .frame(maxHeight: 560)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(red: 0.15, green: 0.15, blue: 0.16).opacity(0.97)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.1)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("History of \(title)")
    }

    @ViewBuilder
    private func section(_ name: String, _ n: Int, amber: Bool, @ViewBuilder rows: () -> some View) -> some View {
        if n > 0 {
            Text("\(name.uppercased()) · \(n)").font(.system(size: 10, weight: .semibold))
                .foregroundStyle(amber ? AgentMapStyle.color(.needsYou) : AgentMapStyle.labelDim)
                .padding(.top, 8)
            rows()
        }
    }

    private func meta(_ id: String) -> SessionMeta? { model.sessions.first { $0.id == id } }

    private func row(_ s: MapSession) -> some View {
        let m = meta(s.id)
        let refusal = model.archiveRefusal(s.id)
        let failed = s.status.state == .failed
        let detail = [s.role, AgentMapStyle.name(s.status.state), m?.exitCode.flatMap { $0 == 0 ? nil : "exit \($0)" },
                      s.status.processGone && !failed && s.status.state != .needsYou ? "process gone" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Canvas { ctx, sz in
                    PebbleArt.draw(&ctx, status: s.status, provider: s.provider, at: CGPoint(x: sz.width / 2, y: sz.height / 2), diameter: 18)
                }
                .frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
                    Text(detail).font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let refusal, s.status.state == .needsYou || failed {
                    Text(refusal.reason).font(.system(size: 10)).foregroundStyle(AgentMapStyle.color(.needsYou)).lineLimit(1)
                }
            }
            HStack(spacing: 6) {
                if s.status.state == .needsYou {
                    Button("Answer") { select(s.id) }
                    Button("Transcript") { model.revealSession(s.id) }
                } else if failed {
                    Button("Retry in seat") { Task { await model.reactivate(s.id) } }
                    Button("Log") { model.revealSession(s.id) }
                    Button("Acknowledge") { model.acknowledgeFailure(s.id) }
                } else if MapExit.settled(s.status) {
                    Button("Resume") { Task { await model.reactivate(s.id) } }
                    Button("Transcript") { model.revealSession(s.id) }
                    Button("Archive") { model.archiveFromMap(s.id) }.disabled(refusal != nil)
                } else {
                    Button("Open") { model.revealSession(s.id) }
                }
                // Finished work kept off the field comes back in its own seat, and can go again.
                if history.offMap.contains(s.id) {
                    Button("Show on map") { model.mapPinned.insert(s.id) }
                } else if model.mapPinned.contains(s.id) {
                    Button("Off the map") { model.mapPinned.remove(s.id) }
                }
            }
            .controlSize(.small).clickCursor()
            .padding(.leading, 28)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected == s.id ? Color.white.opacity(0.07) : .clear))
        .id(s.id)
        .contentShape(Rectangle())
        .onTapGesture { select(s.id) }
    }

    private func archivedRow(_ m: SessionMeta) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "archivebox").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(m.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label).lineLimit(1)
                    Text("archived · seat kept").font(.system(size: 10.5)).foregroundStyle(AgentMapStyle.labelDim)
                }
            }
            HStack(spacing: 6) {
                Button("Restore") { model.setArchived(m.id, false) }
                Button("Transcript") { model.revealSession(m.id) }
            }
            .controlSize(.small).clickCursor()
            .padding(.leading, 28)
        }
        .padding(8)
    }
}

/// "Archived Golden · seat kept   Undo", for 8 seconds after an archive from the map.
struct AgentMapUndoToast: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let undo = model.mapArchiveUndo {
            HStack(spacing: 14) {
                Text("Archived \(undo.title) · seat kept").font(.system(size: 12)).foregroundStyle(AgentMapStyle.label)
                    .lineLimit(1)
                Button("Undo") { model.undoMapArchive() }.buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentColor).clickCursor()
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Capsule().fill(Color(red: 0.15, green: 0.15, blue: 0.16).opacity(0.97)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.12)))
        }
    }
}
