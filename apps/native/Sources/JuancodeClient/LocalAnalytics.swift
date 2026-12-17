import Foundation
import JuancodeCore

/// Local usage analytics: discrete UI actions, batched to the daemon's
/// `POST /api/analytics/events` and read back for Settings -> Usage.
///
/// `record` is what a click handler calls, so it does nothing but take a lock and write
/// one slot of a fixed ring: no encoding, no I/O, no observable state. A detached task
/// drains the ring every `interval` or once `batchSize` events wait, and a failed POST
/// is dropped without a word, since a lost click count is worth less than a UI that
/// stalls or alerts over it. Never record prompt text, titles, paths or output: names
/// are fixed identifiers like `panel.github`.
public final class LocalAnalytics: @unchecked Sendable {
    public struct Event: Encodable, Sendable, Equatable {
        public let ts: Int64
        public let kind: String
        public let name: String
        public let source: String?
        public let provider: String?
        public let model: String?
        public let sessionId: String?
        public let meta: [String: String]?
    }

    public static let capacity = 256
    public static let batchSize = 32
    /// The daemon refuses a POST carrying more than this.
    static let maxPerPost = 100

    public let baseURL: String
    public let enabled: Bool
    private let interval: Duration?
    private let post: @Sendable (URLRequest) async -> Void

    private let lock = NSLock()
    private var ring = [Event?](repeating: nil, count: LocalAnalytics.capacity)
    private var head = 0
    private var count = 0
    private var flushing = false
    private var timerStarted = false

    /// `interval: nil` turns the periodic flush off (tests); `post` replaces the network.
    public init(baseURL: String,
                enabled: Bool = LocalAnalytics.enabledByEnvironment,
                interval: Duration? = .seconds(10),
                post: (@Sendable (URLRequest) async -> Void)? = nil) {
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.enabled = enabled
        self.interval = interval
        self.post = post ?? { request in _ = try? await URLSession.shared.data(for: request) }
    }

    /// `JUANCODE_ANALYTICS=0|false|no|off` turns recording off, matching the daemon.
    public static var enabledByEnvironment: Bool {
        let raw = ProcessInfo.processInfo.environment["JUANCODE_ANALYTICS"]?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return !["0", "false", "no", "off"].contains(raw)
    }

    // MARK: - one client per daemon

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: LocalAnalytics] = [:]

    /// The shared client for `baseURL`, so every caller feeds one ring.
    public static func shared(baseURL: String) -> LocalAnalytics {
        registryLock.withLock {
            if let existing = registry[baseURL] { return existing }
            let made = LocalAnalytics(baseURL: baseURL)
            registry[baseURL] = made
            return made
        }
    }

    /// The client the app records through, set once the core connects. Nil (no HTTP
    /// surface, e.g. a remote host) makes `track` a no-op.
    nonisolated(unsafe) public static var current: LocalAnalytics?

    /// `record` on `current`, for UI call sites.
    public static func track(_ name: String, kind: String = "ui", source: String? = nil,
                             provider: String? = nil, model: String? = nil,
                             sessionId: String? = nil, meta: [String: String]? = nil) {
        current?.record(kind: kind, name: name, source: source, provider: provider,
                        model: model, sessionId: sessionId, meta: meta)
    }

    // MARK: - recording

    public func record(kind: String, name: String, source: String? = nil,
                       provider: String? = nil, model: String? = nil,
                       sessionId: String? = nil, meta: [String: String]? = nil) {
        guard enabled else { return }
        let event = Event(ts: Int64(Date().timeIntervalSince1970 * 1000), kind: kind, name: name,
                          source: source, provider: provider, model: model,
                          sessionId: sessionId, meta: meta)
        let (kick, startTimer): (Bool, Bool) = lock.withLock {
            ring[(head + count) % Self.capacity] = event
            if count == Self.capacity { head = (head + 1) % Self.capacity } else { count += 1 }
            let kick = count >= Self.batchSize && !flushing
            if kick { flushing = true }
            let start = interval != nil && !timerStarted
            if start { timerStarted = true }
            return (kick, start)
        }
        if kick { Task.detached(priority: .utility) { [self] in await drain() } }
        if startTimer, let interval {
            Task.detached(priority: .utility) { [weak self] in
                while true {
                    await Nap.duration(interval)
                    guard let self else { return }
                    await self.flush()
                }
            }
        }
    }

    /// Hold the flush as if one were running, so the ring can overflow (tests).
    func lockFlushForTesting() { lock.withLock { flushing = true } }

    /// The events waiting, oldest first (tests).
    func buffered() -> [Event] {
        lock.withLock { (0..<count).compactMap { ring[(head + $0) % Self.capacity] } }
    }

    /// Take up to `limit` oldest events out of the ring.
    private func take(_ limit: Int) -> [Event] {
        lock.withLock {
            let n = min(limit, count)
            let out = (0..<n).compactMap { ring[(head + $0) % Self.capacity] }
            for i in 0..<n { ring[(head + i) % Self.capacity] = nil }
            head = (head + n) % Self.capacity
            count -= n
            return out
        }
    }

    /// Send everything buffered now. A flush already running absorbs this one.
    public func flush() async {
        let start = lock.withLock { () -> Bool in
            guard !flushing, count > 0 else { return false }
            flushing = true
            return true
        }
        if start { await drain() }
    }

    /// Called with `flushing` already claimed.
    private func drain() async {
        while true {
            let batch = take(Self.maxPerPost)
            if batch.isEmpty { break }
            if let request = Self.eventsRequest(baseURL: baseURL, events: batch) { await post(request) }
        }
        lock.withLock { flushing = false }
    }

    /// Quit-time flush: waits at most `timeout` for the POST, since the process is going.
    public func flushBlocking(timeout: TimeInterval = 0.5) {
        guard enabled else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached { [self] in
            await flush()
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    // MARK: - wire

    static func eventsRequest(baseURL: String, events: [Event]) -> URLRequest? {
        struct Body: Encodable { let events: [Event] }
        guard let url = URL(string: baseURL + "/api/analytics/events"),
              let body = try? JSONEncoder().encode(Body(events: events)) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    /// `GET /api/analytics/summary`; `days: nil` asks for all time. Nil when the read fails.
    public func fetchSummary(days: Int?) async -> AnalyticsSummary? {
        guard var comps = URLComponents(string: baseURL + "/api/analytics/summary") else { return nil }
        comps.queryItems = [URLQueryItem(name: "days", value: days.map(String.init) ?? "all")]
        guard let url = comps.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true
        else { return nil }
        return try? JSONDecoder().decode(AnalyticsSummary.self, from: data)
    }

    /// `DELETE /api/analytics/events`. True when the daemon cleared them.
    public func clearEvents() async -> Bool {
        guard let url = URL(string: baseURL + "/api/analytics/events") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 10
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
    }
}

// MARK: - the summary, as juancoded-persistence serves it

public struct AnalyticsSummary: Codable, Sendable, Equatable {
    public struct Window: Codable, Sendable, Equatable {
        public let fromMs: Int64?
        public let toMs: Int64?
    }
    public struct Sessions: Codable, Sendable, Equatable {
        public let total: Int
        public let agent: Int
        public let editor: Int
        public let worktree: Int
        public let mainCheckout: Int
        public let dispatched: Int
        public let promptFailures: Int
        public let totalTokens: Int64
        public let costUsd: Double
        public let medianDurationMs: Double?
    }
    public struct Lifecycle: Codable, Sendable, Equatable {
        public let created: Int
        public let createFailed: Int
        public let resumed: Int
        public let restartedFresh: Int
        public let slept: Int
        public let exited: Int
        public let deleted: Int
        public let promptFailed: Int
    }
    public struct Provider: Codable, Sendable, Equatable {
        public let provider: String
        public let sessions: Int
        public let worktree: Int
        public let totalTokens: Int64
        public let costUsd: Double
        public let avgDurationMs: Double?
        public let promptFailures: Int
        public let createFailures: Int
    }
    public struct Model: Codable, Sendable, Equatable {
        public let model: String
        public let sessions: Int
        public let totalTokens: Int64
        public let costUsd: Double
    }
    public struct UiAction: Codable, Sendable, Equatable {
        public let name: String
        public let kind: String
        public let source: String?
        public let count: Int
    }
    public struct Category: Codable, Sendable, Equatable {
        public let category: String
        public let count: Int
    }
    public struct Ui: Codable, Sendable, Equatable {
        public let topActions: [UiAction]
        public let byCategory: [Category]
    }
    public struct Day: Codable, Sendable, Equatable {
        public let date: String
        public let sessions: Int
        public let uiEvents: Int
        public let costUsd: Double
    }

    public let window: Window
    public let sessions: Sessions
    public let lifecycle: Lifecycle
    public let providers: [Provider]
    public let models: [Model]
    public let ui: Ui
    public let daily: [Day]
}
