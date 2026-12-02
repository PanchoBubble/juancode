# Paired Assistant

Terminal pairing does not grant Assistant access. On the originating Mac, Settings →
Phone → Assistant phone access explicitly grants `mobile-assistant-v1` to a named
phone. Scan the separate Assistant QR in the paired phone's Assistant → Access and
press Authorize. The payload is JSON, never a deep link. It contains a bearer secret:
do not publish it. Hide the QR after import. Granting the same device again rotates
its credential. Refresh devices and Revoke on the Mac invalidates that grant;
Forget on the phone removes only the phone's local copy.

The phone requires the existing pairing to use HTTPS and the Assistant origin to
match that pairing's HTTPS `oracle` origin and server hostname. It uses normal
platform TLS validation, no redirects, cookies, credential store, URL cache or
owner-local API fallback. The separate grant is stored with the paired server and
a hash of its pairing token in a device-only, when-unlocked Keychain item. Neither
Today/Inbox contents nor pending links/actions are saved to disk. Both original
single-Mac and multi-device pairing Keychain formats are understood. Unpairing or
changing the pairing removes its grant at synchronization; requests check the
current pairing and grant before and after network work. Revocation/forget also
invalidates models and cancels that Mac's outstanding transport.

`juancode://assistant/receipt?macId=<saved UUID>&receiptId=<saved ID>&revision=<saved receipt SHA256>`
opens the exact saved receipt on the originating authorized Mac. No other query
fields are accepted. Hosts, URLs, credentials and item revisions never come from a
notification URL. Receipt revision and item revision are distinct. Cold/warm links
and links received while locked/unreachable stay in memory until unlock/reconnect;
a stale receipt must be replaced from Inbox. Opening another Mac's Assistant never
switches or takes its terminal. An unknown Mac requires explicit pairing and grant
import before resolution. Alerts delivery remains separate; no APNs/Telegram setup
or sending is included here.

Only minimized generic item labels, states, due dates, coverage status and allowed
actions are projected. Source text, reasons, evidence, plans and proposals are not
fetched. Open and Review display saved projected details; Review cannot start work.
Snooze is fixed to one server-side hour. Done marks the item, without performing its
proposed work. Actions pause when stale/offline. An uncertain action keeps its exact
Mac/item/revision/action/key in memory and blocks other actions until explicit
same-key reconciliation. Refresh alone does not release an uncertain key. A
confirmed revision conflict releases it for fresh review. Restarting loses the
in-memory request but does not replay or queue actions.

## Synthetic checks

From the repository root (all credentials and data here are synthetic):

```sh
mkdir -p /tmp/juancode-assistant-check
swiftc -swift-version 6 apps/ios/Juancode/Models/Assistant.swift apps/ios/Tests/AssistantCheck.swift -o /tmp/juancode-assistant-check/fixture
/tmp/juancode-assistant-check/fixture
swiftc -swift-version 6 apps/ios/Juancode/Models/Assistant.swift apps/ios/Juancode/Connection/Pairing.swift apps/ios/Juancode/Connection/MobileAssistantClient.swift apps/ios/Juancode/Connection/AssistantAccess.swift apps/ios/Tests/AssistantMobileCheck.swift -o /tmp/juancode-assistant-check/mobile
/tmp/juancode-assistant-check/mobile
pnpm --dir apps/oracle-mcp exec tsx ../ios/Tests/mobile-loopback.mts /tmp/juancode-assistant-check/mobile
swiftc -swift-version 6 apps/native/Sources/JuancodeApp/AssistantClient.swift apps/ios/Tests/AssistantMobileOwnerCheck.swift -o /tmp/juancode-assistant-check/owner
/tmp/juancode-assistant-check/owner
```

The checks inject memory storage and URLSession fixtures or use in-memory SQLite
and an ephemeral loopback HTTP listener. They never read real Keychain entries,
owner credentials, app settings, devices, source accounts or dispatch tools.
The HTTP test has a bounded child lifetime and closes its listener/store.

## Release verification still required

Simulator-target compilation is not a simulator interaction test. An authorized
device pass must verify optical transfer, real Keychain lock/unlock/deletion,
trusted tailnet TLS, cold-start URL delivery and sleep/offline catch-up across Macs.
It must also verify keyboard/VoiceOver/Dynamic Type and actual terminal draft,
selection, scroll and grid-size continuity beneath the Assistant overlay. Do not
claim production readiness from synthetic checks. A copied Assistant database is
not a supported Mac identity migration; reset requires fresh authorization.
