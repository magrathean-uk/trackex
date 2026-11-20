import XCTest

/// Zooms the all-time map from city to country and back against the scratch hub that
/// `tools/e2e/ui-test.sh` seeded; runs after `TrackexAppUITests`, which pairs the app.
@MainActor
final class TrackexMapZoomUITests: XCTestCase {
    /// The routes stay drawn at every zoom from street to country: from the fitted map the test zooms out
    /// about one level at a time with a pinch, then back in with double taps on the drawn route, and after
    /// each step finds glow-coloured pixels on the map. Every step is kept as a screenshot
    /// `map-zoom-<step>-<out|in>`.
    func testMapZoomLevelsKeepTheRoutes() throws {
        executionTimeAllowance = 240
        continueAfterFailure = true
        let app = XCUIApplication()
        // TrackexAppUITests runs first and pairs the app; the literal is `LocationSetting.uiTestArgument`.
        app.launchArguments = ["-trackexUITestLocation", "always"]
        app.launch()
        XCTAssertTrue(app.buttons["map.menu"].waitForExistence(timeout: 30), "the map shows (paired by TrackexAppUITests)")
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

    /// Pixels of the amber glow (red well above blue, green between) on the screen, and their centre in
    /// points; the map's own colours are greys, greens and blues.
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
                if red > 120, red > blue + 60, green > blue, green < red {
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
