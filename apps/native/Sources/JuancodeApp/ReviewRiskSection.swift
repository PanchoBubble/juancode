import SwiftUI
import Observation
import JuancodeCore
import JuancodeDesktop

/// Shared state lets an assessment finish while the review is closed or switched.
@MainActor @Observable
final class ReviewRiskModel {
    static let shared = ReviewRiskModel()
    var results: [String: ReviewRiskResult] = [:]
    var running: Set<String> = []
    var errors: [String: String] = [:]
    private let cache = ReviewRisk()

    func restore(_ key: String) {
        guard results[key] == nil else { return }
        do { results[key] = try cache.load(key) }
        catch { errors[key] = "Saved ranking could not be read: \(error.localizedDescription). Score again to replace it." }
    }

    func score(key: String, files: [DiffFile], provider: ProviderId, model: String) {
        guard running.insert(key).inserted else { return }
        errors[key] = nil
        Task {
            defer { running.remove(key) }
            do {
                let result = try await ReviewRisk.assess(files: files, provider: provider, model: model)
                results[key] = result
                do { try cache.save(result, key: key) }
                catch { errors[key] = "Ranking could not be saved: \(error.localizedDescription)" }
            } catch { errors[key] = error.localizedDescription }
        }
    }

    /// Forget a ranking, saved copy included, so the tree goes back to +/−.
    func clear(_ key: String) {
        results[key] = nil
        errors[key] = nil
        try? FileManager.default.removeItem(at: cache.cacheDirectory.appendingPathComponent(key + ".json"))
    }

    /// The cache key for this PR's files under the chosen provider and model.
    static func key(prURL: String, files: [DiffFile], provider: String, model: String) -> String? {
        guard !model.isEmpty else { return nil }
        return try? ReviewRisk.key(prURL: prURL, files: files, provider: provider == "claude" ? .claude : .codex,
                                   model: model)
    }
}

/// The review tree's sparkles button: every AI risk-scoring control (provider,
/// model, Score / Rescore, Clear, status and errors) in one popover. The scores show
/// as % chips in the tree, which the tree / % toggle can sort by.
struct ReviewRiskMenu: View {
    let prURL: String
    let files: [DiffFile]
    /// `ReviewRiskModel.key` for these files, provider and model; the panel keeps it.
    let key: String?
    @Binding var providerName: String
    @Binding var modelName: String
    @State private var open = false
    @State private var state = ReviewRiskModel.shared

    private var provider: ProviderId { providerName == "claude" ? .claude : .codex }
    private var result: ReviewRiskResult? { key.flatMap { state.results[$0] } }
    private var running: Bool { key.map { state.running.contains($0) } ?? false }
    private var hasScorablePatches: Bool { files.contains { ReviewRisk.unavailable($0) == nil } }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 3) {
                if running {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "sparkles").foregroundStyle(Color.purple)
                }
                Image(systemName: "chevron.down").font(.system(size: 7)).foregroundStyle(.secondary)
            }
            .font(.system(size: 10))
            .padding(.horizontal, 6).frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.appHairline(0.08)))
            .overlay(alignment: .topTrailing) {
                if key.map({ state.errors[$0] != nil }) ?? false {
                    Circle().fill(Color.red).frame(width: 5, height: 5)
                }
            }
        }
        .buttonStyle(.plain)
        .help("Score files by risk with AI")
        .clickCursor()
        .popover(isPresented: $open, arrowEdge: .bottom) { popover }
        .task(id: key) { if let key { state.restore(key) } }
    }

    private var popover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Score files by risk", systemImage: "sparkles").font(.system(size: 12, weight: .semibold))
            Picker("Provider", selection: $providerName) {
                Text("Codex").tag("codex")
                Text("Claude").tag("claude")
            }
            .onChange(of: providerName) { _, _ in modelName = "" }
            AgentModelPicker(provider: provider, selection: Binding(
                get: { modelName.isEmpty ? nil : modelName },
                set: { modelName = $0 ?? "" }))
            Text("Suggested: Haiku. Fastest in a two-PR comparison with useful impact rankings.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(result == nil ? "Score patches" : "Rescore patches") {
                    guard let key else { return }
                    state.score(key: key, files: files, provider: provider, model: modelName)
                }
                .buttonStyle(.borderedProminent)
                .disabled(key == nil || running || !hasScorablePatches)
                Button("Clear") { if let key { state.clear(key) } }
                    .disabled(result == nil || running)
                if running { ProgressView().controlSize(.mini) }
            }
            if let key, let error = state.errors[key] {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            Group {
                if !hasScorablePatches {
                    Text("No patches available to score")
                } else if key == nil {
                    Text("Choose a model to score patches")
                } else if running {
                    Text("Scoring with \(modelName)…")
                } else if let result {
                    Text("\(modelName) · \(result.elapsed, specifier: "%.1f")s · hover a % for its reason")
                } else {
                    Text("Ready to score with \(modelName)")
                }
            }
            .foregroundStyle(.secondary)
        }
        .font(.system(size: 11))
        .padding(12)
        .frame(width: 280)
    }
}
