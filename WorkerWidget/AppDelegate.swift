import Cocoa
import Combine
import Sparkle
import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate, SPUStandardUserDriverDelegate {
    var statusBarItem: NSStatusItem?
    var popover: NSPopover?
    private var statusBarMenu: NSMenu?
    private var cancellables = Set<AnyCancellable>()
    private var hasPendingUpdateBadge = false
    private var currentMenuBarState: DataManager.MenuBarState = .normal

    lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: self
    )

    // MARK: - Sparkle Gentle Reminders

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate || !state.userInitiated {
            hasPendingUpdateBadge = true
            updateStatusBarAppearance()
        }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        hasPendingUpdateBadge = false
        updateStatusBarAppearance()
    }

    // MARK: - App Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationManager.shared.requestNotificationPermission()
        DiagnosticsManager.shared.log(.info, category: "app", message: "Application did finish launching")

        // Materialize the Sparkle controller now so background checks run
        // and `canCheckForUpdates` has settled to true by the time Settings
        // first opens.
        _ = updaterController

        // Only fire the launch refresh / auto-refresh timer once the user
        // has saved a key. Otherwise every refresh would cascade into a
        // keychain read that macOS may prompt on. The first save in
        // SettingsView starts auto-refresh itself.
        if KeychainManager.isApiKeyConfigured {
            Task {
                await DataManager.shared.refreshBuildHistory(force: true)
                DataManager.shared.startPeriodicRefresh()
            }
        }

        let popover = NSPopover()
        popover.contentSize = NSSize(width: 400, height: 500)
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: BuildHistoryView())
        self.popover = popover

        statusBarItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusBarItem?.button {
            button.action = #selector(statusBarButtonClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.target = self

            updateStatusBarAppearance()
        }

        let menu = NSMenu()
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let versionItem = NSMenuItem(title: "Version \(shortVersion) (\(buildVersion))", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit WorkerWidget", action: #selector(quitApp), keyEquivalent: "q"))
        statusBarItem?.menu = nil
        self.statusBarMenu = menu

        DataManager.shared.$menuBarState
            .receive(on: RunLoop.main)
            .sink { [weak self] menuBarState in
                self?.currentMenuBarState = menuBarState
                self?.updateStatusBarAppearance()
            }
            .store(in: &cancellables)
    }

    @objc func statusBarButtonClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }

        if event.type == .rightMouseUp {
            // Show context menu on right-click
            if let menu = statusBarMenu {
                statusBarItem?.menu = menu
                statusBarItem?.button?.performClick(nil)
                statusBarItem?.menu = nil
            }
            return
        }

        guard let popover = popover else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            Task { await DataManager.shared.refreshIfOlder(than: 30) }
        }
    }

    @objc private func checkForUpdates() {
        // Accessory (LSUIElement) apps don't auto-activate, so Sparkle's update
        // window can appear behind the frontmost app. Bring ourselves forward first.
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(nil)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func updateStatusBarAppearance() {
        guard let button = statusBarItem?.button else { return }

        let imageName: String
        let accessibilityDescription: String
        let tintColor: NSColor?

        switch currentMenuBarState {
        case .failed:
            imageName = "cloud.fill"
            accessibilityDescription = "Recent build failed"
            tintColor = .systemRed
        case .inProgress:
            imageName = "cloud.fill"
            accessibilityDescription = "Build in progress"
            tintColor = .systemBlue
        case .normal:
            imageName = hasPendingUpdateBadge ? "cloud.fill" : "cloud"
            accessibilityDescription = hasPendingUpdateBadge ? "Update available" : "WorkerWidget"
            tintColor = nil
        }

        guard let image = NSImage(systemSymbolName: imageName, accessibilityDescription: accessibilityDescription) else {
            button.image = nil
            button.title = "WW"
            return
        }
        image.size = NSSize(width: 18, height: 18)

        // Never rely on contentTintColor to reset to the automatic template tint —
        // on a status bar button it doesn't reliably restore, leaving the template
        // drawn in black (invisible on a dark/translucent menu bar). Instead, bake
        // the alert color into the image and keep a clean template for the normal state.
        button.contentTintColor = nil

        if let tintColor {
            let config = NSImage.SymbolConfiguration(paletteColors: [tintColor])
            let colored = image.withSymbolConfiguration(config) ?? image
            colored.size = NSSize(width: 18, height: 18)
            colored.isTemplate = false
            button.image = colored
        } else {
            image.isTemplate = true // auto-adapts to the menu bar appearance
            button.image = image
        }
    }
}
