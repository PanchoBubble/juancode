import Foundation

/// The oracle sidecar, reached at the second paired URL with the same Bearer token.
/// Voice transcription and file uploads; the Assistant itself is a terminal session on the Mac.
struct SidecarClient: Sendable {
    let base: URL
    let token: String

    struct Failure: LocalizedError {
        var errorDescription: String?
    }

    /// Whisper on the Mac: an m4a recording in, its transcript out (`POST /api/transcribe`).
    func transcribe(m4a: Data) async throws -> String {
        var req = URLRequest(url: base.appending(path: "api/transcribe"))
        req.httpMethod = "POST"
        req.timeoutInterval = 240
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        let (data, resp) = try await URLSession.shared.upload(for: req, from: m4a)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw Failure(errorDescription: status == 401
                ? "The sidecar rejected the pairing token. Scan the QR again."
                : "Transcription failed (\(status)).")
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["text"] as? String ?? ""
    }

    /// Raw bytes to the Mac (`POST /api/uploads?name=`); returns the saved file's path there,
    /// which goes into the message so the agent on the Mac reads it.
    func upload(_ data: Data, name: String) async throws -> String {
        var comps = URLComponents(url: base.appending(path: "api/uploads"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "name", value: name)]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (body, resp) = try await URLSession.shared.upload(for: req, from: data)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let path = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["path"] as? String
        else {
            throw Failure(errorDescription: status == 401
                ? "The sidecar rejected the pairing token. Scan the QR again."
                : "Upload failed (\(status)).")
        }
        return path
    }
}
