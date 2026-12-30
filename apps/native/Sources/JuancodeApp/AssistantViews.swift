import SwiftUI
import JuancodeCore

/// Settings > Assistant: what the assistant reads and keeps.
struct AssistantViews: View {
    @Bindable var assistant: AssistantModel
    @State private var editing: AssistantMemory?
    @State private var editValue = ""
    @State private var forgetting: AssistantMemory?
    @AppStorage("assistant.sampleData") private var sampleData = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) { settingsContent }
        .task { if assistant.snapshot == nil { await assistant.load() } }
        // Memories are not on the snapshot: reread while Settings shows them.
        .task(id: assistant.fixtureMode) {
            while !Task.isCancelled {
                await assistant.loadMemories()
                await Nap.ms(15000)
            }
        }
        // Sample data is a Settings switch; the dock follows it whenever it is shown.
        .task(id: sampleData) {
            while assistant.busy, !Task.isCancelled { await Nap.ms(200) }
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
    }

    @ViewBuilder private var settingsContent: some View {
        AssistantSourcesView(assistant: assistant)
        if !assistant.fixtureMode { section("Morning plan") { morningPlan } }
        section("Memory", count: activeMemories.isEmpty ? nil : activeMemories.count) { memories }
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

    private var activeMemories: [AssistantMemory] { assistant.memoryList?.memories.filter { $0.state != "forgotten" } ?? [] }

    private var memories: some View {
        // Thousands of rows: lazy so only visible ones are built, and the source index is built once, not per row.
        let active = activeMemories
        let sources = AssistantEvidence.index(assistant.memoryList?.sources)
        return LazyVStack(alignment: .leading, spacing: 0) {
            if let error = assistant.memoriesError {
                Text(error).font(.caption).foregroundStyle(.red)
            } else if active.isEmpty {
                Text(assistant.memoryList == nil ? "Loading…" : "The assistant hasn't remembered anything yet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(active.enumerated()), id: \.element.id) { index, memory in
                if index > 0 { Rectangle().fill(Color.appHairline(0.08)).frame(height: 1) }
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(memory.subject), \(memory.predicate): \(memory.value)")
                            .font(.system(size: 13)).textSelection(.enabled)
                        Text(memory.ownerOverride ? "You corrected this" : "From your sources")
                            .font(.caption).foregroundStyle(.secondary)
                        AssistantEvidence(assistant: assistant, sources: sources, refs: memory.sourceRefs, inSheet: false)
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

    private func run(_ action: AssistantAction) { Task { await assistant.perform(action) } }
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

/// Where it came from, as small links named after the source; the cited excerpt is the tooltip.
/// In a sheet a source the snapshot no longer carries is mentioned; in a row it is skipped.
struct AssistantEvidence: View {
    var assistant: AssistantModel
    /// `index(sources)`, built once by the caller: a per-row scan of the sources is O(rows x sources).
    var sources: [AssistantSourceRef: AssistantSource]
    var refs: [AssistantSourceRef]
    var inSheet: Bool

    static func index(_ sources: [AssistantSource]?) -> [AssistantSourceRef: AssistantSource] {
        Dictionary((sources ?? []).map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        let found = refs.map { ref in (ref, sources[ref]) }
        HStack(spacing: 10) {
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
}

extension AssistantViews {
    /// Due, snoozed or how it ended; nil for an open item with no due time.
    static func when(_ item: AssistantItem) -> Text? {
        let due = AssistantModel.date(item.dueAt)
        return item.state == "snoozed" ? Text("Snoozed")
            : item.state == "failed" ? Text("Failed").foregroundColor(.red)
            : item.state == "completed" ? Text("Done")
            : item.state == "accepted" ? Text("Sent to Assistant")
            : due.map { Text("Due \($0.formatted(date: Calendar.current.isDateInToday($0) ? .omitted : .abbreviated, time: .shortened))")
                .foregroundColor($0 < .now ? .orange : nil) }
    }

    /// Kind, then due or snoozed, as separate words rather than one dotted string.
    static func meta(_ item: AssistantItem) -> some View {
        HStack(spacing: 10) {
            Text(Self.kindLabel(item.kind))
            if let when = Self.when(item) { when }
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
}

/// One assistant item's details: `perform(.open)` / `.reviewDispatch` or a notification click
/// set the id; BriefChatView hosts the sheet.
extension View {
    func assistantItemSheet(_ assistant: AssistantModel, floating: Bool) -> some View {
        sheet(isPresented: Binding(get: {
            guard assistant.reviewingItemId != nil || assistant.openedItemId != nil else { return false }
            // Both panels observe the same item. Only the requesting window presents it.
            let window = NSApp.keyWindow
            return ((window?.sheetParent ?? window) is AssistantWindow) == floating
        }, set: { if !$0 { assistant.reviewingItemId = nil; assistant.openedItemId = nil } })) {
            let item = assistant.snapshot?.items.first(where: { $0.id == (assistant.reviewingItemId ?? assistant.openedItemId) })
            VStack(alignment: .leading, spacing: 16) {
                Text(assistant.reviewingItemId != nil ? "Review agent task" : item.map { AssistantViews.kindLabel($0.kind) } ?? "Item")
                    .font(.title3.weight(.semibold))
                if let item {
                    Text(item.headline).textSelection(.enabled).help(item.id)
                    if let body = item.body { Text(body).textSelection(.enabled) }
                    if let link = item.link, let url = URL(string: link), url.scheme?.hasPrefix("http") == true {
                        Link(TodayText.openLabel(link), destination: url).help(link)
                    }
                    AssistantViews.meta(item)
                    AssistantEvidence(assistant: assistant, sources: AssistantEvidence.index(assistant.snapshot?.sources), refs: item.sourceRefs, inSheet: true)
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
}
