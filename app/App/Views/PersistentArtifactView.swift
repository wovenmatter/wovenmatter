import SwiftUI
import WovenProtocol

/// Reused by standalone Artifacts and Page embeds. The host callback is always
/// bound to the original asset, including when it is embedded in another Page.
struct PersistentArtifactView: View {
    @Binding var document: NoteDocument
    var data: AppDataAccess?
    var savedState: [String: ArtifactStateEntry]?
    var currentState: (() -> [String: ArtifactStateEntry])?
    var saveState: ((ArtifactStateEdit, Task<ArtifactStateWriteResult, any Error>?) -> Task<ArtifactStateWriteResult, any Error>)?
    var reportUnsaved: ((String, Bool) -> Void)?
    @State private var saveError: String?
    @State private var retrySignal = 0
    @State private var dataStatus = AppDataStatus()

    var body: some View {
        VStack(spacing: 0) {
            if let data {
                let status = dataStatus.line(machine: data.machine)
                Text(status.text)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(status.warns ? WovenPalette.warning : WovenPalette.mutedForeground)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .help("\(data.link.script) on \(data.machine)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .accessibilityIdentifier("app-data-status")
            }
            HTMLArtifactView(html: document.html, data: data, onDataStatus: { dataStatus = $0 },
                persistentState: savedState ?? document.artifactState ?? [:],
                readState: { currentState?() ?? savedState ?? document.artifactState ?? [:] }, saveState: saveState,
                onSaveError: { saveError = $0 }, reportUnsaved: reportUnsaved, retrySignal: retrySignal)
            if let saveError {
                HStack(alignment: .top, spacing: 8) {
                    Text(saveError).font(.system(size: 12)).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button("Retry saving") { retrySignal += 1 }
                        .buttonStyle(WovenQuietButtonStyle())
                }
                .foregroundStyle(WovenPalette.danger)
                .padding(12)
                .accessibilityElement(children: .contain)
            }
        }
        .onChange(of: document.html) { _, _ in saveError = nil }
    }
}
