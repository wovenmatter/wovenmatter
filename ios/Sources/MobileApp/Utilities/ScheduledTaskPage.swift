import SwiftUI
import WovenProtocol

/// One scheduled task, as the Mac's task sheet shows it before Edit: when it
/// runs, the agent and machine and choices it runs with, its prompt, how its
/// last run went, and who made it. Its switch turns it on or off, Edit opens
/// the form, and Delete asks first. While its machine is offline it says so
/// and offers no changes.
struct ScheduledTaskPage: View {
    @Bindable var model: MobileModel
    let taskID: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wovenTheme) private var theme
    @State private var editing: ScheduledTaskEditing?
    @State private var asksDelete = false
    /// The switch, until the device's library has the change.
    @State private var switching: Bool?

    private var store: ScheduledTasksStore { model.app.scheduledTasks }
    private var entry: ScheduleEntry? { store.tasks.first { $0.id == taskID } }

    var body: some View {
        Group {
            if let entry {
                details(entry)
            } else {
                Text("This task is no longer scheduled.")
                    .font(.callout)
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .mobilePageSurface()
        .navigationTitle(entry?.draft.title ?? "Task")
        .navigationSubtitle(entry.map { ScheduledTaskTerms.machineName($0.machineID, model: model) } ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let entry {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") {
                        store.clearMutationError()
                        editing = ScheduledTaskEditing(draft: entry.draft, entry: entry)
                    }
                    .disabled(!ScheduledTaskTerms.isChangeable(entry, model: model) || store.isSaving)
                    .accessibilityIdentifier("scheduled-task-edit")
                }
            }
        }
        .sheet(item: $editing) { item in
            ScheduledTaskForm(model: model, editing: item).sheetTheme(theme)
        }
        .confirmationDialog("Delete this task?", isPresented: $asksDelete, titleVisibility: .visible) {
            if entry?.draft.recurrence != nil {
                Button("Delete first occurrence", role: .destructive) { remove(firstOccurrenceOnly: true) }
                Button("Delete entire series", role: .destructive) { remove() }
            } else {
                Button("Delete task", role: .destructive) { remove() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sessions that already ran will remain in your library.")
        }
        .onAppear { store.clearMutationError() }
        .onChange(of: entry?.draft.enabled) { _, enabled in if enabled == switching { switching = nil } }
    }

    private func details(_ entry: ScheduleEntry) -> some View {
        let draft = entry.draft
        let zone = TimeZone(identifier: draft.timeZone) ?? .current
        let changeable = ScheduledTaskTerms.isChangeable(entry, model: model)
        return List {
            Section {
                SettingsControlRow(title: "On") {
                    Toggle("On", isOn: Binding(get: { switching ?? draft.enabled }, set: { turn(entry, on: $0) }))
                        .labelsHidden()
                        .tint(WovenPalette.primary)
                        .disabled(!changeable || store.isSaving)
                        .accessibilityIdentifier("scheduled-task-switch")
                }
                if !changeable {
                    SettingsCaption(ScheduledTaskTerms.offlineReason(entry, model: model))
                        .accessibilityIdentifier("scheduled-task-offline")
                }
                if let error = store.mutationError { SettingsCaption(error, isError: true) }
            }
            Section {
                value("Starts", draft.startsAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone)))
                value("Time zone", draft.timeZone.replacingOccurrences(of: "_", with: " "))
                if let recurrence = draft.recurrence { value("Repeats", recurrence.taskLabel) }
                if !draft.details.isEmpty { text(draft.details) }
            }
            Section {
                value("Agent", draft.taskRuntime.displayName)
                value("Model", draft.model ?? "Agent default")
                value("Thinking level", draft.thinking ?? "Agent default")
                value("Access", draft.permission ?? "Agent default")
                value("Work location", ScheduledTaskTerms.machineName(draft.machineID, model: model))
                value("Session folder", ScheduledTaskTerms.folderName(draft.folderID, model: model))
                if let directory = draft.directory { value("Directory", directory) }
                if draft.recurrence != nil { value("Session", ScheduleDraft.taskSessionModeLabel(draft.newSessionEachRun)) }
            }
            Section {
                text(draft.prompt)
            } header: {
                SettingsHeader(title: "Prompt")
            }
            if let status = entry.lastRunLabel {
                Section {
                    value("Status", status)
                    if let error = entry.state?.lastError { SettingsCaption(error, isError: true) }
                    if let id = entry.lastRunSessionID {
                        SettingsActionRow(title: "Open session") { model.open(sessionID: id) }
                            .disabled(model.app.workspace.conversation(id: id) == nil)
                            .accessibilityIdentifier("scheduled-task-open-session")
                    }
                }
            }
            Section {
                SettingsActionRow(title: "Delete", destructive: true) { asksDelete = true }
                    .disabled(!changeable || store.isSaving)
                    .accessibilityIdentifier("scheduled-task-delete")
                SettingsCaption(attribution(entry))
            }
        }
        .listSectionSpacing(.compact)
        .refreshable { await store.reload() }
    }

    private func value(_ title: String, _ value: String) -> some View {
        SettingsControlRow(title: title) {
            Text(value)
                .font(.subheadline)
                .foregroundStyle(WovenPalette.mutedForeground)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private func text(_ value: String) -> some View {
        Text(value)
            .font(.callout)
            .foregroundStyle(WovenPalette.foreground)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
            .settingsRow()
    }

    private func attribution(_ entry: ScheduleEntry) -> String {
        var lines = ["Created by \(ScheduledTaskTerms.author(entry.createdBy, model: model))"]
        if let editedAt = entry.editedAt {
            lines.append("Edited \(editedAt.formatted(date: .abbreviated, time: .shortened)) by \(ScheduledTaskTerms.author(entry.editedBy, model: model))")
        }
        return lines.joined(separator: "\n")
    }

    private func turn(_ entry: ScheduleEntry, on: Bool) {
        switching = on
        var draft = entry.draft
        draft.enabled = on
        Task {
            if !(await store.save(draft, entry: entry, detachingFirstOccurrence: false)) { switching = nil }
        }
    }

    private func remove(firstOccurrenceOnly: Bool = false) {
        guard let entry else { return }
        Task { if await store.delete(entry, firstOccurrenceOnly: firstOccurrenceOnly) { dismiss() } }
    }
}
