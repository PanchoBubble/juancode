import AppKit
import JuancodeCore
import SwiftUI

extension ProviderId {
    /// A distinct hue per agent so session rows can be told apart at a glance. Session
    /// status rides on the leading rail instead of the icon tint. Kept clear of the
    /// status vocabulary (orange = working, blue = idle, green = done) where possible.
    var brandColor: Color {
        switch self {
        case .claude: Color(red: 0.85, green: 0.47, blue: 0.34)
        case .codex: .primary  // white in dark mode, black in light: visible on both
        case .opencode: Color(red: 0.96, green: 0.45, blue: 0.71)
        case .kimi: Color(red: 0.09, green: 0.51, blue: 1.0)
        case .cursor: .primary
        case .antigravity: Color(red: 0.55, green: 0.36, blue: 0.96)
        }
    }
}

struct ProviderIcon: View {
    private static let iconsBundle: Bundle = {
        if let url = Bundle.main.url(forResource: "Juancode_JuancodeApp", withExtension: "bundle"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        return .module
    }()

    let provider: ProviderId
    var size: CGFloat = 12
    var tint: Color = .secondary
    var working: Bool = false
    /// Tooltip override; the provider's name when nil.
    var help: String? = nil

    private var label: String { Providers.spec(for: provider).label }
    private var image: NSImage? { Self.templateImage(for: provider) }

    private static var cache: [ProviderId: NSImage] = [:]

    /// The provider's template mark, read from the bundle once; Canvas pebbles draw it every frame.
    static func templateImage(for provider: ProviderId) -> NSImage? {
        if let hit = cache[provider] { return hit }
        guard let image = iconsBundle.image(forResource: provider.rawValue) else { return nil }
        image.isTemplate = true
        cache[provider] = image
        return image
    }

    var body: some View {
        if let image {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .foregroundStyle(tint)
                .modifier(AgentWorkPulse(working: working))
                .help(help ?? label)
                .accessibilityLabel(label)
        }
    }
}
