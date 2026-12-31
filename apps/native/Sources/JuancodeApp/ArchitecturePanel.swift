import JuancodeCore
import SwiftUI

/// The Architecture tab (juancode-mwep.2, .4): the Designs list of `architecture/<topic>/model.c4`
/// topics and their views, the picked view drawn by `apps/architecture-canvas` in a web view, and
/// the Designs chat with the topic's session. The page saves moved boxes and follows the files.
struct ArchitecturePanel: View {
    let tabs: AgentMapPanelTabs
    let close: () -> Void
    @Environment(AppModel.self) private var model
    @State private var threads = DesignThreads()

    var body: some View {
        let store = model.designs
        let shown = store.architectureShown(project: model.agentMapProject.map(mainCheckoutFolder))
        VStack(spacing: 0) {
            tabs
            GeometryReader { outer in
                let chatWidth: CGFloat = 320
                let minimum = DesignList.width + chatWidth + 320
                ScrollView(outer.size.width < minimum ? .horizontal : []) {
                    HStack(spacing: 0) {
                        DesignList(mapSessions: nil, allProjects: .constant(nil), architecture: true, hide: close)
                            .frame(width: DesignList.width)
                        if let shown {
                            ArchitectureDiagram(shown: shown).id(shown.path)
                            DesignChatPanel(shown: shown, selected: .constant(nil), mapStyle: true,
                                            showingComments: .constant(false), threads: threads)
                                .id(shown.path)
                                .frame(width: chatWidth)
                                .overlay(alignment: .leading) { Divider() }
                        } else {
                            ArchitectureNote(store.error.map { "Architecture unavailable: \($0)" }
                                             ?? (store.loaded ? "No architecture diagram to show." : "Loading…"))
                        }
                    }
                    .frame(width: max(minimum, outer.size.width), height: outer.size.height)
                }
            }
        }.background(WorkspaceTheme.panel)
    }
}

/// Whether the sidecar has the diagram page (`GET /api/architecture`).
struct ArchitectureListing: Decodable, Equatable {
    struct Page: Decodable, Equatable { var available: Bool; var reason: String? }
    var page: Page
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

private struct ArchitectureDiagram: View {
    let shown: ShownDesignFrame
    @Environment(AppModel.self) private var model
    private let base = NativeAssistantClient.ownerLocalURL
    @State private var unavailable: String?
    @State private var problem: String?

    var body: some View {
        let store = model.designs
        Group {
            if let unavailable {
                ArchitectureNote(unavailable)
            } else {
                ArchitectureWebView(base: base, doc: shown.path, view: shown.frame.id,
                                    onView: { store.architectureViews[shown.path] = $0 }) { problem = $0 }
                    .overlay { if let problem { ArchitectureNote(problem).background(WorkspaceTheme.panel) } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Opening it remembers the pick; a change while it is on screen is seen.
        .task(id: store.version(shown.path)) { store.openArchitecture(shown.path) }
        .task { await checkPage() }
    }

    /// Says why the page cannot be served (it did not build). A sidecar that is away is left to the
    /// web view, which retries.
    private func checkPage() async {
        let url = ArchitectureListing.url(base, project: shown.project)
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let page = try? JSONDecoder().decode(ArchitectureListing.self, from: data).page else { return }
        unavailable = page.available ? nil : page.reason ?? "The diagram page is unavailable."
    }
}

private struct ArchitectureWebView: NSViewRepresentable {
    let base: URL
    let doc: String
    let view: String
    let onView: (String) -> Void
    let onProblem: (String?) -> Void

    @MainActor final class Coordinator { var host: DesignCanvasHost?; var view = "" }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> DesignCanvasWebView {
        let host = DesignCanvasHost(page: .architecture(base: base), doc: doc, frame: view)
        context.coordinator.host = host
        context.coordinator.view = view
        return host.web
    }

    func updateNSView(_ web: DesignCanvasWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.host?.onProblem = onProblem
        coordinator.host?.onEvent = { [weak coordinator] event in
            guard case .view(let opened) = event else { return }
            coordinator?.view = opened
            onView(opened)
        }
        if coordinator.view != view {
            coordinator.view = view
            coordinator.host?.show(frame: view, component: nil)
        }
    }

    static func dismantleNSView(_ web: DesignCanvasWebView, coordinator: Coordinator) {
        coordinator.host?.close()
        coordinator.host = nil
    }
}
