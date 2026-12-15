import SwiftUI

/// The Woven Matter cube, as on the app icon.
struct WovenMark: View {
    let height: CGFloat

    var body: some View {
        Canvas { context, size in
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * size.width, y: y * size.height)
            }
            let top = point(0.5, 0), upperRight = point(1, 0.255), lowerRight = point(1, 0.711)
            let bottom = point(0.5, 1), lowerLeft = point(0, 0.711), upperLeft = point(0, 0.255)
            let center = point(0.5, 0.447)
            func face(_ corners: [CGPoint], _ color: Color) {
                var path = Path()
                path.addLines(corners)
                path.closeSubpath()
                context.fill(path, with: .color(color))
            }
            face([top, upperLeft, lowerLeft, center], Color(red: 0.937, green: 0.961, blue: 0.937))
            face([top, upperRight, lowerRight, center], Color(red: 0.361, green: 0.580, blue: 0.467))
            face([center, lowerRight, bottom, lowerLeft], Color(red: 0, green: 0.369, blue: 0.235))
        }
        .frame(width: height * 0.79, height: height)
        .accessibilityHidden(true)
    }
}

extension HarnessLogo {
    init(runtimeKind: AgentRuntimeKind) {
        switch runtimeKind {
        case .codex: self = .codex
        case .claudeCode: self = .claude
        case .grokBuild: self = .grok
        case .antigravity: self = .antigravity
        case .defaultAgent: self = .defaultAgent
        case .opencode: self = .openCode
        }
    }
}
