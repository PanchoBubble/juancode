import Foundation
@preconcurrency import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

/// The consent window retains the AX identity and revalidates its process birth and
/// unique AX/CG correspondence. This identity is never reconstructed from a title.
public protocol DesktopControlCaptureWindow: DesktopControlWindow {
    var captureIdentity: DesktopCaptureIdentity { get }
}

public struct DesktopCaptureIdentity: Sendable, Equatable {
    public let windowID: CGWindowID
    public let pid: Int32
    public let bounds: CGRect
    public init(windowID: CGWindowID, pid: Int32, bounds: CGRect) {
        self.windowID = windowID; self.pid = pid; self.bounds = bounds
    }
    func uniqueIndex(in candidates: [DesktopCaptureIdentity]) throws -> Int {
        let indices = candidates.indices.filter { candidates[$0].windowID == windowID }
        guard indices.count == 1, let index = indices.first, candidates[index] == self else {
            throw DesktopControlError.revoked
        }
        return index
    }
}

/// Callback sources must use start for the actual one-shot capture initiation. Cancellation discards
/// callbacks; SCScreenshotManager has no OS cancellation API and no stream is created.
public protocol DesktopCaptureSource: Sendable {
    func permitted() -> Bool
    func capture(_ identity: DesktopCaptureIdentity, width: Int, height: Int,
                 start: @escaping @Sendable (@Sendable () throws -> Void) throws -> Void,
                 check: @escaping @Sendable () throws -> Void,
                 completion: @escaping @Sendable (Result<Data, Error>) -> Void)
}

/// A single completion gate releases its waiter on deadline/cancel even if an OS
/// callback never arrives. Late callbacks cannot retain or publish image data.
private final class CaptureWaiter: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var result: Result<Data, Error>?
    private var finished = false
    func install(_ continuation: CheckedContinuation<Data, Error>) {
        lock.lock()
        if let result { lock.unlock(); continuation.resume(with: result) }
        else { self.continuation = continuation; lock.unlock() }
    }
    func finish(_ result: Result<Data, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { self.result = result }
        lock.unlock()
        continuation?.resume(with: result)
    }
    func start(_ body: @Sendable () throws -> Void) throws {
        try lock.withLock { try check(); try body() }
    }
    func check() throws {
        try lock.withLock { if finished { throw DesktopControlError.cancelled } }
    }
}

public final class DesktopControlCapture: DesktopControlCaptureBackend, @unchecked Sendable {
    public static let maxDimension = 1024
    public static let maxPNGBytes = 3 * 1024 * 1024
    public static let deadline: TimeInterval = 2
    private let ax: any DesktopControlBackend
    private let source: any DesktopCaptureSource
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var pending: [UUID: CaptureWaiter] = [:]

    public init(ax: any DesktopControlBackend = DesktopControlAX(),
                source: any DesktopCaptureSource = DesktopSystemCapture(),
                timeout: TimeInterval = DesktopControlCapture.deadline) {
        self.ax = ax; self.source = source; self.timeout = min(max(timeout, 0.001), Self.deadline)
    }
    public func cancel(connection: UUID) {
        ax.cancel(connection: connection)
        lock.withLock { pending.removeValue(forKey: connection) }?.finish(.failure(DesktopControlError.cancelled))
    }
    public func prepare(_ operation: DesktopControlOperation, window: any DesktopControlWindow,
                        generation: UUID) async throws -> DesktopControlPrepared {
        guard operation.request.includeScreenshot != true else { throw DesktopControlError.denied }
        return try await ax.prepare(operation, window: window, generation: generation)
    }
    public func prepare(_ operation: DesktopControlOperation, window: any DesktopControlWindow,
                        generation: UUID,
                        authorize: @escaping @Sendable (@Sendable () throws -> Void) throws -> Void) async throws -> DesktopControlPrepared {
        guard operation.request.includeScreenshot == true else {
            return try await ax.prepare(operation, window: window, generation: generation)
        }
        guard operation.request.op == .observe, let window = window as? any DesktopControlCaptureWindow else {
            throw DesktopControlError.unavailable
        }
        cancel(connection: operation.context.connectionID)
        let waiter = CaptureWaiter()
        lock.withLock { pending[operation.context.connectionID] = waiter }
        defer { _ = lock.withLock { pending.removeValue(forKey: operation.context.connectionID) } }
        let identity = window.captureIdentity
        let end = ProcessInfo.processInfo.systemUptime + timeout
        @Sendable func check() throws {
            try waiter.check()
            try operation.revalidate()
            guard ProcessInfo.processInfo.systemUptime < end else { throw DesktopControlError.unavailable }
            guard source.permitted() else { throw DesktopControlError.denied }
            try window.validateForOperation()
            guard window.captureIdentity == identity else { throw DesktopControlError.revoked }
        }
        try check()
        guard identity.windowID != 0, identity.pid > 0,
              identity.bounds.width.isFinite, identity.bounds.height.isFinite,
              identity.bounds.width >= 1, identity.bounds.height >= 1,
              identity.bounds.width <= 32768, identity.bounds.height <= 32768 else { throw DesktopControlError.unavailable }
        let scale = min(1, Double(Self.maxDimension) / max(identity.bounds.width, identity.bounds.height))
        let width = max(1, Int(identity.bounds.width * scale))
        let height = max(1, Int(identity.bounds.height * scale))
        let request = DesktopControlRequest(v: 1, id: operation.request.id, op: .observe,
            includeScreenshot: false, target: nil, cancelId: nil)
        let observation = try await ax.prepare(DesktopControlOperation(request: request, context: operation.context,
            revalidate: operation.revalidate), window: window, generation: generation)
        try check()
        let timer = DispatchWorkItem { waiter.finish(.failure(DesktopControlError.unavailable)) }
        DispatchQueue.global().asyncAfter(deadline: .now() + max(0, end - ProcessInfo.processInfo.systemUptime), execute: timer)
        defer { timer.cancel() }
        let png = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.install(continuation)
                do {
                    try check()
                    source.capture(identity, width: width, height: height, start: { body in
                        try authorize { try waiter.start { try check(); try body() } }
                    }, check: check) { waiter.finish($0) }
                } catch { waiter.finish(.failure(error)) }
            }
        } onCancel: { waiter.finish(.failure(DesktopControlError.cancelled)) }
        // The capture waiter is completed; final validation is independent of it.
        @Sendable func validateResult() throws {
            try operation.revalidate()
            guard ProcessInfo.processInfo.systemUptime < end else { throw DesktopControlError.unavailable }
            guard source.permitted() else { throw DesktopControlError.denied }
            try window.validateForOperation()
            guard window.captureIdentity == identity else { throw DesktopControlError.revoked }
        }
        try validateResult()
        guard png.count <= Self.maxPNGBytes,
              let image = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetType(image) as String? == UTType.png.identifier,
              CGImageSourceGetCount(image) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let actualWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let actualHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              actualWidth > 0, actualHeight > 0, actualWidth <= width, actualHeight <= height else {
            throw DesktopControlError.unavailable
        }
        let encoded = png.base64EncodedString()
        return DesktopControlPrepared {
            try validateResult()
            let result = try observation.commit()
            try validateResult()
            return DesktopControlResponse(id: result.id, observation: result.observation, image: .init(base64: encoded))
        }
    }
}

public struct DesktopSystemCapture: DesktopCaptureSource {
    public init() {}
    // Preflight only: never trigger a permission prompt on behalf of an agent.
    public func permitted() -> Bool { CGPreflightScreenCaptureAccess() }
    public func capture(_ identity: DesktopCaptureIdentity, width: Int, height: Int,
                        start: @escaping @Sendable (@Sendable () throws -> Void) throws -> Void,
                        check: @escaping @Sendable () throws -> Void,
                        completion: @escaping @Sendable (Result<Data, Error>) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
            do {
                try check()
                guard error == nil, let content, content.windows.count <= 4096 else { throw DesktopControlError.unavailable }
                let index = try identity.uniqueIndex(in: content.windows.map {
                    DesktopCaptureIdentity(windowID: $0.windowID, pid: $0.owningApplication?.processID ?? 0, bounds: $0.frame)
                })
                let selected = content.windows[index]
                guard selected.windowLayer == 0, selected.isOnScreen else {
                    throw DesktopControlError.revoked
                }
                let filter = SCContentFilter(desktopIndependentWindow: selected)
                let configuration = SCStreamConfiguration()
                configuration.width = width; configuration.height = height
                configuration.showsCursor = false
                configuration.ignoreShadowsSingleWindow = true
                configuration.captureResolution = .nominal
                try start {
                    SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
                        do {
                            try check()
                            guard error == nil, let image, image.width > 0, image.height > 0,
                                  image.width <= width, image.height <= height else { throw DesktopControlError.unavailable }
                            let data = NSMutableData()
                            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
                                throw DesktopControlError.unavailable
                            }
                            CGImageDestinationAddImage(destination, image, nil)
                            guard CGImageDestinationFinalize(destination), data.length <= DesktopControlCapture.maxPNGBytes else {
                                throw DesktopControlError.unavailable
                            }
                            try check()
                            completion(.success(data as Data))
                        } catch { completion(.failure(error)) }
                    }
                }
            } catch { completion(.failure(error)) }
        }
    }
}
