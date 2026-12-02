import AppKit
import CryptoKit
import UniformTypeIdentifiers

/// .10 owns the authenticated import request and Today action. Selection alone sends no content.
@MainActor enum AssistantCallImport {
    struct Selection {
        let url: URL
        let bookmark: Data
        let documentId: String
    }

    static func select(modelProvider: String) throws -> Selection? {
        let consent = NSAlert()
        consent.messageText = "Import authorized call notes"
        consent.informativeText = "Choose one UTF-8 notes or transcript document (up to 12,000 bytes). Its text and metadata will be analyzed by \(modelProvider) to create automatic memories and plans. Minimal cited excerpts are kept locally; nonessential source cache expires after 30 days. Durable memories remain until corrected or forgotten. Disconnect can purge local evidence. This does not record audio or scan other files."
        consent.addButton(withTitle: "Choose Document")
        consent.addButton(withTitle: "Cancel")
        guard consent.runModal() == .alertFirstButtonReturn else { return nil }
        let panel = NSOpenPanel()
        panel.title = "Select authorized transcript or notes"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .json, UTType(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= 12_000 else { throw CocoaError(.fileReadTooLarge) }
        let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        // Path identity survives content edits. The service must preserve this ID on reimport.
        return Selection(url: url, bookmark: bookmark, documentId: SHA256.hash(data: Data(url.standardizedFileURL.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined())
    }

    /// Only a matching owner-selected bookmark may open a local evidence URL.
    /// macOS default editors have no common line/turn protocol: opens the exact document, not offset.
    static func resolveEvidence(_ evidence: URL, bookmark: Data) throws -> URL {
        guard evidence.isFileURL, evidence.host == nil || evidence.host == "" else { throw CocoaError(.fileReadNoPermission) }
        var stale = false
        let selected = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                               relativeTo: nil, bookmarkDataIsStale: &stale)
        var target = URLComponents(url: evidence, resolvingAgainstBaseURL: false)
        target?.fragment = nil
        guard !stale, let targetURL = target?.url,
              targetURL.standardizedFileURL == selected.standardizedFileURL else { throw CocoaError(.fileReadNoPermission) }
        return selected
    }

    static func openEvidence(_ evidence: URL, bookmark: Data) throws {
        let selected = try resolveEvidence(evidence, bookmark: bookmark)
        let scoped = selected.startAccessingSecurityScopedResource()
        defer { if scoped { selected.stopAccessingSecurityScopedResource() } }
        guard NSWorkspace.shared.open(selected) else { throw CocoaError(.fileReadUnknown) }
    }
}
