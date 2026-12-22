import Foundation
import Observation
import WovenProtocol

#if os(macOS)
/// Local presentation only. The owner's transcript is the sole saved copy.
struct PendingSend: Equatable {
    let text: String
    let attachments: [AgentMessageAttachmentDraft]
    let citations: [ConversationCitation]
    let previousMessageID: String?
    let steering: Bool
    var worktree = false
    let started = Date()

    var message: String { ConversationCitation.message(text, citing: citations) }

    @MainActor func shouldShow(in session: SessionStore?) -> Bool {
        !steering && session?.isRunning != true && session?.lastPersonalMessageID == previousMessageID
            && AgentMessageInput(text: message, attachments: attachments).goal == nil
    }
}
#endif

/// One open chat, fed by the owning machine's server: its finished items, the
/// item in progress, run state, questions and approvals, settings, goal and
/// task progress. Commands send, stop, answer, change settings and page back.
@MainActor
@Observable
final class SessionStore {
    let sessionID: String
    let transcriptState = ConversationTranscriptState()

    /// Messages in order, the item in progress last while it streams.
    private(set) var messages: [WorkspaceMessageRecord] = []
    #if os(macOS)
    var lastPersonalMessageID: String? {
        messages.last { $0.role == .user && $0.senderKind == nil }?.id
    }

    /// Resolve reports against the current workspace even when the transcript
    /// arrived before the list of sessions.
    var independentSessionIDs: Set<String> { workspace?.independentSessionIDs ?? [] }

    /// Send can finish before the live subscription delivers its item.
    /// Keep showing it without holding up the next send.
    var acceptedSend: PendingSend?
    #endif

    private(set) var runs: [WorkspaceRunRecord] = []
    private(set) var runActivities: [WorkspaceRunActivityRecord] = []
    /// `runActivities` by run, and each reply's run, grouped once for each
    /// change of them: the transcript reads them on every pass, and a row
    /// whose run's records are the same array draws nothing again.
    private(set) var activitiesByRunID: [String: [WorkspaceRunActivityRecord]] = [:]
    private(set) var runsByAssistantMessageID: [String: WorkspaceRunRecord] = [:]
    private(set) var taskProgress: ConversationTaskProgress?
    private(set) var hasOlderMessages = false
    @ObservationIgnored private var olderRead: Task<Bool, Never>?

    /// A phone takes individual messages on its outbound connection.
    /// Its finished items arrive by sync, without a live subscription.
    private var connectedDevice: String? {
        guard let workspace, let id = namedOwnerID ?? ownerID ?? workspace.conversation(id: sessionID)?.machineID,
              workspace.isRemoteDevice(id), workspace.isReachable(id) else { return nil }
        return id
    }

    var canSend: Bool { isOwnerReachable || connectedDevice != nil }

    // Read once on connection or sync. While running, check again so Stop
    // clears even when an interruption leaves no new transcript items.
    @ObservationIgnored private var statusDevice: String?
    private func readDeviceStatus() async {
        guard let id = connectedDevice, let workspace else {
            if statusDevice != nil { run = .idle }
            statusDevice = nil
            return
        }
        guard statusDevice != id || run == .running else { return }
        statusDevice = id
        do {
            let status = try await workspace.command(ReadChatStatus(sessionID: sessionID), on: id)
            guard connectedDevice == id, !isFollowing, !Task.isCancelled else { return }
            if run != status.run { run = status.run }
            applyGoal(status.goal)
        } catch {
            statusDevice = nil
        }
    }

    /// False while the owning machine cannot be reached: its saved items show and sending is disabled.
    /// A chat shown again from what was kept counts as reached while its live view resumes.
    var isOwnerReachable: Bool { standsLive && owner?.isConnected == true }
    /// The owning machine's server is not connected, once the chat shows
    /// anything. Unlike `isOwnerReachable`, a live view still on its way from
    /// a connected owner does not count, so a chat being opened never reads
    /// as offline.
    var isOwnerDisconnected: Bool { hasLoaded && owner?.isConnected != true && connectedDevice == nil }
    /// A turn is running on the owner.
    var isRunning: Bool { run == .running }
    /// The runtime no longer has this chat's native session: it can only be
    /// read until the person continues it (`continueSession`).
    var isNativeSessionGone: Bool { run == .nativeSessionGone }
    /// The notice that says so, which offers to continue.
    private(set) var goneNoticeID: String?
    /// Questions, approvals and forms the running turn waits on.
    private(set) var interactions: [SessionInteraction] = []
    /// The runtime's settings, with the choices the owner has not answered
    /// yet over them: what the owner reported, and until it has, the
    /// session's saved choices with the options its runtime last reported on
    /// any machine (`seeded`), so the composer shows them from the first frame.
    var settings: SessionSettings? {
        guard var settings = shownSettings else { return nil }
        settings.model = requested.model ?? settings.model
        settings.thinking = requested.thinking ?? settings.thinking
        settings.permission = requested.permission ?? settings.permission
        settings.speed = requested.speed ?? settings.speed
        return settings
    }
    /// A first open with no options known to its owner keeps the seeded lists.
    private var shownSettings: SessionSettings? {
        guard var reported else { return seeded }
        if awaitingOptions, let seeded, reported.modelOptions.isEmpty, reported.permissionOptions.isEmpty {
            reported.modelOptions = seeded.modelOptions
            reported.modelOptionMetadata = seeded.modelOptionMetadata
            reported.thinkingLevels = reported.thinkingLevels.isEmpty ? seeded.thinkingLevels : reported.thinkingLevels
            reported.thinkingOptionMetadata.merge(seeded.thinkingOptionMetadata) { own, _ in own }
            reported.permissionOptions = seeded.permissionOptions
            reported.permissionOptionMetadata = seeded.permissionOptionMetadata
        }
        return reported
    }
    /// The workspace's record of the session's saved choices, with the
    /// options its runtime last reported on any machine (a synced setting).
    private var seeded: SessionSettings? {
        guard let conversation = workspace?.conversation(id: sessionID) else { return nil }
        return settingsStore?.sessionSettings(runtime: conversation.runtime, choices: RuntimeChoices(
            model: conversation.model, thinking: conversation.thinking, permission: conversation.permission))
    }
    private var reported: SessionSettings?
    /// The runtime is opening for the first time on its machine, which knows
    /// none of its options yet (`SessionConfiguration.awaitingOptions`).
    private var awaitingOptions = false
    /// Its options are still to come: they are awaited and no machine has reported them.
    var optionsLoading: Bool {
        awaitingOptions && seeded.map { $0.modelOptions.isEmpty && $0.permissionOptions.isEmpty } != false
    }
    /// Its choices can be changed: its owner is connected, though its live
    /// view may still be on its way.
    var canChangeChoices: Bool { (owner ?? ownerConnection())?.isConnected == true }
    /// Choices sent to the owner that it has not answered yet.
    private var requested = SessionSettingsChange()
    /// The last change sent; each waits for the one before, and a send waits for all.
    @ObservationIgnored private var settingsChanges: Task<Void, Never>?
    /// Changes sent so far, and the latest one of each setting, which alone clears it.
    @ObservationIgnored private var changesSent = 0
    /// Changes the owner has answered, in order, and why it refused those it refused.
    @ObservationIgnored private var changesAnswered = 0
    @ObservationIgnored private var refusals: [Int: any Error] = [:]
    @ObservationIgnored private var latestChange = (model: 0, thinking: 0, permission: 0, speed: 0)
    private(set) var goal: WorkspaceGoal?
    private(set) var error: String?
    /// Its first view has arrived, or could not, so a chat switched to it shows it whole.
    private(set) var hasLoaded = false

    @ObservationIgnored private var isFollowing = false { didSet { updateStandsLive() } }
    /// Its live view is on its way back to a chat already shown, or no view
    /// follows it and it rests as it was shown: until the live view comes,
    /// or cannot, what was kept stands for it.
    @ObservationIgnored private var isResuming = false { didSet { updateStandsLive() } }
    /// Following its live view or standing for it, which the views read: set
    /// only when it changes, so a chat left and shown again draws nothing again.
    private var standsLive = false

    private func updateStandsLive() {
        let live = isFollowing || isResuming
        if live != standsLive { standsLive = live }
    }
    private var run: RunState = .idle
    /// The finished items held: one unbroken stretch of the session, each
    /// finished turn's work a block until it is opened (`SessionPage`).
    @ObservationIgnored private var held = SessionPage()
    @ObservationIgnored private var inProgress: [LiveItem] = []
    /// When this view first saw each turn the runtime started by itself,
    /// while its first item was in progress.
    @ObservationIgnored private var runStarts: [String: Date] = [:]
    /// The session's runtime: from the owner's snapshot and its live
    /// configuration, else the workspace's record of the chat while only
    /// saved items show.
    private var runtime: RuntimeKind?
    /// The harness the newest items ran with, as the last projection walked
    /// to it, which a call in progress is drawn by.
    @ObservationIgnored private var newestHarness: RuntimeKind?
    /// The harness the chat runs on now: as its live view says while it
    /// follows one, else as the workspace's record of it says, which a
    /// switch made elsewhere reaches by sync.
    var currentRuntime: RuntimeKind? {
        let recorded = workspace?.conversation(id: sessionID)?.runtime
        return isFollowing ? runtime ?? recorded : recorded ?? runtime
    }
    /// Another harness picked in the model menu, which the next message
    /// switches the chat to (`HarnessPick`).
    var harnessPick: HarnessPick?
    /// Where the drawn part of each streaming reply or thinking trace ends, in UTF-8 bytes.
    @ObservationIgnored private var readyEnds: [String: Int] = [:]
    /// Each text item in progress: the reply that shows it, and that reply's text before it.
    @ObservationIgnored private var liveReplies: [String: (messageID: String, before: String)] = [:]
    @ObservationIgnored private var prompts: [Prompt] = []
    /// This Mac's server, which answers `SessionItems` from its synced library.
    @ObservationIgnored private weak var server: ServerConnection?
    /// The owning machine's server, which runs the session and streams it.
    private var owner: ServerConnection?
    /// The owner a `notOwner` refusal named, when the library said otherwise.
    @ObservationIgnored private var namedOwnerID: String?
    /// The machine that owns the session, once known: from the workspace's
    /// record of it, which a chat started here has from its owner's reply,
    /// or from the owner's snapshot. It changes only when the chat moves
    /// (`moved(to:)`, or a `notOwner` refusal from the old owner).
    @ObservationIgnored private var ownerID: String?
    @ObservationIgnored private weak var workspace: WorkspaceStore?
    /// The synced settings, for what its runtime last reported on any machine.
    @ObservationIgnored private weak var settingsStore: SettingsStore?

    init(sessionID: String) {
        self.sessionID = sessionID
    }

    func attach(_ server: ServerConnection?, workspace: WorkspaceStore, settings: SettingsStore?) {
        self.server = server
        self.workspace = workspace
        settingsStore = settings
    }

    /// It holds a message of the person's, or history before what shows:
    /// a chat that has begun, whose folder stays.
    var hasUserMessage: Bool { hasOlderMessages || messages.contains { $0.role == .user } }

    func setError(_ error: String?) {
        self.error = error
    }

    // MARK: Commands

    /// Follows the owner's live view until the task is cancelled, over the
    /// UI's own connection to the owning machine's server. While that
    /// connection is down the saved items from this Mac's server show and
    /// sending is disabled; when it returns the live view resumes on its own.
    func follow() async {
        // What synced while it was not followed shows if the owner can't be reached.
        hasReadSaved = false
        if !hasLoaded {
            // A slow owner, or one that never answers, must not keep the chat from showing.
            Task { [weak self] in await self?.showSavedUnlessLive() }
        } else {
            resume()
        }
        // A value set again unchanged would draw again every view that reads it.
        while !Task.isCancelled {
            guard let owner = ownerConnection() else {
                if self.owner != nil { self.owner = nil }
                await showSaved()
                await readDeviceStatus()
                try? await Task.sleep(for: run == .running ? .seconds(2) : .milliseconds(500))
                continue
            }
            if self.owner !== owner { self.owner = owner }
            // Asked for at once, not on a later turn of the run loop (`SessionsStore.follow`).
            let live = Task.immediate { [weak self, sessionID] in
                await owner.follow(
                    SubscribeSession(sessionID: sessionID),
                    reply: { [weak self] snapshot in self?.apply(snapshot) },
                    event: { [weak self] event in self?.apply(event) },
                    failure: { [weak self] failure in
                        guard let self else { return }
                        isFollowing = false
                        isResuming = false
                        // Its saved items show, not an empty chat.
                        if !hasLoaded { Task { await self.showSaved() } }
                        if failure.code == .notOwner, let machineID = failure.machineID {
                            namedOwnerID = machineID
                        } else {
                            error = failure.message
                        }
                    })
            }
            // Until the owner's connection is replaced; saved items while it is down.
            while !Task.isCancelled, ownerConnection() === owner {
                if !owner.isConnected { await showSaved() }
                try? await Task.sleep(for: .milliseconds(500))
            }
            live.cancel()
        }
        // No view follows it now: it rests as it was shown, standing for its
        // live view if that view was live or on its way, until one follows it again.
        isResuming = isFollowing || isResuming
        isFollowing = false
    }

    /// Shows a chat kept from before as it was, while its live view comes
    /// back. A turn the lists no longer show running has ended meanwhile:
    /// what was in progress is let go, and the live view brings what it saved.
    private func resume() {
        isResuming = true
        guard run == .running, let shown = workspace?.conversation(id: sessionID), shown.activity != .working else { return }
        run = .idle
        inProgress = []
        prompts = []
        project()
    }

    /// Reads the newest saved page from this Mac's library, before the chat
    /// is followed, so it shows the moment it is opened (`SessionsStore.prefetch`).
    func prefetch() async {
        // Nothing saved here yet (an owner this Mac has not synced with) is
        // not what the chat holds: it waits for the owner's live view.
        guard !hasLoaded, let server, let saved = try? await server.call(SessionTranscript(sessionID: sessionID)),
              !saved.isEmpty, !hasLoaded else { return }
        held = held.joined(withNewer: saved)
        project()
        hasLoaded = true
    }

    /// The owner's connection: the machine the session is known to run on, or
    /// the one a refusal named.
    private func ownerConnection() -> ServerConnection? {
        if ownerID == nil { ownerID = workspace?.conversation(id: sessionID)?.machineID }
        return workspace?.ownerConnection(ofSession: sessionID, ownerID: namedOwnerID ?? ownerID)
    }

    /// Leaves the live view for the saved items, once each time the owner
    /// is lost, and once when it can't be reached as the chat is followed.
    private func showSaved() async {
        guard isFollowing || !hasReadSaved else { return }
        isFollowing = false
        hasReadSaved = true
        inProgress = []
        prompts = []
        run = .idle
        await refresh()
    }
    @ObservationIgnored private var hasReadSaved = false

    /// Shows the saved items unless the owner's snapshot comes first: at once
    /// for a chat the lists show idle, whose live view would add nothing to
    /// them but its settings, and after a moment for one running, whose
    /// snapshot brings what is in progress. When this Mac has saved nothing
    /// of a chat the lists show with messages, its owner has them: they show
    /// once its snapshot comes, or after a second, not an empty chat at once.
    private func showSavedUnlessLive() async {
        let began = ContinuousClock.now
        let shown = workspace?.conversation(id: sessionID)
        let saved = try? await server?.call(SessionTranscript(sessionID: sessionID))
        let wait: Duration = if saved?.isEmpty != false && shown?.hasMessages != false {
            .seconds(1)
        } else if shown?.activity == .working {
            .milliseconds(150)
        } else {
            .zero
        }
        try? await Task.sleep(until: began + wait)
        guard !hasLoaded else { return }
        if !isFollowing, let saved {
            held = held.joined(withNewer: saved)
            project()
        }
        hasLoaded = true
    }

    /// Reads the newest finished items again. Nothing saved here of a chat
    /// the lists show with messages leaves it loading: its owner's snapshot,
    /// or `showSavedUnlessLive` within a second, shows it instead.
    func refresh() async {
        statusDevice = nil
        guard let server else { return }
        do {
            let saved = try await server.call(SessionTranscript(sessionID: sessionID))
            // The owner's live snapshot, if it arrived meanwhile, is newer than the library's copy.
            guard !isFollowing else { return }
            held = held.joined(withNewer: saved)
            project()
            guard !held.isEmpty || workspace?.conversation(id: sessionID)?.hasMessages == false else { return }
        } catch {
            self.error = error.localizedDescription
        }
        if !hasLoaded { hasLoaded = true }
    }

    /// Pages in older messages from the owner's server while it can be
    /// reached, else from this Mac's, whose library has what has synced.
    /// Returns whether there may be more to page in: some arrived, or the
    /// items were replaced meanwhile.
    @discardableResult
    func loadOlderMessages() async -> Bool {
        // Two panels showing this session and a Library jump can all
        // reach the same boundary. Give each the result of that read.
        if let olderRead { return await olderRead.value }
        guard hasOlderMessages else { return false }
        let task = Task { @MainActor in
            defer { olderRead = nil }
            return await readOlderMessages()
        }
        olderRead = task
        return await task.value
    }

    private func readOlderMessages() async -> Bool {
        let fromOwner = isOwnerReachable
        let oldest = held.start
        guard let source = fromOwner ? owner : server, !held.isEmpty, oldest > 1 else { return false }
        do {
            let older = try await source.call(SessionTranscript(sessionID: sessionID, beforeSequence: oldest))
            // A snapshot that replaced the items meanwhile starts elsewhere: this
            // page would leave a gap above it, so it is dropped and the caller
            // pages on from where the items start now.
            guard held.start == oldest else { return true }
            let found = !older.items.isEmpty || !older.work.isEmpty
            if found {
                // An offline copy may end before the page we hold. A join
                // across that gap would keep the same cursor and read forever.
                guard older.start < oldest, older.end >= oldest - 1 else { return false }
                held = older.joined(withNewer: held)
            }
            // Only the owner has them all; this Mac's library may not have them yet.
            if !found && fromOwner { noOlderItems = true }
            project()
            return found
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
    /// A page back found nothing, though the sequence suggested more.
    @ObservationIgnored private var noOlderItems = false

    /// Sends a turn to the owner. Attachments go into the owner's content store
    /// first, since the turn refers to them by digest.
    func send(_ input: AgentMessageInput) async throws {
        // The choices made before it apply to it. One the owner refused
        // keeps it from going, so it never goes out on a choice not made.
        let waitedFor = (changesAnswered + 1)..<(changesSent + 1)
        await settingsChanges?.value
        let refused = refusals.filter { waitedFor.contains($0.key) }.min { $0.key < $1.key }?.value
        refusals = refusals.filter { $0.key >= waitedFor.upperBound }
        if let refused { throw refused }
        if let id = connectedDevice, let workspace, let server {
            harnessPick = nil
            error = nil
            defer { statusDevice = nil }
            if let goal = input.goal {
                applyGoal(try await workspace.command(SetGoal(sessionID: sessionID, goal: goal), on: id).goal)
                return
            }
            let files = try await workspace.attachments(input.attachments, on: server)
            _ = try await workspace.command(SendTurn(sessionID: sessionID, text: input.text, attachments: files,
                                                      context: input.visibleWorkspace?.promptContext,
                                                      fromMachine: server.remote?.machine.id), on: id)
            error = nil
            return
        }
        guard let owner, isOwnerReachable else { throw ClientError.notConnected }
        // `/goal OBJECTIVE` sets the session's goal, which the owner works toward on every runtime.
        if let goal = input.goal {
            error = nil
            applyGoal(try await owner.call(SetGoal(sessionID: sessionID, goal: goal)).goal)
            return
        }
        guard let workspace else { throw ClientError.notConnected }
        let attachments = try await workspace.attachments(input.attachments, on: owner)
        error = nil
        // Only what the person picked goes with a switch: the owner fills in
        // the rest from what the chat last ran with on that harness.
        let pick = harnessPick
        // This Mac, so the turn's browser calls use its window.
        _ = try await owner.call(SendTurn(sessionID: sessionID, text: input.text, attachments: attachments,
                                            context: input.visibleWorkspace?.promptContext,
                                            fromMachine: server?.remote?.machine.id,
                                            runtime: pick?.runtime, model: pick?.chosen.model,
                                            thinking: pick?.chosen.thinking, permission: pick?.chosen.permission))
        if harnessPick?.question == pick?.question { harnessPick = nil }
    }

    /// Asks the owner what the harness picked would run with, with what was
    /// picked for it (`SwitchChoices`), for the composer to show; again
    /// after a second while it cannot answer, until the pick changes.
    func readPickedChoices() async {
        while !Task.isCancelled, let pick = harnessPick {
            if let owner, isOwnerReachable {
                let request = SwitchChoices(sessionID: sessionID, runtime: pick.runtime, model: pick.chosen.model,
                                            thinking: pick.chosen.thinking, permission: pick.chosen.permission)
                if let choices = try? await owner.call(request) {
                    if harnessPick?.question == pick.question {
                        harnessPick?.answer = HarnessPick.Answer(chosen: pick.chosen, choices: choices)
                    }
                    return
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func chatCommand<R: Request>(_ request: R) async {
        if let id = connectedDevice, let workspace {
            do {
                _ = try await workspace.command(request, on: id)
                statusDevice = nil
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        } else {
            await command { _ = try await $0.call(request) }
        }
    }

    func stop() async {
        await chatCommand(InterruptTurn(sessionID: sessionID))
    }

    /// Continues the chat after the runtime lost its native session: the
    /// same chat goes on in a new one, which the owner points to this chat's
    /// saved conversation.
    func continueSession() async {
        await chatCommand(ContinueSession(sessionID: sessionID))
    }

    private func canSubmit(_ card: SecretCard) -> Bool {
        guard let owner else { return false }
        if case .unix = owner.endpoint { return true }
        return !card.localOnly
    }

    func submitSecret(_ id: String, values: [String: String]) async -> Bool {
        guard let card = prompts.first(where: { $0.id == id })?.secret, canSubmit(card) else { return false }
        return await command { owner in
            _ = try await owner.call(SubmitSecret(sessionID: self.sessionID, promptID: id, values: values))
        } == nil
    }

    func answer(_ interactionID: String, with response: SessionInteractionResponse) async {
        guard let prompt = prompts.first(where: { $0.id == interactionID }) else { return }
        let answer: PromptAnswer
        switch response {
        case .option(let id): answer = .option(id)
        case .answers(let answers):
            switch answers.values.first {
            case .options(let ids) where prompt.fields.first?.kind == .choices:
                answer = .values([prompt.fields.first?.id ?? Self.freeTextField: .array(ids.map(JSONValue.string))])
            case .options(let ids): answer = ids.first.map(PromptAnswer.option) ?? .declined
            case .text(let text): answer = .text(text)
            case nil: answer = .declined
            }
        case .formValues(let values):
            if prompt.fields.isEmpty, case .string(let text)? = values[Self.freeTextField] {
                answer = .text(text)
            } else {
                answer = .values(values.mapValues(Self.json))
            }
        case .cancelled: answer = .declined
        }
        await command { _ = try await $0.call(AnswerPrompt(sessionID: self.sessionID, promptID: interactionID, answer: answer)) }
    }

    /// A child task as the transcript's subagent row shows it.
    private static func child(_ call: ToolCall, id: String, live: Bool) -> AgentRunSubagent {
        let task = (try? JSONDecoder().decode([String: JSONValue].self, from: Data(call.input.utf8)))
            .flatMap { input -> String? in
                if case .string(let text)? = input["prompt"] ?? input["description"] { text } else { nil }
            }
        return AgentRunSubagent(
            id: id, name: call.title, task: task, modelID: nil, provider: nil, connectionID: nil, connectionLabel: nil,
            accessKind: nil, thinking: nil, state: live ? "running" : call.failed ? "failed" : "completed",
            executionStatus: nil, result: call.output, detail: nil, activity: nil, history: nil)
    }

    /// The one field of a question answered in free text.
    private static let freeTextField = "answer"

    private static func json(_ value: SessionFormValue) -> JSONValue {
        switch value {
        case .string(let text): .string(text)
        case .strings(let values): .array(values.map(JSONValue.string))
        case .number(let number): number.rounded() == number && abs(number) < 1e15 ? .integer(Int64(number)) : .double(number)
        case .boolean(let flag): .bool(flag)
        }
    }

    private static func formValue(_ value: JSONValue?) -> SessionFormValue? {
        switch value {
        case .string(let text): .string(text)
        case .array(let values): .strings(values.compactMap { if case .string(let text) = $0 { text } else { nil } })
        case .integer(let number): .number(Double(number))
        case .double(let number): .number(number)
        case .bool(let flag): .boolean(flag)
        default: nil
        }
    }

    /// A prompt in the one card shape the chat shows.
    private func interaction(_ prompt: Prompt) -> SessionInteraction {
        let choices = { (options: [PromptOption]) in options.map { SessionChoice(id: $0.id, label: $0.name, detail: $0.detail, allowsOnce: $0.allowsOnce) } }
        if let card = prompt.secret {
            return SessionInteraction(id: prompt.id, sessionID: sessionID, request: .secret(card, canSubmit: canSubmit(card)))
        }
        let request: SessionInteraction.Request
        switch prompt.kind {
        case .approval:
            request = .approval(title: prompt.text, options: choices(prompt.options))
        case .question where !prompt.options.isEmpty:
            request = .questions(title: nil, questions: [SessionQuestion(id: prompt.fields.first?.id ?? Self.freeTextField,
                                                                         prompt: prompt.text, options: choices(prompt.options),
                                                                         allowsMultiple: false,
                                                                         acceptsOwnAnswer: prompt.fields.first?.ownAnswer ?? false)])
        case .question, .form:
            let fields = prompt.fields.isEmpty
                ? [PromptField(id: Self.freeTextField, title: "Answer", multiline: true)] : prompt.fields
            request = .form(message: prompt.text, fields: fields.map { field in
                let kind: SessionFormField.Kind = switch field.kind {
                case .text: .text
                case .choice: .singleChoice
                case .choices: .multipleChoice
                case .number: .number
                case .integer: .integer
                case .boolean: .boolean
                }
                let counted = field.kind == .text || field.kind == .choices
                return SessionFormField(
                    id: field.id, title: field.title, detail: field.detail, kind: kind, required: field.required,
                    options: choices(field.options), acceptsOwnAnswer: field.ownAnswer,
                    initialValue: Self.formValue(field.initial), placeholder: field.placeholder,
                    multiline: field.multiline, minimum: counted ? nil : field.minimum, maximum: counted ? nil : field.maximum,
                    minimumLength: counted ? field.minimum.map { Int($0) } : nil,
                    maximumLength: counted ? field.maximum.map { Int($0) } : nil)
            })
        }
        return SessionInteraction(id: prompt.id, sessionID: sessionID, request: request)
    }

    /// Shows the choice at once and sends it to the owner after any sent
    /// before it. When the owner refuses it, what is in effect shows again.
    func updateSettings(_ change: SessionSettingsChange) async {
        changesSent += 1
        let number = changesSent
        if change.model != nil { requested.model = change.model; latestChange.model = number }
        if change.thinking != nil { requested.thinking = change.thinking; latestChange.thinking = number }
        if change.permission != nil { requested.permission = change.permission; latestChange.permission = number }
        if change.speed != nil { requested.speed = change.speed; latestChange.speed = number }
        let previous = settingsChanges
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let refusal = await command { server in
                let configuration = try await server.call(ConfigureSession(
                    sessionID: self.sessionID, model: change.model, thinking: change.thinking, permission: change.permission,
                    speed: change.speed))
                self.apply(configuration)
            }
            changesAnswered = number
            if let refusal { refusals[number] = refusal }
            // A later choice of the same setting still waits for its answer.
            if latestChange.model == number { requested.model = nil }
            if latestChange.thinking == number { requested.thinking = nil }
            if latestChange.permission == number { requested.permission = nil }
            if latestChange.speed == number { requested.speed = nil }
        }
        settingsChanges = task
        await task.value
    }

    func updateGoal(_ mutation: WorkspaceGoalMutation) async throws {
        if let id = connectedDevice, let workspace {
            applyGoal(try await workspace.command(SetGoal(sessionID: sessionID, goal: nil), on: id).goal)
            statusDevice = nil
            return
        }
        guard let owner, isOwnerReachable else { throw ClientError.notConnected }
        switch mutation {
        case .clear: applyGoal(try await owner.call(SetGoal(sessionID: sessionID, goal: nil)).goal)
        }
    }

    private func applyGoal(_ objective: String?) {
        let value = objective.map { WorkspaceGoal(id: sessionID, objective: $0) }
        if value != goal { goal = value }
    }

    /// The chat moved to `machineID`: its live view follows that machine's server from now on.
    func syncedOwner(_ machineID: String) {
        if let ownerID, ownerID != machineID { moved(to: machineID) }
    }

    func moved(to machineID: String) {
        statusDevice = nil
        harnessPick = nil
        namedOwnerID = nil
        ownerID = machineID
    }

    /// One activity's complete record, when the transcript's copy omits its
    /// details. A run whose tool calls came abridged has them all fetched
    /// whole first and shown in their place (`completeCalls`).
    func activityDetails(runID: String, activityID: String) async throws -> AgentRunActivity? {
        try await completeCalls(ofRun: runID)
        return runActivities.first { $0.runID == runID && $0.activity.id == activityID }?.activity
    }

    /// Fetches a run's work whole, from the owner's server while it can be
    /// reached, else from this Mac's, whose library has what has synced: the
    /// range of each block the page left out of it (`SessionWorkBlock`), and
    /// its abridged tool calls by id, each in place of what stood for it.
    /// One fetch per run at a time, which every caller waits for; it
    /// finishes even when the view that asked for it goes.
    private func completeCalls(ofRun runID: String) async throws {
        // What this has asked for, so what stays missing is not asked for again and again.
        var asked: Set<String> = []
        var askedRanges: Set<ClosedRange<Int>> = []
        while true {
            // A fetch for the run is out: wait for it, then look again, since
            // more of the run's calls may have come abridged meanwhile.
            if let fetching = completing[runID]?.task {
                try await fetching.value
                continue
            }
            let abridged = abridgedCalls[runID] ?? []
            let blocks = workBlocks[runID] ?? []
            guard !abridged.isEmpty || !blocks.isEmpty else { return }
            let ids = abridged.filter { !asked.contains($0) }
            let ranges = held.ranges(opening: blocks).filter { !askedRanges.contains($0) }
            guard !ids.isEmpty || !ranges.isEmpty else { throw ProtocolError(.notFound, Self.callsMissing) }
            asked.formUnion(ids)
            askedRanges.formUnion(ranges)
            let token = UUID()
            let fetching = Task { [weak self] in
                // Cleared before anyone waiting on it goes on.
                defer { if self?.completing[runID]?.token == token { self?.completing[runID] = nil } }
                for range in ranges { try await self?.fetchRange(range) }
                try await self?.fetchWholeCalls(ids)
            }
            completing[runID] = (token, fetching)
            try await fetching.value
        }
    }
    /// The fetch of each run's whole calls, while it is out.
    @ObservationIgnored private var completing: [String: (token: UUID, task: Task<Void, any Error>)] = [:]
    private static let callsMissing = "This work's details could not be loaded."

    /// Fetches these calls whole and puts them in place: from the owner's
    /// server while it can be reached, then from this Mac's. A source whose
    /// reply brings none of those still wanted, whole, gives way to the next,
    /// so a round that makes no progress never repeats.
    private func fetchWholeCalls(_ ids: [String]) async throws {
        var sources: [ServerConnection] = []
        if isOwnerReachable, let owner { sources.append(owner) }
        if let server, !sources.contains(where: { $0 === server }) { sources.append(server) }
        var wanted = ids
        var failure: (any Error)?
        for source in sources where !wanted.isEmpty {
            do {
                // A reply stops at its size; the rest is asked for again.
                while !wanted.isEmpty {
                    let asked = Set(wanted)
                    let whole = try await source.call(SessionItems(sessionID: sessionID, ids: wanted)).filter { item in
                        guard asked.contains(item.id) else { return false }
                        if case .toolCall(let call) = item.content { return call.abridged != true }
                        return true
                    }
                    guard !whole.isEmpty else { break }
                    replaceCalls(whole)
                    let fetched = Set(whole.map(\.id))
                    wanted.removeAll { fetched.contains($0) }
                }
            } catch {
                failure = error
            }
        }
        guard wanted.isEmpty else { throw failure ?? ProtocolError(.notFound, Self.callsMissing) }
    }
    /// Each run's tool calls that came abridged, by item, as last drawn.
    @ObservationIgnored private var abridgedCalls: [String: [String]] = [:]
    /// Each run's blocks of work left out of the page, as last drawn.
    @ObservationIgnored private var workBlocks: [String: [SessionWorkBlock]] = [:]

    /// Fetches a range of the session's items whole and puts them in place
    /// of the blocks within it: from the owner's server while it can be
    /// reached, then from this Mac's. A reply stops at its size, so the
    /// range is asked for from where the last one ended until it is all here.
    private func fetchRange(_ range: ClosedRange<Int>) async throws {
        var sources: [ServerConnection] = []
        if isOwnerReachable, let owner { sources.append(owner) }
        if let server, !sources.contains(where: { $0 === server }) { sources.append(server) }
        var failure: (any Error)?
        for source in sources {
            do {
                var fetched: [SessionItem] = []
                var after = range.lowerBound - 1
                while after < range.upperBound {
                    let page = try await source.call(SessionItems(sessionID: sessionID, afterSequence: after,
                                                                  limit: range.upperBound - after))
                    guard let last = page.last else { break }
                    fetched += page.filter { range.contains($0.sequence) }
                    after = last.sequence
                }
                // This Mac's library may not have the range yet; the next source may.
                guard after >= range.upperBound else { continue }
                // Items replaced meanwhile by a page that does not reach the range keep it out.
                if held.covers(range) {
                    held = held.filling(range, with: fetched)
                    project()
                }
                return
            } catch {
                failure = error
            }
        }
        throw failure ?? ProtocolError(.notFound, Self.callsMissing)
    }

    /// Puts whole calls in place of their abridged copies and draws them.
    private func replaceCalls(_ whole: [SessionItem]) {
        let byID = Dictionary(whole.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var changed = false
        for index in held.items.indices {
            if let item = byID[held.items[index].id], item != held.items[index] {
                held.items[index] = item
                changed = true
            }
        }
        if changed { project() }
    }

    /// Runs `body` on the owner's connection.
    /// Runs `body` on the owner's connection. Returns why it failed, if it did.
    @discardableResult
    private func command(_ body: (ServerConnection) async throws -> Void) async -> (any Error)? {
        // Its owner's connection serves a command before its live view has come.
        guard let owner = owner ?? ownerConnection(), owner.isConnected else {
            error = ClientError.notConnected.localizedDescription
            return ClientError.notConnected
        }
        do {
            try await body(owner)
            error = nil
            return nil
        } catch {
            self.error = error.localizedDescription
            return error
        }
    }

    // MARK: The live view

    private func apply(_ snapshot: SessionSnapshot) {
        // Each set only when it changes: a chat kept from before comes back as it was.
        isFollowing = true
        isResuming = false
        if error != nil { error = nil }
        // Older pages the reader brought in stay above the snapshot's newest items.
        held = held.joined(withNewer: snapshot.page)
        inProgress = snapshot.inProgress
        readyEnds = [:]
        prompts = snapshot.prompts
        apply(runtime: snapshot.session.runtime)
        if namedOwnerID == nil { ownerID = snapshot.session.machineID }
        if run != snapshot.run { run = snapshot.run }
        applyGoal(snapshot.session.goal)
        apply(snapshot.configuration)
        project()
        if !hasLoaded { hasLoaded = true }
    }

    private func apply(_ event: SessionEvent) {
        if updateInPlace(event) { return }
        switch event {
        case .itemStarted(let item):
            inProgress.removeAll { $0.id == item.id }
            inProgress.append(item)
        case .text(let itemID, let delta):
            if let index = inProgress.firstIndex(where: { $0.id == itemID }),
               case .assistantMessage(let text, _) = inProgress[index].content {
                inProgress[index].content = .assistantMessage(text: text + delta)
            }
        case .toolActivity(let itemID, var call):
            if let index = inProgress.firstIndex(where: { $0.id == itemID }) {
                if call.output?.isEmpty ?? true, case .toolCall(let previous) = inProgress[index].content { call.output = previous.output }
                inProgress[index].content = .toolCall(call)
            }
        case .toolOutput(let itemID, let delta):
            if let index = inProgress.firstIndex(where: { $0.id == itemID }), case .toolCall(var call) = inProgress[index].content {
                call.output = (call.output ?? "") + delta
                inProgress[index].content = .toolCall(call)
            }
        case .itemDropped(let itemID):
            inProgress.removeAll { $0.id == itemID }
            readyEnds[itemID] = nil
        case .itemFinished(let item):
            inProgress.removeAll { $0.id == item.id }
            readyEnds[item.id] = nil
            if !held.items.contains(where: { $0.id == item.id }) {
                held.items.append(item)
                if held.isEmpty { held.start = item.sequence }
                held.end = max(held.end, item.sequence)
            }
            if case .notice(let notice) = item.content, notice.kind == .goalMet { applyGoal(nil) }
        case .runState(let state):
            run = state
        case .awaiting(let prompt):
            prompts.removeAll { $0.id == prompt.id }
            prompts.append(prompt)
        case .answered(let promptID):
            prompts.removeAll { $0.id == promptID }
        case .configuration(let configuration):
            apply(configuration)
            applyGoal(configuration.goal)
        }
        project()
    }

    /// Streamed text and tool output change only the item in progress, so
    /// they update its message or activity where it is drawn, without
    /// rebuilding the transcript. Returns false when it is not drawn yet.
    /// A streaming reply is drawn a stable chunk at a time, so a delta that
    /// completes no chunk changes nothing the transcript reads, and streamed
    /// thinking and tool output are bounded the same way.
    private func updateInPlace(_ event: SessionEvent) -> Bool {
        switch event {
        case .text(let itemID, let delta):
            guard let index = inProgress.firstIndex(where: { $0.id == itemID }),
                  case .assistantMessage(let earlier, _) = inProgress[index].content,
                  let reply = liveReplies[itemID],
                  let shown = messages.lastIndex(where: { $0.id == reply.messageID }) else { return false }
            let text = earlier + delta
            inProgress[index].content = .assistantMessage(text: text)
            if readyGrew(itemID, in: text) { messages[shown].content = reply.before + text }
            return true
        case .toolOutput(let itemID, let delta):
            guard let index = inProgress.firstIndex(where: { $0.id == itemID }),
                  case .toolCall(var call) = inProgress[index].content,
                  let shown = runActivities.lastIndex(where: { $0.id == itemID }) else { return false }
            call.output = (call.output ?? "") + delta
            inProgress[index].content = .toolCall(call)
            let record = runActivities[shown]
            // Thinking shows a ready chunk at a time and tool output a line at
            // a time; the first words show at once.
            let drawn = record.activity.kind == .thought ? record.activity.content : record.activity.rawOutputJSON
            let grew = call.kind == .thinking ? readyGrew(itemID, in: call.output ?? "") : delta.contains(where: \.isNewline)
            guard grew || drawn?.isEmpty != false else { return true }
            let updated = WorkspaceRunActivityRecord(
                id: record.id, runID: record.runID, conversationID: record.conversationID,
                activity: Self.activity(call, id: itemID, live: true, position: record.activity.position ?? 0,
                                        claudeCode: newestHarness == .claudeCode),
                createdAt: record.createdAt, sequence: record.sequence)
            runActivities[shown] = updated
            // The same record in its run's group, as grouping again would place it.
            if let grouped = activitiesByRunID[record.runID]?.lastIndex(where: { $0.id == itemID }) {
                activitiesByRunID[record.runID]?[grouped] = updated
            }
            return true
        default:
            return false
        }
    }

    /// Whether the ready part of `text` now ends past where it was drawn, as
    /// `AssistantStreamingText` decides; the scan resumes at the last end.
    private func readyGrew(_ itemID: String, in text: String) -> Bool {
        let drawn = min(readyEnds[itemID] ?? 0, text.utf8.count)
        let origin = text.utf8.index(text.startIndex, offsetBy: drawn)
        let end = AssistantStreamingText.readyEnd(of: text, from: origin).map { text.utf8.distance(from: text.startIndex, to: $0) } ?? 0
        readyEnds[itemID] = end
        return end > drawn
    }

    private static func activity(_ call: ToolCall, id: String, live: Bool, position: Int, claudeCode: Bool) -> AgentRunActivity {
        let script = call.kind == .code
        let calls = script ? codeCalls(call.calls ?? [], live: live) : nil
        let questions = call.kind == .question
            ? (call.questions ?? []).enumerated().map { AgentRunQuestion(id: $0, title: $1.title, text: $1.text, answer: $1.answer) }
            : nil
        // In Claude Code's sessions, a call its adapter reports as thinking
        // but that gives a subagent a task (its Task tool) is a delegation,
        // not a thought: a call of ACP's kind `think` from its first report,
        // whose input streams in as `{}`, then `{description}`, then the
        // rest, the prompt last; and any call with a prompt and a
        // description. Another runtime's tool of that name is its own, so
        // only a Claude Code call's input is read.
        // A context compaction is neither: ACP's own report of one, or, saved
        // before Woven took those, the adapter's stand-in call of kind `think`
        // titled "Compact conversation", with no input.
        let compaction = call.kind == .compaction
            || claudeCode && call.name == "think" && call.title == "Compact conversation" && call.input.isEmpty
        let delegation = claudeCode && !compaction && {
            let input = (try? JSONSerialization.jsonObject(with: Data(call.input.utf8))) as? [String: Any]
            return call.name == "think" && (input?.isEmpty ?? call.input.isEmpty || input?["description"] is String)
                || input?["prompt"] is String && input?["description"] is String
        }()
        let thought = call.kind == .thinking && !delegation && !compaction
        return AgentRunActivity(
            id: id, kind: thought ? .thought : call.kind == .plan ? .plan : .tool,
            title: script ? (live ? "Running code" : call.failed ? "Code failed" : "Ran code")
                : questions.map { questionTitle($0, live: live, failed: call.failed) } ?? call.title ?? call.name,
            // The tools it called, each once; or what the questions were about.
            detail: questions.flatMap { questions in
                let names = questions.map { $0.title?.nonempty ?? $0.text }.filter { !$0.isEmpty }
                return names.isEmpty ? nil : names.joined(separator: ", ")
            } ?? calls.flatMap { calls in
                let names = calls.filter { $0.status != nil }.map(\.name).reduce(into: [String]()) { names, name in
                    if !names.contains(name) { names.append(name) }
                }
                return names.isEmpty ? nil : names.joined(separator: ", ")
            },
            status: live ? "running" : call.failed ? "failed" : "completed",
            toolName: compaction ? AgentRunActivity.compactionToolName : call.name,
            content: thought ? call.output : nil, position: position,
            planEntries: (call.plan ?? []).map { AgentRunPlanEntry(content: $0.text, status: $0.status.rawValue) },
            rawInputJSON: call.input, rawOutputJSON: call.output,
            subagents: call.kind == .task ? [child(call, id: id, live: live)] : nil,
            // An abridged call's words wait for it whole (`completeCalls`).
            detailsAvailable: call.abridged == true ? true : nil,
            codeCalls: calls, questions: questions, delegates: delegation ? true : nil)
    }

    /// "Asking 2 questions" while they wait, then "Asked 2 questions"; or,
    /// when none was answered (dismissed, or the turn ended on them), "not
    /// answered". Before the questions arrive it is "a question".
    private static func questionTitle(_ questions: [AgentRunQuestion], live: Bool, failed: Bool) -> String {
        let several = questions.count > 1
        if failed { return several ? "Questions failed" : "Question failed" }
        if !live, !questions.isEmpty, questions.allSatisfy({ $0.answer == nil }) { return several ? "Questions not answered" : "Question not answered" }
        return (live ? "Asking " : "Asked ") + (several ? "\(questions.count) questions" : "a question")
    }

    /// A script's tool calls as its card lists them. One without output that
    /// has not failed is running while the script runs, and done after. A
    /// visual reply it published is left out: the reply shows as its own
    /// item, while the script keeps its source, output and other calls.
    private static func codeCalls(_ calls: [ToolCall], live: Bool) -> [AgentRunCodeCall] {
        calls.enumerated().compactMap { index, call -> AgentRunCodeCall? in
            // The entry that says how many more calls there were has no name.
            guard !call.name.isEmpty else { return AgentRunCodeCall(id: index, name: call.title ?? "", status: nil) }
            let status: AgentRunCodeCall.Status = call.failed ? .failed : live && call.output == nil ? .running
                : call.kind == .visualReply ? .shownInChat : .completed
            if status == .shownInChat { return nil }
            return AgentRunCodeCall(id: index, name: readableToolName(call.name), status: status,
                                    error: call.failed ? call.output : nil)
        }
    }

    /// A tool's name without the Woven server's prefix, as a script calls
    /// it (`woven.render_html`, `mcp__woven__render_html`).
    private static func readableToolName(_ name: String) -> String {
        for prefix in ["mcp__woven__", "mcp.woven.", "woven.", "woven_", "woven/"] where name.lowercased().hasPrefix(prefix) {
            return String(name.dropFirst(prefix.count))
        }
        return name
    }

    private static let timestamps = ISO8601DateFormatter()
    /// Each finished item's time as its records carry it, formatted once.
    @ObservationIgnored private var savedTimes: [String: (date: Date, text: String)] = [:]

    /// An item's time as its records carry it. An item in progress is timed
    /// anew on each projection, so only a finished one's is kept.
    private func timestamp(id: String, date: Date, live: Bool) -> String {
        if !live, let kept = savedTimes[id], kept.date == date { return kept.text }
        let text = Self.timestamps.string(from: date)
        if !live { savedTimes[id] = (date, text) }
        return text
    }

    /// The one reply of a run.
    private static func replyID(_ runID: String) -> String { "reply-" + runID }

    /// A file on a message as the transcript shows it, fetched by digest when opened.
    private static func attachment(_ file: Attachment) -> SessionMessageAttachment {
        SessionMessageAttachment(id: file.digest, kind: file.mimeType.hasPrefix("image/") ? .image : .file,
                                 fileName: file.name, mimeType: file.mimeType, sizeBytes: file.size, contentHash: file.digest)
    }

    private func apply(_ configuration: SessionConfiguration) {
        // A runtime opening for the first time on its machine has no options
        // to show yet: they load, rather than read as none, beside the choices
        // already saved.
        let awaiting = configuration.awaitingOptions == true
        if awaiting != awaitingOptions { awaitingOptions = awaiting }
        let settings = SessionSettings(configuration)
        if settings != reported { reported = settings }
        if let runtime = configuration.runtime { apply(runtime: runtime) }
    }

    /// The chat runs on `runtime`: a pick of it is made.
    private func apply(runtime: RuntimeKind) {
        if runtime != self.runtime { self.runtime = runtime }
        if harnessPick?.runtime == runtime { harnessPick = nil }
    }

    /// Rebuilds what the transcript draws: each user message starts a run, and
    /// the assistant messages and tool calls after it belong to that run.
    /// A run has one reply, whose identity holds from before its first words
    /// to its end: its text items join in order, and each finished one is also
    /// commentary, which the work log shows in place once work follows it.
    /// So text, tools and more text add to what is drawn and never move it.
    private func project() {
        var messages: [WorkspaceMessageRecord] = []
        /// The last of `messages` with each ID, as every message is added through `append`.
        var messageIndex: [String: Int] = [:]
        func append(_ message: WorkspaceMessageRecord) {
            messageIndex[message.id] = messages.count
            messages.append(message)
        }
        var liveReplies: [String: (messageID: String, before: String)] = [:]
        var runs: [WorkspaceRunRecord] = []
        var activities: [WorkspaceRunActivityRecord] = []
        func start(_ content: ItemContent) -> ToolCallStart? { if case .toolCall(let call) = content { call.start } else { nil } }
        // The saved items and blocks in the order they were saved, which the
        // order keeps for those without a start; then those in progress.
        let entries = sessionItemOrder(
            (held.items.map {
                (start: start($0.content), sequence: $0.sequence,
                 value: (id: $0.id, date: $0.createdAt, shown: Shown.item($0.content), live: false, author: $0.author))
            } + held.work.map {
                (start: $0.start, sequence: $0.sequence,
                 value: (id: $0.id, date: $0.firstAt, shown: Shown.work($0), live: false, author: ItemAuthor?.none))
            }).sorted { $0.sequence < $1.sequence }.map {
                (start: $0.start, sequence: Int?.some($0.sequence), value: $0.value)
            } + inProgress.map {
                (start: start($0.content), sequence: Int?.none,
                 value: (id: $0.id, date: Date(), shown: Shown.item($0.content), live: true, author: ItemAuthor?.none))
            })
        var goneNotice: String?
        /// The runs holding an item in progress.
        var liveRuns: Set<Int> = []
        /// Each run's tool calls that came abridged, by item, and its blocks of work left out.
        var abridgedCalls: [String: [String]] = [:]
        var workBlocks: [String: [SessionWorkBlock]] = [:]
        /// The harness that ran each item, which its tool calls are read by:
        /// before the first switch shown, the harness that switch left, else
        /// the chat's; each switch then hands on to the harness it started.
        /// A switch that failed left the chat where it was.
        func switched(_ shown: Shown) -> Notice? {
            guard case .item(.notice(let notice)) = shown, notice.kind == .harnessSwitched,
                  notice.handoff?.failed != true else { return nil }
            return notice
        }
        var harness = entries.lazy.compactMap { switched($0.shown)?.from?.runtime }.first ?? currentRuntime

        /// A run ends when the last of its items finished, whatever order
        /// they show in; one with an item in progress is still running.
        func extend(_ run: Int, to date: Date, live: Bool) {
            if live { liveRuns.insert(run) } else { runs[run].completedAt = max(runs[run].completedAt ?? date, date) }
        }

        /// A turn that ended without a reply (it failed, or the person
        /// stopped it) still shows its work and how it ended, under an
        /// empty reply as a visual reply's turn does.
        func closeRun() {
            guard let last = runs.indices.last, runs[last].assistantMessageID == nil,
                  runs[last].status == .failed || runs[last].status == .cancelled
                    || activities.last?.runID == runs[last].id else { return }
            let id = Self.replyID(runs[last].id)
            append(WorkspaceMessageRecord(id: id, conversationID: sessionID, role: .assistant, content: "",
                                          status: .complete, createdAt: runs[last].completedAt ?? runs[last].startedAt ?? Date()))
            runs[last].assistantMessageID = id
        }

        /// A turn's end closed the last run: what follows it before another
        /// message is a turn the runtime started by itself.
        var ended = false
        func currentRun(at date: Date, id: String, live: Bool) -> Int {
            if ended || runs.isEmpty {
                // It is its own run, named and timed by its own first item:
                // from when this view first saw it, while that item was in
                // progress, so finishing it does not move the start.
                let runID = "run-\(id)"
                if live, runStarts[runID] == nil { runStarts[runID] = date }
                let start = runStarts[runID] ?? date
                closeRun()
                runs.append(WorkspaceRunRecord(id: runID, conversationID: sessionID, status: .completed,
                                               startedAt: start, completedAt: start))
            }
            ended = false
            return runs.count - 1
        }

        for (position, entry) in entries.enumerated() {
            let content: ItemContent
            switch entry.shown {
            case .item(let item):
                content = item
            case .work(let block):
                // A finished turn's work left out of the page: it times the
                // turn, and one row stands for it until the turn is opened,
                // which fetches it (`completeCalls`). Work that draws no row
                // (empty thoughts) stays an empty thought, which draws none.
                let run = currentRun(at: entry.date, id: entry.id, live: false)
                extend(run, to: block.lastAt, live: false)
                workBlocks[runs[run].id, default: []].append(block)
                activities.append(WorkspaceRunActivityRecord(
                    id: block.id, runID: runs[run].id, conversationID: sessionID,
                    activity: AgentRunActivity(id: block.id, kind: block.steps > 0 ? .tool : .thought, status: "completed",
                                               position: position, detailsAvailable: block.steps > 0 ? true : nil),
                    createdAt: timestamp(id: block.id, date: entry.date, live: false), sequence: Int64(position)))
                continue
            }
            switch content {
            case .userMessage(let text, let attachments, _):
                // A goal's turns and a timer's or wake-up's prompts are marked as such.
                let sender: WorkspaceSessionDeliveryKind? = switch entry.author?.source {
                case .goal: .goal
                case .timer, .wakeUp: .timer
                default: nil
                }
                closeRun()
                ended = false
                append(WorkspaceMessageRecord(
                    id: entry.id, conversationID: sessionID, role: .user, content: text, status: .complete, createdAt: entry.date,
                    attachments: attachments.map(Self.attachment), senderKind: sender, senderSessionID: sender == nil ? nil : sessionID))
                runs.append(WorkspaceRunRecord(id: "run-\(entry.id)", conversationID: sessionID, status: .completed,
                                               userMessageID: entry.id, startedAt: entry.date, completedAt: entry.date))
            case .assistantMessage(let text, let attachments):
                let run = currentRun(at: entry.date, id: entry.id, live: entry.live)
                let id = Self.replyID(runs[run].id)
                let shown: Int
                if let index = messageIndex[id] {
                    shown = index
                } else {
                    append(WorkspaceMessageRecord(id: id, conversationID: sessionID, role: .assistant, content: "",
                                                  status: .complete, createdAt: entry.date))
                    shown = messages.count - 1
                }
                if entry.live { liveReplies[entry.id] = (id, messages[shown].content) }
                messages[shown].content += text
                messages[shown].itemIDs.append(entry.id)
                // The files the agent handed back (`send_file`) show with the turn's reply.
                messages[shown].attachments += attachments.map(Self.attachment)
                messages[shown].status = entry.live ? .streaming : .complete
                if !entry.live {
                    activities.append(WorkspaceRunActivityRecord(
                        id: entry.id, runID: runs[run].id, conversationID: sessionID,
                        activity: AgentRunActivity(id: entry.id, kind: .assistant, content: text, assistantMessageID: id,
                                                   position: position),
                        createdAt: timestamp(id: entry.id, date: entry.date, live: entry.live), sequence: Int64(position)))
                }
                runs[run].assistantMessageID = id
                extend(run, to: entry.date, live: entry.live)
            case .toolCall(let call):
                let run = currentRun(at: entry.date, id: entry.id, live: entry.live)
                extend(run, to: entry.date, live: entry.live)
                // A published visual reply shows as its own item; only a call that failed shows as a call.
                if call.kind == .visualReply && !call.failed { continue }
                if call.abridged == true { abridgedCalls[runs[run].id, default: []].append(entry.id) }
                activities.append(WorkspaceRunActivityRecord(
                    id: entry.id, runID: runs[run].id, conversationID: sessionID,
                    activity: Self.activity(call, id: entry.id, live: entry.live, position: position, claudeCode: harness == .claudeCode),
                    createdAt: timestamp(id: entry.id, date: entry.date, live: entry.live), sequence: Int64(position)))
            case .visualReply(let reply):
                let run = currentRun(at: entry.date, id: entry.id, live: entry.live)
                extend(run, to: entry.date, live: entry.live)
                // A visual reply is a reply even before any words, so its run is drawn.
                if runs[run].assistantMessageID == nil {
                    let id = Self.replyID(runs[run].id)
                    append(WorkspaceMessageRecord(id: id, conversationID: sessionID, role: .assistant, content: "",
                                                  status: .complete, createdAt: entry.date))
                    runs[run].assistantMessageID = id
                }
                activities.append(WorkspaceRunActivityRecord(
                    id: entry.id, runID: runs[run].id, conversationID: sessionID,
                    activity: AgentRunActivity(
                        id: entry.id, kind: .activity, title: reply.title, status: "completed", position: position,
                        htmlRender: ConversationHTMLRenderReference(id: entry.id, title: reply.title, height: reply.height, width: reply.width,
                                                                    digest: reply.digest, opensWithTitle: reply.opensWithTitle)),
                    createdAt: timestamp(id: entry.id, date: entry.date, live: entry.live), sequence: Int64(position)))
            case .notice(let notice):
                if notice.kind == .nativeSessionGone { goneNotice = entry.id }
                if let to = switched(entry.shown)?.to?.runtime { harness = to }
                // When the turn ended, as its server saved it: it times the
                // turn in every view, and draws nothing.
                if notice.kind == .turnEnded {
                    if let last = runs.indices.last {
                        extend(last, to: entry.date, live: false)
                        runs[last].ran = notice.ran ?? runs[last].ran
                        // A stopped turn says so, unless it failed.
                        if notice.text == "stopped", runs[last].status != .failed { runs[last].status = .cancelled }
                    }
                    // Even as the first item loaded, what follows is its own run.
                    ended = true
                    continue
                }
                // A turn that failed or was stopped ended with that notice.
                if notice.kind == .failure || notice.kind == .interrupted, !runs.isEmpty {
                    extend(runs.count - 1, to: entry.date, live: false)
                }
                if notice.kind == .failure, !runs.isEmpty {
                    runs[runs.count - 1].status = .failed
                    runs[runs.count - 1].error = notice.text
                } else {
                    // A stopped turn's work shows before the notice that says it stopped.
                    if notice.kind == .interrupted { closeRun() }
                    // A report that wakes its parent between turns, or news of
                    // its pull requests, starts the turn, which is timed from
                    // it, as from a message.
                    if notice.kind == .subagentReport || notice.kind == .pullRequestUpdate, ended {
                        closeRun()
                        ended = false
                        runs.append(WorkspaceRunRecord(id: "run-\(entry.id)", conversationID: sessionID, status: .completed,
                                                       startedAt: entry.date, completedAt: entry.date))
                    }
                    append(WorkspaceMessageRecord(id: entry.id, conversationID: sessionID, role: .system,
                                                  content: notice.text, status: .complete, createdAt: entry.date,
                                                  notice: notice))
                }
            }
        }
        if run != .running { closeRun() }
        if run == .running, let last = runs.indices.last {
            // The newest run runs, and so does an earlier one whose item is
            // still in progress (a message sent while a tool works), until
            // that item finishes. Until it ends and says what it ran with,
            // it runs with what the owner last reported, and before the owner
            // has, with the chat's synced choices.
            let conversation = workspace?.conversation(id: sessionID)
            let ran = harness.map { harness in
                shownSettings?.stamp(harness)
                    ?? RuntimeStamp(runtime: harness, model: conversation?.model, thinking: conversation?.thinking)
            }
            for index in liveRuns.union([last]) {
                runs[index].status = .running
                runs[index].completedAt = nil
                runs[index].ran = runs[index].ran ?? ran
            }
            // Work before the first words of the reply shows under a reply that is still arriving.
            if runs[last].assistantMessageID == nil || messages.last?.role == .user {
                let id = Self.replyID(runs[last].id)
                append(WorkspaceMessageRecord(id: id, conversationID: sessionID, role: .assistant, content: "",
                                              status: .streaming, createdAt: Date()))
                runs[last].assistantMessageID = id
            }
        }
        self.liveReplies = liveReplies
        newestHarness = harness
        self.abridgedCalls = abridgedCalls
        self.workBlocks = workBlocks
        // Items let go of (a reconnect's newer items replacing what was shown) take their times with them.
        if savedTimes.count > held.items.count + held.work.count {
            let kept = Set(held.items.map(\.id) + held.work.map(\.id))
            savedTimes = savedTimes.filter { kept.contains($0.key) }
        }
        if goneNotice != goneNoticeID { goneNoticeID = goneNotice }
        let older = !noOlderItems && !held.isEmpty && held.start > 1
        if older != hasOlderMessages { hasOlderMessages = older }
        // Set only what changed: a live view that brings nothing new, such as
        // a kept chat's coming back, draws nothing again.
        if messages != self.messages { self.messages = messages }
        #if os(macOS)
        if let acceptedSend, !acceptedSend.shouldShow(in: self) { self.acceptedSend = nil }
        #endif
        if runs != self.runs {
            self.runs = runs
            runsByAssistantMessageID = runs.reduce(into: [:]) {
                if let assistantMessageID = $1.assistantMessageID { $0[assistantMessageID] = $1 }
            }
        }
        if activities != runActivities {
            runActivities = activities
            activitiesByRunID = Dictionary(grouping: activities, by: \.runID)
        }
        // The running turn's latest checklist, from its plan tool calls.
        let progress = run == .running ? runs.last.flatMap { ConversationTaskProgress.latest(in: activities, activeRunID: $0.id) } : nil
        if progress != taskProgress { taskProgress = progress }
        let asked = prompts.map(interaction)
        if asked != interactions { interactions = asked }
    }
}

/// What the transcript shows in an item's place: the item, or a finished
/// turn's work left out of the page.
private enum Shown {
    case item(ItemContent)
    case work(SessionWorkBlock)
}
