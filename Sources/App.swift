import AppKit
import AVFoundation
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private var cfg = Config.load()
    private let pipeline = Pipeline()
    private var session: RecordingSession?
    private var micBusySince: Date?
    private var micFreeSince: Date? = Date()
    /// Set after a manual stop while the call is still going, so it does not restart at once.
    private var suppressUntilFree = false
    private var users: [MicUser] = []
    private var ticks = 0
    private var hasKey = false
    private var termSource: DispatchSourceSignal?

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        Paths.ensure()
        log("app: launched, notes -> \(Paths.expand(cfg.notesDir).path)")
        installEditMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        pipeline.onChange = { [weak self] in self?.refreshIcon() }
        pipeline.onNote = { [weak self] title, path in self?.noteReady(title: title, path: path) }

        requestPermissions()
        DispatchQueue.global(qos: .utility).async {
            let key = Keychain.get("deepgram") != nil
            DispatchQueue.main.async { self.hasKey = key }
        }
        Pipeline.recoverInterrupted()
        pipeline.kick(cfg)

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)

        // launchctl / logout send SIGTERM: close the recording cleanly first.
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { [weak self] in
            self?.finishSession(discard: false, process: false)
            flushLog()
            exit(0)
        }
        src.resume()
        termSource = src
        refreshIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        finishSession(discard: false, process: false)
        flushLog()
    }

    private func requestPermissions() {
        // Each of these shows its macOS prompt once, at launch instead of mid-meeting.
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            log("permission: microphone \(ok ? "granted" : "DENIED")")
        }
        try? FileManager.default.createDirectory(at: Paths.expand(cfg.notesDir), withIntermediateDirectories: true)
        let warmup = SystemTap()
        do {
            try warmup.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { warmup.stop() }
        } catch {
            log("permission: system audio tap failed: \(error)")
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Menu-bar-only apps have no Edit menu, and without one ⌘V does not work in text fields.
    private func installEditMenu() {
        let main = NSMenu()
        let item = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        item.submenu = edit
        main.addItem(item)
        NSApp.mainMenu = main
    }

    // MARK: - Detection loop

    private func tick() {
        ticks += 1
        let now = Date()
        if ticks % 2 == 0 {
            users = MicMonitor.meetingUsers(cfg)
            if users.isEmpty {
                micBusySince = nil
                if micFreeSince == nil { micFreeSince = now }
                suppressUntilFree = false
            } else {
                micFreeSince = nil
                if micBusySince == nil { micBusySince = now }
            }
        }

        if let session {
            session.watchdog()
            let auto = !session.meta.manual
            if auto, let free = micFreeSince, now.timeIntervalSince(free) >= cfg.stopGraceSec {
                log("detect: mic released, stopping")
                finishSession(discard: false, process: true)
            } else if now.timeIntervalSince(session.start) >= cfg.maxDurationSec {
                log("detect: max duration reached, stopping")
                suppressUntilFree = true
                finishSession(discard: false, process: true)
            }
        } else if cfg.autoDetect, !suppressUntilFree, let busy = micBusySince,
                  now.timeIntervalSince(busy) >= cfg.startDelaySec, let user = users.first {
            log("detect: mic in use by \(user.displayName) [\(user.bundleID)]")
            startSession(source: user.displayName, bundle: user.bundleID, manual: false)
        }

        // Retry anything stuck (network down, key added later) every 10 minutes.
        if ticks % 600 == 0, pipeline.currentID == nil, !Pipeline.pending().isEmpty { pipeline.kick(cfg) }
        refreshIcon()
    }

    private func startSession(source: String, bundle: String, manual: Bool) {
        guard session == nil else { return }
        do {
            session = try RecordingSession(source: source, bundle: bundle, manual: manual)
        } catch {
            log("record: could not start: \(error)")
            suppressUntilFree = true
        }
        refreshIcon()
    }

    private func finishSession(discard: Bool, process: Bool) {
        guard let s = session else { return }
        session = nil
        let dir = s.finish()
        if discard {
            try? FileManager.default.removeItem(at: dir)
            log("record: discarded \(dir.lastPathComponent)")
        } else if process {
            pipeline.kick(cfg)
        }
        refreshIcon()
    }

    // MARK: - Status item

    private func symbol(_ name: String, color: NSColor? = nil) -> NSImage? {
        guard var img = NSImage(systemSymbolName: name, accessibilityDescription: "Muesli") else { return nil }
        if let color, let tinted = img.withSymbolConfiguration(.init(paletteColors: [color])) {
            img = tinted
            img.isTemplate = false
        } else {
            img.isTemplate = true
        }
        return img
    }

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        if let session {
            button.image = symbol("record.circle.fill", color: .systemRed)
            button.title = " " + formatClock(Date().timeIntervalSince(session.start))
        } else if pipeline.currentID != nil {
            button.image = symbol("ellipsis.circle")
            button.title = ""
        } else {
            button.image = symbol(cfg.autoDetect ? "waveform" : "waveform.slash")
            button.title = ""
        }
        if button.image == nil { button.title = session != nil ? "● REC" : "Muesli" }
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        cfg = Config.load()
        menu.removeAllItems()

        func info(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        func action(_ title: String, _ sel: Selector, key: String = "", on: Bool? = nil, object: Any? = nil) {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            item.target = self
            item.representedObject = object
            if let on { item.state = on ? .on : .off }
            menu.addItem(item)
        }

        if let session {
            info("Recording \(session.meta.source) · \(formatClock(Date().timeIntervalSince(session.start)))")
            action("Stop and Write Notes", #selector(stopRecording))
            action("Stop and Discard", #selector(discardRecording))
        } else {
            info(cfg.autoDetect ? "Watching for meetings" : "Auto-detect is off")
            action("Start Recording Now", #selector(startManual))
        }
        action("Record Meetings Automatically", #selector(toggleAuto), on: cfg.autoDetect)
        menu.addItem(.separator())

        if !hasKey { info("⚠ Deepgram API key not set") }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied { info("⚠ Microphone access denied") }
        if let id = pipeline.currentID { info("Writing notes for \(id)…") }
        let pending = Pipeline.pending().filter { $0.1.id != pipeline.currentID }
        if !pending.isEmpty {
            info("\(pending.count) recording\(pending.count == 1 ? "" : "s") waiting")
            if let err = pending.compactMap({ $0.1.lastError }).last { info("   " + String(err.prefix(70))) }
            action("Retry Now", #selector(retryPending))
        }

        let done = Pipeline.recordingDirs().compactMap { Meta.read($0) }
            .filter { $0.status == "done" && $0.notePath != nil }.suffix(8).reversed()
        if !done.isEmpty {
            menu.addItem(.separator())
            let df = DateFormatter()
            df.dateFormat = "EEE d MMM HH:mm"
            for m in done {
                let label = "\(df.string(from: m.start))  \(m.title ?? "Meeting")"
                if cfg.categories.isEmpty {
                    action(label, #selector(openNote(_:)), object: m.notePath)
                    continue
                }
                // Sorted mode: each meeting opens a submenu to open it or move it to another company.
                let item = NSMenuItem(title: "[\(m.company ?? "?")]  \(label)", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                func subItem(_ title: String, _ sel: Selector, _ object: Any?, on: Bool = false) {
                    let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
                    i.target = self
                    i.representedObject = object
                    i.state = on ? .on : .off
                    sub.addItem(i)
                }
                subItem("Open Note", #selector(openNote(_:)), m.notePath)
                if let t = m.transcriptPath { subItem("Open Transcript", #selector(openNote(_:)), t) }
                sub.addItem(.separator())
                for name in cfg.categories.map({ $0.name }) + [cfg.unsortedName] {
                    subItem("Move to \(name)", #selector(moveNote(_:)), [m.id, name], on: m.company == name)
                }
                item.submenu = sub
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        action("Open Notes Folder", #selector(openNotesFolder))
        action("Set Deepgram API Key…", #selector(setKey))
        action("Edit Settings…", #selector(openConfig))
        action("Show Log", #selector(openLog))
        menu.addItem(.separator())
        action("Quit Muesli", #selector(quit), key: "q")
    }

    @objc private func startManual() {
        let user = MicMonitor.meetingUsers(cfg).first
        startSession(source: user?.displayName ?? "In person", bundle: user?.bundleID ?? "", manual: true)
    }

    @objc private func stopRecording() {
        suppressUntilFree = !users.isEmpty
        finishSession(discard: false, process: true)
    }

    @objc private func discardRecording() {
        suppressUntilFree = !users.isEmpty
        finishSession(discard: true, process: false)
    }

    @objc private func toggleAuto() {
        cfg.autoDetect.toggle()
        cfg.save()
        refreshIcon()
    }

    @objc private func retryPending() { pipeline.kick(cfg) }

    @objc private func openNote(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    }

    @objc private func moveNote(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        Pipeline.relocate(Paths.recordings.appendingPathComponent(pair[0]), to: pair[1], cfg: cfg)
    }

    @objc private func openNotesFolder() { NSWorkspace.shared.open(Paths.expand(cfg.notesDir)) }
    @objc private func openConfig() { NSWorkspace.shared.open(Paths.configFile) }
    @objc private func openLog() { NSWorkspace.shared.open(Paths.logFile) }

    @objc private func setKey() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Deepgram API key"
        alert.informativeText = "Stored in your login keychain under the service name “Muesli”."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        hasKey = Keychain.set("deepgram", value)
        log("key: Deepgram key \(hasKey ? "saved" : "could NOT be saved")")
        guard hasKey else { return }
        // Clear the now-stale "no key" message so the menu does not keep showing it.
        for (dir, var meta) in Pipeline.pending() where meta.lastError?.contains("Deepgram API key") == true {
            meta.lastError = nil
            meta.write(dir)
        }
        pipeline.kick(cfg)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Notifications

    private func noteReady(title: String, path: String) {
        let content = UNMutableNotificationContent()
        content.title = "Meeting notes ready"
        content.body = title
        content.userInfo = ["path": path]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        refreshIcon()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
        completionHandler()
    }
}
