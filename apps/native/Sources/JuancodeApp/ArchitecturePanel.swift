import JuancodeCore
import SwiftUI

/// The Architecture tab (juancode-mwep.2): the picked project's `architecture/<topic>/model.c4`,
/// drawn by `apps/architecture-canvas` in a web view. View only; reopening re-reads the files.
struct ArchitecturePanel: View {
    let tabs: AgentMapPanelTabs
    @Environment(AppModel.self) private var model

    var body: some View {
        let project = model.agentMapProject.map(mainCheckoutFolder)
        VStack(spacing: 0) {
            tabs
            if let project {
                ArchitectureDocs(project: project).id(project)
            } else {
                ArchitectureNote("Pick a project to see its architecture.")
            }
        }.background(WorkspaceTheme.panel)
    }
}

/// What the sidecar lists for a project (`GET /api/architecture`).
struct ArchitectureListing: Decodable, Equatable {
    struct Doc: Decodable, Equatable { var name: String; var path: String }
    struct Page: Decodable, Equatable { var available: Bool; var reason: String? }
    var page: Page
    var docs: [Doc]

    static func url(_ base: URL, project: String) -> URL {
        var c = URLComponents(url: base.appendingPathComponent("api/architecture"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "project", value: project)]
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }
}

private struct ArchitectureNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).foregroundStyle(WorkspaceTheme.secondary).multilineTextAlignment(.center)
            .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ArchitectureDocs: View {
    let project: String
    private let base = NativeAssistantClient.ownerLocalURL
    @State private var listing: ArchitectureListing?
    @State private var failure: String?
    @State private var picked = ""
    @State private var problem: String?

    var body: some View {
        Group {
            if let listing {
                if listing.docs.isEmpty {
                    ArchitectureNote("This project has no architecture diagrams yet.")
                } else if !listing.page.available {
                    ArchitectureNote(listing.page.reason ?? "The diagram page is unavailable.")
                } else {
                    diagram(listing.docs)
                }
            } else {
                ArchitectureNote(failure.map { "Architecture unavailable: \($0)" } ?? "Loading…")
            }
        }
        .task { await load() }
    }

    private func diagram(_ docs: [ArchitectureListing.Doc]) -> some View {
        let doc = docs.first { $0.path == picked } ?? docs[0]
        return VStack(spacing: 0) {
            if docs.count > 1 {
                Picker("Diagram", selection: Binding(get: { doc.path }, set: { picked = $0; problem = nil })) {
                    ForEach(docs, id: \.path) { Text($0.name).tag($0.path) }
                }.fixedSize().padding(6)
            }
            ArchitectureWebView(base: base, doc: doc.path) { problem = $0 }
                .id(doc.path)
                .overlay { if let problem { ArchitectureNote(problem).background(WorkspaceTheme.panel) } }
        }
    }

    /// Retries while the sidecar is away, as after a restart.
    private func load() async {
        while !Task.isCancelled {
            do {
                let url = ArchitectureListing.url(base, project: project)
                let (data, response) = try await URLSession.shared.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw URLError(.badServerResponse)
                }
                listing = try JSONDecoder().decode(ArchitectureListing.self, from: data)
                return
            } catch {
                if Task.isCancelled { return }
                failure = error.localizedDescription
            }
            await Nap.duration(.seconds(3))
        }
    }
}

private struct ArchitectureWebView: NSViewRepresentable {
    let base: URL
    let doc: String
    let onProblem: (String?) -> Void

    @MainActor final class Coordinator { var host: DesignCanvasHost? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> DesignCanvasWebView {
        let host = DesignCanvasHost(page: .architecture(base: base), doc: doc, frame: "")
        context.coordinator.host = host
        return host.web
    }

    func updateNSView(_ web: DesignCanvasWebView, context: Context) {
        context.coordinator.host?.onProblem = onProblem
    }

    static func dismantleNSView(_ web: DesignCanvasWebView, coordinator: Coordinator) {
        coordinator.host?.close()
        coordinator.host = nil
    }
}
