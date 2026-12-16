//
//  TerminalController.swift
//  libghostty-spm
//
//  Created by Lakr233 on 2026/3/16.
//

import Foundation
import GhosttyKit

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#endif

/// Manages the Ghostty app lifecycle, configuration loading, and surface
/// creation.
///
/// `TerminalController` is the **single source of truth** for terminal
/// configuration, including the base config, per-session overrides, theme
/// colors, and the active color scheme. When any of these change the
/// controller re-resolves the effective config and pushes it to ghostty.
@MainActor
public final class TerminalController {
    struct PreparedConfig {
        let rawValue: ghostty_config_t
        let managedConfigURL: URL?
        let renderedContents: String
    }

    struct ConfigurationIssue: Error, CustomStringConvertible {
        let description: String

        init(_ description: String) {
            self.description = description
        }
    }

    public enum ConfigSource: Sendable, Hashable {
        case none
        case file(String)
        case generated(String)
    }

    public static let shared = TerminalController()

    static let defaultRenderedConfig = TerminalConfiguration.default.rendered
    private static var runtimeInitialized = false

    nonisolated(unsafe) var app: ghostty_app_t?
    nonisolated(unsafe) var config: ghostty_config_t?
    var retainedBridges: [TerminalCallbackBridge] = []
    var configSource: ConfigSource
    var managedConfigURL: URL?
    var renderedConfigContents: String = TerminalController.defaultRenderedConfig

    public internal(set) var lastConfigurationIssue: String?
    /// juancode patch: one handler per surface coordinator, not one per controller.
    /// Upstream kept a single `onWakeup` / `shouldProcessWakeup` pair, so on a
    /// controller shared by several panes the last surface built won, and tearing
    /// any one down silenced wakeups for all of them.
    private var wakeupObservers: [ObjectIdentifier: () -> Void] = [:]
    private nonisolated let wakeupGate = WakeupScheduleGate()
    private var appTickedThisTurn = false
    private var appTickResetScheduled = false
    private var handlingWakeup = false
    private var wakeupDispatchedSurfaceAction = false
    private(set) var appTickCount = 0
    var onTickForTesting: (() -> Void)?

    // MARK: - Config Resolution State

    /// The base config before theme/colorScheme are applied.
    private let baseConfigSource: ConfigSource
    private var baseConfigTemplate: String = ""

    /// Per-session configuration overrides (e.g. font size changes).
    public private(set) var terminalConfiguration: TerminalConfiguration

    /// Color theme (light + dark variants).
    public private(set) var theme: TerminalTheme

    /// The currently active color scheme.
    public private(set) var effectiveColorScheme: TerminalColorScheme = .light

    // MARK: - Public Accessors

    public var currentConfigSource: ConfigSource {
        configSource
    }

    public var renderedConfig: String {
        renderedConfigContents
    }

    // MARK: - Initializers

    /// Creates a controller with the default terminal configuration.
    public convenience init() {
        self.init(configuration: .default)
    }

    /// Creates a controller with a fully custom configuration.
    public convenience init(
        configuration: TerminalConfiguration,
        theme: TerminalTheme = .default
    ) {
        self.init(
            configSource: .generated(configuration.rendered),
            theme: theme
        )
    }

    /// Creates a controller by composing additional commands on top of
    /// the default configuration.
    ///
    ///     TerminalController {
    ///         $0.withBackgroundOpacity(0)
    ///         $0.withCustom("keybind", "super+k=text:\\x0c")
    ///     }
    public convenience init(
        theme: TerminalTheme = .default,
        configure: (inout TerminalConfiguration.Builder) -> Void
    ) {
        self.init(
            configuration: TerminalConfiguration(
                startingFrom: .default,
                configure: configure
            ),
            theme: theme
        )
    }

    /// Creates a controller that loads its configuration from a file.
    public convenience init(
        configFilePath: String?,
        theme: TerminalTheme = .default
    ) {
        guard let configFilePath else {
            self.init(configSource: .none, theme: theme)
            return
        }
        self.init(configSource: .file(configFilePath), theme: theme)
    }

    /// Low-level initialiser for full control over the config source.
    public init(
        configSource: ConfigSource = .none,
        theme: TerminalTheme = .default,
        terminalConfiguration: TerminalConfiguration = .init()
    ) {
        Self.initializeRuntimeIfNeeded()

        baseConfigSource = configSource
        self.theme = theme
        self.terminalConfiguration = terminalConfiguration
        self.configSource = configSource

        // Load the base config (without theme) so ghostty validates it.
        applyInitialConfig(source: configSource)
        baseConfigTemplate = renderedConfigContents

        // Now apply theme on top and push to ghostty.
        reconfigure()
        createApp()
    }

    // MARK: - Color Scheme

    /// Updates the active color scheme and reconfigures the terminal.
    ///
    /// Called by platform views when the OS appearance changes. This is
    /// the only method views need to call — the controller handles all
    /// config resolution internally.
    public func setColorScheme(_ scheme: TerminalColorScheme) {
        setColorScheme(scheme, willChange: nil)
    }

    @discardableResult
    func setColorScheme(
        _ scheme: TerminalColorScheme,
        willChange: (() -> Void)?
    ) -> Bool {
        let previous = effectiveColorScheme
        guard scheme != previous else {
            if let app {
                ghostty_app_set_color_scheme(app, scheme.ghosttyValue)
            }
            return false
        }

        let resolved = resolveEffectiveConfig(colorScheme: scheme)
        guard applyResolvedConfig(
            resolved,
            willChange: willChange,
            applyState: { effectiveColorScheme = scheme }
        ) else {
            return false
        }

        if let app {
            ghostty_app_set_color_scheme(app, scheme.ghosttyValue)
        }

        return true
    }

    // MARK: - Theme

    /// Updates the theme and reconfigures the terminal.
    @discardableResult
    public func setTheme(_ theme: TerminalTheme) -> Bool {
        setTheme(theme, willChange: nil)
    }

    @discardableResult
    func setTheme(
        _ theme: TerminalTheme,
        willChange: (() -> Void)?
    ) -> Bool {
        guard theme != self.theme else { return false }
        let resolved = resolveEffectiveConfig(theme: theme)
        return applyResolvedConfig(
            resolved,
            willChange: willChange,
            applyState: { self.theme = theme }
        )
    }

    // MARK: - Terminal Configuration

    /// Updates per-session configuration overrides and reconfigures.
    @discardableResult
    public func setTerminalConfiguration(
        _ terminalConfiguration: TerminalConfiguration
    ) -> Bool {
        setTerminalConfiguration(terminalConfiguration, willChange: nil)
    }

    @discardableResult
    func setTerminalConfiguration(
        _ terminalConfiguration: TerminalConfiguration,
        willChange: (() -> Void)?
    ) -> Bool {
        guard terminalConfiguration != self.terminalConfiguration else { return false }
        let resolved = resolveEffectiveConfig(terminalConfiguration: terminalConfiguration)
        return applyResolvedConfig(
            resolved,
            willChange: willChange,
            applyState: { self.terminalConfiguration = terminalConfiguration }
        )
    }

    // MARK: - Config Resolution

    @discardableResult
    private func reconfigure() -> Bool {
        applyResolvedConfig(resolveEffectiveConfig(), willChange: nil)
    }

    private func resolveEffectiveConfig() -> (
        source: ConfigSource, contents: String
    ) {
        resolveEffectiveConfig(
            theme: theme,
            terminalConfiguration: terminalConfiguration,
            colorScheme: effectiveColorScheme
        )
    }

    private func resolveEffectiveConfig(
        theme: TerminalTheme? = nil,
        terminalConfiguration: TerminalConfiguration? = nil,
        colorScheme: TerminalColorScheme? = nil
    ) -> (source: ConfigSource, contents: String) {
        let nextTheme = theme ?? self.theme
        let nextTerminalConfiguration = terminalConfiguration ?? self.terminalConfiguration
        let nextColorScheme = colorScheme ?? effectiveColorScheme
        let themeConfig = nextTheme.configuration(for: nextColorScheme)
        if nextTerminalConfiguration.isEmpty, themeConfig.isEmpty {
            return (baseConfigSource, baseConfigTemplate)
        }

        let contents = GhosttyConfigRenderer.render(
            baseContents: baseConfigTemplate,
            configuration: nextTerminalConfiguration,
            theme: themeConfig
        )
        return (.generated(contents), contents)
    }

    // MARK: - Tick

    public func tick() {
        guard let app else { return }
        appTickCount += 1
        ghostty_app_tick(app)
        onTickForTesting?()
    }

    /// juancode patch: coalesce `ghostty_app_tick` to at most once per main-runloop
    /// turn so multiple surfaces ticking in the same frame do not each re-tick the
    /// shared app.
    func tickOncePerRunloopTurn() {
        guard !appTickedThisTurn else { return }
        appTickedThisTurn = true
        tick()
        scheduleAppTickResetIfNeeded()
    }

    private func scheduleAppTickResetIfNeeded() {
        guard !appTickResetScheduled else { return }
        appTickResetScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.appTickedThisTurn = false
            self.appTickResetScheduled = false
        }
    }

    /// Called from the C wakeup callback (possibly on a background thread):
    /// coalesces bursts of background wakeups into one main-queue drain.
    nonisolated func scheduleWakeupFromRuntime() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                handleWakeup()
            }
            return
        }
        guard wakeupGate.beginSchedule() else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.wakeupGate.finishSchedule()
            MainActor.assumeIsolated {
                self.handleWakeup()
            }
        }
    }

    /// Records that `ghostty_app_tick` dispatched a surface-targeted action so
    /// `handleWakeup()` skips broadcasting a full redraw to idle sibling surfaces.
    func noteSurfaceActionDispatched() {
        if handlingWakeup {
            wakeupDispatchedSurfaceAction = true
        }
    }

    /// juancode patch: the app tick is never gated on a surface being renderable.
    /// `ghostty_app_tick` is the only thing that drains the app mailbox, and every
    /// surface's io thread pushes into that mailbox and blocks while it is full.
    /// Upstream skipped the tick while its surface was occluded, which on a hidden
    /// pane that kept streaming starved the mailbox and wedged the io thread
    /// (juancode-o9h2). On a shared app the same gate would let one hidden pane wedge
    /// every pane.
    ///
    /// When `tick()` dispatches surface-targeted actions (e.g. `GHOSTTY_ACTION_RENDER`,
    /// `GHOSTTY_ACTION_SCROLLBAR`, `GHOSTTY_ACTION_SET_TITLE`), those actions already
    /// route to the owning surface's bridge, so idle sibling surfaces are not forced
    /// to redraw. Only an untargeted/app-level wakeup fans out to all observers.
    func handleWakeup() {
        let wasHandling = handlingWakeup
        let previousDispatched = wakeupDispatchedSurfaceAction
        handlingWakeup = true
        wakeupDispatchedSurfaceAction = false

        appTickedThisTurn = true
        tick()

        let dispatchedSurfaceAction = wakeupDispatchedSurfaceAction
        handlingWakeup = wasHandling
        wakeupDispatchedSurfaceAction = previousDispatched || dispatchedSurfaceAction

        if !dispatchedSurfaceAction {
            for handler in Array(wakeupObservers.values) {
                handler()
            }
        }
        // Scheduled after any per-surface `requestImmediateTick()` so ticks queued
        // for this wakeup reuse the `ghostty_app_tick` that just drained the mailbox.
        scheduleAppTickResetIfNeeded()
    }

    func addWakeupObserver(_ owner: AnyObject, _ handler: @escaping () -> Void) {
        wakeupObservers[ObjectIdentifier(owner)] = handler
    }

    func removeWakeupObserver(_ owner: AnyObject) {
        wakeupObservers.removeValue(forKey: ObjectIdentifier(owner))
    }

    var wakeupObserverCount: Int {
        wakeupObservers.count
    }

    private static func initializeRuntimeIfNeeded() {
        guard !runtimeInitialized else { return }
        runtimeInitialized = true
        ghostty_init(0, nil)
    }

    deinit {
        if let app { ghostty_app_free(app) }
        if let config { ghostty_config_free(config) }
        if let managedConfigURL {
            try? FileManager.default.removeItem(at: managedConfigURL)
        }
    }
}

private final class WakeupScheduleGate: @unchecked Sendable {
    private let lock = NSLock()
    private var scheduled = false

    func beginSchedule() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    func finishSchedule() {
        lock.lock()
        scheduled = false
        lock.unlock()
    }
}
