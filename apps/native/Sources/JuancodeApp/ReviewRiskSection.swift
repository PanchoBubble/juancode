import SwiftUI
import Observation
import JuancodeCore
import JuancodeDesktop

/// Shared state lets an assessment finish while the review is closed or switched.
@MainActor @Observable
private final class ReviewRiskModel {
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
}

struct ReviewRiskSection: View {
    let prURL: String
    let files: [DiffFile]
    let openFile: (String) -> Void
    @AppStorage("reviewRisk.provider") private var providerName = "claude"
    @AppStorage("reviewRisk.model") private var modelName = "haiku"
    @State private var configuring = false
    @State private var state = ReviewRiskModel.shared

    private var provider: ProviderId { providerName == "claude" ? .claude : .codex }
    private var key: String? {
        guard !modelName.isEmpty else { return nil }
        return try? ReviewRisk.key(prURL: prURL, files: files, provider: provider, model: modelName)
    }
    private var result: ReviewRiskResult? { key.flatMap { state.results[$0] } }
    private var running: Bool { key.map { state.running.contains($0) } ?? false }
    private var hasScorablePatches: Bool { files.contains { ReviewRisk.unavailable($0) == nil } }
    private var rankedPaths: [String] {
        let assessed = result?.scores.map(\.path) ?? []
        let seen = Set(assessed)
        return assessed + files.map(\.path).filter { !seen.contains($0) }.sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { configuring.toggle() } label: {
                HStack {
                    Label("Files by risk", systemImage: "exclamationmark.shield")
                    Spacer()
                    Image(systemName: configuring ? "chevron.up" : "chevron.down")
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Choose a provider and model to score changed patches")
            if configuring {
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
            }
            HStack {
                Button(result == nil ? "Score patches" : "Rescore patches") {
                    guard let key else { return }
                    state.score(key: key, files: files, provider: provider, model: modelName)
                }
                .buttonStyle(.bordered)
                .disabled(key == nil || running || !hasScorablePatches)
                if running { ProgressView().controlSize(.mini) }
            }
            if let key, let error = state.errors[key] {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if !hasScorablePatches {
                Text("No patches available to score").foregroundStyle(.secondary)
            } else if key == nil {
                Text("Choose a model to score patches").foregroundStyle(.secondary)
            } else if running {
                Text("Scoring with \(modelName)…").foregroundStyle(.secondary)
            } else if let result {
                Text("\(modelName) · \(result.elapsed, specifier: "%.1f")s")
                    .foregroundStyle(.secondary)
            } else {
                Text("Ready to score with \(modelName)").foregroundStyle(.secondary)
            }
            ForEach(rankedPaths, id: \.self) { path in
                let score = result?.scores.first { $0.path == path }
                let unavailable = files.first { $0.path == path }.flatMap { ReviewRisk.unavailable($0) }
                Button { openFile(path) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(score.map { "\($0.score)" } ?? "—").monospacedDigit()
                                .frame(width: 26, alignment: .trailing)
                            Text(path).lineLimit(2).truncationMode(.middle)
                        }
                        Text(unavailable ?? score?.reason ?? "Unassessed")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 3)
            }
        }
        .font(.system(size: 11))
        .padding(10)
        .task(id: key) { if let key { state.restore(key) } }
        Divider()
    }
}
