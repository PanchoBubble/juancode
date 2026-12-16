import Foundation
import SwiftUI
import JuancodeCore

@MainActor struct SidebarDispatchClient {
    var base: URL = NativeAssistantClient.ownerLocalURL
    var session: URLSession = .shared

    func statuses() async throws -> [WorkspaceDispatchStatus] {
        var url = URLComponents(url: base.appendingPathComponent("api/dispatches"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "scope", value: "workspace")]
        var request = URLRequest(url: url.url!)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.value(forHTTPHeaderField: "X-Juancode-Dispatch-Scope") == "workspace"
        else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([WorkspaceDispatchStatus].self, from: data)
    }
}

/// One window-owned refresh task; sidebar and map read the same snapshots even
/// when the sidebar column is hidden.
/// A failed refresh withdraws counts instead of presenting stale work as pending.
@MainActor @Observable final class SidebarDispatchQueue {
    static let shared = SidebarDispatchQueue()
    private(set) var statuses: [WorkspaceDispatchStatus] = []
    private(set) var unavailable = false
    var client = SidebarDispatchClient()
    private var refreshGeneration = 0
    private struct Input: Equatable {
        var statuses: [WorkspaceDispatchStatus]
        var book: ChainBook
        var sessions: [SessionMeta]
    }
    @ObservationIgnored private var input: Input?
    @ObservationIgnored private var cachedRows: [WorkspaceQueuedTicket] = []

    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        do {
            let fresh = try await client.statuses()
            guard generation == refreshGeneration, !Task.isCancelled else { return }
            if statuses != fresh { statuses = fresh }
            unavailable = false
        } catch {
            guard generation == refreshGeneration, !Task.isCancelled else { return }
            statuses = []
            unavailable = true
        }
    }

    func watch() async {
        while !Task.isCancelled {
            await refresh()
            await Nap.duration(.seconds(3))
        }
    }

    func rows(book: ChainBook, sessions: [SessionMeta]) -> [WorkspaceQueuedTicket] {
        let next = Input(statuses: statuses, book: book, sessions: sessions)
        if next != input {
            cachedRows = WorkspaceDispatchQueue.rows(next.statuses, book: next.book, sessions: next.sessions)
            input = next
        }
        return cachedRows
    }

    func rows(chain: String, model: AppModel) -> [WorkspaceQueuedTicket] {
        rows(book: model.chains, sessions: model.sessions).filter { $0.chain == chain }
    }
}

/// A compact queue summary opens actual dispatch rows. Capture their IDs when
/// opening so a queued → assigned transition stays visible in the drilldown.
struct SidebarQueuedTickets: View {
    @Environment(AppModel.self) private var model
    let chain: String
    @State private var opened = false
    @State private var inspected: [WorkspaceQueuedTicket] = []
    @State private var ticket: WorkspaceTicketKey?
    private var queue: SidebarDispatchQueue { .shared }
    private var pending: [WorkspaceQueuedTicket] {
        queue.rows(chain: chain, model: model).filter { $0.state == .queued }
    }

    var body: some View {
        if !pending.isEmpty || opened {
            Button {
                inspected = pending
                opened = true
            } label: {
                Text("\(pending.count) queued ›")
                    .font(.system(size: 10))
                    .foregroundStyle(WorkspaceTheme.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 28).padding(.vertical, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show queued tickets in chain \(chain)")
            .help("Pending tickets from durable dispatch receipts")
            .popover(isPresented: $opened) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Queued tickets").font(.headline)
                    if queue.unavailable { Text("Queue unavailable. Retry when connected.").foregroundStyle(.secondary) }
                    let current = Dictionary(uniqueKeysWithValues: queue.rows(chain: chain, model: model).map { ($0.id, $0) })
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(inspected) { original in
                                let row = current[original.id]
                                VStack(alignment: .leading, spacing: 5) {
                                    Button(original.key.ticket) { ticket = original.key }
                                    Text(original.key.project).font(.caption).foregroundStyle(.secondary)
                                    if let row, !queue.unavailable {
                                        switch row.state {
                                        case .queued: Text("Waiting to start").foregroundStyle(.secondary)
                                        case .assigned(let id):
                                            Button("Open assigned session ↗") { opened = false; model.selectSidebarSession(id); model.focusTerminal() }
                                                .disabled(!model.sessions.contains { $0.id == id })
                                        case .failed(let error): Text(error).foregroundStyle(.red)
                                        case .started: Text("Started · session not available yet").foregroundStyle(.secondary)
                                        }
                                    } else { Text("Dispatch receipt unavailable").foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }.frame(maxHeight: 300)
                    Button("Refresh") { Task { await queue.refresh() } }
                }.padding(14).frame(width: 340)
                .sheet(isPresented: Binding(get: { ticket != nil }, set: { if !$0 { ticket = nil } })) {
                    if let ticket { WorkspaceTicketDetail(key: ticket) }
                }
            }
        }
    }
}
