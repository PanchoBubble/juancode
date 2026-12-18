import SwiftUI
import JuancodeCore

// Renaming a chain (juancode-jx9m.3): by hand inline in the chain view's header, or by
// asking Sonnet for a fresh name. Both go to the daemon's `renameChain`, so the map,
// sidebar card and chain view all redraw from the book it broadcasts.

/// The chain view's title: click the pencil (or double-click the name) to edit it inline,
/// the sparkles to have Sonnet name it. A failed suggestion shows underneath, non-modal.
struct ChainTitleEditor: View {
    @Environment(AppModel.self) private var model
    let chain: Chain
    @State private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if let binding = Binding($draft) {
                    TextField("Chain name", text: binding)
                        .textFieldStyle(.roundedBorder)
                        .font(.title2.weight(.semibold))
                        .focused($focused)
                        .onSubmit(commit)
                        .onExitCommand { draft = nil }
                        .onChange(of: focused) { _, now in if !now { commit() } }
                        .frame(maxWidth: 420)
                        .accessibilityLabel("Chain name")
                } else {
                    Text(chain.name).font(.title2.weight(.semibold)).textSelection(.enabled)
                        .onTapGesture(count: 2, perform: beginEdit)
                    Button(action: beginEdit) { Image(systemName: "pencil") }
                        .buttonStyle(.borderless)
                        .help("Rename this chain")
                        .accessibilityLabel("Rename chain \(chain.name)")
                        .clickCursor()
                    ChainAutoNameButton(chain: chain)
                }
            }
            if let error = model.chainNamingErrors[chain.slug] {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red).lineLimit(2)
            }
        }
    }

    private func beginEdit() {
        draft = chain.name
        focused = true
    }

    private func commit() {
        guard let name = draft else { return }
        draft = nil
        Task { await model.renameChain(chain.slug, to: name) }
    }
}

/// Sonnet's rename: a sparkles button that turns into a spinner while it runs.
struct ChainAutoNameButton: View {
    @Environment(AppModel.self) private var model
    let chain: Chain

    var body: some View {
        if model.chainsNaming.contains(chain.slug) {
            ProgressView().controlSize(.small)
                .help("Sonnet is naming this chain…")
                .accessibilityLabel("Naming chain")
        } else {
            Button { Task { await model.autoNameChain(chain.slug) } } label: {
                Image(systemName: "sparkles")
            }
            .buttonStyle(.borderless)
            .help("Ask Sonnet for a fresh name from this chain's sessions, notes and summary")
            .accessibilityLabel("Suggest a name for chain \(chain.name)")
            .clickCursor()
        }
    }
}

/// The sidebar card's naming state: a spinner while Sonnet works, a warning glyph after it failed.
struct ChainNamingStatus: View {
    @Environment(AppModel.self) private var model
    let slug: String

    var body: some View {
        if model.chainsNaming.contains(slug) {
            ProgressView().controlSize(.mini).help("Sonnet is naming this chain…")
        } else if let error = model.chainNamingErrors[slug] {
            Button { model.chainNamingErrors[slug] = nil } label: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9)).foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help("\(error) Click to dismiss.")
            .accessibilityLabel(error)
        }
    }
}

/// "Rename…" for a chain from a context menu: an alert with the name in a text field.
struct ChainRenameAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    let chain: Chain
    @Binding var draft: String?

    func body(content: Content) -> some View {
        content.alert("Rename chain", isPresented: Binding(
            get: { draft != nil }, set: { if !$0 { draft = nil } }
        )) {
            TextField("Chain name", text: Binding(get: { draft ?? "" }, set: { draft = $0 }))
            Button("Rename") {
                let name = draft ?? ""
                Task { await model.renameChain(chain.slug, to: name) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
