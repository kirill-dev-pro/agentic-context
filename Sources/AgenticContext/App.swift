import AVFoundation
import AppKit
import ServiceManagement

/// The app: an icon in the menu bar. It starts a recording when an app takes the
/// microphone and stops it when the microphone is free again, then has the call
/// transcribed. Everything here runs on the main thread.
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// `--self-test <seconds>`: record that long, transcribe, quit.
    var selfTestSeconds: Double?

    private var settings = Settings.load()
    private let detector = CallDetector()
    private let transcriber = Transcriber()
    private var statusItem: NSStatusItem!

    private var recording: Recording?
    private var startTimer: Timer?
    private var stopTimer: Timer?
    private var watchTimer: Timer?
    /// The user stopped a recording while the app still had the microphone: no new one
    /// until the microphone has been free.
    private var waitForQuiet = false

    private var queue: [URL] = []
    private var transcribing: URL?

    /// Apps seen with the microphone since launch, for the Ignored Apps menu.
    private var seenApps: [AppIdentity] = []
    private weak var statusLine: NSMenuItem?
    private var menuTimer: Timer?

    /// A timer that also fires while the menu is open (a plain scheduled one would wait).
    private func timer(_ interval: TimeInterval, repeats: Bool = false, _ block: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in block() }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            log("app: already running, quitting this copy")
            Log.flush()
            exit(0)
        }
        try? FileManager.default.createDirectory(at: Paths.calls, withIntermediateDirectories: true)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        log("app: Agentic Context \(version), data in \(Paths.home.path)")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refreshIcon()

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)

        recoverCalls()
        if let seconds = selfTestSeconds {
            runSelfTest(seconds)
            return
        }
        detector.onChange = { [weak self] in self?.evaluate() }
        detector.start()
        if settings.permissionsPrimed {
            log("permissions: microphone \(Self.microphoneStatus())")
            evaluate()
        } else {
            askPermissions()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopRecording(reason: "the app quits")
        Log.flush()
    }

    @objc private func willSleep() {
        stopRecording(reason: "the Mac sleeps")
    }

    @objc private func didWake() {
        evaluate()
    }

    private static func microphoneStatus() -> String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "allowed"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not asked yet"
        @unknown default: return "unknown"
        }
    }

    /// The first launch: macOS asks for the microphone, then, when a tap starts, for System
    /// Audio Recording. Asking now keeps the questions out of the first real call.
    private func askPermissions() {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            log("permissions: microphone \(granted ? "allowed" : "denied")")
            DispatchQueue.main.async {
                let tap = SystemTap()
                do {
                    try tap.start(queue: DispatchQueue(label: "dev.kcrz.agentic-context.permissions"), withOutputDevice: false) { _, _, _ in }
                } catch {
                    log("permissions: system audio (\(error))")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    tap.stop()
                    self.settings.permissionsPrimed = true
                    self.settings.save()
                    self.evaluate()
                }
            }
        }
    }

    // MARK: Calls

    /// Apple's own apps that carry calls. Its other apps and services (Siri, Control
    /// Centre, dictation) take the microphone for other reasons and are never recorded.
    private static let appleCallApps: Set = [
        "com.apple.FaceTime", "com.apple.mobilephone", "com.apple.Safari", "com.apple.SafariTechnologyPreview",
    ]

    private func isIgnored(_ user: MicUser) -> Bool {
        let id = user.app.bundleID
        if id.hasPrefix("com.apple."), !Self.appleCallApps.contains(id) { return true }
        return settings.ignoredApps.contains(id) || settings.ignoredApps.contains(user.processBundleID)
    }

    /// Looks at who has the microphone and starts, keeps or ends the recording. Called
    /// when Core Audio reports a change, and every few seconds while recording.
    private func evaluate() {
        guard selfTestSeconds == nil else { return }
        let everyone = detector.micUsers()
        let users = everyone.filter { !isIgnored($0) }
        for user in users where !seenApps.contains(user.app) { seenApps.append(user.app) }

        if let recording {
            guard recording.trigger == "auto" else { return }
            if let user = users.first(where: { $0.app == recording.app }) ?? users.first {
                stopTimer?.invalidate()
                stopTimer = nil
                if let device = user.inputDevices.first { recording.setMicrophone(device) }
            } else if stopTimer == nil {
                // a short break (a device switch, a reconnect) is the same call
                stopTimer = timer(6) { [weak self] in
                    guard let self else { return }
                    self.stopTimer = nil
                    if self.detector.micUsers().allSatisfy(self.isIgnored) { self.stopRecording(reason: "the microphone is free") }
                }
            }
            return
        }

        if users.isEmpty {
            waitForQuiet = false
            startTimer?.invalidate()
            startTimer = nil
            return
        }
        guard settings.autoRecord, !waitForQuiet, startTimer == nil else { return }
        // an app that only touches the microphone for a moment is not a call
        startTimer = timer(1) { [weak self] in
            guard let self else { return }
            self.startTimer = nil
            guard self.recording == nil, self.settings.autoRecord,
                  let user = self.detector.micUsers().first(where: { !self.isIgnored($0) }) else { return }
            if user.inputDevices.count > 1 {
                log("recording: \(user.app.name) reads \(user.inputDevices.map(deviceName).joined(separator: ", ")); recording the first")
            }
            self.startRecording(app: user.app, trigger: "auto", microphone: user.inputDevices.first)
        }
    }

    /// A recording the app started itself is closed after this long; if the call goes on,
    /// the next one starts a second later.
    private static let longestRecording = 4 * 3600.0

    private func startRecording(app: AppIdentity?, trigger: String, microphone: AudioDeviceID?) {
        guard recording == nil else { return }
        do {
            let recording = try Recording(app: app, trigger: trigger)
            log("recording: started \(recording.directory.lastPathComponent) (\(trigger)\(app.map { ", \($0.bundleID)" } ?? ""))")
            recording.start(microphone: microphone)
            self.recording = recording
            watchTimer = timer(3, repeats: true) { [weak self] in
                guard let self, let recording = self.recording else { return }
                if recording.trigger == "auto", recording.elapsed > Self.longestRecording {
                    // an app that never lets go of the microphone must not fill the disk in one file
                    self.stopRecording(reason: "four hours, the next part starts")
                } else {
                    recording.checkDevices()
                }
                self.evaluate()
            }
        } catch {
            log("recording: could not start (\(error))")
        }
        refreshIcon()
    }

    private func stopRecording(reason: String, discard: Bool = false) {
        guard let recording else { return }
        self.recording = nil
        for timer in [stopTimer, watchTimer] { timer?.invalidate() }
        stopTimer = nil
        watchTimer = nil

        let meta = recording.stop()
        let length = meta.duration ?? 0
        let tooShort = recording.trigger == "auto" && length < settings.minimumCallSeconds
        if discard || tooShort {
            try? FileManager.default.removeItem(at: recording.directory)
            log("recording: \(meta.id) thrown away after \(clock(length)) (\(discard ? "asked to" : "too short for a call"))")
        } else {
            log("recording: \(meta.id) stopped after \(clock(length)) (\(reason)); peaks: microphone \(meta.microphonePeak ?? 0), system \(meta.systemPeak ?? 0)")
            if (meta.systemPeak ?? 0) == 0, length > 30 {
                log("recording: the system audio was silent for the whole call: check Privacy & Security > Screen & System Audio Recording")
            }
            enqueue(recording.directory)
        }
        refreshIcon()
    }

    // MARK: Transcription

    /// Calls that were being recorded or waiting when the app last quit.
    private func recoverCalls() {
        for call in CallStore.list() where call.meta.status != .transcribed {
            let hasAudio = [CallStore.audio, CallStore.micTrack, CallStore.systemTrack].contains { CallStore.has($0, in: call.directory) }
            if hasAudio { enqueue(call.directory) }
        }
    }

    private func enqueue(_ directory: URL) {
        if transcribing != directory, !queue.contains(directory) { queue.append(directory) }
        pump()
    }

    /// One call at a time, at low priority; the model is freed when the queue is empty.
    private func pump() {
        guard transcribing == nil else { return }
        guard !queue.isEmpty else {
            Task.detached { [transcriber] in await transcriber.unload() }
            refreshIcon()
            return
        }
        let directory = queue.removeFirst()
        transcribing = directory
        refreshIcon()
        let settings = self.settings
        Task.detached(priority: .utility) { [transcriber] in
            await transcriber.process(directory, settings: settings)
            DispatchQueue.main.async {
                self.transcribing = nil
                self.pump()
            }
        }
    }

    // MARK: The menu

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        if recording != nil {
            let red = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            let image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording a call")?
                .withSymbolConfiguration(red)
            image?.isTemplate = false
            button.image = image
        } else {
            let name = transcribing != nil ? "waveform.badge.magnifyingglass" : "waveform"
            let image = NSImage(systemSymbolName: name, accessibilityDescription: "Agentic Context")
                ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Agentic Context")
            image?.isTemplate = true
            button.image = image
        }
    }

    private func statusText() -> String {
        if let recording {
            return "Recording \(recording.app?.name ?? "by hand"): \(clock(recording.elapsed))"
        }
        let waiting = queue.count + (transcribing == nil ? 0 : 1)
        if waiting > 0 { return waiting == 1 ? "Transcribing a call…" : "Transcribing \(waiting) calls…" }
        if Transcriber.findModel(settings) == nil { return "No Whisper model found: calls are recorded, not transcribed" }
        return settings.autoRecord ? "Waiting for a call" : "Automatic recording is off"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: statusText(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        statusLine = status

        if let recording {
            menu.addItem(item("Stop Recording", #selector(stopFromMenu)))
            if recording.trigger == "auto", let app = recording.app {
                menu.addItem(item("Discard and Never Record \(app.name)", #selector(ignoreCurrentApp)))
            }
        } else {
            menu.addItem(item("Start Recording", #selector(startFromMenu)))
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Recent Calls"))
        let calls = CallStore.list(limit: 8)
        if calls.isEmpty {
            let none = NSMenuItem(title: "No calls yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for call in calls {
            let entry = item(Self.title(call.meta), #selector(openCall(_:)))
            entry.representedObject = call.directory
            menu.addItem(entry)
        }
        menu.addItem(item("Open Calls Folder", #selector(openFolder)))

        menu.addItem(.separator())
        let auto = item("Record Calls Automatically", #selector(toggleAuto))
        auto.state = settings.autoRecord ? .on : .off
        menu.addItem(auto)
        let ignored = NSMenuItem(title: "Ignored Apps", action: nil, keyEquivalent: "")
        ignored.submenu = ignoredMenu()
        menu.addItem(ignored)
        let login = item("Launch at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(item("Quit Agentic Context", #selector(quit), key: "q"))
    }

    func menuWillOpen(_ menu: NSMenu) {
        // keeps the recording's clock moving while the menu is open
        menuTimer = timer(1, repeats: true) { [weak self] in
            guard let self else { return }
            self.statusLine?.title = self.statusText()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        menuTimer?.invalidate()
        menuTimer = nil
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    /// "Today 15:04 · Telegram · 32 min".
    private static func title(_ meta: CallMeta) -> String {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: meta.started)
        formatter.dateFormat = "d MMM"
        let day = calendar.isDateInToday(meta.started) ? "Today"
            : calendar.isDateInYesterday(meta.started) ? "Yesterday" : formatter.string(from: meta.started)

        var parts = ["\(day) \(time)", meta.app?.name ?? "Recording"]
        if let duration = meta.duration {
            let minutes = Int((duration / 60).rounded())
            parts.append(duration < 60 ? "\(Int(duration)) s" : minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min")
        }
        switch meta.status {
        case .recording: parts.append("recording")
        case .recorded, .transcribing: parts.append("transcribing…")
        case .failed: parts.append("not transcribed")
        case .transcribed: break
        }
        return parts.joined(separator: " · ")
    }

    private func ignoredMenu() -> NSMenu {
        let menu = NSMenu()
        func name(_ bundleID: String) -> String? {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
            let shown = FileManager.default.displayName(atPath: url.path)
            return shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown
        }
        let ignored = settings.ignoredApps.compactMap { id in name(id).map { (id: id, name: $0) } }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        for app in ignored {
            let entry = item(app.name, #selector(toggleIgnored(_:)))
            entry.state = .on
            entry.representedObject = app.id
            menu.addItem(entry)
        }
        let seen = seenApps.filter { !settings.ignoredApps.contains($0.bundleID) }
        if !seen.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Used the Microphone"))
            for app in seen {
                let entry = item(app.name, #selector(toggleIgnored(_:)))
                entry.representedObject = app.bundleID
                menu.addItem(entry)
            }
        }
        if menu.items.isEmpty {
            let none = NSMenuItem(title: "None", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        return menu
    }

    // MARK: Actions

    @objc private func startFromMenu() {
        startRecording(app: nil, trigger: "manual", microphone: nil)
    }

    @objc private func stopFromMenu() {
        waitForQuiet = true
        stopRecording(reason: "stopped by hand")
        evaluate()
    }

    @objc private func ignoreCurrentApp() {
        guard let app = recording?.app else { return }
        settings.ignoredApps.append(app.bundleID)
        settings.save()
        log("settings: \(app.bundleID) is ignored from now on")
        stopRecording(reason: "ignored", discard: true)
    }

    @objc private func toggleIgnored(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if let index = settings.ignoredApps.firstIndex(of: id) {
            settings.ignoredApps.remove(at: index)
        } else {
            settings.ignoredApps.append(id)
        }
        settings.save()
        evaluate()
    }

    @objc private func toggleAuto() {
        settings.autoRecord.toggle()
        settings.save()
        evaluate()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            log("app: launch at login could not be changed (\(error))")
        }
    }

    /// The transcript when there is one, else the call's folder. With Option: the folder.
    @objc private func openCall(_ sender: NSMenuItem) {
        guard let directory = sender.representedObject as? URL else { return }
        let transcript = directory.appendingPathComponent(CallStore.transcriptText)
        if FileManager.default.fileExists(atPath: transcript.path), !NSEvent.modifierFlags.contains(.option) {
            NSWorkspace.shared.open(transcript)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([directory])
        }
    }

    @objc private func openFolder() {
        NSWorkspace.shared.open(Paths.calls)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Self-test

    /// Records for `seconds` whatever plays and whatever the microphone hears, transcribes
    /// it and quits. The result is the call's folder and app.log.
    private func runSelfTest(_ seconds: Double) {
        log("self-test: \(seconds) s; microphone \(Self.microphoneStatus())")
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            log("self-test: microphone \(granted ? "allowed" : "denied")")
            DispatchQueue.main.async {
                self.startRecording(app: nil, trigger: "manual", microphone: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                    self.stopRecording(reason: "the self-test ends")
                    self.quitWhenIdle()
                }
            }
        }
    }

    private func quitWhenIdle() {
        if transcribing == nil, queue.isEmpty {
            log("self-test: done")
            Log.flush()
            NSApp.terminate(nil)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.quitWhenIdle() }
        }
    }
}
