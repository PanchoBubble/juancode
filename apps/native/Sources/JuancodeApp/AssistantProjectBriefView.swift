import SwiftUI

struct AssistantProjectBriefView: View {
    @Bindable var assistant: AssistantModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if assistant.fixtureMode {
                Text("Projects are hidden while sample data is on.").font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    Picker("Project", selection: Binding(get: { assistant.selectedProject }, set: { assistant.selectProject($0) })) {
                        Text("Choose a project…").tag(String?.none)
                        ForEach(assistant.projects) { project in
                            Text(project.name).tag(Optional(project.path)).help(project.path)
                        }
                    }
                    .labelsHidden()
                    .help(assistant.selectedProject ?? "")
                    Button { Task { await assistant.loadProjects() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("Reload the project list").accessibilityLabel("Reload the project list")
                        .disabled(assistant.projectsLoading).clickCursor()
                    Button(assistant.projectBrief == nil ? "Show tickets" : "Refresh") {
                        Task { await assistant.requestProjectBrief() }
                    }.disabled(assistant.selectedProject == nil || assistant.briefLoading)
                    if assistant.projectsLoading || assistant.briefLoading { ProgressView().controlSize(.small) }
                }
                if let error = assistant.projectsError { Text(error).foregroundStyle(.red) }
                else if !assistant.projectsLoading && assistant.projects.isEmpty { Text("No projects yet.").foregroundStyle(.secondary) }
                if let error = assistant.briefError { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                if assistant.briefIsStale { Text("This list is out of date. Refresh to open tickets.").foregroundStyle(.orange) }
                if let read = assistant.projectBrief {
                    board(read).disabled(assistant.briefIsStale).opacity(assistant.briefIsStale ? 0.6 : 1)
                } else if assistant.briefLoading {
                    Text("Loading tickets…").foregroundStyle(.secondary)
                }
            }
        }
        .font(.system(size: 13))
        .task { if assistant.projects.isEmpty { await assistant.loadProjects() } }
        .sheet(isPresented: Binding(get: { assistant.selectedTicket != nil }, set: { if !$0 { assistant.closeProjectTicket() } })) {
            detail
        }
    }

    @ViewBuilder private func board(_ read: AssistantProjectRead<AssistantProjectBoard>) -> some View {
        if case let .board(empty, issues, completed, coverage) = read.result {
            updated(read.fetchedAt)
            coverageNote(coverage)
            if empty { Text("Nothing open or recently finished in this project.").foregroundStyle(.secondary) }
            ticketSection("Ready", issues.filter { $0.ready == true })
            ticketSection("Blocked", issues.filter { $0.blocked == true })
            ticketSection("Other", issues.filter { $0.ready != true && $0.blocked != true })
            ticketSection("Recently completed", completed)
        }
    }

    @ViewBuilder private func ticketSection(_ title: String, _ tickets: [AssistantTicket]) -> some View {
        if !tickets.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 13, weight: .semibold)).padding(.bottom, 4)
                ForEach(Array(tickets.enumerated()), id: \.element.id) { index, ticket in
                    if index > 0 { Rectangle().fill(Color.appHairline(0.08)).frame(height: 1) }
                    VStack(alignment: .leading, spacing: 2) {
                        Button { Task { await assistant.openProjectTicket(ticket.id) } } label: {
                            Text(ticket.title).multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain).clickCursor()
                        .accessibilityLabel("Open ticket \(ticket.id): \(ticket.title)")
                        HStack(spacing: 10) {
                            Text(ticket.id)
                            Text("P\(ticket.priority)")
                            Text(ticket.status)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        edges(ticket)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private func edges(_ ticket: AssistantTicket) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(ticket.blockingEdges ?? [], id: \.self) { edge in
                // A target outside the returned board is shown, never looked up.
                if edge.status != "unknown", isVisible(edge.id) {
                    Button("Blocked by \(edge.id)") { Task { await assistant.openProjectTicket(edge.id) } }
                        .buttonStyle(.link).font(.caption).help(edge.status)
                } else { Text("Blocked by \(edge.id)").font(.caption).foregroundStyle(.secondary).help(edge.status) }
            }
        }
    }

    private func isVisible(_ id: String) -> Bool {
        guard let read = assistant.projectBrief, case let .board(_, issues, completed, _) = read.result else { return false }
        return (issues + completed).contains { $0.id == id }
    }

    private func updated(_ fetchedAt: String) -> some View {
        Text(AssistantModel.date(fetchedAt).map { "Updated \(relativeTime(Int($0.timeIntervalSince1970 * 1000)))" } ?? "Updated")
            .font(.caption).foregroundStyle(.secondary).help(fetchedAt)
    }

    /// One caption only when the reader left tickets out; the counts and limits go in its tooltip.
    @ViewBuilder private func coverageNote(_ coverage: AssistantProjectCoverage) -> some View {
        if coverage.partial {
            Text("Showing part of this project. Some tickets were left out.")
                .font(.caption).foregroundStyle(.secondary)
                .help("Open: \(coverage.issues.rawValue) (up to \(coverage.limits.issues)); ready: \(coverage.ready.rawValue) (up to \(coverage.limits.ready)); recently completed: \(coverage.recentCompleted.rawValue) (up to \(coverage.limits.recentCompleted)).\n\(coverage.scope)")
        }
    }

    private static func when(_ iso: String) -> String {
        AssistantModel.date(iso).map { $0.formatted(date: .abbreviated, time: .shortened) } ?? iso
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(detailTitle).font(.title3.weight(.semibold)).textSelection(.enabled)
                Spacer()
                Button("Close") { assistant.closeProjectTicket() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if assistant.detailLoading { ProgressView("Loading…") }
                    if let error = assistant.detailError { Text(error).foregroundStyle(.red) }
                    if let read = assistant.projectDetail {
                        updated(read.fetchedAt)
                        switch read.result {
                        case let .ticket(ticket, coverage):
                            HStack(spacing: 10) {
                                Text(ticket.id)
                                Text("P\(ticket.priority)")
                                Text(ticket.status)
                                if let type = ticket.issueType { Text(type) }
                                if ticket.ready == true { Text("Ready") } else if ticket.blocked == true { Text("Blocked") }
                            }.font(.caption).foregroundStyle(.secondary)
                            edges(ticket)
                            ForEach([("Description", ticket.description), ("Design", ticket.design),
                                     ("Acceptance criteria", ticket.acceptanceCriteria), ("Notes", ticket.notes),
                                     ("Updated", ticket.updatedAt.map(Self.when)), ("Closed", ticket.closedAt.map(Self.when)),
                                     ("Close reason", ticket.closeReason)], id: \.0) { title, text in
                                if let text, !text.isEmpty {
                                    Text(title).font(.headline)
                                    Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            coverageNote(coverage)
                        case .notFound: Text("This ticket is no longer in the list. Close and refresh.")
                        case let .unavailable(reason): Text(reason).foregroundStyle(.red)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(24).frame(width: 640, height: 600)
    }

    private var detailTitle: String {
        if case let .ticket(ticket, _)? = assistant.projectDetail?.result { return ticket.title }
        return assistant.selectedTicket ?? ""
    }
}
