import AppKit
import Combine

@MainActor
final class FaceTimeCaptureFeature: ZenithFeature {

    let name = "FaceTime Capture"

    private let manager = FaceTimeCaptureManager()
    private let hud     = HUDWindow()

    private var startItem:  NSMenuItem!
    private var stopItem:   NSMenuItem!
    private var openItem:   NSMenuItem!
    private var deleteItem: NSMenuItem!
    private var hudItem:    NSMenuItem!
    private var statusItem: NSMenuItem!
    private var cancellables = Set<AnyCancellable>()

    var menuItems: [NSMenuItem] {
        [startItem, stopItem, openItem, deleteItem, hudItem, statusItem]
    }

    func setup() {
        startItem  = NSMenuItem(title: "▶  Start Recording",   action: #selector(start),    keyEquivalent: "r")
        stopItem   = NSMenuItem(title: "■  Stop Recording",    action: #selector(stop),     keyEquivalent: ".")
        openItem   = NSMenuItem(title: "Open Last Transcript", action: #selector(openLast), keyEquivalent: "")
        deleteItem = NSMenuItem(title: "Move Last Capture to Trash…", action: #selector(deleteLast), keyEquivalent: "")
        hudItem    = NSMenuItem(title: "Show HUD",             action: #selector(toggleHUD),keyEquivalent: "h")
        statusItem = NSMenuItem(title: "Idle",                 action: nil,                 keyEquivalent: "")

        [startItem, stopItem, openItem, deleteItem, hudItem, statusItem].forEach { $0?.target = self }
        stopItem.isEnabled   = false
        openItem.isEnabled   = false
        deleteItem.isEnabled = false
        statusItem.isEnabled = false

        hud.onToggle = { [weak self] in
            guard let self else { return }
            switch self.manager.state {
            case .idle:      self.requestCaptureStart()
            case .recording: self.manager.stopCapture()
            case .incompleteActive: self.manager.retryIncompleteStop()
            case .starting, .stopping, .incomplete: break
            }
        }

        manager.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.hud.setState(state, message: self.manager.statusMessage)
                self.syncMenuState()
                if state.requiresVisibleHUD {
                    self.hud.show()
                }
            }
            .store(in: &cancellables)

        manager.$statusMessage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] msg in
                guard let self else { return }
                self.statusItem.title = "  \(msg)"
                self.hud.setStatusMessage(msg, state: self.manager.state)
            }
            .store(in: &cancellables)

        manager.$lastTranscriptURL
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncOpenItem() }
            .store(in: &cancellables)

        manager.$lastCaptureBundle
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncMenuState() }
            .store(in: &cancellables)

        manager.$deletionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncMenuState() }
            .store(in: &cancellables)

        manager.$incompleteCaptureURLs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncOpenItem() }
            .store(in: &cancellables)
    }

    func teardown() {
        hud.hide(force: true)
        cancellables.removeAll()
    }

    var needsTerminationPreparation: Bool {
        manager.needsTerminationPreparation
    }

    func prepareForTermination() async -> Bool {
        guard manager.needsTerminationPreparation else { return true }

        let captureNeedsHUD = manager.state != .idle
        if captureNeedsHUD { hud.show() }
        let canTerminate = await manager.prepareForTermination()
        hud.setState(manager.state, message: manager.statusMessage)

        if !canTerminate {
            if captureNeedsHUD { hud.show() }
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "ZenithOS could not safely finish quitting"
            alert.informativeText = manager.statusMessage
            alert.addButton(withTitle: "Return to ZenithOS")
            if manager.deletionRequiresRecovery {
                alert.addButton(withTitle: "Retry Move to Trash")
            } else if manager.state == .incompleteActive {
                alert.addButton(withTitle: "Retry Capture Shutdown")
            } else if !manager.incompleteCaptureURLs.isEmpty {
                alert.addButton(withTitle: "Reveal Recovery Files")
            }
            if alert.runModal() == .alertSecondButtonReturn {
                if manager.deletionRequiresRecovery {
                    requestLastCaptureDeletion()
                } else if manager.state == .incompleteActive {
                    manager.retryIncompleteStop()
                } else {
                    revealIncompleteCapture()
                }
            }
        }
        return canTerminate
    }

    // MARK: - Actions

    @objc private func start()     { requestCaptureStart() }
    @objc private func stop()      { manager.stopCapture() }
    @objc private func deleteLast() { requestLastCaptureDeletion() }
    @objc private func openLast()  {
        if manager.state == .incompleteActive {
            manager.retryIncompleteStop()
            return
        }
        if !manager.incompleteCaptureURLs.isEmpty {
            revealIncompleteCapture()
            return
        }
        guard let url = manager.lastTranscriptURL else { return }
        NSWorkspace.shared.open(url)
    }
    @objc private func toggleHUD() {
        guard !manager.state.requiresVisibleHUD else {
            hud.show()
            return
        }
        if hud.isVisible { hud.hide(); hudItem.title = "Show HUD" }
        else             { hud.show(); hudItem.title = "Hide HUD" }
    }

    /// Both the menu item and HUD button route through this single per-session
    /// confirmation. Cancel is deliberately the first/default button.
    private func requestCaptureStart() {
        guard manager.canStartCapture else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Confirm consent before recording"
        alert.informativeText = """
            ZenithOS records your microphone and system output from the full display. \
            System audio can include apps other than FaceTime. Start only after every \
            participant has consented to this recording.
            """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Start Recording")

        guard alert.runModal() == .alertSecondButtonReturn else { return }
        manager.startCapture()
        hud.show()
    }

    /// Every deletion trigger routes through this confirmation. Cancel is the
    /// first/default action, and the manager rechecks the authoritative state
    /// after the modal alert's nested event loop returns.
    private func requestLastCaptureDeletion() {
        guard manager.canDeleteLastCapture else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move last capture to Trash?"
        alert.informativeText = """
            ZenithOS will use the saved capture identity to move its transcript and audio \
            to the macOS Trash and remove its asset-index records. Moved files remain \
            recoverable until Trash is emptied.
            """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move to Trash")

        guard alert.runModal() == .alertSecondButtonReturn,
              manager.canDeleteLastCapture
        else { return }
        manager.deleteLastCapture()
    }

    // MARK: - State sync

    private func syncMenuState() {
        switch manager.state {
        case .idle:
            startItem.isEnabled = manager.canStartCapture
            stopItem.isEnabled  = false
            hudItem.isEnabled   = true
            hudItem.title       = hud.isVisible ? "Hide HUD" : "Show HUD"
            hud.setStartEnabled(manager.canStartCapture)
        case .starting:
            startItem.isEnabled = false
            stopItem.isEnabled  = false
            hudItem.isEnabled   = false
            hudItem.title       = "HUD Visible While Capturing"
        case .stopping:
            startItem.isEnabled = false
            stopItem.isEnabled  = false
            hudItem.isEnabled   = false
            hudItem.title       = "HUD Visible While Capturing"
        case .recording:
            startItem.isEnabled = false
            stopItem.isEnabled  = true
            hudItem.isEnabled   = false
            hudItem.title       = "HUD Visible While Capturing"
        case .incompleteActive:
            startItem.isEnabled = false
            stopItem.isEnabled  = false
            hudItem.isEnabled   = false
            hudItem.title       = "HUD Visible While Shutdown Is Incomplete"
            hud.setStartEnabled(false)
        case .incomplete:
            startItem.isEnabled = false
            stopItem.isEnabled  = false
            hudItem.isEnabled   = true
            hudItem.title       = hud.isVisible ? "Hide HUD" : "Show HUD"
            hud.setStartEnabled(false)
        }
        syncOpenItem()
        syncDeletionItem()
    }

    private func syncOpenItem() {
        if manager.deletionIsRunning || manager.deletionRequiresRecovery {
            openItem.title = "Open Last Transcript"
            openItem.isEnabled = false
        } else if manager.state == .incompleteActive {
            openItem.title = "Retry Capture Shutdown"
            openItem.isEnabled = true
        } else if !manager.incompleteCaptureURLs.isEmpty {
            openItem.title = "Reveal Incomplete Capture"
            openItem.isEnabled = true
        } else {
            openItem.title = "Open Last Transcript"
            openItem.isEnabled = manager.lastTranscriptURL != nil
        }
    }

    private func syncDeletionItem() {
        deleteItem.title = "Move Last Capture to Trash…"
        deleteItem.isEnabled = manager.canDeleteLastCapture
    }

    private func revealIncompleteCapture() {
        let existing = manager.incompleteCaptureURLs.filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        guard !existing.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(existing)
    }
}
