import Foundation
@preconcurrency import ApplicationServices

public protocol DesktopControlAXWindow: DesktopControlWindow {
    var axRoot: any DesktopControlAXNode { get }
}

/// Retained identities only. Implementations must bound every OS read and validate
/// membership in the original window; labels must never participate in resolution.
public protocol DesktopControlAXNode: Sendable {
    func children(check: () throws -> Void) throws -> [any DesktopControlAXNode]
    func button(check: () throws -> Void) throws -> String?
    func validate(in root: any DesktopControlAXNode, check: () throws -> Void) throws
    func press() throws
}

/// Limits: 256 nodes, depth 16, 128 children/read, 32 actions, 256 label
/// characters, 2 seconds total, 100ms per AX message. No screenshot fallback.
public final class DesktopControlAX: DesktopControlBackend, @unchecked Sendable {
    private struct Entry {
        let context: DesktopAuthenticatedContext
        let generation: UUID
        let observation: UUID
        let expires: TimeInterval
        let node: any DesktopControlAXNode
    }
    private let lock = NSLock()
    private var targets: [String: Entry] = [:]
    private var epochs: [UUID: UUID] = [:]
    private let now: @Sendable () -> TimeInterval
    public init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }
    public func cancel(connection: UUID) {
        lock.withLock {
            epochs[connection] = UUID()
            targets = targets.filter { $0.value.context.connectionID != connection }
        }
    }
    public func prepare(_ operation: DesktopControlOperation, window: any DesktopControlWindow,
                        generation: UUID) async throws -> DesktopControlPrepared {
        guard let window = window as? any DesktopControlAXWindow else { throw DesktopControlError.unavailable }
        lock.withLock { targets = targets.filter { now() < $0.value.expires } }
        let connection = operation.context.connectionID
        if operation.request.op == .observe { cancel(connection: connection) }
        let epoch = lock.withLock { () -> UUID in
            if epochs[connection] == nil { epochs[connection] = UUID() }
            return epochs[connection]!
        }
        let deadline = now() + 2
        @Sendable func check() throws {
            try operation.revalidate()
            guard now() < deadline else { throw DesktopControlError.unavailable }
            guard lock.withLock({ epochs[connection] == epoch }) else { throw DesktopControlError.cancelled }
        }
        try check()
        guard operation.request.includeScreenshot != true else { throw DesktopControlError.unavailable }
        let root = window.axRoot
        if operation.request.op == .press {
            // Every attempt consumes before validation or AX, including ambiguous failure.
            let entry = lock.withLock { targets.removeValue(forKey: operation.request.target ?? "") }
            guard let entry, entry.context == operation.context, entry.generation == generation,
                  now() < entry.expires else { throw DesktopControlError.stale_target }
            return DesktopControlPrepared { [self] in
                try check()
                try entry.node.validate(in: root, check: check)
                try check()
                guard try entry.node.button(check: check) != nil else { throw DesktopControlError.stale_target }
                try check()
                try window.validateForOperation()
                try check()
                guard now() < entry.expires else { throw DesktopControlError.stale_target }
                guard try entry.node.button(check: check) != nil else { throw DesktopControlError.stale_target }
                try check()
                try entry.node.press()
                return DesktopControlResponse(id: operation.request.id)
            }
        }
        let observation = UUID()
        var entries: [String: Entry] = [:]
        var output: [DesktopControlResponse.Target] = []
        var stack: [(any DesktopControlAXNode, Int)] = [(root, 0)]
        var visited = 0
        var truncated = false
        while let (node, depth) = stack.popLast() {
            try check()
            guard visited < 256 else { truncated = true; break }
            visited += 1
            let label = try node.button(check: check)
            try check()
            if let label {
                let token = UUID().uuidString
                entries[token] = Entry(context: operation.context, generation: generation, observation: observation,
                                       expires: now() + 30, node: node)
                output.append(.init(target: token, role: "AXButton", label: String(label.prefix(256))))
            }
            if depth == 16 { truncated = true; continue }
            let children = try node.children(check: check)
            try check()
            guard children.count <= 128 else { throw DesktopControlError.unavailable }
            stack.append(contentsOf: children.map { ($0, depth + 1) })
        }
        let retained = entries
        let result = DesktopControlResponse(id: operation.request.id,
            observation: .init(id: observation.uuidString, targets: output, truncated: truncated))
        return DesktopControlPrepared { [self] in
            try check()
            try window.validateForOperation()
            try check()
            try lock.withLock {
                guard epochs[connection] == epoch else { throw DesktopControlError.cancelled }
                targets.merge(retained) { _, new in new }
            }
            return result
        }
    }
}

public final class DesktopSystemAXNode: DesktopControlAXNode, @unchecked Sendable {
    private let element: AXUIElement
    public init(_ element: AXUIElement) { self.element = element }
    private func read(_ attribute: CFString) throws -> CFTypeRef? {
        guard AXUIElementSetMessagingTimeout(element, 0.1) == .success else { throw DesktopControlError.unavailable }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        if status == .noValue || status == .attributeUnsupported { return nil }
        guard status == .success else { throw DesktopControlError.unavailable }
        return value
    }
    public func children(check: () throws -> Void) throws -> [any DesktopControlAXNode] {
        try check()
        var count: CFIndex = 0
        AXUIElementSetMessagingTimeout(element, 0.1)
        let status = AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count)
        if status == .attributeUnsupported || status == .noValue { return [] }
        guard status == .success, count <= 128 else { throw DesktopControlError.unavailable }
        if count == 0 { return [] }
        try check()
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, count, &values) == .success,
              let children = values as? [AXUIElement] else { throw DesktopControlError.unavailable }
        return children.map(DesktopSystemAXNode.init)
    }
    public func button(check: () throws -> Void) throws -> String? {
        try check()
        guard try read(kAXRoleAttribute as CFString) as? String == kAXButtonRole else { return nil }
        try check()
        guard try read(kAXEnabledAttribute as CFString) as? Bool == true else { return nil }
        try check()
        var actions: CFArray?
        guard AXUIElementCopyActionNames(element, &actions) == .success,
              let names = actions as? [String], names.count <= 32,
              names.contains(kAXPressAction) else { return nil }
        try check()
        return (try read(kAXTitleAttribute as CFString) as? String) ?? ""
    }
    public func validate(in root: any DesktopControlAXNode, check: () throws -> Void) throws {
        guard let root = root as? DesktopSystemAXNode, AXIsProcessTrusted() else { throw DesktopControlError.denied }
        try check()
        // AXWindow is an identity reference, never a selector reconstructed from text.
        guard let window = try read(kAXWindowAttribute as CFString), CFEqual(window, root.element) else {
            throw DesktopControlError.stale_target
        }
        var current = self
        for _ in 0..<17 {
            try check()
            if CFEqual(current.element, root.element) { return }
            guard let parent = try current.read(kAXParentAttribute as CFString),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { throw DesktopControlError.stale_target }
            current = DesktopSystemAXNode(unsafeBitCast(parent, to: AXUIElement.self))
        }
        throw DesktopControlError.stale_target
    }
    public func press() throws {
        guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
            throw DesktopControlError.unavailable
        }
    }
}
