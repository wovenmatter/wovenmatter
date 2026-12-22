import SwiftUI
#if os(iOS)
import UIKit
#endif

// Compiled by both apps. Keep icons, tokens and reusable controls here;
// desktop window/sidebar behavior remains in DesktopDesign.swift.

/// Lucide template vectors, from the release `docs/assets/lucide-provenance.json`
/// records. The suffix records the stroke width. `scripts/lucide-icons.py`
/// writes the asset of each one named here and of each channel icon.
struct LucideGlyph: Hashable, Sendable {
    let rawValue: String

    private init(_ name: String, stroke: String = "s15") {
        rawValue = "lucide-\(name)-\(stroke)"
    }

    /// One of `ChannelIcon.all`, by its Lucide name.
    init(channelIcon name: String) {
        self.init(name)
    }

    static let house = Self("house")
    static let squarePen = Self("square-pen")
    static let fileText = Self("file-text")
    static let filePenLine = Self("file-pen-line")
    static let textPen = Self("text-pen")
    static let calendarClock = Self("calendar-clock")
    static let libraryBig = Self("library-big")
    static let database = Self("database")
    static let barChart = Self("bar-chart-3")
    static let chartLine = Self("chart-line")
    static let settings = Self("settings")
    static let plug = Self("plug")
    static let plus = Self("plus")
    static let folderOpen = Self("folder-open")
    static let folder = Self("folder")
    static let trash = Self("trash-2")
    static let messageSquare = Self("message-square")
    static let keyRound = Self("key-round")
    static let shieldCheck = Self("shield-check")
    static let brain = Self("brain")
    static let monitor = Self("monitor")
    static let smartphone = Self("smartphone")
    static let tablet = Self("tablet")
    static let circleUser = Self("circle-user")
    static let userRound = Self("user-round")
    static let bot = Self("bot")
    static let cpu = Self("cpu")
    static let terminal = Self("terminal")
    static let briefcase = Self("briefcase")
    static let compass = Self("compass")
    static let panelTop = Self("panel-top")
    static let panelsTopLeft = Self("panels-top-left")
    static let globe = Self("globe")
    static let circleArrowUp = Self("circle-arrow-up")
    static let container = Self("container")
    static let flame = Self("flame")
    static let rocket = Self("rocket")
    static let sparkles = Self("sparkles")
    static let pin = Self("pin")
    static let upload = Self("upload")
    static let mic = Self("mic")
    static let check = Self("check")
    static let inbox = Self("inbox")

    static let close = Self("x", stroke: "s175")
    static let chevronDown = Self("chevron-down", stroke: "s175")
    static let chevronsLeft = Self("chevrons-left", stroke: "s175")
    static let arrowLeft = Self("arrow-left", stroke: "s175")
    static let arrowRight = Self("arrow-right", stroke: "s175")
    static let arrowLeftRight = Self("arrow-left-right", stroke: "s175")
    static let panelLeftOpen = Self("panel-left-open", stroke: "s175")
    static let panelRightOpen = Self("panel-right-open", stroke: "s175")
    static let panelLeftClose = Self("panel-left-close", stroke: "s175")
    static let rotate = Self("rotate-ccw", stroke: "s175")
    static let calendarClockControl = Self("calendar-clock", stroke: "s175")
    static let libraryBigControl = Self("library-big", stroke: "s175")
    static let alertTriangle = Self("triangle-alert", stroke: "s175")

    static let listFilter = Self("list-filter", stroke: "s20")
    static let searchControl = Self("search", stroke: "s20")
    static let alertCircle = Self("circle-alert", stroke: "s20")
    static let circleCheck = Self("circle-check", stroke: "s20")
    static let gitBranch = Self("git-branch")
    static let gitPullRequest = Self("git-pull-request")
    static let messageSquareReply = Self("message-square-reply")
    static let copy = Self("copy")
    static let columns = Self("columns-2", stroke: "s175")
    static let maximize = Self("maximize-2", stroke: "s175")
    static let externalLink = Self("external-link", stroke: "s175")
    static let arrowUp = Self("arrow-up", stroke: "s25")
    static let arrowDown = Self("arrow-down", stroke: "s25")

    static let leftCollapse = Self(rawValue: "sidebar-left-collapse-s15")
    static let rightCollapse = Self(rawValue: "sidebar-right-collapse-s15")

    private init(rawValue: String) {
        self.rawValue = rawValue
    }
}

struct LucideIcon: View {
    let glyph: LucideGlyph
    var size: CGFloat

    var body: some View {
        Image(glyph.rawValue)
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

enum HarnessLogo: String, CaseIterable, Sendable {
    case defaultAgent
    case codex
    case claude
    case grok
    case openCode

    static func resolve(
        harnessIdentifier: String
    ) -> HarnessLogo? {
        let identity = harnessIdentifier
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
        return switch identity {
        // An iPhone's on-device Pi Durable runtime reports itself as `pi`.
        case "defaultagent", "wovendefaultagent", "pidurable": .defaultAgent
        case "codex", "codexcli", "openaicodex": .codex
        case "claude", "claudecode", "claudeai": .claude
        case "grok", "grokbuild": .grok
        case "opencode", "opencodeai": .openCode
        default: nil
        }
    }

    var assetName: String {
        switch self {
        case .codex: "harness-codex"
        case .claude: "harness-claude"
        case .grok: "harness-grok"
        case .defaultAgent: PiDurableLogoStyle.defaultStyle.assetName
        case .openCode: "harness-opencode"
        }
    }
}

protocol AgentLogoStyle: RawRepresentable, CaseIterable, Hashable, Sendable where RawValue == String {
    static var settingKey: String { get }
    static var defaultStyle: Self { get }
    var displayName: String { get }
}

enum CodexLogoStyle: String, AgentLogoStyle {
    case cloud
    case openAIMark

    static let settingKey = "mac.agentLogo.codex"
    static let defaultStyle = CodexLogoStyle.cloud

    var assetName: String {
        switch self {
        case .cloud: "harness-codex"
        case .openAIMark: "harness-openai"
        }
    }

    var displayName: String {
        switch self {
        case .cloud: "Codex Cloud"
        case .openAIMark: "ChatGPT"
        }
    }

    var usesTemplateRendering: Bool {
        self == .openAIMark
    }
}

enum PiDurableLogoStyle: String, AgentLogoStyle {
    case color
    case monochrome

    static let settingKey = "mac.agentLogo.piDurable"
    static let defaultStyle = PiDurableLogoStyle.color

    var assetName: String {
        switch self {
        case .color: "harness-pi-primary"
        case .monochrome: "harness-pi"
        }
    }

    var displayName: String {
        switch self {
        case .color: "Color"
        case .monochrome: "Black and White"
        }
    }
}

struct HarnessLogoIcon: View {
    let logo: HarnessLogo
    var size: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(SettingsStore.self) private var settings: SettingsStore?

    private var codexLogoStyle: CodexLogoStyle {
        settings?.logoStyle(CodexLogoStyle.self) ?? .defaultStyle
    }

    private var assetName: String {
        switch logo {
        case .codex: codexLogoStyle.assetName
        case .defaultAgent: (settings?.logoStyle(PiDurableLogoStyle.self) ?? .defaultStyle).assetName
        default: logo.assetName
        }
    }

    private var usesTemplateRendering: Bool {
        // The original monochrome marks need a contrasting tint on dark surfaces.
        if colorScheme == .dark && logo == .grok { return true }
        return logo == .codex && codexLogoStyle.usesTemplateRendering
    }

    var body: some View {
        logoImage
            .frame(width: size, height: size)
            .foregroundStyle(WovenPalette.foreground)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var logoImage: some View {
        let renderingMode: Image.TemplateRenderingMode = usesTemplateRendering ? .template : .original
        #if os(macOS)
        // A whole number of points lands on whole pixels; 11.5 would blur.
        if let image = HarnessLogoImages.image(named: assetName, side: size.rounded()) {
            Image(nsImage: image).renderingMode(renderingMode)
        }
        #else
        Image(assetName).renderingMode(renderingMode).interpolation(.high).resizable().scaledToFit()
        #endif
    }
}

#if os(macOS)
/// Harness logos drawn by AppKit at the size they show, for the scale of
/// each screen they land on, from the logo's vector. As a resizable asset
/// image, the Codex Cloud bitmap was shrunk on the GPU, which samples instead
/// of averaging, and the Pi badges' edges came out harder: both looked jagged
/// at row sizes, worst on 1x displays.
@MainActor
enum HarnessLogoImages {
    private static var cache: [String: NSImage] = [:]

    static func image(named name: String, side: CGFloat) -> NSImage? {
        let key = "\(name) \(side)"
        if let image = cache[key] { return image }
        guard let source = NSImage(named: name) else { return nil }
        // The catalog also keeps bitmaps of each SVG at its own size. Drawn
        // from those, a small mark shifts and smears; the vector does not.
        let vector = source.representations.first { $0.pixelsWide == NSImageRepMatchesDevice }
        let natural = vector?.size ?? source.size
        guard natural.width > 0, natural.height > 0 else { return nil }
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            // Fit the logo in the square, as scaledToFit does.
            let scale = min(bounds.width / natural.width, bounds.height / natural.height)
            let size = NSSize(width: natural.width * scale, height: natural.height * scale)
            let frame = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                               width: size.width, height: size.height)
            NSGraphicsContext.current?.imageInterpolation = .high
            if let vector { vector.draw(in: frame) } else { source.draw(in: frame) }
            return true
        }
        cache[key] = image
        return image
    }
}
#endif

enum WovenTheme: String, CaseIterable, Identifiable {
    case light
    case green
    case cognac
    case neutralDark
    case dark // Preserve the original Dark preference.
    case darkCognac

    static let storageKey = "wovenmatter.theme"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: "Light"
        case .green: "Green"
        case .cognac: "Cognac"
        case .neutralDark: "Dark"
        case .dark: "Dark Green"
        case .darkCognac: "Dark Cognac"
        }
    }

    var colorScheme: ColorScheme {
        switch self {
        case .light, .green, .cognac: .light
        case .neutralDark, .dark, .darkCognac: .dark
        }
    }

    var palette: WovenPalette {
        switch self {
        case .light:
            solid(workspace: 0xFCFCFD, rail: 0xF3F4F5, surface: 0xFFFFFF,
                  border: 0xE1E3E5, accent: 0x004225, tint: 0x202124)
        case .neutralDark:
            solid(workspace: 0x060607, rail: 0x111113, surface: 0x19191C,
                  border: 0x2C2C30, accent: WovenColors.darkGreen, tint: 0xFFFFFF)
        case .darkCognac:
            solid(workspace: 0x1C1918, rail: 0x282220, surface: 0x322B28,
                  border: 0x493C35, accent: WovenColors.darkCognac, tint: WovenColors.darkCognac)
        case .green:
            WovenPalette(
                surface: .white,
                workspaceHex: 0xFFFFFF,
                railFill: .hex(0x004225, opacity: 0.10),
                railRim: .hex(0xFFFFFF, opacity: 0.48),
                railInnerLight: .hex(0xFFFFFF, opacity: 0.10),
                railEdge: .hex(0x002A18, opacity: 0.06),
                railHoverRim: .hex(0xFFFFFF, opacity: 0.64),
                railHoverInner: .hex(0xFFFFFF, opacity: 0.14),
                railReducedFill: .hex(0xE4ECE8),
                themeAccent: .hex(0x004225),
                themeWhisper: .hex(0x004225, opacity: 0.05),
                themeSoft: .hex(0x004225, opacity: 0.10),
                themeStrong: .hex(0x004225, opacity: 0.30),
                themeRing: .hex(0x004225, opacity: 0.42),
                border: .hex(0x004225, opacity: 0.11),
                input: .hex(0x004225, opacity: 0.09)
            )
        case .cognac:
            WovenPalette(
                surface: .white,
                workspaceHex: 0xF7F6F3,
                railFill: .hex(0xFFFFFF, opacity: 0.88),
                railRim: .clear,
                railInnerLight: .hex(0xFFFFFF, opacity: 0.72),
                railEdge: .clear,
                railHoverRim: .clear,
                railHoverInner: .hex(0xFFFFFF, opacity: 0.88),
                railReducedFill: .hex(0xFFFFFF),
                themeAccent: .hex(0x9A5A2A),
                themeWhisper: .hex(0x9A5A2A, opacity: 0.05),
                themeSoft: .hex(0x9A5A2A, opacity: 0.07),
                themeStrong: .hex(0x9A5A2A, opacity: 0.11),
                themeRing: .hex(0x9A5A2A, opacity: 0.35),
                border: .hex(0x9A5A2A, opacity: 0.10),
                input: .hex(0x9A5A2A, opacity: 0.08)
            )
        case .dark:
            solid(workspace: WovenColors.darkWorkspace, rail: WovenColors.darkRail,
                  surface: WovenColors.darkSurface, border: 0x3B443B, hover: 0x526553,
                  accent: WovenColors.darkGreen, tint: WovenColors.darkGreen)
        }
    }

    private func solid(workspace: UInt32, rail: UInt32, surface: UInt32,
                       border: UInt32, hover: UInt32? = nil,
                       accent: UInt32, tint: UInt32) -> WovenPalette {
        let dark = colorScheme == .dark
        return WovenPalette(
            surface: .hex(surface),
            workspaceHex: workspace,
            railFill: .hex(rail),
            railRim: .hex(border, opacity: 0.65),
            railInnerLight: .clear,
            railEdge: .clear,
            railHoverRim: .hex(hover ?? accent, opacity: hover == nil ? 0.32 : 0.75),
            railHoverInner: .clear,
            railReducedFill: .hex(rail),
            themeAccent: .hex(accent),
            themeWhisper: .hex(tint, opacity: 0.05),
            themeSoft: .hex(tint, opacity: 0.10),
            themeStrong: .hex(tint, opacity: dark ? 0.18 : 0.13),
            themeRing: .hex(accent, opacity: 0.42),
            border: .hex(border),
            input: dark ? .hex(surface) : .hex(tint, opacity: 0.09)
        )
    }
}

struct WovenPalette {
    static let foreground = Color(wovenColor: WovenColors.foreground)
    static let mutedForeground = Color(wovenColor: WovenColors.mutedForeground)
    static let primary = Color(wovenColor: WovenColors.primary)
    static let primaryFill = Color(wovenColor: WovenColors.primaryFill)
    static let primaryForeground = Color(wovenColor: WovenColors.primaryForeground)
    static let background = Color(wovenColor: WovenColors.background)

    static let muted = primary.opacity(0.07)
    static let success = Color(wovenColor: WovenColors.success)
    static let warning = Color(wovenColor: WovenColors.warning)
    static let danger = Color(wovenColor: WovenColors.danger)
    /// A merged pull request, as GitHub colors one.
    static let merged = Color.adaptiveHex(0x8250DF, dark: 0xA371F7)
    // Fixed provider series for Usage. These were checked for separation against each
    // theme's workspace surface; rows and tooltips also name each provider.
    static let usageGreen = Color.adaptiveHex(0x0D8F5A, dark: 0x45AB7F)
    static let usageOrange = Color.adaptiveHex(0xC46B3C, dark: 0xD98852)
    static let usageTeal = Color.adaptiveHex(0x0B93A8, dark: 0x36A9B4)
    static let usageBlue = Color.adaptiveHex(0x4D69D8, dark: 0x6F86E2)
    static let usagePurple = Color.adaptiveHex(0x8E2F9E, dark: 0xDDA0E4)
    static let usagePink = Color.adaptiveHex(0xE05D8B, dark: 0xE8789F)
    static let usageUnknown = Color.adaptiveHex(0x8A8F98, dark: 0xB0B5BE)

    let surface: Color
    let workspaceHex: UInt32
    var workspace: Color { .hex(workspaceHex) }
    let railFill: Color
    let railRim: Color
    let railInnerLight: Color
    let railEdge: Color
    let railHoverRim: Color
    let railHoverInner: Color
    let railReducedFill: Color
    let themeAccent: Color
    let themeWhisper: Color
    let themeSoft: Color
    let themeStrong: Color
    let themeRing: Color
    let border: Color
    let input: Color
}

enum WovenMetrics {
    static let windowMinimumWidth: CGFloat = 760
    static let desktopBreakpoint: CGFloat = 904
    static let splitBreakpoint: CGFloat = 800
    static let railWidth: CGFloat = 256
    static let workspaceMinimumWidth: CGFloat = 360
    static let chatMinimumWidth: CGFloat = 420
    static let assetPaneMinimumWidth: CGFloat = 360
    static let separatorWidth: CGFloat = 12
    static let shellInset: CGFloat = 8
    static let assetToolbarControlWidth: CGFloat = 28
    static let assetToolbarControlHeight: CGFloat = 30
    static let assetToolbarVerticalPadding: CGFloat = 2
    /// The workspace's floating header buttons: the tallest one, and its inset.
    static let floatingControlSize: CGFloat = 36
    static let floatingControlInset: CGFloat = 12
    static let shellGap: CGFloat = 8
    static let windowAlignedSurfaceMinimumRadius: CGFloat = 12
    static let cardRadius: CGFloat = 14
    static let controlRadius: CGFloat = 10
    static let composerRadius: CGFloat = 18
    static let rowHeight: CGFloat = 28
    static let defaultChatWidthPercent: CGFloat = 58
    static let minimumChatWidthPercent: CGFloat = 20
    static let maximumChatWidthPercent: CGFloat = 80
}

private struct SidebarForegroundKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

private struct WovenThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue = WovenTheme.green
}

extension EnvironmentValues {
    var sidebarForeground: Color? {
        get { self[SidebarForegroundKey.self] }
        set { self[SidebarForegroundKey.self] = newValue }
    }

    var wovenTheme: WovenTheme {
        get { self[WovenThemeEnvironmentKey.self] }
        set { self[WovenThemeEnvironmentKey.self] = newValue }
    }
}

extension Color {
    static func hex(_ value: UInt32, opacity: Double = 1) -> Color {
        Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: opacity
        )
    }
}

private struct QuietTextInputModifier: ViewModifier {
    @Environment(\.wovenTheme) private var theme
    let font: Font

    func body(content: Content) -> some View {
        content
            .plainTextInput()
            .font(font)
            .foregroundStyle(WovenPalette.foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(theme.palette.input, in: RoundedRectangle(cornerRadius: WovenMetrics.controlRadius))
            .overlay {
                RoundedRectangle(cornerRadius: WovenMetrics.controlRadius)
                    .stroke(theme.palette.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

/// Quiet single-line inputs use the same surface as sidebar search. Keep native
/// editing/keyboard behavior without the platform's rounded-border focus ring.
struct WovenInputModifier: ViewModifier {
    @Environment(\.wovenTheme) private var theme
    func body(content: Content) -> some View {
        content
            .plainTextInput()
            .font(WovenControlMetrics.inputFont)
            .foregroundStyle(WovenPalette.foreground)
            .padding(.horizontal, 12)
            .frame(minHeight: WovenControlMetrics.searchHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.palette.themeWhisper)
            .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
    }
}

extension View {
    /// Apply only to the input, so nearby buttons keep keyboard focus feedback.
    func plainTextInput() -> some View {
        textFieldStyle(.plain)
            .textEditorStyle(.plain)
            .focusEffectDisabled()
    }

    func quietTextInput(font: Font = .system(size: 13)) -> some View {
        modifier(QuietTextInputModifier(font: font))
    }

    func wovenInput() -> some View { modifier(WovenInputModifier()) }
}

/// The mark beside a one-of-several choice: an empty ring, filled solid when chosen.
struct WovenRadioMark: View {
    let selected: Bool
    var size: CGFloat = 14

    var body: some View {
        Group {
            if selected {
                Circle().fill(WovenPalette.primary)
            } else {
                Circle().strokeBorder(WovenPalette.mutedForeground, lineWidth: 1.5)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct WovenSearchField: View {
    @Environment(\.wovenTheme) private var theme
    @Environment(\.sidebarForeground) private var sidebarForeground
    @Binding var text: String
    let prompt: String
    /// A smaller field for dense filter columns.
    var compact = false
    var focus: FocusState<Bool>.Binding?

    var body: some View {
        HStack(spacing: compact ? 6 : 8) {
            LucideIcon(glyph: .searchControl, size: compact ? 12 : 14)
                .foregroundStyle(sidebarForeground ?? WovenPalette.mutedForeground)
            let field = TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(sidebarForeground ?? Color.secondary))
                .plainTextInput()
                .font(compact ? .system(size: 12) : WovenControlMetrics.inputFont)
                .foregroundStyle(WovenPalette.foreground)
            if let focus { field.focused(focus) } else { field }
            if !text.isEmpty {
                Button("Clear") { text = "" }
                    .buttonStyle(.plain)
                    .font(WovenControlMetrics.clearFont)
                    .frame(minHeight: WovenControlMetrics.clearHeight)
                    .foregroundStyle(sidebarForeground ?? WovenPalette.mutedForeground)
            }
        }
        .padding(.horizontal, compact ? 8 : 12)
        .frame(minHeight: compact ? 28 : WovenControlMetrics.searchHeight)
        .frame(maxWidth: .infinity)
        .background(theme.palette.themeWhisper)
        .clipShape(
            RoundedRectangle(
                cornerRadius: WovenMetrics.controlRadius,
                style: .continuous
            )
        )
    }
}

struct WovenPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(WovenControlMetrics.buttonFont)
            .foregroundStyle(WovenPalette.primaryForeground)
            .padding(.horizontal, 14)
            .frame(minHeight: WovenControlMetrics.minimumHeight)
            .background(
                WovenPalette.primaryFill.opacity(
                    configuration.isPressed ? 0.78 : (isEnabled && isHovering ? 0.9 : 1)
                )
            )
            .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { isHovering = $0 }
    }
}

struct WovenQuietButtonStyle: ButtonStyle {
    @Environment(\.wovenTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(WovenControlMetrics.buttonFont)
            .foregroundStyle(WovenPalette.foreground)
            .padding(.horizontal, 12)
            .frame(minHeight: WovenControlMetrics.minimumHeight)
            .background(
                theme.palette.themeSoft.opacity(
                    configuration.isPressed ? 1 : (isEnabled && isHovering ? 0.72 : 0.5)
                )
            )
            .clipShape(RoundedRectangle(cornerRadius: WovenMetrics.controlRadius, style: .continuous))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { isHovering = $0 }
    }
}

struct WovenSegmentedSelector<Option: Hashable>: View {
    @Environment(\.wovenTheme) private var theme
    @Environment(\.sidebarForeground) private var sidebarForeground
    let options: [Option]
    @Binding var selection: Option
    var accentSelection = false
    /// For the rails: each choice as tall as a sidebar row, the whole as tall as the search field.
    var compact = false
    /// A spoken name when the visible label is abbreviated.
    var accessibilityLabel: ((Option) -> String)?
    let label: (Option) -> String

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selection
                Button {
                    selection = option
                } label: {
                    Text(label(option))
                        .font(WovenControlMetrics.segmentFont)
                        .foregroundStyle(
                            sidebarForeground ?? (isSelected
                                ? (accentSelection ? WovenPalette.primaryForeground : WovenPalette.foreground)
                                : WovenPalette.mutedForeground)
                        )
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: compact ? WovenMetrics.rowHeight : WovenControlMetrics.segmentHeight)
                        #if os(iOS)
                        .contentShape(Rectangle().inset(by: -4))
                        #else
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(WovenSegmentButtonStyle(isSelected: isSelected, accentSelection: accentSelection))
                .accessibilityLabel(accessibilityLabel?(option) ?? label(option))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(compact ? 3 : 4)
        .background(theme.palette.themeWhisper)
        .clipShape(
            RoundedRectangle(
                cornerRadius: WovenMetrics.controlRadius,
                style: .continuous
            )
        )
        .transaction { transaction in
            transaction.animation = nil
        }
    }
}

private struct WovenSegmentButtonStyle: ButtonStyle {
    @Environment(\.wovenTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var isHovering = false

    let isSelected: Bool
    var accentSelection = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: WovenMetrics.controlRadius - 4,
            style: .continuous
        )

        configuration.label
            .background {
                ZStack {
                    shape.fill(
                        isSelected
                            ? (accentSelection ? WovenPalette.primary : theme.palette.surface.opacity(reduceTransparency ? 1 : 0.96))
                            : .clear
                    )
                    shape.fill(interactionColor(isPressed: configuration.isPressed))
                }
            }
            .shadow(
                color: isSelected && isEnabled
                    ? WovenPalette.foreground.opacity(0.06)
                    : .clear,
                radius: 2,
                y: 1
            )
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .opacity(isEnabled ? 1 : 0.42)
            .onHover { isHovering = $0 }
    }

    private func interactionColor(isPressed: Bool) -> Color {
        guard isEnabled else { return .clear }
        if isPressed {
            return theme.palette.themeSoft
        }
        return isHovering ? theme.palette.themeWhisper : .clear
    }
}

struct WovenIconButtonStyle: ButtonStyle {
    @Environment(\.wovenTheme) private var theme
    @Environment(\.sidebarForeground) private var sidebarForeground
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(sidebarForeground ?? WovenPalette.mutedForeground)
            .background(
                isEnabled && (configuration.isPressed || hovered)
                    ? (configuration.isPressed ? theme.palette.themeSoft : theme.palette.themeWhisper)
                    : .clear
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { hovered = $0 }
    }
}

/// Compact native switches share the app's forest-green action color.
/// Keeping the native control preserves keyboard and accessibility behavior.
struct CompactSwitchToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: WovenPalette.primary))
                #if os(macOS)
                .controlSize(.mini)
                .fixedSize()
                .scaleEffect(0.8)
                .frame(width: 28, height: 16)
                #else
                // A 65% switch in a full touch frame.
                .fixedSize()
                .scaleEffect(0.65)
                .frame(width: 44, height: 44)
                #endif
            configuration.label
                .contentShape(Rectangle())
                .onTapGesture { if isEnabled { configuration.isOn.toggle() } }
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

private enum WovenControlMetrics {
    #if os(iOS)
    static let buttonFont = Font.body.weight(.medium)
    static let inputFont = Font.body
    static let clearFont = Font.caption.weight(.medium)
    static let minimumHeight: CGFloat = 44
    static let segmentFont = Font.subheadline.weight(.medium)
    /// Each choice, so the whole selector (with its 4-point inset) is as tall as the search field.
    static let segmentHeight: CGFloat = 36
    static let searchHeight: CGFloat = 44
    static let clearHeight: CGFloat = 44
    #else
    static let buttonFont = Font.system(size: 12.5, weight: .medium)
    static let inputFont = Font.system(size: 13)
    static let clearFont = Font.system(size: 10, weight: .medium)
    static let minimumHeight: CGFloat = 36
    static let segmentFont = Font.system(size: 12, weight: .medium)
    static let segmentHeight: CGFloat = 27
    static let searchHeight: CGFloat = 34
    static let clearHeight: CGFloat = 0
    #endif
}

extension Color {
    init(wovenColor: PlatformColor) {
        #if os(macOS)
        self.init(nsColor: wovenColor)
        #else
        self.init(uiColor: wovenColor)
        #endif
    }

    static func adaptiveHex(_ light: UInt32, dark: UInt32) -> Color {
        Color(wovenColor: WovenColors.adaptive(light: light, dark: dark))
    }
}
