// Editable keyboard shortcuts (juancode-oe4).
//
// App-level commands used to be hardcoded in App.swift via `.keyboardShortcut`.
// This file makes each one user-rebindable: `Shortcuts` is an @Observable store
// of `KeyBinding`s persisted to UserDefaults, and `App.swift` reads the live
// binding for each command so edits in the Settings window take effect. The
// Settings UI lives in ShortcutSettingsView.swift.

import Foundation
import Observation
import SwiftUI
import JuancodeClient
import AppKit
import JuancodeCore
import JuancodeDesktop

/// One rebindable app command. The raw value is the stable persistence key, so
/// don't rename cases without a migration.
enum ShortcutAction: String, CaseIterable, Identifiable, Sendable {
    /// System-wide, registered by `GlobalHotkey`; the rest only work with juancode in front.
    case globalAssistant
    case newSessionSameProject
    case newSessionSplit
    case newSessionSheet
    case quickWorkspaceInput
    case jumpPalette
    case quickOpen
    case pullRequests
    case promptTemplates
    case sessionTemplates
    case togglePerfHud
    case keepAwake
    case recalcGeometry
    case toggleTerminal
    case openEditor
    case splitEditor
    case togglePin
    case oracle
    case globalIssues
    case focusSessionSearch
    case refreshTerminal
    case toggleChanges
    case openChangesForCurrentSession
    case githubView
    case toggleProjects
    case findInTerminal
    case terminalZoomIn
    case terminalZoomOut
    case terminalZoomReset
    case navigateBack
    case navigateForward
    case diffReview
    case toggleChain
    case nextChainTab
    case previousChainTab
    case focusSessionsPanel
    case hintMode
    case closeSession
    case agentsAtWork

    var id: String { rawValue }

    /// Matches the existing menu titles in App.swift.
    var title: String {
        switch self {
        case .globalAssistant: return "Open Assistant from Any App"
        case .newSessionSplit: return "New Session in Split"
        case .newSessionSameProject: return "New Session with This Agent"
        case .newSessionSheet: return "New Session…"
        case .quickWorkspaceInput: return "Quick Request…"
        case .jumpPalette: return "Jump to Session…"
        case .quickOpen: return "Quick Open File…"
        case .pullRequests: return "Pull Requests on Agents at Work"
        case .promptTemplates: return "Prompt Templates…"
        case .sessionTemplates: return "Session Templates…"
        case .togglePerfHud: return "Toggle Performance HUD"
        case .keepAwake: return "Keep Awake"
        case .recalcGeometry: return "Recalculate Terminal Geometry"
        case .toggleTerminal: return "Toggle Terminal"
        case .openEditor: return "Open Editor for Session"
        case .splitEditor: return "Split Editor Beside Agent"
        case .togglePin: return "Pin Session to Top"
        case .oracle: return "Assistant"
        case .globalIssues: return "Assistant Tickets"
        case .focusSessionSearch: return "Find Sessions"
        case .refreshTerminal: return "Refresh Terminal"
        case .toggleChanges: return "Toggle Code Changes"
        case .openChangesForCurrentSession: return "Open Changes for Current Session"
        case .githubView: return "GitHub"
        case .toggleProjects: return "Toggle Projects Panel"
        case .findInTerminal: return "Find in Terminal"
        case .terminalZoomIn: return "Increase Terminal Font"
        case .terminalZoomOut: return "Decrease Terminal Font"
        case .terminalZoomReset: return "Reset Terminal Font"
        case .navigateBack: return "Back"
        case .navigateForward: return "Forward"
        case .diffReview: return "Review Diff"
        case .toggleChain: return "Open / Leave Chain"
        case .nextChainTab: return "Next Chain Tab"
        case .previousChainTab: return "Previous Chain Tab"
        case .focusSessionsPanel: return "Focus Sessions"
        case .hintMode: return "Show Keyboard Hints"
        case .closeSession: return "Close Session (keep history)"
        case .agentsAtWork: return "Agents at Work"
        }
    }

    /// The factory binding — must mirror the original hardcoded shortcuts.
    var defaultBinding: KeyBinding {
        switch self {
        case .globalAssistant: return KeyBinding(key: "space", command: true)
        case .newSessionSplit: return KeyBinding(key: "s", command: true)
        case .newSessionSameProject: return KeyBinding(key: "n", command: true)
        case .quickWorkspaceInput: return KeyBinding(key: "return", command: true, shift: true)
        case .newSessionSheet: return KeyBinding(key: "n", command: true, shift: true)
        // ⌘K is the jump palette (juancode-dr0); prompt templates moved to ⌘⇧K.
        case .jumpPalette: return KeyBinding(key: "k", command: true)
        // ⌘⇧O is Quick Open — fuzzy file open in the current session's worktree.
        case .quickOpen: return KeyBinding(key: "o", command: true, shift: true)
        case .pullRequests: return KeyBinding(key: "p", command: true)
        case .promptTemplates: return KeyBinding(key: "k", command: true, shift: true)
        case .sessionTemplates: return KeyBinding(key: "l", command: true)
        // ⌥⌘P: ⌘⇧P went to Focus PRs (juancode-2wp).
        case .togglePerfHud: return KeyBinding(key: "p", command: true, option: true)
        case .keepAwake: return KeyBinding(key: "a", shift: true, control: true)
        case .recalcGeometry: return KeyBinding(key: "r", shift: true, control: true)
        case .toggleTerminal: return KeyBinding(key: "t", control: true)
        // ⌘⇧E opens the selected session's worktree in $EDITOR (nvim) in a tab beside it.
        case .openEditor: return KeyBinding(key: "e", command: true, shift: true)
        // ⌘\ shows the agent and its editor at once (opening the editor if needed),
        // and back to tabs — the split-pane key in most editors.
        case .splitEditor: return KeyBinding(key: "\\", command: true)
        // ⇧⌃P pins/unpins whatever list you're looking at (the Oracle rail when the
        // dock is open, else the sidebar selection). Shift+control so it never eats
        // a TUI's own ⌃P (nvim completion, readline history).
        case .togglePin: return KeyBinding(key: "p", shift: true, control: true)
        case .oracle: return KeyBinding(key: "space", control: true)
        case .globalIssues: return KeyBinding(key: "i", command: true, shift: true)
        case .focusSessionSearch: return KeyBinding(key: "f", command: true)
        case .refreshTerminal: return KeyBinding(key: "z", control: true)
        case .toggleChanges: return KeyBinding(key: "c", command: true)
        // ⌥⌘C jumps straight to the working-tree diff (and clears the review badge),
        // vs ⌘C which just toggles the panel's visibility. It was ⌘⇧C until that
        // went to Focus Chains (juancode-2wp).
        case .openChangesForCurrentSession: return KeyBinding(key: "c", command: true, option: true)
        // ⌘⇧G toggles the GitHub view — all open PRs per project (juancode-2t6).
        case .githubView: return KeyBinding(key: "g", command: true, shift: true)
        case .toggleProjects: return KeyBinding(key: "s", control: true)
        // ⌘F reveals sidebar search; ⌥⌘F finds text in the current terminal.
        case .findInTerminal: return KeyBinding(key: "f", command: true, option: true)
        // Terminal font zoom (juancode-fry). ⌘= is the rebindable primary (the
        // key you can press without shift); ⌘+ (⌘⇧=) is handled as a fixed alias
        // in the window key monitor, the macOS convention for "zoom in".
        case .terminalZoomIn: return KeyBinding(key: "=", command: true)
        case .terminalZoomOut: return KeyBinding(key: "-", command: true)
        case .terminalZoomReset: return KeyBinding(key: "0", command: true)
        // ⇧⌘B goes back through viewed sessions, closing an open overlay first.
        case .navigateBack: return KeyBinding(key: "b", command: true, shift: true)
        case .navigateForward: return KeyBinding(key: "]", command: true)
        // ⌘⇧D opens the full-width diff review over the session (juancode-a5j).
        case .diffReview: return KeyBinding(key: "d", command: true, shift: true)
        // The chain view: ⌃⌘C opens the selected session's chain and
        // leaves an open one; ⌃⌘] / ⌃⌘[ step through its tabs. Not ⌘⇧] — a shifted
        // bracket arrives as "}" and could never match from inside a terminal.
        case .toggleChain: return KeyBinding(key: "c", command: true, control: true)
        case .nextChainTab: return KeyBinding(key: "]", command: true, control: true)
        case .previousChainTab: return KeyBinding(key: "[", command: true, control: true)
        // ⌘⇧ + a panel's letter reveals that panel and asks it for the keyboard
        // (juancode-2wp). One simultaneous chord, not a modifier-only leader.
        case .focusSessionsPanel: return KeyBinding(key: "s", command: true, shift: true)
        // ⌃F labels every visible control with letters to type (Vimium-style). From a
        // terminal it shadows readline's forward-char; from the editor it is nvim's
        // page-down, so there the key stays the pty's (see `HintActivation`).
        case .hintMode: return KeyBinding(key: "f", control: true)
        // Replaces the window's ⌘W: the app is single-window, a session is what you close.
        case .closeSession: return KeyBinding(key: "w", command: true)
        // The map the app opens on (juancode-l4im.30), from any view, a terminal included.
        case .agentsAtWork: return KeyBinding(key: "a", command: true, shift: true)
        }
    }

    /// Factory bindings a later layout moved, keyed by the schema version that moved
    /// them. A persisted binding still equal to its old default is migrated to the new
    /// one exactly once, when the stored schema is older; see `Shortcuts.load`.
    static let displacedDefaults: [(schema: Int, action: ShortcutAction, old: KeyBinding)] = [
        (4, .quickOpen, KeyBinding(key: "p", command: true)),
        (3, .focusSessionSearch, KeyBinding(key: "f", control: true)),
        (3, .findInTerminal, KeyBinding(key: "f", command: true)),
        (3, .navigateBack, KeyBinding(key: "[", command: true)),
        (2, .togglePerfHud, KeyBinding(key: "p", command: true, shift: true)),
        (2, .openChangesForCurrentSession, KeyBinding(key: "c", command: true, shift: true)),
    ]

    /// The ⌘⇧ panel shortcuts, in menu order.
    static let panelFocusActions: [ShortcutAction] = [
        .focusSessionsPanel,
    ]

    /// The panel this action focuses, if it is one of the ⌘⇧ panel shortcuts.
    var panelFocusTarget: PanelFocusTarget? {
        switch self {
        case .focusSessionsPanel: .sessions
        default: nil
        }
    }
}

/// Keys the app handles itself, outside the rebindable table, in the window key
/// monitor (`installPaneNavigation`). Listed so Settings can flag a binding that
/// collides with one — ⌃E wins over any binding; the rest lose to it.
struct FixedShortcut {
    let binding: KeyBinding
    let title: String

    static let all: [FixedShortcut] = [
        FixedShortcut(binding: KeyBinding(key: "e", command: true), title: "Open Editor in Terminal (built-in)"),
        FixedShortcut(binding: KeyBinding(key: "e", control: true), title: "Open Editor (built-in)"),
        FixedShortcut(binding: KeyBinding(key: "t", command: true), title: "New Terminal Tab (built-in)"),
        FixedShortcut(binding: KeyBinding(key: "1", command: true), title: "Agent Tab (built-in)"),
        FixedShortcut(binding: KeyBinding(key: "2", command: true), title: "Editor Tab (built-in)"),
        FixedShortcut(binding: KeyBinding(key: "n", control: true), title: "New Oracle in Dock (built-in)"),
    ]
}

/// A key + modifier-flag combination. `key` is a single lowercase character or a
/// special token (currently only "space") for non-character keys. Persisted as
/// JSON in UserDefaults.
struct KeyBinding: Codable, Equatable, Sendable {
    var key: String
    var command: Bool = false
    var shift: Bool = false
    var control: Bool = false
    var option: Bool = false

    var modifiers: EventModifiers {
        var m: EventModifiers = []
        if command { m.insert(.command) }
        if shift { m.insert(.shift) }
        if control { m.insert(.control) }
        if option { m.insert(.option) }
        return m
    }

    var keyEquivalent: KeyEquivalent {
        switch key {
        case "return": return .return
        case "space": return .space
        case "": return KeyEquivalent(" ")
        default: return KeyEquivalent(Character(key))
        }
    }

    /// A bound shortcut needs at least one modifier and a key, else it'd swallow
    /// plain typing. Unbound combos are simply not applied as menu shortcuts.
    var isBound: Bool { !key.isEmpty && (command || shift || control || option) }

    /// Does this binding match an AppKit key-down event? Compares the exact active
    /// modifier set and the resolved character (case-insensitive, so a shifted key
    /// still matches). Used by the window key monitor to fire app shortcuts while a
    /// terminal holds first responder — see `installPaneNavigation`.
    func matches(_ event: NSEvent) -> Bool {
        guard isBound else { return false }
        let active = event.modifierFlags.intersection([.command, .shift, .control, .option])
        var want: NSEvent.ModifierFlags = []
        if command { want.insert(.command) }
        if shift { want.insert(.shift) }
        if control { want.insert(.control) }
        if option { want.insert(.option) }
        guard active == want else { return false }
        switch key {
        case "return": return event.keyCode == 36 || event.keyCode == 76
        case "space": return event.keyCode == 49
        case "": return false
        default: return (event.charactersIgnoringModifiers ?? "").lowercased() == key
        }
    }

    /// Human label like `⌘⇧N` or `⌃Space`.
    var display: String {
        var s = ""
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        switch key {
        case "return": s += "Return"
        case "space": s += "Space"
        case "": s += "—"
        default: s += key.uppercased()
        }
        return s
    }
}

/// Observable store of the user's shortcut bindings, persisted to UserDefaults.
/// Unset actions fall back to their `defaultBinding`.
@MainActor
@Observable
final class Shortcuts {
    private let defaultsKey = "juancode.shortcuts.v1"
    /// Which factory layout the persisted bindings were last migrated to.
    private let schemaKey = "juancode.shortcuts.schema"
    static let currentSchema = 4
    private(set) var bindings: [String: KeyBinding] = [:]

    @ObservationIgnored private let defaults: UserDefaults
    /// Told after every saved edit, so the global hotkey can re-register.
    @ObservationIgnored var didChange: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    func binding(for action: ShortcutAction) -> KeyBinding {
        bindings[action.rawValue] ?? action.defaultBinding
    }

    func setBinding(_ binding: KeyBinding, for action: ShortcutAction) {
        bindings[action.rawValue] = binding
        save()
    }

    func reset(_ action: ShortcutAction) {
        bindings[action.rawValue] = action.defaultBinding
        save()
    }

    func resetAll() {
        for action in ShortcutAction.allCases { bindings[action.rawValue] = action.defaultBinding }
        save()
    }

    func isDefault(_ action: ShortcutAction) -> Bool {
        binding(for: action) == action.defaultBinding
    }

    /// Other actions sharing this action's exact key+modifiers (a real conflict
    /// only matters for bound combos).
    func conflicts(for action: ShortcutAction) -> [ShortcutAction] {
        let b = binding(for: action)
        guard b.isBound else { return [] }
        return ShortcutAction.allCases.filter { $0 != action && binding(for: $0) == b }
    }

    /// Built-in keys this action's binding collides with.
    func fixedConflicts(for action: ShortcutAction) -> [FixedShortcut] {
        let b = binding(for: action)
        guard b.isBound else { return [] }
        return FixedShortcut.all.filter { $0.binding == b }
    }

    /// The action that fires for a chord several actions share: one the user bound
    /// on purpose beats a factory default, so a new default never steals a custom
    /// chord. Both the menu and the window key monitor go through this, so a
    /// shared chord fires exactly one action.
    func owner(of binding: KeyBinding) -> ShortcutAction? {
        guard binding.isBound else { return nil }
        let key = ShortcutTable.owner(
            of: binding, order: ShortcutAction.allCases.map(\.rawValue),
            effective: { self.bindings[$0] ?? ShortcutAction(rawValue: $0)!.defaultBinding },
            isCustom: { !self.isDefault(ShortcutAction(rawValue: $0)!) })
        return key.flatMap(ShortcutAction.init(rawValue:))
    }

    /// True when another action owns this action's chord, so pressing it won't run
    /// this one.
    func isShadowed(_ action: ShortcutAction) -> Bool {
        let b = binding(for: action)
        return b.isBound && owner(of: b) != action
    }

    func keyboardShortcut(for action: ShortcutAction) -> KeyboardShortcut? {
        let b = binding(for: action)
        guard b.isBound, !isShadowed(action) else { return nil }
        return KeyboardShortcut(b.keyEquivalent, modifiers: b.modifiers)
    }

    /// The bound action whose key+modifiers match this key-down event, if any.
    /// Reads live bindings, so it tracks Settings edits without a rebuild.
    func action(matching event: NSEvent) -> ShortcutAction? {
        guard let hit = ShortcutAction.allCases.first(where: { binding(for: $0).matches(event) })
        else { return nil }
        return owner(of: binding(for: hit))
    }

    private func load() {
        let schema = defaults.integer(forKey: schemaKey)
        defer { if schema < Self.currentSchema { defaults.set(Self.currentSchema, forKey: schemaKey) } }
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([String: KeyBinding].self, from: data)
        else { return }
        bindings = decoded
        guard schema < Self.currentSchema else { return }
        // A stored binding still equal to a default this layout moved is a leftover
        // ("Reset All" persists every default), not a choice: let it follow the move.
        var displaced: [String: KeyBinding] = [:]
        for entry in ShortcutAction.displacedDefaults where entry.schema > schema {
            displaced[entry.action.rawValue] = entry.old
        }
        let migrated = ShortcutTable.migrateDisplacedDefaults(bindings, displaced: displaced)
        if migrated != bindings {
            bindings = migrated
            save()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(bindings) {
            defaults.set(data, forKey: defaultsKey)
        }
        didChange?()
    }
}

extension View {
    /// Apply a (possibly rebound) shortcut to a command button. Reading the live
    /// binding here keeps the menu key-equivalent in sync with the Settings edit.
    /// A chord another action owns is left off this item, so the menu never holds
    /// two items with one key equivalent (AppKit would pick one arbitrarily).
    func appShortcut(_ action: ShortcutAction, _ shortcuts: Shortcuts) -> some View {
        keyboardShortcut(shortcuts.keyboardShortcut(for: action))
    }
}

/// Run a shortcut's effect. The single source of truth for what each command does,
/// shared by the menu commands (App.swift) and the window key monitor
/// (`installPaneNavigation`) so the two never drift. The monitor needs this because
/// a focused terminal swallows ⌘-key events before the main menu's key equivalents
/// ever fire — so it intercepts the event and dispatches the action here directly.
@MainActor
func performShortcut(_ action: ShortcutAction, model: AppModel, oracle: OracleModel) {
    LocalAnalytics.track("shortcut.\(action.rawValue)", kind: "shortcut", source: "shortcut")
    switch action {
    case .globalAssistant, .oracle: openFromGlobalShortcut(model: model, oracle: oracle)
    // On the map, see `mapNewSession`; ⌘⇧N always opens the composer (juancode-tsoj.6).
    case .newSessionSameProject:
        guard model.showingAgentMap else { model.cloneSelectedSession(); break }
        switch model.mapNewSession {
        case .assistantChat: oracle.newAssistantChat(open: false)
        case .clone(let id): model.cloneSelectedSession(from: id)
        case .composer: model.agentMap(.compose(addTask: false))
        }
    case .newSessionSplit: model.quickNewSplitSession()
    case .newSessionSheet:
        model.workspaceEntry.open(.launcher)
    case .quickWorkspaceInput:
        model.workspaceEntry.open(.quick, project: model.showingAgentMap ? (model.agentMapSidebarProject ?? model.activeProjectFolder) : model.activeProjectFolder)
    case .jumpPalette: model.showingJumpPalette = true
    case .quickOpen: model.openQuickOpen()
    // ⌘P is the map's PRs (juancode-l4im.26).
    case .pullRequests: model.agentMap(.prs)
    case .promptTemplates: model.showingPromptPalette = true
    case .sessionTemplates: model.showingSessionTemplates = true
    case .togglePerfHud: PerfMonitor.shared.visible.toggle()
    case .keepAwake: model.keepAwake.toggle()
    case .recalcGeometry: model.resyncTerminalGeometry()
    case .toggleTerminal: model.toggleBottomTerminal()
    case .openEditor:
        if model.showingAgentMap {
            if let id = model.agentMapTerminalHost { model.openEditorOverlay(id, file: ".") }
        } else if model.panelNavigation.target != .sessions || !model.panelNavigation.performAction("editor") {
            model.openEditorForSelection()
        }
    case .splitEditor:
        if !model.showingAgentMap, let sel = model.selection { model.toggleSplitEditor(sel) }
    case .togglePin:
        if let id = pinShortcutTarget(model: model, oracle: oracle) { model.togglePinned(id) }
    case .globalIssues: model.openOracleBeads()
    // On the map ⌘F finds in its open terminal, else opens ⌘K, the map's search (juancode-l4im.63).
    case .focusSessionSearch:
        if !model.showingAgentMap { model.focusSessionSearch() }
        else if model.agentMapTerminalHost != nil { model.showFindBar() }
        else if let find = model.pastWorkFind { find() }
        else { model.showingJumpPalette = true }
    case .refreshTerminal:
        model.deepRefreshSelectedTerminal()
    case .toggleChanges: model.toggleChangesPanel()
    case .openChangesForCurrentSession:
        if let id = model.currentSessionId { model.openChanges(for: id) }
    case .githubView: model.toggleGitHubView()
    case .toggleProjects: model.toggleProjectsSidebar()
    case .findInTerminal: model.showFindBar()
    case .terminalZoomIn: TerminalZoom.shared.zoomIn()
    case .terminalZoomOut: TerminalZoom.shared.zoomOut()
    case .terminalZoomReset: TerminalZoom.shared.reset()
    case .navigateBack:
        // Find and the floating editor are transient tools. Content destinations
        // use history so Forward can restore the view Back just left.
        if model.showingFindBar { model.closeFindBar() }
        else if model.editing != nil { model.editing = nil }
        else { model.goBack() }
    case .navigateForward: model.goForward()
    case .diffReview: model.toggleDiffReview()
    case .toggleChain: model.toggleChainForSelection()
    case .nextChainTab: model.stepChainTab(by: 1)
    case .previousChainTab: model.stepChainTab(by: -1)
    case .focusSessionsPanel:
        if let target = action.panelFocusTarget { model.requestPanelFocus(target) }
    case .hintMode: HintController.shared.toggle(in: model.hostWindow)
    case .agentsAtWork: model.openAgentMap()
    case .closeSession:
        // On Agents at work ⌘W only puts the session panel away: it never closes a session
        // (juancode-wlzn). A sheet, popover or other window keeps the stock Close below.
        if model.showingAgentMap, NSApp.keyWindow == nil || NSApp.keyWindow === model.hostWindow,
           model.hostWindow?.attachedSheet == nil, NSApp.modalWindow == nil {
            if model.showingDiffReview { model.closeDiffReview() }
            else if model.chainCoversMap { model.exitChain() }
            else if model.agentMapActivePanel != .assistant { model.agentMapPanelKeys?.handle(.close) }
            return
        }
        let chat = model.selection.flatMap { id in oracle.oracleSessions.contains { $0.id == id } ? id : nil }
        if let chat, SessionKeyGate.closesSession(.keyboard(main: model.hostWindow)) {
            oracle.closeAssistantChat(chat)
        } else if SessionKeyGate.closesSession(.keyboard(main: model.hostWindow)),
           let id = model.selection, !model.isExternal(id) {
            model.closeKeepingHistory(id)
        } else {
            // The stock Close: the key window (sheet, popover or this one) closes.
            NSApp.sendAction(#selector(NSWindow.performClose(_:)), to: nil, from: nil)
        }
    }
}

/// The session ⇧⌃P acts on: the current one. Shared by the shortcut and its menu item so the title
/// always names what the key will actually do.
@MainActor
func pinShortcutTarget(model: AppModel, oracle: OracleModel) -> String? {
    model.currentSessionId
}

/// Menu title for the pin command, flipped to "Unpin" once its target is pinned.
@MainActor
func pinCommandTitle(model: AppModel, oracle: OracleModel) -> String {
    let pinned = pinShortcutTarget(model: model, oracle: oracle).map(model.isPinned) ?? false
    return pinned ? "Unpin Session" : "Pin Session to Top"
}
