import SwiftUI

struct AssistantProjectBriefView: View {
    @Bindable var assistant: AssistantModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Project brief").font(.title2)
            Text("Choose one project, then request its Beads evidence. Selecting a project reads metadata only.")
                .font(.caption).foregroundStyle(.secondary)
            if assistant.fixtureMode {
                Text("Project reads are disabled in synthetic Assistant plan mode.")
            } else {
                Picker("Project", selection: Binding(get: { assistant.selectedProject }, set: { assistant.selectProject($0) })) {
                    Text("Select a project…").tag(String?.none)
                    ForEach(assistant.projects) { project in
                        Text("\(project.name) · \(project.path)").tag(Optional(project.path))
                    }
                }
                HStack {
                    Button("Reload projects") { Task { await assistant.loadProjects() } }.disabled(assistant.projectsLoading)
                    Button(assistant.projectBrief == nil ? "Request brief" : "Refresh brief") {
                        Task { await assistant.requestProjectBrief() }
                    }.disabled(assistant.selectedProject == nil || assistant.briefLoading)
                    if assistant.projectsLoading || assistant.briefLoading { ProgressView().controlSize(.small) }
                }
                if let error = assistant.projectsError { Text(error).foregroundStyle(.red) }
                else if !assistant.projectsLoading && assistant.projects.isEmpty { Text("No project metadata available.") }
                if let error = assistant.briefError { Text("Unavailable: \(error)").foregroundStyle(.red).textSelection(.enabled) }
                if assistant.briefIsStale { Text("Stale evidence · request a successful refresh before opening tickets.").foregroundStyle(.orange) }
                if let read = assistant.projectBrief {
                    board(read).disabled(assistant.briefIsStale).opacity(assistant.briefIsStale ? 0.6 : 1)
                } else if assistant.briefLoading {
                    Text("Loading selected project evidence…")
                } else if assistant.briefError == nil {
                    Text(assistant.selectedProject == nil ? "Select a project to begin." : "Brief not requested.")
                }
            }
        }
        .task { if assistant.projects.isEmpty { await assistant.loadProjects() } }
        .sheet(isPresented: Binding(get: { assistant.selectedTicket != nil }, set: { if !$0 { assistant.closeProjectTicket() } })) {
            detail
        }
    }

    @ViewBuilder private func board(_ read: AssistantProjectRead<AssistantProjectBoard>) -> some View {
        if case let .board(empty, issues, completed, coverage) = read.result {
            Text("\(read.project.name) · \(read.project.path)").font(.headline).textSelection(.enabled)
            freshness(read.requestedAt, read.fetchedAt)
            coverageView(coverage)
            if empty { Text("No visible work or recent completions in this project.") }
            ticketSection("Ready", issues.filter { $0.ready == true })
            ticketSection("Blocked by direct dependencies", issues.filter { $0.blocked == true })
            ticketSection("Other / unknown readiness", issues.filter { $0.ready != true && $0.blocked != true })
            ticketSection("Recently completed", completed)
        }
    }

    private func ticketSection(_ title: String, _ tickets: [AssistantTicket]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            if tickets.isEmpty { Text("None in the returned evidence.").font(.caption).foregroundStyle(.secondary) }
            ForEach(tickets) { ticket in
                VStack(alignment: .leading, spacing: 4) {
                    Button { Task { await assistant.openProjectTicket(ticket.id) } } label: {
                        Text("\(ticket.id) · P\(ticket.priority) · \(ticket.title)")
                    }.accessibilityLabel("Open scoped ticket \(ticket.id): \(ticket.title)")
                    Text("\(ticket.status) · ready: \(flag(ticket.ready)) · direct blocked: \(flag(ticket.blocked))")
                        .font(.caption).foregroundStyle(.secondary)
                    if let closed = ticket.closedAt { Text("Closed: \(closed)").font(.caption) }
                    edges(ticket)
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func flag(_ value: Bool?) -> String { value.map { $0 ? "yes" : "no" } ?? "unknown / not supplied" }

    private func edges(_ ticket: AssistantTicket) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(ticket.blockingEdges ?? [], id: \.self) { edge in
                // An uncovered target is evidence, never a lookup outside the returned board.
                if edge.status != "unknown", isVisible(edge.id) {
                    Button("Dependency \(edge.id) · \(edge.status)") { Task { await assistant.openProjectTicket(edge.id) } }
                        .font(.caption)
                } else { Text("Dependency \(edge.id) · \(edge.status) (no scoped link)").font(.caption) }
            }
        }
    }

    private func isVisible(_ id: String) -> Bool {
        guard let read = assistant.projectBrief, case let .board(_, issues, completed, _) = read.result else { return false }
        return (issues + completed).contains { $0.id == id }
    }

    private func freshness(_ from: String, _ to: String) -> some View {
        Text("Fetched: \(from) → \(to). Evidence from this request; no automatic refresh.")
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
    }

    private func coverageView(_ coverage: AssistantProjectCoverage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(coverage.partial ? "Partial evidence" : "Complete within reader limits").font(.headline)
            Text("Issues: \(coverage.issues.rawValue) (\(coverage.limits.issues)); ready: \(coverage.ready.rawValue) (\(coverage.limits.ready)); recent completed: \(coverage.recentCompleted.rawValue) (\(coverage.limits.recentCompleted)).")
            Text(coverage.scope)
            Text("Sequential reads are not an atomic snapshot. Not ready does not imply dependency-blocked; unknown evidence stays unknown.")
        }.font(.caption).textSelection(.enabled)
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Scoped project ticket").font(.title2)
                Spacer()
                Button("Back to Today") { assistant.closeProjectTicket() }.keyboardShortcut(.cancelAction)
            }
            Text("\(assistant.selectedProject ?? "") · \(assistant.selectedTicket ?? "")").font(.caption).textSelection(.enabled)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if assistant.detailLoading { ProgressView("Loading scoped ticket…") }
                    if let error = assistant.detailError { Text(error).foregroundStyle(.red) }
                    if let read = assistant.projectDetail {
                        freshness(read.requestedAt, read.fetchedAt)
                        switch read.result {
                        case let .ticket(ticket, coverage):
                            Text(ticket.title).font(.title3).textSelection(.enabled)
                            Text("P\(ticket.priority) · \(ticket.status) · \(ticket.issueType ?? "ticket")")
                            Text("Ready: \(flag(ticket.ready)) · direct blocked: \(flag(ticket.blocked))").font(.caption)
                            edges(ticket)
                            ForEach([("Description", ticket.description), ("Design", ticket.design),
                                     ("Acceptance criteria", ticket.acceptanceCriteria), ("Notes", ticket.notes),
                                     ("Updated", ticket.updatedAt), ("Closed", ticket.closedAt),
                                     ("Close reason", ticket.closeReason)], id: \.0) { title, text in
                                if let text, !text.isEmpty {
                                    Text(title).font(.headline)
                                    Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            coverageView(coverage)
                        case .notFound: Text("Ticket no longer visible in this project's scoped evidence. Return and refresh the brief.")
                        case let .unavailable(reason): Text("Ticket unavailable: \(reason)").foregroundStyle(.red)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(24).frame(width: 640, height: 600)
    }
}
