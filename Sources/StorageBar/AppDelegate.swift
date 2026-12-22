import AppKit
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var timer: Timer?
    private let diskSampler = DiskSampler()
    /// Reasons nobody can see the menu bar right now; the timer runs only when empty.
    private var pauseReasons: Set<PauseReason> = []

    private enum PauseReason {
        case displayAsleep
        case sessionInactive
    }

    // Storage section
    private let volumeItem = NSMenuItem()
    private let availableItem = NSMenuItem()
    private let freeItem = NSMenuItem()
    private let usedItem = NSMenuItem()
    private let volumesItem = NSMenuItem(title: "Volumes", action: nil, keyEquivalent: "")
    private let volumesMenu = NSMenu()
    private var volumeSnapshot: [VolumeInfo] = []
    private var isEnumeratingVolumes = false
    private var lastVolumeEnumeration: Date?
    private static let volumeEnumerationInterval: TimeInterval = 10

    // System section
    private let systemHeaderItem = NSMenuItem()
    private let memoryItem = NSMenuItem()
    private let cpuItem = NSMenuItem()
    private let uptimeItem = NSMenuItem()

    // Battery section
    private let batterySeparator = NSMenuItem.separator()
    private let batteryHeaderItem = NSMenuItem()
    private let chargeItem = NSMenuItem()
    private let powerItem = NSMenuItem()
    private let healthItem = NSMenuItem()

    // Reclaim Space submenu
    private let reclaimMenu = NSMenu()
    private lazy var reclaimScanner = ReclaimScanner()
    private var reclaimRows: [(target: ReclaimScanner.Target, item: NSMenuItem)] = []
    private let grantAccessSeparator = NSMenuItem.separator()
    private let grantAccessItem = NSMenuItem(title: "Grant Full Disk Access…", action: #selector(openFullDiskAccess), keyEquivalent: "")
    private let allowFolderAccessItem = NSMenuItem(title: "Allow Folder Access…", action: #selector(openFilesAndFoldersAccess), keyEquivalent: "")

    // Settings submenu
    private let settingsMenu = NSMenu()
    private var displayItems: [NSMenuItem] = []
    private var intervalItems: [NSMenuItem] = []
    private var warnItems: [NSMenuItem] = []
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")

    private var lowSpaceNotified = false
    private var isMenuOpen = false
    private var lastStatusSeverity: StatusPresentation.Severity?
    private var lastStatusTitle: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Prefs.migrateLegacyDefaults()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = StatusBarAppearance.image(for: .normal)
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        }

        let args = ProcessInfo.processInfo.arguments
        let isScreenshotMenuRun = args.contains("--screenshot-menu")

        buildMenu()
        statusItem.menu = menu
        menu.delegate = self

        if !isScreenshotMenuRun {
            // Ask at launch so low-space events can deliver warnings immediately.
            requestNotificationAuthorizationIfNeeded()
        }

        // Prime the CPU tick baseline so the first real refresh has a delta.
        _ = SystemStats.cpuUsage()
        diskSampler.onUpdate = { [weak self] in self?.refreshStatusBar() }
        refreshStatusBar()
        // Enumerate now so the Volumes row is ready when the menu first opens.
        // Every other row is filled in by menuWillOpen.
        refreshVolumes()
        startTimer()
        observeVisibility()

        // Hidden flag used by tooling: opens the menu, captures it to a PNG, and exits.
        // Capturing our own window doesn't require screen recording permission.
        if let flagIndex = args.firstIndex(of: "--screenshot-menu"), flagIndex + 1 < args.count {
            let path = args[flagIndex + 1]
            // Menu tracking blocks the main run loop in event-tracking mode, so the
            // capture timer must run in .common modes to fire while the menu is open.
            let captureTimer = Timer(timeInterval: 4.0, repeats: false) { [weak self] _ in
                self?.captureMenuScreenshot(to: path)
            }
            RunLoop.main.add(captureTimer, forMode: .common)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.statusItem.button?.performClick(nil)
            }
        }
    }

    private func observeVisibility() {
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ handler: @escaping (AppDelegate) -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                if let self { handler(self) }
            }
        }
        observe(NSWorkspace.screensDidSleepNotification) { $0.pause(.displayAsleep) }
        observe(NSWorkspace.screensDidWakeNotification) { $0.resume(.displayAsleep) }
        observe(NSWorkspace.sessionDidResignActiveNotification) { $0.pause(.sessionInactive) }
        observe(NSWorkspace.sessionDidBecomeActiveNotification) { $0.resume(.sessionInactive) }
    }

    private func pause(_ reason: PauseReason) {
        pauseReasons.insert(reason)
        timer?.invalidate()
        timer = nil
    }

    private func resume(_ reason: PauseReason) {
        guard pauseReasons.remove(reason) != nil, pauseReasons.isEmpty else { return }
        refreshStatusBar()
        startTimer()
    }

    private func startTimer() {
        timer?.invalidate()
        // Use .common so the timer keeps firing while a menu is open (event-tracking mode).
        let newTimer = Timer(timeInterval: Prefs.refreshInterval, repeats: true) { [weak self] _ in
            if let self {
                self.isMenuOpen ? self.refreshAll() : self.refreshStatusBar()
            }
        }
        newTimer.tolerance = Prefs.refreshInterval / 6
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func captureMenuScreenshot(to path: String) {
        guard let menuWindow = NSApp.windows
            .filter({ $0 !== statusItem.button?.window && $0.frame.height > 50 })
            .max(by: { $0.frame.height < $1.frame.height })
        else { exit(2) }

        var image: NSImage?
        if let cgImage = CGWindowListCreateImage(
            .null, .optionIncludingWindow, CGWindowID(menuWindow.windowNumber),
            [.boundsIgnoreFraming, .bestResolution]
        ) {
            image = NSImage(cgImage: cgImage, size: .zero)
        } else if let view = menuWindow.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            let rendered = NSImage(size: view.bounds.size)
            rendered.addRepresentation(rep)
            image = rendered
        }

        guard let image,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:])
        else { exit(3) }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            exit(0)
        } catch {
            exit(4)
        }
    }

    // MARK: Menu text styling
    //
    // Info rows are enabled but have no action, so they read at full contrast
    // (AppKit dims disabled items, even with attributed titles) while clicking
    // them does nothing. A tab stop aligns the values into a column.

    private static let valueColumn: CGFloat = 88

    private func headerTitle(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.labelColor,
        ])
    }

    private func infoTitle(_ label: String, _ value: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: Self.valueColumn)]
        paragraph.headIndent = Self.valueColumn
        let title = NSMutableAttributedString(string: label + "\t", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ])
        title.append(NSAttributedString(string: value, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]))
        return title
    }

    // MARK: Menu construction

    private func buildMenu() {
        menu.autoenablesItems = false

        volumeItem.attributedTitle = headerTitle("Storage")
        availableItem.toolTip = "What Finder reports: truly free space plus purgeable files macOS can remove automatically when space is needed."
        freeItem.toolTip = "Space that is free right now, before macOS purges anything; the +X purgeable part is what the system could reclaim."
        usedItem.toolTip = "Total capacity minus available."
        volumesItem.submenu = volumesMenu
        volumesItem.isHidden = true
        volumesMenu.autoenablesItems = false
        for item in [volumeItem, availableItem, freeItem, usedItem, volumesItem] {
            menu.addItem(item)
        }

        menu.addItem(.separator())
        systemHeaderItem.attributedTitle = headerTitle("System")
        for item in [systemHeaderItem, memoryItem, cpuItem, uptimeItem] {
            menu.addItem(item)
        }

        menu.addItem(batterySeparator)
        batteryHeaderItem.attributedTitle = headerTitle("Battery")
        for item in [batteryHeaderItem, chargeItem, powerItem, healthItem] {
            menu.addItem(item)
        }

        menu.addItem(.separator())
        buildReclaimMenu()
        let reclaimItem = NSMenuItem(title: "Reclaim Space", action: nil, keyEquivalent: "")
        reclaimItem.submenu = reclaimMenu
        menu.addItem(reclaimItem)

        buildSettingsMenu()
        let settingsItem = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        settingsItem.submenu = settingsMenu
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshClicked), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let quitItem = NSMenuItem(title: "Quit StorageBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
    }

    private func buildReclaimMenu() {
        reclaimMenu.autoenablesItems = false
        reclaimMenu.delegate = self

        let storageSettings = NSMenuItem(title: "Open Storage Settings…", action: #selector(openStorageSettings), keyEquivalent: "")
        storageSettings.target = self
        reclaimMenu.addItem(storageSettings)
        reclaimMenu.addItem(.separator())

        for target in reclaimScanner.targets {
            let item = NSMenuItem(title: target.label, action: #selector(revealTarget(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = target.url
            item.attributedTitle = infoTitle(target.label, "…")
            item.toolTip = "Show in Finder"
            reclaimMenu.addItem(item)
            reclaimRows.append((target, item))
        }

        grantAccessItem.target = self
        grantAccessItem.toolTip = "Opens System Settings → Privacy & Security → Full Disk Access. "
            + "Add StorageBar there so it can size protected folders like the Trash."
        allowFolderAccessItem.target = self
        allowFolderAccessItem.toolTip = "Opens System Settings → Privacy & Security → Files & Folders. "
            + "Allow StorageBar there so it can size protected folders like Downloads. Full Disk Access also works."
        for item in [grantAccessSeparator, grantAccessItem, allowFolderAccessItem] {
            item.isHidden = true
            reclaimMenu.addItem(item)
        }
    }

    private func buildSettingsMenu() {
        settingsMenu.autoenablesItems = false
        // Refresh checkmarks, including the launchd status query, on open instead of every tick.
        settingsMenu.delegate = self

        func addHeader(_ text: String) {
            let item = NSMenuItem()
            item.attributedTitle = headerTitle(text)
            settingsMenu.addItem(item)
        }
        func addChoice(_ title: String, _ action: Selector, _ value: Any) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.indentationLevel = 1
            settingsMenu.addItem(item)
            return item
        }

        addHeader("Menu Bar Shows")
        for display in MenuBarDisplay.allCases {
            displayItems.append(addChoice(display.label, #selector(selectDisplay(_:)), display.rawValue))
        }

        settingsMenu.addItem(.separator())
        addHeader("Refresh Every")
        for (label, seconds) in [("1 second", 1.0), ("10 seconds", 10.0), ("30 seconds", 30.0), ("1 minute", 60.0), ("5 minutes", 300.0)] {
            intervalItems.append(addChoice(label, #selector(selectInterval(_:)), seconds))
        }

        settingsMenu.addItem(.separator())
        addHeader("Warn Below")
        for (label, gb) in [("Off", 0), ("10 GB", 10), ("25 GB", 25), ("50 GB", 50), ("100 GB", 100)] {
            warnItems.append(addChoice(label, #selector(selectWarnThreshold(_:)), gb))
        }

        settingsMenu.addItem(.separator())
        loginItem.target = self
        settingsMenu.addItem(loginItem)

        let updatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updatesItem.target = self
        settingsMenu.addItem(updatesItem)

        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let aboutItem = NSMenuItem(title: "About StorageBar (v\(appVersion))", action: #selector(openAboutPage), keyEquivalent: "")
        aboutItem.target = self
        aboutItem.toolTip = "Opens the StorageBar GitHub page"
        settingsMenu.addItem(.separator())
        settingsMenu.addItem(aboutItem)
    }

    private func updateSettingsChecks() {
        for item in displayItems {
            item.state = (item.representedObject as? String == Prefs.display.rawValue) ? .on : .off
        }
        for item in intervalItems {
            item.state = (item.representedObject as? TimeInterval == Prefs.refreshInterval) ? .on : .off
        }
        for item in warnItems {
            item.state = (item.representedObject as? Int == Prefs.warnBelowGB) ? .on : .off
        }
        loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
    }

    // MARK: Refresh

    private func updateStorageItems(with disk: DiskInfo) {
        volumeItem.attributedTitle = headerTitle(disk.volumeName)
        availableItem.attributedTitle = infoTitle("Available", "\(SystemStats.formatBytes(disk.available)) of \(SystemStats.formatBytes(disk.total))")
        if disk.purgeable > 1_000_000_000 {
            freeItem.attributedTitle = infoTitle("Free now", "\(SystemStats.formatBytes(disk.free)) (+\(SystemStats.formatBytes(disk.purgeable)) purgeable)")
            freeItem.isHidden = false
        } else {
            freeItem.isHidden = true
        }
        usedItem.attributedTitle = infoTitle("Used", String(format: "%@ · %.0f%%", SystemStats.formatBytes(disk.used), disk.usedFraction * 100))
    }

    /// The only work needed while the menu is closed: the status-bar title
    /// and the low-space warning both derive from the startup disk alone.
    private func refreshStatusBar(forcePurgeableRead: Bool = false) {
        switch diskSampler.sample(forcePurgeableRead: forcePurgeableRead) {
        case .pending:
            break
        case .unavailable:
            setStatus(title: " –", severity: .normal)
        case .ready(let disk):
            updateStatusButton(with: disk)
            checkLowSpace(disk)
            if isMenuOpen { updateStorageItems(with: disk) }
        }
    }

    private func refreshAll(forcePurgeableRead: Bool = false) {
        refreshStatusBar(forcePurgeableRead: forcePurgeableRead)

        refreshVolumes()

        if let mem = SystemStats.memory() {
            memoryItem.attributedTitle = infoTitle("Memory", "\(SystemStats.formatBytes(Int64(mem.used))) of \(SystemStats.formatBytes(Int64(mem.total))) used")
        }

        var cpuParts: [String] = []
        if let cpu = SystemStats.cpuUsage() { cpuParts.append(String(format: "%.0f%%", cpu)) }
        if let load = SystemStats.loadAverage() { cpuParts.append(String(format: "load %.2f", load)) }
        cpuItem.attributedTitle = infoTitle("CPU", cpuParts.isEmpty ? "–" : cpuParts.joined(separator: " · "))

        uptimeItem.attributedTitle = infoTitle("Uptime", SystemStats.uptime())

        refreshBattery()
    }

    private func updateStatusButton(with disk: DiskInfo) {
        setStatus(
            title: StatusPresentation.title(for: disk, display: Prefs.display),
            severity: StatusPresentation.severity(
                forAvailableBytes: disk.available,
                warnBelowGB: Prefs.warnBelowGB
            )
        )
    }

    private func setStatus(title: String, severity: StatusPresentation.Severity) {
        guard let button = statusItem.button,
              title != lastStatusTitle || severity != lastStatusSeverity else { return }
        lastStatusTitle = title
        lastStatusSeverity = severity
        StatusBarAppearance.apply(to: button, title: title, severity: severity)
    }

    private func checkLowSpace(_ disk: DiskInfo) {
        let transition = StatusPresentation.lowSpaceTransition(
            availableBytes: disk.available,
            warnBelowGB: Prefs.warnBelowGB,
            alreadyNotified: lowSpaceNotified
        )
        lowSpaceNotified = transition.newNotifiedFlag
        if transition.shouldNotify {
            postLowSpaceNotification(disk)
        }
    }

    private func requestNotificationAuthorizationIfNeeded() {
        // UNUserNotificationCenter requires an app bundle (not a bare `swift run` binary).
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert]) { _, _ in }
        }
    }

    private func postLowSpaceNotification(_ disk: DiskInfo) {
        // UNUserNotificationCenter requires an app bundle (not a bare `swift run` binary).
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        func post() {
            let content = UNMutableNotificationContent()
            content.title = "Low Disk Space"
            content.body = "\(disk.volumeName) has \(SystemStats.formatBytes(disk.available)) available."
            center.add(UNNotificationRequest(identifier: "low-disk-space", content: content, trigger: nil))
        }
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                post()
            case .notDetermined:
                center.requestAuthorization(options: [.alert]) { granted, _ in
                    guard granted else { return }
                    post()
                }
            case .denied:
                return
            @unknown default:
                return
            }
        }
    }

    private func refreshVolumes() {
        enumerateVolumesIfNeeded()
    }

    private func renderVolumes(_ volumes: [VolumeInfo]) {
        volumesItem.isHidden = volumes.isEmpty
        volumesMenu.removeAllItems()
        for volume in volumes {
            let item = NSMenuItem(title: volume.name, action: #selector(revealTarget(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = volume.url
            item.attributedTitle = infoTitle(volume.name, "\(SystemStats.formatBytesShort(volume.available)) free of \(SystemStats.formatBytesShort(volume.total))")
            item.toolTip = "Show in Finder"
            volumesMenu.addItem(item)
        }
    }

    private func enumerateVolumesIfNeeded() {
        // Stat-ing every mounted volume each tick can keep network mounts awake.
        if let last = lastVolumeEnumeration,
           Date().timeIntervalSince(last) < Self.volumeEnumerationInterval { return }
        guard !isEnumeratingVolumes else { return }
        isEnumeratingVolumes = true

        // Stale SMB/NFS mounts can block URLResourceValues stat calls for
        // seconds, and refreshAll() runs on the main thread from menuWillOpen.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let volumes = SystemStats.otherVolumes()
            DispatchQueue.main.async {
                guard let self else { return }
                defer { self.isEnumeratingVolumes = false }
                self.lastVolumeEnumeration = Date()
                guard volumes != self.volumeSnapshot else { return }
                self.volumeSnapshot = volumes
                self.renderVolumes(volumes)
            }
        }
    }

    private func refreshBattery() {
        guard let battery = SystemStats.battery() else {
            for item in [batterySeparator, batteryHeaderItem, chargeItem, powerItem, healthItem] {
                item.isHidden = true
            }
            return
        }

        chargeItem.attributedTitle = infoTitle("Charge", StatusPresentation.chargeText(for: battery))
        powerItem.attributedTitle = infoTitle("Power", battery.onACPower ? "AC Power" : "Battery")

        var healthParts: [String] = []
        if let health = battery.healthPercent { healthParts.append("\(health)% capacity") }
        if let cycles = battery.cycleCount { healthParts.append("\(cycles) cycles") }
        healthItem.attributedTitle = infoTitle("Health", healthParts.joined(separator: " · "))
        healthItem.isHidden = healthParts.isEmpty

        for item in [batterySeparator, batteryHeaderItem, chargeItem, powerItem] {
            item.isHidden = false
        }
    }

    // MARK: Reclaim Space scanning

    private func scanReclaimTargetsIfStale() {
        reclaimScanner.scanIfStale { [weak self] target, result in
            guard let self,
                  let item = reclaimRows.first(where: { $0.target.url == target.url })?.item else { return }
            switch result {
            case .size(let size):
                item.isHidden = false
                item.attributedTitle = infoTitle(target.label, SystemStats.formatBytes(size))
                item.toolTip = "Show in Finder"
            case .denied:
                item.isHidden = false
                item.attributedTitle = infoTitle(target.label, "no access")
                switch target.accessHint {
                case .fullDiskAccess:
                    item.toolTip = "Trash sizing needs Full Disk Access. Click to open it in Finder."
                case .filesAndFolders:
                    item.toolTip = "StorageBar can't read this folder. Allow access in System Settings "
                        + "→ Privacy & Security → Files & Folders; Full Disk Access also works."
                }
            case .missing:
                item.isHidden = true
            }
        } completion: { [weak self] results in
            self?.updateAccessHintRows(from: results)
        }
    }

    private func updateAccessHintRows(from results: [ReclaimScanner.ScanResult]) {
        var needsFullDiskAccess = false
        var needsFolderAccess = false
        for scanResult in results {
            guard case .denied = scanResult.result else { continue }
            switch scanResult.target.accessHint {
            case .fullDiskAccess:
                needsFullDiskAccess = true
            case .filesAndFolders:
                needsFolderAccess = true
            }
        }

        grantAccessSeparator.isHidden = !(needsFullDiskAccess || needsFolderAccess)
        grantAccessItem.isHidden = !needsFullDiskAccess
        allowFolderAccessItem.isHidden = !needsFolderAccess
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu {
            isMenuOpen = true
            refreshAll(forcePurgeableRead: true)
        } else if menu === reclaimMenu {
            scanReclaimTargetsIfStale()
        } else if menu === settingsMenu {
            updateSettingsChecks()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === self.menu {
            isMenuOpen = false
        }
    }

    // MARK: Actions

    @objc private func refreshClicked() {
        reclaimScanner.invalidateCache()
        lastVolumeEnumeration = nil
        refreshAll(forcePurgeableRead: true)
    }

    @objc private func revealTarget(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openFullDiskAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openFilesAndFoldersAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func checkForUpdates() {
        UpdateChecker.fetchLatest { [weak self] result in
            DispatchQueue.main.async {
                self?.showUpdateResult(result)
            }
        }
    }

    @objc private func openAboutPage() {
        if let url = URL(string: "https://github.com/daniel-inderos/storage-menu-bar") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showUpdateResult(_ result: Result<(version: String, page: URL), Error>) {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        switch result {
        case .failure(let error):
            alert.messageText = "Couldn’t Check for Updates"
            alert.informativeText = "Error: \(error.localizedDescription)"
        case .success(let latest) where UpdateChecker.isVersion(latest.version, newerThan: current):
            alert.messageText = "Update Available"
            alert.informativeText = "StorageBar \(latest.version) is available — you have \(current)."
            alert.addButton(withTitle: "View Release")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(latest.page)
            }
            return
        case .success:
            alert.messageText = "You’re Up to Date"
            alert.informativeText = "StorageBar \(current) is the latest version."
        }
        alert.runModal()
    }

    @objc private func openStorageSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func selectDisplay(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let display = MenuBarDisplay(rawValue: raw) else { return }
        Prefs.display = display
        refreshStatusBar()
        updateSettingsChecks()
    }

    @objc private func selectInterval(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? TimeInterval else { return }
        Prefs.refreshInterval = seconds
        startTimer()
        updateSettingsChecks()
    }

    @objc private func selectWarnThreshold(_ sender: NSMenuItem) {
        guard let gb = sender.representedObject as? Int else { return }
        Prefs.warnBelowGB = gb
        lowSpaceNotified = false
        refreshStatusBar()
        updateSettingsChecks()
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
            alert.messageText = "Couldn’t change Launch at Login"
            alert.informativeText = "\(error.localizedDescription)\n\nNote: this only works when running from StorageBar.app (use build-app.sh), not from a bare `swift run` binary."
            alert.runModal()
        }
        updateSettingsChecks()
    }
}
