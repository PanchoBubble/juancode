import SwiftUI
import AppKit
import JuancodeCore
import JuancodeServices
import JuancodeDesktop

// MARK: - File card (header + hunks + inline comments)

struct FileCard: View {
    @Environment(AppModel.self) private var model
    let sessionId: String
    let file: DiffFile
    let comments: [DiffComment]
    let collapsed: Bool
    /// Whether this is the keyboard-selected file (thin accent rule down its side).
    var selected: Bool = false
    let onToggleCollapse: () -> Void
    /// A lowercased content-search query. When non-empty, diff rows whose raw text
    /// contains it get a highlight wash. Empty (the default) is a no-op.
    var contentMatch: String = ""

    /// The (side, line, endLine) range a new comment is being composed on, if any.
    /// A single-line click sets line == endLine; a drag-select widens the range.
    @State private var composing: ComposeAnchor?
    @State private var draft = ""

    /// Live drag-select state: the global flat-row index the drag started on, the
    /// index currently under the cursor, and the measured uniform row height. Non-nil
    /// only while a press-drag is in flight over the line stack.
    @State private var dragAnchorIndex: Int?
    @State private var dragCurrentIndex: Int?
    /// Reported frame of each flat diff row (global index → rect in the drag space),
    /// used to hit-test the drag cursor against actual row geometry.
    @State private var rowFrames: [Int: CGRect] = [:]

    /// Where comment composition is anchored. Mirrors the range data model (side +
    /// start line + end line) so a drag can populate a multi-line range.
    private struct ComposeAnchor: Equatable {
        let side: CommentSide
        let line: Int
        let endLine: Int
    }

    /// Identifies a coordinate space local to one file's diff line stack.
    private var dragSpace: String { "diff-lines-\(file.path)" }

    /// Parse + per-line syntax highlighting for this card, computed ONCE off-main
    /// (see the `.task` below) — never in a body evaluation. Before this, `hunks`
    /// was a computed property calling `parseUnifiedDiff` and every row re-ran the
    /// highlighter per render, so each drag-select tick re-parsed the whole diff —
    /// the panel's jank (juancode-it1). Kept across re-collapse so re-expanding is
    /// instant.
    @State private var renderedDiff: RenderedFileDiff?

    /// Whether this card has textual content that needs a render model at all.
    private var wantsRender: Bool { !file.binary && !file.truncated && !file.diff.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            cardHeader
            if collapsed {
                // A folded generated/oversized file explains itself in one line so you
                // can skip it without expanding (expand-on-demand via the chevron).
                if let summary = collapseSummary(for: file) {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        Text(summary).font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text("Expand to view").font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                }
            } else {
                if file.binary {
                    note("Binary file — diff not shown.")
                } else if file.truncated {
                    note("Diff too large to display.")
                } else if let rd = renderedDiff {
                    if rd.hunks.isEmpty {
                        note("No textual changes.")
                    } else {
                        hunkBody(rd)
                    }
                } else if wantsRender {
                    // First compute in flight — single-digit ms off-main.
                    note("Rendering…")
                } else {
                    note("No textual changes.")
                }
            }
        }
        .background(Color(NSColor.textBackgroundColor).opacity(0.4))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .stroke(selected ? Color.accentColor.opacity(0.8) : Color.secondary.opacity(0.25),
                    lineWidth: selected ? 1.5 : 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        // Recompute when the card is (or becomes) expanded and the diff text changes.
        // Collapsed cards never pay for a parse/highlight (they're the default state).
        .task(id: collapsed ? nil : file.diff) {
            guard !collapsed, wantsRender, renderedDiff?.source != file.diff else { return }
            let gen = (renderedDiff?.generation ?? 0) + 1
            let (diffText, path) = (file.diff, file.path)
            let out = await Task.detached(priority: .userInitiated) {
                RenderedFileDiff.compute(diff: diffText, path: path, generation: gen)
            }.value
            if !Task.isCancelled { renderedDiff = out }
        }
    }

    private var cardHeader: some View {
        HStack(spacing: 8) {
            Button(action: onToggleCollapse) {
                HStack(spacing: 6) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                    Text(file.status.rawValue)
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(statusColor)
                    Text(file.oldPath != nil ? "\(file.oldPath!) → \(file.path)" : file.path)
                        .font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                }
            }
            .buttonStyle(.plain)
            .clickCursor()
            Spacer(minLength: 6)
            Text("+\(file.additions)").font(.system(size: 10)).foregroundStyle(.green)
            Text("−\(file.deletions)").font(.system(size: 10)).foregroundStyle(.red)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color.secondary.opacity(0.08))
    }

    /// The diff rows, comments, and composer, laid out top-to-bottom. The whole stack
    /// is wrapped in a named coordinate space and carries a press-drag-release gesture:
    /// pressing a line and dragging across others highlights the spanned rows, and
    /// releasing opens the composer anchored to that range. A press with no drag falls
    /// through to the per-row tap (single-line comment), preserving 3bq's behavior.
    private func hunkBody(_ rd: RenderedFileDiff) -> some View {
        // Each flat row is addressed by its global index so frame reports and the
        // drag-select highlight share one index space.
        return VStack(spacing: 0) {
            ForEach(rd.flatLines.indices, id: \.self) { idx in
                let line = rd.flatLines[idx]
                let matched = !contentMatch.isEmpty && line.text.lowercased().contains(contentMatch)
                DiffLineRow(
                    generation: rd.generation,
                    index: idx,
                    kind: line.kind,
                    oldLine: line.oldLine,
                    newLine: line.newLine,
                    side: line.anchor?.side,
                    anchorLine: line.anchor?.line,
                    text: rd.rendered[idx],
                    selected: isRowSelected(idx, side: line.anchor?.side, line: line.anchor?.line),
                    highlighted: matched,
                    onComment: { side, ln in
                        beginCompose(ComposeAnchor(side: side, line: ln, endLine: ln))
                    })
                    // `.equatable()` is load-bearing: the closure field means SwiftUI
                    // can't memcmp-diff the row, so without it every row body re-runs
                    // on every drag tick. The explicit == compares (generation, index,
                    // selected) only — content changes always bump `generation`.
                    .equatable()
                    // Report this row's frame (in the stack's coordinate space) so the
                    // drag gesture can hit-test the cursor against actual row geometry —
                    // robust to the comments/composer interspersed below.
                    .background(rowFrameReporter(index: idx))
                if let a = line.anchor {
                    // Existing comments whose range ENDS on this line (so a range comment
                    // shows once, under its last line — matching how it anchors).
                    ForEach(comments.filter { $0.side == a.side && $0.endLine == a.line }, id: \.id) { c in
                        CommentRow(comment: c) { model.deleteComment(sessionId, commentId: c.id) }
                    }
                    // The composer, if its range ends on this line.
                    if let comp = composing, comp.side == a.side, comp.endLine == a.line {
                        composer(comp)
                    }
                }
            }
        }
        .coordinateSpace(name: dragSpace)
        .onPreferenceChange(RowFramesKey.self) { rowFrames = $0 }
        // Simultaneous so a stationary press still reaches each row's single-line tap;
        // the gesture only takes over once the cursor actually crosses into another row.
        .simultaneousGesture(dragSelectGesture)
    }

    /// A clear backdrop that publishes this row's frame in the drag coordinate space.
    private func rowFrameReporter(index: Int) -> some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: RowFramesKey.self,
                value: [index: geo.frame(in: .named(dragSpace))])
        }
    }

    /// Press-drag-release over the line stack. A non-zero `minimumDistance` is
    /// load-bearing: a zero-distance drag wins gesture arbitration on the first
    /// movement and starves the enclosing ScrollView, killing scroll over the diff.
    /// The threshold lets a scroll start reach the ScrollView while a deliberate
    /// click-drag (which spans rows, far past the threshold) still range-selects.
    /// Single-line clicks are handled separately by each row's own tap gesture.
    private var dragSelectGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named(dragSpace))
            .onChanged { value in
                guard let start = rowIndex(at: value.startLocation),
                      let now = rowIndex(at: value.location) else { return }
                // Only engage range-select once the drag spans more than one row, so a
                // stationary press doesn't pre-empt the per-row single-line tap.
                if now != start || dragAnchorIndex != nil {
                    dragAnchorIndex = start
                    dragCurrentIndex = now
                }
            }
            .onEnded { value in
                defer { dragAnchorIndex = nil; dragCurrentIndex = nil }
                guard let start = dragAnchorIndex,
                      let now = rowIndex(at: value.location) ?? dragCurrentIndex,
                      start != now else { return }  // no drag → let the tap handle it
                beginRangeCompose(start: start, end: now)
            }
    }

    /// Hit-test a point (in the stack's coordinate space) against the reported row
    /// frames, returning the global index of the row it falls in, clamped to the ends.
    private func rowIndex(at point: CGPoint) -> Int? {
        guard !rowFrames.isEmpty else { return nil }
        // Exact containment first.
        if let hit = rowFrames.first(where: { $0.value.contains(point) }) { return hit.key }
        // Otherwise clamp to nearest by vertical position (drag overshot top/bottom).
        let sorted = rowFrames.sorted { $0.value.minY < $1.value.minY }
        guard let first = sorted.first, let last = sorted.last else { return nil }
        if point.y <= first.value.minY { return first.key }
        if point.y >= last.value.maxY { return last.key }
        // Between rows (gaps from interspersed comments): pick the closest by midpoint.
        return sorted.min { abs($0.value.midY - point.y) < abs($1.value.midY - point.y) }?.key
    }

    /// True while a drag-select spans this flat row index, or while the composer is
    /// open on a range covering this row's anchor — the highlight must survive the
    /// drag ending so the commented-on lines stay visible under the comment box.
    private func isRowSelected(_ index: Int, side: CommentSide?, line: Int?) -> Bool {
        if let a = dragAnchorIndex, let c = dragCurrentIndex {
            return normalizedLineRange(anchor: a, current: c).contains(index)
        }
        if let comp = composing, let side, let line {
            return side == comp.side && (comp.line...comp.endLine).contains(line)
        }
        return false
    }

    private func beginCompose(_ anchor: ComposeAnchor) {
        composing = anchor
        draft = ""
    }

    /// Turn a flat-index drag range into a side+line range and open the composer.
    /// Anchors to the side+line of the range's two endpoints; if the endpoints land on
    /// different sides (e.g. a delete then an insert), falls back to the new side using
    /// whatever line numbers are available, normalized low→high.
    private func beginRangeCompose(start: Int, end: Int) {
        let range = normalizedLineRange(anchor: start, current: end)
        let rows = renderedDiff?.flatLines ?? []
        let anchors = range.compactMap { rows.indices.contains($0) ? rows[$0].anchor : nil }
        guard let first = anchors.first, let last = anchors.last else { return }
        // Prefer keeping both endpoints on one side; if they differ, take the new side.
        let side: CommentSide = first.side == last.side ? first.side : .new
        let lines = anchors.filter { $0.side == side }.map(\.line)
        guard let lo = lines.min(), let hi = lines.max() else {
            beginCompose(ComposeAnchor(side: first.side, line: first.line, endLine: first.line))
            return
        }
        beginCompose(ComposeAnchor(side: side, line: lo, endLine: hi))
    }

    private func composer(_ anchor: ComposeAnchor) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(commentRangeLabel(side: anchor.side, line: anchor.line, endLine: anchor.endLine))
                .font(.system(size: 10)).foregroundStyle(.secondary)
            TextEditor(text: $draft)
                .font(.system(size: 12))
                .multilineSubmit { commitComposer(anchor) }
                .frame(height: 44)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
            HStack {
                Button("Comment") { commitComposer(anchor) }
                    .controlSize(.small)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .clickCursor()
                Button("Cancel") { cancelComposer() }.controlSize(.small).clickCursor()
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.06))
        // Esc dismisses the open editor (juancode-ck4).
        .onExitCommand { cancelComposer() }
    }

    /// Stage the draft as a comment, capturing the annotated diff line(s) so the
    /// review composer can quote the highlighted hunk back to the agent.
    private func commitComposer(_ anchor: ComposeAnchor) {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let quote = renderedDiff.map {
            quotedDiffLines($0.flatLines, side: anchor.side, from: anchor.line, through: anchor.endLine)
        }
        model.addComment(sessionId, file: file.path, side: anchor.side,
                         line: anchor.line, endLine: anchor.endLine, body: draft,
                         quote: (quote?.isEmpty ?? true) ? nil : quote)
        cancelComposer()
    }

    private func cancelComposer() {
        composing = nil
        draft = ""
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 5)
    }

    private var statusColor: Color {
        switch file.status {
        case .modified: return .orange
        case .added, .untracked: return .green
        case .deleted: return .red
        case .renamed: return .blue
        }
    }
}

/// Collects each diff row's frame (keyed by its global flat index) so the parent's
/// drag-select gesture can hit-test the cursor against real row geometry.
private struct RowFramesKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// Precomputed render model for one file's diff: parse + per-line syntax
/// highlighting done ONCE (off-main via `FileCard`'s `.task`), never in a body
/// evaluation. Equality is a generation stamp so SwiftUI diffing never walks the
/// line arrays or AttributedString contents.
struct RenderedFileDiff: Equatable, Sendable {
    /// Monotonic per-compute stamp; any content change comes from a new `compute`
    /// which bumps it, so rows can compare (generation, index) instead of text.
    let generation: Int
    /// The diff text this model was computed from — lets the card skip a recompute
    /// when a re-expand re-fires its `.task` over the same content.
    let source: String
    let hunks: [DiffHunk]
    /// Every visible diff line flattened to a single indexed list, so a drag offset
    /// can address any row regardless of which hunk it lives in.
    let flatLines: [DiffLine]
    /// Index-aligned with `flatLines`: tinted +/-/space marker + syntax colors, with
    /// word-level intraline changes background-tinted on paired delete/insert lines.
    let rendered: [AttributedString]
    static func == (a: Self, b: Self) -> Bool { a.generation == b.generation }

    /// Pure — safe to run in `Task.detached`.
    static func compute(diff: String, path: String, generation: Int) -> RenderedFileDiff {
        let hunks = parseUnifiedDiff(diff)
        let flat = hunks.flatMap(\.lines)
        let syntax = highlightDiff(hunks, path: path)
        // Word-level changed spans per line, from each delete/insert pair in a hunk.
        var intraline: [Int: [Range<Int>]] = [:]
        for pair in intralinePairs(flat) {
            let (old, new) = intralineWordRanges(old: flat[pair.delete].text, new: flat[pair.insert].text)
            if !old.isEmpty { intraline[pair.delete] = old }
            if !new.isEmpty { intraline[pair.insert] = new }
        }
        // The leading +/-/space marker, tinted by diff kind, plus the line content
        // with per-language vim syntax colors layered on top. The marker keeps the
        // diff add/remove semantics legible; the content gets the warm vim palette.
        let rendered = flat.indices.map { idx -> AttributedString in
            let line = flat[idx]
            var out = AttributedString(marker(for: line.kind))
            out.foregroundColor = markerColor(for: line.kind)
            var content = VimSyntaxPalette.attributed(line.text, tokens: syntax[idx])
            if let ranges = intraline[idx] {
                applyIntralineHighlight(&content, ranges: ranges, kind: line.kind)
            }
            out.append(content)
            return out
        }
        return RenderedFileDiff(generation: generation, source: diff, hunks: hunks,
                                flatLines: flat, rendered: rendered)
    }

    /// Tint the changed character ranges of a line's content with the add/remove
    /// intraline background. Offsets are into the content (marker-free) character view.
    private static func applyIntralineHighlight(_ s: inout AttributedString, ranges: [Range<Int>],
                                                kind: DiffLine.Kind) {
        let bg = kind == .insert ? VimSyntaxPalette.intralineAdd : VimSyntaxPalette.intralineRemove
        let chars = s.characters
        for r in ranges {
            guard r.lowerBound < r.upperBound,
                  let lo = chars.index(chars.startIndex, offsetBy: r.lowerBound, limitedBy: chars.endIndex),
                  let hi = chars.index(chars.startIndex, offsetBy: r.upperBound, limitedBy: chars.endIndex)
            else { continue }
            s[lo..<hi].backgroundColor = bg
        }
    }

    private static func marker(for kind: DiffLine.Kind) -> String {
        switch kind {
        case .insert: return "+"
        case .delete: return "-"
        case .context: return " "
        }
    }

    private static func markerColor(for kind: DiffLine.Kind) -> Color {
        switch kind {
        case .insert: return VimSyntaxPalette.diffAdd
        case .delete: return VimSyntaxPalette.diffRemove
        case .context: return .secondary
        }
    }
}

/// One diff line. A single click on it starts a single-line comment on that side+line
/// (3bq behavior); a press-and-drag across rows is handled by the parent's gesture,
/// which sets `selected` to highlight the spanned lines.
///
/// Equatable so the `.equatable()` wrapper at the use site can skip unchanged rows
/// (the closure field defeats SwiftUI's memberwise diffing). `==` deliberately
/// compares only (generation, index, selected): comparing AttributedString contents
/// would be O(chars) per drag tick — as bad as the re-parse this replaced. Safe
/// because any content change comes via a new `RenderedFileDiff.compute`, which
/// bumps `generation`.
private struct DiffLineRow: View, Equatable {
    let generation: Int
    /// Global flat-row index in the card's line stack.
    let index: Int
    let kind: DiffLine.Kind
    let oldLine: Int?
    let newLine: Int?
    /// Flattened `DiffLine.anchor` (tuples don't sit well in Equatable fields).
    let side: CommentSide?
    let anchorLine: Int?
    /// Precomputed marker + syntax-highlighted content (see RenderedFileDiff).
    let text: AttributedString
    /// True while a drag-select spans this row — draws the selection overlay.
    let selected: Bool
    /// True when a content-search query matches this row's text — draws a search wash.
    var highlighted: Bool = false
    let onComment: (CommentSide, Int) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.generation == b.generation && a.index == b.index
            && a.selected == b.selected && a.highlighted == b.highlighted
    }

    var body: some View {
        HStack(spacing: 0) {
            gutter(oldLine)
            gutter(newLine)
            Text(text)
                .font(.system(size: 14, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 4)
                .textSelection(.enabled)
        }
        .background(bgColor)
        // Content-search wash — a warm amber tint under the drag-select overlay, so a
        // search hit reads distinctly from a selected range without recoloring the code.
        .overlay(highlighted ? Color.yellow.opacity(0.28) : Color.clear)
        // Selection overlay sits above the add/remove bg and below the syntax text,
        // so it reads as a distinct range highlight without recoloring the code.
        .overlay(selected ? Color.accentColor.opacity(0.22) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            if let side, let anchorLine { onComment(side, anchorLine) }
        }
        .help("Click to comment on this line, or click-drag to select a range")
    }

    private func gutter(_ n: Int?) -> some View {
        Text(n.map(String.init) ?? "")
            .font(.system(size: 13, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(width: 40, alignment: .trailing)
            .padding(.trailing, 4)
    }

    private var bgColor: Color {
        switch kind {
        case .insert: return Color.green.opacity(0.10)
        case .delete: return Color.red.opacity(0.10)
        case .context: return .clear
        }
    }
}

/// A staged inline comment row.
private struct CommentRow: View {
    let comment: DiffComment
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(commentRangeLabel(side: comment.side, line: comment.line, endLine: comment.endLine))
                .font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary)
            Text(comment.body)
                .font(.system(size: 11))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            Button { onDelete() } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("Delete comment")
                .clickCursor()
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.08))
    }
}

// MARK: - File tree (rows + resize handle)

/// Renders one tree node and (for a folder) its children recursively. A folder row
/// toggles its expansion; a file row selects itself so its diff shows on the right.
struct FileTreeRows: View {
    let node: FileTreeNode
    let depth: Int
    @Binding var selectedPath: String?
    @Binding var expanded: Set<String>

    var body: some View {
        if node.isDirectory {
            folderRow
            if expanded.contains(node.id), let kids = node.children {
                ForEach(kids) { child in
                    FileTreeRows(node: child, depth: depth + 1,
                                 selectedPath: $selectedPath, expanded: $expanded)
                }
            }
        } else if let file = node.file {
            fileRow(file)
        }
    }

    private var folderRow: some View {
        Button {
            if expanded.contains(node.id) { expanded.remove(node.id) } else { expanded.insert(node.id) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: expanded.contains(node.id) ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8)).foregroundStyle(.secondary).frame(width: 10)
                Image(systemName: "folder").font(.system(size: 10)).foregroundStyle(.secondary)
                Text(node.name)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
            }
            .padding(.leading, indent).padding(.trailing, 8).padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickCursor()
    }

    private func fileRow(_ file: DiffFile) -> some View {
        let selected = selectedPath == file.path
        return Button {
            selectedPath = file.path
        } label: {
            HStack(spacing: 5) {
                // Align the file glyph with folder names (account for the chevron slot).
                Text(statusGlyph(file.status))
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(statusColor(file.status))
                    .frame(width: 18)
                Text(node.name)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if file.additions > 0 {
                    Text("+\(file.additions)").font(.system(size: 9)).foregroundStyle(.green)
                }
                if file.deletions > 0 {
                    Text("−\(file.deletions)").font(.system(size: 9)).foregroundStyle(.red)
                }
            }
            .padding(.leading, indent).padding(.trailing, 8).padding(.vertical, 3)
            .background(selected ? Color.accentColor.opacity(0.18) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickCursor()
    }

    private var indent: CGFloat { 8 + CGFloat(depth) * 14 }

    private func statusGlyph(_ s: FileStatus) -> String {
        switch s {
        case .modified: return "M"
        case .added, .untracked: return "A"
        case .deleted: return "D"
        case .renamed: return "R"
        }
    }

    private func statusColor(_ s: FileStatus) -> Color {
        switch s {
        case .modified: return .orange
        case .added, .untracked: return .green
        case .deleted: return .red
        case .renamed: return .blue
        }
    }
}

// MARK: - Vim-like syntax palette

/// Maps the pure `SyntaxToken` kinds from JuancodeServices to a warm vim-style color
/// palette (reminiscent of vim's default + common dark colorschemes) and builds the
/// per-line `AttributedString` the diff rows render (juancode-idg). Colors live here
/// in the view layer; the tokenizer stays SwiftUI-free and unit-testable.
enum VimSyntaxPalette {
    // Diff marker tints (kept separate from the bg so semantics stay legible).
    static let diffAdd = Color(red: 0.45, green: 0.78, blue: 0.42)
    static let diffRemove = Color(red: 0.88, green: 0.42, blue: 0.40)

    // Word-level intraline change tints — a stronger wash over the row's add/remove
    // background so the exact changed span pops without recoloring the syntax text.
    static let intralineAdd = Color.green.opacity(0.32)
    static let intralineRemove = Color.red.opacity(0.32)

    // Warm vim palette.
    static let keyword = Color(red: 0.88, green: 0.55, blue: 0.30)   // Statement — warm orange/brown
    static let string = Color(red: 0.78, green: 0.30, blue: 0.34)    // String — vim red/magenta
    static let comment = Color(red: 0.45, green: 0.62, blue: 0.95)   // Comment — vim blue
    static let number = Color(red: 0.78, green: 0.40, blue: 0.78)    // Constant — magenta/purple
    static let type = Color(red: 0.36, green: 0.74, blue: 0.62)      // Type — vim green/teal
    static let plain = Color.primary

    static func color(for kind: SyntaxTokenKind) -> Color {
        switch kind {
        case .keyword: return keyword
        case .string: return string
        case .comment: return comment
        case .number: return number
        case .type: return type
        case .function: return Color(red: 0.48, green: 0.72, blue: 0.98)
        case .variable: return Color(red: 0.82, green: 0.86, blue: 0.93)
        case .parameter: return Color(red: 0.93, green: 0.72, blue: 0.48)
        case .property: return Color(red: 0.65, green: 0.81, blue: 0.87)
        case .plain: return plain
        }
    }

    /// Build a colored `AttributedString` for one line of code by overlaying the
    /// tokenizer's spans onto a plain base. Gaps between tokens render as `.plain`.
    static func attributed(_ text: String, path: String) -> AttributedString {
        attributed(text, tokens: highlightLine(text, path: path))
    }

    static func attributed(_ text: String, tokens: [SyntaxToken]) -> AttributedString {
        var out = AttributedString(text)
        out.foregroundColor = plain
        guard !text.isEmpty else { return out }
        let chars = out.characters
        for token in tokens {
            // Translate the String.Index range into the AttributedString character-view
            // index space by character offset (both share the same character sequence).
            let lower = text.distance(from: text.startIndex, to: token.range.lowerBound)
            let upper = text.distance(from: text.startIndex, to: token.range.upperBound)
            guard lower < upper,
                  let lo = chars.index(chars.startIndex, offsetBy: lower, limitedBy: chars.endIndex),
                  let hi = chars.index(chars.startIndex, offsetBy: upper, limitedBy: chars.endIndex)
            else { continue }
            out[lo..<hi].foregroundColor = color(for: token.kind)
        }
        return out
    }
}
