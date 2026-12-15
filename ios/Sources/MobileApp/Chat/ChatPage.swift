import SwiftUI
import WovenProtocol

/// The open chat, or a new one, filling the screen: the shared detail header
/// (where it runs under its title, and its actions), the transcript, and the
/// composer at the bottom with only the safe area under it.
struct ChatPage: View {
    @Bindable var model: MobileModel
    @State private var actions = HomeItemActions()

    let chat: ChatModel
    private var app: ApplicationModel { model.app }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomStack }
            .mobileDetailHeader(title: title, subtitle: subtitle) { menu }
            .task(id: chat.sessionID) {
                guard let id = chat.sessionID else { return }
                app.workspace.markConversationRead(id: id)
                await app.sessions.follow(id)
            }
            .task(id: [chat.sessionID, chat.machineID, chat.runtime.rawValue, chat.isMachineOnline ? "online" : nil]) {
                await chat.loadNewChatOptions()
            }
            .homeItemPrompts(actions, model: model)
            // Trashed here or on another machine: back to where it was opened from.
            .onChange(of: chat.conversation?.id) { old, new in
                if let old, new == nil, chat.sessionID == old { model.removeChat(old) }
            }
    }

    /// Another new chat where this one is, then the chat's own actions once it exists.
    private var menu: some View {
        Menu {
            Button { chat.startAnother() } label: { Label(newChatTitle, glyph: .squarePen) }
                .disabled(chat.sessionID == nil)
                .accessibilityIdentifier("chat-new-session")
            if let conversation = chat.conversation {
                Divider()
                HomeMenus(model: model, actions: actions).chat(conversation)
            }
        } label: {
            Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Chat actions")
        .accessibilityIdentifier("chat-actions")
    }

    private var title: String {
        if let conversation = chat.conversation { return conversation.title }
        return chat.isQuickChat ? "Quick Chat" : "New Chat"
    }

    private var newChatTitle: String {
        if chat.isQuickChat, chat.project == nil { return "New Quick Chat" }
        return chat.project.map { "New Chat in \($0.name)" } ?? "New Chat"
    }

    /// Where an open chat runs: Quick Chat, or its agent on its device. A new
    /// chat says its project and device above its composer.
    private var subtitle: String? {
        if chat.sessionID == nil { return chat.isQuickChat ? chat.project?.name : nil }
        if chat.isQuickChat { return "Quick Chat" }
        return chat.machineID.map { "\(chat.agentName) · \(chat.machineName($0))" }
    }

    @ViewBuilder private var content: some View {
        if let session = chat.session {
            if session.hasLoaded || !session.messages.isEmpty {
                ChatTranscript(app: app, session: session)
            } else {
                Color.clear
            }
        } else {
            NewChatEmptyState(runtime: chat.runtime, title: title, agent: chat.isQuickChat ? nil : chat.agentName)
        }
    }

    private var bottomStack: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let session = chat.session, let interaction = session.interactions.first {
                SessionInteractionCard(interaction: interaction, submit: { values in
                    await session.submitSecret(interaction.id, values: values)
                }) { response in
                    Task { await session.answer(interaction.id, with: response) }
                }
                .disabled(!session.isOwnerReachable)
                .id(interaction.id)
            }
            if let id = chat.sessionID, chat.conversation?.pullRequests.isEmpty == false {
                ScrollView {
                    ConversationPullRequestStrip(sessionID: id)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: 44)
            }
            ChatNotices(model: model, chat: chat)
            if chat.sessionID == nil, !chat.isQuickChat { NewChatPlace(chat: chat) }
            ChatComposer(model: model, chat: chat)
        }
        .frame(maxWidth: 768)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background { MobileBottomFade() }
    }
}

/// A new chat before its first message: who it is with, as on the Mac.
private struct NewChatEmptyState: View {
    let runtime: RuntimeKind
    let title: String
    /// Whom a message goes to; a Quick Chat has only itself.
    let agent: String?

    var body: some View {
        VStack(spacing: 6) {
            AgentIcon(runtime: AgentRuntimeKind(runtime: runtime), size: 40).padding(.bottom, 6)
            Text(title).font(.title3.weight(.semibold))
            Text(agent.map { "Send a message to \($0) to start this chat." } ?? "Send a message to start this chat.")
                .font(.subheadline)
                .foregroundStyle(WovenPalette.mutedForeground)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-empty-state")
    }
}

/// A new chat's project and the device it runs on, above its composer as on
/// the Mac: each a menu until the first message fixes them.
private struct NewChatPlace: View {
    let chat: ChatModel

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                choice("No project", chosen: chat.project == nil) { chat.choose(project: nil) }
                Section("Projects") {
                    ForEach(chat.projectChoices) { project in
                        choice(project.name, chosen: chat.project?.id == project.id) { chat.choose(project: project) }
                    }
                }
            } label: {
                chip(.folder, chat.project?.name ?? "No project")
            }
            .accessibilityLabel("Project")
            .accessibilityValue(chat.project?.name ?? "No project")
            .accessibilityIdentifier("new-chat-project")
            let machines = chat.machineChoices
            if machines.count < 2 {
                chip(.monitor, chat.machineName(chat.machineID))
            } else {
                Menu {
                    ForEach(machines) { machine in
                        let name = chat.machineName(machine.id)
                        choice(machine.isOnline ? name : "\(name) · Offline", chosen: machine.id == chat.machineID) {
                            chat.choose(machineID: machine.id)
                        }
                        .disabled(!machine.isOnline)
                    }
                } label: {
                    chip(.monitor, chat.machineName(chat.machineID))
                }
                .accessibilityLabel("Device")
                .accessibilityValue(chat.machineName(chat.machineID))
                .accessibilityIdentifier("new-chat-device")
            }
            Spacer(minLength: 0)
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .padding(.horizontal, 2)
    }

    private func chip(_ glyph: LucideGlyph, _ title: String) -> some View {
        HStack(spacing: 6) {
            LucideIcon(glyph: glyph, size: 14)
            Text(title).font(.footnote.weight(.medium)).lineLimit(1)
        }
        .foregroundStyle(WovenPalette.mutedForeground)
        .padding(.horizontal, 8)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func choice(_ title: String, chosen: Bool, choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            if chosen { Label(title, glyph: .check) } else { Text(title) }
        }
    }
}

/// Quiet lines above the composer: Quick Chat's setup, where a chat's owner
/// is, progress of a message just sent, and a send that failed.
private struct ChatNotices: View {
    @Bindable var model: MobileModel
    @Environment(\.wovenTheme) private var theme

    let chat: ChatModel
    private var app: ApplicationModel { model.app }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if chat.isQuickChat, let deviceID = model.deviceID {
                QuickChatSetupNotice(model: model, deviceID: deviceID, isNew: chat.sessionID == nil)
            }
            if let caption = ownerCaption {
                caption.font(.caption).foregroundStyle(WovenPalette.mutedForeground)
                    .accessibilityIdentifier("chat-owner-caption")
            }
            if let progress = chat.progress {
                Text(progress).font(.caption).foregroundStyle(WovenPalette.mutedForeground)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityIdentifier("chat-send-progress")
            }
            if let error = chat.error ?? chat.session?.error {
                Text(error).font(.caption).foregroundStyle(WovenPalette.danger)
                    .accessibilityIdentifier("chat-error")
            }
        }
        .padding(.horizontal, 6)
    }

    /// An open chat whose owner the device cannot reach now shows its saved
    /// items, and a new chat can be written; this says why sending is off.
    private var ownerCaption: Text? {
        if chat.sessionID == nil, !chat.isQuickChat, !chat.isMachineOnline {
            return Text("\(chat.machineName(chat.machineID)) is offline. Choose another device, or send when it’s back.")
        }
        guard let session = chat.session, let conversation = chat.conversation, session.hasLoaded,
              !session.isOwnerReachable, !chat.isSending else { return nil }
        if conversation.machineID == model.deviceID { return nil }
        if let machine = app.machines.machine(id: conversation.machineID) {
            return Text("\(machine.name) is offline. This chat continues when it’s back.")
        }
        return Text("Quick Chat from another device")
    }
}

/// "Sign in to a model provider to use Quick Chat", then "Add a web search key
/// for answers from the web", each opening its Settings page.
private struct QuickChatSetupNotice: View {
    @Bindable var model: MobileModel
    let deviceID: String
    let isNew: Bool
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        // The core reports Quick Chat signed out until a model provider is signed in on this device.
        let quickChat = model.app.machines.machineRuntimes[deviceID]?.first { $0.runtime == .piDurable }
        let signIns = model.app.machines.providerSignIns(on: deviceID)
        let searchKey = signIns.contains {
            $0.state == .credentialsPresent && ProviderConnectionID(rawValue: $0.id)?.isSearchProvider == true
        }
        Group {
            if quickChat?.signedIn == false {
                notice("Sign in to a model provider to use Quick Chat", identifier: "quick-chat-setup") {
                    model.openSettings(.providers)
                }
            } else if quickChat != nil, isNew, !searchKey {
                notice("Add a web search key for answers from the web", identifier: "quick-chat-web-search-setup") {
                    model.openSettings(.provider(model.app.connections.configuration.searchProvider))
                }
            }
        }
        .task(id: deviceID) { await model.app.machines.refreshProviderSignIns(on: deviceID) }
    }

    private func notice(_ text: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(text).font(.footnote).foregroundStyle(WovenPalette.mutedForeground)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                LucideIcon(glyph: .arrowRight, size: 12).foregroundStyle(WovenPalette.mutedForeground)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous).fill(theme.palette.workspace)
                    .overlay(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous).fill(theme.palette.themeWhisper))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}
