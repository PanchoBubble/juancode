import SwiftUI

/// Visual roles only: callers keep ownership of routing, shortcuts and actions.
enum WorkspaceActionRole {
    case primary, secondary, quiet, selected, destructive

    fileprivate var foreground: Color {
        switch self {
        case .primary: WorkspaceTheme.canvas
        case .selected: WorkspaceTheme.accent
        case .destructive: WorkspaceTheme.error
        case .secondary, .quiet: WorkspaceTheme.text
        }
    }

    fileprivate var fill: Color {
        switch self {
        case .primary: WorkspaceTheme.text
        case .secondary: WorkspaceTheme.raised
        case .selected: WorkspaceTheme.selection
        case .quiet, .destructive: .clear
        }
    }
}

struct WorkspaceButtonStyle: ButtonStyle {
    var role: WorkspaceActionRole = .secondary
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(WorkspaceTheme.Typography.action)
            .foregroundStyle(role.foreground)
            .padding(.horizontal, 12)
            .frame(minHeight: WorkspaceTheme.Metrics.controlHeight)
            .background(role.fill, in: RoundedRectangle(cornerRadius: WorkspaceTheme.Metrics.controlRadius))
            .overlay {
                RoundedRectangle(cornerRadius: WorkspaceTheme.Metrics.controlRadius)
                    .fill(WorkspaceTheme.text.opacity(configuration.isPressed ? 0.12 : (isHovered ? 0.06 : 0)))
                    .allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: WorkspaceTheme.Metrics.controlRadius))
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { isHovered = $0 }
    }
}

/// Use for text fields and custom controls; the owner passes its FocusState value.
private struct WorkspaceFocusRing: ViewModifier {
    var isFocused: Bool
    var radius: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle(cornerRadius: radius)
                .strokeBorder(isFocused ? WorkspaceTheme.focus : .clear,
                              lineWidth: contrast == .increased ? 3 : 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

extension View {
    func workspaceFocusRing(_ isFocused: Bool, radius: CGFloat = WorkspaceTheme.Metrics.controlRadius) -> some View {
        modifier(WorkspaceFocusRing(isFocused: isFocused, radius: radius))
    }

    /// Apply to a field's padded container and pass the field's FocusState value.
    func workspaceField(isFocused: Bool) -> some View {
        font(WorkspaceTheme.Typography.field)
            .foregroundStyle(WorkspaceTheme.text)
            .tint(WorkspaceTheme.accent)
            .background(WorkspaceTheme.field, in: RoundedRectangle(cornerRadius: WorkspaceTheme.Metrics.controlRadius))
            .overlay {
                RoundedRectangle(cornerRadius: WorkspaceTheme.Metrics.controlRadius)
                    .strokeBorder(WorkspaceTheme.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .workspaceFocusRing(isFocused)
    }
}

/// A native Button retains keyboard activation, disabled semantics and caller shortcuts.
struct WorkspaceButton<Label: View>: View {
    var role: WorkspaceActionRole = .secondary
    var action: () -> Void
    @ViewBuilder var label: () -> Label
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action, label: label)
            .buttonStyle(WorkspaceButtonStyle(role: role))
            .focused($isFocused)
            .workspaceFocusRing(isFocused)
    }
}

/// The label is required even though only the symbol is drawn.
struct WorkspaceIconButton: View {
    var label: String
    var systemImage: String
    var isSelected = false
    var action: () -> Void
    @FocusState private var isFocused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: WorkspaceTheme.Metrics.iconSize))
                .foregroundStyle(isSelected ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                .frame(minWidth: WorkspaceTheme.Metrics.iconTarget, minHeight: WorkspaceTheme.Metrics.iconTarget)
                .background(isSelected ? WorkspaceTheme.selection : (isHovered ? WorkspaceTheme.raised : .clear),
                            in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        .workspaceFocusRing(isFocused, radius: 6)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { isHovered = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// Always pair status color with text/symbols so state is not conveyed by color alone.
enum WorkspaceStatus {
    case queued, inProgress, ready, attention, failed

    var color: Color {
        switch self {
        case .queued: WorkspaceTheme.secondary
        case .inProgress: WorkspaceTheme.inProgress
        case .ready: WorkspaceTheme.ready
        case .attention: WorkspaceTheme.attention
        case .failed: WorkspaceTheme.error
        }
    }

    var label: String {
        switch self {
        case .queued: "Queued"
        case .inProgress: "In progress"
        case .ready: "Ready"
        case .attention: "Needs you"
        case .failed: "Failed"
        }
    }

    var systemImage: String {
        switch self {
        case .queued: "clock"
        case .inProgress: "circle.lefthalf.filled"
        case .ready: "checkmark.circle"
        case .attention: "exclamationmark.bubble"
        case .failed: "exclamationmark.circle"
        }
    }
}

struct WorkspaceStatusLabel: View {
    var status: WorkspaceStatus

    var body: some View {
        Label(status.label, systemImage: status.systemImage)
            .font(WorkspaceTheme.Typography.caption)
            .foregroundStyle(status.color)
    }
}

/// Compact count or context badge. Supply a spoken label such as “3 unread outputs”.
struct WorkspaceBadge: View {
    var text: String
    var accessibilityLabel: String
    var color: Color = WorkspaceTheme.accent

    var body: some View {
        Text(text)
            .font(WorkspaceTheme.Typography.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .accessibilityLabel(accessibilityLabel)
    }
}

/// Determinate task progress; nil uses the native indeterminate indicator.
struct WorkspaceProgress: View {
    var value: Double?
    var label: String

    private var fraction: Double? {
        value.map { $0.isFinite ? min(1, max(0, $0)) : 0 }
    }

    var body: some View {
        Group {
            if let fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .tint(WorkspaceTheme.inProgress)
        .accessibilityLabel(label)
    }
}

/// Small determinate ring for provider avatars. Draw it outside the avatar content.
struct WorkspaceProgressRing: View {
    var value: Double
    var label: String
    var size: CGFloat = 20

    private var fraction: Double { value.isFinite ? min(1, max(0, value)) : 0 }

    var body: some View {
        ZStack {
            Circle().strokeBorder(WorkspaceTheme.border, lineWidth: 2)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(WorkspaceTheme.inProgress, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(1)
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
    }
}

#Preview("Workspace controls") {
    VStack(alignment: .leading, spacing: WorkspaceTheme.Metrics.fieldGap) {
        Text("Workspace controls").font(WorkspaceTheme.Typography.heading)
        HStack {
            WorkspaceButton(role: .primary, action: {}) { Text("Reply") }
            WorkspaceButton(action: {}) { Text("Cancel") }
            WorkspaceButton(role: .selected, action: {}) { Text("Designs") }
            WorkspaceButton(action: {}) { Text("Unavailable") }.disabled(true)
            WorkspaceIconButton(label: "Add project", systemImage: "plus", action: {})
            WorkspaceIconButton(label: "Map", systemImage: "square.grid.2x2", isSelected: true, action: {})
        }
        Text("Focused field").padding(8).workspaceField(isFocused: true)
        HStack {
            WorkspaceBadge(text: "3", accessibilityLabel: "3 unread outputs")
            WorkspaceStatusLabel(status: .queued)
            WorkspaceStatusLabel(status: .inProgress)
            WorkspaceStatusLabel(status: .ready)
            WorkspaceStatusLabel(status: .attention)
            WorkspaceStatusLabel(status: .failed)
        }
        HStack {
            WorkspaceProgressRing(value: 0.68, label: "Reconnect PTY")
            WorkspaceProgress(value: 0.68, label: "Reconnect PTY")
        }
    }
    .padding(WorkspaceTheme.Metrics.panelInset)
    .foregroundStyle(WorkspaceTheme.text)
    .background(WorkspaceTheme.canvas)
    .preferredColorScheme(.dark)
}
