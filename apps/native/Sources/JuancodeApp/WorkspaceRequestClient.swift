import Foundation
import Observation
import JuancodeCore

struct WorkspaceRequestInput: Codable, Equatable, Sendable {
    var requestId = UUID().uuidString
    var project: String
    var text: String
    var provider: ProviderId
    var model: String?
    var worktree: Bool
    var checkout: WorkspaceCheckout? = nil
}

struct WorkspaceRequestResult: Codable, Equatable, Sendable {
    var ticket: String
    var sessionId: String?
    var action: String
}

/// POST is attempted once. After any lost acknowledgement only the receipt is read.
/// The frozen input survives closing the entry surface and restarting the app.
@MainActor @Observable
final class WorkspaceRequestModel {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private(set) var pending: WorkspaceRequestInput?
    private(set) var busy = false
    private(set) var result: WorkspaceRequestResult?
    private(set) var message: String?
    private let defaults: UserDefaults
    private let base: URL
    private let transport: Transport
    private let token: () throws -> String
    private static let key = "workspace.pendingRequest"

    init(defaults: UserDefaults = .standard, base: URL = NativeAssistantClient.ownerLocalURL,
         token: @escaping () throws -> String = {
             try String(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".juancode/remote-token"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
         }, transport: @escaping Transport = { request in
             let (data, response) = try await URLSession.shared.data(for: request, delegate: WorkspaceNoRedirect())
             guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
             return (data, http)
         }) {
        self.defaults = defaults; self.base = base; self.token = token; self.transport = transport
        if let data = defaults.data(forKey: Self.key) {
            pending = try? JSONDecoder().decode(WorkspaceRequestInput.self, from: data)
            if pending == nil { message = "Saved request is unreadable. Inspect workspace receipts before starting more work." }
        }
    }

    func submit(_ input: WorkspaceRequestInput) async {
        guard !busy, pending == nil, message == nil else { return }
        busy = true
        defer { busy = false }
        do {
            // Construct/validate locally before recording the one permitted attempt.
            var request = try request(path: "api/workspace/requests")
            request.httpMethod = "POST"
            request.httpBody = try JSONEncoder().encode(input)
            pending = input
            defaults.set(try JSONEncoder().encode(input), forKey: Self.key)
            guard defaults.synchronize() else { throw URLError(.cannotWriteToFile) }
            let (data, response) = try await transport(request)
            struct Reply: Decodable { var ok: Bool; var result: WorkspaceRequestResult?; var error: String? }
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            guard response.statusCode == 200, reply.ok, let value = reply.result else {
                message = reply.error ?? "Request requires receipt inspection."
                return
            }
            guard value.sessionId != nil else {
                message = "Request queued. Check its receipt for the started session."
                return
            }
            complete(value)
        } catch {
            message = pending == nil ? error.localizedDescription : "Delivery uncertain. Check receipt before starting more work."
        }
    }

    func checkReceipt() async {
        guard !busy, let pending else { return }
        busy = true
        defer { busy = false }
        do {
            var components = URLComponents(url: base.appendingPathComponent("api/workspace/requests").appendingPathComponent(pending.requestId), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "project", value: pending.project)]
            var req = try request(path: "api/workspace/requests")
            req.url = components.url
            let (data, response) = try await transport(req)
            struct Receipt: Decodable { var state: String; var value: WorkspaceRequestResult? }
            guard response.statusCode == 200 else {
                message = "Receipt not confirmed. Original request retained; no replacement will be sent."
                return
            }
            let receipt = try JSONDecoder().decode(Receipt.self, from: data)
            if receipt.state == "done", let value = receipt.value, value.sessionId != nil { complete(value) }
            else { message = "Request remains unresolved. Check receipt again later." }
        } catch { message = "Receipt unavailable. Original request retained." }
    }

    private func complete(_ value: WorkspaceRequestResult) {
        result = value; pending = nil; message = nil
        defaults.removeObject(forKey: Self.key)
    }

    func takeResult() -> WorkspaceRequestResult? {
        defer { result = nil }
        return result
    }

    private func request(path: String) throws -> URLRequest {
        guard base.scheme == "http", ["127.0.0.1", "localhost", "[::1]"].contains(base.host),
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil else { throw URLError(.unsupportedURL) }
        var req = URLRequest(url: base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData)
        req.timeoutInterval = 180
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let ownerToken = try token()
        guard !ownerToken.isEmpty else { throw URLError(.userAuthenticationRequired) }
        req.setValue("Bearer \(ownerToken)", forHTTPHeaderField: "Authorization")
        return req
    }
}

private final class WorkspaceNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
