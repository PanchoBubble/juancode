import SwiftUI
import JuancodeCore

struct AssistantViews: View {
    @Environment(AppModel.self) private var model
    @Bindable var assistant: AssistantModel
    @State private var editing: AssistantMemory?
    @State private var editValue = ""
    @State private var enablingSource: AssistantCoverage?
    @State private var scheduleHour = 8
    @State private var scheduleMinute = 0
    @State private var forgetting: AssistantMemory?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(assistant.fixtureMode ? "Fixture assistant · local synthetic data only" : "Local assistant · scoped sources").font(.headline)
                Toggle("Synthetic fixtures", isOn: Binding(get: { assistant.fixtureMode }, set: { value in Task { await assistant.selectFixture(value) } }))
                    .disabled(assistant.busy)
            }
            Text(assistant.fixtureMode ? "No live accounts scanned. Actions never send messages or start agents." : "Only explicitly enabled sources are analyzed. Actions never send messages or start agents.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Refresh plan") { Task { await assistant.refresh() } }
                Button("Reload saved state") { Task { await assistant.load() } }.disabled(assistant.busy)
                if assistant.busy { ProgressView().controlSize(.small) }
                if assistant.stale { Text("Stale plan · refresh to retry").foregroundStyle(.orange) }
            }
            if let error = assistant.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let notice = assistant.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            if assistant.snapshot == nil {
                Text(assistant.busy ? "Loading assistant plan…" : "Assistant plan unavailable. Refresh to retry.")
            }
            if assistant.snapshot != nil || assistant.surface == .inbox || assistant.surface == .today {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch assistant.surface {
                        case .today: today
                        case .chat: chat
                        case .inbox:
                            sessionQuestions
                            sessionUpdates
                            if assistant.snapshot != nil { inbox }
                        case .terminal: EmptyView()
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                if assistant.surface == .chat { compose }
            }
        }
        .padding(16)
        .task { if assistant.snapshot == nil { await assistant.load() } }
        .confirmationDialog("Enable source analysis?", isPresented: Binding(get: { enablingSource != nil }, set: { if !$0 { enablingSource = nil } }), titleVisibility: .visible) {
            if let source = enablingSource {
                Button("Enable read and analysis") { run(.source(kind: source.sourceKind, accountId: source.accountId, enabled: true, purge: false)); enablingSource = nil }
            }
            Button("Cancel", role: .cancel) { enablingSource = nil }
        } message: { Text(assistant.snapshot?.disclosure ?? "Source analysis is unavailable.") }
        .sheet(item: $editing) { memory in
            VStack(alignment: .leading, spacing: 16) {
                Text("Correct memory").font(.title2)
                Text("\(memory.subject) · \(memory.predicate)")
                TextField("Corrected value", text: $editValue, axis: .vertical)
                Text("Save replaces the local memory value and marks it as your correction.").font(.caption)
                HStack {
                    Button("Cancel", role: .cancel) { editing = nil }.keyboardShortcut(.cancelAction)
                    Button("Save correction") {
                        let value = editValue
                        Task { await assistant.perform(.correct(memoryId: memory.id, value: value))
                            if assistant.error == nil { editing = nil }
                        }
                    }.disabled(assistant.busy || editValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let error = assistant.error { Text(error).foregroundStyle(.red) }
            }.padding(24).frame(width: 420)
        }
        .confirmationDialog("Forget this memory?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
            if let memory = forgetting {
                Button("Forget memory", role: .destructive) { run(.forget(memoryId: memory.id)); forgetting = nil }
            }
            Button("Cancel", role: .cancel) { forgetting = nil }
        } message: {
            Text("Forgets the local memory, cached support and derived plans; suppresses automatic re-extraction. External originals and independent chat history remain.")
        }
        .sheet(isPresented: Binding(get: { assistant.reviewingItemId != nil || assistant.openedItemId != nil },
            set: { if !$0 { assistant.reviewingItemId = nil; assistant.openedItemId = nil } })) {
            VStack(alignment: .leading, spacing: 16) {
                Text(assistant.reviewingItemId == nil ? "Assistant item" : "Review dispatch").font(.title2)
                if let item = assistant.snapshot?.items.first(where: { $0.id == (assistant.reviewingItemId ?? assistant.openedItemId) }) {
                    Text("\(item.kind.capitalized) · \(item.state) · \(item.id)").font(.caption).textSelection(.enabled)
                    Text(item.whyNow).textSelection(.enabled)
                    evidence(item.sourceRefs)
                }
                Text("This is a local proposal preview. Confirmed execution will be connected in a later release.")
                Button("Close item") { assistant.reviewingItemId = nil; assistant.openedItemId = nil }.keyboardShortcut(.cancelAction)
            }.padding(24).frame(width: 440)
        }
    }

    private var today: some View {
        VStack(alignment: .leading, spacing: 12) {
            AssistantProjectBriefView(assistant: assistant)
            Divider()
            Text("Assistant plan").font(.title2)
            if let brief = assistant.snapshot?.brief {
                Text("\(brief.localDate) · \(brief.timezone) · generated \(brief.generatedAt)").font(.caption)
            } else { Text("No plan yet.") }
            if assistant.orderedItems.isEmpty { Text("No planned work available.") }
            ForEach(Array(assistant.orderedItems.enumerated()), id: \.element.id) { index, item in
                card(item, position: index + 1)
            }
            Text("Source coverage").font(.headline)
            if (assistant.snapshot?.coverage ?? assistant.snapshot?.brief?.coverage)?.isEmpty != false { Text("No source coverage available.") }
            ForEach(assistant.snapshot?.coverage ?? assistant.snapshot?.brief?.coverage ?? []) { coverage in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(coverage.sourceKind.capitalized) · \(coverage.accountId) · \(coverage.status)").font(.headline)
                    Text(coverage.scope)
                    if !assistant.fixtureMode && coverage.accountId != "unconfigured" {
                        HStack {
                            if coverage.sourceKind != "call" {
                                Button("Enable analysis…") { enablingSource = coverage }.disabled(assistant.busy)
                            }
                            Button("Disconnect · keep cache") { run(.source(kind: coverage.sourceKind, accountId: coverage.accountId, enabled: false, purge: false)) }.disabled(assistant.busy)
                            Button("Disconnect · purge local evidence") { run(.source(kind: coverage.sourceKind, accountId: coverage.accountId, enabled: false, purge: true)) }.disabled(assistant.busy)
                        }
                    }
                    Text(coverage.reason ?? "No additional coverage details")
                    Text("Last success: \(coverage.lastSuccessAt ?? "never")")
                    Text("Covered: \(coverage.coveredFrom ?? "unknown") → \(coverage.coveredTo ?? "unknown")")
                }.font(.caption).textSelection(.enabled)
            }
            if !assistant.fixtureMode {
                Button("Import authorized call notes…") { Task { await assistant.importCall() } }.disabled(assistant.busy)
                Text("After restart, reselect the document to renew import consent. File evidence opens only a matching owner-selected bookmark.").font(.caption)
                Button("Enable assistant notifications…") { assistant.enableNotifications?() }
                Text("Notification previews are generic. macOS permission, Focus and display settings can suppress banners; every update stays in Inbox. Delivery never switches focus. With the native app closed, updates wait until it reopens; asleep Macs catch up after wake. Notification actions survive restart. Review dispatch only opens confirmation; it never starts an agent.").font(.caption)
                Text("Morning plan · local time").font(.headline)
                Stepper("Hour: \(scheduleHour)", value: $scheduleHour, in: 0...23)
                Stepper("Minute: \(scheduleMinute)", value: $scheduleMinute, in: 0...59)
                Text("Explicit enablement uses source/model analysis consent above. Sidecar must be running; asleep/off Macs catch up on wake.").font(.caption)
                HStack {
                    Button("Enable morning plan") { run(.schedule(timezone: TimeZone.current.identifier, enabled: true, hour: scheduleHour, minute: scheduleMinute)) }
                    Button("Disable morning plan") { run(.schedule(timezone: TimeZone.current.identifier, enabled: false, hour: scheduleHour, minute: scheduleMinute)) }
                }.disabled(assistant.busy)
                ForEach(assistant.snapshot?.schedules ?? [], id: \.schedule.id) { entry in
                    Text("\(entry.schedule.enabled ? "Enabled" : "Disabled") · \(entry.schedule.expression) · \(entry.schedule.timezone) · next \(entry.nextRun ?? "none")").font(.caption)
                }
            }
            memories
        }
    }

    private var sessionQuestions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Session questions").font(.title2)
            let questions = model.assistantQuestions
            let waiting = model.assistantWaitingSessions
            if questions.isEmpty && waiting.isEmpty {
                Text("No sessions are waiting for an answer.").foregroundStyle(.secondary)
            }
            ForEach(questions) { question in
                AssistantQuestionCard(question: question)
            }
            ForEach(waiting, id: \.id) { session in
                HStack {
                    VStack(alignment: .leading) {
                        Text(session.title).font(.headline)
                        Text("Waiting for input in the terminal").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open session") {
                        if model.isOracleSession(session.id) {
                            model.revealOracle?(session.id)
                        } else {
                            model.revealSession(session.id)
                        }
                    }
                        .accessibilityLabel("Open \(session.title)")
                }
            }
        }
    }

    @ViewBuilder private var sessionUpdates: some View {
        let updates = model.unreadSessionUpdates
        if !updates.isEmpty {
            Text("Session updates").font(.title2)
            ForEach(updates) { update in
                if let detail = update.sessionUpdate {
                    AssistantSessionUpdateCard(update: update, detail: detail)
                }
            }
        }
    }

    private var inbox: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Assistant items").font(.title2)
            if assistant.activeItems.isEmpty { Text("No assistant items need attention.") }
            ForEach(assistant.activeItems) { card($0) }
            memories
        }
    }

    private func card(_ item: AssistantItem, position: Int? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(position.map { "\($0). " } ?? "")\(item.kind.capitalized) · \(item.state)").font(.headline)
            Text(item.whyNow).textSelection(.enabled)
            if let due = item.dueAt { Text("Due: \(due)").font(.caption) }
            evidence(item.sourceRefs)
            ViewThatFits(in: .horizontal) {
                HStack { actions(item) }
                VStack(alignment: .leading) { actions(item) }
            }.disabled(assistant.busy)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.kind): \(item.whyNow)")
    }

    @ViewBuilder private func actions(_ item: AssistantItem) -> some View {
        Button("Open") { run(.open(itemId: item.id)) }.accessibilityLabel("Open \(item.kind) \(item.id)")
        Button("Snooze 1 hour") { run(.snooze(itemId: item.id, until: FixtureAssistantClient.instant(Date().addingTimeInterval(3600)))) }
            .accessibilityLabel("Snooze \(item.id) for one hour")
        Button("Dismiss") { run(.dismiss(itemId: item.id)) }.accessibilityLabel("Dismiss \(item.id)")
        Button("Done") { run(.done(itemId: item.id)) }.accessibilityLabel("Mark \(item.id) done")
        if item.kind == "dispatch" {
            Button("Review dispatch") { run(.reviewDispatch(itemId: item.id)) }.accessibilityLabel("Review dispatch \(item.id)")
        }
    }

    private var memories: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Memories").font(.headline)
            let memories = assistant.snapshot?.memories.filter { $0.state != "forgotten" } ?? []
            if memories.isEmpty { Text("No active memories.") }
            ForEach(memories) { memory in
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(memory.subject) · \(memory.predicate): \(memory.value)").textSelection(.enabled)
                    Text("\(memory.state) · \(memory.ownerOverride ? "your correction" : "source derived")").font(.caption)
                    evidence(memory.sourceRefs)
                    HStack {
                        Button("Correct") { editValue = memory.value; editing = memory }
                            .accessibilityLabel("Correct memory \(memory.subject) \(memory.predicate)")
                        Button("Forget…") { forgetting = memory }
                            .accessibilityLabel("Forget memory \(memory.subject) \(memory.predicate)")
                    }.disabled(assistant.busy)
                }
            }
        }
    }

    private func evidence(_ refs: [AssistantSourceRef]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if refs.isEmpty { Text("No evidence linked.").font(.caption) }
            ForEach(refs, id: \.self) { ref in
                if let source = assistant.snapshot?.sources.first(where: { $0.ref == ref }) {
                    Text(source.text).font(.caption).textSelection(.enabled)
                    if source.sourceKind == "call", let url = URL(string: source.uri), url.isFileURL {
                        Button("Open selected call document") { assistant.openEvidence(url, documentId: source.externalId) }
                    } else if let url = URL(string: source.uri), url.scheme == "https" {
                        Link("\(ref.sourceKind.capitalized): \(source.uri)", destination: url)
                            .font(.caption).accessibilityLabel("Open source \(source.uri)")
                    }
                } else { Text("Evidence unavailable: \(ref.sourceKind) / \(ref.externalId)").font(.caption) }
            }
        }
    }

    private var chat: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Persistent assistant chat").font(.title2)
            if assistant.snapshot?.messages.isEmpty != false { Text("No messages yet.") }
            if let turn = assistant.snapshot?.recovery, let conversation = assistant.snapshot?.conversationId {
                Text("An earlier generation was interrupted. The owner message is saved; no action was executed.")
                Button("Discard interrupted generation fence") { run(.reconcile(conversationId: conversation, turnId: turn)) }.disabled(assistant.busy)
            }
            ForEach(assistant.snapshot?.messages ?? []) { message in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(message.role.capitalized) · \(message.createdAt)").font(.caption).foregroundStyle(.secondary)
                    Text(message.text).textSelection(.enabled)
                }.accessibilityElement(children: .combine)
            }
        }
    }
    private var compose: some View {
        HStack(alignment: .bottom) {
            TextField(assistant.fixtureMode ? "Message the fixture assistant" : "Message the assistant", text: $assistant.draft, axis: .vertical)
                .lineLimit(2...6)
            Button("Save message") { Task { await assistant.send() } }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(assistant.busy || assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
    private func run(_ action: AssistantAction) { Task { await assistant.perform(action) } }
}

private struct AssistantSessionUpdateCard: View {
    @Environment(AppModel.self) private var model
    let update: ChainHandoff
    let detail: Substring
    @State private var markingRead = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.sessions.first { $0.id == update.source.sessionId }?.title
                 ?? model.chains[update.chainSlug]?.name ?? "Session update")
                .font(.headline)
            Text("No reply needed.").foregroundStyle(.secondary)
            DisclosureGroup("Result details") {
                Text(String(detail)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let failure { Text(failure).foregroundStyle(.red) }
            Button("Mark read") {
                markingRead = true
                failure = nil
                Task {
                    defer { markingRead = false }
                    do { try await model.markSessionUpdateRead(update) }
                    catch { failure = error.localizedDescription }
                }
            }
            .disabled(markingRead)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }
}
