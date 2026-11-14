import CoreLocation
import CoreMotion
import Foundation
import UIKit
import UserNotifications

/// Where each first-run permission stands, as far as onboarding needs to know.
enum PermissionAnswer: Sendable, Equatable {
    case notAsked
    case granted
    /// Answered, but less than trackex needs (Location While Using or imprecise).
    case limited
    case refused
}

/// The permission facts onboarding and Settings read.
struct PermissionFacts: Sendable, Equatable {
    var location: PermissionAnswer
    var motion: PermissionAnswer
    var notifications: PermissionAnswer
}

/// The Location setting as iOS reports it now: the authorisation and the accuracy. The map's stop
/// banner reads it whenever the app becomes active.
struct LocationSetting: Sendable, Equatable {
    var authorisation: CLAuthorizationStatus
    var accuracy: CLAccuracyAuthorization

    /// Tracking runs only with Location set to Always and Precise Location on.
    var allowsTracking: Bool { authorisation == .authorizedAlways && accuracy == .fullAccuracy }

    /// The launch argument the UI tests pass, followed by one of `always`, `whileUsing`, `off` or
    /// `preciseOff`, so they set the Location setting without driving the iOS Settings app.
    static let uiTestArgument = "-trackexUITestLocation"

    /// The setting the UI tests passed at launch; Debug builds only, so a release build always reads iOS.
    static func uiTestOverride(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> LocationSetting? {
        #if DEBUG
        guard let index = arguments.firstIndex(of: uiTestArgument), arguments.indices.contains(index + 1) else {
            return nil
        }
        return LocationSetting(uiTestValue: arguments[index + 1])
        #else
        return nil
        #endif
    }
}

// In an extension so the struct keeps its memberwise initialiser.
extension LocationSetting {
    /// The setting a UI-test value names, or nil for any other value.
    init?(uiTestValue value: String) {
        switch value {
        case "always": self.init(authorisation: .authorizedAlways, accuracy: .fullAccuracy)
        case "whileUsing": self.init(authorisation: .authorizedWhenInUse, accuracy: .fullAccuracy)
        case "off": self.init(authorisation: .denied, accuracy: .fullAccuracy)
        case "preciseOff": self.init(authorisation: .authorizedAlways, accuracy: .reducedAccuracy)
        default: return nil
        }
    }
}

/// Asks iOS for Location (Always), Motion and notifications and reports the answers.
@MainActor
final class PermissionRequester: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let motion = CMMotionActivityManager()
    private var waiting: [CheckedContinuation<Void, Never>] = []

    override init() {
        super.init()
        manager.delegate = self
    }

    func facts() async -> PermissionFacts {
        PermissionFacts(location: locationAnswer(), motion: motionAnswer(), notifications: await notificationAnswer())
    }

    func locationAnswer() -> PermissionAnswer {
        switch manager.authorizationStatus {
        case .notDetermined: .notAsked
        case .authorizedAlways: manager.accuracyAuthorization == .fullAccuracy ? .granted : .limited
        case .authorizedWhenInUse: .limited
        default: .refused
        }
    }

    func motionAnswer() -> PermissionAnswer {
        switch CMMotionActivityManager.authorizationStatus() {
        case .notDetermined: .notAsked
        case .authorized: .granted
        default: .refused
        }
    }

    func notificationAnswer() async -> PermissionAnswer {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .refused
        default: .granted
        }
    }

    /// Shows the Location prompt (Always) and returns once G answered it.
    func requestLocation() async -> PermissionAnswer {
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { continuation in
                waiting.append(continuation)
                manager.requestAlwaysAuthorization()
            }
        } else if manager.authorizationStatus == .authorizedWhenInUse {
            // The upgrade prompt shows at most once; without an answer it returns at once.
            manager.requestAlwaysAuthorization()
        }
        return locationAnswer()
    }

    /// Shows the Motion prompt through a one-off activity query and returns once G answered it.
    func requestMotion() async -> PermissionAnswer {
        guard CMMotionActivityManager.isActivityAvailable(), motionAnswer() == .notAsked else { return motionAnswer() }
        let now = Date()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            motion.queryActivityStarting(from: now.addingTimeInterval(-60), to: now, to: .main) { _, _ in
                continuation.resume()
            }
        }
        return motionAnswer()
    }

    func requestNotifications() async -> PermissionAnswer {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        return await notificationAnswer()
    }

    /// The current Location authorisation and accuracy, read from a fresh manager, or the UI tests' setting.
    static func currentLocationSetting() -> LocationSetting {
        if let override = LocationSetting.uiTestOverride() { return override }
        let manager = CLLocationManager()
        return LocationSetting(authorisation: manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
    }

    static func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let determined = manager.authorizationStatus != .notDetermined
        // Delivered on the main run loop, where the manager was made.
        MainActor.assumeIsolated {
            guard determined else { return }
            let resumed = waiting
            waiting = []
            resumed.forEach { $0.resume() }
        }
    }
}
