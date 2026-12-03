import SwiftUI

/// Wire shape of a tracked PR on `trackedPrs` frames (`TrackedPrWire` on the Mac side).
struct TrackedPrInfo: Decodable, Identifiable, Equatable {
    var id: String
    var number: Int
    var title: String
    var url: String
    var sessionId: String
    var state: String   // watching | fixing | needs_decision
    var checks: String  // passing | failing | pending | none
}

struct PrListView: View {
    let core: RemoteCore
    let open: (String) -> Void

    var body: some View {
        if core.trackedPrs.isEmpty {
            ContentUnavailableView("No tracked PRs", systemImage: "arrow.triangle.pull")
        } else {
            List(core.trackedPrs) { pr in
                VStack(alignment: .leading, spacing: 4) {
                    Text("#\(pr.number) \(pr.title)").lineLimit(2)
                    HStack {
                        Label(pr.state.replacingOccurrences(of: "_", with: " "), systemImage: "eye")
                        Label(pr.checks, systemImage: pr.checks == "failing" ? "xmark.circle" : "checkmark.circle")
                            .foregroundStyle(pr.checks == "failing" ? .red : pr.checks == "passing" ? .green : .secondary)
                        Spacer()
                        if core.sessions.contains(where: { $0.id == pr.sessionId }) {
                            Button("Session") { open(pr.sessionId) }.buttonStyle(.bordered)
                        }
                        if let url = URL(string: pr.url) { Link("Open", destination: url) }
                    }.font(.caption)
                }
            }
        }
    }
}
