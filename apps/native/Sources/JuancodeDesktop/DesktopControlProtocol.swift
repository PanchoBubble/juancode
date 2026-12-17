import Foundation

/// Frozen local-only v1 protocol; mirrored by the separate stdio MCP executable.
public enum DesktopControlProtocol {
    public static let requestLimit = 1_048_576
    public static let responseLimit = 8_388_608
    public static let targetTTL: TimeInterval = 30
    public static let version = 1
}

public enum DesktopControlError: String, Codable, Error, Sendable {
    case denied, ungranted, wrong_session, revoked, stale_target, unavailable, cancelled, invalid_request
}

public struct DesktopControlRequest: Codable, Sendable, Equatable {
    public enum Operation: String, Codable, Sendable { case observe, press, cancel }
    public let v: Int
    public let id: String
    public let op: Operation
    public let includeScreenshot: Bool?
    public let target: String?
    public let cancelId: String?

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= DesktopControlProtocol.requestLimit,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["v", "id", "op", "includeScreenshot", "target", "cancelId"]),
              !object.values.contains(where: { $0 is NSNull }),
              let request = try? JSONDecoder().decode(Self.self, from: data),
              request.v == 1, validID(request.id) else { throw DesktopControlError.invalid_request }
        switch request.op {
        case .observe:
            guard request.target == nil, request.cancelId == nil else { throw DesktopControlError.invalid_request }
        case .press:
            guard let target = request.target, validID(target), request.includeScreenshot == nil,
                  request.cancelId == nil else { throw DesktopControlError.invalid_request }
        case .cancel:
            guard let cancelId = request.cancelId, validID(cancelId), request.target == nil,
                  request.includeScreenshot == nil else { throw DesktopControlError.invalid_request }
        }
        return request
    }

    private static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
}

public struct DesktopControlResponse: Codable, Sendable {
    public struct Target: Codable, Sendable {
        public let target: String
        public let role: String
        public let label: String
        public init(target: String, role: String, label: String) {
            self.target = target; self.role = role; self.label = label
        }
    }
    public struct Observation: Codable, Sendable {
        public let id: String
        public let targets: [Target]
        public let truncated: Bool
        public init(id: String, targets: [Target], truncated: Bool) {
            self.id = id; self.targets = targets; self.truncated = truncated
        }
    }
    public struct Image: Codable, Sendable {
        public let mimeType: String
        public let base64: String
        public init(base64: String) { self.mimeType = "image/png"; self.base64 = base64 }
    }
    public struct Failure: Codable, Sendable {
        public let code: DesktopControlError
        public let message: String
    }
    public let v: Int
    public let id: String
    public let ok: Bool
    public let observation: Observation?
    public let image: Image?
    public let error: Failure?

    public init(id: String, observation: Observation? = nil, image: Image? = nil) {
        v = 1; self.id = id; ok = true; self.observation = observation; self.image = image; error = nil
    }
    public init(id: String, error: DesktopControlError) {
        v = 1; self.id = id; ok = false; observation = nil; image = nil
        self.error = Failure(code: error, message: error.rawValue)
    }
}
