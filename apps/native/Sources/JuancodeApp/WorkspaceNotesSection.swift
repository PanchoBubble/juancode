import SwiftUI
import JuancodeCore

/// The right panel's Notes: the newest three of one chain, and the way into the notes modal.
/// The chain is the selected session's, else the one in scope written to last.
struct WorkspaceNotesSection: View {
    @Environment(AppModel.self) private var model
    /// Nil shows every project.
    let project: String?
    @State private var expanded = false
    @State private var chainSlug: String?
    @State private var notes: [ChainNote] = []

    private var selectedChain: String? {
        (model.showingAgentMap ? model.agentMapLastSession : model.selection)
            .flatMap { model.chain(forSession: $0)?.slug }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().padding(.bottom, 6)
            HStack(spacing: 8) {
                Button { expanded.toggle() } label: {
                    HStack {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption)
                        Text("Notes").font(.system(size: 15, weight: .semibold))
                    }
                }
                .buttonStyle(.plain).clickCursor()
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                Spacer(minLength: 0)
                Button {
                    if let chainSlug { model.notesModal = NotesModalTarget(chainSlug: chainSlug, adding: true) }
                } label: { Label("Add a note", systemImage: "plus") }
                    .buttonStyle(WorkspaceButtonStyle()).disabled(chainSlug == nil)
                    .help(chainSlug == nil ? "Select a chain to add a note" : "Add a note")
            }
            if expanded {
                if let chainSlug, !notes.isEmpty {
                    Button("View all (\(notes.count))") { model.notesModal = NotesModalTarget(chainSlug: chainSlug) }
                        .buttonStyle(.plain).clickCursor()
                        .help("All notes in \(model.chains[chainSlug]?.name ?? "this chain")")
                }
                if notes.isEmpty {
                    Text("No notes yet. Notes your agents post, and requests you add, show here.")
                        .foregroundStyle(WorkspaceTheme.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(notes.reversed().filter { !$0.isSummary }.prefix(3)) { card($0) }
            }
        }
        .padding(.top, 8)
        .task(id: [selectedChain, project]) {
            while !Task.isCancelled {
                await reload()
                await Nap.duration(.seconds(5))
            }
        }
        // A removal or an added note in the modal shows here at once.
        .onChange(of: model.noteRemoval) { _, _ in Task { await reload() } }
        .onChange(of: model.notesModal) { _, _ in Task { await reload() } }
    }

    private func card(_ note: ChainNote) -> some View {
        let kind = NoteStyle.kind(note)
        return Button {
            if let chainSlug { model.notesModal = NotesModalTarget(chainSlug: chainSlug, noteId: note.id) }
        } label: {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: kind.icon).foregroundStyle(kind.color).frame(width: 15)
                    .accessibilityLabel(kind.label)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(model.noteWriter(note)).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Calendar.current.isDateInToday(NoteStyle.date(note)) ? NoteStyle.time(note) : NoteStyle.day(note))
                            .foregroundStyle(WorkspaceTheme.secondary).fixedSize()
                    }
                    Text(NoteStyle.preview(note)).foregroundStyle(WorkspaceTheme.secondary)
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
            }
            .padding(8).frame(maxWidth: .infinity, minHeight: 58, alignment: .topLeading)
            .background(WorkspaceTheme.raised, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor().help("Open this note")
    }

    private func reload() async {
        var slug = selectedChain
        if slug == nil {
            let files = model.chains.active.map { (slug: $0.slug, file: ChainNotes.file(chainId: $0.id)) }
            let newest = await Task.detached(priority: .utility) {
                files.compactMap { item -> (slug: String, at: Date)? in
                    guard let path = item.file?.path,
                          let at = try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
                    else { return nil }
                    return (item.slug, at)
                }.sorted { $0.at > $1.at }.map(\.slug)
            }.value
            // With no notes anywhere in scope, "Add a note" still needs a chain to land in.
            slug = (newest + files.map(\.slug)).first { project == nil || model.chainProject($0) == project }
        }
        let chainId = slug.flatMap { model.chains[$0]?.id }
        let loaded = await Task.detached(priority: .utility) { chainId.map { ChainNotes.read(chainId: $0) } ?? [] }.value
        guard !Task.isCancelled else { return }
        if chainSlug != slug { chainSlug = slug }
        if notes != loaded { notes = loaded }
    }
}
