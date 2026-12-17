import AppKit
@preconcurrency import ApplicationServices
import SwiftUI
import JuancodeCore
import JuancodeClient
import JuancodeDesktop
import Darwin

/// A window is retained by AX identity and a unique PID/bounds CG correspondence.
/// Ambiguous overlapping windows fail closed; titles only describe the local choice.
private final class ConsentWindow: DesktopControlAXWindow, DesktopControlCaptureWindow, @unchecked Sendable {
    var captureIdentity: DesktopCaptureIdentity { .init(windowID: number, pid: process.pid, bounds: bounds) }
    var axRoot: any DesktopControlAXNode { DesktopSystemAXNode(element) }
    let label: String
    let element: AXUIElement
    let process: DesktopProcessIdentity
    let number: CGWindowID
    let bounds: CGRect

    init(element: AXUIElement, process: DesktopProcessIdentity, number: CGWindowID,
         bounds: CGRect, label: String) {
        self.element = element; self.process = process; self.number = number
        self.bounds = bounds; self.label = label
    }

    static func rect(_ element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?; var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size, CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero; var dimensions = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &dimensions) else { return nil }
        return CGRect(origin: point, size: dimensions)
    }

    static func cgMatches(pid: Int32, bounds: CGRect) -> [[String: Any]] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.filter {
            guard ($0[kCGWindowOwnerPID as String] as? Int32) == pid,
                  ($0[kCGWindowLayer as String] as? Int) == 0,
                  let dict = $0[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict) else { return false }
            return rect == bounds
        }
    }

    func validate() throws {
        guard AXIsProcessTrusted(), try DesktopSystemProcesses().process(process.pid) == process,
              Self.rect(element) == bounds else { throw DesktopControlError.denied }
        let matches = Self.cgMatches(pid: process.pid, bounds: bounds)
        guard matches.count == 1, matches[0][kCGWindowNumber as String] as? CGWindowID == number else {
            throw DesktopControlError.denied
        }
        var windows: CFTypeRef?
        let app = AXUIElementCreateApplication(process.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
              let windows = windows as? [AXUIElement], windows.filter({ CFEqual($0, element) }).count == 1 else {
            throw DesktopControlError.denied
        }
    }

    func validateForOperation() throws {
        try validate()
        let app = AXUIElementCreateApplication(process.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var frontmost: CFTypeRef?; var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &frontmost) == .success,
              (frontmost as? Bool) == true,
              AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFEqual(focused, element) else { throw DesktopControlError.denied }
    }

    @MainActor static func choices() -> [ConsentWindow] {
        guard AXIsProcessTrusted() else { return [] }
        var result: [ConsentWindow] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != getpid() {
            guard let process = try? DesktopSystemProcesses().process(app.processIdentifier) else { continue }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.2)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &value) == .success,
                  let windows = value as? [AXUIElement], windows.count <= 128 else { continue }
            for window in windows {
                AXUIElementSetMessagingTimeout(window, 0.2)
                guard let rect = rect(window), rect.width > 0, rect.height > 0 else { continue }
                let matches = cgMatches(pid: process.pid, bounds: rect)
                guard matches.count == 1, let number = matches[0][kCGWindowNumber as String] as? CGWindowID else { continue }
                var title: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title)
                result.append(ConsentWindow(element: window, process: process, number: number, bounds: rect,
                    label: "\(app.localizedName ?? "Application") — \((title as? String ?? "Untitled").prefix(200)) [\(number)]"))
            }
        }
        return result
    }
}

private final class ConsentEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true
    func end() { lock.withLock { live = false } }
    var active: Bool { lock.withLock { live } }
}

@MainActor @Observable
final class DesktopControlConsent {
    let grant = DesktopControlGrant(backend: DesktopControlCapture())
    var status = "Desktop control is off"
    var contexts: [DesktopAuthenticatedContext] = []
    fileprivate var windows: [ConsentWindow] = []
    private var ipc: DesktopControlIPC?
    private var proof: Int32 = -1
    private var lifetimeTimer: DispatchSourceTimer?
    private var unsubscribe: (@Sendable () -> Void)?
    private var epoch: ConsentEpoch?
    private var termination: NSObjectProtocol?

    func start(model: AppModel) {
        if epoch?.active == false { stop() }
        guard ipc == nil, model.coreSelection.remoteHost == nil,
              let core = model.core as? RustCoreClient, core.isConnected,
              let daemon = core.info.daemon else { status = "Local verified daemon required"; return }
        do {
            // Same locally configured binary used by juancoded.sh; no caller metadata fallback.
            let executable = ProcessInfo.processInfo.environment["JUANCODE_JUANCODED_BIN"]
                ?? WorktreeSweeper.locate()?.mainCheckout.appending("/apps/juancoded/target/" + (ProcessInfo.processInfo.environment["JUANCODE_CONFIG"] ?? "debug") + "/juancoded")
            guard let executable else { throw DesktopControlError.denied }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw DesktopControlError.unavailable }
            proof = fd
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array((NSHomeDirectory() + "/.juancode/juancoded.sock").utf8)
            guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw DesktopControlError.denied }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes + [0]) }
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard connected == 0 else { throw DesktopControlError.unavailable }
            let epoch = ConsentEpoch(); self.epoch = epoch
            let grant = grant
            unsubscribe = core.onConnectionChange { up, _ in
                if !up { epoch.end(); grant.revoke() }
            }
            let identity = try DesktopControlIdentity(daemonSocket: fd, metadata: daemon, expectedExecutable: executable,
                connected: { epoch.active && core.isConnected }, sessions: { core.sessions() })
            let listener = DesktopControlIPC(identity: identity, handler: { await grant.handle($0) },
                invalidate: { grant.invalidate($0, reason: $1) })
            try listener.start()
            ipc = listener
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "juancode.desktop-consent.lifetime"))
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { grant.validateOwner() }
            timer.resume(); lifetimeTimer = timer
            termination = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.stop() } }
            status = "Waiting for a verified local Claude connection"
        } catch { stop(); status = "Desktop control unavailable: \(error as? DesktopControlError ?? .denied)" }
    }

    func refresh() {
        grant.validateOwner()
        contexts = ipc?.consentContexts() ?? []
        if contexts.isEmpty { grant.revoke() }
        windows = ConsentWindow.choices()
    }

    fileprivate func approve(context: DesktopAuthenticatedContext, window: ConsentWindow) {
        do {
            guard let ipc else { throw DesktopControlError.denied }
            try grant.approve(context, window: window) { [weak ipc] in
                guard let ipc else { throw DesktopControlError.denied }
                try ipc.revalidateConsent(context)
            }
            status = "Approved; observation and input backend unavailable"
        } catch { status = "Approval denied" }
    }

    func revoke() { grant.revoke(); ipc?.revoke(); status = "Revoked — explicit approval required" }
    func stop() {
        lifetimeTimer?.cancel(); lifetimeTimer = nil
        epoch?.end(); grant.revoke(); ipc?.stop(); ipc = nil
        unsubscribe?(); unsubscribe = nil
        if proof >= 0 { Darwin.close(proof); proof = -1 }
        if let termination { NotificationCenter.default.removeObserver(termination) }; termination = nil
    }
}

struct DesktopControlConsentView: View {
    let model: AppModel
    @State private var consent = DesktopControlConsent()
    @State private var session = 0
    @State private var window = 0
    var body: some View {
        VStack(alignment: .leading) {
            Text("Local desktop control").font(.headline)
            Text(consent.grant.ownerLabel ?? consent.status).textSelection(.enabled)
            Button("Revoke desktop control") { consent.revoke() }
            Button("Enable local consent listener") { consent.start(model: model); consent.refresh() }
            Button("Request Accessibility permission") {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
            Button("Refresh verified sessions and windows") { consent.refresh(); session = 0; window = 0 }
            Picker("Exact session and connection", selection: $session) {
                ForEach(consent.contexts.indices, id: \.self) { i in
                    Text("\(consent.contexts[i].sessionID) · \(consent.contexts[i].connectionID.uuidString)").tag(i)
                }
            }
            Picker("Exact Mac window", selection: $window) {
                ForEach(consent.windows.indices, id: \.self) { i in Text(consent.windows[i].label).tag(i) }
            }
            Button("Approve selected session and window") {
                guard consent.contexts.indices.contains(session), consent.windows.indices.contains(window) else { return }
                consent.approve(context: consent.contexts[session], window: consent.windows[window])
            }.disabled(consent.grant.ownerLabel != nil || consent.contexts.isEmpty || consent.windows.isEmpty)
            Text("One owner. Revoke before replacing. No automatic regrant. Input is unavailable in this release.").font(.caption)
        }.padding().frame(width: 520)
        .task {
            while !Task.isCancelled {
                consent.grant.validateOwner()
                if let owner = consent.grant.ownerLabel { consent.status = owner }
                else if consent.status.contains(" — ") { consent.status = "Grant ended — explicit approval required" }
                await Nap.ms(250)
            }
        }
    }
}

@MainActor enum DesktopConsentPanel {
    private static var panel: NSWindow?
    static func show(model: AppModel) {
        if let panel { panel.makeKeyAndOrderFront(nil); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 420),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Desktop control consent"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: DesktopControlConsentView(model: model))
        panel = window
        window.center(); window.makeKeyAndOrderFront(nil)
    }
}
