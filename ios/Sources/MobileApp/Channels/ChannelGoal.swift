import SwiftUI
import UIKit

/// The "/" commands the draft narrows to, at the top of a channel's composer, as on the Mac.
struct ChannelSlashCommands: View {
    @Binding var draft: String
    let editor: MobileDictationEditor

    var body: some View {
        let commands = SessionSlashCommand.matching(draft, in: [.goal])
        if !commands.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(commands) { command in
                    Button { pick(command) } label: {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) { row(command) }
                            VStack(alignment: .leading, spacing: 2) { row(command) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("channel-command-\(command.name)")
                }
            }
        }
    }

    @ViewBuilder private func row(_ command: SessionSlashCommand) -> some View {
        Text(verbatim: "/\(command.name)").font(.subheadline.weight(.medium)).foregroundStyle(WovenPalette.foreground)
        if let hint = command.argumentHint {
            Text(hint).font(.footnote.monospaced()).foregroundStyle(WovenPalette.mutedForeground)
        }
        if let detail = command.detail {
            Text(detail).font(.footnote).foregroundStyle(WovenPalette.mutedForeground)
        }
    }

    /// Typed over the draft in the text view, which leaves the caret after it.
    private func pick(_ command: SessionSlashCommand) {
        guard let view = editor.textView, view.text == draft else {
            draft = command.typed
            return
        }
        view.selectedTextRange = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument)
        view.insertText(command.typed)
    }
}
