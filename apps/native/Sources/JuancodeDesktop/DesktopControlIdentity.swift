import Foundation
import Darwin
import Security
import JuancodeCore

public struct DesktopProcessIdentity: Equatable, Sendable {
    public let pid: Int32
    public let parent: Int32
    public let uid: UInt32
    public let birthSeconds: UInt64
    public let birthMicroseconds: UInt64
    public let executable: String
    public let codeHash: Data
    public let isClaude: Bool
    public let arguments: [String]
}

/// Sources must return complete snapshots or throw; never substitute cached process facts.
public protocol DesktopProcessSource: Sendable {
    func process(_ pid: Int32) throws -> DesktopProcessIdentity
    func children(_ pid: Int32) throws -> [Int32]
    func validatePeer(_ peer: DesktopPeer) throws
}

public struct DesktopSystemProcesses: DesktopProcessSource {
    public init() {}

    public func validatePeer(_ peer: DesktopPeer) throws {
        guard !peer.auditToken.isEmpty else { throw DesktopControlError.denied }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: peer.auditToken] as CFDictionary,
                                            [], &code) == errSecSuccess else { throw DesktopControlError.denied }
    }

    public func process(_ pid: Int32) throws -> DesktopProcessIdentity {
        func bsd() throws -> proc_bsdinfo {
            var value = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: value))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &value, size) == size,
                  value.pbi_status != SZOMB else { throw DesktopControlError.denied }
            return value
        }
        let before = try bsd()
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { throw DesktopControlError.denied }
        let executable = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code else { throw DesktopControlError.denied }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            throw DesktopControlError.denied
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, !hash.isEmpty else {
            throw DesktopControlError.denied
        }
        var requirement: SecRequirement?
        let requirementText = "anchor apple generic and identifier \"com.anthropic.claude-code\" and certificate leaf[subject.OU] = \"Q6L2SF6YDW\""
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess else {
            throw DesktopControlError.denied
        }
        let isClaude = SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        let args = try arguments(pid)
        let after = try bsd()
        guard before.pbi_start_tvsec == after.pbi_start_tvsec,
              before.pbi_start_tvusec == after.pbi_start_tvusec,
              before.pbi_ppid == after.pbi_ppid, before.pbi_uid == after.pbi_uid else {
            throw DesktopControlError.denied
        }
        return DesktopProcessIdentity(pid: pid, parent: Int32(after.pbi_ppid), uid: after.pbi_uid,
                                      birthSeconds: after.pbi_start_tvsec, birthMicroseconds: after.pbi_start_tvusec,
                                      executable: executable, codeHash: hash, isClaude: isClaude, arguments: args)
    }

    public func children(_ pid: Int32) throws -> [Int32] {
        var pids = [Int32](repeating: 0, count: 4096)
        let capacity = Int32(pids.count * MemoryLayout<Int32>.size)
        let bytes = proc_listchildpids(pid, &pids, capacity)
        guard bytes >= 0, bytes < capacity else { throw DesktopControlError.denied }
        return Array(pids.prefix(Int(bytes) / MemoryLayout<Int32>.size)).filter { $0 > 0 }
    }

    private func arguments(_ pid: Int32) throws -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var count = 262_144
        var bytes = [UInt8](repeating: 0, count: count)
        guard sysctl(&mib, 3, &bytes, &count, nil, 0) == 0, count >= 4 else { throw DesktopControlError.denied }
        let argc = bytes.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0, argc <= 4096 else { throw DesktopControlError.denied }
        var index = 4
        while index < count && bytes[index] != 0 { index += 1 }
        while index < count && bytes[index] == 0 { index += 1 }
        var result: [String] = []
        for _ in 0..<argc {
            let start = index
            while index < count && bytes[index] != 0 { index += 1 }
            guard index < count, let arg = String(bytes: bytes[start..<index], encoding: .utf8) else {
                throw DesktopControlError.denied
            }
            result.append(arg)
            index += 1
        }
        return result
    }
}

public struct DesktopPeer: Equatable, Sendable {
    public let pid: Int32
    public let uid: UInt32
    public let auditToken: Data

    /// Only call on a connected local AF_UNIX stream, never a caller-supplied PID.
    public static func read(socket: Int32) throws -> Self {
        var uid: uid_t = 0; var gid: gid_t = 0
        var type: Int32 = 0; var typeSize = socklen_t(MemoryLayout<Int32>.size)
        var token = audit_token_t()
        var tokenSize = socklen_t(MemoryLayout.size(ofValue: token))
        var pid: pid_t = 0; var size = socklen_t(MemoryLayout<pid_t>.size)
        var address = sockaddr_un(); var addressSize = socklen_t(MemoryLayout.size(ofValue: address))
        let familyResult = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(socket, $0, &addressSize) }
        }
        guard familyResult == 0, address.sun_family == AF_UNIX,
              getsockopt(socket, SOL_SOCKET, SO_TYPE, &type, &typeSize) == 0, type == SOCK_STREAM,
              getpeereid(socket, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0,
              size == MemoryLayout<pid_t>.size, pid > 1,
              getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenSize) == 0,
              tokenSize == MemoryLayout.size(ofValue: token),
              token.val.1 == uid, token.val.5 == UInt32(pid) else { throw DesktopControlError.denied }
        return Self(pid: pid, uid: uid, auditToken: withUnsafeBytes(of: token) { Data($0) })
    }
}

public struct DesktopAuthenticatedContext: Equatable, Sendable {
    public let connectionID: UUID
    public let peer: DesktopPeer
    public let sessionID: String
    public let daemon: DesktopProcessIdentity
    public let cli: DesktopProcessIdentity
    /// Includes the peer and each ancestor up to the CLI, preserving every birth/exec/parent identity.
    public let ancestry: [DesktopProcessIdentity]
}

/// Capture once from the already connected LOCAL daemon socket. Reconnect requires a new verifier.
public struct DesktopControlIdentity: Sendable {
    private let source: any DesktopProcessSource
    private let root: DesktopProcessIdentity
    private let rootPeer: DesktopPeer?
    private let rootSocket: Int32?
    private let sessions: @Sendable () throws -> [SessionMeta]
    private let connected: @Sendable () -> Bool

    public init(daemonSocket: Int32, metadata: DaemonIdentity, expectedExecutable: String,
                source: any DesktopProcessSource = DesktopSystemProcesses(),
                connected: @escaping @Sendable () -> Bool,
                sessions: @escaping @Sendable () throws -> [SessionMeta]) throws {
        let peer = try DesktopPeer.read(socket: daemonSocket)
        let process = try source.process(peer.pid)
        guard peer.pid == metadata.pid, process.uid == peer.uid,
              let path = metadata.exePath, let started = metadata.startedAt,
              process.executable == URL(fileURLWithPath: expectedExecutable).resolvingSymlinksInPath().path,
              process.executable == URL(fileURLWithPath: path).resolvingSymlinksInPath().path,
              started.timeIntervalSince1970 >= Double(process.birthSeconds) + Double(process.birthMicroseconds) / 1_000_000,
              started <= Date() else { throw DesktopControlError.denied }
        try source.validatePeer(peer)
        self.init(root: process, rootPeer: peer, rootSocket: daemonSocket, source: source, connected: connected, sessions: sessions)
    }

    // Internal initializer for simulated process/session sources; production uses kernel socket credentials above.
    init(root: DesktopProcessIdentity, rootPeer: DesktopPeer? = nil, rootSocket: Int32? = nil, source: any DesktopProcessSource,
         connected: @escaping @Sendable () -> Bool = { true },
         sessions: @escaping @Sendable () throws -> [SessionMeta]) {
        self.root = root; self.rootPeer = rootPeer; self.rootSocket = rootSocket; self.source = source; self.sessions = sessions; self.connected = connected
    }

    public func authenticate(peer: DesktopPeer, connectionID: UUID = UUID()) throws -> DesktopAuthenticatedContext {
        guard connected(), peer.uid == geteuid(), try source.process(root.pid) == root else {
            throw DesktopControlError.denied
        }
        try source.validatePeer(peer)
        if let rootPeer {
            guard let rootSocket, try DesktopPeer.read(socket: rootSocket) == rootPeer else {
                throw DesktopControlError.denied
            }
            try source.validatePeer(rootPeer)
        }
        var chain: [DesktopProcessIdentity] = []
        var pid = peer.pid
        for _ in 0..<32 {
            guard pid > 1, pid != root.pid, !chain.contains(where: { $0.pid == pid }) else {
                throw DesktopControlError.denied
            }
            let process = try source.process(pid)
            guard process.uid == peer.uid else { throw DesktopControlError.denied }
            chain.append(process)
            if process.parent == root.pid { break }
            pid = process.parent
        }
        guard let cli = chain.last, cli.parent == root.pid, cli.isClaude,
              let pin = Self.pin(cli.arguments) else { throw DesktopControlError.denied }
        let live = try sessions().filter { $0.status != .exited && !$0.dormant && $0.kind == .agent }
        let matching = live.filter { $0.provider == .claude && $0.cliSessionId?.lowercased() == pin }
        guard matching.count == 1 else { throw DesktopControlError.wrong_session }
        let children = try source.children(root.pid)
        var candidates = 0
        for child in children {
            let process = try source.process(child)
            if process.parent == root.pid && Self.pin(process.arguments) == pin { candidates += 1 }
        }
        guard candidates == 1, children.contains(cli.pid) else { throw DesktopControlError.denied }
        // Close the sampling race by re-reading the complete immutable chain and root.
        for process in chain + [root] {
            guard try source.process(process.pid) == process else { throw DesktopControlError.denied }
        }
        guard connected() else { throw DesktopControlError.denied }
        return DesktopAuthenticatedContext(connectionID: connectionID, peer: peer, sessionID: matching[0].id,
                                           daemon: root, cli: cli, ancestry: chain)
    }

    public func revalidate(_ context: DesktopAuthenticatedContext) throws {
        guard try authenticate(peer: context.peer, connectionID: context.connectionID) == context else {
            throw DesktopControlError.denied
        }
    }

    static func pin(_ args: [String]) -> String? {
        guard !args.contains(where: {
            $0.hasPrefix("--session-id=") || $0.hasPrefix("--resume=") ||
            ["--continue", "-c", "-r", "--fork-session"].contains($0)
        }) else { return nil }
        let flags = args.indices.filter { args[$0] == "--session-id" || args[$0] == "--resume" }
        guard flags.count == 1, let index = flags.first, index + 1 < args.count,
              let uuid = UUID(uuidString: args[index + 1]) else { return nil }
        return uuid.uuidString.lowercased()
    }
}
