import AppKit
import SwiftUI

/// A text view Find can search: it draws the matches it is given and scrolls
/// one of them into view. Matches are drawn only; they never touch the text.
@MainActor protocol NoteFindable: NSTextView {
    func showFindMatches(_ matches: [NSRange], current: NSRange?)
    func revealFindMatch(_ range: NSRange)
}

/// Find in a note. The note's editor registers its text view, and the matches
/// are drawn there until Find closes.
@MainActor @Observable final class NoteFindSession {
    var isShown = false { didSet { if isShown != oldValue { refresh() } } }
    var query = "" { didSet { if query != oldValue { refresh(reveals: true) } } }
    private(set) var matchCount = 0
    private(set) var currentIndex: Int?

    @ObservationIgnored private weak var view: NoteFindable?
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var matches: [NSRange] = []
    @ObservationIgnored private var refreshScheduled = false
    /// Where the cursor was when Find opened, where a new search starts.
    @ObservationIgnored private var startLocation = 0

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func register(_ view: NoteFindable) {
        guard self.view !== view else { return }
        if let current = self.view { unregister(current) }
        self.view = view
        observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: view.textStorage, queue: nil
        ) { [weak self] _ in
            // Posted on the main thread by the storage the view edits.
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        scheduleRefresh()
    }

    func unregister(_ view: NoteFindable) {
        guard self.view === view else { return }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        self.view = nil
        view.showFindMatches([], current: nil)
        scheduleRefresh()
    }

    /// Opens Find, starting with the selected text when it is a single line.
    func show() {
        if let view, isEditing, let storage = view.textStorage {
            let selection = view.selectedRange()
            startLocation = selection.location
            if selection.length > 0, NSMaxRange(selection) <= storage.length {
                let text = (storage.string as NSString).substring(with: selection)
                if !text.contains(where: \.isNewline) { query = text }
            }
        } else if !isShown {
            startLocation = 0
        }
        isShown = true
    }

    /// Closes Find, leaving the current match selected in the text.
    func close() {
        let match = currentIndex.map { matches[$0] }
        isShown = false
        guard let view else { return }
        view.window?.makeFirstResponder(view)
        guard let match else { return }
        view.setSelectedRange(match)
        view.revealFindMatch(match)
    }

    func next() { move(forward: true) }
    func previous() { move(forward: false) }

    private func move(forward: Bool) {
        guard let view, !matches.isEmpty else { return }
        let index: Int
        if isEditing {
            // Typing in the text and moving on finds from the cursor, selecting the match there.
            let selection = view.selectedRange()
            if forward {
                let isOnMatch = matches.contains(selection)
                index = matches.firstIndex { isOnMatch ? $0.location > selection.location : $0.location >= selection.location } ?? 0
            } else {
                index = matches.lastIndex { $0.location < selection.location } ?? matches.count - 1
            }
            view.setSelectedRange(matches[index])
        } else {
            let current = currentIndex ?? (forward ? -1 : 0)
            index = (current + (forward ? 1 : -1) + matches.count) % matches.count
        }
        currentIndex = index
        view.showFindMatches(matches, current: matches[index])
        view.revealFindMatch(matches[index])
    }

    private func scheduleRefresh() {
        guard isShown, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshScheduled = false
            refresh()
        }
    }

    /// Finds the matches again. The current match stays the same one, or moves
    /// to the next after it; a new search starts from the cursor.
    private func refresh(reveals: Bool = false) {
        let anchor = currentIndex.map { matches[$0].location }
            ?? (isEditing ? view?.selectedRange().location : nil) ?? startLocation
        var found: [NSRange] = []
        if isShown, !query.isEmpty, let view {
            let text = view.string as NSString
            var location = 0
            while location < text.length {
                let range = text.range(of: query, options: .caseInsensitive,
                                       range: NSRange(location: location, length: text.length - location))
                guard range.location != NSNotFound, range.length > 0 else { break }
                found.append(range)
                location = NSMaxRange(range)
            }
        }
        matches = found
        matchCount = found.count
        currentIndex = found.isEmpty ? nil : (found.firstIndex { $0.location >= anchor } ?? 0)
        let current = currentIndex.map { found[$0] }
        view?.showFindMatches(found, current: current)
        if reveals, let current { view?.revealFindMatch(current) }
    }

    /// Whether the cursor is in the note's text.
    private var isEditing: Bool {
        guard let view else { return false }
        return view.window?.firstResponder === view
    }
}

/// The Find row under a note's header.
struct NoteFindBar: View {
    @Bindable var session: NoteFindSession
    let prompt: String
    @FocusState private var fieldFocused: Bool
    let focusRequest: Int

    var body: some View {
        HStack(spacing: 4) {
            WovenSearchField(text: $session.query, prompt: prompt, compact: true, focus: $fieldFocused)
                .frame(maxWidth: 280)
                .onSubmit { session.next() }
            Text(status)
                .font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(WovenPalette.mutedForeground)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .accessibilityHidden(session.query.isEmpty)
            control("Previous match", symbol: "chevron.up") { session.previous() }
                .disabled(session.matchCount == 0)
            control("Next match", symbol: "chevron.down") { session.next() }
                .disabled(session.matchCount == 0)
            control("Close find", symbol: "xmark") { session.close() }
        }
        .onAppear { fieldFocused = true }
        .onChange(of: focusRequest) { _, _ in fieldFocused = true }
        .background {
            Group {
                if fieldFocused {
                    Button("") { session.previous() }.keyboardShortcut(.return, modifiers: .shift)
                    Button("") { session.close() }.keyboardShortcut(.escape, modifiers: [])
                }
            }.hidden().accessibilityHidden(true)
        }
    }

    private var status: String {
        guard !session.query.isEmpty else { return "" }
        guard let index = session.currentIndex else { return "No results" }
        return "\((index + 1).formatted()) of \(session.matchCount.formatted())"
    }

    private func control(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12)).frame(width: 28, height: 28)
        }
        .buttonStyle(WovenIconButtonStyle()).help(title).accessibilityLabel(title)
    }
}
