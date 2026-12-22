import SwiftUI
import UIKit

/// Native switch semantics at 65% inside a full 44-point touch frame, as the
/// style guide asks for iPhone Tools popouts.
private struct CompactToolToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label.font(.callout)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { if isEnabled { configuration.isOn.toggle() } }
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden().toggleStyle(SwitchToggleStyle(tint: WovenPalette.primary))
                .fixedSize().scaleEffect(0.65).frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

/// The composer's one compact row: add, model name, thinking level,
/// permission key, tools icon, then send or stop. Each opens a popout driven by
/// the chat's settings, as the Mac composer's are: the open session's, or for
/// a chat not started yet what its runtime offers, kept until it starts.
struct ChatComposerControls<Accessory: View, Submission: View>: View {
    let settings: SessionSettings?
    /// Pi Durable offers exactly the device's list, even if the active model was removed.
    let models: [String]
    /// The open session, for its tools; nil for a chat not started yet.
    let sessionID: String?
    /// The last change that failed.
    let error: String?
    /// The harnesses under the models: a new chat's choices, an open chat's own.
    let harnesses: [ComposerHarness]
    let chooseHarness: @MainActor (ComposerHarness) -> Void
    /// The chat's harness has permission modes to choose from.
    let offersPermissions: Bool
    /// Makes a change; true once it took.
    let apply: @MainActor (SessionSettingsChange) async -> Bool
    let tools: AgentToolsStore
    let runsHere: Bool
    /// The tools a chat not started yet will have.
    let newChatTools: Set<WorkspaceToolGroup>
    let setNewChatTool: @MainActor (WorkspaceToolGroup, Bool) -> Void
    /// The chat can be changed now: its owner is reachable and no turn runs.
    let configurable: Bool
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var submission: () -> Submission
    @Environment(\.wovenTheme) private var theme
    @State private var open: Popout?
    @State private var search = ""
    @State private var confirmTimers = false
    @State private var problem: String?

    private enum Popout: String, Identifiable {
        case model, thinking, permission, tools
        var id: String { rawValue }
    }

    private var modelLabel: String {
        settings?.model.map { SessionOptionMetadata.modelButtonLabel(id: $0, metadata: settings?.modelOptionMetadata[$0]) } ?? "Model"
    }

    private func thinkingName(_ id: String) -> String {
        settings?.thinkingOptionMetadata[id]?.name ?? sessionThinkingLabel(id)
    }

    private var thinkingLabel: String { settings?.thinking.map(thinkingName) ?? "Thinking" }

    private func permissionName(_ id: String) -> String {
        settings?.permissionOptionMetadata[id]?.name ?? sessionThinkingLabel(id)
    }

    private var permissionLabel: String { settings?.permission.map(permissionName) ?? "Permissions" }

    private var changeable: Bool { configurable && settings != nil }

    /// Something to choose in the model popout: another model, or a harness.
    private var offersModels: Bool {
        configurable && (models.contains { $0 != settings?.model } || !harnesses.isEmpty)
    }

    var body: some View {
        HStack(spacing: 2) {
            accessory()
            Button { show(.model) } label: {
                HStack(spacing: 3) {
                    Text(modelLabel).lineLimit(1).minimumScaleFactor(0.8)
                    LucideIcon(glyph: .chevronDown, size: 10)
                }
                .font(.caption.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .disabled(!offersModels)
            .accessibilityLabel("Choose model")
            .accessibilityValue(modelLabel)
            .accessibilityIdentifier("chat-model")
            .popover(item: popout(.model)) { _ in modelPopout }

            Button { show(.thinking) } label: {
                Text(thinkingLabel).font(.caption.weight(.medium)).lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!changeable || settings?.selectableThinkingLevels.isEmpty != false)
            .accessibilityLabel("Thinking level")
            .accessibilityValue(thinkingLabel)
            .accessibilityIdentifier("chat-thinking")
            .popover(item: popout(.thinking)) { _ in
                popoutPage("Thinking Level", rows: settings?.selectableThinkingLevels.count ?? 0) {
                    ForEach(settings?.selectableThinkingLevels ?? [], id: \.self) { id in
                        selectionRow(thinkingName(id), selected: id == settings?.thinking) { change(SessionSettingsChange(thinking: id)) }
                    }
                }
            }

            if offersPermissions {
                Button { show(.permission) } label: {
                    LucideIcon(glyph: .keyRound, size: 18).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!changeable)
                .accessibilityLabel("Choose session permissions")
                .accessibilityValue(permissionLabel)
                .accessibilityIdentifier("chat-permissions")
                .popover(item: popout(.permission)) { _ in
                    popoutPage("Permissions", rows: max(1, settings?.permissionOptions.count ?? 0) * 2) {
                        ForEach(settings?.permissionOptions ?? [], id: \.self) { id in
                            selectionRow(permissionName(id), detail: settings?.permissionOptionMetadata[id]?.description,
                                         selected: id == settings?.permission) { change(SessionSettingsChange(permission: id)) }
                        }
                    }
                }
            }

            Button { show(.tools) } label: {
                LucideIcon(glyph: .settings, size: 18).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!configurable)
            .accessibilityLabel("Session tools")
            .accessibilityIdentifier("chat-tools")
            .popover(item: popout(.tools)) { _ in toolsPopout }

            Spacer(minLength: 0)
            submission()
        }
        .foregroundStyle(WovenPalette.foreground)
    }

    // MARK: Popouts

    private func modelName(_ id: String) -> String {
        SessionOptionMetadata.modelLabel(id: id, metadata: settings?.modelOptionMetadata[id])
    }

    /// What tells apart two models with one name, as the Mac's menu says it:
    /// where it comes from, else its id.
    private func modelDetail(_ id: String, among models: [String]) -> String? {
        let namesakes = models.filter { $0 != id && modelName($0) == modelName(id) }
        guard !namesakes.isEmpty else { return nil }
        let source = settings?.modelOptionMetadata[id]?.description
        guard let source, !source.isEmpty, !namesakes.contains(where: { settings?.modelOptionMetadata[$0]?.description == source })
        else { return id }
        return source
    }

    private var modelPopout: some View {
        let matches = models.filter {
            search.isEmpty || modelName($0).localizedCaseInsensitiveContains(search)
        }
        return popoutPage("Model", rows: max(1, models.count) + 1 + (harnesses.isEmpty ? 0 : 2)) {
            if !models.isEmpty {
                WovenSearchField(text: $search, prompt: "Search models").padding(.bottom, 6)
            }
            ForEach(matches, id: \.self) { id in
                selectionRow(modelName(id), detail: modelDetail(id, among: models),
                             selected: id == settings?.model) { change(SessionSettingsChange(model: id)) }
            }
            if matches.isEmpty {
                Text(models.isEmpty ? "This harness’s own default model." : "No matching models.")
                    .font(.callout).foregroundStyle(WovenPalette.mutedForeground)
            }
        } footer: {
            if !harnesses.isEmpty {
                Rectangle().fill(theme.palette.border).frame(height: 1)
                ChatHarnessRow(harnesses: harnesses) { harness in
                    search = ""
                    chooseHarness(harness)
                }
            }
        }
        .onDisappear { search = "" }
    }

    private var toolsPopout: some View {
        let groups = WorkspaceToolGroup.allCases.filter { !runsHere || WorkspaceToolGroup.onDevice.contains($0) }
        return popoutPage("Tools", rows: groups.count) {
            ForEach(groups) { group in
                Toggle(group.title, isOn: Binding(
                    get: { (sessionID.map { tools.policy(for: $0).enabled } ?? newChatTools).contains(group) },
                    set: { enabled in
                        if let sessionID { setTool(group, enabled: enabled, sessionID: sessionID) } else { setNewChatTool(group, enabled) }
                    }))
                .toggleStyle(CompactToolToggleStyle())
                .padding(.horizontal, 4)
            }
        }
        .confirmationDialog("Removing timer access pauses this session’s timers.", isPresented: $confirmTimers,
                            titleVisibility: .visible) {
            Button("Pause timers and remove access") {
                if let sessionID { setTool(.timers, enabled: false, sessionID: sessionID, confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func popout(_ kind: Popout) -> Binding<Popout?> {
        Binding(get: { open == kind ? kind : nil }, set: { if $0 == nil, open == kind { open = nil } })
    }

    private func show(_ kind: Popout) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        problem = nil
        open = kind
    }

    private func popoutPage<Content: View>(_ title: String, rows: Int, @ViewBuilder content: () -> Content) -> some View {
        popoutPage(title, rows: rows, content: content) { EmptyView() }
    }

    /// `footer` stays under the rows as they scroll.
    private func popoutPage<Content: View, Footer: View>(_ title: String, rows: Int, @ViewBuilder content: () -> Content,
                                                         @ViewBuilder footer: () -> Footer) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
            footer()
            if let problem = problem ?? error {
                Text(problem).font(.caption).foregroundStyle(WovenPalette.danger)
            }
        }
        .padding(18)
        .frame(width: 310, height: min(440, CGFloat(rows) * 46 + 80))
        .background(theme.palette.workspace)
        .foregroundStyle(WovenPalette.foreground)
        .presentationCompactAdaptation(.popover)
    }

    private func selectionRow(_ label: String, detail: String? = nil, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).multilineTextAlignment(.leading)
                    if let detail { Text(detail).font(.caption).foregroundStyle(WovenPalette.mutedForeground) }
                }
                Spacer()
                if selected { LucideIcon(glyph: .check, size: 16).foregroundStyle(WovenPalette.primary) }
            }
            .font(.callout)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!changeable)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func change(_ change: SessionSettingsChange) {
        guard changeable else { return }
        Task { if await apply(change) { open = nil } }
    }

    private func setTool(_ group: WorkspaceToolGroup, enabled: Bool, sessionID: String, confirmed: Bool = false) {
        Task {
            do {
                try await tools.setEnabledFromUI(group, enabled: enabled, sessionID: sessionID, confirmedPausingTimers: confirmed)
                problem = nil
            } catch WorkspaceToolError.timerPauseConfirmation {
                confirmTimers = true
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// The model popout's harnesses, as the Mac's model menu has them: each one's
/// logo and name side by side, why one cannot be chosen under it, and only
/// the chat's own once it has started.
private struct ChatHarnessRow: View {
    let harnesses: [ComposerHarness]
    let choose: (ComposerHarness) -> Void
    @Environment(\.wovenTheme) private var theme

    var body: some View {
        HStack(alignment: .top, spacing: 2) {
            ForEach(harnesses) { harness in
                Button { if harness.state == .available { choose(harness) } } label: {
                    VStack(spacing: 4) {
                        HarnessLogoIcon(logo: HarnessLogo(runtimeKind: harness.runtimeKind), size: 22).frame(height: 24)
                        Text(harness.runtimeKind.displayName)
                            .font(.caption2.weight(harness.state == .selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        if case .unavailable(let reason) = harness.state {
                            Text(reason).font(.caption2).foregroundStyle(WovenPalette.mutedForeground)
                                .lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                    .opacity(opacity(harness.state))
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(harness.state == .selected ? theme.palette.themeSoft : .clear,
                                in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(harness.state != .available && harness.state != .selected)
                .accessibilityAddTraits(harness.state == .selected ? .isSelected : [])
                .accessibilityIdentifier("chat-harness-\(harness.id)")
            }
        }
    }

    private func opacity(_ state: ComposerHarness.State) -> Double {
        switch state {
        case .selected, .available: 1
        case .unavailable: 0.5
        }
    }
}
