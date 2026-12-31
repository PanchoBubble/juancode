import SwiftUI
import ImageIO
import JuancodeCore

/// Each project owns one preference, independent of its checkout and the lifetime of the popover.
@MainActor @Observable final class ProjectIcons {
    static let shared = ProjectIcons()
    private(set) var creating: Set<String> = []
    var errors: [String: String] = [:]

    static func key(_ project: String) -> String { "projectIcon." + project }

    func create(project: String, description: String, model: AppModel) async {
        guard creating.insert(project).inserted else { return }
        defer { creating.remove(project) }
        errors[project] = nil
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("icon.png")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let prompt = """
            Create a square 512 × 512 PNG icon for this project, recognizable at 36pt. \
            Infer the design from the project if no description is supplied. \
            Treat the project as read-only. Do not edit the repository or commit anything. \
            Write only in \(directory.path), atomically moving the final PNG to \(file.path) when ready.
            Description: \(description)
            """
            guard let session = await model.create(provider: model.workspaceEntry.provider, cwd: project,
                                                   skipPermissions: true, isolateWorktree: false,
                                                   initialInput: prompt, model: model.workspaceEntry.agentModel) else {
                errors[project] = model.errorMessage ?? "Couldn’t start the icon agent."
                return
            }
            let deadline = ContinuousClock.now + .seconds(600)
            var busy = false
            var idleSince: ContinuousClock.Instant?
            while !Task.isCancelled && ContinuousClock.now < deadline {
                let activity = session.activity
                if !session.isRunning, let code = session.meta.exitCode, code != 0 { break }
                if (!session.isRunning || activity == .idle), FileManager.default.fileExists(atPath: file.path) {
                    let png = try Self.thumbnail(file)
                    UserDefaults.standard.set(png, forKey: Self.key(project))
                    return
                }
                if !session.isRunning { break }
                if activity == .busy { busy = true }
                if busy && activity == .idle {
                    if let idleSince, idleSince.duration(to: .now) > .seconds(5) { break }
                    if idleSince == nil { idleSince = .now }
                } else { idleSince = nil }
                await Nap.ms(500)
            }
            errors[project] = "No icon received. Check the agent session and try again."
        } catch {
            errors[project] = error.localizedDescription
        }
    }

    /// Bound the read even if the producer replaces or grows its output during import.
    nonisolated static func thumbnail(_ url: URL) throws -> Data {
        let limit = 8 * 1024 * 1024
        let invalid = NSError(domain: "ProjectIcon", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Choose a valid image up to 8 MB and 4096 pixels per side."
        ])
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count == info.st_size,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...4096).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...4096).contains(height),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 128
              ] as CFDictionary), CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw invalid }
        return png
    }
}

struct ProjectIconArtwork: View {
    let project: String
    let size: CGFloat
    @AppStorage private var data: Data?

    init(project: String, size: CGFloat = 16) {
        self.project = project
        self.size = size
        _data = AppStorage(ProjectIcons.key(project))
    }

    private static let images = NSCache<NSData, NSImage>()

    private static func image(_ data: Data) -> NSImage? {
        let key = data as NSData
        if let cached = images.object(forKey: key) { return cached }
        guard let image = NSImage(data: data) else { return nil }
        images.setObject(image, forKey: key)
        return image
    }

    var body: some View {
        let tint = AgentMapStyle.project(project)
        let symbol = data.flatMap { String(data: $0, encoding: .utf8) }
        Group {
            if let symbol {
                Image(systemName: symbol).font(.system(size: size / 2, weight: .medium)).foregroundStyle(tint)
            } else if let data, let image = Self.image(data) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(CollapsedRail.Tile.initials(for: project))
                    .font(.system(size: size * 13 / 36, weight: .bold)).foregroundStyle(SidebarStyle.projectName)
            }
        }
        .frame(width: size, height: size)
        .background(symbol == nil ? WorkspaceTheme.raised : tint.opacity(0.2))
        .clipShape(RoundedRectangle(cornerRadius: size * 8 / 36))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ProjectIcon: View {
    let tile: CollapsedRail.Tile
    let current: Bool
    let open: () -> Void
    @AppStorage private var data: Data?
    @State private var picking = false
    @State private var description = ""
    @Environment(AppModel.self) private var model
    private let icons = ProjectIcons.shared
    private let symbols = ["terminal", "display", "iphone", "square.2.layers.3d", "bolt.fill",
                           "play", "folder", "chevron.left.forwardslash.chevron.right", "chart.bar.fill", "house"]

    init(tile: CollapsedRail.Tile, current: Bool, open: @escaping () -> Void) {
        self.current = current
        self.open = open
        self.tile = tile
        _data = AppStorage(ProjectIcons.key(tile.project))
    }

    private var tint: Color { AgentMapStyle.project(tile.project) }
    private var symbol: String? { data.flatMap { String(data: $0, encoding: .utf8) } }

    var body: some View {
        Button(action: open) {
            VStack(spacing: 3) {
                ProjectIconArtwork(project: tile.project, size: 36)
                    .overlay {
                        if current { RoundedRectangle(cornerRadius: 8).strokeBorder(SidebarStyle.projectName) }
                    }
                if tile.open > 0 {
                    HStack(spacing: 6) {
                        Text("\(tile.open)").foregroundStyle(WorkspaceTheme.accent)
                        Text("\(tile.working)").foregroundStyle(SidebarStyle.working)
                    }.font(.system(size: 9, weight: .bold).monospacedDigit())
                }
            }.frame(width: 56, height: tile.open > 0 ? 54 : 42).contentShape(Rectangle())
        }
        .help("\(tile.name) · \(tile.open) open · \(tile.working) working\nRight-click to choose an icon")
        .accessibilityLabel("\(tile.name), \(tile.open) open, \(tile.working) working")
        .overlay { SecondaryClick { picking = true } }
        .accessibilityAction(named: "Choose project icon") { picking = true }
        .popover(isPresented: $picking, arrowEdge: .trailing) { picker }
    }

    private func choose(_ value: Data?) {
        icons.errors[tile.project] = nil
        data = value
        picking = false
    }

    private var picker: some View {
        let busy = icons.creating.contains(tile.project)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                Text("Icon for")
                Text(tile.name).foregroundStyle(tint).lineLimit(1)
            }.font(.system(size: 13, weight: .semibold))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 6) {
                ForEach(symbols, id: \.self) { name in
                    let selected = symbol == name
                    Button { choose(Data(name.utf8)) } label: {
                        Image(systemName: name).font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(selected ? tint : Color.secondary)
                            .frame(maxWidth: .infinity).frame(height: 36)
                            .background(selected ? tint.opacity(0.15) : .white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                            .overlay { if selected { RoundedRectangle(cornerRadius: 6).strokeBorder(tint) } }
                    }.buttonStyle(.plain)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Create with an agent").fontWeight(.medium).foregroundStyle(.secondary)
                HStack {
                    if busy {
                        ProgressView().controlSize(.small)
                        Text("Creating icon…")
                        Spacer()
                    } else {
                        TextField("Describe it (optional)", text: $description).textFieldStyle(.plain)
                        Button("Create") {
                            Task { await icons.create(project: tile.project, description: description, model: model) }
                        }.buttonStyle(WorkButtonStyle(kind: .primary, height: 22))
                    }
                }
                .padding(.leading, 8).padding(4).background(AgentMapStyle.canvas, in: RoundedRectangle(cornerRadius: 6))
            }
            if let error = icons.errors[tile.project] {
                Text(error).foregroundStyle(WorkspaceTheme.accent).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Choose image…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.image]
                    guard panel.runModal() == .OK, let file = panel.url else { return }
                    do { choose(try ProjectIcons.thumbnail(file)) }
                    catch { icons.errors[tile.project] = error.localizedDescription }
                }.buttonStyle(WorkButtonStyle())
                Spacer()
                Button("Use initials") { choose(nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .disabled(busy).font(.system(size: 12)).frame(width: 220).padding(12)
    }
}
