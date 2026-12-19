import SwiftUI

struct ConversationMessageRow: Identifiable {
    let message: WorkspaceMessageRecord
    let layout: ConversationMessageLayout.Row
    var id: String { layout.id }

    /// The rows of the messages `session` holds, in order. An empty reply to
    /// a run that has not started yet is not shown.
    @MainActor static func rows(of session: SessionStore) -> [ConversationMessageRow] {
        let runs = session.runsByAssistantMessageID
        let independent = session.independentSessionIDs
        return session.messages.flatMap { message -> [ConversationMessageRow] in
            guard message.role != .assistant || !message.content.isEmpty || runs[message.id]?.status != .queued,
                  let shown = message.forTranscript(independentSessionIDs: independent) else { return [] }
            return ConversationMessageLayout.rows(messageID: shown.id, role: shown.role)
                .map { ConversationMessageRow(message: shown, layout: $0) }
        }
    }
}

/// Paging is driven by the scroll position. Changing the first row, or
/// fetching a page with no visible rows, need not cross a visibility edge.
struct ConversationHistoryLoader: View {
    enum Step { case advanced, stopped, failed }

    let nearTop: Bool
    let load: () async -> Step
    @Environment(\.chatPanelPresence) private var presence
    @State private var attempt = 0
    @State private var retry = false

    static let height: CGFloat = 32

    static func nearTop(_ geometry: ScrollGeometry) -> Bool {
        geometry.containerSize.height > 0 && geometry.contentOffset.y + geometry.contentInsets.top <= 120
    }

    /// Even a page of hidden reports advances the cursor. An offline gap
    /// leaves earlier messages available for a manual retry or a reconnect.
    static func readPage(of session: SessionStore) async -> Step {
        if await session.loadOlderMessages() { return .advanced }
        return session.hasOlderMessages ? .failed : .stopped
    }

    var body: some View {
        let active = nearTop && presence?.isShown != false
        Color.clear
            .frame(height: Self.height)
            .overlay {
                if active && retry {
                    ConversationTextButton("Retry loading earlier messages") { attempt += 1 }
                } else if active {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Loading earlier messages")
                }
            }
            .accessibilityIdentifier("conversation-history-loader")
            .task(id: active ? attempt : nil) {
                guard active else { return }
                retry = false
                while !Task.isCancelled {
                    switch await load() {
                    case .failed:
                        if !Task.isCancelled { retry = true }
                        return
                    case .stopped: return
                    case .advanced: break
                    }
                    // Let layout restore the reader's position. Leaving the
                    // top cancels this task, even in the middle of a fetch.
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
    }
}
