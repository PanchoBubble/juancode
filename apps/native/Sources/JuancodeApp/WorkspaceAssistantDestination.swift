import SwiftUI
import JuancodeCore
import JuancodeWire

/// Both destinations reuse the durable output and decision presentation.
struct WorkspaceAssistantChrome<Content: View>: View {
    let openSession: (String) -> Void
    var showsInbox = true
    @ViewBuilder var content: () -> Content
    @State private var inbox = false
    @Environment(AppModel.self) private var model

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if showsInbox && geometry.size.width < 850 {
                        Button("Output inbox · Needs you") { inbox = true }
                            .buttonStyle(WorkspaceButtonStyle()).padding(8)
                    }
                    content()
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsInbox && geometry.size.width >= 850 {
                    Divider()
                    WorkspaceOutputRail(openSession: openSession).frame(width: 276)
                }
            }
        }
        .sheet(isPresented: $inbox) {
            VStack(spacing: 0) {
                Button("Close inbox") { inbox = false }.padding(8)
                WorkspaceOutputRail { id in inbox = false; openSession(id) }
            }.frame(width: 340, height: 650)
        }
        // The notes modal is the window's sheet, so this one has to leave first.
        .onChange(of: model.notesModal) { _, modal in if modal != nil { inbox = false } }
        .foregroundStyle(WorkspaceTheme.text).background(WorkspaceTheme.field).tint(WorkspaceTheme.accent)
    }
}

struct WorkspaceAssistantDestination: View {
    var showsInbox = true
    var close: (() -> Void)? = nil
    @Environment(AppModel.self) private var model
    @Environment(OracleModel.self) private var oracle
    var body: some View {
        WorkspaceAssistantChrome(openSession: model.openOnAgentMap, showsInbox: showsInbox) {
            BriefChatView(assistant: oracle.assistant, close: close)
        }
    }
}
