# juancode iOS (`juancode-3aq8`)

SwiftUI iPhone client for the Mac's `:4280` relay, over Tailscale (see
`apps/native/README.md` → _Phone access over Tailscale_). Links `JuancodeWire` from
`apps/native` and SwiftTerm.

| Folder        | role                                                               |
| ------------- | ------------------------------------------------------------------ |
| `Connection/` | `Pairing` (QR link + Keychain), `RemoteCore` (`/ws` + REST, token) |
| `Models/`     | view-shaped data (`ProjectGroup`)                                  |
| `Views/`      | pairing, drawer, session terminal + key row; new panels go here    |

- Pair: scan the QR in the Mac's Settings → Phone, or paste its `juancode://pair?…` link.
- Switch Macs: tap the colored connection line at the top left, then Devices. Tap a saved Mac
  to connect, or choose Add device and scan or paste its pairing link. Swipe a saved Mac to
  forget it. Pairings are stored in Keychain.
- `juancode://session/<id>` opens a session on the selected Mac.
- Alerts: subscribe the ntfy app to the topic shown in a session's bell menu. The sidecar pushes
  (generic text, click → `juancode://session/<id>`) when a session needs input and the Mac is
  locked or its display asleep, or the session was started/typed into from the phone. The bell
  mutes one session.
- `project.yml` is the source of truth; run `xcodegen` after adding files.
  `Juancode.xcodeproj` is generated and checked in.
- Build (simulator): `xcodebuild -project Juancode.xcodeproj -scheme Juancode
-destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build`.
  On a device, sign with a free Apple ID (Signing & Capabilities → Team).

Pairing persistence regression check (from `apps/ios`):

```sh
swiftc Juancode/Connection/Pairing.swift Tests/PairingCheck.swift -o /tmp/juancode-pairing-check
/tmp/juancode-pairing-check
```

Terminal sizing regression check (from `apps/ios`):

```sh
swiftc Juancode/Connection/TerminalSizing.swift Tests/TerminalSizingCheck.swift -o /tmp/juancode-terminal-sizing-check
/tmp/juancode-terminal-sizing-check
```

Tracked-PR frame parsing check (from `apps/ios`):

```sh
swiftc Juancode/Models/TrackedPrs.swift Tests/TrackedPrsCheck.swift -o /tmp/juancode-prs-check
/tmp/juancode-prs-check
```

Reconnect and resume-on-open regression check: the commands are at the top of
`Tests/ReconnectCheck.swift`.

## Troubleshooting: "Verify App" does nothing

On a free-signed dev build, tapping Verify App can silently fail: `online-auth-agent`
logs "Failed to create BAA info / copy system key" (device attestation), so the request
never leaves the phone. A hard restart (volume up, volume down, hold side) fixed it.
Diagnose with Homebrew's libimobiledevice: `idevicesyslog -p online-auth-agent`.
