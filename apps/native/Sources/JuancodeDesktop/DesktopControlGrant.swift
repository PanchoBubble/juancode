import Foundation

/// Retained native window identity; implementations must recheck process birth, AX/CG
/// correspondence, focus and permissions. Labels are display-only, never selectors.
public protocol DesktopControlWindow: Sendable {
    var label: String { get }
    func validate() throws
    func validateForOperation() throws
}

/// Preparation may await bounded work; the only side effect is a synchronous commit
/// under the grant lock. Backends must never issue input from preparation/cancellation.
public protocol DesktopControlBackend: Sendable {
    func prepare(_ operation: DesktopControlOperation, window: any DesktopControlWindow,
                 generation: UUID) async throws -> DesktopControlPrepared
    func cancel(connection: UUID)
}

/// Capture initiation must execute synchronously inside the grant/revoke boundary.
/// The closure must only enqueue the one-shot request, never wait for its callback.
public protocol DesktopControlCaptureBackend: DesktopControlBackend {
    func prepare(_ operation: DesktopControlOperation, window: any DesktopControlWindow,
                 generation: UUID,
                 authorize: @escaping @Sendable (@Sendable () throws -> Void) throws -> Void) async throws -> DesktopControlPrepared
}

public struct DesktopControlPrepared: Sendable {
    public let commit: @Sendable () throws -> DesktopControlResponse
    public init(commit: @escaping @Sendable () throws -> DesktopControlResponse) { self.commit = commit }
}

public struct DesktopControlUnavailableBackend: DesktopControlBackend {
    public init() {}
    public func prepare(_ operation: DesktopControlOperation, window: any DesktopControlWindow,
                        generation: UUID) async throws -> DesktopControlPrepared {
        throw DesktopControlError.unavailable
    }
    public func cancel(connection: UUID) {}
}

/// One instance per app, shared by every consent surface and IPC connection.
/// Lock ordering: IPC may call invalidate; this object never calls back into IPC.
public final class DesktopControlGrant: @unchecked Sendable {
    private struct Owner {
        let context: DesktopAuthenticatedContext
        let window: any DesktopControlWindow
        let generation: UUID
        let revalidate: @Sendable () throws -> Void
    }
    private let lock = NSLock()
    private var owner: Owner?
    private var invalidated = Set<UUID>()
    private var pending: [UUID: UUID] = [:]
    private let backend: any DesktopControlBackend

    public init(backend: any DesktopControlBackend = DesktopControlUnavailableBackend()) {
        self.backend = backend
    }

    /// Only the local consent UI calls this after explicit approval. Replacement
    /// requires a separate revoke; reconnect never inherits the previous owner.
    public func approve(_ context: DesktopAuthenticatedContext, window: any DesktopControlWindow,
                        revalidate: @escaping @Sendable () throws -> Void) throws {
        try lock.withLock {
            guard owner == nil else { throw DesktopControlError.denied }
            guard !invalidated.contains(context.connectionID) else { throw DesktopControlError.revoked }
            try revalidate()
            try window.validate()
            owner = Owner(context: context, window: window, generation: UUID(), revalidate: revalidate)
        }
    }

    public var ownerLabel: String? { lock.withLock { owner.map { "\($0.context.sessionID) — \($0.window.label)" } } }

    public func revoke() {
        let connection: UUID? = lock.withLock {
            guard let current = owner else { return nil }
            owner = nil
            pending[current.context.connectionID] = nil
            invalidated.insert(current.context.connectionID)
            return current.context.connectionID
        }
        if let connection { backend.cancel(connection: connection) }
    }

    /// Cancelling an operation also revokes its grant: no stale targets survive.
    public func invalidate(_ context: DesktopAuthenticatedContext, reason: DesktopControlError) {
        lock.withLock {
            invalidated.insert(context.connectionID)
            pending[context.connectionID] = nil
            if owner?.context.connectionID == context.connectionID { owner = nil }
        }
        backend.cancel(connection: context.connectionID)
    }

    public func validateOwner() {
        let connection: UUID? = lock.withLock {
            guard let current = owner else { return nil }
            do { try current.revalidate(); try current.window.validate(); return nil }
            catch {
                owner = nil; pending[current.context.connectionID] = nil
                invalidated.insert(current.context.connectionID)
                return current.context.connectionID
            }
        }
        if let connection { backend.cancel(connection: connection) }
    }

    private func checked(_ operation: DesktopControlOperation) throws -> Owner {
        try operation.revalidate()
        guard !invalidated.contains(operation.context.connectionID) else { throw DesktopControlError.revoked }
        guard let owner else { throw DesktopControlError.ungranted }
        guard owner.context.sessionID == operation.context.sessionID else { throw DesktopControlError.wrong_session }
        guard owner.context == operation.context else { throw DesktopControlError.denied }
        do { try owner.window.validateForOperation() }
        catch {
            self.owner = nil
            invalidated.insert(operation.context.connectionID)
            pending[operation.context.connectionID] = nil
            throw DesktopControlError.revoked
        }
        return owner
    }

    public func handle(_ operation: DesktopControlOperation) async -> DesktopControlResponse {
        let token = UUID()
        do {
            let current = try lock.withLock {
                let current = try checked(operation)
                guard pending[operation.context.connectionID] == nil else { throw DesktopControlError.denied }
                pending[operation.context.connectionID] = token
                return current
            }
            let prepared: DesktopControlPrepared
            if let capture = backend as? any DesktopControlCaptureBackend {
                prepared = try await capture.prepare(operation, window: current.window, generation: current.generation) { start in
                    try self.lock.withLock {
                        let live = try self.checked(operation)
                        guard live.generation == current.generation,
                              self.pending[operation.context.connectionID] == token else { throw DesktopControlError.revoked }
                        try start()
                    }
                }
            } else {
                prepared = try await backend.prepare(operation, window: current.window, generation: current.generation)
            }
            return try lock.withLock {
                let live = try checked(operation)
                guard live.generation == current.generation,
                      pending[operation.context.connectionID] == token else { throw DesktopControlError.revoked }
                defer { pending[operation.context.connectionID] = nil }
                // Revalidate inside the same boundary as revoke and the actual input.
                try Task.checkCancellation()
                try operation.revalidate()
                return try prepared.commit()
            }
        } catch {
            lock.withLock {
                if pending[operation.context.connectionID] == token { pending[operation.context.connectionID] = nil }
            }
            backend.cancel(connection: operation.context.connectionID)
            return DesktopControlResponse(id: operation.request.id,
                                          error: (error as? DesktopControlError) ?? (error is CancellationError ? .cancelled : .denied))
        }
    }
}
