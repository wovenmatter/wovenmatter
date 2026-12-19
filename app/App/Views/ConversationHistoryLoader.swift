import SwiftUI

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

    var body: some View {
        let active = nearTop && presence?.isShown != false
        Color.clear
            .frame(height: Self.height)
            .overlay {
                if active && retry {
                    Button("Retry loading earlier messages") { attempt += 1 }
                        .buttonStyle(SettingsQuietButtonStyle())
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
