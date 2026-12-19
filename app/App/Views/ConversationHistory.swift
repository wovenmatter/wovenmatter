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

/// A whole page of completion reports leaves no row to host the usual
/// history loader. Keep paging while making progress. If a page is missing
/// locally, try again on reconnect or when the reader asks.
struct ConversationHistoryLoader: View {
    let session: SessionStore

    private struct Page: Equatable {
        let firstID: String?
        let fromOwner: Bool
    }
    @State private var attempted: Page?

    var body: some View {
        let page = Page(firstID: session.messages.first?.id, fromOwner: session.isOwnerReachable)
        if attempted == page && !session.isLoadingOlderMessages {
            ConversationTextButton("Retry loading earlier messages") { attempted = nil }
        } else {
            ProgressView()
                .controlSize(.small)
                .task(id: page) {
                    await session.loadOlderMessages()
                    if !Task.isCancelled { attempted = page }
                }
        }
    }
}
