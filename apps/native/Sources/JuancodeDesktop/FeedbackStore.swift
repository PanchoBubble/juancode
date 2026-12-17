import Foundation
import JuancodeCore

/// One piece of juancode feedback filed from the bottom-right feedback panel
/// (`juancode-w5cn`). Lives on disk in `<Config.dataDir>/feedback.json` until
/// dispatched to an orchestrator (`/o`) session or deleted by the user.
public struct FeedbackItem: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var text: String
    /// Absolute paths to attached screenshots or files. Pasted clipboard images
    /// are written into `FeedbackStore.attachmentsDir` so they outlive `/tmp`.
    public var attachments: [String]
    public var createdAt: Date
    public var dispatchedAt: Date?
    public var dispatchedSessionId: String?

    public var isPending: Bool { dispatchedAt == nil }

    public init(id: String = UUID().uuidString.lowercased(),
                text: String,
                attachments: [String] = [],
                createdAt: Date = Date(),
                dispatchedAt: Date? = nil,
                dispatchedSessionId: String? = nil) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.createdAt = createdAt
        self.dispatchedAt = dispatchedAt
        self.dispatchedSessionId = dispatchedSessionId
    }
}

/// JSON-backed store for queued and recently dispatched juancode feedback.
public struct FeedbackStore: Sendable {
    public let fileURL: URL
    public let attachmentsDir: URL

    public init(dataDir: String = Config.dataDir) {
        let base = URL(fileURLWithPath: dataDir, isDirectory: true)
        self.fileURL = base.appendingPathComponent("feedback.json")
        self.attachmentsDir = base.appendingPathComponent("feedback-attachments", isDirectory: true)
    }

    public init(fileURL: URL, attachmentsDir: URL) {
        self.fileURL = fileURL
        self.attachmentsDir = attachmentsDir
    }

    /// Reads all stored feedback items. Missing file returns empty; corrupt JSON
    /// throws so callers do not silently overwrite existing feedback on the next save.
    public func load() throws -> [FeedbackItem] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        return try Self.decoder.decode([FeedbackItem].self, from: data)
    }

    public func save(_ items: [FeedbackItem]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(items)
        try data.write(to: fileURL, options: .atomic)
    }

    /// Persists a pasted clipboard image as a PNG under `attachmentsDir`.
    public func savePastedImage(_ pngData: Data) throws -> URL {
        try FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
        let name = "feedback-\(UUID().uuidString.prefix(8).lowercased()).png"
        let url = attachmentsDir.appendingPathComponent(name)
        try pngData.write(to: url, options: .atomic)
        return url
    }

    /// Deletes managed attachment files created by `savePastedImage` when an item
    /// is removed; never touches user-owned files outside `attachmentsDir`.
    public func removeManagedAttachments(for item: FeedbackItem) {
        let root = attachmentsDir.standardizedFileURL.path + "/"
        let fm = FileManager.default
        for path in item.attachments {
            let std = URL(fileURLWithPath: path).standardizedFileURL.path
            if std.hasPrefix(root) { try? fm.removeItem(atPath: std) }
        }
    }

    /// Marks only the given batch of item ids as dispatched, leaving any newer
    /// pending items queued for the next Fix run.
    public static func markDispatched(_ ids: Set<String>, sessionId: String?,
                                      at date: Date = Date(), in items: inout [FeedbackItem]) {
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].dispatchedAt = date
            items[idx].dispatchedSessionId = sessionId
        }
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

/// Pure helpers for targeting the juancode repo and building the `/o` orchestrator
/// dispatch payload for queued feedback items.
public enum FeedbackDispatch {
    private static let marker = "apps/native/Package.swift"

    /// Resolves the local juancode checkout to dispatch the orchestrator into.
    /// Precedence: explicit user override → `JUANCODE_REPO_ROOT` → build stamp
    /// source root → any open project containing `apps/native/Package.swift` → cwd.
    public static func resolveProjectPath(
        override: String? = nil,
        envRoot: String? = ProcessInfo.processInfo.environment["JUANCODE_REPO_ROOT"],
        stampRoot: String? = nil,
        knownRoots: [String] = [],
        cwd: String = FileManager.default.currentDirectoryPath,
        isDirectory: (String) -> Bool = {
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0, isDirectory: &dir) && dir.boolValue
        },
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        for raw in [override, envRoot, stampRoot] {
            let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, isDirectory(trimmed) { return trimmed }
        }
        for root in knownRoots + [cwd] {
            let trimmed = root.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let probe = (trimmed as NSString).appendingPathComponent(marker)
            if fileExists(probe) { return trimmed }
        }
        return nil
    }

    /// Builds the orchestrator (`/o`) prompt covering `items` in chronological order.
    public static func prompt(for items: [FeedbackItem]) -> String {
        let ordered = items.sorted { $0.createdAt < $1.createdAt }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime]

        var lines: [String] = [
            "Use the /o (orchestrator) skill to triage and work through this juancode feedback batch.",
            "For each item: dedupe against open bd tickets, file clear small tickets (or an epic + planner for unclear or larger items), and dispatch implementers to fix them in juancode.",
            "If an item includes screenshot or file attachment paths, inspect them and describe what they show in the tickets since child agents cannot see pasted images without paths/descriptions.",
            "",
            "Feedback items (\(ordered.count)):",
        ]
        for (idx, item) in ordered.enumerated() {
            let stamp = iso.string(from: item.createdAt)
            let body = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append("")
            lines.append("\(idx + 1). [\(stamp)] \(body.isEmpty ? "(attachment only)" : body)")
            if !item.attachments.isEmpty {
                let paths = item.attachments.joined(separator: ", ")
                lines.append("   Attachments: \(paths)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Request body for the Oracle sidecar's `POST /api/dispatch` endpoint.
    public static func requestBody(project: String, provider: ProviderId,
                                   items: [FeedbackItem], idempotencyKey: String) -> [String: Any] {
        [
            "project": project,
            "prompt": prompt(for: items),
            "provider": provider.rawValue,
            "role": "orchestrator",
            "idempotencyKey": idempotencyKey,
        ]
    }
}
