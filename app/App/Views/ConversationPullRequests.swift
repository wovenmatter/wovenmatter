import SwiftUI
import WovenProtocol

/// How a linked pull request or run stands, in a few words and its ink.
enum PullRequestStanding {
    static func words(_ link: PullRequestLink) -> String {
        if link.kind == .run {
            guard link.state == .closed else { return "running" }
            return link.checks == .passing ? "succeeded" : "failed"
        }
        switch link.state {
        case .merged: return "merged"
        case .closed: return "closed"
        case .draft, .open:
            var words: [String] = link.state == .draft ? ["draft"] : []
            if link.conflict { words.append("conflicts") }
            switch link.checks {
            case .failing: words.append("checks failing")
            case .pending: words.append("checks running")
            case .passing: words.append("checks pass")
            case nil: if words.isEmpty { words.append("open") }
            }
            return words.joined(separator: " · ")
        }
    }

    static func ink(_ link: PullRequestLink) -> Color {
        if link.kind == .run, link.state == .closed { return link.checks == .passing ? WovenPalette.success : WovenPalette.danger }
        switch link.state {
        case .merged: return WovenPalette.success
        case .closed: return WovenPalette.mutedForeground
        case .open, .draft:
            if link.conflict || link.checks == .failing { return WovenPalette.danger }
            return link.checks == .passing ? WovenPalette.success : WovenPalette.foreground
        }
    }
}

/// Over a chat's composer, one line for each pull request and run linked
/// to it that is open or watched (else the newest), how it stands, opening
/// it on GitHub.
struct ConversationPullRequestStrip: View {
    @Environment(\.workspaceApplicationModel) private var model
    @Environment(\.openURL) private var openURL
    let sessionID: String

    var body: some View {
        let all = model?.workspace.conversation(id: sessionID)?.pullRequests ?? []
        let current = all.filter { $0.isOpen || $0.watching }
        let links = current.isEmpty ? Array(all.suffix(1)) : current
        if !links.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(links) { link in
                    Button {
                        if let url = URL(string: link.url) { openURL(url) }
                    } label: {
                        HStack(spacing: ConversationMetrics.labelGap) {
                            LucideIcon(glyph: .gitPullRequest, size: 12)
                                .foregroundStyle(PullRequestStanding.ink(link))
                            Text(link.label).fontWeight(.medium).foregroundStyle(WovenPalette.foreground)
                            if link.kind == .pullRequest, !link.title.isEmpty { Text(link.title).lineLimit(1) }
                            Text(PullRequestStanding.words(link)).foregroundStyle(PullRequestStanding.ink(link))
                        }
                        .lineLimit(1)
                        .font(.system(size: 12))
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .padding(.horizontal, ConversationMetrics.rowGap)
                        .frame(height: ConversationMetrics.actionRowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WovenIconButtonStyle())
                    .help("Open \(link.label) on GitHub")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// What a chat heard from GitHub on what it watches, with Open.
struct ConversationPullRequestNotice: View {
    let notice: Notice
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: ConversationMetrics.labelGap) {
            LucideIcon(glyph: .gitPullRequest, size: 12)
            Text(notice.text).lineLimit(1)
            if notice.pullRequests?.count == 1, let address = notice.pullRequests?.first?.url, let url = URL(string: address) {
                ConversationTextButton("Open") { openURL(url) }
                    .help("Open it on GitHub")
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(WovenPalette.mutedForeground)
    }
}
