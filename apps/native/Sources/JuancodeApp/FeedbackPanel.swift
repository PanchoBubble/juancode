import AppKit
import SwiftUI
import UniformTypeIdentifiers
import JuancodeClient
import JuancodeCore
import JuancodeDesktop

/// Bottom-right floating feedback button + counter badge (`juancode-w5cn`).
/// Owns its own item state so it never re-renders on terminal/session churn.
struct FeedbackCornerButton: View {
    @State private var items: [FeedbackItem] = []
    @State private var loadError: String?
    @State private var draft = ""
    @State private var attachments: [URL] = []
    @State private var showing = false
    @State private var hovering = false
    private let store = FeedbackStore()

    private var pendingCount: Int { items.reduce(0) { $0 + ($1.isPending ? 1 : 0) } }

    var body: some View {
        Button {
            LocalAnalytics.track("feedback.toggle")
            showing.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: pendingCount > 0 ? "megaphone.fill" : "megaphone")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(pendingCount > 0 ? .orange : .secondary)
                if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, pendingCount > 0 ? 9 : 8)
            .frame(height: 28)
            .background(
                Capsule()
                    .fill(Color.appPanelElevated.opacity(hovering || showing ? 0.98 : 0.88))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        pendingCount > 0
                            ? Color.orange.opacity(hovering || showing ? 0.65 : 0.4)
                            : Color.appHairline(hovering || showing ? 0.3 : 0.18),
                        lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(0.28), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .onHover { hovering = $0 }
        .help(pendingCount == 0
              ? "File juancode feedback"
              : "\(pendingCount) juancode feedback \(pendingCount == 1 ? "item" : "items") queued")
        .accessibilityLabel(pendingCount == 0
                            ? "Feedback"
                            : "Feedback, \(pendingCount) queued")
        .popover(isPresented: $showing, arrowEdge: .top) {
            FeedbackPanelView(
                items: $items,
                draft: $draft,
                attachments: $attachments,
                loadError: $loadError,
                store: store,
                close: { showing = false }
            )
            .fixesPopoverFirstClick(survivesAppSwitch: true, requiresExplicitDismissal: true)
        }
        .padding(.trailing, 14)
        .padding(.bottom, 14)
        .onAppear { reload() }
    }

    private func reload() {
        do {
            items = try store.load()
            loadError = nil
        } catch {
            loadError = "Couldn't read feedback.json: \(error.localizedDescription)"
        }
    }
}

private struct FeedbackPanelView: View {
    @Environment(AppModel.self) private var model
    @Binding var items: [FeedbackItem]
    @Binding var draft: String
    @Binding var attachments: [URL]
    @Binding var loadError: String?
    let store: FeedbackStore
    let close: () -> Void

    @AppStorage("feedback.provider") private var providerRaw = ProviderId.claude.rawValue
    @AppStorage("feedback.projectPath") private var projectOverride = ""
    @State private var dropTargeted = false
    @State private var showDispatched = false
    @State private var dispatching = false
    @State private var error: String?
    /// Reused across retries of the exact same pending batch + provider.
    @State private var retryKey: (signature: String, key: String)?
    @State private var pasteMonitor: Any?
    @FocusState private var composerFocused: Bool

    private var provider: ProviderId {
        ProviderId(rawValue: providerRaw) ?? .claude
    }

    private var pending: [FeedbackItem] {
        items.filter(\.isPending).sorted { $0.createdAt > $1.createdAt }
    }

    private var dispatched: [FeedbackItem] {
        items.filter { !$0.isPending }.sorted { ($0.dispatchedAt ?? $0.createdAt) > ($1.dispatchedAt ?? $1.createdAt) }
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canAdd: Bool {
        loadError == nil && (!trimmedDraft.isEmpty || !attachments.isEmpty)
    }

    private var resolvedProject: String? {
        FeedbackDispatch.resolveProjectPath(
            override: projectOverride,
            stampRoot: AppBuildStamp.current?.sourceRoot,
            knownRoots: Array(Set(model.sessions.map(model.repoRoot(forSession:))))
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let loadError {
                Text(loadError)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            composer
            Divider()
            itemList
            if !dispatched.isEmpty {
                dispatchedSection
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 390)
        .dropDestination(for: URL.self) { urls, _ in
            let before = attachments.count
            attachments = AssistantChatView.adding(urls, to: attachments)
            return attachments.count > before
        } isTargeted: { dropTargeted = $0 }
        .overlay { if dropTargeted { AssistantChatView.dropOverlay("Drop screenshots or files") } }
        .onAppear {
            composerFocused = true
            installPasteMonitor()
        }
        .onDisappear { removePasteMonitor() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "megaphone.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
            Text("Juancode Feedback")
                .font(.system(size: 13, weight: .semibold))
            if !pending.isEmpty {
                Text("\(pending.count) queued")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.16), in: Capsule())
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close feedback")
            .help("Close feedback (keeps draft)")
            .clickCursor()
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !attachments.isEmpty {
                AttachmentChips(urls: $attachments)
            }
            TextField("File a bug, friction, or improvement…", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(2...5)
                .focused($composerFocused)
                .multilineSubmit(addItem)
                .disabled(loadError != nil)
            HStack(spacing: 8) {
                Button(action: pickFiles) {
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Attach screenshots or files (or paste with ⌘V / drag & drop)")
                .accessibilityLabel("Attach screenshots or files")
                .disabled(loadError != nil)
                .clickCursor()
                Text("Return to add · ⌘V image")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Add", action: addItem)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canAdd)
                    .clickCursor()
            }
        }
        .padding(8)
        .background(Color.appPanel, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(composerFocused ? Color.accentColor.opacity(0.75) : Color.appHairline(0.2))
        )
    }

    @ViewBuilder
    private var itemList: some View {
        if pending.isEmpty {
            Text("No feedback queued. Drop notes or screenshots here as you use juancode, then click Fix to dispatch an orchestrator.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(pending) { item in
                        FeedbackItemRow(
                            item: item,
                            onDelete: { deleteItem(item) },
                            onOpenSession: nil
                        )
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 220)
        }
    }

    private var dispatchedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    showDispatched.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showDispatched ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Dispatched (\(dispatched.count))")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .clickCursor()
                Spacer()
                Button("Clear") { clearDispatched() }
                    .font(.system(size: 10.5))
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .clickCursor()
            }
            if showDispatched {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(dispatched) { item in
                            FeedbackItemRow(
                                item: item,
                                onDelete: { deleteItem(item) },
                                onOpenSession: item.dispatchedSessionId.map { id in
                                    {
                                        model.revealSession(id)
                                        close()
                                    }
                                }
                            )
                        }
                    }
                }
                .frame(maxHeight: 110)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if resolvedProject == nil {
                HStack(spacing: 6) {
                    Image(systemName: "folder.badge.questionmark")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text("Locate your juancode checkout to dispatch Fix.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…", action: pickProjectFolder)
                        .controlSize(.small)
                        .clickCursor()
                }
            }
            if let error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Picker("Provider", selection: Binding(
                    get: { provider },
                    set: { providerRaw = $0.rawValue }
                )) {
                    ForEach(ProviderId.pickable, id: \.self) { p in
                        Text(Providers.spec(for: p).label).tag(p)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 145)
                .disabled(dispatching)
                .help("Provider for the /o orchestrator session")

                Spacer()

                Button(action: dispatchFix) {
                    if dispatching {
                        Text("Dispatching…")
                    } else if pending.isEmpty {
                        Text("Fix")
                    } else {
                        Text("Fix \(pending.count)")
                    }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(pending.isEmpty || dispatching || resolvedProject == nil || loadError != nil)
                .help("Dispatch an /o orchestrator to triage and fix queued feedback")
                .clickCursor()
            }
        }
    }

    // MARK: - Actions

    private func addItem() {
        guard canAdd else { return }
        let item = FeedbackItem(
            text: trimmedDraft,
            attachments: attachments.map(\.path)
        )
        var next = items
        next.append(item)
        guard persist(next) else { return }
        draft = ""
        attachments = []
        error = nil
        composerFocused = true
    }

    private func deleteItem(_ item: FeedbackItem) {
        let next = items.filter { $0.id != item.id }
        guard persist(next) else { return }
        store.removeManagedAttachments(for: item)
    }

    private func clearDispatched() {
        let gone = dispatched
        let next = items.filter(\.isPending)
        guard persist(next) else { return }
        for item in gone { store.removeManagedAttachments(for: item) }
        showDispatched = false
    }

    @discardableResult
    private func persist(_ next: [FeedbackItem]) -> Bool {
        do {
            try store.save(next)
            items = next
            return true
        } catch {
            self.error = "Couldn't save feedback: \(error.localizedDescription)"
            return false
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .item]
        guard panel.runModal() == .OK else { return }
        attachments = AssistantChatView.adding(panel.urls, to: attachments)
    }

    private func pickProjectFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Select your juancode repository folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        projectOverride = url.path
    }

    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard composerFocused,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v" else { return event }
            let files = pastedFiles(from: .general)
            guard !files.isEmpty else { return event }
            attachments = AssistantChatView.adding(files, to: attachments)
            return nil
        }
    }

    private func removePasteMonitor() {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
        pasteMonitor = nil
    }

    private func pastedFiles(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return urls }
        guard let image = NSImage(pasteboard: pasteboard),
              let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]),
              let saved = try? store.savePastedImage(png) else { return [] }
        return [saved]
    }

    private func dispatchFix() {
        let batch = pending
        guard !batch.isEmpty,
              let project = resolvedProject,
              let url = URL(string: "\(SessionHandoff.sidecarBase)/api/dispatch") else { return }

        let chosenProvider = provider
        let signature = chosenProvider.rawValue + ":" + batch.map(\.id).sorted().joined(separator: ",")
        let idempotencyKey: String
        if let existing = retryKey, existing.signature == signature {
            idempotencyKey = existing.key
        } else {
            let fresh = UUID().uuidString.lowercased()
            retryKey = (signature, fresh)
            idempotencyKey = fresh
        }

        let body = FeedbackDispatch.requestBody(
            project: project,
            provider: chosenProvider,
            items: batch,
            idempotencyKey: idempotencyKey
        )
        var request = SessionHandoff.sidecarRequest(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 30

        dispatching = true
        error = nil
        let batchIds = Set(batch.map(\.id))
        LocalAnalytics.track("feedback.dispatchFix")

        Task { @MainActor in
            defer { dispatching = false }
            let data: Data
            do {
                (data, _) = try await URLSession.shared.data(for: request)
            } catch {
                self.error = "The Oracle sidecar at \(SessionHandoff.sidecarBase) didn't answer "
                    + "(\(error.localizedDescription)). Start it with `pnpm dev:oracle` and retry."
                return
            }
            let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let sessionId = (reply?["sessionId"] ?? reply?["conflictingSessionId"]) as? String
            if reply?["ok"] as? Bool == true || sessionId != nil {
                var next = items
                FeedbackStore.markDispatched(batchIds, sessionId: sessionId, in: &next)
                persist(next)
                retryKey = nil
                if let sessionId {
                    model.revealDispatchedSessionOnMap(sessionId)
                    close()
                } else {
                    model.errorMessage = (reply?["message"] as? String) ?? "Feedback orchestrator queued."
                    close()
                }
                return
            }
            self.error = (reply?["error"] as? String) ?? String(decoding: data, as: UTF8.self)
        }
    }
}

private struct FeedbackItemRow: View {
    let item: FeedbackItem
    let onDelete: () -> Void
    let onOpenSession: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                Text(item.text.isEmpty ? "(attachment only)" : item.text)
                    .font(.system(size: 12))
                    .foregroundStyle(item.isPending ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                if let onOpenSession {
                    Button(action: onOpenSession) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Open orchestrator session")
                    .clickCursor()
                }
                Button(action: onDelete) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .opacity(hovering ? 1 : 0.45)
                .help("Remove feedback item")
                .accessibilityLabel("Remove feedback item")
                .clickCursor()
            }
            if !item.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(item.attachments, id: \.self) { path in
                            let url = URL(fileURLWithPath: path)
                            Button { NSWorkspace.shared.open(url) } label: {
                                HStack(spacing: 4) {
                                    if let thumb = AttachmentChips.thumbnail(url) {
                                        Image(nsImage: thumb).resizable().scaledToFill()
                                            .frame(width: 24, height: 24)
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                    } else {
                                        Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                                            .resizable().frame(width: 14, height: 14)
                                    }
                                    Text(url.lastPathComponent)
                                        .font(.system(size: 10.5))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color.appDivider.opacity(0.45), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .clickCursor()
                        }
                    }
                }
            }
            Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.appPanel.opacity(item.isPending ? 0.85 : 0.45), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.appHairline(0.12)))
        .onHover { hovering = $0 }
    }
}
