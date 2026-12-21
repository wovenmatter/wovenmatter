import SwiftUI

/// A chat starts in a project or in none. Its device is chosen in the composer.
struct NewChatMenuItems: View {
    @Bindable var model: MobileModel

    var body: some View {
        Button("No project") { model.newChat(in: nil) }
            .accessibilityIdentifier("new-chat-no-project")
        Section {
            ForEach(HomePlaces(model: model).projects) { project in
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
