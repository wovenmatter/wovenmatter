import Observation
import SwiftUI
import WovenProtocol

/// What Home, the project pages, the Inbox, Channels and the open pages do to chats, notes, apps,
/// projects, channels and their threads, through the shared stores as the Mac's sidebar does: renames,
/// pins, moves, Trash, and the removal of projects, channels and threads. Each page keeps its own, so
/// its prompts show over that page.
@MainActor
@Observable
final class HomeItemActions {
    enum Target: Equatable {
        case chat(String)
        case artifact(String)
        case project(String)
        case channel(ChannelTarget)
        case thread(ChannelTarget)
    }

    /// What the rename prompt renames, and the name being typed.
    var renaming: Target?
    var name = ""
    /// Why the channel or thread kept its name, in the prompt that shows again with the name typed.
    private(set) var renameFailure: String?
    /// The page shows, so a prompt of its own does too.
    @ObservationIgnored var isShown = false
    @ObservationIgnored private var oldName = ""
    /// Which of the page's two rename prompts shows. A name that failed shows again in the other one:
    /// SwiftUI misses a prompt that opens again as it closes.
    private(set) var prompt = 0
    var removingProject: ProjectRecord?
    var deletingThread: (target: ChannelTarget, title: String)?
    var deletingChannel: ChannelSummary?
    /// The channel the person deleted from this page, which closes as it goes.
    private(set) var deletedChannelID: String?
    /// The project whose devices are showing.
    var showingDevices: ProjectRecord?
    /// A move its server asked about before making it.
    var moveQuestion: ChatMove?
    /// The last change that failed.
    var error: String?

    func rename(_ target: Target, from current: String) {
        name = current
        oldName = current
        renameFailure = nil
        renaming = target
    }

    func commitRename(_ app: ApplicationModel) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = renaming, !name.isEmpty else { return }
        renaming = nil
        switch target {
        case .chat(let id): mutate(chat: id, .rename(name), app)
        case .artifact(let id): mutate(artifact: id, .rename(name), app)
        case .project(let id): project(app) { await $0.updateProject(id: id, name: name) }
        case .channel(let channel):
            // As long a name as the Mac's prompt takes.
            let name = String(name.prefix(80))
            rename(channel, target, to: name, app) {
                _ = try await $0.call("channels.rename", ["channelId": .string(channel.channelID), "name": .string(name)])
            }
        case .thread(let thread):
            rename(thread, target, to: name, app) { try await $0.renameThread(thread, title: name) }
        }
    }

    /// Renames a channel or thread. When that fails the prompt shows again with the name typed, or once
    /// the page or the channel is gone the failure says the name.
    private func rename(_ chat: ChannelTarget, _ target: Target, to name: String, _ app: ApplicationModel,
                        _ work: @escaping (ChannelsStore) async throws -> Void) {
        let oldName = oldName, typed = self.name
        Task {
            let channels = app.channels
            guard let failure = await channels.make(.edit, to: chat, named: oldName, done: "renamed to “\(name)”", work) else { return }
            guard isShown, renaming == nil, !channels.isGone(chat) else { return channels.notice = failure.text }
            prompt = 1 - prompt
            rename(target, from: oldName)
            self.name = typed
            renameFailure = failure.text
        }
    }

    /// Makes a change to a channel or thread if it is still allowed, and says so when it was not made.
    func change(_ change: ChannelChange, _ target: ChannelTarget, named name: String, done: String, _ app: ApplicationModel,
                _ work: @escaping (ChannelsStore) async throws -> Void) {
        Task {
            if let failure = await app.channels.make(change, to: target, named: name, done: done, work) { app.channels.notice = failure.text }
        }
    }

    /// Deletes a channel, which Settings on a Mac can restore.
    func delete(_ channel: ChannelSummary, _ app: ApplicationModel) {
        let target = ChannelTarget(machineID: channel.machineID, channelID: channel.id)
        // Before it is sent: the page can see the channel go before the answer comes.
        deletedChannelID = channel.id
        Task {
            let failure = await app.channels.make(.delete, to: target, named: channel.name, done: "deleted") {
                _ = try await $0.call("channels.delete", ["channelId": .string(channel.id)])
            }
            guard let failure else { return }
            deletedChannelID = nil
            app.channels.notice = failure.text
        }
    }

    /// Takes back what is asked about a channel or thread that was deleted meanwhile.
    func dropChannelQuestions() {
        switch renaming {
        case .channel, .thread: renaming = nil
        case .chat, .artifact, .project, nil: break
        }
        deletingChannel = nil
        deletingThread = nil
    }

    func mutate(chat id: String, _ mutation: WorkspaceConversationMutation, _ app: ApplicationModel) {
        Task {
            do { try await app.workspace.mutateConversation(id: id, mutation: mutation) }
            catch { self.error = error.localizedDescription }
        }
    }

    func mutate(artifact id: String, _ mutation: WorkspaceNoteMutation, _ app: ApplicationModel) {
        Task {
            do { try await app.workspace.mutateNote(id: id, mutation: mutation) }
            catch { self.error = error.localizedDescription }
        }
    }

    /// Runs a project change; the store reports a failure in `projectMutationError`.
    func project(_ app: ApplicationModel, _ change: @escaping (WorkspaceStore) async -> Bool) {
        Task {
            guard await !change(app.workspace) else { return }
            error = app.workspace.projectMutationError ?? "The project could not be changed."
            app.workspace.clearProjectMutationError()
        }
    }

    /// Moves a chat, asking the person when its server asks: whether to clone its
    /// repository there, or whether its working agent keeps going afterwards.
    func move(_ move: ChatMove, _ app: ApplicationModel) {
        Task {
            do {
                let moved = try await app.workspace.moveConversation(
                    id: move.conversationID, to: move.machineID, folderID: move.folderID, clone: move.clone,
                    keepGoing: move.keepGoing, historyOnly: move.reason == .historyOnlyNeeded)
                app.sessions.conversationState(for: move.conversationID)?.moved(to: moved.machineID)
            } catch let error as ProtocolError where [.cloneNeeded, .keepGoingNeeded, .historyOnlyNeeded].contains(error.code) {
                var asked = move
                asked.question = error.message
                asked.reason = error.code
                moveQuestion = asked
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Moves a project one place up or down among the pinned or the others.
    func reorder(_ project: ProjectRecord, by offset: Int, in projects: [ProjectRecord], _ app: ApplicationModel) {
        var ordered = projects
        guard let from = ordered.firstIndex(where: { $0.id == project.id }) else { return }
        let to = from + offset
        guard ordered.indices.contains(to), ordered[to].isPinned == project.isPinned else { return }
        ordered.swapAt(from, to)
        self.project(app) { await $0.setProjectOrder(ordered) }
    }

    /// Makes a note or app, in `projectID` when given, and opens its page.
    func create(_ kind: NoteArtifactKind, projectID: String?, model: MobileModel) {
        Task {
            if let id = await model.app.workspace.createNote(projectID: projectID, kind: kind) {
                model.open(artifactID: id)
            } else {
                error = model.app.workspace.noteMutationError ?? "The \(kind.displayName.lowercased()) could not be made."
                model.app.workspace.clearNoteMutationError()
            }
        }
    }
}

/// A chat moving to a device, and what the person answered about it.
struct ChatMove {
    let conversationID: String
    let machineID: String
    let folderID: String?
    var clone = false
    var keepGoing: Bool?
    var question = ""
    var reason: ProtocolError.Code?
}

/// The menus and swipe actions for chats, notes, apps, projects, channels and their threads.
@MainActor
struct HomeMenus {
    let model: MobileModel
    let actions: HomeItemActions

    private var app: ApplicationModel { model.app }
    private var places: HomePlaces { HomePlaces(model: model) }

    /// `pin` is the chat's pin where it is listed, when that is not its
    /// project's; `neighbors` is set where it shows among the pinned ones.
    @ViewBuilder
    func chat(_ chat: WorkspaceConversationRecord, pin: RowPin? = nil, neighbors: PinnedNeighbors? = nil) -> some View {
        let pin = pin ?? RowPin(isPinned: chat.isPinned, neighbors: neighbors,
                                setPinned: { actions.mutate(chat: chat.id, .setPinned($0), app) },
                                move: { app.workspace.moveConversationPin(id: chat.id, to: $0) })
        PinMenuButtons(isPinned: pin.isPinned, neighbors: pin.neighbors, onSetPinned: pin.setPinned, onMove: pin.move)
        Button("Rename") { actions.rename(.chat(chat.id), from: chat.title) }
        moveMenu(chat)
        Divider()
        Button("Move to Trash", role: .destructive) { actions.mutate(chat: chat.id, .moveToTrash, app) }
            .disabled(chat.activity == .working)
    }

    /// Move to is the Mac's: the other machines, none of which can take it while it moves or while its
    /// own is away, nor one that can't sync with it. Its turns go on where it moves to, so nothing is
    /// asked. Deleting it stops them, so Delete waits until none runs, as a chat's Trash does.
    @ViewBuilder
    func channel(_ channel: ChannelSummary) -> some View {
        let channels = app.channels
        let item = ChannelTarget(machineID: channel.machineID, channelID: channel.id)
        let isStill = channels.refusal(of: .edit, for: item) == nil
        Button("Rename") { actions.rename(.channel(item), from: channel.name) }
            .disabled(!isStill)
        let machines = channels.machineChoices
        if machines.contains(where: { $0.id != channel.machineID }) {
            if isStill {
                Menu("Move to") {
                    ForEach(machines) { machine in
                        let refusal = channels.refusal(of: .move(to: machine.id), for: item)
                        target(moveTitle(machine, refusal), chosen: refusal == .alreadyThere) { move(channel, item, to: machine) }
                            .disabled(refusal != nil)
                    }
                }
            } else {
                // iOS shows a disabled menu inside a menu as if it worked.
                Button("Move to") {}.disabled(true)
            }
        }
        Divider()
        Button("Delete…", role: .destructive) { actions.deletingChannel = channel }
            .disabled(channels.refusal(of: .delete, for: item) != nil)
    }

    private func moveTitle(_ machine: Machine, _ refusal: ChannelRefusal?) -> String {
        switch refusal {
        case .destinationAway: "\(machine.name) · Offline"
        case .cannotSync: "\(machine.name) · Can’t sync"
        default: machine.name
        }
    }

    private func move(_ channel: ChannelSummary, _ item: ChannelTarget, to machine: Machine) {
        actions.change(.move(to: machine.id), item, named: channel.name, done: "moved to \(machine.name)", app) { channels in
            guard let server = channels.server(for: channel.id), server.isConnected else { throw ChannelsCallError.notConnected }
            do {
                _ = try await server.call(MoveChannel(channelID: channel.id, targetMachineID: machine.id))
            } catch let error as ProtocolError {
                throw ChannelsCallError(message: error.message)
            }
            await channels.loadSavedChats()
        }
    }

    @ViewBuilder
    func threadPin(_ target: ChannelTarget, title: String, isPinned: Bool) -> some View {
        if let thread = target.conversationID {
            Button(isPinned ? "Unpin thread" : "Pin thread") {
                actions.change(.edit, target, named: title, done: isPinned ? "unpinned" : "pinned", app) {
                    try await $0.pinThread(channelID: target.channelID, conversationID: thread, pinned: !isPinned)
                }
            }
            .disabled(app.channels.refusal(of: .edit, for: target) != nil)
        }
    }

    /// A thread has no Trash, so Delete asks first. Neither works while the channel's machine is away or it moves.
    @ViewBuilder
    func thread(_ target: ChannelTarget, title: String) -> some View {
        Button("Rename") { actions.rename(.thread(target), from: title) }
            .disabled(app.channels.refusal(of: .edit, for: target) != nil)
        Divider()
        Button("Delete…", role: .destructive) { actions.deletingThread = (target, title) }
            .disabled(app.channels.refusal(of: .delete, for: target) != nil)
    }

    @ViewBuilder
    func artifact(_ note: WorkspaceNoteRecord, neighbors: PinnedNeighbors? = nil) -> some View {
        PinMenuButtons(isPinned: note.isPinned, neighbors: neighbors,
                       onSetPinned: { actions.mutate(artifact: note.id, .setPinned($0), app) },
                       onMove: { app.workspace.moveNotePin(id: note.id, to: $0) })
        Button("Rename") { actions.rename(.artifact(note.id), from: note.title) }
        let projects = places.projects
        if !projects.isEmpty {
            Menu("Move to Project") {
                target("No project", chosen: note.projectID == nil) { actions.mutate(artifact: note.id, .moveToProject(nil), app) }
                ForEach(projects) { project in
                    target(project.name, chosen: note.projectID == project.id) {
                        actions.mutate(artifact: note.id, .moveToProject(project.id), app)
                    }
                }
            }
        }
        Divider()
        Button("Move to Trash", role: .destructive) { actions.mutate(artifact: note.id, .moveToTrash, app) }
    }

    /// As the Mac's sidebar has it.
    @ViewBuilder
    func project(_ project: ProjectRecord) -> some View {
        let projects = places.projects
        let index = projects.firstIndex { $0.id == project.id }
        let above = index.flatMap { $0 > 0 ? projects[$0 - 1] : nil }
        let below = index.flatMap { $0 + 1 < projects.count ? projects[$0 + 1] : nil }
        Button(project.isPinned ? "Unpin" : "Pin") {
            actions.project(app) { await $0.updateProject(id: project.id, isPinned: !project.isPinned) }
        }
        Button("Move up") { actions.reorder(project, by: -1, in: projects, app) }
            .disabled(above?.isPinned != project.isPinned)
        Button("Move down") { actions.reorder(project, by: 1, in: projects, app) }
            .disabled(below?.isPinned != project.isPinned)
        Button("Rename") { actions.rename(.project(project.id), from: project.name) }
        Button("Devices…") { actions.showingDevices = project }
        Divider()
        Button("Remove project…", role: .destructive) { actions.removingProject = project }
    }

    @ViewBuilder
    func chatSwipes(_ chat: WorkspaceConversationRecord) -> some View {
        Button(role: .destructive) { actions.mutate(chat: chat.id, .moveToTrash, app) } label: {
            Label("Trash", glyph: .trash)
        }
        .disabled(chat.activity == .working)
    }

    @ViewBuilder
    func artifactSwipes(_ note: WorkspaceNoteRecord) -> some View {
        Button(role: .destructive) { actions.mutate(artifact: note.id, .moveToTrash, app) } label: {
            Label("Trash", glyph: .trash)
        }
    }

    @ViewBuilder
    func chatPin(_ chat: WorkspaceConversationRecord) -> some View {
        Button { actions.mutate(chat: chat.id, .setPinned(!chat.isPinned), app) } label: {
            Label(chat.isPinned ? "Unpin" : "Pin", glyph: .pin)
        }
        .tint(WovenPalette.primary)
    }

    @ViewBuilder
    func artifactPin(_ note: WorkspaceNoteRecord) -> some View {
        Button { actions.mutate(artifact: note.id, .setPinned(!note.isPinned), app) } label: {
            Label(note.isPinned ? "Unpin" : "Pin", glyph: .pin)
        }
        .tint(WovenPalette.primary)
    }

    @ViewBuilder
    func projectPin(_ project: ProjectRecord) -> some View {
        Button {
            actions.project(app) { await $0.updateProject(id: project.id, isPinned: !project.isPinned) }
        } label: {
            Label(project.isPinned ? "Unpin" : "Pin", glyph: .pin)
        }
        .tint(WovenPalette.primary)
    }

    /// The devices a chat can move to, where its agent is ready, in each project
    /// that has a folder there and in none. This device takes the chat with Pi Durable.
    @ViewBuilder
    private func moveMenu(_ chat: WorkspaceConversationRecord) -> some View {
        let devices = moveDevices(chat)
        let own = app.workspace.project(containing: chat.folderID)
        let projects = (own.map { [$0] } ?? []) + places.projects.filter { $0.id != own?.id }
        if !devices.isEmpty {
            Menu("Move to") {
                ForEach(projects) { project in
                    let folders = devices.compactMap { id in project.current(on: id) }
                    if !folders.isEmpty {
                        Section(project.name) {
                            ForEach(folders) { folder in
                                target(places.title(of: folder.machineID),
                                       chosen: folder.machineID == chat.machineID && own?.id == project.id) {
                                    move(chat, to: folder.machineID, folderID: folder.id)
                                }
                            }
                        }
                    }
                }
                Section("No project") {
                    ForEach(devices, id: \.self) { id in
                        target(places.title(of: id), chosen: id == chat.machineID && own == nil) {
                            move(chat, to: id, folderID: nil)
                        }
                    }
                }
            }
        }
    }

    private func moveDevices(_ chat: WorkspaceConversationRecord) -> [String] {
        guard let runtime = chat.runtimeKind, places.isReachable(chat.machineID) else { return [] }
        let others = places.isDevice(chat.machineID) ? app.devices.connected.sorted() : []
        return places.reachableDeviceIDs.filter { id in
            if id == chat.machineID { return true }
            if places.isDevice(id) {
                return app.machines.machineRuntimes[id]?.first { $0.runtime == .piDurable }?.signedIn != false
            }
            return app.machines.isRuntimeReady(runtime, on: id)
        } + others.filter { app.devices.device(id: $0) != nil && $0 != chat.machineID }
    }

    private func move(_ chat: WorkspaceConversationRecord, to machineID: String, folderID: String?) {
        actions.move(ChatMove(conversationID: chat.id, machineID: machineID, folderID: folderID), app)
    }

    private func target(_ title: String, chosen: Bool, move: @escaping () -> Void) -> some View {
        Button(action: move) {
            if chosen { Label(title, glyph: .check) } else { Text(title) }
        }
        .disabled(chosen)
    }
}

/// The project removal, channel and thread deletion and chat move questions, a project's
/// devices, and failures, over one page.
private struct HomeItemPrompts: ViewModifier {
    @Bindable var actions: HomeItemActions
    let model: MobileModel

    @Environment(\.wovenTheme) private var theme

    private var places: HomePlaces { HomePlaces(model: model) }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(removal.map { "Remove \($0.name)?" } ?? "",
                                isPresented: Binding(get: { actions.removingProject != nil },
                                                     set: { if !$0 { actions.removingProject = nil } }),
                                titleVisibility: .visible, presenting: removal) { project in
                Button("Remove Project Only", role: .destructive) { remove(project, deleteDirectories: false) }
                if project.folders.contains(where: \.managedRoot) {
                    Button("Remove Project and Delete Directories", role: .destructive) { remove(project, deleteDirectories: true) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { project in
                Text(removalMessage(project))
            }
            .confirmationDialog(actions.deletingThread.map { "Delete “\($0.title)”?" } ?? "",
                                isPresented: Binding(get: { actions.deletingThread != nil },
                                                     set: { if !$0 { actions.deletingThread = nil } }),
                                titleVisibility: .visible, presenting: actions.deletingThread) { thread in
                Button("Delete Thread", role: .destructive) {
                    actions.change(.delete, thread.target, named: thread.title, done: "deleted", model.app) {
                        try await $0.deleteThread(thread.target)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Its messages are deleted from every device. This can’t be undone.")
            }
            .confirmationDialog(actions.deletingChannel.map { "Delete “\($0.name)”?" } ?? "",
                                isPresented: Binding(get: { actions.deletingChannel != nil },
                                                     set: { if !$0 { actions.deletingChannel = nil } }),
                                titleVisibility: .visible, presenting: actions.deletingChannel) { channel in
                Button("Delete Channel", role: .destructive) { actions.delete(channel, model.app) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("You can restore it from Settings → Channels on a Mac.")
            }
            .alert(actions.moveQuestion?.question ?? "",
                   isPresented: Binding(get: { actions.moveQuestion != nil }, set: { if !$0 { actions.moveQuestion = nil } }),
                   presenting: actions.moveQuestion) { move in
                if move.reason == .historyOnlyNeeded {
                    Button("Move Chat") { actions.move(move, model.app) }
                } else if move.reason == .cloneNeeded {
                    Button("Clone and Move") { answer(move) { $0.clone = true } }
                } else {
                    Button("Move and Keep Going") { answer(move) { $0.keepGoing = true } }
                    Button("Move and Stop") { answer(move) { $0.keepGoing = false } }
                }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $actions.showingDevices) { project in
                ProjectDevicesSheet(model: model, projectID: project.id).sheetTheme(theme)
            }
            .alert(actions.error ?? "", isPresented: Binding(get: { actions.error != nil },
                                                             set: { if !$0 { actions.error = nil } })) {
                Button("OK", role: .cancel) {}
            }
    }

    private var removal: ProjectRecord? { actions.removingProject }

    private func remove(_ project: ProjectRecord, deleteDirectories: Bool) {
        actions.project(model.app) { await $0.deleteProject(id: project.id, deleteDirectories: deleteDirectories) }
    }

    private func answer(_ move: ChatMove, _ change: (inout ChatMove) -> Void) {
        var move = move
        change(&move)
        actions.move(move, model.app)
    }

    /// A phone's own directories are in the app, so they are not named.
    private func removalMessage(_ project: ProjectRecord) -> String {
        let made = project.folders.filter(\.managedRoot)
        guard !made.isEmpty else {
            return "Remove the project from Woven. Its directories, files, chats, notes and apps are kept."
        }
        let paths = made.filter { !places.isDevice($0.machineID) }.compactMap(\.rootPath)
        let named = paths.isEmpty ? "" : ": " + paths.joined(separator: ", ")
        return "Remove the project from Woven, or also delete the directories Woven made for it and every file in them\(named). Chats, notes and apps stay in Woven."
    }
}

/// One of a page's two rename prompts.
private struct RenamePrompt: ViewModifier {
    @Bindable var actions: HomeItemActions
    let model: MobileModel
    let prompt: Int

    private var isPresented: Bool { actions.renaming != nil && actions.prompt == prompt }

    func body(content: Content) -> some View {
        content
            .alert(renameTitle, isPresented: Binding(get: { isPresented },
                                                     set: { if !$0, isPresented { actions.renaming = nil } })) {
                TextField("Name", text: $actions.name)
                    .accessibilityIdentifier("home-rename-field")
                Button("Cancel", role: .cancel) {}
                Button("Rename") { actions.commitRename(model.app) }
                    .disabled(actions.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                if let failure = actions.renameFailure { Text(failure) }
            }
    }

    private var renameTitle: String {
        switch actions.renaming {
        case .chat: "Rename Chat"
        case .artifact(let id):
            model.app.workspace.workspaceOverview?.notes.first { $0.id == id }?.kind == .html ? "Rename App" : "Rename Note"
        case .project: "Rename Project"
        case .channel: "Rename Channel"
        case .thread: "Rename Thread"
        case nil: ""
        }
    }
}

extension View {
    func homeItemPrompts(_ actions: HomeItemActions, model: MobileModel) -> some View {
        modifier(HomeItemPrompts(actions: actions, model: model))
            .modifier(RenamePrompt(actions: actions, model: model, prompt: 0))
            .modifier(RenamePrompt(actions: actions, model: model, prompt: 1))
            .onAppear { actions.isShown = true }
            .onDisappear { actions.isShown = false }
    }
}
