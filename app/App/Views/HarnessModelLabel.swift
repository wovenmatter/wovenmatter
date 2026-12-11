import SwiftUI
import WovenProtocol

/// A harness's logo and the model it ran with, with the thinking level when
/// it has one: "[logo] GPT-5 high". Its tooltip names the harness too,
/// "Codex · GPT-5". The handoff rows use it, and each reply starts with it.
struct HarnessModelLabel: View {
    let stamp: RuntimeStamp
    var size: CGFloat = 11.5

    private var harness: AgentRuntimeKind? { AgentRuntimeKind(runtime: stamp.runtime) }
    private var harnessName: String { Self.harnessName(stamp.runtime) }

    /// A harness's name, for every harness a server has.
    static func harnessName(_ runtime: RuntimeKind) -> String {
        AgentRuntimeKind(runtime: runtime)?.displayName ?? runtime.rawValue
    }

    private var modelName: String { Self.modelName(stamp) ?? harnessName }

    /// The model's name as the composer's menus show it, else its identifier.
    static func modelName(_ stamp: RuntimeStamp) -> String? {
        guard let model = stamp.model?.nonempty else { return stamp.modelName?.nonempty }
        return SessionOptionMetadata.modelLabel(id: model, metadata: SessionOptionMetadata(name: stamp.modelName))
    }

    private var thinkingName: String? { stamp.thinkingName?.nonempty ?? stamp.thinking?.nonempty }

    var body: some View {
        HStack(spacing: ConversationMetrics.tight) {
            if let harness {
                HarnessLogoIcon(logo: HarnessLogo(runtimeKind: harness), size: size)
            }
            Text(thinkingName.map { "\(modelName) \($0)" } ?? modelName)
                .lineLimit(1)
        }
        .help("\(harnessName) · \(modelName)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(harnessName), \(thinkingName.map { "\(modelName) \($0)" } ?? modelName)")
    }
}
