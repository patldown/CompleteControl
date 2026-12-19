//
//  Midi_Set_ListUITests.swift
//  Midi Set ListUITests
//
//  Smoke tests: the app launches on an empty in-memory store (-ui-testing) and the main
//  screens open. They catch crashes and broken navigation, not visual details.
//

import XCTest

final class Midi_Set_ListUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing"]
        app.launch()
        // CI simulators can take well over 10 s to show the first screen; give the tab bar
        // time to appear before any test looks for it, so a slow launch isn't a failure
        _ = app.descendants(matching: .any).matching(identifier: "tab-perform").firstMatch
            .waitForExistence(timeout: 30)
    }

    /// Taps a tab by name. iOS 26's floating tab bar no longer appears as XCUIElement.tabBar
    /// and its items have automation-type mismatches (legacy=Button, modern=Cell). Searching
    /// by identifier avoids type dependencies entirely; the label-based button search is a
    /// fallback for older iOS.
    @MainActor
    private func openTab(_ name: String) {
        let id = "tab-\(name.lowercased().replacingOccurrences(of: " ", with: "-"))"
        let byID = app.descendants(matching: .any).matching(identifier: id).firstMatch
        if byID.waitForExistence(timeout: 5), byID.isHittable { byID.tap(); return }

        // iPad: when the tabs don't fit, the floating tab bar pages sideways, and tabs past
        // its edge aren't in the accessibility tree until it's paged to them.
        for pager in ["Next Page", "Previous Page"] {
            for _ in 0..<4 {
                let page = app.buttons[pager].firstMatch
                guard page.exists, page.isHittable else { break }
                page.tap()
                if byID.waitForExistence(timeout: 1), byID.isHittable { byID.tap(); return }
            }
        }

        // Older iOS: tab bar buttons match by label.
        let byLabel = app.buttons[name].firstMatch
        if byLabel.waitForExistence(timeout: 5) { byLabel.tap(); return }

        // Compact / "More" overflow (iPhone / compact width).
        let more = app.buttons["More"].firstMatch
        if more.waitForExistence(timeout: 2) {
            more.tap()
            // Type-agnostic search for the menu item label.
            let item = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", name))
                .firstMatch
            if item.waitForExistence(timeout: 3) { item.tap() }
        }
    }

    @MainActor
    func testLaunchesToSetListsThenOpensPerform() throws {
        // The app opens on Set Lists (AppNavigation.selectedTab); Perform is one tap away.
        let setListsTab = app.descendants(matching: .any).matching(identifier: "tab-set-lists").firstMatch
        XCTAssertTrue(setListsTab.waitForExistence(timeout: 30))
        XCTAssertTrue(setListsTab.isSelected, "Didn't launch to Set Lists")
        openTab("Perform")
        // The Play button at the bottom of PerformSetListPicker is more stable than
        // navigationBars["Perform"] under iOS 26's Liquid Glass navigation rendering.
        XCTAssertTrue(app.buttons["Play"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testMainTabsOpen() throws {
        for (tab, title) in [("Set Lists", "Set Lists"), ("Songs", "Songs"), ("Settings", "Settings")] {
            openTab(tab)
            // iOS 26: navigationBars[title] may not resolve under Liquid Glass;
            // the title text is always present as a staticText in the nav bar area.
            let titleText = app.staticTexts.matching(NSPredicate(format: "label == %@", title)).firstMatch
            XCTAssertTrue(titleText.waitForExistence(timeout: 8), "\(tab) didn't open")
        }
    }

    @MainActor
    func testBandSettingsListBuiltInRoles() throws {
        openTab("Settings")
        // Settings is in pages; Band is on Band & Mixer
        let bandPage = app.descendants(matching: .any).matching(identifier: "settings-page-band").firstMatch
        XCTAssertTrue(bandPage.waitForExistence(timeout: 8), "Band & Mixer page not found in Settings")
        bandPage.tap()
        let bandRow = app.descendants(matching: .any).matching(identifier: "settings-band-row").firstMatch
        // The Band row is below the fold on taller layouts (iPad): scroll until it's on screen.
        _ = bandRow.waitForExistence(timeout: 3)
        for _ in 0..<8 where !(bandRow.exists && bandRow.isHittable) { app.swipeUp() }
        XCTAssertTrue(bandRow.exists && bandRow.isHittable, "Band row not found in Settings")
        bandRow.tap()
        // Title text is reliable; navigationBars["Band"] may not resolve on iOS 26.
        XCTAssertTrue(app.staticTexts["Band"].firstMatch.waitForExistence(timeout: 5))
        for role in ["Vocals", "Guitar", "Keys", "Bass", "Drums"] {
            XCTAssertTrue(app.descendants(matching: .any)
                .containing(NSPredicate(format: "label CONTAINS %@", role)).firstMatch.exists,
                          "\(role) missing from the roster")
        }
    }

    @MainActor
    func testLiveFollowSheetOpens() throws {
        openTab("Perform")   // Live Follow is in Perform's toolbar; the app opens on Set Lists
        // iOS 26 toolbar items may have type Cell rather than Button; search all descendants.
        let band = app.descendants(matching: .any).matching(identifier: "live-follow").firstMatch
        XCTAssertTrue(band.waitForExistence(timeout: 10))
        band.tap()
        // Check for the sheet's title text rather than navigationBars["Live Follow"].
        XCTAssertTrue(app.staticTexts["Live Follow"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Lead the Band"].exists)
        XCTAssertTrue(app.buttons["Follow a Leader"].exists)
    }

    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            let app = XCUIApplication()
            app.launchArguments = ["-ui-testing"]
            app.launch()
        }
    }
}
