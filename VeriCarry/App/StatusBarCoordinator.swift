import AppKit
import SwiftUI
import Combine
import VeriCarryRuntimeContract

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // A live 700 MB DB costs 1.9 s per full integrity_check; the server opens a
        // connection per request. The product process memoizes: full-check a carrier
        // every 5 minutes, other opens probe page 1. Contract tests keep full checks.
        ESISDatabase.openIntegrityPolicy = .memoized(ttl: 300)
        // Generation-environment bootstrap gate (VERICARRY_ENV_BOOTSTRAP=1):
        // provisions the managed tree, llama.cpp, hf, and the blank ES/IS
        // database (+ optional VERICARRY_WORKROOT registration), then exits. It
        // is the one-command path from a bare install to a root where
        // Execution State / Information Space can run; it never starts a model
        // or a listener.
        let envBootstrap = EnvBootstrapEntry.evaluate()
        if envBootstrap.requested {
            guard envBootstrap.valid else {
                FileHandle.standardError.write(
                    ("env-bootstrap fail-closed: " + (envBootstrap.error ?? "unknown") + "\n")
                        .data(using: .utf8)!)
                exit(2)
            }
            FileHandle.standardError.write("env-bootstrap-entered\n".data(using: .utf8)!)
            Task { @MainActor in
                let code = await EnvBootstrapEntry.run()
                exit(code)
            }
            return
        }
        // LOCALB local-management gate (env-gated, isolated roots only). The
        // product ships the first-run ceremony / pairing primitives but no
        // surface called them, so a never-activated host could not bind its
        // listener at all. This gate only routes an explicit operator command
        // to those existing APIs; it never activates on an ordinary launch.
        let management = LocalBManagementEntry.evaluate()
        if management.requested {
            guard let role = management.role else {
                FileHandle.standardError.write(
                    ("localb-mgmt fail-closed: " + (management.error ?? "unknown") + "\n").data(using: .utf8)!)
                exit(2)
            }
            FileHandle.standardError.write(
                ("localb-mgmt-entered role=\(role.rawValue) pid=\(getpid())\n").data(using: .utf8)!)
            Task { @MainActor in
                let code = await LocalBManagementEntry.run(role: role)
                exit(code)
            }
            return
        }
        // The recovery cutoff must predate every listener opened by this process.
        // Bootstrap runs in the background, so sampling Date() inside it could
        // otherwise abandon a request that arrived during startup.
        // Lifecycle self-check: asserts the transition table on a scratch
        // coordinator, so a broken table shows up at launch, in Release too.
        RuntimeLifecycleCoordinator.demoSelfCheck()
        // Digest render budgets are a launch-time read: they shape the fold, so
        // applying a change mid-conversation would rewrite the rendered prefix.
        // A hand-edited file is a trust boundary — `Budgets` clamps to its floors.
        let tuning = RuntimeConfig.tuning
        let builtin = MechanicalDigest.Budgets()
        MechanicalDigest.budgets = MechanicalDigest.Budgets(
            headChars: tuning.digestHeadChars,
            tailChars: tuning.digestTailChars,
            totalBudget: tuning.digestTotalBudgetChars,
            lineCap: tuning.digestLineCapChars)
        // Built-ins ride along so a file edit is visible by comparison, and a
        // clamped value says so instead of reading back as if it were applied.
        let clamped = MechanicalDigest.budgets.headChars != tuning.digestHeadChars
            || MechanicalDigest.budgets.tailChars != tuning.digestTailChars
            || MechanicalDigest.budgets.totalBudget != tuning.digestTotalBudgetChars
            || MechanicalDigest.budgets.lineCap != tuning.digestLineCapChars
        RuntimeTraceLogger.shared.trace(
            "[DIGEST_BUDGET] head=\(MechanicalDigest.budgets.headChars)"
                + " tail=\(MechanicalDigest.budgets.tailChars)"
                + " total=\(MechanicalDigest.budgets.totalBudget)"
                + " line=\(MechanicalDigest.budgets.lineCap)"
                + " builtin=\(builtin.headChars)/\(builtin.tailChars)"
                + "/\(builtin.totalBudget)/\(builtin.lineCap)"
                + " clamped=\(clamped ? 1 : 0)")
        let processLaunchStartedAt = Date()
        StatusBarCoordinator.shared.start()
        if FirstRunWizard.isNeeded() {
            // First-run install wizard: work roots, external binaries into
            // bin/, full bootstrap, then the /Applications relocation. The
            // wizard drives the bootstrap itself; the background path below
            // runs on every later start.
            StatusBarCoordinator.shared.showWizardIfMissingMarker()
        }
        StatusBarCoordinator.shared.startInfoSpaceHostIfIdle()
        // Daily incremental IS refine: at the window, hand the increment refine to the front-end agent silently.
        ISRefineDaily.start()
        // Autonomous, idempotent bootstrap: the graph/schema layer first, then
        // the FULL generation environment (managed tree, llama.cpp, hf,
        // blank-database guarantee, LOCALB state). Every step is idempotent, an
        // installed binary short-circuits, and an existing database is never
        // reset.
        //
        // This is NOT off the main actor: `EnvManager` is `@MainActor`, so the
        // environment bootstrap runs there even from `Task.detached`; only the
        // synchronous runner is off-main. Moving the bootstrap itself is
        // separate work — it mutates main-actor state between awaits.
        Task.detached(priority: .utility) {
            _ = BootstrapRunner.launchIfNeeded(launchedAt: processLaunchStartedAt)
            _ = await EnvManager.shared.bootstrapGenerationEnvironment(workRoot: nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        CollectionLifecycle.shared.stop()
    }
}

/// AppKit owns the menu bar directly: NSStatusItem + NSPopover + NSWindow.
/// MenuBarExtra(.window) silently drops clicks after system sleep/wake:
/// performClick is accepted and the button highlights, but no panel is created.
@MainActor
final class StatusBarCoordinator: NSObject, NSPopoverDelegate, NSWindowDelegate {
    static let shared = StatusBarCoordinator()

    private let svc = Service.shared
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var settingsWindowController: NSWindowController?
    private var wizardWindowController: NSWindowController?
    private var cancellables: Set<AnyCancellable> = []
    private var popoverClosedAt = Date.distantPast
    private var autoWizardPrompted = false

    private override init() {
        super.init()
    }

    func start() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        item.button?.sendAction(on: [.leftMouseUp])
        statusItem = item

        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(
            rootView: MenuPanelView().environmentObject(svc)
        )
        popover.delegate = self

        // objectWillChange emits synchronously before the property change; a MainActor
        // Task hops to after the change completes before refreshing the icon.
        svc.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshIcon() }
            }
            .store(in: &cancellables)

        // The installer deletes the first-run marker and re-opens the app. When
        // `open` only activates an already-running instance, that process has
        // already passed the launch check and would skip the work-directory
        // step; re-checking on every activation closes that gap.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.showWizardIfMissingMarker()
                    self?.startInfoSpaceHostIfIdle()
                }
            }
            .store(in: &cancellables)
        refreshIcon()
    }

    /// Show the first-run wizard when the marker is gone but this session has
    /// not prompted yet; an already visible wizard is never reset.
    func showWizardIfMissingMarker() {
        guard FirstRunWizard.isNeeded(), !autoWizardPrompted else { return }
        if let window = wizardWindowController?.window, window.isVisible { return }
        autoWizardPrompted = true
        openWizardWindow()
    }

    /// Normal launch starts the model-less Information Space host; it stays down during
    /// the first-run wizard; activation on completion or installer relaunch starts it.
    func startInfoSpaceHostIfIdle() {
        guard !FirstRunWizard.isNeeded(), !svc.isRunning else { return }
        // An XCTest host app must not occupy the product port.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              NSClassFromString("XCTestCase") == nil
        else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.svc.isRunning else { return }
            await self.svc.startInformationSpaceService()
            // Launch starts only the gateway (/mcp, IS routes, cloud forwarding), loads
            // no weights. A human picks the model in the panel/menu: a cold prefill at
            // launch costs tens of GB and does not belong to opening the app.
        }
    }

    // MARK: - Icon

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }

        let name: String
        let color: NSColor

        if svc.status.hasPrefix("⚠️") {
            name = "exclamationmark.triangle.fill"
            color = .systemYellow
        } else if svc.isRunning, svc.hostMode == .model {
            // Local model running: solid green. Memory pressure is not surfaced as
            // orange/red; no UI reads memoryPressure, so the code does not write it.
            name = "bolt.fill"
            color = .systemGreen
        } else {
            // Information Space host (IS default on, HTTP fallback): hollow. A template
            // image, not fixed white, stays visible in light appearance; renders dark
            // or white per appearance. Hollow is monitoring; solid is local model.
            button.image = NSImage(
                systemSymbolName: "bolt", accessibilityDescription: "VeriCarry")
            button.image?.isTemplate = true
            return
        }

        let configuration = NSImage.SymbolConfiguration(paletteColors: [color])
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: "VeriCarry")?
            .withSymbolConfiguration(configuration)
    }

    // MARK: - Popover

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else if Date().timeIntervalSince(popoverClosedAt) > 0.25 {
            // .transient closes the panel on icon click; cooldown blocks action reopen.
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }

    // MARK: - Windows

    // MARK: - First-run wizard & environment entries

    func openWizardWindow() {
        NSApp.activate(ignoringOtherApps: true)
        // Always create a fresh wizard: a cached window retains stale step @State and
        // rerunning it opens directly on the completion page.
        if let controller = wizardWindowController {
            controller.window?.contentViewController = NSHostingController(
                rootView: FirstRunWizardView())
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentViewController: NSHostingController(
            rootView: FirstRunWizardView()
        ))
        window.title = "VeriCarry 安装向导"
        window.styleMask.insert(.resizable)
        window.setContentSize(NSSize(width: 720, height: 560))
        window.contentMinSize = NSSize(width: 560, height: 460)
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        let controller = NSWindowController(window: window)
        wizardWindowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)

        if let controller = settingsWindowController {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(contentViewController: NSHostingController(
            rootView: Settings().environmentObject(svc)
        ))
        window.title = "设置"
        window.styleMask.remove(.resizable) // matches .windowResizability(.contentSize)
        window.setContentSize(NSSize(width: 420, height: 600))
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false

        let controller = NSWindowController(window: window)
        settingsWindowController = controller
        controller.showWindow(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        popoverClosedAt = Date()
    }

    // Closing the window releases the controller so the view is rebuilt on reopen, matching WindowGroup semantics
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }

        if window === settingsWindowController?.window {
            window.delegate = nil
            settingsWindowController = nil
        }
    }
}
