import SwiftUI

/// The goal a chat or channel works toward, above its composer: read whole or deleted.
struct ConversationGoalControls: View {
    #if os(iOS)
    // Dynamic Type, and controls as tall as a touch target.
    private static let titleFont = Font.footnote.weight(.medium)
    private static let font = Font.footnote
    private static let iconFont = Font.footnote
    private static let controlSize: CGFloat = 44
    private static let inset: CGFloat = 0
    #else
    private static let titleFont = Font.system(size: 11, weight: .medium)
    private static let font = Font.system(size: 11)
    private static let iconFont = Font.system(size: 12)
    private static let controlSize: CGFloat = 24
    private static let inset: CGFloat = 4
    #endif

    let objective: String
    let clear: @MainActor () async throws -> Void
    @Environment(\.wovenTheme) private var theme
    @State private var showingDetails = false
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: WovenMetrics.cardRadius, style: .continuous)
        HStack(spacing: 8) {
            Text("Pursuing goal").font(Self.titleFont).lineLimit(1)
            Spacer(minLength: 0)
            Button(role: .destructive, action: delete) {
                Text("Delete").padding(.horizontal, 6).frame(height: Self.controlSize)
            }
            .disabled(busy)
            .accessibilityLabel("Delete goal")
            Button { showingDetails = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(Self.iconFont).frame(width: Self.controlSize, height: Self.controlSize)
            }
            .help("Expand goal")
            .accessibilityLabel("Expand goal")
        }
        .font(Self.font)
        .buttonStyle(WovenIconButtonStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, Self.inset)
        .background(theme.palette.themeWhisper, in: shape)
        // Above the composer the chat scrolls beneath it, so it is not see-through.
        .background(theme.palette.surface, in: shape)
        .sheet(isPresented: $showingDetails) { details }
        .alert("Unable to update goal", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Goal").font(.headline)
                Spacer()
                Text("Pursuing goal").font(.caption).foregroundStyle(WovenPalette.mutedForeground)
            }
            #if os(iOS)
            text
            #else
            text.frame(minHeight: 180, maxHeight: 360)
            #endif
            HStack {
                Spacer()
                Button("Done") { showingDetails = false }
                    .keyboardShortcut(.defaultAction)
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #endif
            }
        }
        .padding(20)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(width: 480)
        #endif
    }

    private var text: some View {
        ScrollView {
            Text(objective).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
    }

    private func delete() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await clear()
                showingDetails = false
            } catch { self.error = error.localizedDescription }
        }
    }
}
