import JuancodeCore
import JuancodeDesktop
import SwiftUI

/// Project-qualified ticket sheet, also available to map/sidebar integration callers.
/// Uses daemon completion snapshots for outputs; opening a retained result never resumes a PTY.
struct WorkspaceTicketDetail: View {
    let key: WorkspaceTicketKey
    @State private var related: WorkspaceTicketKey?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private var current: WorkspaceTicketKey { related ?? key }
    private var links: WorkspaceTicketLinks {
        WorkspaceAssociations.links(for: current, book: model.chains, sessions: model.sessions, results: model.savedResults)
    }

    private var laneTicket: WorkspaceLaneTicket? {
        WorkspaceTicketLanes.tickets(project: current.project, issues: model.beads(current.project)?.issues ?? [],
                                    closed: model.beadsBoard.closed(current.project), book: model.chains,
                                    sessions: model.sessions, results: model.savedResults,
                                    handoffs: model.chainHandoffs.handoffs).first { $0.key == current }
    }
    private var breadcrumb: String {
        ([URL(fileURLWithPath: current.project).lastPathComponent]
         + (laneTicket?.ancestors.map(\.title) ?? []) + [current.ticket]).joined(separator: " / ")
    }

    var body: some View {
        let ticket = model.beadsBoard.detail(current.project, current.ticket)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(breadcrumb)
                    .font(.system(size: 12)).foregroundStyle(WorkspaceTheme.accent).textSelection(.enabled)
                    .lineLimit(2).help(current.project + " / " + breadcrumb)
                Spacer()
                WorkspaceIconButton(label: "Close ticket details", systemImage: "xmark") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let ticket {
                        HStack(alignment: .top) {
                            Text(ticket.title).font(.system(size: 20, weight: .semibold)).textSelection(.enabled)
                            Spacer()
                            Text(ticket.status.replacingOccurrences(of: "_", with: " "))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(ticket.status == "closed" ? WorkspaceTheme.ready : WorkspaceTheme.inProgress)
                        }
                        Text("P\(ticket.priority) · \(ticket.issueType)").font(.system(size: 11)).foregroundStyle(WorkspaceTheme.secondary)
                        section("Sessions") {
                            let live = model.sessions.filter { links.sessionIDs.contains($0.id) }
                            if live.isEmpty { Text("No retained live session").foregroundStyle(WorkspaceTheme.secondary) }
                            ForEach(live, id: \.id) { session in
                                WorkspaceButton(role: .quiet, action: {
                                    dismiss()
                                    if !model.openClosedResult(sessionId: session.id) { model.selectSidebarSession(session.id) }
                                }) { Label(session.title, systemImage: "terminal") }
                            }
                        }
                        if let questions = laneTicket?.questions, !questions.isEmpty {
                            section("Needs you") {
                                ForEach(Array(questions.enumerated()), id: \.offset) { _, question in
                                    Text(question).foregroundStyle(WorkspaceTheme.attention)
                                }
                            }
                        }
                        Divider()
                        section("Description") {
                            Text(ticket.description.isEmpty ? "No description provided." : ticket.description).textSelection(.enabled)
                        }
                        section("Output") {
                            let results = model.savedResults.filter { links.resultIDs.contains($0.id) }
                            if results.isEmpty { Text("No saved output linked to this ticket.").foregroundStyle(WorkspaceTheme.secondary) }
                            ForEach(results) { item in
                                WorkspaceButton(role: .secondary, action: { dismiss(); model.openSavedOutput(id: item.id) }) {
                                    HStack {
                                        Label(item.result?.session.title ?? "Saved output", systemImage: "doc.text")
                                        Spacer()
                                        Text("Open output ↗").foregroundStyle(WorkspaceTheme.accent)
                                    }
                                }
                            }
                        }
                        if !links.changeRefs.isEmpty {
                            section("Linked changes") {
                                ForEach(links.changeRefs.sorted(), id: \.self) { ref in
                                    Text(ref).textSelection(.enabled).foregroundStyle(WorkspaceTheme.accent)
                                }
                            }
                        }
                        if !(ticket.dependencies + ticket.dependents).isEmpty {
                            section("Related") {
                                ForEach(Array((ticket.dependencies + ticket.dependents).enumerated()), id: \.offset) { _, relation in
                                    WorkspaceButton(role: .quiet, action: {
                                        related = WorkspaceTicketKey(project: current.project, ticket: relation.id)
                                    }) { Text("\(relation.id) · \(relation.title) · \(relation.type)") }
                                }
                            }
                        }
                    } else if model.beadsBoard.isMissing(current.project, current.ticket) {
                        Text("Ticket unavailable in \(current.project). Refresh or open Beads to check the tracker.")
                        WorkspaceButton(action: { model.beadsBoard.loadDetail(current.project, current.ticket) }) { Text("Retry") }
                    } else {
                        WorkspaceProgress(value: nil, label: "Loading ticket details")
                    }
                }.font(.system(size: 13)).padding(18).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                if related != nil {
                    WorkspaceButton(role: .quiet, action: { related = nil }) { Text("Back to \(key.ticket)") }
                }
                Spacer()
                WorkspaceButton(action: {
                    dismiss()
                    model.openBeads(project: current.project)
                    model.beadsBoard.ticket = current.ticket
                }) { Text("Open in Beads ↗") }
            }.padding(16)
        }
        .frame(width: 560, height: 580)
        .foregroundStyle(WorkspaceTheme.text).tint(WorkspaceTheme.accent).background(WorkspaceTheme.panel)
        .task(id: current) { model.beadsBoard.loadDetail(current.project, current.ticket) }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold))
            content()
        }
    }
}
