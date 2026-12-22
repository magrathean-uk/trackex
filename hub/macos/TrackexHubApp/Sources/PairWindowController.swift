import AppKit
import CoreImage.CIFilterBuiltins

/// "Pair a Phone": a single-use invitation drawn as a QR code (the exact JSON line the phone's
/// scanner reads), its hub address and a countdown. The code lives only in this window; closing
/// the window forgets it. The window never says which phone paired: the hub reports only a count of
/// paired devices, so a rise is reported as a neutral note and the owner checks the phone
/// (`PairingFlow` holds the rules and ties every result to the code on screen).
final class PairWindowController: NSWindowController, NSWindowDelegate {
    private static let qrSide: CGFloat = 300
    private static let contentWidth: CGFloat = 340
    private static let inset: CGFloat = 20

    private let service: HubService
    private let queue: DispatchQueue
    /// Polls only read, and have a queue of their own so a slow one never stands ahead of New Code.
    private let pollQueue = DispatchQueue(label: "com.magrathean.trackex.hub.app.pair-poll")
    private let imageView = NSImageView()
    /// The host, wrapping and selectable so a long name stays whole and can be copied.
    private let addressLabel = NSTextField(wrappingLabelWithString: "")
    private let countdownLabel = NSTextField(wrappingLabelWithString: "")
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private let newCodeButton = NSButton()
    private var invitation: HubInvitation?
    private var flow = PairingFlow()
    private var timer: Timer?

    init(service: HubService, queue: DispatchQueue) {
        self.service = service
        self.queue = queue
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.contentWidth + 2 * Self.inset, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Pair a Phone"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentView = makeContent()
        fitWindow()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func makeContent() -> NSView {
        let intro = NSTextField(wrappingLabelWithString:
            "Scan with Trackex on your iPhone. The phone must be on the same network as this Mac.")
        imageView.imageScaling = .scaleNone
        imageView.setAccessibilityLabel("Pairing QR code")
        imageView.widthAnchor.constraint(equalToConstant: Self.qrSide).isActive = true
        imageView.heightAnchor.constraint(equalToConstant: Self.qrSide).isActive = true
        addressLabel.textColor = .secondaryLabelColor
        addressLabel.isSelectable = true
        addressLabel.alignment = .center
        countdownLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        countdownLabel.alignment = .center
        countdownLabel.isSelectable = true
        noteLabel.alignment = .center
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.isHidden = true
        intro.alignment = .center
        newCodeButton.title = "New Code"
        newCodeButton.bezelStyle = .rounded
        newCodeButton.target = self
        newCodeButton.action = #selector(newCode)
        let done = NSButton(title: "Done", target: self, action: #selector(done))
        done.keyEquivalent = "\r"
        let buttons = NSStackView(views: [newCodeButton, done])
        let stack = NSStackView(views: [intro, imageView, addressLabel, countdownLabel, noteLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: Self.inset, left: Self.inset, bottom: Self.inset, right: Self.inset)
        // The wrapping labels take the content width; the height follows what they hold.
        for label in [intro, addressLabel, countdownLabel, noteLabel] {
            label.preferredMaxLayoutWidth = Self.contentWidth
            label.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        }
        window?.initialFirstResponder = newCodeButton
        return stack
    }

    /// The window is as tall as its content: a long host, error or note wraps and the window grows with it.
    private func fitWindow() {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        window.setContentSize(NSSize(width: Self.contentWidth + 2 * Self.inset, height: size.height))
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        if invitation == nil && flow.phase != .creating { newCode() }
    }

    @objc private func newCode() {
        let generation = flow.beginCode()
        timer?.invalidate()
        timer = nil
        invitation = nil
        imageView.image = nil
        countdownLabel.stringValue = "Creating a code…"
        addressLabel.stringValue = ""
        showNote(nil)
        let service = service
        queue.async {
            let result = Result { try service.invite() }
            DispatchQueue.main.async { self.show(result, generation: generation) }
        }
    }

    private func show(_ result: Result<HubInvitation, Error>, generation: Int) {
        guard window?.isVisible == true else { return }
        switch result {
        case .success(let invitation):
            guard flow.codeCreated(generation: generation, expiresAt: invitation.expiresAt) else { return }
            self.invitation = invitation
            imageView.image = Self.qrImage(invitation.line, side: Self.qrSide)
            addressLabel.stringValue = invitation.hubURL
            startTimer()
        case .failure(let error):
            guard flow.codeFailed(generation: generation, message: "\(error)") else { return }
            countdownLabel.stringValue = "\(error)"
            showNote("Choose New Code to try again.")
        }
        fitWindow()
    }

    private func startTimer() {
        timer?.invalidate()
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func tick() {
        switch flow.tick(now: Date()) {
        case .nothing:
            return
        case .expired:
            expire("Code expired.")
            return
        case .countdown(let seconds):
            countdownLabel.stringValue = PairingFlow.countdownText(seconds: seconds)
        }
        if let generation = flow.pollIfDue() { checkPaired(generation: generation) }
    }

    /// A rise in the paired-device count is a hint, not proof that this phone used this code: the window says so
    /// and leaves the code alone. At most one poll is out; its result is dropped unless it is for the code now shown.
    private func checkPaired(generation: Int) {
        let service = service
        pollQueue.async {
            let devices = service.status()?.devicesActive
            DispatchQueue.main.async {
                if self.flow.pollFinished(generation: generation, devices: devices) {
                    self.showNote(PairingFlow.countRoseNote)
                }
            }
        }
    }

    private func showNote(_ text: String?) {
        noteLabel.stringValue = text ?? ""
        noteLabel.isHidden = text == nil
        fitWindow()
    }

    private func expire(_ message: String) {
        timer?.invalidate()
        timer = nil
        invitation = nil
        imageView.image = nil
        countdownLabel.stringValue = message
        if !message.isEmpty { showNote("Choose New Code to pair a phone.") }
    }

    @objc private func done() { close() }

    /// Escape closes the window, as Done does.
    override func cancelOperation(_ sender: Any?) { close() }

    func windowWillClose(_ notification: Notification) {
        flow.close()
        expire("")
        addressLabel.stringValue = ""
        showNote(nil)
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
