import XCTest

/// The pixel work the UI helpers share: a screenshot as RGBA bytes, the route pixels in it, and the wait for a
/// map that has stopped drawing. The synthetic tests at the end need no app.
struct PixelBitmap {
    let width: Int
    let height: Int
    /// Four bytes per pixel, red, green, blue and alpha, rows from the top.
    let pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    init?(_ image: CGImage) {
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
        guard drawn else { return nil }
        self.init(width: width, height: height, pixels: pixels)
    }

    struct Colour {
        let red, green, blue: Int
    }

    func rgb(x: Int, y: Int) -> Colour {
        let index = (y * width + x) * 4
        return Colour(red: Int(pixels[index]), green: Int(pixels[index + 1]), blue: Int(pixels[index + 2]))
    }

    /// Pixels of the system's badge red inside `rect` (in pixels). The amber accent has far more green.
    func badgeRedPixels(in rect: CGRect) -> Int {
        var count = 0
        let minX = max(0, Int(rect.minX)), maxX = min(width, Int(rect.maxX))
        let minY = max(0, Int(rect.minY)), maxY = min(height, Int(rect.maxY))
        for y in minY..<max(minY, maxY) {
            for x in minX..<max(minX, maxX) {
                let colour = rgb(x: x, y: y)
                if colour.red >= 200, colour.green <= 100, colour.blue <= 110 { count += 1 }
            }
        }
        return count
    }
}

/// The route pixels found, and the one nearest their middle, in points.
struct RouteScan: Equatable {
    var count: Int
    var centre: CGPoint

    static let empty = RouteScan(count: 0, centre: .zero)
}

enum RoutePixelScanner {
    /// The part of the window that is map only: the status area at the top and the tab bar with the home
    /// indicator at the bottom are left out, so no control colour can count as a route.
    static func mapRegion(of frame: CGRect) -> CGRect {
        CGRect(x: frame.minX, y: frame.minY + 70, width: frame.width, height: frame.height - 70 - 120)
    }

    @MainActor
    static func scan(_ screenshot: XCUIScreenshot, region: CGRect, excluding controls: [CGRect]) -> RouteScan {
        guard let image = screenshot.image.cgImage, let bitmap = PixelBitmap(image) else { return .empty }
        let scale = CGFloat(image.width) / screenshot.image.size.width
        return scan(bitmap, scale: scale, region: region, excluding: controls)
    }

    /// Bright, saturated pixels in `region`, outside each of `controls` (both in points) and a 4 px margin round
    /// it. The map under the veil is muted and dark with no points of interest, so none of its pixels is both;
    /// the route's five speed bands (`TrackexRoute.speedStops`) and the amber glow, and their blends where strokes
    /// overlap, cover most of the hue circle (B4 added a green and a lime), so no hue is ruled out.
    static func scan(_ bitmap: PixelBitmap, scale: CGFloat, region: CGRect, excluding controls: [CGRect]) -> RouteScan {
        var found: [(x: Int, y: Int)] = []
        let minX = max(0, Int(region.minX * scale)), maxX = min(bitmap.width, Int(region.maxX * scale))
        let minY = max(0, Int(region.minY * scale)), maxY = min(bitmap.height, Int(region.maxY * scale))
        let blocked = controls.map {
            CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale)
                .insetBy(dx: -4, dy: -4)
        }
        for y in minY..<max(minY, maxY) {
            let row = blocked.filter { CGFloat(y) >= $0.minY && CGFloat(y) < $0.maxY }
            for x in minX..<max(minX, maxX) {
                if row.contains(where: { CGFloat(x) >= $0.minX && CGFloat(x) < $0.maxX }) { continue }
                let colour = bitmap.rgb(x: x, y: y)
                let high = max(colour.red, colour.green, colour.blue), low = min(colour.red, colour.green, colour.blue)
                if high > 110, high - low > 60 { found.append((x, y)) }
            }
        }
        guard !found.isEmpty else { return .empty }
        // The centre is the route pixel nearest the centroid: two strokes far apart have their centroid on bare
        // map, and a tap there misses the route or zooms it off screen.
        let meanX = found.reduce(0) { $0 + $1.x } / found.count, meanY = found.reduce(0) { $0 + $1.y } / found.count
        let nearest = found.min { lhs, rhs in
            (lhs.x - meanX) * (lhs.x - meanX) + (lhs.y - meanY) * (lhs.y - meanY)
                < (rhs.x - meanX) * (rhs.x - meanX) + (rhs.y - meanY) * (rhs.y - meanY)
        } ?? (meanX, meanY)
        return RouteScan(count: found.count, centre: CGPoint(x: CGFloat(nearest.x) / scale, y: CGFloat(nearest.y) / scale))
    }
}

/// Rendering is settled once three polls in a row hold the same non-zero route pixel count. Every capture is a
/// poll, and the last one is kept, so a settled map is not captured and scanned again.
@MainActor
final class RouteSettling<Shot> {
    private let capture: () -> (shot: Shot, scan: RouteScan)
    private var latest: (shot: Shot, scan: RouteScan)?
    private var repeats = 0

    init(capture: @escaping () -> (shot: Shot, scan: RouteScan)) {
        self.capture = capture
    }

    /// Captures once. True when this is the third equal non-zero count in a row.
    func poll() -> Bool {
        let next = capture()
        repeats = next.scan.count == latest?.scan.count ? repeats + 1 : 0
        latest = next
        return next.scan.count > 0 && repeats >= 2
    }

    /// The last polled capture, or a new one when the wait timed out before its first poll.
    func last() -> (shot: Shot, scan: RouteScan) {
        if let latest { return latest }
        let first = capture()
        latest = first
        return first
    }
}

extension TrackexAppUITests {
}
