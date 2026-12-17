// Settings → Phone pane (juancode-3aq8.3): a QR the iOS app scans to pair over
// Tailscale. It carries the two `tailscale serve` URLs (relay on 443, sidecar on
// 8443, as apps/native/README.md sets them up) and the pairing token.

import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import JuancodeServer

struct PairingSettingsView: View {
    /// This Mac's MagicDNS name, e.g. `mac.tail1234.ts.net`.
    @AppStorage("pairingTailnetHost") private var host = ""
    @State private var token: String?
    @State private var error: String?
    @State private var devices: NativeAssistantClient.MobileDevices?
    @State private var deviceId = "phone-" + UUID().uuidString
    @State private var assistantPayload: String?
    @State private var assistantError: String?
    @State private var busy = false
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Phone").font(.headline)
                Text("Scan with the juancode iOS app. Anyone with this code can drive your terminals over your tailnet.")
                    .font(.callout).foregroundStyle(.secondary)
                TextField("Tailscale host (mac.tailnet.ts.net)", text: $host)
                    .textFieldStyle(.roundedBorder)
                if let error {
                    Text(error).foregroundStyle(.red)
                } else if let token, !host.isEmpty, let qr = Self.qrImage(Self.payload(host: host, token: token)) {
                    HStack(alignment: .bottom, spacing: 12) {
                        Image(nsImage: qr).interpolation(.none).resizable().frame(width: 220, height: 220)
                        // For another Mac's Settings → Hosts (juancode-5gf0): same link, pasted.
                        Button(copied ? "Copied" : "Copy pairing link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(Self.payload(host: host, token: token), forType: .string)
                            copied = true
                        }
                        .help("Paste it into Settings → Hosts on another Mac. It contains the pairing token; keep it private.")
                    }
                }
                Divider()
                Text("Assistant phone access").font(.headline)
                Text("Optional and separate from terminal pairing. This phone can read minimized Today/Inbox items and mark, snooze or dismiss them. Review is preview only. Sources, chat and agent execution are excluded.")
                    .font(.callout).foregroundStyle(.secondary)
                TextField("Device identifier", text: $deviceId).textFieldStyle(.roundedBorder)
                Button("Grant Assistant access to this device") { Task { await grantAssistant() } }
                    .disabled(busy || Self.assistantOrigin(host: host) == nil)
                if let assistantPayload, let qr = Self.qrImage(assistantPayload) {
                    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 220, height: 220)
                    Text("In the paired phone's Assistant → Access, scan this separate QR. It contains a secret; keep it private. Granting the same device again rotates its credential.")
                        .font(.caption)
                    Button("Hide Assistant QR") { self.assistantPayload = nil }
                }
                ForEach(devices?.devices ?? []) { device in
                    HStack {
                        Text(device.deviceId)
                        if device.revoked { Text("Revoked").foregroundStyle(.secondary) }
                        else { Button("Revoke", role: .destructive) { Task { await revokeAssistant(device.deviceId) } }.disabled(busy) }
                    }
                }
                Button("Refresh Assistant devices") { Task { await loadAssistantDevices() } }.disabled(busy)
                if let assistantError { Text(assistantError).foregroundStyle(.red) }
                Spacer()
            }
            .padding()
        }
        .frame(width: 480, height: 680)
        .onChange(of: host) { _, _ in assistantPayload = nil; copied = false }
        .onDisappear { assistantPayload = nil }
        .task {
            do { token = try RemoteAuth.loadOrCreateToken() } catch { self.error = "No pairing token: \(error)" }
            if host.isEmpty { host = Self.tailnetHost() ?? "" }
        }
    }

    static func assistantOrigin(host: String) -> URL? {
        guard host.range(of: "^[A-Za-z0-9][A-Za-z0-9.-]*$", options: .regularExpression) != nil else { return nil }
        return URL(string: "https://\(host):8443")
    }

    private func loadAssistantDevices() async {
        busy = true; defer { busy = false }
        do { devices = try await NativeAssistantClient().mobileDevices(); assistantError = nil }
        catch { assistantError = "Assistant device access is unavailable. Start the local Assistant service." }
    }

    private func grantAssistant() async {
        guard let origin = Self.assistantOrigin(host: host) else { return }
        busy = true; defer { busy = false }
        assistantPayload = nil
        do {
            let grant = try await NativeAssistantClient().grantMobileDevice(deviceId)
            let payload: [String: Any] = ["version": grant.version, "macId": grant.macId,
                "deviceId": grant.deviceId, "token": grant.token, "origin": origin.absoluteString]
            assistantPayload = String(data: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), encoding: .utf8)
            devices = try await NativeAssistantClient().mobileDevices()
            assistantError = nil
        } catch { assistantError = "Could not grant Assistant access. Check the device identifier and local service." }
    }

    private func revokeAssistant(_ id: String) async {
        busy = true; defer { busy = false }
        assistantPayload = nil
        do {
            try await NativeAssistantClient().revokeMobileDevice(id)
            devices = try await NativeAssistantClient().mobileDevices(); assistantError = nil
        } catch { assistantError = "Could not confirm revocation. Refresh and retry on this Mac." }
    }

    static func payload(host: String, token: String) -> String {
        var comps = URLComponents(string: "juancode://pair")!
        comps.queryItems = [
            .init(name: "server", value: "https://\(host)"),
            .init(name: "oracle", value: "https://\(host):8443"),
            .init(name: "token", value: token),
        ]
        return comps.string ?? ""
    }

    static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let out = filter.outputImage?.transformed(by: .init(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    /// `Self.DNSName` from `tailscale status --json`, or nil when the CLI is absent.
    static func tailnetHost() -> String? {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                          "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["status", "--json"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let me = obj["Self"] as? [String: Any],
              let name = me["DNSName"] as? String, !name.isEmpty else { return nil }
        return name.hasSuffix(".") ? String(name.dropLast()) : name
    }
}
