import SwiftUI
import UIKit

/// The mark and the name, as the Mac's sidebar heads its list.
struct WovenWordmark: View {
    @ScaledMetric(relativeTo: .title3) private var mark: CGFloat = 23

    var body: some View {
        HStack(spacing: 9) {
            WovenMark(height: mark)
            Text("Woven Matter").font(.title3.weight(.semibold)).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The header every tab's root page starts with: the title, with an optional
/// line beneath it, and its actions at the trailing edge. Home's title is the wordmark.
struct TabRootHeader<Trailing: View>: View {
    var title: String? = nil
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                if let title {
                    Text(title).font(.title3.weight(.semibold)).lineLimit(1)
                } else {
                    WovenWordmark()
                }
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(WovenPalette.mutedForeground).lineLimit(1)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("tab-title")
            Spacer(minLength: 0)
            HStack(spacing: 2) { trailing() }
                .buttonStyle(WovenIconButtonStyle())
                .hoverEffect(.highlight)
        }
        .padding(.leading, 20)
        .padding(.trailing, 12)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }
}

extension View {
    /// A page's title and its actions: the tab's own header, as Home's and the
    /// Inbox's, where the page is a tab's root; the system bar's where it was pushed.
    @ViewBuilder
    func mobilePageTitle<Actions: View>(_ title: String, root: Bool,
                                        @ViewBuilder actions: @escaping () -> Actions) -> some View {
        if root {
            VStack(spacing: 0) {
                TabRootHeader(title: title, trailing: actions)
                self.frame(maxHeight: .infinity)
            }
            .navigationTitle(title)
        } else {
            navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { actions() } }
        }
    }
}

extension TabRootHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

/// The header of a page that fills the screen (a chat, a channel's page, an
/// artifact), as an open session looks: a round back button in the top-left
/// corner, the title in a strong weight with a muted line under it beside
/// the back button, and the page's actions at the trailing edge. The system
/// bar centres its title, so this row stands in for it, and the edge swipe
/// still goes back.
private struct MobileDetailHeader<Actions: View>: ViewModifier {
    let title: String
    let subtitle: String?
    @ViewBuilder var actions: () -> Actions
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            // Named for the back button's history.
            .navigationTitle(title)
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaBar(edge: .top, spacing: 0) { header }
            .background(MobileSwipeBack())
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Circle())
            .accessibilityLabel("Back")
            .accessibilityIdentifier("detail-back")
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.title3.weight(.bold))
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(WovenPalette.mutedForeground)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("detail-title")
            // A page without actions shows no empty group.
            Group(subviews: actions()) { subviews in
                if !subviews.isEmpty {
                    HStack(spacing: 0) { subviews }
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                        .padding(.horizontal, 2)
                        .glassEffect(.regular.interactive(), in: Capsule())
                }
            }
        }
        .foregroundStyle(WovenPalette.foreground)
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }
}

/// Keeps the edge swipe back working while the system bar is hidden: UIKit
/// turns it off with the bar.
private struct MobileSwipeBack: UIViewRepresentable {
    func makeUIView(context: Context) -> SwipeBackView { SwipeBackView() }
    func updateUIView(_ view: SwipeBackView, context: Context) {}

    final class SwipeBackView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            restore()
            // SwiftUI turns the gestures off again as it hides the bar.
            DispatchQueue.main.async { [weak self] in self?.restore() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            restore()
        }

        private func restore() {
            guard window != nil else { return }
            var responder: UIResponder? = self
            while let current = responder, !(current is UINavigationController) { responder = current.next }
            guard let navigation = responder as? UINavigationController else { return }
            // The edge swipe, and the swipe from anywhere on the page.
            for gesture in [navigation.interactivePopGestureRecognizer, navigation.interactiveContentPopGestureRecognizer] {
                guard let gesture else { continue }
                if gesture.delegate !== MobileSwipeBackDelegate.shared {
                    gesture.delegate = MobileSwipeBackDelegate.shared
                    MobileSwipeBackDelegate.shared.navigations.add(navigation)
                }
                gesture.isEnabled = true
            }
        }
    }
}

/// Lets the swipe begin whenever there is a page to go back to.
@MainActor
private final class MobileSwipeBackDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = MobileSwipeBackDelegate()
    let navigations = NSHashTable<UINavigationController>.weakObjects()

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let navigation = navigations.allObjects.first(where: {
            $0.interactivePopGestureRecognizer === gesture || $0.interactiveContentPopGestureRecognizer === gesture
        }) else { return false }
        guard navigation.viewControllers.count > 1 else { return false }
        // The swipe from anywhere goes back only on a rightward pan.
        if let pan = gesture as? UIPanGestureRecognizer, gesture === navigation.interactiveContentPopGestureRecognizer {
            let velocity = pan.velocity(in: pan.view)
            return velocity.x > 0 && abs(velocity.x) > abs(velocity.y)
        }
        return true
    }

    /// The swipe from anywhere leaves content that scrolls sideways (a
    /// Sheet, a code block) to scroll until it is at its leading edge.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard navigations.allObjects.contains(where: { $0.interactiveContentPopGestureRecognizer === gesture }) else { return true }
        var view = touch.view
        while let current = view {
            if let scroll = current as? UIScrollView, scroll.contentSize.width > scroll.bounds.width + 1,
               scroll.contentOffset.x > -scroll.adjustedContentInset.left + 1 {
                return false
            }
            view = current.superview
        }
        return true
    }
}

extension View {
    /// The shared header of a chat, a channel's page or an artifact.
    func mobileDetailHeader<Actions: View>(title: String, subtitle: String?,
                                           @ViewBuilder actions: @escaping () -> Actions) -> some View {
        modifier(MobileDetailHeader(title: title, subtitle: subtitle, actions: actions))
    }

    func mobileDetailHeader(title: String, subtitle: String?) -> some View {
        modifier(MobileDetailHeader(title: title, subtitle: subtitle) { EmptyView() })
    }
}

/// A harness's logo as a native menu's icon.
func harnessImage(_ runtime: AgentRuntimeKind) -> Image {
    Image(HarnessLogo(runtimeKind: runtime).assetName)
}

/// A harness's logo, or a generic chip for a runtime without one.
struct AgentIcon: View {
    let runtime: AgentRuntimeKind?
    var size: CGFloat = 22

    var body: some View {
        if let runtime {
            HarnessLogoIcon(logo: HarnessLogo(runtimeKind: runtime), size: size)
        } else {
            LucideIcon(glyph: .cpu, size: size)
        }
    }
}

// Asset-backed labels, so native menus draw the same Lucide glyphs as rows.
extension Label where Title == Text, Icon == Image {
    init(_ title: String, glyph: LucideGlyph) {
        self.init { Text(title) } icon: { Image(glyph.rawValue) }
    }
}

private struct MobilePageSurface: ViewModifier {
    @Environment(\.wovenTheme) private var theme

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(theme.palette.workspace.ignoresSafeArea())
    }
}

extension View {
    /// A sheet over the tabs, in the app's theme: sheets do not inherit it.
    func sheetTheme(_ theme: WovenTheme) -> some View {
        environment(\.wovenTheme, theme)
            .preferredColorScheme(theme.colorScheme)
            .tint(theme.palette.themeAccent)
    }

    /// A page on the theme's workspace colour.
    func mobilePageSurface() -> some View { modifier(MobilePageSurface()) }
}
