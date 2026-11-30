import SwiftUI
import JuancodeClient

struct PrReviewCommitsView: View {
    let commits: [PrCommit]?
    let loading: Bool
    let error: String?
    let retry: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text("Commits").font(.headline)
                Text("Oldest first").font(.caption).foregroundStyle(.secondary)
                if loading { ProgressView().controlSize(.small) }
                if let error {
                    Text(error).foregroundStyle(.red)
                    Button("Retry", action: retry).disabled(loading)
                }
                if let commits {
                    if commits.isEmpty { Text("No commits in this PR.").foregroundStyle(.secondary) }
                    ForEach(commits) { commit in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(commit.messageHeadline).font(.system(size: 13, weight: .medium))
                            HStack(spacing: 8) {
                                Text(commit.abbreviatedOid).font(.system(size: 11, design: .monospaced))
                                Text(commit.author).font(.system(size: 11))
                            }
                            .foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                }
            }
            .textSelection(.enabled)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
