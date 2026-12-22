import SwiftUI

/// A channel's profile in its chat header. It opens the saved profiles; a chosen
/// profile applies only on Save, so a stray click changes nothing.
struct ChannelProfileSwitcher: View {
    @Environment(\.wovenTheme) private var theme
    @Bindable var channels: ChannelsStore
    let channel: ChannelSummary
    let compact: Bool

    @State private var isOpen = false
    @State private var hovered = false
    @State private var profiles: [ChannelProfile] = []
    @State private var chosen: String?
    @State private var isSaving = false
    @State private var failure: String?

    var body: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: 3) {
                if compact {
                    LucideIcon(glyph: ChannelSettingsSection.profiles.glyph, size: 14)
                } else {
                    Text(channel.profileName ?? "")
                        .lineLimit(1)
                    LucideIcon(glyph: .chevronDown, size: 11)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(hovered || isOpen ? WovenPalette.foreground : WovenPalette.mutedForeground)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(hovered || isOpen ? theme.palette.themeWhisper : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel("Profile for \(channel.name)")
        .accessibilityValue(channel.profileName ?? "")
        .help(compact ? "Profile for \(channel.name) · \(channel.profileName ?? "")" : "Profile")
        .popover(isPresented: $isOpen, arrowEdge: .bottom) { menu }
        .onChange(of: isOpen) { _, open in
            chosen = nil
            failure = nil
            if open { Task { await load() } }
        }
    }

    private var selection: String? { chosen ?? channel.profileId }
    private var hasChange: Bool { chosen != nil && chosen != channel.profileId }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Profile")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WovenPalette.mutedForeground)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(profiles) { profile in
                        row(profile)
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: min(CGFloat(profiles.count) * 40, 248))
            if let failure {
                Text(failure)
                    .font(.system(size: 11.5))
                    .foregroundStyle(WovenPalette.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.top, 4)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") { isOpen = false }
                    .buttonStyle(SettingsQuietButtonStyle())
                Button("Save") { Task { await save() } }
                    .buttonStyle(WovenPrimaryButtonStyle())
                    .disabled(!hasChange || isSaving)
                    .keyboardShortcut(.defaultAction)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 6)
            .padding(.top, 8)
            .padding(.bottom, 4)
        }
        .padding(6)
        .frame(width: 260)
        .composerPopover()
    }

    private func row(_ profile: ChannelProfile) -> some View {
        let isSelected = profile.id == selection
        return ComposerPopoverRow(action: { chosen = profile.id }) {
            HStack(spacing: 12) {
                Text(profile.name)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if isSelected {
                    LucideIcon(glyph: .check, size: 14)
                        .foregroundStyle(WovenPalette.primary)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(WovenPalette.foreground)
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(isSelected ? WovenPalette.muted.opacity(0.55) : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityLabel(profile.name)
        .accessibilityValue(isSelected ? "Selected" : "")
    }

    private func load() async {
        do { profiles = try await channels.profiles() } catch { failure = error.localizedDescription }
    }

    private func save() async {
        guard let chosen, hasChange else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await channels.setProfile(channelID: channel.id, profileID: chosen)
            await channels.refresh()
            isOpen = false
        } catch {
            failure = error.localizedDescription
        }
    }
}
