import AVFoundation
import SwiftUI
import TrackexCore
import VisionKit

/// The live camera view that reads QR codes (VisionKit) until one passes `accepts`. A code that does not
/// (a poster, a Wi-Fi code) is reported through `ignored` and scanning goes on; a scanner that cannot start
/// reports `failed`. Only shown where `DataScannerViewController.isSupported` and the camera is allowed.
struct QRScannerView: UIViewControllerRepresentable {
    let accepts: (String) -> Bool
    let ignored: () -> Void
    let found: (String) -> Void
    let failed: (any Error) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], recognizesMultipleItems: false)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.startIfNeeded(scanner)
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let scannerView: QRScannerView
        private var delivered = false
        private var startFailed = false

        init(_ scannerView: QRScannerView) { self.scannerView = scannerView }

        func startIfNeeded(_ scanner: DataScannerViewController) {
            guard !scanner.isScanning, !startFailed else { return }
            do {
                try scanner.startScanning()
            } catch {
                startFailed = true
                // Not while SwiftUI is updating the view.
                Task { @MainActor in scannerView.failed(error) }
            }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            deliver(addedItems)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            deliver([item])
        }

        private func deliver(_ items: [RecognizedItem]) {
            guard !delivered else { return }
            for case let .barcode(code) in items {
                guard let text = code.payloadStringValue else { continue }
                if scannerView.accepts(text) {
                    delivered = true
                    scannerView.found(text)
                    return
                }
                scannerView.ignored()
            }
        }
    }
}

/// What asking for the camera came to, with the words for each outcome that stops the scan. Paste and photo are
/// always offered beside it.
enum CameraAccess: Equatable {
    case ready, denied, restricted, unavailable

    /// Asks the first time (the system prompt), then says whether the live scanner can open.
    @MainActor static func request() async -> CameraAccess {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { return .denied }
        case .denied:
            return .denied
        case .restricted:
            // Screen Time or a device profile: the Settings page cannot change it.
            return .restricted
        default:
            break
        }
        return DataScannerViewController.isSupported && DataScannerViewController.isAvailable ? .ready : .unavailable
    }

    /// The line shown when the scan cannot start; nil when it can.
    var message: String? {
        switch self {
        case .ready: nil
        case .denied: "Camera access is off for Trackex. Turn it on in Settings, or paste the invitation or choose a photo."
        case .restricted: PairingMessage.cameraRestricted
        case .unavailable: "The camera cannot scan here. Paste the invitation or choose a photo of its QR code."
        }
    }
}

/// The two facts a person compares with their hub before pairing: where it is and the start of its certificate
/// fingerprint (the invitation's `tls_pin`, a SHA-256 in lowercase hex).
struct InvitationSummary: Equatable {
    let host: String
    let fingerprintPrefix: String

    init(_ invitation: HubInvitation) {
        self.init(hubURL: invitation.hubURL, tlsPin: invitation.tlsPin)
    }

    init(hubURL: URL, tlsPin: String) {
        var host = hubURL.host(percentEncoded: false) ?? hubURL.absoluteString
        if host.contains(":") { host = "[\(host)]" }
        if let port = hubURL.port { host += ":\(port)" }
        self.host = host
        fingerprintPrefix = Self.fingerprintPrefix(of: tlsPin)
    }

    /// The first four bytes as upper-case pairs, then an ellipsis character after them.
    static func fingerprintPrefix(of pin: String, bytes: Int = 4) -> String {
        let digits = Array(pin.uppercased())
        let pairs = stride(from: 0, to: min(digits.count, bytes * 2), by: 2).map { start in
            String(digits[start..<min(start + 2, digits.count)])
        }
        return pairs.joined(separator: " ") + " \u{2026}"
    }
}
