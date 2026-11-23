import CoreGraphics
import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
@testable import TrackexUI

/// v1.1 map-at-scale benchmark, phone side (task V11-BENCH). Measurement only; opt-in.
///
/// Decodes the hub's all-time tracks reply for one size and level (the pages the hub benchmark dumped),
/// loads it into `MapModel`, and prepares the draw input of two viewports (the whole history, and a
/// 5 km city view): projection, vertex skipping and path building, then one CoreGraphics draw of the
/// viewport. It reports time and memory (physical footprint through mach `task_info`). Drawing on a
/// device, and MapKit's tile scheduling, are not measured. One size and level per process, so the
/// allocator's retained memory from an earlier run does not colour the next; `scripts/bench-v11-phone.sh`
/// loops over them in release mode.
///
/// Off unless TRACKEX_V11_DIR (the hub benchmark's output directory), TRACKEX_V11_SIZE and
/// TRACKEX_V11_LEVEL are set.
@MainActor
@Suite(
    "v1.1 map-at-scale benchmark (phone side)",
    .enabled(if: ProcessInfo.processInfo.environment["TRACKEX_V11_DIR"] != nil))
struct V11PhoneBenchTests {
    private let clock = ContinuousClock()

    @Test("Decode, MapModel and draw input at one size and level")
    func measureOneSizeAndLevel() async throws {
        let settings = try #require(BenchSettings(ProcessInfo.processInfo.environment))
        let meter = Meter()
        defer { meter.sampler.stop() }
        var row: [String: Double] = [
            "size": Double(settings.size), "wide": settings.isWide ? 1 : 0, "level": Double(settings.level),
            "baseline_mib": mebibytes(meter.baseline)
        ]

        let decoded = try decode(settings, meter, into: &row)
        let set = TrackSet(period: .all, level: settings.level, days: decoded)
        let model = try await loadModel(set, settings, meter, into: &row)
        let extent = BenchExtent(model.visibleDays)
        row["lines"] = Double(extent.lines)
        row["vertices"] = Double(extent.vertices)
        let input = DrawInput(days: model.visibleDays, extent: extent, circles: model.clipCircles)
        for view in [BenchView.all, BenchView.city] {
            prepare(input, view, meter, into: &row)
        }
        row["final_mib"] = meter.heldMiB()
        try record(row, to: settings.results)
        withExtendedLifetime(model) {}
    }

    // MARK: Stages

    /// `HubWire.tracksPage` over every page, as `HubClient.tracks` does; only the decode is timed.
    private func decode(
        _ settings: BenchSettings, _ meter: Meter, into row: inout [String: Double]
    ) throws -> [DayTrack] {
        var days: [DayTrack] = []
        var bytes = 0
        var decodeTime = Duration.zero
        let urls = settings.pageURLs()
        try #require(!urls.isEmpty)
        meter.restartPeak()
        for url in urls {
            let data = try Data(contentsOf: url)
            bytes += data.count
            let started = clock.now
            let page = try HubWire.tracksPage(data)
            decodeTime += clock.now - started
            days += page.days
        }
        row["pages"] = Double(urls.count)
        row["reply_bytes"] = Double(bytes)
        row["decode_secs"] = decodeTime.seconds
        row["decode_peak_mib"] = meter.peakMiB()
        row["decode_held_mib"] = meter.heldMiB()
        return days
    }

    /// First load, the equal-content reload a background refresh does, the visible-days sort and one tap.
    private func loadModel(
        _ set: TrackSet, _ settings: BenchSettings, _ meter: Meter, into row: inout [String: Double]
    ) async throws -> MapModel {
        let model = MapModel(history: BenchHistory(set: set, circles: try settings.clipCircles()), zones: nil)
        meter.restartPeak()
        var started = clock.now
        await model.load()
        row["model_load_secs"] = (clock.now - started).seconds
        row["model_peak_mib"] = meter.peakMiB()
        row["model_held_mib"] = meter.heldMiB()
        started = clock.now
        await model.reload()
        row["model_reload_same_secs"] = (clock.now - started).seconds
        row["visible_days_secs"] = clock.measure { _ = model.visibleDays }.seconds
        let centre = BenchExtent(model.visibleDays).centre
        row["tap_secs"] = clock.measure { _ = model.open(at: centre, toleranceMetres: 20) }.seconds
        return model
    }

    /// Projection and path building (the prepared draw input), then one bitmap draw, for one viewport.
    private func prepare(
        _ input: DrawInput, _ view: BenchView, _ meter: Meter, into row: inout [String: Double]
    ) {
        let name = view.rawValue
        let width = 1170.0, height = 2532.0
        let projection = view.projection(input.extent, width: width, height: height)
        let rect = CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: -8, dy: -8)
        meter.restartPeak()
        var paths: [CGPath] = []
        row["prep_\(name)_secs"] = clock.measure {
            for track in input.days {
                for line in track.lines {
                    let points = line.coordinates.map { projection.point(for: $0) }
                    paths.append(GlowRenderCore.path(of: points, within: rect, minimumStep: 2))
                }
            }
        }.seconds
        row["prep_\(name)_peak_mib"] = meter.peakMiB()
        paths.removeAll()
        guard let context = CGContext(
            data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        meter.restartPeak()
        let style = GlowStyle(lineWidth: 3, baseAlpha: 0.35, colourBySpeed: false)
        row["draw_\(name)_secs"] = clock.measure {
            GlowRenderCore().draw(input.days, in: context, projection: projection, clipCircles: input.circles, style: style)
        }.seconds
        row["draw_\(name)_peak_mib"] = meter.peakMiB()
    }

    private func record(_ row: [String: Double], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        let line = String(bytes: data, encoding: .utf8) ?? ""
        print("V11-PHONE \(line)")
        let handle = try FileHandle(forWritingTo: url.createdIfMissing())
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }
}

/// The two viewports measured: the whole history fitted to the screen, and a 5 km city view.
private enum BenchView: String {
    case all
    case city

    func projection(_ extent: BenchExtent, width: Double, height: Double) -> BenchProjection {
        switch self {
        case .all: BenchProjection(fitting: extent, width: width, height: height)
        case .city: BenchProjection(centre: extent.centre, widthMetres: 5000, width: width, height: height)
        }
    }
}

extension URL {
    fileprivate func createdIfMissing() -> URL {
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        return self
    }
}

extension ContinuousClock {
    /// Runs `body` and returns how long it took.
    fileprivate func measure(_ body: () -> Void) -> Duration {
        let started = now
        body()
        return now - started
    }
}

/// The footprint at the start of the test, and the sampler that tracks the peak above it.
private struct Meter {
    let sampler = PeakSampler()
    let baseline = footprintBytes()

    func restartPeak() { _ = sampler.takePeak() }

    /// Highest footprint since the last restart, above the baseline.
    func peakMiB() -> Double { mebibytes(max(sampler.takePeak(), baseline) - baseline) }

    /// Footprint now, above the baseline: what the held data costs.
    func heldMiB() -> Double { mebibytes(max(footprintBytes(), baseline) - baseline) }
}

/// What the map hands the renderer: the visible days, their extent and the circles to clip out.
private struct DrawInput {
    let days: [DayTrack]
    let extent: BenchExtent
    let circles: [ZoneCircle]
}
