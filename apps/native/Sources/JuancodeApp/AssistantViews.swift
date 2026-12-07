import SwiftUI
import JuancodeCore

struct AssistantViews: View {
    @Environment(AppModel.self) private var model
    @Bindable var assistant: AssistantModel
    /// The dock shows the day; Settings shows what the assistant reads and keeps.
    var inSettings = false
    @Environment(\.openSettings) private var openSettings
    @AppStorage("settings.tab") private var settingsTab = "shortcuts"
    @State private var editing: AssistantMemory?
    @State private var editValue = ""
    @AppStorage("assistant.group.projects") private var projectsOpen = false
    @State private var forgetting: AssistantMemory?
    @AppStorage("assistant.sampleData") private var sampleData = false
    @AppStorage("today.doneOpen") private var doneOpen = false

    var body: some View {
        Group {
            if inSettings {
                VStack(alignment: .leading, spacing: 24) { settingsContent }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) { surfaceContent }
                        .padding(.horizontal, 20).padding(.vertical, 16)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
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
                    Text(item.headline).textSelection(.enabled).help(item.id)
                    if let body = item.body { Text(body).textSelection(.enabled) }
                    if let link = item.link, let url = URL(string: link), url.scheme?.hasPrefix("http") == true {
                        Link(TodayText.openLabel(link), destination: url).help(link)
                    }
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
        dayRow
        Group {
            if assistant.snapshot == nil, assistant.error != nil {
                ContentUnavailableView {
                    Label("Can't reach the assistant", systemImage: "bolt.horizontal.circle")
                } description: {
                    Text("It runs in the Oracle sidecar, which isn't answering. Start it with pnpm dev:oracle. This view retries by itself.")
                } actions: {
                    Button("Try again") { Task { await assistant.load() } }.disabled(assistant.busy)
                }
            } else if assistant.snapshot == nil {
                loadingRows
            } else {
                banner
                if assistant.snapshot?.brief == nil { noPlan }
            }
        }
        .frame(maxWidth: 640, alignment: .leading)
        board
        if let fyi = assistant.snapshot?.fyi, !fyi.isEmpty { fyiList(fyi) }
        if assistant.snapshot != nil {
            group("Projects", summary: assistant.projects.first { $0.path == assistant.selectedProject }?.name,
                  isOpen: $projectsOpen) { AssistantProjectBriefView(assistant: assistant) }
                .frame(maxWidth: 640, alignment: .leading)
        }
    }

    /// FYI as one panel of one-line rows, grouped by source; the full line is the tooltip.
    private func fyiList(_ lines: [String]) -> some View {
        let rows = lines.map(TodayText.fyi)
        let order = ["calendar", "gmail", "slack"]
        let sources = Array(Set(rows.map(\.source))).sorted {
            (order.firstIndex(of: $0) ?? order.count, $0) < (order.firstIndex(of: $1) ?? order.count, $1)
        }
        return VStack(alignment: .leading, spacing: 8) {
            sectionHeader("FYI", count: rows.count, tint: nil)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(sources, id: \.self) { source in
                    if sources.count > 1 {
                        Text(source.isEmpty ? "Other" : AssistantSourcesView.name(source))
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.top, source == sources.first ? 10 : 14).padding(.bottom, 2)
                    }
                    ForEach(Array(rows.enumerated()).filter { $0.element.source == source }, id: \.offset) { _, row in
                        HStack(spacing: 10) {
                            Image(systemName: AssistantSourcesView.symbol(row.source))
                                .font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 16)
                            Text(row.text).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let at = row.at {
                                // Local time: today just the time, this week the weekday too, later the date.
                                Text(Calendar.current.isDateInToday(at) ? at.formatted(date: .omitted, time: .shortened)
                                     : abs(at.timeIntervalSinceNow) < 6 * 86400 ? at.formatted(.dateTime.weekday(.abbreviated).hour().minute())
                                     : at.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                                    .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .contentShape(Rectangle())
                        .help(row.text)
                        .contextMenu { Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(row.text, forType: .string) } }
                    }
                }
            }
            .padding(.bottom, 4)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.appPanelElevated))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.appHairline(0.07)))
        }
        .frame(maxWidth: 640, alignment: .leading)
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
        } else if assistant.stale {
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

    @ViewBuilder private var settingsContent: some View {
        AssistantSourcesView(assistant: assistant)
        if !assistant.fixtureMode { section("Morning plan") { morningPlan } }
        section("Memory", count: activeMemories.isEmpty ? nil : activeMemories.count) { memories }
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

    @ViewBuilder private var noPlan: some View {
        if assistant.anySourceOn {
            hero("Ready when you are", "Your sources are on. Planning takes about a minute.", button: true)
        } else {
            hero("Turn on a source to get your first plan",
                 "The assistant reads only what you switch on in Settings. It never sends messages or starts agents.", button: false)
            Button("Open Assistant settings") { settingsTab = "assistant"; openSettings() }.clickCursor()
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
            quietHoursControls
            Button("Turn on notifications…") { assistant.enableNotifications?() }
            // A receipt filed to the inbox means macOS refused the banner (permission off).
            if assistant.snapshot?.notifications?.contains(where: { $0.state == "inbox" }) == true {
                Label("macOS notifications are off for Juancode, so your plan only shows here.", systemImage: "bell.slash")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text("Plan notifications never show the contents of your messages; Assistant nudges show their headline.").font(.caption).foregroundStyle(.secondary)
        }
        .disabled(assistant.busy)
    }

    /// Global quiet hours: notify_owner pings and banners wait until they end (urgent ones don't).
    @ViewBuilder private var quietHoursControls: some View {
        let hours = assistant.snapshot?.quietHours
        Toggle("Quiet hours", isOn: Binding(get: { hours != nil }, set: { on in
            run(.quietHours(on ? AssistantQuietHours(start: "22:00", end: "08:00", timezone: TimeZone.current.identifier) : nil))
        }))
        .toggleStyle(.switch).controlSize(.small)
        if let hours {
            HStack {
                DatePicker("From", selection: quietTime(hours, \.start), displayedComponents: .hourAndMinute)
                DatePicker("To", selection: quietTime(hours, \.end), displayedComponents: .hourAndMinute)
            }
        }
    }

    private func quietTime(_ hours: AssistantQuietHours, _ field: WritableKeyPath<AssistantQuietHours, String>) -> Binding<Date> {
        let format = DateFormatter()
        format.dateFormat = "HH:mm"
        format.locale = Locale(identifier: "en_US_POSIX")
        return Binding(get: {
            let parts = hours[keyPath: field].split(separator: ":").compactMap { Int($0) }
            return Calendar.current.date(bySettingHour: parts.first ?? 0, minute: parts.last ?? 0, second: 0, of: .now) ?? .now
        }, set: { date in
            var next = hours
            next[keyPath: field] = format.string(from: date)
            next.timezone = TimeZone.current.identifier
            run(.quietHours(next))
        })
    }

    private var morningCaption: String {
        let wake = "If this Mac is asleep, the plan is made when it wakes."
        guard morningSchedule.enabled, let next = AssistantModel.date(assistant.snapshot?.schedules?.first?.nextRun) else { return wake }
        let time = next.formatted(date: .omitted, time: .shortened)
        let day = Calendar.current.isDateInToday(next) ? "today" : Calendar.current.isDateInTomorrow(next) ? "tomorrow"
            : next.formatted(.dateTime.weekday(.wide))
        return "Next: \(day) at \(time). \(wake)"
    }

    private func section<Content: View>(_ title: String, count: Int? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 13, weight: .semibold))
                if let count { Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            }
            content()
        }
    }

    /// The day as a board: every question, waiting terminal, finished update and
    /// assistant item is one card in one column. Empty columns are left out, and
    /// finished items fold into a one-line list behind the Done header. Items move to
    /// Done with their Done button or by dragging onto the Done column.
    @ViewBuilder private var board: some View {
        let questions = model.assistantQuestions
        let waiting = model.assistantWaitingSessions
        let updates = model.unreadSessionUpdates.filter { $0.sessionUpdate != nil }
        let items = TodayColumn.columns(items: assistant.snapshot?.items ?? [],
                                        ranked: assistant.snapshot?.brief?.itemIds ?? [],
                                        seenOpen: assistant.seenOpen)
        let approvals = assistant.approvals
        let needsYou = approvals.count + questions.count + waiting.count + (items[.needsYou]?.count ?? 0)
        let todo = items[.todo]?.count ?? 0, working = items[.working]?.count ?? 0
        let done = items[.done] ?? []
        let live = needsYou + todo + working
        if live == 0, assistant.snapshot?.brief != nil {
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
        }
        if live + updates.count + done.count > 0 {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    if needsYou > 0 {
                        column(.needsYou, count: needsYou) {
                            ForEach(approvals) { approvalCard($0).padding(12).cardBackground(tint: .orange) }
                            ForEach(questions) { AssistantQuestionCard(question: $0).padding(12).cardBackground(tint: .orange) }
                            ForEach(waiting, id: \.id) { session in
                                sessionRow(session.title, detail: "Waiting for your answer in the terminal",
                                           symbol: "questionmark.bubble", tint: .orange) {
                                    Button("Open") { open(session.id) }.controlSize(.small).clickCursor()
                                        .accessibilityLabel("Open \(session.title)")
                                }
                                .padding(.horizontal, 12).cardBackground(tint: .orange)
                            }
                            cards(items[.needsYou], tint: .orange)
                        }
                    }
                    if todo > 0 { column(.todo, count: todo) { cards(items[.todo]) } }
                    if working > 0 { column(.working, count: working) { cards(items[.working], tint: .blue) } }
                    if updates.count + done.count > 0 { doneColumn(updates: updates, done: done) }
                }
                .padding(.bottom, 4)
            }
            .scrollIndicators(.never)
        }
    }

    private func sectionHeader(_ title: String, count: Int, tint: Color?) -> some View {
        HStack(spacing: 6) {
            if let tint { Circle().fill(tint).frame(width: 6, height: 6) }
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            Text("\(count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 2)
    }

    private func column<Content: View>(_ column: TodayColumn, count: Int,
                                       @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(column.title, count: count, tint: column.tint).padding(.bottom, 2)
            content()
        }
        .frame(width: 290, alignment: .topLeading)
    }

    /// Unread session updates stay visible; finished items fold behind the header, one line each.
    private func doneColumn(updates: [ChainHandoff], done: [AssistantItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.snappy(duration: 0.2)) { doneOpen.toggle() } } label: {
                HStack(spacing: 6) {
                    sectionHeader(TodayColumn.done.title, count: updates.count + done.count, tint: TodayColumn.done.tint)
                    if !done.isEmpty {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary).rotationEffect(.degrees(doneOpen ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor().padding(.bottom, 2)
            .accessibilityLabel(doneOpen ? "Hide finished items" : "Show \(done.count) finished items")
            ForEach(updates) { update in
                AssistantSessionUpdateRow(update: update, detail: update.sessionUpdate ?? "")
                    .padding(.horizontal, 12).cardBackground()
            }
            if doneOpen {
                ForEach(done) { item in
                    let failed = item.state == "failed"
                    Button { run(.open(itemId: item.id)) } label: {
                        HStack(spacing: 7) {
                            Image(systemName: failed ? "xmark.circle.fill" : "checkmark.circle.fill")
                                .font(.system(size: 11)).foregroundStyle(failed ? Color.red : Color.green.opacity(0.8))
                            Text(TodayText.card(item).title).font(.system(size: 12)).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).clickCursor().padding(.horizontal, 2)
                    .help(TodayText.card(item).title)
                }
            }
        }
        .frame(width: 240, alignment: .topLeading)
        .frame(minHeight: 60, alignment: .top)
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { ids, _ in
            let open = Set(assistant.activeItems.map(\.id))
            for item in assistant.activeItems where ids.contains(item.id) { Task { await assistant.done(item) } }
            return ids.contains(where: open.contains)
        }
    }

    @ViewBuilder private func cards(_ items: [AssistantItem]?, tint: Color? = nil) -> some View {
        ForEach(items ?? []) { item in
            card(item)
                .padding(12)
                .cardBackground(tint: item.state == "failed" ? .red : tint)
                .opacity(item.state == "snoozed" ? 0.6 : 1)
                .draggable(item.id)
        }
    }

    /// A tool call the trust gate holds until you answer; the agent waits on it (about 9 minutes).
    private func approvalCard(_ approval: AssistantApproval) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(approval.summary).font(.system(size: 12, design: .monospaced)).lineLimit(4)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                Text("Approval")
                Text(approval.tool)
                if let at = AssistantModel.date(approval.createdAt) {
                    Text(at.formatted(date: .omitted, time: .shortened))
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let left = Int(at.addingTimeInterval(AssistantModel.approvalWait).timeIntervalSince(context.date))
                        Text(left > 0 ? "\(left / 60):\(String(format: "%02d", left % 60)) left" : "expiring")
                            .monospacedDigit().foregroundStyle(left < 60 ? .orange : .secondary)
                    }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            Text("Always allow adds a rule: \(approval.tool) with exactly these arguments, without asking again.")
                .font(.caption2).foregroundStyle(.tertiary)
            HStack(spacing: 4) {
                Button("Approve") { Task { await assistant.answer(approval, decision: "approve") } }
                    .help("Allow this exact call once")
                Button("Always allow") { Task { await assistant.answer(approval, decision: "always") } }
                    .help("Allow it and add a rule for these exact arguments")
                Button("Deny", role: .destructive) { Task { await assistant.answer(approval, decision: "deny") } }
            }
            .controlSize(.small).disabled(assistant.answering.contains(approval.id)).clickCursor()
        }
        .accessibilityElement(children: .contain)
    }

    private func open(_ sessionId: String) {
        if model.isOracleSession(sessionId) { model.revealOracle?(sessionId) } else { model.revealSession(sessionId) }
    }

    private func card(_ item: AssistantItem) -> some View {
        let text = TodayText.card(item)
        let status = when(item)
        return VStack(alignment: .leading, spacing: 10) {
            Button { run(.open(itemId: item.id)) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if text.source != nil || text.sender != nil || status != nil || item.kind != "suggestion" {
                        HStack(spacing: 5) {
                            if let source = text.source {
                                Image(systemName: AssistantSourcesView.symbol(source)).font(.system(size: 10))
                            }
                            if let sender = text.sender { Text(sender).lineLimit(1) }
                            // A suggestion is the default; only the other kinds earn a tag.
                            if item.kind != "suggestion" {
                                Text(Self.kindLabel(item.kind)).font(.system(size: 10, weight: .medium))
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Capsule().fill(Color.appHairline(0.08)))
                            }
                            Spacer(minLength: 4)
                            if let status { status }
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Text(text.title).font(.system(size: 13, weight: .semibold)).lineLimit(3)
                    if let preview = text.preview {
                        Text(preview).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickCursor()
            .accessibilityLabel("Open \(Self.kindLabel(item.kind)): \(text.title)")
            if item.link == nil { evidence(item.sourceRefs, inSheet: false) }
            actions(item)
        }
        .accessibilityElement(children: .contain)
    }

    /// Due, snoozed or how it ended; nil for an open item with no due time.
    private func when(_ item: AssistantItem) -> Text? {
        let due = AssistantModel.date(item.dueAt)
        return item.state == "snoozed" ? Text("Snoozed")
            : item.state == "failed" ? Text("Failed").foregroundColor(.red)
            : item.state == "completed" ? Text("Done")
            : item.state == "accepted" ? Text("Sent to Assistant")
            : due.map { Text("Due \($0.formatted(date: Calendar.current.isDateInToday($0) ? .omitted : .abbreviated, time: .shortened))")
                .foregroundColor($0 < .now ? .orange : nil) }
    }

    /// Kind, then due or snoozed, as separate words rather than one dotted string.
    private func meta(_ item: AssistantItem) -> some View {
        HStack(spacing: 10) {
            Text(Self.kindLabel(item.kind))
            if let when = when(item) { when }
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
        let snooze: () -> Void = { Task { await assistant.itemAction(item, .snooze(itemId: item.id, until: FixtureAssistantClient.instant(Date().addingTimeInterval(3600))), state: "snoozed") } }
        return HStack(spacing: 14) {
            if item.kind == "dispatch" {
                Button("Review…") { run(.reviewDispatch(itemId: item.id)) }.accessibilityLabel("Review agent task")
                    .foregroundStyle(Color.accentColor)
            } else {
                if ["proposed", "snoozed"].contains(item.state) {
                    Button { Task { await assistant.doIt(item) } } label: { Label("Do it", systemImage: "sparkles") }
                        .foregroundStyle(Color.accentColor)
                        .help("Hand this to the Assistant chat").accessibilityLabel("Have the Assistant do it")
                }
                Button { Task { await assistant.done(item) } } label: { Label("Done", systemImage: "checkmark") }
                    .accessibilityLabel("Mark done")
            }
            if let link = item.link, let url = URL(string: link), url.scheme?.hasPrefix("http") == true {
                Link(destination: url) { Label(TodayText.openLabel(link), systemImage: "arrow.up.right") }
                    .help(link)
            }
            Spacer(minLength: 0)
            Menu {
                if item.kind == "dispatch" { Button("Done") { Task { await assistant.done(item) } } }
                Button("Snooze for 1 hour", action: snooze)
                Button("Dismiss") { Task { await assistant.itemAction(item, .dismiss(itemId: item.id), state: "dismissed") } }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More actions")
        }
        .buttonStyle(.borderless).labelStyle(.titleAndIcon)
        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
        .clickCursor().disabled(assistant.pendingItems.contains(item.id))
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

    private func run(_ action: AssistantAction) { Task { await assistant.perform(action) } }
}

private func sessionRow<Actions: View>(_ title: String, detail: String, symbol: String, tint: Color,
                                       @ViewBuilder actions: () -> Actions) -> some View {
    HStack(alignment: .top, spacing: 10) {
        Image(systemName: symbol).foregroundStyle(tint).frame(width: 16).padding(.top, 2)
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
        }
        Spacer(minLength: 8)
        actions()
    }
    .padding(.vertical, 8)
}

private struct AssistantSessionUpdateRow: View {
    @Environment(AppModel.self) private var model
    let update: ChainHandoff
    let detail: Substring
    @State private var markingRead = false
    @State private var expanded = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            sessionRow(model.sessions.first { $0.id == update.source.sessionId }?.title
                       ?? model.chains[update.chainSlug]?.name ?? "Session update",
                       detail: String(detail), symbol: "checkmark.circle", tint: .green) {
                HStack(spacing: 6) {
                    Button { expanded.toggle() } label: { Image(systemName: expanded ? "chevron.up" : "chevron.down") }
                        .buttonStyle(.borderless).help(expanded ? "Hide details" : "Show details")
                        .accessibilityLabel(expanded ? "Hide details" : "Show details").clickCursor()
                    Button("Mark read") {
                        markingRead = true
                        failure = nil
                        Task {
                            defer { markingRead = false }
                            do { try await model.markSessionUpdateRead(update) }
                            catch { failure = error.localizedDescription }
                        }
                    }
                    .controlSize(.small).disabled(markingRead).clickCursor()
                }
            }
            if expanded {
                Text(String(detail)).font(.system(size: 12)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 26).padding(.bottom, 8)
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red).padding(.leading, 26) }
        }
    }
}

private extension View {
    /// A tint marks the column's state with a bar down the card's leading edge.
    func cardBackground(tint: Color? = nil) -> some View {
        background(RoundedRectangle(cornerRadius: 8).fill(Color.appPanelElevated))
            .overlay(alignment: .leading) {
                if let tint { UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8).fill(tint).frame(width: 3) }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.appHairline(0.07)))
    }
}

/// The trust gate's activity log, newest first: what the Assistant called and why it was allowed or denied.
struct AssistantActivityView: View {
    var assistant: AssistantModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Activity").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { Task { await assistant.loadActivity() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Reload").accessibilityLabel("Reload").clickCursor()
            }
            if let error = assistant.activityError {
                Text(error).font(.caption).foregroundStyle(.red)
            } else if assistant.activity.isEmpty {
                Text("No tool calls yet.").font(.caption).foregroundStyle(.secondary)
            }
            List(Array(assistant.activity.enumerated()), id: \.offset) { _, entry in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(AssistantModel.date(entry.at)?.formatted(date: .omitted, time: .shortened) ?? entry.at)
                            .monospacedDigit().foregroundStyle(.secondary)
                        Text(entry.decision == "allow" ? "Allowed" : "Denied")
                            .foregroundStyle(entry.decision == "allow" ? Color.secondary : Color.red)
                        Text(entry.tool).lineLimit(1)
                    }
                    .font(.caption)
                    Text(entry.summary).font(.system(size: 11, design: .monospaced)).lineLimit(2).textSelection(.enabled)
                    Text(entry.why).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .listStyle(.plain)
        }
        .padding(12)
        .frame(width: 440, height: 420)
        // Live while open: the task is cancelled when the popover closes.
        .task {
            while !Task.isCancelled {
                await assistant.loadActivity()
                await Nap.ms(3000)
            }
        }
    }
}
