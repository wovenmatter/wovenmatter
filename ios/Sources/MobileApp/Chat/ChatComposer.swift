import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The chat composer: a rounded theme-whisper surface with a growing text area
/// and the dictation microphone beside it, and beneath them the one compact
/// row of controls. Sending while a turn runs steers it; Stop interrupts it.
struct ChatComposer: View {
    @Bindable var model: MobileModel
    @State private var focused = false
    @State private var dictationEditor = MobileDictationEditor()
    @State private var staging = false
    @State private var importingFiles = false
    @State private var choosingPhotos = false
    @State private var photos: [PhotosPickerItem] = []

    let chat: ChatModel
    private var session: SessionStore? { chat.session }
    private var isRunning: Bool { session?.isRunning == true }
    /// Its owner answers: the open chat's, or the machine a new chat starts on.
    private var reachable: Bool {
        session.map(\.isOwnerReachable) ?? chat.isMachineOnline
    }
    private var prompt: String { isRunning ? "Steer this run…" : "Message \(chat.agentName)…" }

    private var draft: Binding<String> {
        Binding(get: { chat.drafts[chat.draftKey, default: ""] }, set: { chat.drafts[chat.draftKey] = $0 })
    }

    private var staged: [AgentMessageAttachmentDraft] { chat.attachments[chat.draftKey] ?? [] }

    private var canSend: Bool {
        reachable && !staging && !chat.isSending && !DictationSession.shared.isBusy
            && (!draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !staged.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !staged.isEmpty { attachmentChips }
            HStack(alignment: .bottom, spacing: 8) {
                MobileDictationComposer(text: draft, focused: $focused, editor: dictationEditor,
                                        identity: "chat:\(chat.draftKey)", prompt: prompt)
                    .overlay(alignment: .topLeading) {
                        if draft.wrappedValue.isEmpty {
                            Text(prompt).foregroundStyle(WovenPalette.mutedForeground)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityIdentifier("chat-composer")
                MobileDictationMicrophone(editor: dictationEditor)
            }
            let settings = chat.composerSettings
            let models = chat.runsHere ? settings?.modelOptions : settings?.selectableModels
            ChatComposerControls(settings: settings, models: models ?? [],
                                 sessionID: session?.sessionID,
                                 error: session?.error, harnesses: chat.harnesses,
                                 chooseHarness: { [chat] in chat.choose($0) },
                                 offersPermissions: AgentRuntimeKind(runtime: chat.runtime)?.offersPermissions == true,
                                 apply: { [chat] change in
                                     guard let session = chat.session else {
                                         chat.chooseForNewChat(change)
                                         return true
                                     }
                                     await session.updateSettings(change)
                                     return session.error == nil
                                 },
                                 tools: model.app.agentTools, runsHere: chat.runsHere,
                                 newChatTools: chat.newChatTools,
                                 setNewChatTool: { [chat] in chat.setNewChatTool($0, enabled: $1) },
                                 configurable: (session.map(\.canChangeChoices) ?? true) && !isRunning) {
                addMenu
            } submission: {
                submission
            }
        }
        .mobileComposerSurface()
        .fileImporter(isPresented: $importingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            attachFiles(urls)
        }
        .photosPicker(isPresented: $choosingPhotos, selection: $photos, maxSelectionCount: AgentMessageAttachmentLimits.maximumCount, matching: .images)
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            attachPhotos(items)
        }
    }

    private var addMenu: some View {
        Menu {
            Button { choosingPhotos = true } label: { Label("Photos", systemImage: "photo") }
            Button { importingFiles = true } label: { Label("Files", systemImage: "doc") }
        } label: {
            LucideIcon(glyph: .plus, size: 20).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(WovenIconButtonStyle())
        .disabled(!reachable || staging || chat.isSending)
        .accessibilityLabel("Add to chat")
        .accessibilityIdentifier("chat-add")
    }

    @ViewBuilder private var submission: some View {
        if isRunning, let session {
            Button { Task { await session.stop() } } label: {
                Image(systemName: "stop.fill").font(.system(size: 14, weight: .semibold)).frame(width: 44, height: 44)
            }
            .buttonStyle(WovenIconButtonStyle())
            .disabled(!reachable || staging || chat.isSending)
            .accessibilityLabel("Stop run")
            .accessibilityIdentifier("chat-stop")
        }
        MobileSendButton(enabled: canSend, label: isRunning ? "Steer run" : "Send message") {
            focused = isRunning && focused
            Task { await chat.send() }
        }
        .accessibilityIdentifier("chat-send")
    }

    private var attachmentChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(staged) { attachment in
                    HStack(spacing: 6) {
                        Image(systemName: attachment.kind == .image ? "photo" : "doc")
                            .font(.caption.weight(.semibold)).foregroundStyle(WovenPalette.primary)
                        Text(attachment.displayName).font(.caption.weight(.medium)).lineLimit(1)
                        Button { chat.removeAttachment(attachment.id) } label: {
                            LucideIcon(glyph: .close, size: 12).frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(attachment.displayName)")
                    }
                    .padding(.leading, 9)
                    .background(WovenPalette.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
            }
        }
        .scrollIndicators(.never)
    }

    private func attachFiles(_ urls: [URL]) {
        let key = chat.draftKey
        staging = true
        Task {
            defer { staging = false }
            var files: [URL] = []
            for url in urls {
                do { files.append(try MobileFiles.copy(of: url)) } catch { chat.error = error.localizedDescription }
            }
            await chat.attach(files, to: key)
        }
    }

    private func attachPhotos(_ items: [PhotosPickerItem]) {
        let key = chat.draftKey
        staging = true
        Task {
            defer { staging = false }
            do {
                let urls = try await MobilePhotos.files(items)
                defer { MobilePhotos.remove(urls) }
                await chat.attach(urls, to: key)
            } catch {
                chat.error = error.localizedDescription
            }
        }
    }
}

/// Picked files are readable only while they are picked, and a message to
/// another machine is read again as it goes.
enum MobileFiles {
    /// A copy the app owns.
    static func copy(of url: URL) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let copy = URL.temporaryDirectory.appending(path: UUID().uuidString).appending(path: url.lastPathComponent)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }
}

/// Picked photos need a file name only while the shared attachment stager
/// prepares the image and keeps its own copy for the message.
enum MobilePhotos {
    static func files(_ items: [PhotosPickerItem]) async throws -> [URL] {
        var urls: [URL] = []
        do {
            for item in items {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw AgentMessageAttachmentError.unreadableFile("Photo")
                }
                let type = item.supportedContentTypes.first { $0.conforms(to: .image) } ?? .jpeg
                let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
                    .appendingPathExtension(type.preferredFilenameExtension ?? "jpg")
                try data.write(to: url, options: .atomic)
                urls.append(url)
            }
            return urls
        } catch {
            remove(urls)
            throw error
        }
    }

    static func remove(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}

/// The composer's surface: rounded theme-whisper over the page colour, opaque so
/// the transcript scrolling beneath never shows through. Channel chats use it too.
private struct MobileComposerSurface: ViewModifier {
    @Environment(\.wovenTheme) private var theme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: WovenMetrics.composerRadius, style: .continuous)
        content
            .padding(.horizontal, 15)
            .padding(.top, 13)
            .padding(.bottom, 6)
            .background {
                shape.fill(theme.palette.workspace)
                    .overlay(shape.fill(theme.palette.themeWhisper))
                    .overlay(shape.stroke(theme.palette.border, lineWidth: 0.5))
            }
    }
}

extension View {
    func mobileComposerSurface() -> some View { modifier(MobileComposerSurface()) }
}

/// The composer's round send button.
struct MobileSendButton: View {
    let enabled: Bool
    let label: String
    let action: () -> Void
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        Button(action: action) {
            LucideIcon(glyph: .arrowUp, size: 20)
                .foregroundStyle(WovenPalette.primaryForeground)
                .frame(width: 40, height: 40)
                .background(WovenPalette.primaryFill, in: Circle())
                .overlay { if theme == .dark { Circle().stroke(theme.palette.themeRing, lineWidth: 1) } }
                .opacity(enabled ? 1 : 0.4)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}
