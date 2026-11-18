import SwiftUI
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
