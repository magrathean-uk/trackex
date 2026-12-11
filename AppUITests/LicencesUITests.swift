import UIKit
import XCTest

/// Settings > About > Licences (B5b): three plain text rows, the Trackex licence, the notices (the third-party
/// notices as headings, rows and licence texts), the component inventory and a package page, and the About link rows.
extension TrackexAppUITests {
    /// Named to run after `testMapDaysSettingsAndDeletion` (tests run in name order): its `launchPaired` pairs
    /// the simulator, and the first-run walk there must start on an unpaired phone.
    @objc func testSettingsLicences() throws {
        let app = XCUIApplication()
        try launchPaired(app, location: "always")
        selectTab(app, "tab.settings", "Settings")
        for row in ["settings.privacy", "settings.support", "settings.sourceCode"] {
            let button = app.buttons[row]
            for _ in 0..<8 where !button.isHittable {
                app.swipeUp()
                sleep(1)
            }
            XCTAssertTrue(button.waitForExistence(timeout: 5), "About lists \(row)")
        }
        designShot(app, "design-settings-about")

        openSettingsRow(app, "settings.licences", title: "Licences")
        XCTAssertTrue(app.buttons["licences.trackexLicence"].waitForExistence(timeout: 5), "Licences lists the Trackex licence")
        XCTAssertTrue(app.staticTexts["AGPL-3.0-only"].exists, "the Trackex licence row names the licence")
        XCTAssertTrue(app.buttons["licences.components"].exists, "Licences lists the components")
        XCTAssertTrue(app.buttons["licences.notices"].exists, "Licences lists the notices")
        // Each row ends in the navigation chevron; nothing else in the list is a picture or an icon.
        let pictures = app.scrollViews.firstMatch.descendants(matching: .image)
            .matching(NSPredicate(format: "identifier != %@", "chevron.forward"))
        XCTAssertEqual(pictures.count, 0, "the Licences list shows no pictures or icons beside the row chevrons")
        designShot(app, "design-licences")

        app.buttons["licences.trackexLicence"].tap()
        XCTAssertTrue(app.navigationBars["Trackex licence"].waitForExistence(timeout: 10), "Trackex licence opens")
        let preamble = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "GNU AFFERO GENERAL PUBLIC LICENSE"))
        XCTAssertTrue(preamble.firstMatch.waitForExistence(timeout: 10), "the licence text loads")
        designShot(app, "design-licences-trackex")
        goBack(app, from: "Trackex licence")

        app.buttons["licences.notices"].tap()
        XCTAssertTrue(app.navigationBars["Notices and attribution"].waitForExistence(timeout: 10), "the notices open")
        // NOTICE names the publisher in its copyright form, MAGRATHEAN UK LTD.
        let notice = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "Magrathean UK Ltd"))
        XCTAssertTrue(notice.firstMatch.waitForExistence(timeout: 10), "the notices show NOTICE")
        try checkThirdPartyNotices(app, shots: "design-notices")
        goBack(app, from: "Notices and attribution")

        app.buttons["licences.components"].tap()
        let grdb = app.buttons["licences.component.GRDB.swift"]
        XCTAssertTrue(grdb.waitForExistence(timeout: 10), "the inventory lists GRDB.swift")
        XCTAssertTrue(app.buttons["licences.component.CoreGPX"].exists, "the inventory lists CoreGPX")
        designShot(app, "design-licences-components")

        grdb.tap()
        XCTAssertTrue(app.buttons["licences.repository"].waitForExistence(timeout: 10), "the package page links its repository")
        let copyright = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Copyright"))
        XCTAssertTrue(copyright.firstMatch.exists, "the package page shows the package's own copyright")
        designShot(app, "design-licences-grdb")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(grdb.waitForExistence(timeout: 10), "Back returns to the inventory")
    }

    /// The notices at the largest accessibility text size: the same headings, rows and licence texts, captured at
    /// the top, middle and end of the third-party notices. Runs after `testSettingsLicences` (name order).
    @objc func testSettingsLicencesNoticesAtLargestTextSize() throws {
        executionTimeAllowance = 300
        let app = XCUIApplication()
        try launchPaired(
            app, location: "always",
            extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        selectTab(app, "tab.settings", "Settings")
        openSettingsRow(app, "settings.licences", title: "Licences")
        let notices = app.buttons["licences.notices"]
        XCTAssertTrue(notices.waitForExistence(timeout: 10), "Licences lists the notices")
        notices.tap()
        XCTAssertTrue(app.navigationBars["Notices and attribution"].waitForExistence(timeout: 10), "the notices open")
        try checkThirdPartyNotices(app, shots: "design-notices-ax5")
        goBack(app, from: "Notices and attribution")
    }

    /// The third-party notices show the inventory rows and headings for their licence files. Takes design shots
    /// named `<shots>-top`, `-middle` and `-end`.
    private func checkThirdPartyNotices(_ app: XCUIApplication, shots: String) throws {
        let inventory = try noticesInventory()
        let headers = app.staticTexts.matching(NSPredicate(format: "(traits & %llu) != 0", UIAccessibilityTraits.header.rawValue))
        let title = headers["Third-party notices"]
        // The third-party notices are the last part, so a fling cannot pass them; at the largest text size NOTICE
        // alone runs to dozens of screens.
        for _ in 0..<40 where !title.exists {
            app.swipeUp()
        }
        XCTAssertTrue(title.exists, "the notices show the third-party notices under their title")
        XCTAssertTrue(headers["Components"].exists)
        var headingPredicates: [NSPredicate] = []
        for component in inventory.components {
            let licence = try XCTUnwrap(component.licenses.first?.license.name)
            let row = "\(component.name) \(component.version), \(licence)"
            XCTAssertTrue(app.staticTexts[row].exists, "the third-party notices show \(row)")
            let files = try XCTUnwrap(component.properties.first { $0.name == "trackex:licence-files" }?.value)
                .components(separatedBy: "; ")
            let singleLicence = files.count == 1 && files[0].prefixMatch(of: #/(?i)(notice|copyright)([._-]|$)/#) == nil
            let names = singleLicence ? [component.name] : files.map { "\(component.name) \($0)" }
            for name in names {
                let escaped = NSRegularExpression.escapedPattern(for: name)
                // A shared heading can read "A and B licence" or "A licence and B NOTICE".
                let following = "(?:, .*| and .*)"
                let ending = singleLicence ? "(?: licence\(following)?|\(following))" : "\(following)?"
                let predicate = NSPredicate(format: "label MATCHES %@", "(?:.*(?:, | and ))?\(escaped)\(ending)")
                XCTAssertTrue(headers.matching(predicate).firstMatch.exists, "the notices show a heading for \(name)")
                headingPredicates.append(predicate)
            }
        }
        for (format, text) in [("label BEGINSWITH %@", "#"), ("label CONTAINS %@", "`"), ("label CONTAINS %@", "Generated by"),
                               ("label CONTAINS %@", "SHA-256"), ("label BEGINSWITH %@", "Text ")] {
            XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: format, text)).count, 0, "no text shows \(text)")
        }
        let headings = headers.matching(NSCompoundPredicate(orPredicateWithSubpredicates: headingPredicates))
        bringNearTop(app, title)
        designShot(app, "\(shots)-top")
        bringNearTop(app, headings.firstMatch)
        designShot(app, "\(shots)-middle")
        let last = headings.element(boundBy: headings.count - 1)
        for _ in 0..<20 {
            let before = last.frame
            app.swipeUp()
            sleep(1)
            if last.frame == before { break }
        }
        designShot(app, "\(shots)-end")
    }

    private func noticesInventory() throws -> NoticesInventory {
        let sbom = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/TrackexUI/Resources/ThirdPartySBOM.json")
        let inventory = try JSONDecoder().decode(NoticesInventory.self, from: Data(contentsOf: sbom))
        XCTAssertFalse(inventory.components.isEmpty, "the inventory lists its packages")
        return inventory
    }

    /// Drags the reader slowly, without momentum, until `element` sits in the top fifth of the screen.
    private func bringNearTop(_ app: XCUIApplication, _ element: XCUIElement) {
        let text = app.descendants(matching: .any)["licences.text"].firstMatch
        let height = app.windows.firstMatch.frame.height
        for _ in 0..<20 {
            let distance = element.frame.minY - height * 0.2
            if abs(distance) < height * 0.05 { break }
            let start = text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: distance > 0 ? 0.8 : 0.3))
            let step = max(-height * 0.4, min(height * 0.4, distance))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -step)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }
}

private struct NoticesInventory: Decodable {
    struct Component: Decodable {
        let name: String
        let version: String
        let licenses: [Entry]
        let properties: [Property]
    }
    struct Entry: Decodable { let license: Licence }
    struct Licence: Decodable { let name: String }
    struct Property: Decodable {
        let name: String
        let value: String
    }
    let components: [Component]
}
