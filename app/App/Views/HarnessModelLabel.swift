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

extension AgentRunActivity {
    /// The harness and model the subagent it delegated to runs on: the turn's
    /// harness (`ran`), as a harness's own subagent runs on it, and the model
    /// and effort its input names (Claude's `model` and `effort`, Codex's
    /// `model` and `reasoningEffort`); a model alias (`opus`, `haiku`) is
    /// named as the family. One that names none and says "inherit", or names
    /// no agent of its own (Claude's `subagent_type`, other than its general
    /// one), runs on the turn's model, once its prompt has come; an agent of
    /// its own may run on another, so then, as while its input has not come
    /// whole (an abridged call), only the harness is known.
    func workTimelineDelegateStamp(ran: RuntimeStamp?) -> RuntimeStamp? {
        guard workTimelineIsDelegation, let ran else { return nil }
        let harnessOnly = RuntimeStamp(runtime: ran.runtime)
        guard let input = workTimelineInput else { return harnessOnly }
        let effort = ((input["effort"] ?? input["reasoningEffort"]) as? String)?.nonempty
        let named = (input["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let model = named?.nonempty, model != "inherit" {
            let alias = model.allSatisfy(\.isLetter)
            return RuntimeStamp(runtime: ran.runtime, model: model, modelName: alias ? model.capitalized : nil, thinking: effort)
        }
        let agent = (input["subagent_type"] as? String)?.nonempty
        guard named == "inherit" || input["prompt"] is String && (agent == nil || agent == "general-purpose") else {
            return harnessOnly
        }
        return RuntimeStamp(runtime: ran.runtime, model: ran.model, modelName: ran.modelName, thinking: effort)
    }
}
