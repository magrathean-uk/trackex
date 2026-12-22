import CoreGraphics
import Testing
@testable import TrackexUI

/// #304: the Day camera fits again when what it frames changes, not only when the sheet height does, and leaves
/// a camera the owner moved alone.
@Suite("Day camera plan")
struct DayCameraPlanTests {
    private let route = DayFitKey.Bounds(x: 100, y: 100, width: 40, height: 30)
    private let moved = DayFitKey.Bounds(x: 300, y: 100, width: 40, height: 30)

    private func key(
        _ bounds: DayFitKey.Bounds? = nil, viewport: CGSize = CGSize(width: 390, height: 800),
        top: CGFloat = 100, sheet: CGFloat? = nil
    ) -> DayFitKey {
        DayFitKey(
            bounds: bounds ?? route, viewport: viewport,
            insets: DayFitKey.Edges(top: top, left: 16, bottom: 34, right: 16), sheetHeight: sheet)
    }

    @Test("The first key fits once; the same key again does nothing")
    func firstFit() {
        var plan = DayCameraPlan()
        #expect(plan.update(key()) == .init(fit: true))
        #expect(plan.update(key()) == .init())
    }

    @Test("Nothing to frame fits nothing")
    func noRoute() {
        var plan = DayCameraPlan()
        #expect(plan.update(DayFitKey(bounds: nil, viewport: CGSize(width: 390, height: 800), insets: .zero, sheetHeight: nil)) == .init())
        #expect(plan.update(DayFitKey(bounds: route, viewport: .zero, insets: .zero, sheetHeight: nil)) == .init())
    }

    @Test("A changed route, rotation or notice fits again at the same sheet height")
    func refitsOnWhatChanged() {
        var plan = DayCameraPlan()
        _ = plan.update(key(sheet: 420))
        #expect(plan.update(key(moved, sheet: 420)).fit)
        #expect(plan.update(key(moved, viewport: CGSize(width: 844, height: 390), sheet: 420)).fit)
        #expect(plan.update(key(moved, viewport: CGSize(width: 844, height: 390), top: 160, sheet: 420)).fit)
        #expect(plan.update(key(moved, viewport: CGSize(width: 844, height: 390), top: 160, sheet: 420)) == .init())
    }

    @Test("A camera the owner moved is left alone until the route itself changes")
    func respectsADeliberateCamera() {
        var plan = DayCameraPlan()
        _ = plan.update(key())
        plan.userMovedCamera()
        #expect(plan.update(key(top: 160)) == .init())
        #expect(plan.update(key(viewport: CGSize(width: 844, height: 390))) == .init())
        #expect(plan.update(key(moved)).fit)
        // The new route starts a fresh, untouched camera.
        #expect(plan.update(key(moved, top: 200)).fit)
    }

    @Test("Opening the sheet keeps the camera to return to and fits above it")
    func opening() {
        var plan = DayCameraPlan()
        _ = plan.update(key())
        #expect(plan.update(key(sheet: 420)) == .init(saveCamera: true, fit: true))
        #expect(plan.update(key(sheet: 700)) == .init(fit: true))
    }

    @Test("Closing the sheet returns an untouched camera and keeps a panned one")
    func closing() {
        var plan = DayCameraPlan()
        _ = plan.update(key())
        _ = plan.update(key(sheet: 420))
        #expect(plan.update(key()) == .init(restoreCamera: true))

        var panned = DayCameraPlan()
        _ = panned.update(key())
        _ = panned.update(key(sheet: 420))
        panned.userMovedCamera()
        #expect(panned.update(key()) == .init())
        // Once closed, the panned camera still holds against a notice.
        #expect(panned.update(key(top: 160)) == .init())
    }

    @Test("Closing after the frame changed fits afresh instead of restoring a stale camera")
    func closingAfterRotation() {
        var plan = DayCameraPlan()
        _ = plan.update(key())
        _ = plan.update(key(sheet: 420))
        _ = plan.update(key(viewport: CGSize(width: 844, height: 390), sheet: 200))
        #expect(plan.update(key(viewport: CGSize(width: 844, height: 390))) == .init(fit: true))
    }

    @Test("A pan before the sheet opened still holds, and still returns on close")
    func panBeforeOpening() {
        var plan = DayCameraPlan()
        _ = plan.update(key())
        plan.userMovedCamera()
        #expect(plan.update(key(sheet: 420)) == .init(saveCamera: true))
        #expect(plan.update(key()) == .init(restoreCamera: true))
    }

    @Test("There is room for the route above the sheet only above the minimum")
    func room() {
        #expect(DayFitKey.hasRouteRoom(viewportHeight: 800, topInset: 100, bottomInset: 420 + 16))
        #expect(!DayFitKey.hasRouteRoom(viewportHeight: 800, topInset: 100, bottomInset: 700))
        #expect(DayFitKey.minimumRouteRoom == 120)
    }
}
