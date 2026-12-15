import AppKit

/// AppKit keeps the insertion point when a click lands on a view that
/// doesn't take the keyboard. Resign before dispatching that click so
/// another control can take focus normally, even in a sheet or popover.
@MainActor enum TextInputFocus {
    static func handleMouseDown(_ event: NSEvent) -> NSEvent {
        guard let window = event.window, !(window is NSSavePanel),
              let editor = window.firstResponder as? NSTextView, editor.isEditable,
              // The composer includes its completion picker in its click boundary.
              !(editor is ComposerNativeTextView),
              let content = window.contentView, let parent = content.superview
        else { return event }

        let input: NSView
        if editor.isFieldEditor {
            // Single-line and secure fields borrow the window's field editor.
            guard let field = editor.delegate as? NSTextField else { return event }
            input = field
        } else if let scroll = editor.enclosingScrollView, scroll.documentView === editor {
            // Include the editor's own scrollers, never the surrounding form.
            input = scroll
        } else {
            input = editor
        }

        let point = parent.convert(event.locationInWindow, from: nil)
        if content.hitTest(point)?.isDescendant(of: input) != true {
            window.makeFirstResponder(nil)
        }
        return event
    }
}
