import XCTest

/// Zooms the all-time map from city to country and back against the scratch hub that
/// `tools/e2e/ui-test.sh` seeded. The test pairs the app itself when no earlier test has (`launchPaired`), and
/// it is part of `TrackexAppUITests` so that `testZResetTrackexReturnsToWelcome`, which unpairs the phone, sorts
/// after it in every run and selection. The hub's single-use invitation cannot pair the phone again after the
/// reset. The app's sample data cannot stand in for the hub fixture: it lies in downtown San Jose, under the
/// map's city marker from about 4 km per point out.
extension TrackexAppUITests {
    /// The routes stay drawn at every zoom from street to country: from the fitted map the test zooms out
    /// about one level at a time with a pinch, then back in with double taps on the drawn route, and after
    /// each step finds route-coloured pixels on the map. Every step is kept as a screenshot
    /// `map-zoom-<step>-<out|in>`.
    func testMapZoomLevelsKeepTheRoutes() throws {
        executionTimeAllowance = 240
        continueAfterFailure = true
        let app = XCUIApplication()
        // Location Always also exposes the camera scale (`LocationSetting.uiTestArgument` in the app).
        try launchPaired(app, location: "always")
        selectTab(app, "tab.map", "Map")
        let map = app.descendants(matching: .any)["map.view"]
        XCTAssertTrue(map.waitForExistence(timeout: 30), "map view")
        // The map view itself is not offered to gestures by frame (it cannot be resolved), so the window is.
        let window = app.windows.firstMatch
        // Wait for the saved days to load, and for the camera scale the app exposes to UI-test launches.
        let loaded = NSPredicate(format: "value MATCHES %@", "[0-9]+ recorded days?.*; zoom [0-9.]+")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: loaded, evaluatedWith: map)], timeout: 45), .completed,
                       "the map holds the seeded days and reports its zoom (saw \(map.value as? String ?? "nil"))")
        var step = 0
        var lastGlow: CGPoint?
        var zoom = metresPerPoint(of: map)
        XCTAssertNotNil(zoom, "the map reports a zoom")

        /// Waits until the camera scale moved in the intended direction (`out` raises metres per point), then
        /// until the rendering settled, then checks the route in the unobstructed map region.
        func check(_ direction: String, moved: Bool) {
            if moved, let before = zoom {
                let wanted = direction == "out" ? "zoom_value > \(before)" : "zoom_value < \(before)"
                let changed = NSPredicate { _, _ in
                    guard let now = self.metresPerPoint(of: map) else { return false }
                    return direction == "out" ? now > before * 1.2 : now < before / 1.2
                }
                let result = XCTWaiter().wait(for: [expectation(for: changed, evaluatedWith: map)], timeout: 20)
                XCTAssertEqual(result, .completed,
                               "step \(step): the camera zoomed \(direction) (\(wanted); saw \(map.value as? String ?? "nil"))")
            }
            zoom = metresPerPoint(of: map) ?? zoom
            let glow = settledRoute(app, map: map, window: window, name: "map-zoom-\(step)-\(direction)")
            print("ui-test: zoom step \(step) \(direction) zoom \(zoom ?? -1) glow pixels \(glow.count)")
            let minimum = Self.minimumPixels(atZoom: zoom ?? 0)
            XCTAssertGreaterThanOrEqual(glow.count, minimum,
                                        "the route is drawn in the clear map area at zoom step \(step) (\(direction))")
            if glow.count > 0 { lastGlow = glow.centre }
            step += 1
        }
        check("out", moved: false)
        for _ in 0..<9 {
            window.pinch(withScale: 0.5, velocity: -1)
            check("out", moved: true)
        }
        // Each double tap zooms in on the route where it was last seen, so it stays on screen.
        for _ in 0..<9 {
            let target = lastGlow ?? CGPoint(x: window.frame.midX, y: window.frame.midY)
            window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: target.x, dy: target.y)).doubleTap()
            check("in", moved: true)
        }
    }

    /// Rendering settled (`RouteSettling`): the route pixel count of the clear map area is the same on three polls
    /// in a row; the wait ends on that condition (or the timeout), not on a fixed delay. The last polled screenshot
    /// is attached.
    private func settledRoute(_ app: XCUIApplication, map: XCUIElement, window: XCUIElement,
                              name: String) -> RouteScan {
        let controls = controlFrames(app)
        let settling = RouteSettling<XCUIScreenshot> {
            let screenshot = app.screenshot()
            let region = RoutePixelScanner.mapRegion(of: window.frame)
            return (screenshot, RoutePixelScanner.scan(screenshot, region: region, excluding: controls))
        }
        // Three equal polls in a row: on a loaded host a half-drawn tile can hold still for one poll.
        let settled = NSPredicate { _, _ in settling.poll() }
        let wait = XCTWaiter().wait(for: [expectation(for: settled, evaluatedWith: map)], timeout: 15)
        let capture = settling.last()
        let shot = XCTAttachment(data: capture.shot.pngRepresentation, uniformTypeIdentifier: "public.png")
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertEqual(wait, .completed, "\(name): the route never settled")
        return capture.scan
    }

    private static func minimumPixels(atZoom metresPerPoint: Double) -> Int {
        metresPerPoint < 500 ? minimumRoutePixels : minimumDistantRoutePixels
    }

    /// Fewer route pixels than this in the clear map area is not a drawn route (stray anti-aliasing only).
    private static let minimumRoutePixels = 40
    /// From 500 m per point out the seeded routes shrink to a dot near one city (19 to 225 pixels measured).
    private static let minimumDistantRoutePixels = 10

    /// Metres of ground per point, from the map's accessibility value `<state>; zoom <n>` (UI-test launches only).
    private func metresPerPoint(of map: XCUIElement) -> Double? {
        guard let value = map.value as? String, let range = value.range(of: "; zoom ") else { return nil }
        return Double(value[range.upperBound...])
    }

    /// Frames of the controls drawn over the map (buttons, switches, segmented pickers, the speed key), whose colours
    /// are close to the route's, so a map without its route never passes on a visible control.
    private func controlFrames(_ app: XCUIApplication) -> [CGRect] {
        let queries = [app.buttons, app.switches, app.segmentedControls, app.toggles]
        // The speed key draws the band colours themselves.
        let legend = app.descendants(matching: .any).matching(identifier: "map.speedLegend")
        return (queries + [legend]).flatMap { $0.allElementsBoundByIndex.filter(\.exists).map(\.frame) }
            .filter { !$0.isEmpty }
    }
}
