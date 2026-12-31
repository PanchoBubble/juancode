import SwiftUI

/// Beside a reply form's send button: ask the agent to keep its response in the asker's
/// chain Notes. Disabled for a session outside a chain, which has nowhere to keep it.
struct SaveNoteToggle: View {
    @Environment(AppModel.self) private var model
    let asker: String?
    @Binding var isOn: Bool

    var body: some View {
        let chain = asker.flatMap { model.chain(forSession: $0) }
        Toggle("Save the response as a note", isOn: chain == nil ? .constant(false) : $isOn)
            .toggleStyle(.checkbox)
            .disabled(chain == nil)
            .help(chain.map { "Saved in \($0.name)'s Notes" } ?? "Notes need a chain; this session is not in one")
    }
}
