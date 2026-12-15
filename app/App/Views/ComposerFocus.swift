import AppKit
import OSLog

/// One per composer. Only an explicit action can move the keyboard.
/// AppKit's reports of who has it are for display, never a request to
/// reclaim it on the next SwiftUI update.
@MainActor final class ComposerFocus {
    private weak var editor: NSTextView?
    private var isShown: () -> Bool = { false }
    private var pending: Bool?
    private var lastGeneration: Int?

    func requestOnce(_ generation: Int?) {
        guard let generation, generation != lastGeneration else { return }
        lastGeneration = generation
        request(true)
    }

    func bind(_ editor: NSTextView, isShown: @escaping () -> Bool) {
        if self.editor != nil, self.editor !== editor { pending = nil }
        self.editor = editor
        self.isShown = isShown
    }

    func unbind(_ editor: NSTextView) {
        guard self.editor === editor else { return }
        self.editor = nil
        pending = nil
    }

    func request(_ focused: Bool) {
        let scheduled = pending != nil
        pending = focused
        guard !scheduled else { return }
        DispatchQueue.main.async { [weak self] in self?.apply() }
    }

    private func apply() {
        guard let focused = pending else { return }
        // Consume before entering AppKit, which can synchronously call back.
        pending = nil
        guard let editor, let window = editor.window else { return }
        if focused {
            guard isShown() else { return }
            Self.takeKeyboard(editor, in: window)
        } else if window.firstResponder === editor {
            window.makeFirstResponder(nil)
        }
    }

    // Both panel transfers and explicit requests enter AppKit here. Bound
    // automatic changes even if another source starts issuing fresh requests
    // each turn. Native clicks and key handling never pass through this gate.
    private static let windows = NSMapTable<NSWindow, Burst>.weakToStrongObjects()
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "wovenmatter.desktop",
                                    category: "composer-focus")

    static func takeKeyboard(_ editor: NSTextView, in window: NSWindow) {
        guard editor.window === window, window.firstResponder !== editor,
              !editor.isHiddenOrHasHiddenAncestor, editor.isEditable else { return }
        let burst: Burst
        if let existing = windows.object(forKey: window) {
            burst = existing
        } else {
            burst = Burst()
            windows.setObject(burst, forKey: window)
        }
        let allowed = burst.admit(at: ProcessInfo.processInfo.systemUptime) {
            let source = window.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
            log.fault("Paused automatic composer focus after 20 attempts in one second. Previous responder \(source, privacy: .public)")
        }
        if allowed { window.makeFirstResponder(editor) }
    }

    @MainActor final class Burst {
        private var attempts: [TimeInterval] = []
        private var blockedUntil = -Double.infinity

        func admit(at now: TimeInterval, onBlock: () -> Void = {}) -> Bool {
            // Once tripped, wait for a full second without another attempt.
            if now < blockedUntil {
                blockedUntil = now + 1
                return false
            }
            attempts.removeAll { now - $0 >= 1 }
            guard attempts.count < 20 else {
                blockedUntil = now + 1
                onBlock()
                return false
            }
            attempts.append(now)
            return true
        }
    }
}
