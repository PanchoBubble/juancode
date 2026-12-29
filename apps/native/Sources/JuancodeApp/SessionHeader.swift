import SwiftUI
import JuancodeCore
import JuancodeWire

extension SessionMeta {
    var headerModel: String? { usage?.model ?? pinnedModel }
    var headerUsage: SessionUsage? { hasRun ? usage : nil }
}

extension SessionUsage {
    var headerTokens: String { SessionUsageFormat.tokens(totalTokens) }
    var headerCost: String? { SessionUsageFormat.cost(costUsd) }
}

struct SessionPrButton: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta

    var body: some View {
        if let pr = model.openPr(forSession: meta) {
            Button {
                model.openGitHubForSession(meta)
            } label: {
                Label("#\(String(pr.number))", systemImage: "arrow.triangle.pull")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .help("Open PR #\(pr.number) \"\(pr.title)\" for this branch in juancode")
            .hintTarget { model.openGitHubForSession(meta) }
            .clickCursor()
        }
    }
}
