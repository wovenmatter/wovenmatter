import XCTest

/// A fresh install with no machine connected: the app opens on Home, the
/// three tabs are there, switch, and each stands on its own without a Mac.
/// The Inbox says it has no chats yet, and a page opened from Home keeps the
/// bottom bar. A new Quick Chat fills the screen without the bar, says what
/// it needs, and back returns to Home with the bar.
@MainActor
final class MobileShellUITests: XCTestCase {
    func testFreshInstallShowsHomeTabsAndChatPage() {
        let app = XCUIApplication()
        app.launch()
        let any = app.descendants(matching: .any)

        XCTAssertTrue(any["home-new-chat"].waitForExistence(timeout: 10), "Opens on Home")
        XCTAssertTrue(app.buttons["tab-home"].isSelected)
        XCTAssertTrue(any["folders-connect-mac"].exists)

        let pages = ["bots": "bots-empty-state", "inbox": "inbox-new-chat", "home": "home-new-chat"]
        for tab in ["bots", "inbox", "home"] {
            let button = app.buttons["tab-\(tab)"]
            XCTAssertTrue(button.exists, "tab-\(tab)")
            button.tap()
            XCTAssertTrue(button.isSelected, "tab-\(tab) selected")
            XCTAssertTrue(any[pages[tab]!].waitForExistence(timeout: 5), "\(tab) shows \(pages[tab]!)")
            XCTAssertTrue(any[pages[tab]!].isHittable, "\(tab) shows \(pages[tab]!) in front")
        }

        app.buttons["tab-inbox"].tap()
        XCTAssertTrue(any["inbox-empty-no-chats"].waitForExistence(timeout: 5), "The Inbox says it has no chats yet")
        app.buttons["tab-home"].tap()

        // A page opened from Home keeps the bar, and back returns to Home.
        any["home-usage"].tap()
        XCTAssertTrue(any["usage-page"].waitForExistence(timeout: 5), "Usage opens from Home")
        XCTAssertTrue(app.buttons["tab-home"].exists, "Usage keeps the bar")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(any["home-new-chat"].waitForExistence(timeout: 5), "Back returns to Home")

        // New Chat's menu: Quick Chat first.
        any["home-new-chat"].tap()
        let quickChat = app.buttons["new-chat-quick-chat"]
        XCTAssertTrue(quickChat.waitForExistence(timeout: 5), "New Chat's menu offers Quick Chat")
        quickChat.tap()

        XCTAssertTrue(any["chat-empty-state"].waitForExistence(timeout: 5))
        XCTAssertTrue(any["chat-composer"].exists)
        XCTAssertTrue(any["quick-chat-setup"].waitForExistence(timeout: 10), "Quick Chat's sign-in notice")
        XCTAssertTrue(app.buttons["tab-home"].waitForNonExistence(timeout: 5), "The chat page hides the bar")

        let back = app.buttons["detail-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 5), "Back brings the bar back")
        XCTAssertTrue(app.buttons["tab-home"].isSelected)
        XCTAssertTrue(any["home-new-chat"].isHittable, "Back returns to Home")
    }
}
