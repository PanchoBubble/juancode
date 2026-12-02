import SwiftUI

struct AssistantViews: View {
    @Bindable var assistant: AssistantModel
    @State private var editing: AssistantMemory?
    @State private var editValue = ""
    @State private var forgetting: AssistantMemory?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Fixture assistant · local synthetic data only").font(.headline)
            Text("No live accounts scanned. Actions never send messages or start agents.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Refresh") { Task { await assistant.load() } }.disabled(assistant.busy)
                if assistant.busy { ProgressView().controlSize(.small) }
                if assistant.stale { Text("Stale plan · refresh may still return fixture data").foregroundStyle(.orange) }
            }
            if let error = assistant.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let notice = assistant.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            if assistant.snapshot == nil {
                Text(assistant.busy ? "Loading assistant…" : "Assistant unavailable. Refresh to retry.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch assistant.surface {
                        case .today: today
                        case .chat: chat
                        case .inbox: inbox
                        case .terminal: EmptyView()
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                if assistant.surface == .chat { compose }
            }
        }
        .padding(16)
        .task { if assistant.snapshot == nil { await assistant.load() } }
        .sheet(item: $editing) { memory in
            VStack(alignment: .leading, spacing: 16) {
                Text("Correct memory").font(.title2)
                Text("\(memory.subject) · \(memory.predicate)")
                TextField("Corrected value", text: $editValue, axis: .vertical)
                Text("Save replaces the local fixture value and marks it as your correction.").font(.caption)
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
            Text("Removes the local fixture memory value and its evidence references. Original messages and conversation history remain.")
        }
        .sheet(isPresented: Binding(get: { assistant.reviewingItemId != nil || assistant.openedItemId != nil },
            set: { if !$0 { assistant.reviewingItemId = nil; assistant.openedItemId = nil } })) {
            VStack(alignment: .leading, spacing: 16) {
                Text(assistant.reviewingItemId == nil ? "Assistant item · fixture" : "Review dispatch · fixture").font(.title2)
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
            Text("Today").font(.title2)
            if let brief = assistant.snapshot?.brief {
                Text("\(brief.localDate) · \(brief.timezone) · generated \(brief.generatedAt)").font(.caption)
            } else { Text("No plan yet.") }
            if assistant.orderedItems.isEmpty { Text("No planned work in this fixture.") }
            ForEach(Array(assistant.orderedItems.enumerated()), id: \.element.id) { index, item in
                card(item, position: index + 1)
            }
            Text("Source coverage").font(.headline)
            if assistant.snapshot?.brief?.coverage.isEmpty != false { Text("No source coverage available.") }
            ForEach(assistant.snapshot?.brief?.coverage ?? []) { coverage in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(coverage.sourceKind.capitalized) · \(coverage.accountId) · \(coverage.status)").font(.headline)
                    Text(coverage.scope)
                    Text(coverage.reason ?? "No additional coverage details")
                    Text("Last success: \(coverage.lastSuccessAt ?? "never")")
                    Text("Covered: \(coverage.coveredFrom ?? "unknown") → \(coverage.coveredTo ?? "unknown")")
                }.font(.caption).textSelection(.enabled)
            }
            memories
        }
    }

    private var inbox: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Assistant inbox").font(.title2)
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
                    if let url = URL(string: source.uri), ["https", "http"].contains(url.scheme) {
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
            TextField("Message the fixture assistant", text: $assistant.draft, axis: .vertical)
                .lineLimit(2...6)
            Button("Save message") { Task { await assistant.send() } }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(assistant.busy || assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
    private func run(_ action: AssistantAction) { Task { await assistant.perform(action) } }
}
