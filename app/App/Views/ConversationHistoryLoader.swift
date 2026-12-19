import SwiftUI

/// Paging is driven by the scroll position. Changing the first row, or
/// fetching a page with no visible rows, need not cross a visibility edge.
struct ConversationHistoryLoader: View {
    let nearTop: Bool
    let load: () async -> Bool
    @State private var attempt = 0
    @State private var retry = false

    static let height: CGFloat = 32

    static func nearTop(_ geometry: ScrollGeometry) -> Bool {
        geometry.containerSize.height > 0 && geometry.contentOffset.y + geometry.contentInsets.top <= 120
    }

    var body: some View {
        Color.clear
            .frame(height: Self.height)
            .overlay {
                if retry {
                    Button("Retry loading earlier messages") { attempt += 1 }
                        .buttonStyle(SettingsQuietButtonStyle())
                } else if nearTop {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Loading earlier messages")
                }
            }
            .accessibilityIdentifier("conversation-history-loader")
            .task(id: nearTop ? attempt : nil) {
                guard nearTop else { return }
                retry = false
                while !Task.isCancelled {
                    guard await load() else {
                        if !Task.isCancelled { retry = true }
                        return
                    }
                    // Let layout restore the reader's position. Leaving the
                    // top cancels this task, even in the middle of a fetch.
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
    }
}
