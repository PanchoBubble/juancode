import JuancodeWire
import SwiftUI

/// Left drawer (chat-app style): search, Assistant, projects, then recent chats by day.
/// Opens from the left edge or the dock's ☰; the terminal stays full-height beneath it.
struct SessionDrawer: View {
    let core: RemoteCore
    let selected: String?
    let open: (String) -> Void
    let newAssistant: () -> Void
    let openProject: (String) -> Void
    let newChat: () -> Void
    let allProjects: () -> Void
    @State private var query = ""

    private var projects: [ProjectGroup] {
        Array(ProjectGroup.group(core.sessions, recentOnly: true)
            .lazy.filter { !$0.path.hasSuffix(RemoteCore.assistantDirSuffix) }.prefix(5))
    }

    private var all: [SessionMeta] {
        core.sessions.filter { $0.kind == .agent && !$0.archived }.sorted { $0.updatedAt > $1.updatedAt }
    }

    private var chats: [SessionMeta] {
        let all = self.all
        guard !query.isEmpty else { return Array(all.prefix(40)) }
        return all.filter { "\($0.displayTitle) \($0.cwd)".localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Tok.secondary)
                    TextField("Search chats", text: $query).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                .padding(.horizontal, 10).frame(height: 40)
                .background(Tok.surface, in: RoundedRectangle(cornerRadius: 10))
                Button(action: newChat) {
                    Image(systemName: "square.and.pencil").font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44).foregroundStyle(.white)
                        .background(Tok.blue, in: RoundedRectangle(cornerRadius: 12))
                }
                .accessibilityLabel("New chat")
            }
            .padding(.horizontal, 16).padding(.bottom, 8)

            List {
                if query.isEmpty {
                    Section {
                        row(icon: "sparkles", title: "Assistant") {
                            if let assistant = all.first(where: { $0.cwd.hasSuffix(RemoteCore.assistantDirSuffix) }) {
                                open(assistant.id)
                            } else {
                                newAssistant()
                            }
                        }
                    }
                    Section {
                        ForEach(projects) { p in
                            Button { openProject(p.path) } label: { projectRow(p) }.buttonStyle(.plain)
                        }
                        row(icon: "folder", title: "All projects", action: allProjects)
                    } header: { header("Projects") }
                }
                ForEach(days, id: \.title) { day in
                    Section {
                        ForEach(day.sessions, id: \.id) { s in
                            Button { open(s.id) } label: { chatRow(s) }.buttonStyle(.plain)
                                .listRowBackground(s.id == selected ? Tok.surface2 : Color.clear)
                        }
                    } header: { header(day.title) }
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
        }
        .padding(.top, 8)
        .background(Tok.bg2)
    }

    /// Chats bucketed Today / Yesterday / Earlier, newest first.
    private var days: [(title: String, sessions: [SessionMeta])] {
        let cal = Calendar.current
        let buckets = Dictionary(grouping: chats) { s -> Int in
            let d = Date(timeIntervalSince1970: Double(s.updatedAt) / 1000)
            return cal.isDateInToday(d) ? 0 : cal.isDateInYesterday(d) ? 1 : 2
        }
        return [(0, "Today"), (1, "Yesterday"), (2, "Earlier")].compactMap { key, title in
            buckets[key].map { (title, $0) }
        }
    }

    private func header(_ text: String) -> some View {
        Text(text).font(.footnote.weight(.semibold)).foregroundStyle(Tok.secondary).textCase(.uppercase)
    }

    private func row(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.body.weight(.semibold)).foregroundStyle(Tok.text)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain).listRowBackground(Color.clear)
    }

    private func projectRow(_ p: ProjectGroup) -> some View {
        let live = p.sessions.filter { $0.status != .exited && !$0.dormant }.count
        let waiting = p.sessions.filter(core.isWaiting).count
        return HStack(spacing: 12) {
            Text(p.name.prefix(2).uppercased()).font(.caption.bold()).foregroundStyle(Tok.blue)
                .frame(width: 28, height: 28).background(Tok.blue.opacity(0.18), in: RoundedRectangle(cornerRadius: 7))
            Text(p.name).foregroundStyle(Tok.text).lineLimit(1)
            Spacer()
            if waiting > 0 {
                Text("\(waiting)").font(.caption.bold()).foregroundStyle(.black)
                    .padding(.horizontal, 6).background(Tok.waiting, in: Capsule())
            } else if live > 0 {
                Text("● \(live)").font(.caption).foregroundStyle(Tok.context(0))
            }
        }
        .frame(minHeight: 44).contentShape(Rectangle())
        .listRowBackground(Color.clear)
    }

    private func chatRow(_ s: SessionMeta) -> some View {
        HStack(spacing: 10) {
            Circle().fill(core.isWaiting(s) ? Tok.waiting : .clear).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.displayTitle).foregroundStyle(Tok.text).lineLimit(1)
                Text(s.projectName).font(.footnote).foregroundStyle(Tok.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44).contentShape(Rectangle())
    }
}
