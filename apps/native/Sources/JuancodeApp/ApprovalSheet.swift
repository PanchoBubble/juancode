import SwiftUI
import JuancodeCore

/// A trust-gate approval answered in place (juancode-la7e.1): what is being approved, with
/// Approve / Always allow / Deny, a jump to the session that asked and a hand-off to the
/// Assistant chat. Opening it never changes the view underneath.
struct ApprovalSheet: View {
    let approval: AssistantApproval
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    @Environment(\.showJuancode) private var showJuancode
    @Environment(\.dismiss) private var dismiss
    @State private var args: String?

    private var assistant: AssistantModel { oracle.assistant }
    /// Answered or expired anywhere (phone, toast, timeout): nothing left to decide.
    private var pending: Bool { assistant.approvals.contains { $0.id == approval.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "lock.shield").foregroundStyle(.orange)
                Text("The Assistant wants to run \(approval.tool)").font(.headline)
                Spacer()
                countdown
            }
            Text(approval.summary).font(.system(size: 13)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            GroupBox("Exact call") {
                ScrollView {
                    Text(args ?? "Loading…").font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 60, maxHeight: 220)
            }
            Text("Always allow adds a rule: \(approval.tool) with exactly these arguments, without asking again.")
                .font(.caption).foregroundStyle(.secondary)
            if !pending {
                Text("This approval was answered or expired.").font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 8) {
                Button("Open session") { open() }
                    .disabled(approval.sessionId == nil)
                    .help(approval.sessionId == nil ? "No session is attached to this approval" : "Go to the session that asked")
                Button("Ask assistant") { ask() }
                    .help("Open the Assistant chat about this approval")
                Spacer()
                Button("Deny", role: .destructive) { answer("deny") }
                Button("Always allow") { answer("always") }
                    .help("Allow it and add a rule for these exact arguments")
                Button("Approve") { answer("approve") }
                    .keyboardShortcut(.defaultAction).help("Allow this exact call once")
            }
            .disabled(assistant.answering.contains(approval.id))
        }
        .padding(20)
        .frame(width: 560)
        .onExitCommand { dismiss() }
        .task { args = await assistant.approvalArgs(approval.id) ?? "Not available." }
    }

    @ViewBuilder private var countdown: some View {
        if pending, let at = AssistantModel.date(approval.createdAt) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = Int(at.addingTimeInterval(AssistantModel.approvalWait).timeIntervalSince(context.date))
                Text(left > 0 ? "\(left / 60):\(String(format: "%02d", left % 60)) left" : "expiring")
                    .font(.caption.monospacedDigit()).foregroundStyle(left < 60 ? .orange : .secondary)
            }
        }
    }

    private func answer(_ decision: String) {
        Task {
            await assistant.answer(approval, decision: decision)
            dismiss()
        }
    }

    private func open() {
        guard let id = approval.sessionId else { return }
        dismiss()
        showJuancode?()
        model.showingBrief = false
        if model.isOracleSession(id) { model.openAssistantChat?(id) } else { model.revealSession(id) }
    }

    private func ask() {
        oracle.receiveAsk(Self.askPrompt(approval, args: args))
        dismiss()
        showJuancode?()
        oracle.showAssistant()
    }

    static func askPrompt(_ approval: AssistantApproval, args: String?) -> String {
        [
            "The trust gate is holding approval \(approval.id) for me: \(approval.tool). \(approval.summary)",
            args.map { "Exact call: \($0)" },
            "Help me decide whether to approve it. Don't answer it yourself; I approve or deny from the app.",
        ].compactMap { $0 }.joined(separator: "\n")
    }
}
