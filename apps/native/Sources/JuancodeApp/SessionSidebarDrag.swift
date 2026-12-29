import SwiftUI
import JuancodeCore

/// Use the same transferable for native List rows and expanded scroll-box rows.
/// List's built-in move gesture alone does not export a session ID to pane drops.
struct SessionSidebarDrag: ViewModifier {
    let meta: SessionMeta
    let enabled: Bool
    let model: AppModel
    @State private var targeted = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .contentShape(Rectangle())
                .draggable(meta.id) {
                    Label(meta.title, systemImage: "rectangle.split.2x1")
                        .padding(8)
                        .background(Color.appSurface)
                }
                .dropDestination(for: String.self) { items, location in
                    guard let id = items.first, id != meta.id,
                          model.sessions.contains(where: { $0.id == id && $0.kind != .editor }) else { return false }
                    guard TerminalBackend.shared.useGhostty else { return false }
                    model.splitSession(meta.id, with: id, zone: .trailing)
                    return true
                } isTargeted: { targeted = $0 }
                .help("Drag onto a session to split.")
                .overlay {
                    if targeted && TerminalBackend.shared.useGhostty {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color.accentColor.opacity(0.15))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor))
                            .allowsHitTesting(false)
                    }
                }
        } else {
            content
        }
    }
}

/// Where a session dragged over a pane of `size` would land.
struct SessionDropZoneHint: View {
    let zone: SessionDropZone
    let size: CGSize

    var body: some View {
        let r = zone.rect(in: size).insetBy(dx: 4, dy: 4)
        RoundedRectangle(cornerRadius: 8)
            .fill(Color.accentColor.opacity(0.16))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 2))
            .frame(width: max(0, r.width), height: max(0, r.height))
            .padding(.leading, r.minX)
            .padding(.top, r.minY)
            .allowsHitTesting(false)
            .transition(.opacity)
    }
}

/// Agents at work's session panel takes a sidebar session dropped on it and shows both.
struct SessionSplitDrop: ViewModifier {
    @Environment(AppModel.self) private var model
    let target: String
    let enabled: Bool
    @State private var zone: SessionDropZone?
    @State private var size = CGSize.zero

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                if let zone { SessionDropZoneHint(zone: zone, size: size) }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .onDrop(of: [.text], delegate: SessionSplitDropDelegate(
                size: size, enabled: enabled && TerminalBackend.shared.useGhostty,
                isSession: { id in id != target && model.sessions.contains { $0.id == id && $0.kind != .editor } },
                zone: $zone,
                onDrop: { id, zone in model.splitSession(target, with: id, zone: zone) }))
    }
}

/// Drops a sidebar session row on the open pane to show the two together
/// (juancode-8rk). The zone follows the pointer; the payload, the dragged row's
/// session id, is read once on enter so a project header or text from another app
/// never offers a split, and again on drop.
struct SessionSplitDropDelegate: DropDelegate {
    let size: CGSize
    let enabled: Bool
    let isSession: @MainActor (String) -> Bool
    @Binding var zone: SessionDropZone?
    let onDrop: @MainActor (String, SessionDropZone) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        enabled && info.hasItemsConforming(to: [.text])
    }

    func dropEntered(info: DropInfo) {
        guard validateDrop(info: info) else { return }
        withAnimation(.easeOut(duration: 0.12)) { zone = SessionDropZone.at(info.location, in: size) }
        // Withdraw the offer once the payload turns out not to be another session. A
        // payload that can't be read until the drop keeps it; the drop re-checks.
        load(info) { id in
            if let id, !isSession(id) { zone = nil }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info), zone != nil else { return DropProposal(operation: .forbidden) }
        let next = SessionDropZone.at(info.location, in: size)
        if next != zone { withAnimation(.easeOut(duration: 0.12)) { zone = next } }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        withAnimation(.easeOut(duration: 0.12)) { zone = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let landed = zone else { return false }
        zone = nil
        load(info) { id in
            guard let id, isSession(id) else { return }
            onDrop(id, landed)
        }
        return true
    }

    private func load(_ info: DropInfo, _ then: @escaping @MainActor (String?) -> Void) {
        guard let provider = info.itemProviders(for: [.text]).first else {
            then(nil)
            return
        }
        _ = provider.loadTransferable(type: String.self) { result in
            let id = try? result.get()
            Task { @MainActor in then(id) }
        }
    }
}
