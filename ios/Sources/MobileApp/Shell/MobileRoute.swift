import SwiftUI

/// Every page a tab pushes onto its stack. Most keep the bottom bar; a chat,
/// a bot's channel or thread or the Forum, and an artifact fill the screen,
/// with the bar gone to make room for the keyboard.
enum MobileRoute: Hashable {
    // Pages that keep the bottom bar.
    /// Every chat, note and app, those in no project included.
    case allProjects
    case project(String)
    case trash
    /// The Forum and the bots.
    case bots
    case settings(SettingsPage)
    case scheduledTasks, library, databases, usage
    /// One scheduled task, by its entry's id.
    case scheduledTask(String)
    /// One database's tables, then one table's rows.
    case database(machineID: String, databaseID: String)
    case databaseTable(machineID: String, databaseID: String, table: String)
    // Pages that hide it.
    /// The chat `MobileModel.chat` shows. There is one, so a stack holds it once.
    case chat
    /// A bot's main channel or one of its threads, or the Forum or one of its threads.
    case bot(BotTarget)
    case artifact(String)

    var hidesBar: Bool {
        switch self {
        case .allProjects, .project, .trash, .bots, .settings, .scheduledTasks, .scheduledTask, .library, .databases, .database,
             .databaseTable, .usage: false
        case .chat, .bot, .artifact: true
        }
    }
}

/// The page each route shows. Every tab's stack uses this one mapping.
struct MobileRoutePage: View {
    @Bindable var model: MobileModel
    let route: MobileRoute

    var body: some View {
        switch route {
        case .allProjects: ProjectPage(model: model, projectID: nil).mobileBarInset()
        case .project(let id): ProjectPage(model: model, projectID: id).mobileBarInset()
        case .trash: TrashPage(model: model).mobileBarInset()
        case .bots: BotsPage(model: model).mobilePageSurface().mobileBarInset()
        case .settings(let page): SettingsPageView(model: model, page: page).mobileBarInset()
        case .scheduledTasks: ScheduledTasksPage(model: model).mobilePageSurface().mobileBarInset()
        case .scheduledTask(let id): ScheduledTaskPage(model: model, taskID: id).mobilePageSurface().mobileBarInset()
        case .library: LibraryPage(model: model).mobilePageSurface().mobileBarInset()
        case .databases: DatabasesPage(model: model).mobilePageSurface().mobileBarInset()
        case let .database(machineID, databaseID):
            DatabasesTablesPage(model: model, machineID: machineID, databaseID: databaseID)
                .mobilePageSurface().mobileBarInset()
        case let .databaseTable(machineID, databaseID, table):
            DatabasesRowsPage(model: model, machineID: machineID, databaseID: databaseID, table: table)
                .mobilePageSurface().mobileBarInset()
        case .usage: UsagePage(model: model).mobilePageSurface().mobileBarInset()
        case .chat: ChatPage(model: model).mobilePageSurface()
        case .bot(let target): BotPage(model: model, target: target, embedded: false).mobilePageSurface()
        case .artifact(let id): ArtifactPage(model: model, artifactID: id).mobilePageSurface()
        }
    }
}
