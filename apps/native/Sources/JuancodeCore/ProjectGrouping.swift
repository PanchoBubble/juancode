import Foundation

/// The repo a working directory belongs to, for grouping sessions by project. A
/// juancode worktree lives in a sibling `<repo>-worktrees/<name>` dir (see
/// `createWorktree`); map it back to `<repo>` so its sessions nest under the
/// project instead of floating as their own hash-named folder. Any other path is
/// its own project.
///
/// This is the naming-convention heuristic shared by the sidebar grouping and the
/// store's per-project retention cap. The app refines it at runtime with git's
/// authoritative worktree→repo map where available; the store, which has no git
/// context, uses this directly.
public func projectCwd(for cwd: String) -> String {
    let url = URL(fileURLWithPath: cwd)
    let parent = url.deletingLastPathComponent()
    let parentName = parent.lastPathComponent
    guard parentName.hasSuffix("-worktrees") else { return cwd }
    let repoBase = String(parentName.dropLast("-worktrees".count))
    guard !repoBase.isEmpty else { return cwd }
    return parent.deletingLastPathComponent().appendingPathComponent(repoBase).path
}

/// Which persisted sessions to archive at launch so each project keeps at most
/// `keep` of them. Newest by `updatedAt` stay; archived and `protected` sessions
/// (live, pinned, about to be revived) are neither archived nor counted.
public func launchArchiveOverflow(
    _ metas: [SessionMeta],
    keep: Int,
    projectKey: (String) -> String,
    protected: Set<String>
) -> [String] {
    guard keep > 0 else { return [] }
    var seen: [String: Int] = [:]
    var overflow: [String] = []
    let candidates = metas
        .filter { !$0.archived && !protected.contains($0.id) }
        .sorted { $0.updatedAt > $1.updatedAt }
    for meta in candidates {
        let key = projectKey(meta.cwd)
        let count = (seen[key] ?? 0) + 1
        seen[key] = count
        if count > keep { overflow.append(meta.id) }
    }
    return overflow
}

/// Shared by Oracles and Projects: newest creation first, independent of provider,
/// activity, pinning, or last update. IDs break ties for simultaneous spawns.
public func sessionCreationPrecedes(_ a: SessionMeta, _ b: SessionMeta) -> Bool {
    if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
    return a.id < b.id
}

/// Pins lead the list; each band keeps the same stable creation order.
public func sessionPinnedPrecedes(_ a: SessionMeta, _ b: SessionMeta, pinned: Set<String>) -> Bool {
    let aPinned = pinned.contains(a.id)
    let bPinned = pinned.contains(b.id)
    if aPinned != bPinned { return aPinned }
    return sessionCreationPrecedes(a, b)
}

/// Assistant chats: pins lead, then the order the user dragged them into. A chat not
/// in `order` yet (started since the last drag) sits above the dragged ones, newest first.
public func chatManualPrecedes(_ a: SessionMeta, _ b: SessionMeta, pinned: Set<String>, order: [String]) -> Bool {
    let aPinned = pinned.contains(a.id)
    let bPinned = pinned.contains(b.id)
    if aPinned != bPinned { return aPinned }
    switch (order.firstIndex(of: a.id), order.firstIndex(of: b.id)) {
    case let (i?, j?): return i < j
    case (nil, _?): return true
    case (_?, nil): return false
    case (nil, nil): return sessionCreationPrecedes(a, b)
    }
}

/// `ids` with `dragged` moved to `target`'s slot; unchanged if either is missing.
public func movedOrder(_ ids: [String], moving dragged: String, onto target: String) -> [String] {
    guard dragged != target, let from = ids.firstIndex(of: dragged) else { return ids }
    var out = ids
    out.remove(at: from)
    guard let to = out.firstIndex(of: target) else { return ids }
    out.insert(dragged, at: from <= to ? to + 1 : to)
    return out
}
