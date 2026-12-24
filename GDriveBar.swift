import AppKit
import Foundation
import Darwin
import UserNotifications

// MARK: - Constants

private func resolveRclonePath() -> String {
    let candidates = [
        (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/rclone"),
        "/opt/homebrew/bin/rclone",  // Homebrew (Apple Silicon)
        "/opt/local/bin/rclone",     // MacPorts
        "/usr/local/bin/rclone",     // Homebrew (Intel) / official installer
    ]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
        return path
    }
    return candidates[0]
}

private func hasFuseT() -> Bool {
    let candidates = [
        "/usr/local/lib/libfuse-t.dylib",
        "/opt/homebrew/lib/libfuse-t.dylib",
        "/Library/Application Support/fuse-t/lib/libfuse-t.dylib",
    ]
    return candidates.contains { FileManager.default.fileExists(atPath: $0) }
}

private var rclonePath: String { resolveRclonePath() }
private let defaultRemote = "gdrive:"
private let mountPoint = (NSHomeDirectory() as NSString).appendingPathComponent("GoogleDrive")
private let logPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/gdrivebar.log")
private let rcURL = "127.0.0.1:5572"
private let cacheDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/rclone")
private let desktopLink = (NSHomeDirectory() as NSString).appendingPathComponent("Desktop/Google Drive")
private let appPath = "/Applications/GDriveBar.app"

// MARK: - Single instance

private var lockFD: Int32 = -1

private func acquireSingleInstanceLock() -> Bool {
    let support = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/GDriveBar")
    try? FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
    let lockPath = (support as NSString).appendingPathComponent(".gdrivebar.lock")
    lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
    if lockFD < 0 { return false }
    return flock(lockFD, LOCK_EX | LOCK_NB) == 0
}

// MARK: - Settings

private enum BWLimit: String, Codable, CaseIterable {
    case off
    case twoM = "2M"
    case fiveM = "5M"

    var menuTitle: String {
        switch self {
        case .off: return "Unlimited"
        case .twoM: return "2 MB/s"
        case .fiveM: return "5 MB/s"
        }
    }
}

private struct AppSettings: Codable, Equatable {
    var remote: String = defaultRemote
    var readOnlyMount: Bool = false
    var bwLimit: BWLimit = .off
    var desktopShortcut: Bool = false
    var notifyOnUnmount: Bool = false
}

private enum GDriveBarSupport {
    static var dir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/GDriveBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

private enum SettingsStore {
    private static var baseURL: URL { GDriveBarSupport.dir.appendingPathComponent("settings.json") }

    static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: baseURL),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return settings
    }

    static func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        try? data.write(to: baseURL, options: .atomic)
    }
}

// MARK: - Helpers

private struct CommandResult {
    var status: Int32
    var output: String
}

/// Holds pipe bytes so the reader thread and waiter can share them after EOF.
private final class PipeBox {
    var data = Data()
}

/// Run a command with a timeout, draining stdout/stderr off the wait path so a full pipe cannot deadlock.
private func runCommand(_ path: String, _ args: [String], timeout: TimeInterval = 12) -> CommandResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe

    let box = PipeBox()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        box.data = pipe.fileHandleForReading.readDataToEndOfFile()
        done.signal()
    }

    do {
        try proc.run()
    } catch {
        return CommandResult(status: -1, output: "")
    }

    if done.wait(timeout: .now() + timeout) == .timedOut {
        if proc.isRunning { proc.terminate() }
        if done.wait(timeout: .now() + 1.0) == .timedOut {
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
            _ = done.wait(timeout: .now() + 1.0)
        }
        proc.waitUntilExit()
        let out = String(data: box.data, encoding: .utf8) ?? ""
        let status = proc.terminationStatus == 0 ? Int32(-9) : proc.terminationStatus
        return CommandResult(status: status, output: out)
    }

    proc.waitUntilExit()
    return CommandResult(status: proc.terminationStatus, output: String(data: box.data, encoding: .utf8) ?? "")
}

private func formatBytes(_ bytes: Int64) -> String {
    guard bytes > 0 else { return "0 B" }
    let units = ["B", "KB", "MB", "GB", "TB"]
    var value = Double(bytes)
    var idx = 0
    while value >= 1024, idx < units.count - 1 {
        value /= 1024
        idx += 1
    }
    if idx == 0 { return "\(bytes) B" }
    return String(format: "%.1f %@", value, units[idx])
}

private func truncateMenu(_ text: String, max: Int) -> String {
    guard text.count > max else { return text }
    return String(text.prefix(max - 1)) + "…"
}

private func jsonObject(from data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func jsonInt(_ value: Any?) -> Int {
    if let n = value as? NSNumber { return n.intValue }
    if let i = value as? Int { return i }
    if let d = value as? Double { return Int(d) }
    return 0
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var refreshTimer: Timer?
    private let queue = DispatchQueue(label: "com.user.gdrivebar.poll", qos: .utility)
    private let stateLock = NSLock()

    private let uid = getuid()
    private var launchctlDomain: String { "gui/\(uid)" }
    private let barLoginLabel = "com.user.gdrivebar"
    private let barLoginPlistPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/LaunchAgents/com.user.gdrivebar.plist")

    enum MountPhase: Equatable {
        case unmounted
        case mounting
        case mounted
        case uploading
        case stale
    }

    struct MountState: Equatable {
        var phase: MountPhase = .unmounted
        var pid: Int? = nil
        var uptime: String? = nil
        var uploadsPending: Int = 0
        var loginAtStart: Bool = false
        var quotaLine: String? = nil
        var cacheSizeLine: String? = nil
        var logWarning: String? = nil
        var remotes: [String] = []
    }

    private var currentState = MountState()
    private var menuIsOpen = false
    private var appSettings = AppSettings()
    /// PID we started or reattached to.
    private var managedPID: Int? = nil
    private var quotaFetchedAt: Date? = nil
    private var cachedQuotaLine: String? = nil
    private var cachedCacheLine: String? = nil
    private var cacheLineFetchedAt: Date? = nil
    private var cachedRemotes: [String] = [defaultRemote]
    private var remotesFetchedAt: Date? = nil
    private var wasMountedForNotify = false
    /// Ignore unexpected-unmount notifications until this time after a user unmount/remount.
    private var userUnmountUntil: Date? = nil
    private var recoveringFromWake = false
    /// Separate rclone copy process for large-file download/upload. Independent of the mount daemon.
    private var transferProcess: Process?
    private var transferRunning = false
    private var transferCancelled = false
    private var transferLabel = ""
    private var transferProgress = ""
    private var transferLastError = ""
    private var transferProgressItem: NSMenuItem?
    private let transferLock = NSLock()
    /// Byte offset in gdrivebar.log at the last clean mount/reattach. Older errors stay hidden.
    private var logWatchOffset: UInt64 = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        appSettings = SettingsStore.load()
        ensureLogFile()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        updateIcon(for: currentState)

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        markLogWatchStart()
        queue.async { [weak self] in
            guard let self = self else { return }
            self.reattachIfMounted()
            if self.lockedSettings().desktopShortcut {
                self.syncDesktopShortcut()
            }
            self.refreshQuotaIfNeeded(force: false)
            DispatchQueue.main.async { self.refreshStatus() }
        }

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        rebuildMenu(state: currentState)
        queue.async { [weak self] in
            self?.refreshQuotaIfNeeded(force: false)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.rebuildMenu(state: self.currentState)
            }
        }
        refreshStatus()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        transferProgressItem = nil
    }

    @objc private func systemDidWake() {
        queue.async { [weak self] in
            guard let self = self else { return }
            let mounted = self.isMountPointActive()
            guard mounted else { return }
            let pid = self.liveMountPID()
            let pidAlive = pid != nil
            let rcOK = self.rcVFSStats() != nil
            guard !pidAlive || !rcOK else { return }

            self.setRecoveringFromWake(true)
            DispatchQueue.main.async {
                var state = self.currentState
                state.phase = .stale
                self.applyState(state)
            }
            _ = self.performUnmount(force: true)
            self.performMount(settings: self.lockedSettings())
            self.setRecoveringFromWake(false)
        }
    }

  // MARK: Icon

    private enum StatusBadge {
        case none
        case green
        case redX
    }

    private func updateIcon(for state: MountState) {
        guard let button = statusItem.button else { return }
        let symbolName = "cloud"
        var tint = NSColor.secondaryLabelColor
        var badge: StatusBadge = .redX
        var tooltip = "Google Drive: Unmounted"

        switch state.phase {
        case .mounted:
            tint = .labelColor
            badge = .green
            tooltip = "Google Drive: Mounted"
        case .uploading:
            tint = .systemOrange
            badge = .green
            tooltip = "Google Drive: Uploading (\(state.uploadsPending))"
        case .mounting:
            tint = .systemOrange
            badge = .none
            tooltip = "Google Drive: Mounting…"
        case .stale:
            tint = .systemOrange
            badge = .none
            tooltip = "Google Drive: Stale mount — remount recommended"
        case .unmounted:
            break
        }

        if let pid = state.pid {
            tooltip += " (PID \(pid))"
        }
        if isTransferRunning() {
            tint = .systemOrange
            tooltip += " · Copying"
        }

        button.title = ""
        if let img = makeStatusBarImage(symbolName: symbolName, tint: tint, badge: badge) {
            button.image = img
        } else {
            button.image = nil
            button.title = state.phase == .unmounted ? "GD○" : "GD●"
        }
        button.toolTip = tooltip
    }

    private func makeStatusBarImage(symbolName: String, tint: NSColor, badge: StatusBadge) -> NSImage? {
        var symConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        symConfig = symConfig.applying(NSImage.SymbolConfiguration(hierarchicalColor: tint))
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Google Drive")?
            .withSymbolConfiguration(symConfig) else { return nil }

        let canvas = NSSize(width: 18, height: 18)
        let image = NSImage(size: canvas)
        image.lockFocus()
        defer { image.unlockFocus() }

        let symSize = symbol.size
        let origin = NSPoint(x: (canvas.width - symSize.width) / 2, y: (canvas.height - symSize.height) / 2)
        symbol.draw(in: NSRect(origin: origin, size: symSize))

        switch badge {
        case .green:
            drawBadgeDot(color: .systemGreen, canvas: canvas)
        case .redX:
            drawBadgeDot(color: .systemRed, canvas: canvas, isX: true)
        case .none:
            break
        }

        image.isTemplate = false
        return image
    }

    private func drawBadgeDot(color: NSColor, canvas: NSSize, isX: Bool = false) {
        let radius: CGFloat = 2.75
        let center = NSPoint(x: canvas.width - radius - 1.5, y: canvas.height - radius - 1.5)
        if isX {
            var xConfig = NSImage.SymbolConfiguration(pointSize: 7, weight: .bold)
            xConfig = xConfig.applying(NSImage.SymbolConfiguration(hierarchicalColor: color))
            if let xSym = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(xConfig) {
                let size = xSym.size
                xSym.draw(in: NSRect(
                    x: center.x - size.width / 2,
                    y: center.y - size.height / 2,
                    width: size.width,
                    height: size.height
                ))
            }
        } else {
            let dot = NSBezierPath(ovalIn: NSRect(
                x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2
            ))
            NSColor.white.setStroke()
            dot.lineWidth = 1
            color.setFill()
            dot.fill()
            dot.stroke()
        }
    }

  // MARK: Menu

    private func rebuildMenu(state: MountState) {
        menu.removeAllItems()

        let header = NSMenuItem(title: "Google Drive", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let statusTitle: String
        switch state.phase {
        case .mounted:
            var extra = ""
            if let pid = state.pid { extra += "PID \(pid)" }
            if let up = state.uptime { extra += (extra.isEmpty ? "" : " · ") + up }
            statusTitle = "Mounted" + (extra.isEmpty ? "" : " (\(extra))")
        case .uploading:
            statusTitle = "Uploading (\(state.uploadsPending) pending)"
        case .mounting:
            statusTitle = "Mounting…"
        case .stale:
            statusTitle = "Stale mount"
        case .unmounted:
            statusTitle = "Unmounted"
        }
        menu.addItem(disabledItem("● \(statusTitle)"))

        if let warn = state.logWarning {
            menu.addItem(disabledItem("⚠ \(truncateMenu(warn, max: 72))"))
        }
        if let quota = state.quotaLine {
            menu.addItem(disabledItem(quota))
        }

        menu.addItem(.separator())

        let mounted = state.phase == .mounted || state.phase == .uploading
        if mounted || state.phase == .stale {
            let unmount = NSMenuItem(title: "Unmount", action: #selector(unmountDrive), keyEquivalent: "")
            unmount.target = self
            menu.addItem(unmount)
            let remount = NSMenuItem(title: "Remount", action: #selector(remountDrive), keyEquivalent: "r")
            remount.target = self
            menu.addItem(remount)
        } else if state.phase == .mounting {
            let wait = NSMenuItem(title: "Mounting…", action: nil, keyEquivalent: "")
            wait.isEnabled = false
            menu.addItem(wait)
        } else {
            let mount = NSMenuItem(title: "Mount", action: #selector(mountDrive), keyEquivalent: "")
            mount.target = self
            menu.addItem(mount)
        }

        menu.addItem(.separator())

        let finder = NSMenuItem(title: "Open in Finder", action: #selector(openInFinder), keyEquivalent: "")
        finder.target = self
        finder.isEnabled = mounted || state.phase == .stale
        menu.addItem(finder)

        let web = NSMenuItem(title: "Open Google Drive on Web", action: #selector(openWeb), keyEquivalent: "")
        web.target = self
        menu.addItem(web)

        let copyPath = NSMenuItem(title: "Copy Mount Path", action: #selector(copyMountPath), keyEquivalent: "")
        copyPath.target = self
        menu.addItem(copyPath)

        menu.addItem(.separator())

        let copying = isTransferRunning()
        if copying {
            let snapshot = transferSnapshot()
            let label = snapshot.label.isEmpty ? "Copying…" : snapshot.label
            menu.addItem(disabledItem(truncateMenu(label, max: 64)))
            let progressTitle = snapshot.progress.isEmpty ? "Starting…" : snapshot.progress
            let progressItem = disabledItem(truncateMenu(progressTitle, max: 64))
            transferProgressItem = progressItem
            menu.addItem(progressItem)
            let cancel = NSMenuItem(title: "Cancel Copy", action: #selector(cancelTransfer), keyEquivalent: "")
            cancel.target = self
            menu.addItem(cancel)
        } else {
            transferProgressItem = nil
            let download = NSMenuItem(title: "Download from Drive…", action: #selector(downloadFromDrive), keyEquivalent: "")
            download.target = self
            menu.addItem(download)
            let upload = NSMenuItem(title: "Upload to Drive…", action: #selector(uploadToDrive), keyEquivalent: "")
            upload.target = self
            menu.addItem(upload)
        }

        menu.addItem(.separator())

        let options = NSMenuItem(title: "Options", action: nil, keyEquivalent: "")
        let optSub = NSMenu()

        let roTitle = appSettings.readOnlyMount ? "✓ Read-Only Mount" : "Read-Only Mount"
        let roItem = NSMenuItem(title: roTitle, action: #selector(toggleReadOnly), keyEquivalent: "")
        roItem.target = self
        optSub.addItem(roItem)

        let bwItem = NSMenuItem(title: "Bandwidth Limit", action: nil, keyEquivalent: "")
        let bwSub = NSMenu()
        for limit in BWLimit.allCases {
            let title = limit == appSettings.bwLimit ? "✓ \(limit.menuTitle)" : limit.menuTitle
            let item = NSMenuItem(title: title, action: #selector(setBWLimit(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = limit.rawValue
            bwSub.addItem(item)
        }
        bwItem.submenu = bwSub
        optSub.addItem(bwItem)

        let deskTitle = appSettings.desktopShortcut ? "✓ Desktop Shortcut" : "Desktop Shortcut"
        let deskItem = NSMenuItem(title: deskTitle, action: #selector(toggleDesktopShortcut), keyEquivalent: "")
        deskItem.target = self
        optSub.addItem(deskItem)

        if state.remotes.count > 1 {
            let remoteItem = NSMenuItem(title: "Remote", action: nil, keyEquivalent: "")
            let remoteSub = NSMenu()
            for remote in state.remotes {
                let sel = remote == appSettings.remote
                let title = sel ? "✓ \(remote)" : remote
                let item = NSMenuItem(title: title, action: #selector(setRemote(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = remote
                item.isEnabled = !mounted
                remoteSub.addItem(item)
            }
            remoteItem.submenu = remoteSub
            optSub.addItem(remoteItem)
        }

        options.submenu = optSub
        menu.addItem(options)

        let cacheItem = NSMenuItem(title: "VFS Cache", action: nil, keyEquivalent: "")
        let cacheSub = NSMenu()
        if let line = state.cacheSizeLine {
            cacheSub.addItem(disabledItem(line))
            cacheSub.addItem(.separator())
        }
        let revealCache = NSMenuItem(title: "Reveal in Finder", action: #selector(revealCache), keyEquivalent: "")
        revealCache.target = self
        cacheSub.addItem(revealCache)
        let clearCache = NSMenuItem(title: "Clear Cache", action: #selector(clearCache), keyEquivalent: "")
        clearCache.target = self
        clearCache.isEnabled = !mounted && state.phase != .mounting && state.phase != .stale
        cacheSub.addItem(clearCache)
        cacheItem.submenu = cacheSub
        menu.addItem(cacheItem)

        menu.addItem(.separator())

        let test = NSMenuItem(title: "Test Connection / Auth Check", action: #selector(testConnection), keyEquivalent: "")
        test.target = self
        menu.addItem(test)

        let loginTitle = state.loginAtStart ? "✓ Launch GDriveBar at login" : "Launch GDriveBar at login"
        let loginItem = NSMenuItem(title: loginTitle, action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)

        let notifyTitle = appSettings.notifyOnUnmount ? "✓ Notify on unexpected unmount" : "Notify on unexpected unmount"
        let notifyItem = NSMenuItem(title: notifyTitle, action: #selector(toggleNotify), keyEquivalent: "")
        notifyItem.target = self
        menu.addItem(notifyItem)

        let logItem = NSMenuItem(title: "View Log…", action: #selector(openLog), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit GDriveBar (keeps Drive mounted)",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

  // MARK: State polling

    private func refreshStatus() {
        let settings = appSettings
        let previousPhase = currentState.phase
        queue.async { [weak self] in
            guard let self = self else { return }
            let state = self.probeState(settings: settings, previousPhase: previousPhase)
            DispatchQueue.main.async {
                self.applyState(state)
            }
        }
    }

    private func applyState(_ state: MountState) {
        let prev = currentState
        let userUnmountActive = isUserUnmountWindowActive()
        let recovering = isRecoveringFromWake()
        let notifyTransition = appSettings.notifyOnUnmount
            && wasMountedForNotify
            && (prev.phase == .mounted || prev.phase == .uploading)
            && state.phase == .unmounted
            && !userUnmountActive
            && !recovering

        guard state != prev || notifyTransition else { return }
        currentState = state
        wasMountedForNotify = state.phase == .mounted || state.phase == .uploading
        if state.phase == .unmounted {
            clearUserUnmountWindow()
        }
        updateIcon(for: state)
        if notifyTransition {
            postNotification(title: "Google Drive unmounted", body: state.logWarning ?? "Mount is no longer active.")
        }
        if menuIsOpen {
            rebuildMenu(state: state)
        }
    }

    private func probeState(settings: AppSettings, previousPhase: MountPhase) -> MountState {
        var state = MountState()
        state.loginAtStart = loginItemEnabled()
        state.remotes = listRemotesCached()
        state.quotaLine = lockedQuotaLine()
        state.cacheSizeLine = cacheSizeLineCached()
        state.logWarning = recentLogError()

        if previousPhase == .mounting {
            state.phase = .mounting
        }

        let mounted = isMountPointActive()
        let pid = liveMountPID()

        if mounted, let p = pid {
            state.pid = p
            state.uptime = processUptime(p)
            let stats = rcVFSStats()
            let pending = uploadPendingCount(from: stats)
            if pending > 0 {
                state.phase = .uploading
                state.uploadsPending = pending
            } else {
                state.phase = stats != nil ? .mounted : .stale
            }
            setManagedPID(p)
        } else if mounted {
            state.phase = .stale
        } else if previousPhase != .mounting {
            state.phase = .unmounted
            setManagedPID(nil)
        } else {
            state.phase = .mounting
        }

        return state
    }

  // MARK: Mount lifecycle

    private func reattachIfMounted() {
        guard isMountPointActive() else { return }
        if let pid = findRcloneMountPID(), pidIsAlive(pid) {
            setManagedPID(pid)
            if rcVFSStats() != nil {
                applyBWLimit(lockedSettings().bwLimit)
                disableSpotlightIndexing()
            }
        }
    }

    @objc private func mountDrive() {
        let settings = appSettings
        queue.async { [weak self] in
            self?.performMount(settings: settings)
        }
    }

    @objc private func remountDrive() {
        markUserUnmount()
        let settings = appSettings
        queue.async { [weak self] in
            guard let self = self else { return }
            let unmounted = self.performUnmount(force: false)
            if unmounted {
                self.performMount(settings: settings)
            } else {
                DispatchQueue.main.async { self.refreshStatus() }
            }
        }
    }

    @objc private func unmountDrive() {
        markUserUnmount()
        queue.async { [weak self] in
            guard let self = self else { return }
            _ = self.performUnmount(force: false)
            DispatchQueue.main.async { self.refreshStatus() }
        }
    }

    private func performMount(settings: AppSettings) {
        markLogWatchStart()
        guard FileManager.default.isExecutableFile(atPath: rclonePath) else {
            DispatchQueue.main.async {
                self.alert("Mount failed", "rclone not found (checked ~/.local/bin, /opt/homebrew/bin, /opt/local/bin, /usr/local/bin)")
            }
            return
        }

        if isMountPointActive(), findRcloneMountPID() != nil, rcVFSStats() != nil {
            reattachIfMounted()
            DispatchQueue.main.async { self.refreshStatus() }
            return
        }

        DispatchQueue.main.async {
            var s = self.currentState
            s.phase = .mounting
            self.applyState(s)
        }

        guard prepareMountDirectory() else {
            DispatchQueue.main.async {
                var s = self.currentState
                s.phase = .unmounted
                self.applyState(s)
            }
            return
        }

        guard hasFuseT() else {
            DispatchQueue.main.async {
                var s = self.currentState
                s.phase = .unmounted
                self.applyState(s)
                self.alert("Mount failed", "FUSE-T is not installed. Install fuse-t (https://github.com/macos-fuse-t/fuse-t), then mount again.")
            }
            return
        }

        var args = [
            "mount", settings.remote, mountPoint,
            "--vfs-cache-mode", "full",
            "--vfs-cache-max-size", "2G",
            "--vfs-cache-max-age", "1h",
            "--dir-cache-time", "5m",
            "--volname", "Google Drive",
            "-o", "noappledouble",
            "--rc", "--rc-addr", "127.0.0.1:5572", "--rc-no-auth",
            "--log-file", logPath,
            "--log-level", "INFO",
            "--exclude", ".DS_Store",
            "--exclude", "._*",
            "--daemon",
            "--daemon-wait", "20s"
        ]
        if settings.readOnlyMount {
            args.append(contentsOf: ["--read-only"])
        }

        let result = runCommand(rclonePath, args, timeout: 60)
        if result.status != 0 {
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                var s = self.currentState
                s.phase = .unmounted
                self.applyState(s)
                self.alert("Mount failed", detail.isEmpty ? "rclone mount exited with \(result.status)" : detail)
            }
            return
        }

        for _ in 0..<30 {
            if let pid = findRcloneMountPID(), isMountPointActive(), rcVFSStats() != nil {
                setManagedPID(pid)
                disableSpotlightIndexing()
                applyBWLimit(settings.bwLimit)
                syncDesktopShortcut()
                refreshQuotaIfNeeded(force: true)
                DispatchQueue.main.async { self.refreshStatus() }
                return
            }
            Thread.sleep(forTimeInterval: 1)
        }

        DispatchQueue.main.async {
            self.alert("Mount", "Mount may still be starting. Check View Log if Finder does not show Google Drive.")
            self.refreshStatus()
        }
    }

    @discardableResult
    private func performUnmount(force: Bool) -> Bool {
        if isTransferRunning() {
            let choice = DispatchQueue.main.sync {
                let alert = NSAlert()
                alert.messageText = "Copy in progress"
                alert.informativeText = "A rclone copy is still running. Cancel it and unmount?"
                alert.addButton(withTitle: "Keep Copying")
                alert.addButton(withTitle: "Cancel Copy and Unmount")
                return alert.runModal() == .alertSecondButtonReturn
            }
            if !choice { return false }
            cancelTransferProcess()
        }

        let pending = uploadPendingCount()
        if !force, pending > 0 {
            let choice = DispatchQueue.main.sync {
                let alert = NSAlert()
                alert.messageText = "Uploads in progress"
                alert.informativeText = "\(pending) file(s) still uploading — wait or force unmount?"
                alert.addButton(withTitle: "Wait")
                alert.addButton(withTitle: "Force Unmount")
                return alert.runModal() == .alertSecondButtonReturn
            }
            if !choice { return false }
        }

        // Reset the suppression window after any confirm dialog so a long pause cannot expire it.
        markUserUnmount()
        _ = runCommand("/sbin/umount", [mountPoint], timeout: 8)
        if isMountPointActive() {
            _ = runCommand("/sbin/umount", ["-f", mountPoint], timeout: 8)
        }
        if isMountPointActive() {
            _ = runCommand("/usr/sbin/diskutil", ["unmount", "force", mountPoint], timeout: 12)
        }

        if let pid = lockedManagedPID() ?? findRcloneMountPID() {
            _ = kill(pid_t(pid), SIGTERM)
            for _ in 0..<10 {
                if !pidIsAlive(pid) { break }
                Thread.sleep(forTimeInterval: 0.2)
            }
            if pidIsAlive(pid) {
                _ = kill(pid_t(pid), SIGKILL)
            }
        }
        setManagedPID(nil)
        return !isMountPointActive()
    }

    /// rclone mount requires an empty existing directory.
    private func prepareMountDirectory() -> Bool {
        let fm = FileManager.default
        if isMountPointActive() { return true }
        if !fm.fileExists(atPath: mountPoint) {
            do {
                try fm.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
            } catch {
                DispatchQueue.main.async {
                    self.alert("Mount failed", "Could not create \(mountPoint): \(error.localizedDescription)")
                }
                return false
            }
        }
        let items = (try? fm.contentsOfDirectory(atPath: mountPoint)) ?? []
        let junk: Set<String> = [".DS_Store", ".metadata_never_index"]
        for name in items where junk.contains(name) || name.hasPrefix("._") {
            try? fm.removeItem(atPath: (mountPoint as NSString).appendingPathComponent(name))
        }
        let leftovers = ((try? fm.contentsOfDirectory(atPath: mountPoint)) ?? [])
            .filter { $0 != "." && $0 != ".." }
        if !leftovers.isEmpty {
            DispatchQueue.main.async {
                self.alert(
                    "Mount failed",
                    "\(mountPoint) is not empty. Move or delete local files there, then mount again."
                )
            }
            return false
        }
        return true
    }

    private func disableSpotlightIndexing() {
        // mdutil on a user NFS mount often reports unknown state without admin rights.
        // Do not write .metadata_never_index onto the Drive mount: rclone would upload it.
        _ = runCommand("/usr/bin/mdutil", ["-i", "off", mountPoint], timeout: 8)
    }

    private func isMountPointActive() -> Bool {
        let out = runCommand("/sbin/mount", [], timeout: 5)
        let needle = " on \(mountPoint) "
        return out.output.split(separator: "\n").contains { $0.contains(needle) }
    }

    /// Prefer a live rclone PID. The daemon parent can exit after `--daemon-wait` while the child keeps the mount.
    private func liveMountPID() -> Int? {
        if let managed = lockedManagedPID(), pidIsAlive(managed), pidIsRcloneMount(managed) {
            return managed
        }
        if let found = findRcloneMountPID() {
            setManagedPID(found)
            return found
        }
        setManagedPID(nil)
        return nil
    }

    private func findRcloneMountPID() -> Int? {
        let lsof = runCommand("/usr/sbin/lsof", ["-nP", "-iTCP:5572", "-sTCP:LISTEN"], timeout: 5)
        if lsof.status == 0 {
            for line in lsof.output.split(separator: "\n").dropFirst() {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2, let pid = Int(parts[1]), pidIsAlive(pid), pidIsRcloneMount(pid) {
                    return pid
                }
            }
        }
        let out = runCommand("/usr/bin/pgrep", ["-f", "rclone mount"], timeout: 5)
        for line in out.output.split(separator: "\n") {
            if let pid = Int(line.trimmingCharacters(in: .whitespaces)), pidIsAlive(pid), pidIsRcloneMount(pid) {
                return pid
            }
        }
        return nil
    }

    private func pidIsRcloneMount(_ pid: Int) -> Bool {
        let ps = runCommand("/bin/ps", ["-p", "\(pid)", "-o", "command="], timeout: 5)
        return ps.output.contains("rclone") && ps.output.contains(" mount ") && ps.output.contains(mountPoint)
    }

    private func pidIsAlive(_ pid: Int) -> Bool {
        kill(pid_t(pid), 0) == 0
    }

    private func processUptime(_ pid: Int) -> String? {
        let ps = runCommand("/bin/ps", ["-p", "\(pid)", "-o", "etime="], timeout: 5)
        let t = ps.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

  // MARK: rclone RC

    private func rcVFSStats() -> [String: Any]? {
        let result = runCommand(rclonePath, ["rc", "vfs/stats", "--url", rcURL], timeout: 4)
        guard result.status == 0,
              let data = result.output.data(using: .utf8),
              let obj = jsonObject(from: data) else { return nil }
        if obj["error"] != nil { return nil }
        return obj
    }

    private func uploadPendingCount(from stats: [String: Any]? = nil) -> Int {
        guard let stats = stats ?? rcVFSStats(),
              let disk = stats["diskCache"] as? [String: Any] else { return 0 }
        return jsonInt(disk["uploadsInProgress"]) + jsonInt(disk["uploadsQueued"])
    }

    private func applyBWLimit(_ limit: BWLimit) {
        let rate = limit == .off ? "off" : limit.rawValue
        _ = runCommand(rclonePath, ["rc", "core/bwlimit", "--url", rcURL, "rate=\(rate)"], timeout: 4)
    }

  // MARK: Quota & cache

    private func refreshQuotaIfNeeded(force: Bool) {
        stateLock.lock()
        let fetchedAt = quotaFetchedAt
        stateLock.unlock()
        if !force, let at = fetchedAt, Date().timeIntervalSince(at) < 600 { return }
        let remote = appSettings.remote
        let result = runCommand(rclonePath, ["about", remote, "--json"], timeout: 20)
        guard result.status == 0,
              let data = result.output.data(using: .utf8),
              let obj = jsonObject(from: data),
              let used = (obj["used"] as? NSNumber)?.int64Value,
              let total = (obj["total"] as? NSNumber)?.int64Value else {
            return
        }
        let line = "Quota: \(formatBytes(used)) of \(formatBytes(total)) used"
        stateLock.lock()
        cachedQuotaLine = line
        quotaFetchedAt = Date()
        stateLock.unlock()
    }

    private func cacheSizeLineCached() -> String? {
        stateLock.lock()
        let cached = cachedCacheLine
        let at = cacheLineFetchedAt
        stateLock.unlock()
        if let cached, let at, Date().timeIntervalSince(at) < 30 {
            return cached
        }
        let line = cacheSizeLine()
        stateLock.lock()
        cachedCacheLine = line
        cacheLineFetchedAt = Date()
        stateLock.unlock()
        return line
    }

    private func cacheSizeLine() -> String? {
        guard FileManager.default.fileExists(atPath: cacheDir) else {
            return "Cache: empty"
        }
        let du = runCommand("/usr/bin/du", ["-sk", cacheDir], timeout: 8)
        guard du.status == 0 else { return nil }
        let parts = du.output.split(separator: "\t")
        guard let kb = Int(parts.first ?? "") else { return nil }
        return "Cache: \(formatBytes(Int64(kb) * 1024))"
    }

  // MARK: Log

    private func ensureLogFile() {
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
    }

    private func markLogWatchStart() {
        ensureLogFile()
        let size = ((try? FileManager.default.attributesOfItem(atPath: logPath)[.size] as? NSNumber)?.uint64Value) ?? 0
        stateLock.lock()
        logWatchOffset = size
        stateLock.unlock()
    }

    private func lockedLogWatchOffset() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return logWatchOffset
    }

    /// Last real rclone error logged after the current mount started. Finder NFS exclusive-mode noise is ignored.
    private func recentLogError() -> String? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: logPath)) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let watch = lockedLogWatchOffset()
        let window: UInt64 = 64 * 1024
        let tailStart = size > window ? size - window : 0
        let start = max(watch, tailStart)
        guard start < size else { return nil }
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(),
              var text = String(data: data, encoding: .utf8) else { return nil }
        if start == tailStart && tailStart > watch && start > 0, let nl = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: nl)...])
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let errors = lines.filter { line in
            let s = String(line)
            if s.contains("failing create to indicate lack of support for 'exclusive' mode") { return false }
            return s.contains(" ERROR ") || s.contains(" Fatal ")
        }
        guard let last = errors.last else { return nil }
        return String(last.suffix(120))
    }

    private func appendLog(_ message: String) {
        ensureLogFile()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd HH:mm:ss"
        let line = "\(formatter.string(from: Date())) NOTICE: \(message)\n"
        guard let data = line.data(using: .utf8),
              let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

  // MARK: Actions

    @objc private func openInFinder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: mountPoint))
    }

    @objc private func openWeb() {
        NSWorkspace.shared.open(URL(string: "https://drive.google.com")!)
    }

    @objc private func copyMountPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mountPoint, forType: .string)
    }

    @objc private func toggleReadOnly() {
        appSettings.readOnlyMount.toggle()
        SettingsStore.save(appSettings)
        let mounted = currentState.phase == .mounted || currentState.phase == .uploading
        if mounted {
            alert("Read-Only", "Remount for this setting to take effect.")
        }
        refreshMenuIfOpen()
    }

    @objc private func setBWLimit(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let limit = BWLimit(rawValue: raw) else { return }
        appSettings.bwLimit = limit
        SettingsStore.save(appSettings)
        if currentState.phase == .mounted || currentState.phase == .uploading {
            let limit = appSettings.bwLimit
            queue.async { [weak self] in self?.applyBWLimit(limit) }
        }
        refreshMenuIfOpen()
    }

    @objc private func toggleDesktopShortcut() {
        appSettings.desktopShortcut.toggle()
        SettingsStore.save(appSettings)
        queue.async { [weak self] in self?.syncDesktopShortcut() }
        refreshMenuIfOpen()
    }

    private func syncDesktopShortcut() {
        let fm = FileManager.default
        if appSettings.desktopShortcut {
            try? fm.removeItem(atPath: desktopLink)
            try? fm.createSymbolicLink(atPath: desktopLink, withDestinationPath: mountPoint)
        } else {
            try? fm.removeItem(atPath: desktopLink)
        }
    }

    @objc private func setRemote(_ sender: NSMenuItem) {
        guard let remote = sender.representedObject as? String else { return }
        appSettings.remote = remote
        SettingsStore.save(appSettings)
        refreshMenuIfOpen()
    }

    @objc private func revealCache() {
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: cacheDir))
    }

    @objc private func clearCache() {
        let alert = NSAlert()
        alert.messageText = "Clear VFS cache?"
        alert.informativeText = "Removes cached files under \(cacheDir). Drive must be unmounted."
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        queue.async {
            let vfs = (cacheDir as NSString).appendingPathComponent("vfs")
            let meta = (cacheDir as NSString).appendingPathComponent("vfsMeta")
            try? FileManager.default.removeItem(atPath: vfs)
            try? FileManager.default.removeItem(atPath: meta)
            self.stateLock.lock()
            self.cachedCacheLine = nil
            self.cacheLineFetchedAt = nil
            self.stateLock.unlock()
            DispatchQueue.main.async { self.refreshStatus() }
        }
    }

    @objc private func testConnection() {
        queue.async { [weak self] in
            guard let self = self else { return }
            let remote = self.appSettings.remote
            let result = runCommand(rclonePath, ["lsd", remote, "--max-depth", "1"], timeout: 30)
            DispatchQueue.main.async {
                if result.status == 0 {
                    self.alert("Connection OK", "rclone can list \(remote)")
                } else {
                    let body = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    let alert = NSAlert()
                    alert.messageText = "Connection failed"
                    alert.informativeText = body.isEmpty
                        ? "Check rclone config. For OAuth repair run in Terminal:\nrclone config reconnect \(remote)"
                        : body + "\n\nOAuth repair:\nrclone config reconnect \(remote)"
                    alert.runModal()
                }
            }
        }
    }

    @objc private func openLog() {
        ensureLogFile()
        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
    }

    @objc private func quitApp() {
        queue.async { [weak self] in
            guard let self = self else { return }
            let pending = self.uploadPendingCount()
            let copying = self.isTransferRunning()
            DispatchQueue.main.async {
                if copying {
                    let alert = NSAlert()
                    alert.messageText = "Copy in progress"
                    alert.informativeText = "Quitting GDriveBar cancels the current rclone copy. Drive stays mounted."
                    alert.addButton(withTitle: "Quit and Cancel Copy")
                    alert.addButton(withTitle: "Cancel")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    self.cancelTransferProcess()
                } else if pending > 0 {
                    let alert = NSAlert()
                    alert.messageText = "Uploads in progress"
                    alert.informativeText = "Quitting GDriveBar leaves Drive mounted; uploads continue in rclone."
                    alert.addButton(withTitle: "Quit")
                    alert.addButton(withTitle: "Cancel")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                }
                NSApp.terminate(nil)
            }
        }
    }

    @objc private func toggleNotify() {
        let enable = !appSettings.notifyOnUnmount
        if !enable {
            appSettings.notifyOnUnmount = false
            SettingsStore.save(appSettings)
            refreshMenuIfOpen()
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.appSettings.notifyOnUnmount = granted
                SettingsStore.save(self.appSettings)
                if !granted {
                    self.alert("Notifications", "Enable notifications for GDriveBar in System Settings.")
                }
                self.refreshMenuIfOpen()
            }
        }
    }

    private func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "com.user.gdrivebar.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

  // MARK: Login item

    private func loginItemEnabled() -> Bool {
        if FileManager.default.fileExists(atPath: barLoginPlistPath) { return true }
        return runCommand("/bin/launchctl", ["print", "\(launchctlDomain)/\(barLoginLabel)"], timeout: 5).status == 0
    }

    private func setLoginItem(enabled: Bool) {
        if enabled {
            guard FileManager.default.fileExists(atPath: appPath) else {
                DispatchQueue.main.async {
                    self.alert("Launch at login", "Install GDriveBar to /Applications first.")
                }
                return
            }
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key><string>\(barLoginLabel)</string>
              <key>ProgramArguments</key>
              <array>
                <string>/usr/bin/open</string>
                <string>-g</string>
                <string>-a</string>
                <string>\(appPath)</string>
              </array>
              <key>RunAtLoad</key><true/>
              <key>KeepAlive</key><false/>
            </dict>
            </plist>
            """
            try? FileManager.default.createDirectory(
                atPath: (barLoginPlistPath as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            try? plist.write(toFile: barLoginPlistPath, atomically: true, encoding: .utf8)
            if runCommand("/bin/launchctl", ["print", "\(launchctlDomain)/\(barLoginLabel)"]).status != 0 {
                _ = runCommand("/bin/launchctl", ["bootstrap", launchctlDomain, barLoginPlistPath])
            }
        } else {
            _ = runCommand("/bin/launchctl", ["bootout", "\(launchctlDomain)/\(barLoginLabel)"])
            try? FileManager.default.removeItem(atPath: barLoginPlistPath)
        }
        refreshStatus()
    }

    @objc private func toggleLoginItem() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.setLoginItem(enabled: !self.loginItemEnabled())
            DispatchQueue.main.async { self.refreshMenuIfOpen() }
        }
    }

  // MARK: Remotes

    private func listRemotesCached() -> [String] {
        stateLock.lock()
        let cached = cachedRemotes
        let at = remotesFetchedAt
        stateLock.unlock()
        if let at, Date().timeIntervalSince(at) < 60, !cached.isEmpty {
            return cached
        }
        let remotes = listRemotes()
        stateLock.lock()
        cachedRemotes = remotes
        remotesFetchedAt = Date()
        stateLock.unlock()
        return remotes
    }

    private func listRemotes() -> [String] {
        guard FileManager.default.fileExists(atPath: rclonePath) else { return [defaultRemote] }
        let out = runCommand(rclonePath, ["listremotes"], timeout: 8)
        let remotes = out.output.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if remotes.isEmpty { return [defaultRemote] }
        return remotes
    }

  // MARK: Locked state

    private func lockedManagedPID() -> Int? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return managedPID
    }

    private func setManagedPID(_ pid: Int?) {
        stateLock.lock()
        managedPID = pid
        stateLock.unlock()
    }

    private func lockedQuotaLine() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedQuotaLine
    }

    private func lockedSettings() -> AppSettings {
        if Thread.isMainThread { return appSettings }
        return DispatchQueue.main.sync { self.appSettings }
    }

    private func transferSnapshot() -> (label: String, progress: String) {
        transferLock.lock()
        defer { transferLock.unlock() }
        return (transferLabel, transferProgress)
    }

    private func markUserUnmount() {
        stateLock.lock()
        userUnmountUntil = Date().addingTimeInterval(20)
        stateLock.unlock()
    }

    private func isUserUnmountWindowActive() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let until = userUnmountUntil else { return false }
        return Date() < until
    }

    private func clearUserUnmountWindow() {
        stateLock.lock()
        userUnmountUntil = nil
        stateLock.unlock()
    }

    private func setRecoveringFromWake(_ value: Bool) {
        stateLock.lock()
        recoveringFromWake = value
        stateLock.unlock()
    }

    private func isRecoveringFromWake() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return recoveringFromWake
    }

  // MARK: Transfer

    @objc private func downloadFromDrive() {
        guard !isTransferRunning() else { return }
        NSApp.activate(ignoringOtherApps: true)

        guard let remoteSpec = pickDriveItem(directoriesOnly: false, title: "Download from Drive") else { return }
        if remoteSpec == appSettings.remote {
            alert("Download from Drive", "Pick a file or folder inside Google Drive.")
            return
        }

        let destPanel = NSOpenPanel()
        destPanel.title = "Save to Folder"
        destPanel.canChooseFiles = false
        destPanel.canChooseDirectories = true
        destPanel.canCreateDirectories = true
        destPanel.allowsMultipleSelection = false
        destPanel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        destPanel.prompt = "Download Here"
        guard destPanel.runModal() == .OK, let destDir = destPanel.url?.path else { return }

        let name = driveItemName(remoteSpec)
        queue.async { [weak self] in
            guard let self = self else { return }
            let sourceIsDir = self.driveItemIsDirectory(remoteSpec)
            let destPath = sourceIsDir
                ? (destDir as NSString).appendingPathComponent(name)
                : destDir
            DispatchQueue.main.async {
                self.startTransfer(
                    label: "Downloading \(name)",
                    source: remoteSpec,
                    destination: destPath
                )
            }
        }
    }

    @objc private func uploadToDrive() {
        guard !isTransferRunning() else { return }
        NSApp.activate(ignoringOtherApps: true)

        let srcPanel = NSOpenPanel()
        srcPanel.title = "Upload to Drive"
        srcPanel.canChooseFiles = true
        srcPanel.canChooseDirectories = true
        srcPanel.allowsMultipleSelection = false
        srcPanel.prompt = "Choose"
        guard srcPanel.runModal() == .OK, let localPath = srcPanel.url?.path else { return }

        guard let destRemote = pickDriveItem(directoriesOnly: true, title: "Upload into Drive Folder") else { return }

        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: localPath, isDirectory: &isDir)
        let name = (localPath as NSString).lastPathComponent
        let remoteDest: String
        if isDir.boolValue {
            remoteDest = destRemote.hasSuffix(":") ? destRemote + name : destRemote + "/" + name
        } else {
            remoteDest = destRemote
        }

        startTransfer(
            label: "Uploading \(name)",
            source: localPath,
            destination: remoteDest
        )
    }

    @objc private func cancelTransfer() {
        cancelTransferProcess()
        refreshMenuIfOpen()
    }

    /// Pick a Drive file or folder. Uses the mount when it is active; otherwise asks for a remote path.
    private func pickDriveItem(directoriesOnly: Bool, title: String) -> String? {
        let phase = currentState.phase
        let mountReady = phase == .mounted || phase == .uploading || phase == .stale
        if mountReady {
            let panel = NSOpenPanel()
            panel.title = title
            panel.canChooseFiles = !directoriesOnly
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.directoryURL = URL(fileURLWithPath: mountPoint)
            panel.prompt = "Choose"
            guard panel.runModal() == .OK, let path = panel.url?.path else { return nil }
            guard let remote = remoteSpec(forMountPath: path) else {
                alert(title, "Choose an item inside \(mountPoint).")
                return nil
            }
            return remote
        }

        let hint = directoriesOnly
            ? "Drive is unmounted. Enter a folder path relative to \(appSettings.remote), or leave blank for the Drive root."
            : "Drive is unmounted. Enter a file or folder path relative to \(appSettings.remote)."
        guard let typed = promptText(title: title, message: hint, placeholder: "folder/file.zip") else { return nil }
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return directoriesOnly ? appSettings.remote : nil
        }
        return appSettings.remote + trimmed
    }

    private func promptText(title: String, message: String, placeholder: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = placeholder
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    private func remoteSpec(forMountPath path: String) -> String? {
        let root = (mountPoint as NSString).standardizingPath
        let std = (path as NSString).standardizingPath
        if std == root { return appSettings.remote }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard std.hasPrefix(prefix) else { return nil }
        let rel = String(std.dropFirst(prefix.count))
        return rel.isEmpty ? appSettings.remote : appSettings.remote + rel
    }

    private func driveItemName(_ remoteSpec: String) -> String {
        let remote = appSettings.remote
        var rel = remoteSpec
        if rel.hasPrefix(remote) {
            rel = String(rel.dropFirst(remote.count))
        }
        rel = rel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if rel.isEmpty { return "Drive" }
        return (rel as NSString).lastPathComponent
    }

    private func driveItemIsDirectory(_ remoteSpec: String) -> Bool {
        if let mountPath = mountPath(forRemoteSpec: remoteSpec) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: mountPath, isDirectory: &isDir) {
                return isDir.boolValue
            }
        }
        let result = runCommand(rclonePath, ["lsjson", "--stat", remoteSpec], timeout: 20)
        guard result.status == 0,
              let data = result.output.data(using: .utf8),
              let obj = jsonObject(from: data) else {
            return false
        }
        return (obj["IsDir"] as? Bool) ?? false
    }

    private func mountPath(forRemoteSpec remoteSpec: String) -> String? {
        let remote = appSettings.remote
        guard remoteSpec.hasPrefix(remote) else { return nil }
        let rel = String(remoteSpec.dropFirst(remote.count))
        if rel.isEmpty { return mountPoint }
        return (mountPoint as NSString).appendingPathComponent(rel)
    }

    private func startTransfer(label: String, source: String, destination: String) {
        guard !isTransferRunning() else { return }
        guard FileManager.default.fileExists(atPath: rclonePath) else {
            alert("Copy failed", "rclone not found at \(rclonePath)")
            return
        }

        var args = ["copy", source, destination, "--progress", "--stats", "1s", "--stats-one-line"]
        let settings = appSettings
        if settings.bwLimit != .off {
            args.append(contentsOf: ["--bwlimit", settings.bwLimit.rawValue])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: rclonePath)
        proc.arguments = args
        let errPipe = Pipe()
        proc.standardOutput = errPipe
        proc.standardError = errPipe

        transferLock.lock()
        transferProcess = proc
        transferRunning = true
        transferCancelled = false
        transferLabel = label
        transferProgress = "Starting…"
        transferLastError = ""
        transferLock.unlock()
        appendLog("GDriveBar copy start: \(label) :: \(source) -> \(destination)")
        updateIcon(for: currentState)
        refreshMenuIfOpen()

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            self?.updateTransferProgress(from: text)
        }

        proc.terminationHandler = { [weak self] finished in
            errPipe.fileHandleForReading.readabilityHandler = nil
            let leftover = errPipe.fileHandleForReading.readDataToEndOfFile()
            if let text = String(data: leftover, encoding: .utf8), !text.isEmpty {
                self?.updateTransferProgress(from: text)
            }
            DispatchQueue.main.async {
                self?.finishTransfer(status: finished.terminationStatus)
            }
        }

        do {
            try proc.run()
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            transferLock.lock()
            transferProcess = nil
            transferRunning = false
            transferLabel = ""
            transferProgress = ""
            transferLastError = ""
            transferLock.unlock()
            appendLog("GDriveBar copy error: \(label) :: \(error.localizedDescription)")
            alert("Copy failed", error.localizedDescription)
            refreshMenuIfOpen()
        }
    }

    private func updateTransferProgress(from text: String) {
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }
        let lastError = lines.last { $0.contains(" ERROR ") || $0.contains(" Fatal ") }
        let last = lines.last { !$0.contains(" ERROR ") && !$0.contains(" Fatal ") } ?? lines.last
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.transferLock.lock()
            if let last { self.transferProgress = last }
            if let lastError { self.transferLastError = lastError }
            let progress = self.transferProgress
            self.transferLock.unlock()
            if self.menuIsOpen {
                self.transferProgressItem?.title = truncateMenu(progress, max: 64)
            }
        }
    }

    private func finishTransfer(status: Int32) {
        transferLock.lock()
        let cancelled = transferCancelled
        let label = transferLabel
        let lastError = transferLastError
        transferProcess = nil
        transferRunning = false
        transferCancelled = false
        transferLabel = ""
        transferProgress = ""
        transferLastError = ""
        transferLock.unlock()
        transferProgressItem = nil

        updateIcon(for: currentState)
        refreshMenuIfOpen()
        refreshQuotaIfNeededAsync()

        if cancelled {
            appendLog("GDriveBar copy cancelled: \(label)")
            postNotification(title: "Copy cancelled", body: label)
            return
        }
        if status == 0 {
            appendLog("GDriveBar copy finished: \(label)")
            postNotification(title: "Copy finished", body: label)
            refreshStatus()
        } else {
            let detail = lastError.isEmpty
                ? "\(label) exited with status \(status). Check View Log if Drive auth needs repair."
                : lastError
            appendLog("GDriveBar copy error: \(detail)")
            alert("Copy failed", detail)
        }
    }

    private func refreshQuotaIfNeededAsync() {
        queue.async { [weak self] in
            self?.refreshQuotaIfNeeded(force: true)
            DispatchQueue.main.async { self?.refreshStatus() }
        }
    }

    private func cancelTransferProcess() {
        transferLock.lock()
        transferCancelled = true
        let proc = transferProcess
        transferLock.unlock()
        guard let proc, proc.isRunning else { return }
        proc.terminate()
        DispatchQueue.global(qos: .utility).async {
            Thread.sleep(forTimeInterval: 1.5)
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
    }

    private func isTransferRunning() -> Bool {
        transferLock.lock()
        defer { transferLock.unlock() }
        return transferRunning
    }

  // MARK: UI helpers

    private func refreshMenuIfOpen() {
        if menuIsOpen { rebuildMenu(state: currentState) }
    }

    private func alert(_ title: String, _ message: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.runModal()
    }
}

// MARK: - Entry

if !acquireSingleInstanceLock() {
    let alert = NSAlert()
    alert.messageText = "GDriveBar"
    alert.informativeText = "Another instance is already running."
    alert.runModal()
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
