import SwiftUI
import UIKit
import WovenProtocol

/// Where things are, as Home and the project pages name them: this phone, each
/// Mac or Linux device, and another Apple device's Quick Chats.
@MainActor
struct HomePlaces {
    let model: MobileModel

    private var app: ApplicationModel { model.app }

    /// "This iPhone" or "This iPad": the device itself, as "This Mac" is the Mac.
    static var deviceTitle: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "This iPad" : "This iPhone"
    }

    var deviceID: String? { model.deviceID }

    var overview: WorkspaceOverview { app.workspace.workspaceOverview ?? .empty }

    /// Every project in sidebar order, the pinned ones first.
    var projects: [ProjectRecord] {
        let (pinned, others) = ProjectRecord.split(overview.projects)
        return pinned + others
    }

    func isDevice(_ machineID: String) -> Bool { machineID == deviceID }

    /// The device's name: this one, a Mac or Linux machine as the person named it, or another Apple device.
    func title(of machineID: String) -> String {
        if isDevice(machineID) { return Self.deviceTitle }
        if let machine = app.machines.machine(id: machineID) { return app.settings.deviceName(of: machine) }
        return app.devices.names[machineID] ?? "Another device"
    }

    /// Whether the owner can carry out a change now: this device always, a
    /// machine while its server is connected.
    func isReachable(_ machineID: String) -> Bool {
        isDevice(machineID) || app.machines.machine(id: machineID)?.isOnline == true
    }

    /// The devices a project can have a folder on now: this one, then each machine that is online.
    var reachableDeviceIDs: [String] {
        (deviceID.map { [$0] } ?? []) + app.machines.connectedMachines.filter(\.isOnline).map(\.id)
    }

    /// Where a chat runs, for lists that mix devices: its agent and its
    /// device, or Quick Chat with the Apple device that owns it.
    func place(of conversation: WorkspaceConversationRecord) -> String {
        if isDevice(conversation.machineID) { return "Quick Chat" }
        if let machine = app.machines.machine(id: conversation.machineID) {
            return "\(conversation.runtimeName) · \(app.settings.deviceName(of: machine))"
        }
        return "Quick Chat · \(title(of: conversation.machineID))"
    }

    /// Chats, the pinned first in the order they were given, then the newest.
    func sorted(_ conversations: [WorkspaceConversationRecord]) -> [WorkspaceConversationRecord] {
        let shown = conversations.filter { !$0.isArchived && $0.hasMessages }
        return shown.filter(\.isPinned).sorted { PinnedOrder.precedes(($0.pinOrder, $0.id), ($1.pinOrder, $1.id)) }
            + shown.filter { !$0.isPinned }.sorted {
                ($0.lastMessageAt ?? .distantPast, $0.id) > ($1.lastMessageAt ?? .distantPast, $1.id)
            }
    }

    /// Notes or apps, the pinned first in the order they were given, then the most recently changed.
    func sorted(_ notes: [WorkspaceNoteRecord]) -> [WorkspaceNoteRecord] {
        notes.filter(\.isPinned).sorted { PinnedOrder.precedes(($0.pinOrder, $0.id), ($1.pinOrder, $1.id)) }
            + notes.filter { !$0.isPinned }.sorted {
                ($0.updatedAt ?? $0.createdAt ?? .distantPast, $0.id) > ($1.updatedAt ?? $1.createdAt ?? .distantPast, $1.id)
            }
    }

    /// How many chats, notes and apps each project holds.
    var counts: [String: Int] {
        var counts: [String: Int] = [:]
        let projectOfFolder = Dictionary(overview.folders.map { ($0.id, $0.projectID) }, uniquingKeysWith: { first, _ in first })
        for conversation in overview.conversations where !conversation.isArchived && conversation.hasMessages {
            if let id = conversation.folderID.flatMap({ projectOfFolder[$0] }) { counts[id, default: 0] += 1 }
        }
        for note in overview.notes {
            if let id = note.projectID { counts[id, default: 0] += 1 }
        }
        return counts
    }

    /// The newest chats and notes across every project, as the Mac's Recents shows them.
    var recents: [HomeRecentItem] {
        let items = overview.conversations.filter { !$0.isArchived && $0.hasMessages }.map(HomeRecentItem.chat)
            + overview.notes.filter { $0.kind == .note }.map(HomeRecentItem.artifact)
        return Array(items.sorted { ($0.date, $0.id) > ($1.date, $1.id) }.prefix(14))
    }
}

enum HomeRecentItem: Identifiable {
    case chat(WorkspaceConversationRecord)
    case artifact(WorkspaceNoteRecord)

    var id: String {
        switch self {
        case .chat(let chat): "chat:" + chat.id
        case .artifact(let note): "artifact:" + note.id
        }
    }

    var date: Date {
        switch self {
        case .chat(let chat): chat.lastMessageAt ?? .distantPast
        case .artifact(let note): note.updatedAt ?? note.createdAt ?? .distantPast
        }
    }
}

/// A list row's time: the time today, else the day.
func homeRowTime(_ date: Date?) -> String {
    guard let date, date > .distantPast else { return "" }
    if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
    return date.formatted(.dateTime.month(.abbreviated).day())
}
