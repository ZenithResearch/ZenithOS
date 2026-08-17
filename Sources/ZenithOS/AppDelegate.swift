import AppKit

// MARK: - Feature protocol
// Every ZenithOS feature contributes menu items and manages its own lifecycle.
// Add new features here and register them in AppDelegate.features.
@MainActor
protocol ZenithFeature: AnyObject {
    var name: String { get }
    var menuItems: [NSMenuItem] { get }
    var needsTerminationPreparation: Bool { get }
    func setup()      // called once at launch
    func prepareForTermination() async -> Bool
    func teardown()   // called on quit
}

extension ZenithFeature {
    var needsTerminationPreparation: Bool { false }
    func prepareForTermination() async -> Bool { true }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var terminationPreparationInFlight = false

    // ── Registered features ────────────────────────────────────────────────
    // Add future features (dispatcher status, vault search, etc.) here.
    private lazy var features: [ZenithFeature] = [
        FaceTimeCaptureFeature()
    ]

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        features.forEach { $0.setup() }   // must run before buildStatusItem reads menuItems
        buildStatusItem()
    }

    func applicationWillTerminate(_ notification: Notification) {
        features.forEach { $0.teardown() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let pendingFeatures = features.filter(\.needsTerminationPreparation)
        guard !pendingFeatures.isEmpty else { return .terminateNow }
        guard !terminationPreparationInFlight else { return .terminateLater }

        terminationPreparationInFlight = true
        Task { @MainActor [weak self, weak sender] in
            guard let self, let sender else { return }
            var canTerminate = true
            for feature in pendingFeatures {
                if !(await feature.prepareForTermination()) {
                    canTerminate = false
                }
            }
            self.terminationPreparationInFlight = false
            sender.reply(toApplicationShouldTerminate: canTerminate)
        }
        return .terminateLater
    }

    // MARK: Menu bar

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "ZenithOS")
            button.image?.isTemplate = true
        }

        menu = NSMenu()

        // Header
        let title = NSMenuItem(title: "ZenithOS", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())

        // Feature sections
        for feature in features {
            let header = NSMenuItem(title: feature.name, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            feature.menuItems.forEach { menu.addItem($0) }
            menu.addItem(.separator())
        }

        // Quit
        menu.addItem(NSMenuItem(title: "Quit ZenithOS", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        statusItem.menu = menu
    }
}
