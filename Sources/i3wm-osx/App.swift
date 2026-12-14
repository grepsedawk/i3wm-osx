import AppKit
import Darwin
import Foundation

final class I3App {
    let configPath: String
    let restoreStatePath: String?
    var config: I3Config = I3Config()
    let manager: WindowManager
    let hotkeys: HotkeyManager
    let ipc: IPCServer
    let bar: BarController
    let ssid = SSIDProvider()
    let instanceLock: SingleInstanceLock

    init(
        configPath: String,
        restoreStatePath: String? = nil,
        instanceLock: SingleInstanceLock
    ) {
        self.configPath = configPath
        self.restoreStatePath = restoreStatePath
        self.instanceLock = instanceLock
        self.manager = WindowManager()
        self.hotkeys = HotkeyManager()
        self.ipc = IPCServer()
        self.bar = BarController()
    }

    private var statusEvents: StatusEventMonitor?
    private var trustWatcher: DispatchSourceTimer?
    private var lastTrust: Bool = false

    func start() {
        Logger.info("starting i3wm-osx pid=\(getpid()), config: \(configPath)")
        Logger.info("bundle path: \(Bundle.main.bundlePath)")
        Logger.info("running from: \(ProcessInfo.processInfo.arguments[0])")
        let trusted = AX.ensureTrusted(prompt: true)
        lastTrust = trusted
        Logger.info("Accessibility trust: \(trusted ? "GRANTED" : "DENIED")")
        if !trusted {
            Logger.warn("Accessibility permission not granted — System Settings > Privacy & Security > Accessibility. We will retry automatically once granted.")
        }
        loadConfig()
        Logger.info("screens: \(NSScreen.screens.count) — \(NSScreen.screens.map { $0.localizedName }.joined(separator: ", "))")
        manager.bind(config: config, bar: bar)

        let restoredSnapshot: RestartSnapshot? = restoreStatePath.flatMap { path in
            let snap = RestartState.load(path)
            try? FileManager.default.removeItem(atPath: path)
            return snap
        }

        // Defer layout when restoring so the bootstrap-built tree (all windows
        // shoved into the current workspace) never gets rendered — we draw
        // once, with the restored tree.
        manager.bootstrap(deferLayout: restoredSnapshot != nil)
        if let snap = restoredSnapshot {
            Logger.info("restoring state: \(snap.workspaces.count) workspaces, \(snap.windowState.count) window states, mode=\(snap.mode)")
            manager.applyRestoreSnapshot(snap)
        }
        Logger.info("bootstrap complete — outputs=\(manager.outputs.count) windows=\(manager.windowsByID.count) workspaces=\(manager.ledger.workspaces.count)")
        hotkeys.bind(commandHandler: { [weak self] cmd in self?.run(commandText: cmd) })
        hotkeys.apply(config: config)
        hotkeys.start()
        if let snap = restoredSnapshot, snap.mode != "default" {
            hotkeys.setMode(snap.mode)
        }
        Logger.info("hotkey tap: \(hotkeys.isInstalled ? "INSTALLED" : "FAILED (need Input Monitoring permission)")")
        bar.bind(config: config, manager: manager)
        bar.start()
        Logger.info("bar windows: \(bar.windows.count)")
        ipc.bind(commandHandler: { [weak self] cmd in self?.run(commandText: cmd) ?? "[]" }, manager: manager, config: { [weak self] in self?.config ?? I3Config() })
        ipc.start()
        ssid.onWiFiChange = { [weak self] in
            self?.bar.triggerStatusRefresh(reason: StatusEventKind.wifi.rawValue)
        }
        ssid.start()
        let monitor = StatusEventMonitor { [weak self] kind in
            guard let self else { return }
            switch kind {
            case .wifi:
                self.ssid.refreshNow { [weak self] in
                    self?.bar.triggerStatusRefresh(reason: StatusEventKind.wifi.rawValue)
                }
            case .battery, .volume:
                self.bar.triggerStatusRefresh(reason: kind.rawValue)
            }
        }
        monitor.start()
        statusEvents = monitor
        // On restart, once-only `exec` directives already ran in the prior
        // instance; only `exec_always` (once=false) re-fires.
        if restoreStatePath == nil {
            runStartupExecs(once: true)
        }
        runStartupExecs(once: false)
        startTrustWatcher()

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.manager.handleAppLaunched(app)
        }
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.manager.handleAppTerminated(app)
        }
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.manager.handleAppActivated(app)
        }
        center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.manager.handleSpaceChanged()
            self?.bar.updateVisibility()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.manager.handleScreensChanged()
            self?.bar.handleScreensChanged()
        }
    }

    func loadConfig() {
        do {
            config = try I3Config.load(path: configPath)
            Logger.info("loaded \(config.bindings.count) bindings, \(config.modes.count) modes")
        } catch {
            Logger.warn("config load failed: \(error). Using empty config.")
            config = I3Config()
        }
    }

    func reload() {
        loadConfig()
        manager.bind(config: config, bar: bar)
        hotkeys.apply(config: config)
        bar.bind(config: config, manager: manager)
        bar.rebuildWindows()
    }

    private func startTrustWatcher() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.manager.pruneTerminatedApplications()
            self.bar.updateVisibility()
            self.hotkeys.ensureTapEnabled()
            let now = AXIsProcessTrusted()
            if now && !self.lastTrust {
                Logger.info("Accessibility trust GAINED — re-bootstrapping window manager")
                self.lastTrust = true
                self.manager.bootstrap()
                Logger.info("re-bootstrap done — windows=\(self.manager.windowsByID.count)")
                if !self.hotkeys.isInstalled {
                    self.hotkeys.start()
                    Logger.info("hotkey tap retry: \(self.hotkeys.isInstalled ? "INSTALLED" : "still failing — grant Input Monitoring too")")
                }
            } else if !now && self.lastTrust {
                Logger.warn("Accessibility trust LOST")
                self.lastTrust = false
            } else if now {
                self.manager.recoverOrphanWindows()
            }
        }
        timer.resume()
        trustWatcher = timer
    }

    func runStartupExecs(once: Bool) {
        for e in config.execs where e.once == once {
            I3App.shell(e.command)
        }
    }

    @discardableResult
    func run(commandText: String) -> String {
        let trimmed = commandText.trimmingCharacters(in: .whitespacesAndNewlines)
        Logger.info("cmd: \(trimmed)")
        let cmds = CommandParser.parse(commandText)
        var results: [[String: Any]] = []
        for c in cmds {
            let ok = CommandExecutor.execute(c, app: self)
            results.append(["success": ok])
        }
        if let json = try? JSONSerialization.data(withJSONObject: results) {
            return String(data: json, encoding: .utf8) ?? "[]"
        }
        return "[]"
    }

    static func shell(_ command: String) {
        Logger.info("exec: \(command)")
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", command]
        do { try task.run() } catch { Logger.warn("exec failed: \(error)") }
    }
}

func shell(_ command: String) { I3App.shell(command) }

enum Logger {
    static let prefix = "[i3wm-osx]"
    static let logPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dir = "\(home)/Library/Logs"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return "\(dir)/i3wm-osx.log"
    }()
    static let fileHandle: FileHandle? = {
        let path = logPath
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        let h = FileHandle(forWritingAtPath: path)
        try? h?.seekToEnd()
        if let h {
            let flags = fcntl(h.fileDescriptor, F_GETFD)
            if flags >= 0 {
                _ = fcntl(h.fileDescriptor, F_SETFD, flags | FD_CLOEXEC)
            }
        }
        return h
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static func emit(_ level: String, _ s: String) {
        let line = "\(timeFormatter.string(from: Date())) \(prefix) \(level)\(s)\n"
        FileHandle.standardError.write(Data(line.utf8))
        try? fileHandle?.write(contentsOf: Data(line.utf8))
    }

    static func info(_ s: String) { emit("", s) }
    static func warn(_ s: String) { emit("WARN ", s) }
    static func debug(_ s: String) {
        if ProcessInfo.processInfo.environment["I3WM_OSX_DEBUG"] != nil { emit("DBG ", s) }
    }
}
