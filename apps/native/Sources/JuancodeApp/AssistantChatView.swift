import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MarkdownUI

/// Chat-composer helpers shared by the Assistant brief, the new-session popover, the
/// launcher and feedback: attachments, the drop overlay and the stop keystroke.
enum AssistantChatView {
    /// The reading column.
    static let columnWidth: CGFloat = 760

    /// Esc to the pty: the CLI's own interrupt, which keeps the conversation.
    static let stopKeystroke: [UInt8] = [0x1b]

    static func dropOverlay(_ label: String = "Drop to attach") -> some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.08)))
            .overlay {
                Label(label, systemImage: "paperclip")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            .padding(8)
            .allowsHitTesting(false)
    }

    /// `urls`' files appended to `existing`, each file once.
    static func adding(_ urls: [URL], to existing: [URL]) -> [URL] {
        var result = existing
        for url in urls where url.isFileURL && !result.contains(url) { result.append(url) }
        return result
    }

    /// File URLs on the pasteboard, else its image saved to a temporary PNG; empty for text.
    static func pastedFiles(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return urls }
        guard let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return [] }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("juancode-paste-\(UUID().uuidString.prefix(8)).png")
        do { try png.write(to: url) } catch { return [] }
        return [url]
    }
}

extension Theme {
    /// GitHub markdown at the chat's size (headings, lists, tables, fenced code), keeping
    /// the chat's inline look: pink inline code, orange bold, accent links.
    @MainActor
    static let assistantChat: Theme = Theme.gitHub
        .text { FontSize(13) }
        .code {
            FontFamilyVariant(.monospaced)
            FontSize(.em(0.9))
            ForegroundColor(.pink)
            BackgroundColor(Color.pink.opacity(0.1))
        }
        .strong { FontWeight(.semibold); ForegroundColor(.orange) }
        .link { ForegroundColor(.accentColor) }
}

/// Attached files as removable chips (a thumbnail for an image), shared by the
/// assistant composer and the new-session popover.
struct AttachmentChips: View {
    @Binding var urls: [URL]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(urls, id: \.self) { url in
                    HStack(spacing: 4) {
                        if let thumb = Self.thumbnail(url) {
                            Image(nsImage: thumb).resizable().scaledToFill()
                                .frame(width: 28, height: 28)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        } else {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                .resizable().frame(width: 16, height: 16)
                        }
                        Text(url.lastPathComponent).font(.caption).lineLimit(1)
                        Button { urls.removeAll { $0 == url } } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(url.lastPathComponent)")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.appDivider.opacity(0.5), in: Capsule())
                }
            }
        }
    }

    /// The image itself for an image file, else nil (the chip shows the file's icon).
    static func thumbnail(_ url: URL) -> NSImage? {
        guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return nil }
        // The composer re-renders per keystroke; don't reread the file each time.
        if let hit = thumbnails.object(forKey: url as NSURL) { return hit }
        guard let image = NSImage(contentsOf: url) else { return nil }
        thumbnails.setObject(image, forKey: url as NSURL)
        return image
    }
    private static let thumbnails = NSCache<NSURL, NSImage>()
}
