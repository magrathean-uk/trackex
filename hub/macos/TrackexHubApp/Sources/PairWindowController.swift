import AppKit
import CoreImage.CIFilterBuiltins

/// "Pair a Phone": a single-use invitation drawn as a QR code (the exact JSON line the phone's
/// scanner reads), its hub address and a countdown. The code lives only in this window; closing
/// the window forgets it. A new paired device closes the code early.
final class PairWindowController: NSWindowController, NSWindowDelegate {
    private static let qrSide: CGFloat = 300

    private let service: HubService
    private let queue: DispatchQueue
    private let imageView = NSImageView()
    private let addressLabel = NSTextField(labelWithString: "")
    private let countdownLabel = NSTextField(labelWithString: "")
    private var invitation: HubInvitation?
    private var baselineDevices: Int?
    private var timer: Timer?
    private var ticks = 0

    init(service: HubService, queue: DispatchQueue) {
        self.service = service
        self.queue = queue
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Pair a Phone"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentView = makeContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func makeContent() -> NSView {
        let intro = NSTextField(wrappingLabelWithString:
            "On your iPhone, open Trackex, choose to pair with a hub and scan this code. "
                + "The phone must be on the same network as this Mac.")
        imageView.imageScaling = .scaleNone
        imageView.setAccessibilityLabel("Pairing QR code")
        imageView.widthAnchor.constraint(equalToConstant: Self.qrSide).isActive = true
        imageView.heightAnchor.constraint(equalToConstant: Self.qrSide).isActive = true
        addressLabel.textColor = .secondaryLabelColor
        addressLabel.isSelectable = true
        countdownLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let newCode = NSButton(title: "New Code", target: self, action: #selector(newCode))
        let done = NSButton(title: "Done", target: self, action: #selector(done))
        done.keyEquivalent = "\r"
        let buttons = NSStackView(views: [newCode, done])
        let stack = NSStackView(views: [intro, imageView, addressLabel, countdownLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        intro.preferredMaxLayoutWidth = 340
        return stack
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        if invitation == nil { newCode() }
    }

    @objc private func newCode() {
        invitation = nil
        imageView.image = nil
        countdownLabel.stringValue = "Creating a code…"
        addressLabel.stringValue = ""
        let service = service
        queue.async {
            let devices = service.status()?.devicesActive
            let result = Result { try service.invite() }
            DispatchQueue.main.async { self.show(result, devices: devices) }
        }
    }

    private func show(_ result: Result<HubInvitation, Error>, devices: Int?) {
        guard window?.isVisible == true else { return }
        switch result {
        case .success(let invitation):
            self.invitation = invitation
            baselineDevices = devices
            imageView.image = Self.qrImage(invitation.line, side: Self.qrSide)
            addressLabel.stringValue = invitation.hubURL
            startTimer()
        case .failure(let error):
            countdownLabel.stringValue = "\(error)"
        }
    }

    private func startTimer() {
        timer?.invalidate()
        ticks = 0
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func tick() {
        guard let invitation else { return }
        let left = Int(invitation.expiresAt.timeIntervalSinceNow.rounded(.down))
        if left <= 0 {
            expire("Code expired. Choose New Code for another.")
            return
        }
        countdownLabel.stringValue = String(format: "Single use. Expires in %d:%02d", left / 60, left % 60)
        ticks += 1
        if ticks % 3 == 0 { checkPaired() }
    }

    /// A rise in active devices means the phone used the code.
    private func checkPaired() {
        guard let baseline = baselineDevices else { return }
        let service = service
        queue.async {
            let now = service.status()?.devicesActive
            DispatchQueue.main.async {
                if let now, now > baseline, self.invitation != nil {
                    self.expire("Phone paired.")
                }
            }
        }
    }

    private func expire(_ message: String) {
        timer?.invalidate()
        timer = nil
        invitation = nil
        imageView.image = nil
        countdownLabel.stringValue = message
    }

    @objc private func done() { close() }

    func windowWillClose(_ notification: Notification) {
        expire("")
        addressLabel.stringValue = ""
    }

    static func qrImage(_ line: String, side: CGFloat) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(line.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale = max(1, (side / output.extent.width).rounded(.down))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let representation = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
    }
}
