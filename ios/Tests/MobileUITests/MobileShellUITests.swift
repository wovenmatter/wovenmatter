import XCTest

/// A fresh install with no machine connected: the app opens on Home, the
/// four tabs are there, switch, and each stands on its own without a Mac.
/// The Inbox says it has no chats yet, Settings opens from Home's button,
/// and a page opened from Home or the Library keeps the bottom bar. A new Quick Chat fills the screen without the bar, says what
/// it needs, and back returns to Home with the bar.
@MainActor
final class MobileShellUITests: XCTestCase {
    func testConnectOffersScanLinkAndManualAddress() {
        let app = XCUIApplication()
        app.launch()
        let any = app.descendants(matching: .any)
        XCTAssertTrue(any["home-connect-mac"].waitForExistence(timeout: 10))
        any["home-connect-mac"].tap()
        XCTAssertTrue(any["connect-scan"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["connect-code"].exists)
        app.segmentedControls["connect-method"].buttons.element(boundBy: 1).tap()
        let field = app.textFields["connect-address"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("127.0.0.1")
        any["connect-submit"].tap()
        XCTAssertTrue(any["connect-status"].waitForExistence(timeout: 5))
        app.segmentedControls["connect-method"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.textFields["connect-code"].waitForExistence(timeout: 5))
        XCTAssertFalse(any["connect-status"].exists)
        XCTAssertFalse(any["connect-submit"].isEnabled)
    }

    func testLibraryTypesShareTheFilterMenu() {
        let app = XCUIApplication()
        app.launch()
        let any = app.descendants(matching: .any)
        XCTAssertTrue(app.buttons["tab-library"].waitForExistence(timeout: 10))
        app.buttons["tab-library"].tap()
        let filters = any["library-filters"]
        XCTAssertTrue(filters.waitForExistence(timeout: 5))
        XCTAssertFalse(any["library-kind"].exists)

        func choose(_ choice: String, under title: String) {
            filters.tap()
            XCTAssertTrue(app.buttons[title].waitForExistence(timeout: 5))
            app.buttons[title].tap()
            XCTAssertTrue(app.buttons[choice].waitForExistence(timeout: 5))
            app.buttons[choice].tap()
        }

        choose("Links", under: "All types")
        let clear = any["library-clear-filters"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        choose("Images", under: "Links")
        choose("All types", under: "2 types")
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
    }

    func testFreshInstallShowsHomeTabsAndChatPage() {
        let app = XCUIApplication()
        app.launch()
        let any = app.descendants(matching: .any)

        XCTAssertTrue(any["home-new-chat"].waitForExistence(timeout: 10), "Opens on Home")
        XCTAssertTrue(app.buttons["tab-home"].isSelected)
        XCTAssertTrue(any["home-connect-mac"].exists)

        let home = app.buttons["tab-home"].frame
        XCTAssertGreaterThanOrEqual(home.height, 44)
        XCTAssertGreaterThanOrEqual(home.minY - any["home-settings"].frame.maxY, 12,
                                    "The entire Settings button clears the bar's fade")
        let order = ["home", "library", "usage", "inbox"].map { app.buttons["tab-\($0)"].frame.midX }
        XCTAssertEqual(order, order.sorted(), "Home, Library, Usage, Inbox")
        let pages = ["library": "library-databases", "usage": "usage-refresh", "inbox": "inbox-new-chat", "home": "home-new-chat"]
        for tab in ["library", "usage", "inbox", "home"] {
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
        any["home-bots"].tap()
        XCTAssertTrue(any["bots-empty-state"].waitForExistence(timeout: 5), "Bots opens from Home")
        XCTAssertTrue(app.buttons["tab-home"].exists, "Bots keeps the bar")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(any["home-bots"].waitForExistence(timeout: 5), "Back returns to Home")

        // Settings opens from Home's button and keeps the bar.
        any["home-settings"].tap()
        XCTAssertTrue(any["settings-general"].waitForExistence(timeout: 5), "Settings opens from Home")
        XCTAssertTrue(any["settings-privacy"].exists)
        XCTAssertTrue(any["settings-support"].exists)
        XCTAssertTrue(app.buttons["tab-home"].exists, "Settings keeps the bar")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(any["home-settings"].waitForExistence(timeout: 5), "Back returns to Home")

        // The Library holds Databases, which opens on its stack.
        app.buttons["tab-library"].tap()
        any["library-databases"].tap()
        XCTAssertTrue(app.navigationBars["Databases"].waitForExistence(timeout: 5), "Databases opens from the Library")
        XCTAssertTrue(app.buttons["tab-library"].exists, "Databases keeps the bar")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(any["library-scheduled-tasks"].waitForExistence(timeout: 5), "Back returns to the Library")
        app.buttons["tab-home"].tap()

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
