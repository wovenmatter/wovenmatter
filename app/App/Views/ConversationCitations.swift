import AppKit
import SwiftUI

/// Text the reader chose from a reply to cite in their next message, with
/// what they had to say about it. It waits above the composer's text, and
/// is sent as a quote before the message.
struct ConversationCitation: Identifiable, Equatable, Sendable {
    let id: String
    let text: String
    let comment: String

    init(text: String, comment: String) {
        self.init(id: UUID().uuidString, text: text, comment: comment)
    }

    private init(id: String, text: String, comment: String) {
        self.id = id
        self.text = text
        self.comment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The same citation with its text and comment edited.
    func edited(text: String, comment: String) -> ConversationCitation {
        ConversationCitation(id: id, text: text.trimmingCharacters(in: .whitespacesAndNewlines), comment: comment)
    }

    /// The message sent: each citation as a quote with its comment under
    /// it, then the draft.
    static func message(_ draft: String, citing citations: [ConversationCitation]) -> String {
        guard !citations.isEmpty else { return draft }
        var parts = citations.map { citation in
            let quote = citation.text.components(separatedBy: .newlines)
                .map { $0.isEmpty ? ">" : "> \($0)" }
                .joined(separator: "\n")
            return citation.comment.isEmpty ? quote : quote + "\n\n" + citation.comment
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { parts.append(text) }
        return parts.joined(separator: "\n\n")
    }
}

/// What a chat does with text the reader cites from one of its replies.
/// Equal while its owner is, so the views reading it are not drawn again on
/// each pass of the chat.
struct ConversationCiteAction: Equatable {
    private let owner: AnyObject
    /// Asks for the comment from the conversation, given the text and where
    /// its Cite button is; nil where the reply asks for it itself.
    let ask: (@MainActor (String, CGRect) -> Void)?
    let perform: @MainActor (ConversationCitation) -> Void

    init(owner: AnyObject, ask: (@MainActor (String, CGRect) -> Void)? = nil,
         perform: @escaping @MainActor (ConversationCitation) -> Void) {
        self.owner = owner
        self.ask = ask
        self.perform = perform
    }

    @MainActor func callAsFunction(_ citation: ConversationCitation) { perform(citation) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.owner === rhs.owner }
}

extension EnvironmentValues {
    /// Set where a reply's selected text can be cited in the next message.
    @Entry var conversationCite: ConversationCiteAction?
}

extension View {
    /// Lets the reader cite text from the replies in a conversation whose
    /// replies are placed anew when they finish. The comment popover opens
    /// from the conversation, so a reply finishing does not close it.
    func conversationCiting(owner: AnyObject, perform: @escaping @MainActor (ConversationCitation) -> Void) -> some View {
        modifier(ConversationCiting(owner: owner, perform: perform))
    }
}

private struct ConversationCiting: ViewModifier {
    static let space = "conversation-citing"

    let owner: AnyObject
    let perform: @MainActor (ConversationCitation) -> Void
    @State private var text: String?
    @State private var button = CGRect.zero
    @State private var comment = ""

    func body(content: Content) -> some View {
        content
            .environment(\.conversationCite, ConversationCiteAction(owner: owner, ask: { cited, rect in
                comment = ""
                button = rect
                text = cited
            }, perform: perform))
            .coordinateSpace(.named(Self.space))
            .popover(isPresented: Binding(get: { text != nil }, set: { if !$0 { text = nil } }),
                     attachmentAnchor: .rect(.rect(button)), arrowEdge: .top) {
                ConversationCitePopover(quote: nil, comment: $comment, onCancel: { text = nil }) {
                    if let text { perform(ConversationCitation(text: text, comment: comment)) }
                    text = nil
                }
            }
    }
}

/// The reader's selection in a reply: its text, and the rect of its last
/// line in the reply's coordinates, which the Cite button sits under.
struct ConversationCiteSelection: Equatable {
    let text: String
    let lastLine: CGRect
}

/// The Cite button under a selection, and the comment popover it opens.
struct ConversationCiteControl: View {
    @Environment(\.wovenTheme) private var theme
    let selection: ConversationCiteSelection?
    let cite: ConversationCiteAction
    /// The selection being cited: kept while the popover is open, since
    /// typing the comment takes the focus, and so the selection, from the reply.
    @State private var citing: ConversationCiteSelection?
    @State private var comment = ""

    private static let buttonSize = CGSize(width: 64, height: 24)

    var body: some View {
        let shown = citing ?? selection
        GeometryReader { geometry in
            if let shown {
                let anchor = anchor(for: shown, width: geometry.size.width)
                Button {
                    if let ask = cite.ask {
                        let reply = geometry.frame(in: .named(ConversationCiting.space)).origin
                        ask(shown.text, CGRect(origin: CGPoint(x: reply.x + anchor.x, y: reply.y + anchor.y), size: Self.buttonSize))
                    } else {
                        comment = ""
                        citing = shown
                    }
                } label: {
                    Label("Cite", systemImage: "text.quote")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 8)
                        .frame(height: Self.buttonSize.height)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(WovenPalette.foreground)
                .background(theme.palette.surface, in: Capsule())
                .overlay(Capsule().stroke(WovenPalette.foreground.opacity(0.1), lineWidth: 1))
                .shadow(color: WovenPalette.foreground.opacity(0.08), radius: 4, y: 2)
                .opacity(citing == nil ? 1 : 0)
                .help("Cite in your next message")
                .accessibilityLabel("Cite selected text")
                .popover(isPresented: Binding(get: { citing != nil }, set: { if !$0 { citing = nil } }),
                         arrowEdge: .top) {
                    ConversationCitePopover(quote: nil, comment: $comment, onCancel: { citing = nil }) {
                        if let citing { cite(ConversationCitation(text: citing.text, comment: comment)) }
                        citing = nil
                    }
                }
                .fixedSize()
                // Placed in layout, not offset, so the popover points at where it shows.
                .padding(.leading, anchor.x)
                .padding(.top, anchor.y)
            }
        }
    }

    /// Under the selection's last line, starting where it ends, kept inside the reply.
    private func anchor(for selection: ConversationCiteSelection, width: CGFloat) -> CGPoint {
        let line = selection.lastLine
        let x = min(max(0, line.maxX - 24), max(0, width - Self.buttonSize.width))
        return CGPoint(x: x, y: line.maxY + 4)
    }
}

/// The comment the reader adds to a citation, with Cancel and Save; when
/// editing a citation, the cited text above it too.
private struct ConversationCitePopover: View {
    /// The cited text, editable: nil while citing a selection, which is the text.
    let quote: Binding<String>?
    @Binding var comment: String
    let onCancel: () -> Void
    let onSave: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        let empty = quote?.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? false
        VStack(alignment: .trailing, spacing: 12) {
            if let quote {
                TextField("Cited text", text: quote, axis: .vertical)
                    .plainTextInput()
                    .font(.system(size: 13))
                    .foregroundStyle(WovenPalette.mutedForeground)
                    .lineLimit(1...8)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        Capsule().fill(WovenPalette.foreground.opacity(0.18)).frame(width: 3)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            TextField("Add an optional comment…", text: $comment, axis: .vertical)
                .plainTextInput()
                .font(.system(size: 13))
                .lineLimit(3...8)
                .focused($focused)
                .onSubmit { if !empty { onSave() } }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            HStack(spacing: 8) {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: onSave)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(WovenPalette.primary)
                    .disabled(empty)
            }
            .controlSize(.regular)
        }
        .padding(14)
        .frame(width: 340)
        .onAppear { focused = true }
    }
}

/// A citation waiting above the composer's text: the cited words on one
/// line, the whole of them and the comment on hover, a click to edit them,
/// and a button to drop it.
struct ConversationCitationChip: View {
    let citation: ConversationCitation
    /// Takes the edited citation, or nil to drop it.
    let onChange: (ConversationCitation?) -> Void
    @State private var editing = false
    @State private var text = ""
    @State private var comment = ""

    var body: some View {
        HStack(spacing: 7) {
            Button {
                text = citation.text
                comment = citation.comment
                editing = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "text.quote")
                        .foregroundStyle(WovenPalette.primary)
                        .frame(width: 25, height: 25)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(Self.oneLine(citation.text))
                            .font(.system(size: 11.5, weight: .medium))
                        if !citation.comment.isEmpty {
                            Text(Self.oneLine(citation.comment))
                                .font(.system(size: 10.5))
                                .foregroundStyle(WovenPalette.mutedForeground)
                        }
                    }
                    .lineLimit(1)
                    .frame(maxWidth: 220, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(citation.comment.isEmpty ? citation.text : citation.text + "\n\n" + citation.comment)
            .accessibilityLabel("Edit citation: \(citation.text)")
            .popover(isPresented: $editing, arrowEdge: .top) {
                ConversationCitePopover(quote: $text, comment: $comment, onCancel: { editing = false }) {
                    onChange(citation.edited(text: text, comment: comment))
                    editing = false
                }
            }
            Button { onChange(nil) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove citation")
        }
        .padding(.leading, 6)
        .padding(.trailing, 5)
        .frame(height: 34)
        .background(WovenPalette.foreground.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private static func oneLine(_ text: String) -> String {
        text.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
