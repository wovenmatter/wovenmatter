import UIKit
import XCTest

/// A fresh install with no machine connected: the app opens on Home, the
/// five tabs are there, switch, and each stands on its own without a Mac.
/// The Inbox says it has no chats yet, Settings has its own stack,
/// and a page opened from Home or the Library keeps the bottom bar. A new chat fills the screen without the bar, says what
/// it needs, and back returns to Home with the bar.
@MainActor
final class MobileShellUITests: XCTestCase {
    func testColdLinkWaitsForConfirmation() throws {
        let app = XCUIApplication()
        app.terminate()
        app.open(try XCTUnwrap(URL(string: "wovenmatter-dev://connect/000-0AK")))
        let field = app.textFields["connect-code"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, "000-0AK")
        let any = app.descendants(matching: .any)
        XCTAssertTrue(any["connect-submit"].isEnabled)
        XCTAssertFalse(any["connect-status"].exists)
    }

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

    func testUsageSwitchesBetweenAnalyticsAndLimitsWithoutAMachine() {
        let app = XCUIApplication()
        app.launch()
        let usage = app.buttons["tab-usage"]
        XCTAssertTrue(usage.waitForExistence(timeout: 10))
        usage.tap()
        let analytics = app.buttons["Analytics"]
        let limits = app.buttons["Limits"]
        XCTAssertTrue(analytics.waitForExistence(timeout: 5))
        analytics.tap()
        let total = app.descendants(matching: .any)["usage-total"]
        XCTAssertTrue(total.waitForExistence(timeout: 10))
        limits.tap()
        let connect = app.buttons["usage-limits-connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertTrue(limits.isSelected)
        XCTAssertFalse(total.exists)
        connect.tap()
        XCTAssertTrue(app.textFields["connect-code"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        analytics.tap()
        XCTAssertTrue(total.waitForExistence(timeout: 5))
        XCTAssertTrue(analytics.isSelected)
        XCTAssertFalse(connect.exists)
    }

    func testVaultKeepsLinksAndStartsAnUnsentChat() {
        let app = XCUIApplication()
        let any = app.descendants(matching: .any)
        func openVault() {
            app.launch()
            XCTAssertTrue(app.buttons["tab-library"].waitForExistence(timeout: 10))
            app.buttons["tab-library"].tap()
            any["library-vault"].tap()
            XCTAssertTrue(app.navigationBars["Vault"].waitForExistence(timeout: 5))
        }

        openVault()
        let address = app.textFields["vault-address"]
        address.tap()
        address.typeText("https://swift.org/blog/")
        any["vault-save"].tap()
        let link = any["vault-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        app.terminate()
        openVault()
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        let search = app.textFields["Search Vault"]
        search.tap()
        search.typeText("missing")
        XCTAssertTrue(link.waitForNonExistence(timeout: 5))
        app.buttons["Clear"].tap()
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        app.buttons["Ask agent"].tap()
        XCTAssertTrue(any["chat-composer"].waitForExistence(timeout: 5))
        XCTAssertTrue(any["chat-empty-state"].exists)
        app.buttons["chat-tools"].tap()
        XCTAssertTrue(app.switches["Vault"].waitForExistence(timeout: 5))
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

    func testProjectOnThisPhoneOpensInTheOrdinaryChatComposer() {
        let app = XCUIApplication()
        app.launch()
        let any = app.descendants(matching: .any)
        let name = "Travel " + String(UUID().uuidString.prefix(6))
        XCTAssertTrue(any["home-new-project"].waitForExistence(timeout: 10))
        any["home-new-project"].tap()
        let field = app.textFields["home-new-project-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
        XCTAssertFalse(any["home-new-project-mode"].exists)
        any["home-new-project-create"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        any["home-new-chat"].tap()
        XCTAssertTrue(app.buttons[name].waitForExistence(timeout: 5))
        app.buttons[name].tap()
        let project = any["new-chat-project"]
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        XCTAssertEqual(project.value as? String, name)
        XCTAssertTrue(any["chat-composer"].exists)
        project.tap()
        app.buttons["No project"].tap()
        XCTAssertEqual(project.value as? String, "No project")
    }

    func testFreshInstallShowsHomeTabsAndChatPage() {
        let app = XCUIApplication()
        app.launch()
        let any = app.descendants(matching: .any)

        XCTAssertTrue(any["home-new-chat"].waitForExistence(timeout: 10), "Opens on Home")
        XCTAssertTrue(app.buttons["tab-home"].isSelected)
        XCTAssertTrue(any["home-connect-mac"].exists)

        XCTAssertFalse(any["home-settings"].exists)
        let tabs = ["settings", "usage", "home", "library", "inbox"]
        let frames = tabs.map { app.buttons["tab-\($0)"].frame }
        for frame in frames {
            XCTAssertGreaterThanOrEqual(frame.height, 44)
            XCTAssertGreaterThanOrEqual(frame.width, 44)
            XCTAssertTrue(app.frame.contains(frame))
        }
        let sidebar = UIDevice.current.userInterfaceIdiom == .pad && app.frame.width >= 768
        for (first, next) in zip(frames, frames.dropFirst()) {
            if sidebar {
                XCTAssertLessThanOrEqual(first.maxY, next.minY + 1, "Settings, Usage, Home, Library, Inbox")
            } else {
                XCTAssertLessThanOrEqual(first.maxX, next.minX + 1, "Settings, Usage, Home, Library, Inbox")
            }
        }
        if sidebar {
            XCTAssertLessThan(frames[2].maxX, app.frame.midX, "The sidebar stays on the leading edge")
        } else {
            XCTAssertEqual(frames[2].midX, app.frame.midX, accuracy: 1, "Home is centred")
        }
        let pages = ["settings": "settings-general", "usage": "usage-refresh", "home": "home-new-chat",
                     "library": "library-scheduled-tasks", "inbox": "inbox-new-chat"]
        for tab in tabs {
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
        any["home-channels"].tap()
        XCTAssertTrue(any["channels-empty-state"].waitForExistence(timeout: 5), "Channels opens from Home")
        XCTAssertTrue(app.buttons["tab-home"].exists, "Channels keeps the bar")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(any["home-channels"].waitForExistence(timeout: 5), "Back returns to Home")

        // Settings keeps its page across tabs. Reselecting Settings returns to its list.
        let settings = app.buttons["tab-settings"]
        settings.tap()
        XCTAssertTrue(any["settings-general"].waitForExistence(timeout: 5))
        XCTAssertTrue(any["settings-privacy"].exists)
        XCTAssertTrue(any["settings-support"].exists)
        any["settings-general"].tap()
        XCTAssertTrue(app.navigationBars["General"].waitForExistence(timeout: 5))
        app.buttons["tab-home"].tap()
        XCTAssertTrue(any["home-new-chat"].isHittable)
        settings.tap()
        XCTAssertTrue(app.navigationBars["General"].waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(any["settings-general"].waitForExistence(timeout: 5))
        XCTAssertTrue(any["settings-general"].isHittable)

        // The Library holds Scheduled Tasks, which opens on its stack.
        app.buttons["tab-library"].tap()
        any["library-scheduled-tasks"].tap()
        XCTAssertTrue(app.navigationBars["Scheduled Tasks"].waitForExistence(timeout: 5), "Scheduled Tasks opens from the Library")
        XCTAssertTrue(app.buttons["tab-library"].exists, "Scheduled Tasks keeps the bar")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(any["library-scheduled-tasks"].waitForExistence(timeout: 5), "Back returns to the Library")
        app.buttons["tab-home"].tap()

        // Start in no project, then choose where to run the chat.
        any["home-new-chat"].tap()
        let noProject = app.buttons["new-chat-no-project"]
        XCTAssertTrue(noProject.waitForExistence(timeout: 5), "New Chat's menu offers No project")
        noProject.tap()

        XCTAssertTrue(any["chat-empty-state"].waitForExistence(timeout: 5))
        XCTAssertTrue(any["chat-composer"].exists)
        XCTAssertTrue(any["new-chat-project"].exists)
        XCTAssertTrue(any["pi-durable-setup"].waitForExistence(timeout: 10), "Pi Durable's sign-in notice")
        if sidebar {
            XCTAssertTrue(app.buttons["tab-home"].isHittable, "The chat page keeps the sidebar")
        } else {
            XCTAssertTrue(app.buttons["tab-home"].waitForNonExistence(timeout: 5), "The chat page hides the bar")
        }

        let back = app.buttons["detail-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 5), "Back brings the bar back")
        XCTAssertTrue(app.buttons["tab-home"].isSelected)
        XCTAssertTrue(any["home-new-chat"].isHittable, "Back returns to Home")
    }
}
