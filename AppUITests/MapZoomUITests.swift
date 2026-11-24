import XCTest

/// Zooms the all-time map from city to country and back against the scratch hub that
/// `tools/e2e/ui-test.sh` seeded; runs after `TrackexAppUITests`, which pairs the app.
@MainActor
final class TrackexMapZoomUITests: XCTestCase {
    /// The routes stay drawn at every zoom from street to country: from the fitted map the test zooms out
    /// about one level at a time with a pinch, then back in with double taps on the drawn route, and after
    /// each step finds route-coloured pixels on the map. Every step is kept as a screenshot
    /// `map-zoom-<step>-<out|in>`.
    func testMapZoomLevelsKeepTheRoutes() throws {
        executionTimeAllowance = 240
        continueAfterFailure = true
        let app = XCUIApplication()
        // TrackexAppUITests runs first and pairs the app; the literal is `LocationSetting.uiTestArgument`.
        app.launchArguments = ["-trackexUITestLocation", "always"]
        app.launch()
        let mapTab = app.buttons["tab.map"].exists ? app.buttons["tab.map"] : app.tabBars.buttons["Map"]
        XCTAssertTrue(mapTab.waitForExistence(timeout: 30), "the tab bar shows (paired by TrackexAppUITests)")
        mapTab.tap()
        let map = app.descendants(matching: .any)["map.view"]
        XCTAssertTrue(map.waitForExistence(timeout: 30), "map view")
        sleep(3)
        // The map view itself is not offered to gestures by frame (it cannot be resolved), so the window is.
        let window = app.windows.firstMatch
        var step = 0
        var lastGlow: CGPoint?
        func check(_ direction: String) {
            sleep(2)
            let screenshot = app.screenshot()
            let glow = glowPixels(in: screenshot)
            print("ui-test: zoom step \(step) \(direction) glow pixels \(glow.count)")
            let shot = XCTAttachment(data: screenshot.pngRepresentation, uniformTypeIdentifier: "public.png")
            shot.name = "map-zoom-\(step)-\(direction)"
            shot.lifetime = .keepAlways
            add(shot)
            XCTAssertGreaterThan(glow.count, 0, "the route is drawn at zoom step \(step) (\(direction))")
            if glow.count > 0 { lastGlow = glow.centre }
            step += 1
        }
        check("out")
        for _ in 0..<9 {
            window.pinch(withScale: 0.5, velocity: -1)
            check("out")
        }
        // Each double tap zooms in on the route where it was last seen, so it stays on screen.
        for _ in 0..<9 {
            let target = lastGlow ?? CGPoint(x: window.frame.midX, y: window.frame.midY)
            window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: target.x, dy: target.y)).doubleTap()
            check("in")
        }
    }

    /// Pixels of the route on the screen, and their centre in points: saturated colours of the speed ramp
    /// (violet to yellow) or the amber glow for unknown speed. The map's own colours are greys, greens and dark
    /// blues, so a pixel whose strongest channel is green, or blue with little red, is not a route.
    private func glowPixels(in screenshot: XCUIScreenshot) -> (count: Int, centre: CGPoint) {
        guard let image = screenshot.image.cgImage else { return (0, .zero) }
        let scale = CGFloat(image.width) / screenshot.image.size.width
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return (0, .zero) }
        var count = 0, sumX = 0, sumY = 0
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                let red = Int(pixels[index]), green = Int(pixels[index + 1]), blue = Int(pixels[index + 2])
                let high = max(red, green, blue), low = min(red, green, blue)
                let routeHue = high == red || (high == blue && red >= 100)
                if high > 110, high - low > 60, routeHue, green < high || red == high {
                    count += 1
                    sumX += x
                    sumY += y
                }
            }
        }
        guard count > 0 else { return (0, .zero) }
        return (count, CGPoint(x: CGFloat(sumX / count) / scale, y: CGFloat(sumY / count) / scale))
    }
}
