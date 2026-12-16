import SwiftUI

/// A finder's query field (and `/`'s): ⏎ accepts, Esc cancels, ↑↓ ⌃N/⌃P Tab/⇧Tab move
/// the picker, and Backspace on an empty query cancels, as in the plugin. Takes the
/// keyboard whenever `focusToken` changes; the panel's catcher takes it back on close.
struct PickerPromptField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusToken: Int
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onMove: ((Int) -> Void)?
    var projectSearchFocus: Binding<Bool>? = nil

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PickerPromptField
        var focusedToken: Int?
        init(_ parent: PickerPromptField) { self.parent = parent }

        func controlTextDidBeginEditing(_ note: Notification) { parent.projectSearchFocus?.wrappedValue = true }
        func controlTextDidEndEditing(_ note: Notification) { parent.projectSearchFocus?.wrappedValue = false }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if parent.projectSearchFocus != nil,
               selector == #selector(NSResponder.insertTab(_:)) || selector == #selector(NSResponder.insertBacktab(_:)) {
                return false
            }
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
            // ⌃N / ⌃P arrive as these through the standard key bindings.
            case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)):
                guard let onMove = parent.onMove else { return false }
                onMove(1)
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)):
                guard let onMove = parent.onMove else { return false }
                onMove(-1)
            case #selector(NSResponder.deleteBackward(_:)) where textView.string.isEmpty && parent.projectSearchFocus == nil:
                parent.onCancel()
            default:
                return false
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = projectSearchFocus != nil ? .systemFont(ofSize: 14) : .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.placeholderString = placeholder
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = placeholder
        if context.coordinator.focusedToken != focusToken {
            context.coordinator.focusedToken = focusToken
            Self.focus(field, attempts: 20)
        }
    }

    /// Make `field` first responder once it is in a window, as `ReviewDraftEditor` does.
    private static func focus(_ field: NSTextField, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(attempts == 20 ? 0 : 50)) { [weak field] in
            guard let field else { return }
            if let window = field.window {
                window.makeFirstResponder(field)
            } else if attempts > 0 {
                focus(field, attempts: attempts - 1)
            }
        }
    }
}
