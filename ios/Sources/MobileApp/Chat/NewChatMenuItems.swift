import SwiftUI

/// New Chat, as a native menu's items: Quick Chat on this device, then No
/// project and every project, as the Mac's New chat lists them. The chat
/// opens at once on the tab the person is on, with the harness last used.
struct NewChatMenuItems: View {
    @Bindable var model: MobileModel

    var body: some View {
        Button { model.newQuickChat() } label: {
            Label { Text("Quick Chat") } icon: { harnessImage(.defaultAgent) }
        }
        .accessibilityIdentifier("new-chat-quick-chat")
        let hasMachine = model.app.machines.isConnected
        let projects = HomePlaces(model: model).projects
        Section {
            // Without a machine, a chat in no project is a Quick Chat.
            if hasMachine {
                Button("No project") { model.newChat(in: nil) }
                    .accessibilityIdentifier("new-chat-no-project")
            }
            ForEach(projects) { project in
                Button(project.name) { model.newChat(in: project) }
                    .accessibilityIdentifier("new-chat-project-\(project.id)")
            }
        }
    }
}

/// New Note, as a native menu's items: No project and every project.
struct NewNoteMenuItems: View {
    @Bindable var model: MobileModel
    let actions: HomeItemActions

    var body: some View {
        Button("No project") { actions.create(.note, projectID: nil, model: model) }
            .accessibilityIdentifier("new-note-no-project")
        Section {
            ForEach(HomePlaces(model: model).projects) { project in
                Button(project.name) { actions.create(.note, projectID: project.id, model: model) }
                    .accessibilityIdentifier("new-note-project-\(project.id)")
            }
        }
    }
}
