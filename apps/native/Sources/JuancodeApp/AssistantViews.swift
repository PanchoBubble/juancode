import SwiftUI
import JuancodeCore

struct AssistantViews: View {
    @Environment(AppModel.self) private var model
    @Bindable var assistant: AssistantModel
    @State private var editing: AssistantMemory?
    @State private var editValue = ""
    @State private var scheduleHour = 8
    @State private var scheduleMinute = 0
    @State private var forgetting: AssistantMemory?
    @AppStorage("assistant.sampleData") private var sampleData = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) { surfaceContent }
                    .frame(maxWidth: 640, alignment: .leading)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .top)
            }
            if assistant.surface == .chat, assistant.snapshot != nil {
                Divider()
                compose.padding(12)
            }
        }
        .task { if assistant.snapshot == nil { await assistant.load() } }
        // Sample data is a Settings switch; the dock follows it whenever it is shown.
        .task(id: sampleData) {
            while assistant.busy, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
            if assistant.fixtureMode != sampleData { await assistant.selectFixture(sampleData) }
        }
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

    @ViewBuilder private var surfaceContent: some View {
        if assistant.surface == .inbox {
            if assistant.snapshot != nil { banner }
            sessionQuestions
            sessionUpdates
            if assistant.snapshot != nil { inbox }
        } else if assistant.snapshot == nil, assistant.error != nil {
            ContentUnavailableView {
                Label("Can't reach the assistant", systemImage: "bolt.horizontal.circle")
            } description: {
                Text("It runs in the Oracle sidecar, which isn't answering. Start it with pnpm dev:oracle. This view retries by itself.")
            } actions: {
                Button("Try again") { Task { await assistant.load() } }.disabled(assistant.busy)
            }
            .padding(.top, 48)
        } else if assistant.snapshot == nil {
            if assistant.surface == .today { dayRow }
            loadingRows
        } else {
            switch assistant.surface {
            case .today: today
            case .chat: banner; chat
            case .inbox, .terminal: EmptyView()
            }
        }
    }

    private var loadingRows: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(0..<3, id: \.self) { index in
                HStack(alignment: .top, spacing: 10) {
                    Text("00").font(.title3)
                    Text(String(repeating: "Placeholder plan text ", count: 3 - index)).lineLimit(2)
                }
            }
        }
        .redacted(reason: .placeholder)
        .accessibilityLabel("Loading")
    }

    private var dayRow: some View {
        HStack(spacing: 8) {
            Text(Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                .font(.title3.weight(.semibold))
            Spacer(minLength: 8)
            if assistant.refreshing {
                planning
            } else if let brief = assistant.snapshot?.brief {
                if let generated = AssistantModel.date(brief.generatedAt) {
                    Text("Updated \(generated.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button { Task { await assistant.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Update plan").accessibilityLabel("Update plan")
                    .disabled(assistant.busy).clickCursor()
            }
        }
    }

    private var planning: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Planning your day…").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The one message slot: the highest-priority status wins, so two never stack.
    @ViewBuilder private var banner: some View {
        if let error = assistant.error {
            bannerView("exclamationmark.triangle", .red, error, "Try again") { Task { await assistant.load() } }
        } else if ["interrupted", "pending"].contains(assistant.snapshot?.requestState ?? "") {
            bannerView("exclamationmark.triangle", .orange, "The last request was interrupted. Nothing was sent.", "Try again") { Task { await assistant.load() } }
        } else if assistant.surface == .today, assistant.stale {
            bannerView("clock.badge.exclamationmark", .orange, "This plan is out of date.", "Update plan") { Task { await assistant.refresh() } }
        } else if sampleData {
            bannerView("testtube.2", .secondary, "Showing sample data. No accounts are read.", "Turn off") { sampleData = false }
        }
    }

    private func bannerView(_ symbol: String, _ tint: Color, _ text: String, _ button: String,
                            action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).font(.system(size: 13)).textSelection(.enabled)
            Spacer(minLength: 8)
            Button(button, action: action).controlSize(.small).disabled(assistant.busy).clickCursor()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 8))
    }

    private func hero(_ title: String, _ text: String, button: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(text).font(.system(size: 13)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if button {
                if assistant.refreshing { planning }
                else {
                    Button("Plan my day") { Task { await assistant.refresh() } }
                        .buttonStyle(.borderedProminent).disabled(assistant.busy).clickCursor()
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.appPanelElevated, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private var plan: some View {
        if assistant.snapshot?.brief == nil {
            if assistant.anySourceOn {
                hero("Ready when you are", "Your sources are on. Planning takes about a minute.", button: true)
            } else {
                hero("Turn on a source to get your first plan",
                     "The assistant reads only what you switch on below. It never sends messages or starts agents.", button: false)
            }
        } else if assistant.orderedItems.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle").font(.title3).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Nothing needs you right now").font(.system(size: 13))
                    if let generated = AssistantModel.date(assistant.snapshot?.brief?.generatedAt) {
                        Text("Updated \(generated.formatted(date: .omitted, time: .shortened)).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(assistant.orderedItems.enumerated()), id: \.element.id) { index, item in
                    card(item, position: index + 1)
                }
            }
            .disabled(assistant.refreshing)
        }
    }

    private var today: some View {
        VStack(alignment: .leading, spacing: 20) {
            dayRow
            banner
            plan
            AssistantSourcesView(assistant: assistant)
            AssistantProjectBriefView(assistant: assistant)
            if !assistant.fixtureMode {
                VStack(alignment: .leading, spacing: 12) {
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
