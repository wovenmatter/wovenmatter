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

    /// The one a chat's row shows: the one it waits on, else the newest still
    /// open, else the newest.
    static func shown(_ links: [PullRequestLink]) -> PullRequestLink? {
        links.last(where: \.watching) ?? links.last(where: \.isOpen) ?? links.last
    }
}

/// On a chat's Recents row, and the top line of its row in a project and
/// the Inbox: the pull request's number in the ink of how it stands,
/// purple once merged.
struct WorkspacePullRequestBadge: View {
    @Environment(\.workspaceApplicationModel) private var model
    let sessionID: String

    var body: some View {
        if let chat = model?.workspace.conversation(id: sessionID), let link = PullRequestStanding.shown(chat.pullRequests) {
            let help = "\(link.label) \(link.title) · \(PullRequestStanding.words(link))"
            HStack(spacing: 2) {
                LucideIcon(glyph: .gitPullRequest, size: 10)
                if link.kind == .pullRequest { Text("#\(link.number)").font(.system(size: 11.5)).monospacedDigit() }
            }
            .foregroundStyle(link.state == .merged ? WovenPalette.merged : PullRequestStanding.ink(link))
            .help(help)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(help)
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
