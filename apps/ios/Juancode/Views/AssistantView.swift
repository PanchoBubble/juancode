import SwiftUI

/// A full-height overlay keeps the terminal mounted at exactly the same size beneath it.
struct AssistantView: View {
    private let connectedModel: AssistantModel
    @State private var model: AssistantModel
    @State private var tab: Tab = .today
    @State private var path = NavigationPath()
    let close: () -> Void
    let access: (() -> Void)?
    let itemId: String?
    let linkError: String?

    enum Tab: String, CaseIterable { case today = "Today", inbox = "Inbox" }

    init(model: AssistantModel = AssistantModel(), close: @escaping () -> Void, access: (() -> Void)? = nil, itemId: String? = nil, linkError: String? = nil) {
        connectedModel = model
        _model = State(initialValue: model)
        self.close = close
        self.access = access; self.itemId = itemId; self.linkError = linkError
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let snapshot = model.snapshot {
                    Section {
                        Text(snapshot.macName).font(.headline)
                        if snapshot.synthetic {
                            Label("Synthetic preview · No Mac data", systemImage: "testtube.2")
                        }
                        if snapshot.availability != .available {
                            Label(snapshot.availability.title, systemImage: "exclamationmark.triangle")
                            Text(snapshot.availability.guidance)
                        }
                        if snapshot.availability == .available || snapshot.availability == .offline {
                            LabeledContent("Last updated") { Text(snapshot.updatedAt, format: .dateTime.month().day().hour().minute()) }
                            TimelineView(.periodic(from: .now, by: 30)) { context in
                                if context.date >= snapshot.staleAt || snapshot.availability == .offline {
                                    Text("Saved content is stale. Refresh before taking actions.")
                                }
                            }
                        }
                    }
                    if snapshot.availability == .available || snapshot.availability == .offline {
                        if !snapshot.sourceHealth.isEmpty {
                            Section("Source health") {
                                ForEach(snapshot.sourceHealth, id: \.self) { Text($0) }
                                Text("Manage sources on your Mac.").foregroundStyle(.secondary)
                            }
                        }
                        if !snapshot.approvals.isEmpty { approvals(snapshot) }
                        if tab == .today { today(snapshot) } else { inbox(snapshot) }
                    } else if !snapshot.synthetic {
                        Section {
                            Button("Explore synthetic example") { preview() }
                                .frame(minHeight: 44)
                        }
                    }
                } else if model.busy {
                    ProgressView("Loading Assistant")
                }
                if let linkError { Section("Receipt") { Text(linkError) } }
                if let error = model.error {
                    Section("Could not update Assistant") { Text(error).accessibilityAddTraits(.updatesFrequently) }
                }
                if model.pendingRequest != nil {
                    Section {
                        Text("An action is unresolved. Reconnect to the same Mac before retrying.")
                        Button("Retry unresolved action") { Task { await model.retryPending() } }
                            .frame(minHeight: 44)
                            .disabled(model.busy || model.snapshot?.canAct(at: .now) != true)
                    }
                }
            }
            .safeAreaInset(edge: .top) {
                Picker("Assistant view", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).padding().background(.background)
            }
            .navigationTitle("Assistant")
            .toolbar {
                if let access {
                    ToolbarItem(placement: .topBarTrailing) { Button("Access", systemImage: "key", action: access) }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close", systemImage: "xmark", action: close)
                        .accessibilityLabel("Close Assistant").keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if model.snapshot?.synthetic == true {
                        Menu("Examples", systemImage: "testtube.2") {
                            Button("Today and Inbox") { preview() }
                            Button("Empty") { preview(empty: true) }
                            Button("Stale") { preview(stale: true) }
                            ForEach(AssistantSnapshot.Availability.allCases.filter { $0 != .available }, id: \.self) { state in
                                Button(state.title) { preview(availability: state) }
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                        .disabled(model.busy)
                }
            }
            .navigationDestination(for: String.self) { id in AssistantItemView(model: model, itemId: id) }
            .refreshable { await model.refresh() }
        }
        .background(.background)
        .accessibilityAction(.escape, close)
        .task(id: ObjectIdentifier(model)) { await model.refresh(); if let itemId { path.append(itemId) } }
        .onChange(of: itemId) { _, id in
            path = NavigationPath()
            if let id { model = connectedModel; path.append(id) }
        }
    }

    @ViewBuilder private func approvals(_ snapshot: AssistantSnapshot) -> some View {
        Section {
            ForEach(snapshot.approvals) { approval in
                VStack(alignment: .leading, spacing: 8) {
                    Text(approval.tool).font(.headline)
                    Text(approval.summary).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(4)
                    HStack {
                        Button("Approve") { Task { await model.answer(approval, approve: true) } }
                            .buttonStyle(.borderedProminent)
                        Button("Deny", role: .destructive) { Task { await model.answer(approval, approve: false) } }
                            .buttonStyle(.bordered)
                    }
                    .frame(minHeight: 44)
                    .disabled(model.busy || !snapshot.canAct(at: .now))
                }.padding(.vertical, 4)
            }
        } header: { Text("Needs approval") } footer: {
            Text("Approves this exact call once. Always-allow rules are set on your Mac.")
        }
    }

    @ViewBuilder private func today(_ snapshot: AssistantSnapshot) -> some View {
        Section("Saved plan") {
            if let plan = snapshot.plan { Text(plan).textSelection(.enabled) }
            else { Text("No saved plan yet. Create a plan on your Mac.") }
        }
        Section("Today") {
            let items = snapshot.todayItemIds.compactMap { id in snapshot.visibleItems.first { $0.id == id } }
            if items.isEmpty { Text("Nothing due today.") }
            ForEach(items) { item in itemLink(item) }
        }
    }

    @ViewBuilder private func inbox(_ snapshot: AssistantSnapshot) -> some View {
        Section("Actionable") {
            let items = snapshot.visibleItems.filter { $0.state == .pending }
            if items.isEmpty { Text("Your inbox is empty. No actions are waiting.") }
            ForEach(items) { item in itemLink(item) }
        }
        Section("Snoozed") {
            let items = snapshot.visibleItems.filter { $0.state == .snoozed }
            if items.isEmpty { Text("No snoozed items.") }
            ForEach(items) { item in itemLink(item) }
        }
    }

    private func itemLink(_ item: AssistantItem) -> some View {
        NavigationLink(value: item.id) {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title).font(.headline)
                AssistantItemTiming(item: item)
                if !item.whyNow.isEmpty { Text(item.whyNow).foregroundStyle(.secondary) }
                Text("Open").font(.body)
            }.padding(.vertical, 4)
        }
        .accessibilityHint("Opens Assistant item details")
    }

    private func preview(availability: AssistantSnapshot.Availability = .available, empty: Bool = false, stale: Bool = false) {
        path = NavigationPath()
        model = AssistantModel(service: FixtureAssistantService(availability: availability, empty: empty, stale: stale))
    }
}

private struct AssistantItemTiming: View {
    let item: AssistantItem
    var body: some View {
        Text("Status: \(item.state.rawValue)")
        if let due = item.dueAt {
            LabeledContent("Due") { Text(due, format: .dateTime.month().day().hour().minute()) }
        } else { Text("No due time") }
        if let until = item.snoozedUntil {
            LabeledContent("Snoozed until") { Text(until, format: .dateTime.month().day().hour().minute()) }
        }
    }
}

private struct AssistantItemView: View {
    let model: AssistantModel
    let itemId: String
    @State private var confirmingDismiss = false
    @State private var dismissItem: AssistantItem?

    var body: some View {
        List {
            if let snapshot = model.snapshot,
               let item = snapshot.items.first(where: { $0.id == itemId }) {
                Section {
                    Text(snapshot.macName).font(.subheadline)
                    if snapshot.synthetic { Text("Synthetic preview · No Mac data") }
                    Text(item.title).font(.title2).accessibilityAddTraits(.isHeader)
                    AssistantItemTiming(item: item)
                }
                if !item.whyNow.isEmpty { Section("Why now") { Text(item.whyNow).textSelection(.enabled) } }
                Section("Shared evidence") {
                    if item.sharedEvidence.isEmpty { Text("No evidence was shared with this phone.") }
                    ForEach(item.sharedEvidence, id: \.self) { Text($0).textSelection(.enabled) }
                }
                if item.proposal != nil || item.canReview {
                    Section {
                        NavigationLink("Review proposal") { AssistantProposalView(model: model, itemId: itemId) }
                        Text("Read-only. Execution approval is available on your Mac.").foregroundStyle(.secondary)
                    }
                }
                Section {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        let actionable = snapshot.canAct(at: context.date) && !model.busy && model.pendingRequest == nil
                            && (item.state == .pending || item.state == .snoozed)
                        VStack(alignment: .leading, spacing: 8) {
                            Button("Snooze 1 hour") { Task { await model.act(.snooze, on: item) } }
                                .frame(minHeight: 44).disabled(!item.actions.contains(.snooze))
                            Button("Mark done") { Task { await model.act(.done, on: item) } }
                                .frame(minHeight: 44).disabled(!item.actions.contains(.done))
                            Button("Dismiss…", role: .destructive) { dismissItem = item; confirmingDismiss = true }
                                .frame(minHeight: 44).disabled(!item.actions.contains(.dismiss))
                        }.disabled(!actionable)
                        if !snapshot.canAct(at: context.date) {
                            Text("Actions paused. Reconnect and refresh this Mac's saved content.")
                        }
                    }
                    Text("Mark done completes this Assistant item. It does not perform the proposed work.")
                        .foregroundStyle(.secondary)
                }
                if model.pendingRequest != nil {
                    Section {
                        Button("Retry unresolved action") { Task { await model.retryPending() } }
                            .frame(minHeight: 44)
                            .disabled(model.busy || !snapshot.canAct(at: .now))
                    }
                }
                if let error = model.error { Section("Action not confirmed") { Text(error) } }
            } else {
                ContentUnavailableView("Item unavailable", systemImage: "tray",
                                       description: Text("Return to Inbox and refresh. This update may no longer be current."))
            }
        }
        .navigationTitle("Item").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Dismiss this Assistant item?", isPresented: $confirmingDismiss, titleVisibility: .visible) {
            Button("Dismiss item", role: .destructive) {
                if let item = dismissItem {
                    Task { await model.act(.dismiss, on: item) }
                }
            }
        }
    }
}

private struct AssistantProposalView: View {
    let model: AssistantModel
    let itemId: String
    var body: some View {
        List {
            if let snapshot = model.snapshot,
               let item = snapshot.items.first(where: { $0.id == itemId }) {
                Section("Read-only proposal") {
                    Text(snapshot.macName)
                    Text(item.title).font(.headline)
                    Text(item.proposal ?? "Proposal details are available on the originating Mac. This phone receives only the minimized item projection.").textSelection(.enabled)
                }
                Section { Text("No agent has been started. Review and confirm execution on your Mac.") }
            } else {
                Text("This proposal is no longer available. Return to Inbox and refresh.")
            }
        }.navigationTitle("Review proposal").navigationBarTitleDisplayMode(.inline)
    }
}
