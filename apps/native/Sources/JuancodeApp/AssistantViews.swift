import SwiftUI
import JuancodeCore

struct AssistantViews: View {
    @Environment(AppModel.self) private var model
    @Bindable var assistant: AssistantModel
    @State private var editing: AssistantMemory?
    @State private var editValue = ""
    @AppStorage("assistant.group.projects") private var projectsOpen = false
    @AppStorage("assistant.group.morning") private var morningOpen = false
    @AppStorage("assistant.group.memory") private var memoryOpen = false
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
                Text("Edit memory").font(.title3.weight(.semibold))
                Text("\(memory.subject), \(memory.predicate)").foregroundStyle(.secondary)
                TextField("What's correct?", text: $editValue, axis: .vertical)
                Text("Your version replaces what the assistant learned.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { editing = nil }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        let value = editValue
                        Task { await assistant.perform(.correct(memoryId: memory.id, value: value))
                            if assistant.error == nil { editing = nil }
                        }
                    }.disabled(assistant.busy || editValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let error = assistant.error { Text(error).foregroundStyle(.red) }
            }.padding(24).frame(width: 420)
        }
        .confirmationDialog("Forget this?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
            if let memory = forgetting {
                Button("Forget", role: .destructive) { run(.forget(memoryId: memory.id)); forgetting = nil }
            }
            Button("Cancel", role: .cancel) { forgetting = nil }
        } message: {
            Text("The assistant forgets it and won't learn it again from the same source. Your emails and messages are not touched.")
        }
        .sheet(isPresented: Binding(get: { assistant.reviewingItemId != nil || assistant.openedItemId != nil },
            set: { if !$0 { assistant.reviewingItemId = nil; assistant.openedItemId = nil } })) {
            let item = assistant.snapshot?.items.first(where: { $0.id == (assistant.reviewingItemId ?? assistant.openedItemId) })
            VStack(alignment: .leading, spacing: 16) {
                Text(assistant.reviewingItemId != nil ? "Review agent task" : item.map { Self.kindLabel($0.kind) } ?? "Item")
                    .font(.title3.weight(.semibold))
                if let item {
                    Text(item.whyNow).textSelection(.enabled).help(item.id)
                    meta(item)
                    evidence(item.sourceRefs, inSheet: true)
                    if item.kind == "dispatch" {
                        Text("This is a preview. Starting agents from here isn't available yet.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Spacer()
                    Button("Close") { assistant.reviewingItemId = nil; assistant.openedItemId = nil }.keyboardShortcut(.cancelAction)
                }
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
            agenda(assistant.orderedItems, ranked: true)
                .disabled(assistant.refreshing)
        }
    }

    private var today: some View {
        VStack(alignment: .leading, spacing: 20) {
            dayRow
            banner
            plan
            AssistantSourcesView(assistant: assistant)
            VStack(alignment: .leading, spacing: 12) {
                group("Projects", summary: assistant.projects.first { $0.path == assistant.selectedProject }?.name,
                      isOpen: $projectsOpen) { AssistantProjectBriefView(assistant: assistant) }
                if !assistant.fixtureMode {
                    group("Morning plan", summary: morningSchedule.enabled ? "Every day at \(morningTime.formatted(date: .omitted, time: .shortened))" : "Off",
                          isOpen: $morningOpen) { morningPlan }
                }
                group("Memory", summary: activeMemories.isEmpty ? "Nothing yet" : "\(activeMemories.count) thing\(activeMemories.count == 1 ? "" : "s")",
                      isOpen: $memoryOpen) { memories }
            }
        }
    }

    private func group<Content: View>(_ title: String, summary: String?, isOpen: Binding<Bool>,
                                      @ViewBuilder content: () -> Content) -> some View {
        let content = content()
        return DisclosureGroup(isExpanded: isOpen) {
            content.padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 8)
                if let summary { Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation { isOpen.wrappedValue.toggle() } }
        }
    }

    /// The saved morning schedule: enabled flag and the "m h * * *" time, 8:00 when none is saved.
    private var morningSchedule: (enabled: Bool, hour: Int, minute: Int) {
        let entry = assistant.snapshot?.schedules?.first?.schedule
        let fields = entry?.expression.split(separator: " ").compactMap { Int($0) } ?? []
        return (entry?.enabled ?? false, fields.count >= 2 ? fields[1] : 8, fields.first ?? 0)
    }

    private var morningTime: Date {
        Calendar.current.date(bySettingHour: morningSchedule.hour, minute: morningSchedule.minute, second: 0, of: .now) ?? .now
    }

    private func saveSchedule(enabled: Bool, time: Date) {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
        run(.schedule(timezone: TimeZone.current.identifier, enabled: enabled, hour: parts.hour ?? 8, minute: parts.minute ?? 0))
    }

    private var morningPlan: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Plan my day every morning", isOn: Binding(get: { morningSchedule.enabled },
                                                              set: { saveSchedule(enabled: $0, time: morningTime) }))
                .toggleStyle(.switch).controlSize(.small)
            DatePicker("Time", selection: Binding(get: { morningTime },
                                                  set: { saveSchedule(enabled: morningSchedule.enabled, time: $0) }),
                       displayedComponents: .hourAndMinute)
            Text(morningCaption).font(.caption).foregroundStyle(.secondary)
            Button("Turn on notifications…") { assistant.enableNotifications?() }
            Text("Notifications never show the contents of your messages.").font(.caption).foregroundStyle(.secondary)
        }
        .disabled(assistant.busy)
    }

    private var morningCaption: String {
        let wake = "If this Mac is asleep, the plan is made when it wakes."
        guard morningSchedule.enabled, let next = AssistantModel.date(assistant.snapshot?.schedules?.first?.nextRun) else { return wake }
        let time = next.formatted(date: .omitted, time: .shortened)
        let day = Calendar.current.isDateInToday(next) ? "today" : Calendar.current.isDateInTomorrow(next) ? "tomorrow"
            : next.formatted(.dateTime.weekday(.wide))
        return "Next: \(day) at \(time). \(wake)"
    }

    private var sessionQuestions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Waiting for you").font(.system(size: 13, weight: .semibold))
            let questions = model.assistantQuestions
            let waiting = model.assistantWaitingSessions
            if questions.isEmpty && waiting.isEmpty {
                Text("Nothing is waiting for you.").foregroundStyle(.secondary)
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
            Text("Finished").font(.system(size: 13, weight: .semibold))
            ForEach(updates) { update in
                if let detail = update.sessionUpdate {
                    AssistantSessionUpdateCard(update: update, detail: detail)
                }
            }
        }
    }

    @ViewBuilder private var inbox: some View {
        if !assistant.activeItems.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("From the assistant").font(.system(size: 13, weight: .semibold))
                agenda(assistant.activeItems, ranked: false)
            }
        }
    }

    /// The plan as a ranked agenda: hairline-separated rows, no card per item.
    /// The rank is real information: `brief.itemIds` is a priority order.
    private func agenda(_ items: [AssistantItem], ranked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Rectangle().fill(Color.appHairline(0.08)).frame(height: 1) }
                row(item, rank: ranked ? index + 1 : nil)
            }
        }
    }

    private func row(_ item: AssistantItem, rank: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let rank {
                Text("\(rank)").font(.title3.monospacedDigit()).foregroundStyle(.tertiary)
                    .frame(minWidth: 18, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 4) {
                Button { run(.open(itemId: item.id)) } label: {
                    Text(item.whyNow).font(.system(size: 13)).lineLimit(4)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain).clickCursor()
                .accessibilityLabel("Open \(Self.kindLabel(item.kind)): \(item.whyNow)")
                meta(item)
                evidence(item.sourceRefs, inSheet: false)
            }
            actions(item).fixedSize()
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }

    /// Kind, then due or snoozed, as separate words rather than one dotted string.
    private func meta(_ item: AssistantItem) -> some View {
        let due = AssistantModel.date(item.dueAt)
        let when: Text? = item.state == "snoozed" ? Text("Snoozed")
            : due.map { Text("Due \($0.formatted(date: Calendar.current.isDateInToday($0) ? .omitted : .abbreviated, time: .shortened))")
                .foregroundColor($0 < .now ? .orange : nil) }
        return HStack(spacing: 10) {
            Text(Self.kindLabel(item.kind))
            if let when { when }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    static func kindLabel(_ kind: String) -> String {
        switch kind {
        case "reminder": "Reminder"
        case "suggestion": "Suggestion"
        case "dispatch": "Agent task"
        default: kind.capitalized
        }
    }

    private func actions(_ item: AssistantItem) -> some View {
        let snooze = { run(.snooze(itemId: item.id, until: FixtureAssistantClient.instant(Date().addingTimeInterval(3600)))) }
        return HStack(spacing: 4) {
            if item.kind == "dispatch" {
                Button("Review…") { run(.reviewDispatch(itemId: item.id)) }.accessibilityLabel("Review agent task")
            } else {
                Button("Done") { run(.done(itemId: item.id)) }.accessibilityLabel("Mark done")
            }
            Menu {
                if item.kind == "dispatch" { Button("Done") { run(.done(itemId: item.id)) } }
                Button("Snooze for 1 hour", action: snooze)
                Button("Dismiss") { run(.dismiss(itemId: item.id)) }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More actions")
        }
        .controlSize(.small).disabled(assistant.busy)
    }

    private var activeMemories: [AssistantMemory] { assistant.snapshot?.memories.filter { $0.state != "forgotten" } ?? [] }

    private var memories: some View {
        VStack(alignment: .leading, spacing: 0) {
            if activeMemories.isEmpty {
                Text("The assistant hasn't remembered anything yet.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(activeMemories.enumerated()), id: \.element.id) { index, memory in
                if index > 0 { Rectangle().fill(Color.appHairline(0.08)).frame(height: 1) }
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(memory.subject), \(memory.predicate): \(memory.value)")
                            .font(.system(size: 13)).textSelection(.enabled)
                        Text(memory.ownerOverride ? "You corrected this" : "From your sources")
                            .font(.caption).foregroundStyle(.secondary)
                        evidence(memory.sourceRefs, inSheet: false)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        Button("Edit") { editValue = memory.value; editing = memory }
                            .accessibilityLabel("Edit memory \(memory.subject) \(memory.predicate)")
                        Button("Forget…") { forgetting = memory }
                            .accessibilityLabel("Forget memory \(memory.subject) \(memory.predicate)")
                    }
                    .controlSize(.small).fixedSize().disabled(assistant.busy)
                }
                .padding(.vertical, 10)
            }
        }
    }

    /// Where it came from, as small links named after the source; the cited excerpt is the tooltip.
    /// In a sheet a source the snapshot no longer carries is mentioned; in a row it is skipped.
    private func evidence(_ refs: [AssistantSourceRef], inSheet: Bool) -> some View {
        let found = refs.map { ref in (ref, assistant.snapshot?.sources.first { $0.ref == ref }) }
        return HStack(spacing: 10) {
            ForEach(found, id: \.0) { ref, source in
                let name = AssistantSourcesView.name(ref.sourceKind)
                if let source {
                    if source.sourceKind == "call", let url = URL(string: source.uri), url.isFileURL {
                        Button(inSheet ? "Open call notes" : name) { assistant.openEvidence(url, documentId: source.externalId) }
                            .buttonStyle(.link).help(source.text)
                    } else if let url = URL(string: source.uri), url.scheme == "https" {
                        Link(name, destination: url).help(source.text)
                    } else {
                        Text(name).foregroundStyle(.secondary).help(source.text)
                    }
                } else if inSheet {
                    Text("Source no longer available").foregroundStyle(.secondary)
                }
            }
        }
        .font(.caption)
    }

    private var chat: some View {
        VStack(alignment: .leading, spacing: 12) {
            if assistant.snapshot?.messages.isEmpty != false {
                Text("No messages yet. Ask about your day.").foregroundStyle(.secondary)
            }
            if let turn = assistant.snapshot?.recovery, let conversation = assistant.snapshot?.conversationId {
                HStack(spacing: 10) {
                    Text("The last reply was interrupted. Your message is saved.")
                    Spacer(minLength: 8)
                    Button("Dismiss") { run(.reconcile(conversationId: conversation, turnId: turn)) }
                        .controlSize(.small).disabled(assistant.busy)
                }
            }
            ForEach(assistant.snapshot?.messages ?? []) { message in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(message.role == "user" ? "You" : "Assistant")
                        if let time = AssistantModel.date(message.createdAt) { Text(time.formatted(date: .omitted, time: .shortened)) }
                    }.font(.caption).foregroundStyle(.secondary)
                    Text(message.text).textSelection(.enabled)
                }.accessibilityElement(children: .combine)
            }
        }
    }
    private var compose: some View {
        HStack(alignment: .bottom) {
            TextField("Message the assistant", text: $assistant.draft, axis: .vertical)
                .lineLimit(2...6)
            Button("Send") { Task { await assistant.send() } }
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
            DisclosureGroup("Details") {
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
