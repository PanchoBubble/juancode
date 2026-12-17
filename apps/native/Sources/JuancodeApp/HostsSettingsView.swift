// Settings → Hosts (juancode-5gf0): drive another Mac's juancode over Tailscale, the
// way the iOS app does. Paste the link from that Mac's Settings → Phone → Copy pairing
// link. One app instance: switching saves the choice and relaunches, because the
// :4280 relay and the local data files cannot be shared by two.

import AppKit
import JuancodeClient
import JuancodeCore
import SwiftUI

struct HostsSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var hosts = RemoteHosts.load()
    @State private var link = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Hosts").font(.headline)
            Text("Drive another Mac's juancode over your tailnet. On that Mac open Settings → Phone → Copy pairing link, and paste it here. Switching restarts this app; sessions keep running on their own Mac.")
                .font(.callout).foregroundStyle(.secondary)
            row(name: "This Mac", current: model.coreSelection.remoteHost == nil, server: nil)
            ForEach(hosts.hosts, id: \.server) { host in
                row(name: host.name, current: model.coreSelection.remoteHost == host.name, server: host.server)
            }
            Divider()
            HStack {
                TextField("juancode://pair?server=…&token=…", text: $link)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Button("Add host", action: add).disabled(link.isEmpty)
            }
            if let error { Text(error).foregroundStyle(.red) }
            Spacer()
        }
        .padding()
        .frame(width: 480, height: 420)
    }

    private func row(name: String, current: Bool, server: URL?) -> some View {
        HStack {
            Image(systemName: server == nil ? "laptopcomputer" : "desktopcomputer")
            Text(name)
            if current { Text("connected").font(.caption).foregroundStyle(.secondary) }
            Spacer()
            if !current { Button("Switch") { select(server) } }
            if let server {
                Button("Remove", role: .destructive) { save(hosts.removing(server)) }
                    .disabled(current)
                    .help(current ? "Switch to another host first." : "Forget this host and its token")
            }
        }
    }

    private func add() {
        guard let host = Pairing(link: link) else {
            error = "Not a juancode pairing link. Copy it from the other Mac's Settings → Phone."
            return
        }
        if save(hosts.adding(host)) { link = "" }
    }

    private func select(_ server: URL?) {
        var next = hosts
        next.selected = server
        if save(next) { AppRelaunch.relaunch() }
    }

    @discardableResult
    private func save(_ next: RemoteHosts) -> Bool {
        do {
            try next.save()
            hosts = next
            error = nil
            return true
        } catch {
            // The error names the path, never the contents: the file holds tokens.
            self.error = "Could not save hosts: \(error.localizedDescription)"
            return false
        }
    }
}

enum AppRelaunch {
    /// Quit, and start again once this process is gone. The wait is bounded: a quit
    /// cancelled at the "agents still working" prompt gives up after a minute rather
    /// than relaunching whenever the app does quit later.
    @MainActor static func relaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundle = Bundle.main.bundleURL
        let target = bundle.pathExtension == "app"
            ? ["/usr/bin/open", bundle.path]
            : [Bundle.main.executablePath ?? CommandLine.arguments[0]] + CommandLine.arguments.dropFirst()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "for _ in $(seq 300); do kill -0 \(pid) 2>/dev/null || exec \"$@\"; sleep 0.2; done",
                          "relaunch"] + target
        do { try proc.run() } catch {
            NSLog("juancode: could not schedule a relaunch: \(error)")
            return
        }
        NSApp.terminate(nil)
    }
}

/// Stands in for a feature that reads this Mac's disk while the app drives another
/// Mac: the data would be this Mac's, not the host's (juancode-5gf0.4).
struct RemoteHostNote: View {
    let feature: String
    let host: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(.secondary)
            Text("\(feature) is not available on a remote host").font(.headline)
            Text(CoreCapability.remoteHostReason(host))
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
