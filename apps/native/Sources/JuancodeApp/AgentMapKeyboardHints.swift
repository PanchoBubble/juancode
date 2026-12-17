import SwiftUI

/// Map controls join the window registry so sidebar and map codes cannot collide.
extension View {
    func mapHintTarget(_ id: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        accessibilityIdentifier(id).hintTarget(enabled: enabled, action)
    }
}
