import SwiftUI
import WovenProtocol

struct ScheduledTaskSelection: Identifiable {
    let id = UUID()
    var draft: ScheduleDraft
    var entry: ScheduleEntry? = nil
}

struct ScheduledTaskSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wovenTheme) private var theme

    let model: ApplicationModel
    let selection: ScheduledTaskSelection
    let onOpenSession: (String) -> Void
    /// Shows the sessions of a task that starts a new one each run.
    let onShowSessions: (String) -> Void
    @State private var draft: ScheduleDraft
    @State private var editing: Bool
    @State private var scope: EditScope = .series
    @State private var showsDelete = false

    private enum EditScope: CaseIterable {
        case series, firstOccurrence
    }

    init(model: ApplicationModel, selection: ScheduledTaskSelection, onOpenSession: @escaping (String) -> Void,
         onShowSessions: @escaping (String) -> Void) {
        self.model = model
        self.selection = selection
        self.onOpenSession = onOpenSession
        self.onShowSessions = onShowSessions
        _draft = State(initialValue: selection.draft)
        _editing = State(initialValue: selection.entry == nil)
    }

    private var store: ScheduledTasksStore { model.scheduledTasks }
    private var entry: ScheduleEntry? {
        guard let original = selection.entry else { return nil }
        return store.tasks.first { $0.id == original.id } ?? original
    }
    private var isSeries: Bool { selection.draft.recurrence != nil }
    private var timeZone: TimeZone { TimeZone(identifier: draft.timeZone) ?? .current }
    private var canSave: Bool {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && title.utf8.count <= 4_096 && draft.details.utf8.count <= 65_536
            && !prompt.isEmpty && prompt.utf8.count <= 65_536 && draft.startsAt.timeIntervalSince1970.isFinite
            && TimeZone(identifier: draft.timeZone) != nil
            && (draft.recurrence.map { (1...10_000).contains($0.interval) } ?? true)
            && (draft.directory.map { $0.hasPrefix("/") && !$0.contains("\0") && $0.utf8.count <= 4_096 } ?? true)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(editing ? (entry == nil ? "Add task" : "Edit task") : draft.title)
                    .font(.system(size: 20, weight: .semibold)).lineLimit(2)
                Spacer()
                if !editing { Button("Done") { dismiss() }.buttonStyle(WovenQuietButtonStyle()).keyboardShortcut(.cancelAction) }
            }.padding(24)
            theme.palette.border.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if editing { editor } else { information }
                    if let entry { attribution(entry) }
                    if let error = store.mutationError {
                        Text(error).font(.system(size: 12)).foregroundStyle(WovenPalette.danger).fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(24)
            }.scrollIndicators(.never)
            theme.palette.border.frame(height: 1)
            footer.padding(.horizontal, 24).padding(.vertical, 16)
        }
        .frame(width: 560).frame(minHeight: 400, maxHeight: 760)
        .background(theme.palette.surface)
        .foregroundStyle(WovenPalette.foreground)
        .confirmationDialog("Delete this task?", isPresented: $showsDelete) {
            if isSeries {
                Button("Delete first occurrence", role: .destructive) { remove(firstOccurrenceOnly: true) }
                Button("Delete entire series", role: .destructive) { remove() }
            } else {
                Button("Delete task", role: .destructive) { remove() }
            }
            Button("Cancel", role: .cancel) { }
        } message: { Text("Sessions that already ran will remain in your library.") }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 18) {
            if isSeries {
                FormField("Apply changes to") {
                    WovenSegmentedSelector(options: EditScope.allCases, selection: $scope) {
                        $0 == .series ? "Entire series" : "Detach first occurrence"
                    }
                }
                .onChange(of: scope) { _, scope in
                    draft.startsAt = selection.draft.startsAt
                    draft.recurrence = scope == .series ? selection.draft.recurrence : nil
                }
            }
            FormField("Title") {
                TextField("Task title", text: $draft.title).modifier(FormInputStyle())
            }
            FormField("Starts") {
                DatePicker("Starts", selection: $draft.startsAt, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden().datePickerStyle(.compact)
                    .frame(minHeight: 36)
            }
            FormField("Time zone") {
                FormMenuPicker(title: "Time zone", selection: $draft.timeZone,
                    options: Array(Set(TimeZone.knownTimeZoneIdentifiers + [draft.timeZone])).sorted()) {
                    $0.replacingOccurrences(of: "_", with: " ")
                }
            }
            if scope == .series {
                Toggle("Repeat", isOn: Binding(get: { draft.recurrence != nil }, set: { draft.recurrence = $0 ? .init(unit: .week) : nil }))
                    .toggleStyle(CompactSwitchToggleStyle())
                if draft.recurrence != nil {
                    HStack {
                        Text("Every")
                        TextField("Interval", value: Binding(get: { draft.recurrence?.interval ?? 1 }, set: { draft.recurrence?.interval = $0 }), format: .number)
                            .modifier(FormInputStyle()).frame(width: 64)
                        FormMenuPicker(title: "Repeat unit", selection: Binding(get: { draft.recurrence?.unit ?? .week }, set: { draft.recurrence?.unit = $0 }),
                            options: Recurrence.Unit.allCases, label: { $0.rawValue.capitalized + "s" })
                    }
                }
            }
            FormField("Description") {
                TextField("Optional description", text: $draft.details, axis: .vertical)
                    .lineLimit(3...6).scrollIndicators(.never)
                    .modifier(FormInputStyle())
            }
            theme.palette.border.frame(height: 1)
            ScheduledTaskFields(model: model, draft: $draft)
        }
        .font(.system(size: 13))
        .environment(\.timeZone, timeZone)
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 16) {
            LabeledContent("Starts", value: draft.startsAt.formatted(
                Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: timeZone)))
            LabeledContent("Time zone", value: draft.timeZone.replacingOccurrences(of: "_", with: " "))
            if let recurrence = draft.recurrence { LabeledContent("Repeats", value: recurrence.taskLabel) }
            if !draft.details.isEmpty { Text(draft.details).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            theme.palette.border.frame(height: 1)
            LabeledContent("Agent", value: draft.taskRuntime.displayName)
            LabeledContent("Model", value: draft.model ?? "Agent default")
            LabeledContent("Thinking level", value: draft.thinking ?? "Agent default")
            LabeledContent("Access", value: draft.permission ?? "Agent default")
            LabeledContent("Project", value: draft.projectID.map { model.workspace.project(id: $0)?.name ?? "Unavailable project" } ?? "All projects")
            LabeledContent("Preferred device", value: ScheduledTaskFields.machineName(draft.machineID, in: model))
            if let directory = draft.directory { LabeledContent("Directory", value: directory).textSelection(.enabled) }
            if draft.recurrence != nil {
                LabeledContent("Session", value: ScheduleDraft.taskSessionModeLabel(draft.newSessionEachRun))
            }
            Text("Prompt").fontWeight(.medium)
            Text(draft.prompt).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let entry, let status = entry.lastRunLabel {
                theme.palette.border.frame(height: 1)
                LabeledContent("Status", value: status)
                if let error = entry.state?.lastError {
                    Text(error).foregroundStyle(WovenPalette.danger).fixedSize(horizontal: false, vertical: true)
                }
                if entry.startsNewSessions {
                    if entry.lastRunSessionID != nil {
                        Button("Show recent sessions") { dismiss(); onShowSessions(entry.id) }
                            .buttonStyle(WovenPrimaryButtonStyle())
                    }
                } else if let id = entry.lastRunSessionID {
                    Button("Open session") { dismiss(); onOpenSession(id) }
                        .buttonStyle(WovenPrimaryButtonStyle())
                        .disabled(model.workspace.conversation(id: id) == nil)
                }
            }
        }
        .font(.system(size: 13))
        .labeledContentStyle(ScheduledTaskDetailStyle())
    }

    private func attribution(_ entry: ScheduleEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            theme.palette.border.frame(height: 1).padding(.bottom, 5)
            Text("Created by \(author(entry.createdBy))")
            if let editedAt = entry.editedAt {
                Text("Edited \(eventTime(editedAt)) by \(author(entry.editedBy))")
            }
        }.font(.system(size: 11.5)).foregroundStyle(WovenPalette.mutedForeground)
    }

    private func author(_ sessionID: String?) -> String {
        guard let sessionID else { return "You" }
        if let chat = model.workspace.channelChat(author: sessionID) { return "Channel · \(chat.title)" }
        guard let session = model.workspace.conversation(id: sessionID) else { return "Agent" }
        return "\(session.runtimeKind?.displayName ?? "Agent") · \(session.title)"
    }

    private var footer: some View {
        HStack {
            if entry != nil && !editing {
                Button("Delete", role: .destructive) { showsDelete = true }.buttonStyle(WovenQuietButtonStyle())
                    .disabled(store.isSaving)
            }
            Spacer()
            if editing {
                Button("Cancel") {
                    store.clearMutationError()
                    if let entry {
                        editing = false
                        draft = entry.draft
                    } else {
                        dismiss()
                    }
                }.buttonStyle(WovenQuietButtonStyle()).keyboardShortcut(.cancelAction)
                    .disabled(store.isSaving)
                Button(store.isSaving ? "Saving…" : "Save") {
                    Task {
                        if await store.save(draft, entry: entry, detachingFirstOccurrence: scope == .firstOccurrence) { dismiss() }
                    }
                }.buttonStyle(WovenPrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(store.isSaving || !canSave)
            } else {
                Button("Edit") {
                    draft = entry?.draft ?? selection.draft
                    scope = .series
                    editing = true
                    store.clearMutationError()
                }.buttonStyle(WovenPrimaryButtonStyle()).disabled(store.isSaving)
            }
        }
    }

    private func remove(firstOccurrenceOnly: Bool = false) {
        guard let entry else { return }
        Task { if await store.delete(entry, firstOccurrenceOnly: firstOccurrenceOnly) { dismiss() } }
    }
}

private struct ScheduledTaskDetailStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            configuration.label
                .font(.system(size: 12.5))
                .foregroundStyle(WovenPalette.mutedForeground)
                .frame(width: 110, alignment: .leading)
            configuration.content
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}
