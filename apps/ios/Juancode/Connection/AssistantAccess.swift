import CryptoKit
import Foundation
import Observation
import Security

/// Separate Keychain service: no snapshots, links or pending actions are persisted.
protocol AssistantAccessStorage {
    func pairings() throws -> [Pairing]
    func load() throws -> [AssistantGrantStore.Binding]
    func save(_ bindings: [AssistantGrantStore.Binding]) throws
}

struct AssistantGrantStore: AssistantAccessStorage {
    struct Binding: Codable, Equatable {
        let grant: AssistantGrant
        let server: URL
        let pairingHash: String
        static func fingerprint(_ pairing: Pairing) -> String {
            SHA256.hash(data: Data(pairing.token.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        func matches(_ pairing: Pairing) -> Bool {
            guard let origin = pairing.oracle, AssistantGrant.secureOrigin(pairing.server),
                  origin.host == pairing.server.host, (try? grant.validate(origin: origin)) != nil else { return false }
            return server == pairing.server && pairingHash == Self.fingerprint(pairing)
        }
    }
    private static func query(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "default"]
    }
    private static func read(_ service: String) throws -> Data? {
        var q = query(service); q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AssistantError.unavailable }
        return data
    }
    // Both the shipped single-Mac record and the pending multi-device pairing format are supported.
    func pairings() throws -> [Pairing] {
        guard let data = try Self.read("com.juanone.juancode.pairing") else { return [] }
        if let pairs = try? JSONDecoder().decode([Pairing].self, from: data) { return pairs }
        return [try JSONDecoder().decode(Pairing.self, from: data)]
    }
    func load() throws -> [Binding] {
        guard let data = try Self.read("com.juanone.juancode.assistant-grants") else { return [] }
        return try JSONDecoder().decode([Binding].self, from: data)
    }
    func save(_ bindings: [Binding]) throws {
        let q = Self.query("com.juanone.juancode.assistant-grants")
        let data = try JSONEncoder().encode(bindings)
        let attrs: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(q.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess else { throw AssistantError.unavailable }
        } else if status != errSecSuccess { throw AssistantError.unavailable }
    }
}

@MainActor @Observable
final class AssistantAccess {
    static let shared = AssistantAccess()
    @ObservationIgnored private let storage: any AssistantAccessStorage
    @ObservationIgnored private let session: URLSession?
    private var resolving = false

    init(storage: any AssistantAccessStorage = AssistantGrantStore(), session: URLSession? = nil) {
        self.storage = storage; self.session = session
    }

    var presented = false
    private(set) var model = AssistantModel()
    private(set) var selectedMac: String?
    private(set) var bindings: [AssistantGrantStore.Binding] = []
    private(set) var itemId: String?
    private(set) var error: String?
    private(set) var pendingLink: AssistantReceiptLink?
    private var clients: [String: MobileAssistantClient] = [:]
    private var models: [String: AssistantModel] = [:]
    private var generation = 0
    private(set) var linkGeneration = 0

    func synchronize() {
        do {
            let pairs = try storage.pairings()
            let saved = try storage.load()
            let valid = saved.filter { binding in pairs.contains(where: binding.matches) }
            for binding in bindings where !valid.contains(binding) { clearMemory(binding.grant.macId) }
            bindings = valid
            if saved != valid { try storage.save(valid) }
            if selectedMac == nil, let first = valid.first { select(first.grant.macId) }
        } catch { self.error = "Unlock this phone to read Assistant access." }
    }

    func install(_ text: String, pairing: Pairing) throws {
        let grant = try JSONDecoder().decode(AssistantGrant.self, from: Data(text.utf8))
        guard let origin = pairing.oracle, AssistantGrant.secureOrigin(pairing.server),
              origin.host == pairing.server.host,
              try storage.pairings().contains(pairing) else { throw AssistantError.unavailable }
        try grant.validate(origin: origin)
        let binding = AssistantGrantStore.Binding(grant: grant, server: pairing.server,
                                                  pairingHash: AssistantGrantStore.Binding.fingerprint(pairing))
        var saved = try storage.load()
        saved.removeAll { $0.grant.macId == grant.macId || $0.server == pairing.server }
        saved.append(binding)
        try storage.save(saved)
        for old in bindings where old.grant.macId == grant.macId || old.server == pairing.server { clearMemory(old.grant.macId) }
        bindings = saved
        select(grant.macId)
    }

    func select(_ macId: String) {
        guard let binding = bindings.first(where: { $0.grant.macId == macId }) else { return }
        generation += 1; itemId = nil; error = nil
        selectedMac = macId
        if models[macId] == nil {
            let storage = self.storage
            let client = MobileAssistantClient(grant: binding.grant, macName: binding.server.host ?? "Paired Mac", session: session,
                authorized: {
                    guard let pairs = try? storage.pairings(), pairs.contains(where: binding.matches),
                          let grants = try? storage.load() else { return false }
                    return grants.contains(binding)
                }, revoked: { [weak self] in self?.forget(macId) })
            clients[macId] = client
            models[macId] = AssistantModel(service: client)
        }
        model = models[macId]!
    }

    func forget(_ macId: String) {
        // Invalidate first, so an in-flight response can never restore revoked data.
        clearMemory(macId)
        bindings.removeAll { $0.grant.macId == macId }
        do {
            var saved = try storage.load()
            saved.removeAll { $0.grant.macId == macId }
            try storage.save(saved)
        } catch { self.error = "Could not remove Assistant access from Keychain. Unlock and retry." }
    }

    private func clearMemory(_ macId: String) {
        generation += 1
        models.removeValue(forKey: macId)?.invalidate()
        clients.removeValue(forKey: macId)?.invalidate()
        if pendingLink?.macId == macId { pendingLink = nil }
        if selectedMac == macId { selectedMac = nil; model = AssistantModel(service: UnavailableAssistantService(availability: .revoked)); itemId = nil; error = nil }
    }

    func open(_ url: URL) async {
        guard url.scheme == "juancode", url.host == "assistant" else { return }
        presented = true
        itemId = nil
        generation += 1
        linkGeneration += 1
        guard let link = AssistantReceiptLink(url: url) else {
            error = "This Assistant link is invalid."; pendingLink = nil; itemId = nil; return
        }
        pendingLink = link
        await resumeLink()
    }

    func resumeLink() async {
        guard !resolving else { return }
        synchronize()
        guard let link = pendingLink else { return }
        resolving = true
        let linkGeneration = self.linkGeneration
        defer {
            resolving = false
            if pendingLink != nil, linkGeneration != self.linkGeneration { Task { await resumeLink() } }
        }
        guard bindings.contains(where: { $0.grant.macId == link.macId }) else {
            error = "Authorize the originating Mac before opening this receipt."; return
        }
        select(link.macId)
        guard let client = clients[link.macId] else { return }
        let generation = self.generation
        do {
            // Resolve receipt on its originating Mac, then confirm that exact item revision.
            let resolved = try await client.resolve(link)
            await model.refresh()
            guard generation == self.generation else { return }
            guard model.snapshot?.availability == .available else { throw AssistantError.unavailable }
            guard model.snapshot?.items.contains(where: { $0.id == resolved.id && $0.revision == resolved.revision }) == true
            else { throw AssistantError.stale }
            itemId = resolved.id; pendingLink = nil; error = nil
        } catch {
            guard generation == self.generation else { return }
            itemId = nil
            if let failure = error as? AssistantError, case .stale = failure {
                pendingLink = nil; self.error = "This receipt is no longer current. Open Inbox for the latest saved items."
            } else { self.error = "Unlock and reconnect to the originating Mac to open this receipt." }
        }
    }
}
