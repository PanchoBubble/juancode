import SwiftUI
import JuancodeCore
import JuancodeDesktop

// Follow selection (state E, docs/design/right-panel/, juancode-gxoe.12): with the
// crosshair on, the panel shows what the sidebar's selected session belongs to. In a
// chain that is the Chain tab (`ChainContextPanel`, juancode-lrb3.3) with the session's
// PR card under Sessions; in none, its row, a "Not in a chain" line and the PR card.

struct FollowSelectionPanel: View {
    @Environment(AppModel.self) private var model
    let meta: SessionMeta

    private var chain: Chain? { model.chain(forSession: meta.id) }

    var body: some View {
        if let chain {
            ChainContextPanel(chain: chain, meta: meta, extra: AnyView(prCard)).id(chain.id)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    SessionRowHost(meta: meta, external: false, selected: true,
                                   titleHighlight: nil, bodySnippet: nil,
                                   hoverMenu: { AnyView(EmptyView()) })
                        .padding(.vertical, 6)
                    noChainLine
                    prCard
                }
                .padding(10)
            }
        }
    }

    /// D v2: a session in no chain gets one quiet line; agents create chains.
    private var noChainLine: some View {
        let chains = model.chains.active
        return HStack(spacing: 4) {
            Text("Not in a chain ·").foregroundStyle(.secondary)
            Menu("Add to chain…") {
                ForEach(chains) { chain in
                    Button(chain.name) {
                        Task { await model.setChain(chain.slug, for: .session, ref: meta.id) }
                    }
                }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(chains.isEmpty)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 4)
    }

    // MARK: Pull request

    @ViewBuilder
    private var prCard: some View {
        if let tracked = model.trackedPr(forSession: meta.id) {
            let viewer = model.viewerPrs.rows.first { $0.pr.url == tracked.url }
            card("Pull request") {
                Button { open(tracked, viewer) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.pull").font(.system(size: 10)).foregroundStyle(.green)
                        Text(verbatim: "#\(tracked.number) \(tracked.title)").font(.system(size: 12)).lineLimit(1)
                        Spacer(minLength: 4)
                        if let viewer {
                            PrFacts(row: viewer, tracked: tracked)
                        } else {
                            Image(systemName: tracked.snapshot.checks.icon)
                                .font(.system(size: 10)).foregroundStyle(tracked.snapshot.checks.color)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickCursor()
                .help(tracked.url)
                if let pr = viewer?.pr {
                    Text(prCaption(pr)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    /// "CI 6/9 running · review requested · 0 threads".
    private func prCaption(_ pr: PullRequest) -> String {
        let ci: String = switch pr.checks {
        case .passing: "passing"
        case .failing: "failing"
        case .pending: "running"
        case .none: "none"
        }
        let review: String = switch pr.reviewDecisionKind {
        case .approved: "approved"
        case .changesRequested: "changes requested"
        case .reviewRequired, .none: "review requested"
        }
        let threads = "\(pr.unresolvedComments) thread\(pr.unresolvedComments == 1 ? "" : "s")"
        return (pr.checkCount > 0 ? "CI \(pr.passedCount)/\(pr.checkCount) \(ci)" : "No CI") + " · \(review) · \(threads)"
    }

    /// The PR detail, as the PRs tab opens it; the browser when it isn't in the queue.
    private func open(_ tracked: TrackedPr, _ viewer: ViewerPr?) {
        if let viewer {
            model.github.select(cwd: tracked.cwd, pr: viewer.pr)
            model.openGitHub(scope: tracked.cwd)
        } else if let url = URL(string: tracked.url) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Pieces

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .textCase(.uppercase).tracking(0.5)
                .foregroundStyle(.secondary)
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.04)))
    }
}
