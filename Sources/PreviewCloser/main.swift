import AppKit
import Carbon.OpenScripting
import ServiceManagement
import os

/// Debug-level, so it costs nothing until you go looking for it:
///   log stream --predicate 'subsystem == "dev.fred.previewcloser"' --debug
let log = Logger(subsystem: "dev.fred.previewcloser", category: "watcher")

// Preview Closer
//
// Does one thing: quits Preview once it has no open documents.
//
// It asks Preview how many *documents* it has, over Apple events, not how many
// windows it has. Preview keeps a phantom window around after you close the last
// file, so any window-counting tool gets this wrong. Document count also survives
// display sleep, screen lock, minimising, full screen and other Spaces, which is
// where window-counting tools quit apps they shouldn't.

let previewBundleID = "com.apple.Preview"

// MARK: - Asking Preview how many documents it has

enum DocumentCount {
    case definite(Int)
    /// Preview didn't answer, or answered with an error. Never act on this.
    case unknown
}

/// Sends the Standard Suite `count documents` Apple event to a running app.
func documentCount(of app: NSRunningApplication, timeout: TimeInterval = 2.0) -> DocumentCount {
    guard !app.isTerminated else { return .unknown }

    var pid = app.processIdentifier
    guard
        let target = NSAppleEventDescriptor(
            descriptorType: typeKernelProcessID,
            bytes: &pid,
            length: MemoryLayout<pid_t>.size
        )
    else { return .unknown }

    let event = NSAppleEventDescriptor.appleEvent(
        withEventClass: AEEventClass(kAECoreSuite),
        eventID: AEEventID(kAECountElements),
        targetDescriptor: target,
        returnID: AEReturnID(kAutoGenerateReturnID),
        transactionID: AETransactionID(kAnyTransactionID)
    )
    // Direct object is the application itself; `each` says what to count.
    event.setParam(NSAppleEventDescriptor.null(), forKeyword: keyDirectObject)
    event.setParam(
        NSAppleEventDescriptor(typeCode: AEKeyword(0x646f_6375)),  // 'docu'
        forKeyword: AEKeyword(keyAEObjectClass))

    do {
        let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout)
        if let err = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)),
            err.int32Value != 0
        {
            return .unknown
        }
        // int32Value reads anything that isn't a number as 0, which would pass
        // for "no documents". Coerce first, so a non-number stays "don't know".
        guard let result = reply.paramDescriptor(forKeyword: keyDirectObject),
            let number = result.coerce(toDescriptorType: typeSInt32)
        else {
            return .unknown
        }
        return .definite(Int(number.int32Value))
    } catch {
        return .unknown
    }
}

// MARK: - Automation permission

enum Permission {
    case granted
    case denied
    case undetermined
}

func automationPermission(askUser: Bool) -> Permission {
    guard let desc = NSAppleEventDescriptor(bundleIdentifier: previewBundleID).aeDesc else {
        return .undetermined
    }
    let status = AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, askUser)
    switch status {
    case noErr: return .granted
    case OSStatus(errAEEventNotPermitted): return .denied
    default: return .undetermined
    }
}

// MARK: - The watcher

final class PreviewWatcher {
    /// How long Preview must sit at zero documents before we quit it.
    private let graceSeconds: TimeInterval = 2.0

    /// One second, always, for as long as Preview is running.
    ///
    /// A slower poll while Preview sits in the background looks like free
    /// savings and isn't: whether Preview may be quit depends on having *seen*
    /// a document, and a document opened and closed between two samples is a
    /// document that never existed as far as the watcher knows. At five seconds
    /// that happened in testing. The measured cost of one second is about a
    /// millisecond per tick, so there is nothing here worth buying with
    /// reliability.
    private let pollInterval: TimeInterval = 1.0

    private var timer: Timer?
    private var preview: NSRunningApplication?
    /// Only quit a Preview that actually had a document at some point, so
    /// launching Preview on its own (to browse with ⌘O) doesn't kill it.
    private var everHadDocument = false
    /// Monotonic, so a clock change can't stretch or collapse the grace period.
    private var zeroSince: TimeInterval?
    private var quitAttempted = false
    /// One Apple event in flight at a time. A wedged Preview would otherwise
    /// pile up a blocked thread per tick.
    private var isCounting = false

    var isPaused = false {
        didSet { if isPaused { resetCounters() } }
    }

    /// Called once if the user refuses permission to control Preview.
    var onPermissionDenied: (() -> Void)?

    /// Automation consent can only be asked for while Preview is running, since
    /// there is no target to name otherwise. The ask therefore happens on the
    /// first tick after Preview appears, not at login.
    private(set) var permissionDenied = false
    private var permissionGranted = false
    private var askingPermission = false

    /// When this process started.
    private let launchedAt = Date()

    /// How long after launch to hold the first consent check back.
    ///
    /// On 2026-09-30, tccd ran out of file descriptors while every login item
    /// asked it something at once, and answered "not permitted" to requests it
    /// could not validate. 132 of those went out in one minute, across 20+ apps.
    /// macOS caches that answer for the life of the asking process, so a single
    /// unlucky question at login left this app permanently convinced it had no
    /// permission while System Settings showed it granted. Asking a bit later
    /// steps around the stampede rather than trying to recover from it.
    private let settleSeconds: TimeInterval = 20

    /// A denial from a starved tccd looks exactly like a real refusal, so if one
    /// arrives anyway the app relaunches itself once to ask again with a fresh
    /// cache. This marker says the retry was spent. Only a grant removes it, so a
    /// genuine refusal settles instead of looping. A file rather than
    /// UserDefaults, because it has to be on disk before the process that wrote
    /// it exits. The folder takes the app's name, so a test build (Preview
    /// Closer Dev) never spends or clears the installed app's retry.
    private var retryMarker: URL {
        let appName =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Preview Closer"
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(appName, isDirectory: true)
            .appendingPathComponent("last-permission-retry")
    }

    /// Dormant while the machine sleeps, while its screens sleep, or while the
    /// session is switched away. A locked or sleeping Mac is exactly when apps
    /// stop answering, and we must not read anything into that silence. One flag
    /// per reason, because they overlap: the Mac can wake with its screens still
    /// off, and only the last reason to clear may end the dormancy.
    private var machineAsleep = false {
        didSet { dormancyChanged() }
    }
    private var screensAsleep = false {
        didSet { dormancyChanged() }
    }
    private var sessionInactive = false {
        didSet { dormancyChanged() }
    }
    private var isDormant: Bool { machineAsleep || screensAsleep || sessionInactive }

    private(set) var lastKnownCount: Int?

    init() {
        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(
            self, selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        wc.addObserver(
            self, selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        wc.addObserver(
            self, selector: #selector(machineWillSleep),
            name: NSWorkspace.willSleepNotification, object: nil)
        wc.addObserver(
            self, selector: #selector(screensDidSleep),
            name: NSWorkspace.screensDidSleepNotification, object: nil)
        wc.addObserver(
            self, selector: #selector(machineDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        wc.addObserver(
            self, selector: #selector(screensDidWake),
            name: NSWorkspace.screensDidWakeNotification, object: nil)
        wc.addObserver(
            self, selector: #selector(sessionDidResign),
            name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        wc.addObserver(
            self, selector: #selector(sessionDidBecomeActive),
            name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

        preview =
            NSRunningApplication
            .runningApplications(withBundleIdentifier: previewBundleID)
            .first { !$0.isTerminated }
        if preview != nil { startTimer() }
    }

    // MARK: Lifecycle of the Preview process

    @objc private func appLaunched(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == previewBundleID
        else { return }
        preview = app
        resetCounters()
        // Give a previously refused permission another look. If it was granted in
        // System Settings since, the next tick picks it up silently.
        permissionDenied = false
        startTimer()
        // Sample straight away rather than waiting out the first interval, so a
        // document that opens with Preview is registered as having existed.
        tick()
    }

    @objc private func appTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == previewBundleID
        else { return }
        // Quit and relaunch Preview quickly enough and this notification for the
        // old process can land after the launch of the new one. Without the pid
        // check it would tear down the watcher that was just set up.
        guard app.processIdentifier == preview?.processIdentifier else { return }
        preview = nil
        lastKnownCount = nil
        resetCounters()
        stopTimer()
    }

    @objc private func machineWillSleep() { machineAsleep = true }
    @objc private func machineDidWake() { machineAsleep = false }
    @objc private func screensDidSleep() { screensAsleep = true }
    @objc private func screensDidWake() { screensAsleep = false }
    @objc private func sessionDidResign() { sessionInactive = true }
    @objc private func sessionDidBecomeActive() { sessionInactive = false }

    /// Dormant means no timer at all, not a timer that skips its ticks.
    private func dormancyChanged() {
        if isDormant {
            resetCounters()
            stopTimer()
        } else {
            startTimer()
        }
    }

    private func resetCounters() {
        everHadDocument = false
        zeroSince = nil
        quitAttempted = false
    }

    // MARK: Polling

    private func startTimer() {
        guard timer == nil, preview != nil, !isDormant else { return }
        let t = Timer(
            timeInterval: pollInterval, target: self,
            selector: #selector(tick), userInfo: nil, repeats: true)
        // Nothing here is time-critical to the millisecond, and a tolerance lets
        // macOS line these wakeups up with ones it was making anyway. That is what
        // actually costs battery, not the work itself. Kept small so the sampling
        // stays predictable.
        t.tolerance = pollInterval * 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
        log.debug("timer running at \(self.pollInterval, format: .fixed(precision: 1))s")
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        log.debug("timer stopped")
    }

    @objc private func tick() {
        guard !isPaused, !isDormant, !permissionDenied, !isCounting,
            let app = preview, !app.isTerminated
        else {
            log.debug(
                """
                tick skipped: paused=\(self.isPaused) dormant=\(self.isDormant) \
                denied=\(self.permissionDenied) counting=\(self.isCounting) \
                preview=\(self.preview?.processIdentifier ?? -1)
                """)
            return
        }

        if !permissionGranted {
            askForPermission()
            return
        }

        // The Apple event blocks until Preview replies, so keep it off the main
        // thread; a busy or suspended Preview must never freeze the menubar.
        isCounting = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = documentCount(of: app)
            DispatchQueue.main.async {
                self?.isCounting = false
                self?.handle(result, for: app)
            }
        }
    }

    private func askForPermission() {
        // The consent dialog blocks the calling thread, and ticks keep firing
        // underneath it. Without this guard every tick would stack up another
        // blocked request behind the same dialog.
        guard !askingPermission else { return }

        // Never ask during the login stampede. Ticks keep firing underneath, so
        // this defers the first ask rather than skipping it.
        guard Date().timeIntervalSince(launchedAt) >= settleSeconds else {
            log.debug("permission check held back, still settling after launch")
            return
        }

        askingPermission = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = automationPermission(askUser: true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.askingPermission = false
                switch result {
                case .granted:
                    self.permissionGranted = true
                    // A later denial gets its one retry again.
                    try? FileManager.default.removeItem(at: self.retryMarker)
                case .denied:
                    // Might be a real refusal, might be a tccd that couldn't
                    // answer. One relaunch tells them apart.
                    if self.relaunchToRetryPermission() { return }
                    self.permissionDenied = true
                    self.onPermissionDenied?()
                case .undetermined:
                    break  // Preview went away mid-ask; try again next tick.
                }
            }
        }
    }

    /// Relaunches the app once so the next permission check starts against a
    /// fresh TCC cache. Returns true if a relaunch is underway, in which case the
    /// caller must do nothing further.
    private func relaunchToRetryPermission() -> Bool {
        let fm = FileManager.default
        let marker = retryMarker

        if fm.fileExists(atPath: marker.path) {
            log.debug("denied again after the one retry; taking it at face value")
            return false
        }

        try? fm.createDirectory(
            at: marker.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        guard (try? Data().write(to: marker)) != nil else {
            log.error("could not write the retry marker; not relaunching")
            return false
        }

        // Wait for this process to be gone before reopening, or Launch Services
        // treats the open as "activate the copy that's already running". The extra
        // pause gives a starved tccd time to recover. The path goes in as an
        // argument, never inside the script, so no folder name can break it.
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundlePath = Bundle.main.bundlePath
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = [
            "-c",
            """
            while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
            sleep 5
            open "$1"
            """,
            "sh", bundlePath,
        ]

        do {
            try relaunch.run()
        } catch {
            log.error("relaunch failed: \(error.localizedDescription, privacy: .public)")
            try? fm.removeItem(at: marker)
            return false
        }

        log.debug("permission denied; relaunching once to retry with a fresh cache")
        NSApp.terminate(nil)
        return true
    }

    private func handle(_ result: DocumentCount, for app: NSRunningApplication) {
        guard !isPaused, !isDormant, !app.isTerminated,
            app.processIdentifier == preview?.processIdentifier
        else { return }

        guard case .definite(let count) = result else {
            // No answer. Treat it as "don't know", not as "no documents".
            log.debug("count: unknown (no usable reply from Preview)")
            lastKnownCount = nil
            zeroSince = nil
            return
        }

        log.debug(
            "count: \(count) everHadDocument=\(self.everHadDocument) quitAttempted=\(self.quitAttempted)"
        )
        lastKnownCount = count

        if count > 0 {
            everHadDocument = true
            zeroSince = nil
            quitAttempted = false
            return
        }

        guard everHadDocument, !quitAttempted else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard let since = zeroSince else {
            zeroSince = now
            return
        }
        guard now - since >= graceSeconds else { return }

        quitAttempted = true
        app.terminate()

        // If Preview refused to go (a save sheet, a stuck document), back off
        // rather than hammering it every second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, !app.isTerminated else { return }
            self.resetCounters()
        }
    }
}

// MARK: - Menubar

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let watcher = PreviewWatcher()
    private var didShowPermissionAlert = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildStatusItem()
        enableLaunchAtLoginOnFirstRun()
        watcher.onPermissionDenied = { [weak self] in self?.permissionWasDenied() }
    }

    // MARK: Status item

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let image = NSImage(
                systemSymbolName: "doc.viewfinder",
                accessibilityDescription: "Preview Closer")
            {
                image.isTemplate = true
                button.image = image
            } else {
                button.title = "PC"
            }
        }
        statusItem.menu = makeMenu()
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        status.isEnabled = false
        status.tag = 1
        menu.addItem(status)

        menu.addItem(.separator())

        let pause = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "p")
        pause.target = self
        pause.tag = 2
        menu.addItem(pause)

        let login = NSMenuItem(
            title: "Launch at Login", action: #selector(toggleLaunchAtLogin),
            keyEquivalent: "")
        login.target = self
        login.tag = 3
        menu.addItem(login)

        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: "Quit Preview Closer", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        return menu
    }

    // MARK: Actions

    @objc private func togglePause() {
        watcher.isPaused.toggle()
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change the login item"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: First-run setup

    private func enableLaunchAtLoginOnFirstRun() {
        let key = "didSetUpLoginItem"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        try? SMAppService.mainApp.register()
    }

    private func permissionWasDenied() {
        // Once per run of Preview Closer. The menu keeps showing the problem
        // after that, so there is no need to interrupt again.
        guard !didShowPermissionAlert else { return }
        didShowPermissionAlert = true
        showPermissionAlert()
    }

    @objc func openAutomationSettings() {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        {
            NSWorkspace.shared.open(url)
        }
    }

    private func showPermissionAlert() {
        let alert = NSAlert()
        alert.messageText = "Preview Closer needs permission to control Preview"
        alert.informativeText = """
            It asks Preview how many documents are open, and quits it when the answer is none. \
            Without this permission it can't do anything.

            Turn on Preview under Privacy & Security → Automation → Preview Closer.
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            openAutomationSettings()
        }
    }
}

// MARK: - Live menu state

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if let status = menu.item(withTag: 1) {
            if watcher.permissionDenied {
                status.title = "Needs permission to control Preview…"
                status.target = self
                status.action = #selector(openAutomationSettings)
                status.isEnabled = true
            } else {
                status.title = statusLine()
                status.target = nil
                status.action = nil
                status.isEnabled = false
            }
        }
        if let pause = menu.item(withTag: 2) {
            pause.title = watcher.isPaused ? "Resume" : "Pause"
        }
        if let login = menu.item(withTag: 3) {
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
    }

    private func statusLine() -> String {
        if watcher.isPaused { return "Paused" }
        guard
            NSRunningApplication
                .runningApplications(withBundleIdentifier: previewBundleID)
                .contains(where: { !$0.isTerminated })
        else {
            return "Preview isn't running"
        }
        switch watcher.lastKnownCount {
        case .none: return "Watching Preview"
        case .some(0): return "Preview: no documents"
        case .some(1): return "Preview: 1 document"
        case .some(let n): return "Preview: \(n) documents"
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
