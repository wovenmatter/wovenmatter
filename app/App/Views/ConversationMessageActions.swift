import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var conversationMessageHovered = false
}

extension View {
    func conversationMessageHover() -> some View {
        modifier(ConversationMessageHover())
    }
}

private struct ConversationMessageHover: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .environment(\.conversationMessageHovered, hovering)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

struct ConversationMessageActions: View {
    /// Nil for a visual-only reply, whose text comes from the mounted page.
    let text: String?
    let createdAt: Date
    var startThread: (() -> Void)?
    /// Forks the chat after this reply.
    var fork: (() -> Void)?

    private enum Action: Hashable { case copy, startThread, fork }
    @Environment(\.conversationMessageHovered) private var hovering
    @Environment(\.conversationCopyLead) private var copyLead
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @FocusState private var focusedAction: Action?
    @State private var copied = false
    @State private var copyPress: Int?

    var body: some View {
        let timeLabel = eventTime(createdAt, locale: locale, calendar: calendar, timeZone: timeZone)
        let fullFormat = Date.FormatStyle(date: .complete, time: .standard, locale: locale,
                                          calendar: calendar, timeZone: timeZone)
        HStack(spacing: ConversationMetrics.tight) {
            Button(action: copy) {
                LucideIcon(glyph: copied ? .check : .copy, size: 13)
                    .frame(width: ConversationMetrics.actionRowHeight, height: ConversationMetrics.actionRowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WovenIconButtonStyle())
            .focused($focusedAction, equals: .copy)
            .help("Copy message")
            .accessibilityLabel(copied ? "Message copied" : "Copy message")
            if let fork {
                Button(action: fork) {
                    LucideIcon(glyph: .gitBranch, size: 13)
                        .frame(width: ConversationMetrics.actionRowHeight, height: ConversationMetrics.actionRowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WovenIconButtonStyle())
                .focused($focusedAction, equals: .fork)
                .help("Fork from here")
                .accessibilityLabel("Fork from here")
            }
            if let startThread {
                Button(action: startThread) {
                    HStack(spacing: 5) {
                        LucideIcon(glyph: .gitBranch, size: 12)
                        Text("Start thread").font(.system(size: 11.5, weight: .medium))
                    }
                    .padding(.horizontal, ConversationMetrics.labelGap)
                    .frame(height: ConversationMetrics.actionRowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WovenIconButtonStyle())
                .focused($focusedAction, equals: .startThread)
            }
            Text(timeLabel)
                .font(.system(size: 11.5))
                .foregroundStyle(WovenPalette.mutedForeground)
                .lineLimit(1)
                .help(createdAt.formatted(fullFormat))
                .accessibilityLabel(createdAt.formatted(fullFormat))
        }
        // Keep the action targets reachable by keyboard and VoiceOver.
        .opacity(hovering || focusedAction != nil ? 1 : 0.001)
        .onChange(of: hovering) { _, isHovering in if !isHovering { resetCopyFeedback() } }
        .onChange(of: text) { resetCopyFeedback() }
        .debugRequest("copy-visual") { if text == nil { copy() } }
    }

    private func copy() {
        let press = ConversationVisualReplyText.press()
        copyPress = press
        if let copyLead {
            Task { @MainActor in
                let lead = await copyLead()
                if let text {
                    write(lead.map { $0 + "\n\n" + text } ?? text, for: press)
                } else if let lead {
                    write(lead, for: press)
                }
            }
        } else if let text {
            write(text, for: press)
        }
    }

    private func write(_ text: String, for press: Int) {
        guard ConversationVisualReplyText.claim(press) else { return }
        NSPasteboard.general.clearContents()
        let didCopy = NSPasteboard.general.setString(text, forType: .string)
        if copyPress == press { copied = didCopy }
    }

    private func resetCopyFeedback() {
        copied = false
        copyPress = nil
    }
}
