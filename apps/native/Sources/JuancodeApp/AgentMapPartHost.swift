import SwiftUI

/// One part of the Agents at work screen (the header, the right panel, the session panel)
/// cut off from the map's body (juancode-m3mt.17). Use it with `.equatable()`.
///
/// - Its body runs only when `key` changes or when model state that `content` reads changes.
///   `content` runs inside this body, so the observation tracking goes to this view: a PRs refresh
///   or a design list change re-runs the part and never the map's Canvas layers.
/// - A pan, a zoom or a hover re-runs the map's body, but with an equal `key` this part is
///   skipped.
/// - An equal `key` keeps the old `content`, and its closures with it. They must read the
///   current camera and frame when they fire, not capture them.
struct MapPartHost<Key: Equatable & Sendable, Content: View>: View, Equatable {
    let key: Key
    @ViewBuilder let content: () -> Content

    nonisolated static func == (a: Self, b: Self) -> Bool { a.key == b.key }

    var body: some View { content() }
}
