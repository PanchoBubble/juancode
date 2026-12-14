import CoreGraphics

/// Places the Agents at work map's labels on screen so none crosses another label or a
/// pebble (juancode-l4im.29): each label tries its own spot, then a few shifted ones, and the
/// caller truncates and retries when nothing fits. Labels placed earlier win, so the caller
/// passes them most important first (chain names, then groups, then sessions).
public struct MapLabelPlacer {
    public private(set) var taken: [CGRect] = []
    private let obstacles: [CGRect]

    /// - obstacles: pebbles on screen, as rects.
    public init(obstacles: [CGRect]) {
        self.obstacles = obstacles
    }

    /// The first free rect for a label of `size` whose anchor point (`ax`, `ay` in 0...1 of its
    /// box) sits at `at`, trying the spot itself, then above, below and beside it. Nil when
    /// every candidate collides; a placed rect is reserved.
    public mutating func place(_ size: CGSize, at: CGPoint, ax: Double, ay: Double) -> CGRect? {
        let w = size.width, h = size.height, gap = 2.0
        let shifts: [(Double, Double)] = [(0, 0), (0, -(h + gap)), (0, h + gap), (-w / 2, 0), (w / 2, 0),
                                          (0, -2 * (h + gap)), (0, 2 * (h + gap))]
        for (dx, dy) in shifts {
            let r = CGRect(x: at.x - ax * w + dx, y: at.y - ay * h + dy, width: w, height: h)
            if !taken.contains(where: { $0.intersects(r) }), !obstacles.contains(where: { $0.intersects(r) }) {
                taken.append(r)
                return r
            }
        }
        return nil
    }

    /// Shorter forms of `text` to try when the full one fits nowhere, longest first, ending
    /// in "…"; never under 6 characters.
    public static func shorter(_ text: String) -> [String] {
        let n = text.count
        return [0.7, 0.5, 0.35].map { Int(Double(n) * $0) }.filter { $0 >= 6 && $0 < n }
            .map { String(text.prefix($0)).trimmingCharacters(in: .whitespaces) + "…" }
    }

    /// Opacity of a new pebble's label `progress` (0...1, linear) through a layout tween: hidden
    /// for the first two thirds, then faded in over the last (juancode-m3mt.13).
    public static func arrivalFade(_ progress: Double) -> Double { min(max((progress - 2.0 / 3) * 3, 0), 1) }
}
