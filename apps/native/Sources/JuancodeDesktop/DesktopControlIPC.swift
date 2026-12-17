import Foundation
import Darwin

/// The handler must call `revalidate` again inside its grant/input serialization boundary immediately before input.
public struct DesktopControlOperation: Sendable {
    public let request: DesktopControlRequest
    public let context: DesktopAuthenticatedContext
    public let revalidate: @Sendable () throws -> Void
}

/// Local-only listener. All socket state is confined to `queue`; handlers run in cancellable tasks.
/// No listener is installed automatically, and the default handler always returns ungranted.
public final class DesktopControlIPC: @unchecked Sendable {
    public typealias Handler = @Sendable (DesktopControlOperation) async -> DesktopControlResponse
    public typealias Invalidate = @Sendable (DesktopAuthenticatedContext, DesktopControlError) -> Void
    private let queue = DispatchQueue(label: "juancode.desktop-control.ipc")
    private let identity: DesktopControlIdentity
    private let handler: Handler
    private let invalidate: Invalidate
    private var listener: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var clients: [Int32: Client] = [:]
    private var socketPath: String?
    private var socketInode: ino_t?

    private final class OperationLifetime: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        func validate() throws {
            try lock.withLock { if cancelled { throw DesktopControlError.cancelled } }
        }
    }

    private final class Client {
        let fd: Int32
        let context: DesktopAuthenticatedContext
        let reader: DispatchSourceRead
        var writer: DispatchSourceWrite?
        var input = Data()
        var output = Data()
        var pending: (id: String, token: UUID, lifetime: OperationLifetime, task: Task<Void, Never>)?
        var deadline = Date().addingTimeInterval(30)
        init(fd: Int32, context: DesktopAuthenticatedContext, reader: DispatchSourceRead) {
            self.fd = fd; self.context = context; self.reader = reader
        }
    }

    public init(identity: DesktopControlIdentity,
                handler: @escaping Handler = { DesktopControlResponse(id: $0.request.id, error: .ungranted) },
                invalidate: @escaping Invalidate = { _, _ in }) {
        self.identity = identity; self.handler = handler; self.invalidate = invalidate
    }

    /// Local consent UI only: credentials already verified at accept; recheck on selection.
    public func consentContexts() -> [DesktopAuthenticatedContext] {
        queue.sync { clients.values.compactMap { client in
            guard (try? identity.revalidate(client.context)) != nil else { return nil }
            return client.context
        } }
    }

    public func revalidateConsent(_ context: DesktopAuthenticatedContext) throws {
        // Do not acquire the IPC queue under the grant lock: invalidation runs
        // from that queue into the grant. Kernel identity is independently safe.
        try identity.revalidate(context)
    }

    /// Start under the real user's home. An existing socket is refused, never stolen or blindly unlinked.
    public func start(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        try queue.sync {
            guard listener == nil else { throw DesktopControlError.unavailable }
            let directory = home.appendingPathComponent(".juancode/desktop-control", isDirectory: true)
            try Self.prepareDirectory(directory, home: home)
            let path = directory.appendingPathComponent("native.sock").path
            var address = try Self.address(path)
            var statbuf = stat()
            guard lstat(path, &statbuf) != 0, errno == ENOENT else { throw DesktopControlError.denied }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw DesktopControlError.unavailable }
            var bound = false
            do {
                try Self.configure(fd)
                let result = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
                }
                guard result == 0 else { throw DesktopControlError.unavailable }
                bound = true
                guard chmod(path, 0o600) == 0, lstat(path, &statbuf) == 0,
                      statbuf.st_uid == geteuid(), statbuf.st_mode & S_IFMT == S_IFSOCK,
                      listen(fd, 16) == 0 else { throw DesktopControlError.denied }
                socketPath = path; socketInode = statbuf.st_ino
                let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                reader.setEventHandler { [weak self] in self?.acceptClients(fd) }
                reader.setCancelHandler { Darwin.close(fd) }
                listener = reader
                reader.resume()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
                timer.setEventHandler { [weak self] in self?.checkLifetimes() }
                self.timer = timer
                timer.resume()
            } catch {
                Darwin.close(fd)
                if bound { unlink(path) }
                throw error
            }
        }
    }

    /// Synchronous invalidation precedes cancellation/close; safe for the grant owner to use on app exit.
    public func stop() {
        queue.sync {
            timer?.cancel(); timer = nil
            listener?.cancel(); listener = nil
            for fd in Array(clients.keys) { closeClient(fd, reason: .revoked) }
            if let path = socketPath, let inode = socketInode {
                var info = stat()
                if lstat(path, &info) == 0, info.st_ino == inode, info.st_uid == geteuid(),
                   info.st_mode & S_IFMT == S_IFSOCK { unlink(path) }
            }
            socketPath = nil; socketInode = nil
        }
    }

    /// Revocation invalidates pending work and targets on every connection before returning.
    public func revoke() {
        queue.sync { for fd in Array(clients.keys) { closeClient(fd, reason: .revoked) } }
    }

    deinit {
        // Owners call stop before release; weak dispatch/task callbacks do not keep the listener alive.
        timer?.cancel(); listener?.cancel()
        for client in clients.values {
            client.pending?.lifetime.cancel()
            invalidate(client.context, .revoked)
            client.pending?.task.cancel(); client.writer?.cancel(); client.reader.cancel()
        }
        if let path = socketPath, let inode = socketInode {
            var info = stat()
            if lstat(path, &info) == 0, info.st_ino == inode, info.st_uid == geteuid() { unlink(path) }
        }
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.contains(0), bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw DesktopControlError.unavailable
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout.size(ofValue: address))
        withUnsafeMutableBytes(of: &address.sun_path) { raw in raw.copyBytes(from: bytes + [0]) }
        return address
    }

    private static func configure(_ fd: Int32) throws {
        var one: Int32 = 1
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0 else {
            throw DesktopControlError.unavailable
        }
    }

    static func prepareDirectory(_ directory: URL, home: URL) throws {
        // Refuse symlinks in every existing ancestor, including the home itself.
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in directory.pathComponents.dropFirst() {
            current.appendPathComponent(component)
            var info = stat()
            if lstat(current.path, &info) != 0 {
                guard errno == ENOENT, current.path.hasPrefix(home.path + "/"),
                      mkdir(current.path, 0o700) == 0, lstat(current.path, &info) == 0 else {
                    throw DesktopControlError.denied
                }
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw DesktopControlError.denied }
            if current.path == home.path || current.path.hasPrefix(home.path + "/") {
                guard info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw DesktopControlError.denied }
            }
            if current.path == directory.path {
                guard info.st_mode & 0o777 == 0o700 else { throw DesktopControlError.denied }
            }
        }
    }

    private func acceptClients(_ listenerFD: Int32) {
        // Bounded accept/read batches keep cancellation and lifecycle work responsive.
        for _ in 0..<16 {
            let fd = accept(listenerFD, nil, nil)
            if fd < 0 { return }
            do {
                guard clients.count < 16 else { throw DesktopControlError.unavailable }
                try Self.configure(fd)
                let context = try identity.authenticate(peer: DesktopPeer.read(socket: fd))
                let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                let client = Client(fd: fd, context: context, reader: reader)
                clients[fd] = client
                reader.setEventHandler { [weak self] in self?.readClient(fd) }
                // The reader owns the fd until all of its events have drained.
                reader.setCancelHandler { Darwin.close(fd) }
                reader.resume()
            } catch { Darwin.close(fd) }
        }
    }

    private func readClient(_ fd: Int32) {
        guard let client = clients[fd] else { return }
        var bytes = [UInt8](repeating: 0, count: 16_384)
        for _ in 0..<64 {
            let count = recv(fd, &bytes, bytes.count, 0)
            if count == 0 { closeClient(fd, reason: .cancelled); return }
            if count < 0 {
                if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { closeClient(fd, reason: .unavailable) }
                return
            }
            client.input.append(contentsOf: bytes.prefix(count))
            while let end = client.input.firstIndex(of: 10) {
                let frame = Data(client.input[..<end])
                client.input.removeSubrange(...end)
                do {
                    try handle(DesktopControlRequest.decode(frame), client: client)
                } catch {
                    closeClient(fd, reason: .invalid_request); return
                }
                guard clients[fd] === client else { return }
            }
            if client.input.count > DesktopControlProtocol.requestLimit { closeClient(fd, reason: .invalid_request); return }
        }
    }

    private func handle(_ request: DesktopControlRequest, client: Client) throws {
        try identity.revalidate(client.context)
        if request.op == .cancel {
            guard let pending = client.pending, pending.id == request.cancelId, request.id != pending.id else {
                try send(DesktopControlResponse(id: request.id, error: .invalid_request), client: client); return
            }
            client.deadline = Date().addingTimeInterval(30)
            pending.lifetime.cancel()
            invalidate(client.context, .cancelled)
            client.pending = nil; pending.task.cancel()
            try send(DesktopControlResponse(id: pending.id, error: .cancelled), client: client)
            try send(DesktopControlResponse(id: request.id), client: client)
            return
        }
        guard client.pending == nil, client.output.isEmpty else {
            throw DesktopControlError.invalid_request
        }
        client.deadline = Date().addingTimeInterval(30)
        let context = client.context
        let identity = self.identity
        let token = UUID()
        let lifetime = OperationLifetime()
        let operation = DesktopControlOperation(request: request, context: context, revalidate: {
            try lifetime.validate()
            try Task.checkCancellation()
            try identity.revalidate(context)
        })
        let handler = self.handler
        let fd = client.fd
        let task = Task { [weak self] in
            let response = await handler(operation)
            self?.queue.async { [weak self] in
                guard let self, let client = self.clients[fd], client.context == context,
                      client.pending?.token == token else { return }
                do {
                    try identity.revalidate(context)
                    guard response.id == request.id else { throw DesktopControlError.unavailable }
                    lifetime.cancel()
                    client.pending = nil
                    try self.send(response, client: client)
                } catch { self.closeClient(fd, reason: .denied) }
            }
        }
        client.pending = (request.id, token, lifetime, task)
    }

    private func send(_ response: DesktopControlResponse, client: Client) throws {
        var data = try JSONEncoder().encode(response)
        guard data.count <= DesktopControlProtocol.responseLimit,
              client.output.count + data.count + 1 <= DesktopControlProtocol.responseLimit + 1 else {
            throw DesktopControlError.unavailable
        }
        data.append(10)
        client.output.append(data)
        flush(client)
    }

    private func flush(_ client: Client) {
        do { try identity.revalidate(client.context) }
        catch { closeClient(client.fd, reason: .denied); return }
        while !client.output.isEmpty {
            let sent = client.output.withUnsafeBytes { Darwin.send(client.fd, $0.baseAddress, $0.count, 0) }
            if sent > 0 { client.output.removeFirst(sent); continue }
            if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                if client.writer == nil {
                    let fd = client.fd
                    let writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                    writer.setEventHandler { [weak self] in
                        guard let self, let client = self.clients[fd] else { return }
                        self.flush(client)
                    }
                    client.writer = writer; writer.resume()
                }
                return
            }
            closeClient(client.fd, reason: .unavailable); return
        }
        client.writer?.cancel(); client.writer = nil
    }

    private func checkLifetimes() {
        for client in Array(clients.values) {
            do {
                guard Date() < client.deadline else { throw DesktopControlError.cancelled }
                try identity.revalidate(client.context)
            } catch { closeClient(client.fd, reason: .cancelled) }
        }
    }

    private func closeClient(_ fd: Int32, reason: DesktopControlError) {
        guard let client = clients.removeValue(forKey: fd) else { return }
        client.pending?.lifetime.cancel()
        invalidate(client.context, reason)
        client.pending?.task.cancel()
        client.writer?.cancel(); client.reader.cancel()
    }
}
