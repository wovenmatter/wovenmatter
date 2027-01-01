import AppKit
import SwiftUI
import WovenProtocol

/// Opens a file on a channel's message, or in its draft, in the app's preview: fetched by its
/// content the first time, as the channel's own files are.
@MainActor
enum ChannelMessageFile {
    static func open(digest: String, name: String, model: ApplicationModel?,
                     preview: DocumentPreview?) async throws {
        let url = try await ContentFiles.file(digest: digest, name: name, server: model?.server)
        if let preview { preview(url, "content:" + digest) } else { NSWorkspace.shared.open(url) }
    }
}

/// The person's message in its bubble, with its pictures and files, which open on click.
struct ChannelUserMessage: View {
    let text: String
    let files: [Attachment]
    /// Notes and chats not made into files yet: only on a message on its way.
    var references: [SessionMessageReference] = []
    @Environment(\.workspaceApplicationModel) private var model
    private var capturePreview = DocumentPreviewAction()
    @State private var openError: String?

    var body: some View {
        ConversationUserMessage(content: text.trimmingCharacters(in: .whitespacesAndNewlines),
                                attachments: files.map(SessionMessageAttachment.init), references: references,
                                onOpenAttachment: open)
        if let openError { InlineError(text: openError) }
    }

    private func open(_ attachment: SessionMessageAttachment) {
        guard let digest = attachment.contentHash else { return }
        openError = nil
        let openPreview = capturePreview()
        Task {
            do {
                try await ChannelMessageFile.open(digest: digest, name: attachment.fileName, model: model, preview: openPreview)
            } catch { openError = error.localizedDescription }
        }
    }
}

/// A sent message the channel has not received yet: as it will look then, faded.
struct ChannelPendingMessage: View {
    let message: ChannelConversationState.Pending

    private var references: [SessionMessageReference] {
        guard message.files == nil else { return [] }
        return message.attachments.compactMap {
            guard case .reference(let reference) = $0 else { return nil }
            return SessionMessageReference(id: reference.id, kind: reference.kind, title: reference.titleSnapshot)
        }
    }

    var body: some View {
        ConversationMessageRowLayout {
            VStack(alignment: .trailing, spacing: ConversationMetrics.labelGap) {
                ChannelUserMessage(text: message.text, files: message.files ?? message.attachments.files.map(\.attachment),
                                   references: references)
            }
            .opacity(0.6)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// The sheet that attaches a note or another chat to a channel's message, with those a chat's offers.
    func channelReferencePicker(_ kind: Binding<AttachmentPickerKind?>,
                                onSelect: @escaping (AgentMessageReferenceDraft) -> Void) -> some View {
        modifier(ChannelReferencePicker(kind: kind, onSelect: onSelect))
    }
}

private struct ChannelReferencePicker: ViewModifier {
    @Binding var kind: AttachmentPickerKind?
    let onSelect: (AgentMessageReferenceDraft) -> Void
    @Environment(\.workspaceApplicationModel) private var model

    func body(content: Content) -> some View {
        content.sheet(item: $kind) { picked in
            let overview = model?.workspace.workspaceOverview
            AttachmentPicker(
                kind: picked,
                notes: overview?.notes ?? [],
                conversations: overview?.listedConversations ?? [],
                onSelectNote: { note in
                    kind = nil
                    onSelect(AgentMessageReferenceDraft(kind: .note, resourceID: note.id, titleSnapshot: note.displayTitle))
                },
                onSelectConversation: { conversation in
                    kind = nil
                    onSelect(AgentMessageReferenceDraft(kind: .conversation, resourceID: conversation.id, titleSnapshot: conversation.title))
                }
            )
        }
    }
}
