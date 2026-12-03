#if DEBUG
import ImageIO
import SwiftUI
import TrackexUI
import UniformTypeIdentifiers
import WidgetKit

/// Debug builds only: with the launch argument `-trackex-render-complications` the app renders the widget
/// extension's own complication views (`ComplicationViews.swift`, compiled into this target as well) to
/// `design-complication-<family>.png` in its Documents folder, for tools/e2e/watch-shots.sh to copy out.
/// simctl cannot place a complication on a watch face, so the views are rendered on a dark face stand-in.
@MainActor
enum ComplicationShots {
    static var requested: Bool { ProcessInfo.processInfo.arguments.contains("-trackex-render-complications") }

    private struct Shot {
        let name: String
        let family: WidgetFamily
        let size: CGSize
    }

    private static let families = [
        Shot(name: "circular", family: .accessoryCircular, size: CGSize(width: 76, height: 76)),
        Shot(name: "corner", family: .accessoryCorner, size: CGSize(width: 76, height: 76)),
        Shot(name: "rectangular", family: .accessoryRectangular, size: CGSize(width: 172, height: 76)),
        Shot(name: "inline", family: .accessoryInline, size: CGSize(width: 190, height: 26))
    ]

    static func renderAll() {
        guard let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let state = ComplicationState(state: "full", blocked: nil, waiting: 12)
        for entry in families {
            let view = TrackexComplicationView(state: state, familyOverride: entry.family)
                .padding(8)
                .frame(width: entry.size.width + 16, height: entry.size.height + 16)
                .foregroundStyle(WatchColorRoles.text)
                .background(WatchColorRoles.ground)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 4
            guard let image = renderer.cgImage else { continue }
            let url = folder.appendingPathComponent("design-complication-\(entry.name).png")
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { continue }
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
    }
}
#endif
