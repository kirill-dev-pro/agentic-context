import AVFoundation
import AppKit
import ServiceManagement
import UserNotifications

/// The app: an icon in the menu bar. It starts a recording when an app takes the
/// microphone and stops it when the microphone is free again, then has the call
/// transcribed, titled, summarized and filed into a project (or asks which one).
/// Everything here runs on the main thread.
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// `--self-test <seconds>`: record that long, transcribe, quit.
    var selfTestSeconds: Double?

    private var settings = Settings.load()
    private let detector = CallDetector()
    private let transcriber = Transcriber()
    private let summarizer = Summarizer()
    private let notifier = Notifier()
    private var statusItem: NSStatusItem!

    private var recording: Recording?
    private var startTimer: Timer?
    private var stopTimer: Timer?
    private var watchTimer: Timer?
    /// The user stopped a recording while the app still had the microphone: no new one
    /// until the microphone has been free.
    private var waitForQuiet = false

    /// Calls to transcribe and to summarize, one at a time.
    private var queue: [URL] = []
    private var working: URL?
    /// What is being done to `working`: "Transcribing" or "Summarizing".
    private var phase = "Transcribing"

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

    /// The notifications' delegate is set before the launch ends: a click on one while the
    /// app was not running launches it and is handed over right away.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.editMenu()
        notifier.onAnswer = { [weak self] key, answer in self?.answer(key, answer) }
        notifier.start()
    }

    /// A menu bar app shows no menu bar, but ⌘C, ⌘V and the rest come from it: without an Edit
    /// menu the text fields in its dialogs (the key, a project's name) take no copy and paste.
    /// It is never seen; it only answers the keys while a dialog is open.
    private static func editMenu() -> NSMenu {
        let main = NSMenu()
        main.addItem(NSMenuItem()) // the app's own menu comes first
        let edit = NSMenu(title: "Edit")
        let items: [(String, Selector, String, NSEvent.ModifierFlags)] = [
            ("Undo", Selector(("undo:")), "z", .command),
            ("Redo", Selector(("redo:")), "z", [.command, .shift]),
            ("Cut", #selector(NSText.cut(_:)), "x", .command),
            ("Copy", #selector(NSText.copy(_:)), "c", .command),
            ("Paste", #selector(NSText.paste(_:)), "v", .command),
            ("Select All", #selector(NSText.selectAll(_:)), "a", .command),
        ]
        for (title, action, key, modifiers) in items {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            edit.addItem(item)
        }
        let editItem = NSMenuItem()
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            log("app: already running, quitting this copy")
            Log.flush()
            exit(0)
        }
        try? FileManager.default.createDirectory(at: Paths.calls, withIntermediateDirectories: true)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        log("app: Agentic Context \(version), data in \(Paths.home.path)")
        BrowserBridge.register()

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

    /// Calls that were being recorded, transcribed or summarized when the app last quit.
    /// Calls from before summaries existed (no `filing` in meta.json) are left as they are.
    private func recoverCalls() {
        let calls = CallStore.list()
        for call in calls {
            if call.meta.status != .transcribed {
                let hasAudio = [CallStore.audio, CallStore.micTrack, CallStore.systemTrack].contains { CallStore.has($0, in: call.directory) }
                if hasAudio { enqueue(call.directory) }
            } else if settings.summarize, call.meta.filing == .pending || call.meta.filing == .failed {
                enqueue(call.directory)
            }
        }
        notifier.restore(calls.map(\.meta))
    }

    private func enqueue(_ directory: URL) {
        if working != directory, !queue.contains(directory) { queue.append(directory) }
        pump()
    }

    /// One call at a time, at low priority: the transcript, then what the language model
    /// makes of it. Whisper is freed before the language model runs, and when the queue is
    /// empty.
    private func pump() {
        guard working == nil else { return }
        guard !queue.isEmpty else {
            Task.detached { [transcriber] in await transcriber.unload() }
            refreshIcon()
            return
        }
        let directory = queue.removeFirst()
        working = directory
        phase = "Transcribing"
        refreshIcon()
        let settings = self.settings
        Task.detached(priority: .utility) { [transcriber, summarizer] in
            if CallStore.read(directory)?.status != .transcribed {
                await transcriber.process(directory, settings: settings)
            }
            var result: (directory: URL, meta: CallMeta)?
            if settings.summarize, let meta = CallStore.read(directory), meta.status == .transcribed,
               meta.filing == .pending || meta.filing == .failed {
                DispatchQueue.main.async { self.phase = "Summarizing" }
                await transcriber.unload()
                result = await summarizer.process(directory, settings: settings)
            }
            DispatchQueue.main.async {
                self.working = nil
                if let result { self.announce(result.meta) }
                self.pump()
            }
        }
    }

    /// Tells the user what became of a call the model has read.
    private func announce(_ meta: CallMeta) {
        guard selfTestSeconds == nil else { return }
        switch meta.filing {
        case .asking: notifier.ask(meta)
        case .auto: notifier.filed(meta)
        default: break
        }
    }

    // MARK: Projects

    /// An answer from a notification, the menu or the window.
    private func answer(_ key: Int, _ answer: Notifier.Answer) {
        switch answer {
        case .project(let name): file(key, into: name)
        case .skip: file(key, into: nil)
        case .choose: choose(key)
        case .open:
            if let call = CallStore.find(key: key) {
                NSWorkspace.shared.open(call.directory.appendingPathComponent(CallStore.transcriptText))
            }
        }
    }

    private func file(_ key: Int, into project: String?) {
        do {
            try Projects.file(key: key, into: project, by: project == nil ? .skipped : .chosen)
            notifier.withdraw(key: key)
        } catch {
            log("projects: could not file the call (\(error))")
            let alert = NSAlert()
            alert.messageText = "The call could not be filed"
            alert.informativeText = "\(error)"
            NSApp.activate()
            alert.runModal()
        }
    }

    /// A window with every project: pick one, name a new one, or leave the call out.
    private func choose(_ key: Int) {
        guard let call = CallStore.find(key: key) else { return }
        let meta = call.meta
        let projects = Projects.list().map(\.name)
        let suggested = (meta.suggestions ?? []).filter(projects.contains)
        let others = projects.filter { !suggested.contains($0) && $0 != meta.project }

        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 30, width: 320, height: 26), pullsDown: false)
        for name in suggested where name != meta.project { popup.addItem(withTitle: name) }
        if !others.isEmpty {
            if popup.numberOfItems > 0 { popup.menu?.addItem(.separator()) }
            for name in others { popup.addItem(withTitle: name) }
        }
        if popup.numberOfItems > 0 { popup.menu?.addItem(.separator()) }
        popup.addItem(withTitle: Chooser.newProject)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 22))
        field.placeholderString = "New project's name"
        field.stringValue = meta.newProject ?? ""
        let chooser = Chooser(popup: popup, field: field)
        // the first project the model thought of; else a new one, under the name it proposed
        if suggested.filter({ $0 != meta.project }).isEmpty, meta.newProject != nil || others.isEmpty {
            popup.selectItem(withTitle: Chooser.newProject)
        }
        chooser.changed()
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 56))
        accessory.addSubview(popup)
        accessory.addSubview(field)

        let alert = NSAlert()
        alert.messageText = meta.project.map { "Move “\(meta.title ?? meta.id)” from \($0) to:" }
            ?? "Which project is “\(meta.title ?? meta.id)” for?"
        alert.informativeText = meta.summary ?? ""
        alert.accessoryView = accessory
        alert.addButton(withTitle: meta.project == nil ? "File" : "Move")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: meta.project == nil ? "Don’t File" : "Take Out")
        NSApp.activate()
        alert.window.initialFirstResponder = popup.titleOfSelectedItem == Chooser.newProject ? field : popup
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let name = chooser.choice { file(key, into: name) }
        case .alertThirdButtonReturn:
            file(key, into: nil)
        default:
            break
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
            let name = working != nil ? "waveform.badge.magnifyingglass" : "waveform"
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
        let waiting = queue.count + (working == nil ? 0 : 1)
        if let downloading = ModelProgress.shared.status {
            return waiting == 0 ? downloading : "\(downloading) \(waiting == 1 ? "A call waits" : "\(waiting) calls wait") for it"
        }
        if waiting > 0 { return waiting == 1 ? "\(phase) a call…" : "\(phase) a call, \(waiting - 1) more waiting…" }
        if !Transcriber.hasModel(settings) { return "No speech model: calls are recorded, not transcribed" }
        return settings.autoRecord ? "Waiting for a call" : "Automatic recording is off"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: statusText(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        statusLine = status

        if settings.summarize, OpenRouter.apiKey == nil {
            let missing = NSMenuItem(title: "Calls are not summarized: no OpenRouter key", action: nil, keyEquivalent: "")
            missing.isEnabled = false
            menu.addItem(missing)
            menu.addItem(item("Set OpenRouter API Key…", #selector(askForKey)))
        }

        if settings.summarize, notifier.allowed == false {
            let off = NSMenuItem(title: "Notifications are off: questions wait here", action: nil, keyEquivalent: "")
            off.isEnabled = false
            menu.addItem(off)
            menu.addItem(item("Turn On Notifications…", #selector(openNotificationSettings)))
        }

        if let recording {
            menu.addItem(item("Stop Recording", #selector(stopFromMenu)))
            if recording.trigger == "auto", let app = recording.app {
                menu.addItem(item("Discard and Never Record \(app.name)", #selector(ignoreCurrentApp)))
            }
        } else {
            menu.addItem(item("Start Recording", #selector(startFromMenu)))
        }

        let all = CallStore.list()
        let asking = all.filter { $0.meta.filing == .asking }
        if !asking.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Needs a Project"))
            let projects = Projects.list().map(\.name)
            for call in asking.prefix(8) { menu.addItem(questionItem(call.meta, projects: projects)) }
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Recent Calls"))
        let calls = all.prefix(8)
        if calls.isEmpty {
            let none = NSMenuItem(title: "No calls yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for call in calls {
            let entry = item(Self.title(call.meta), #selector(openCall(_:)))
            entry.subtitle = Self.subtitle(call.meta)
            entry.representedObject = call.directory
            entry.toolTip = call.meta.summary
            entry.view = CallRow(title: entry.title, subtitle: entry.subtitle, toolTip: call.meta.summary) {
                NSWorkspace.shared.open(call.directory)
            }
            menu.addItem(entry)
        }
        menu.addItem(item("Open Calls Folder", #selector(openFolder)))
        menu.addItem(item("Open Projects Folder", #selector(openProjects)))

        menu.addItem(.separator())
        let auto = item("Record Calls Automatically", #selector(toggleAuto))
        auto.state = settings.autoRecord ? .on : .off
        menu.addItem(auto)
        let ignored = NSMenuItem(title: "Ignored Apps", action: nil, keyEquivalent: "")
        ignored.submenu = ignoredMenu()
        menu.addItem(ignored)
        let models = NSMenuItem(title: "Transcription Model", action: nil, keyEquivalent: "")
        models.submenu = modelsMenu()
        menu.addItem(models)
        if settings.summarize, OpenRouter.apiKey != nil {
            menu.addItem(item("OpenRouter API Key…", #selector(askForKey)))
        }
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
        notifier.refresh()
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    /// The model's title when there is one: "S-Pankki core services mockups"; else
    /// "Today 15:04 · Telegram · 32 min".
    private static func title(_ meta: CallMeta) -> String {
        if let title = meta.title { return title.count > 60 ? String(title.prefix(59)) + "…" : title }
        return when(meta)
    }

    /// Under the title: "Today 15:04 · Telegram · 32 min · Project", and what is still to be
    /// done to the call.
    private static func subtitle(_ meta: CallMeta) -> String? {
        var parts = meta.title == nil ? [] : [when(meta)]
        if let project = meta.project { parts.append(project) }
        switch meta.status {
        case .recording: parts.append("recording")
        case .recorded, .transcribing: parts.append("transcribing…")
        case .failed: parts.append("not transcribed")
        case .transcribed:
            switch meta.filing {
            case .pending: parts.append("summarizing…")
            case .asking: parts.append("needs a project")
            case .failed: parts.append("not summarized")
            default: break
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "Today 15:04 · Telegram · 32 min".
    private static func when(_ meta: CallMeta) -> String {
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
        return parts.joined(separator: " · ")
    }

    /// A call waiting for a project: its submenu holds the answers.
    private func questionItem(_ meta: CallMeta, projects: [String]) -> NSMenuItem {
        let entry = NSMenuItem(title: Self.title(meta), action: nil, keyEquivalent: "")
        entry.subtitle = meta.title == nil ? nil : Self.when(meta)
        entry.toolTip = meta.summary
        let submenu = NSMenu()
        func answer(_ title: String, _ answer: String) {
            let choice = item(title, #selector(answerFromMenu(_:)))
            choice.representedObject = ["key": meta.key, "answer": answer] as [String: Any]
            submenu.addItem(choice)
        }
        let suggested = (meta.suggestions ?? []).filter(projects.contains)
        for name in suggested { answer(name, "project:" + name) }
        if let name = meta.newProject { answer("New Project “\(name)”", "project:" + name) }
        let others = projects.filter { !suggested.contains($0) }
        if !others.isEmpty {
            if submenu.numberOfItems > 0 { submenu.addItem(.separator()) }
            for name in others { answer(name, "project:" + name) }
        }
        if submenu.numberOfItems > 0 { submenu.addItem(.separator()) }
        answer("New Project…", "choose")
        answer("Don’t File", "skip")
        submenu.addItem(.separator())
        answer("Open Transcript", "open")
        entry.submenu = submenu
        return entry
    }

    /// The speech models: the one in use is checked; one not on disk says how big its
    /// download is, and choosing it starts the download.
    private func modelsMenu() -> NSMenu {
        let menu = NSMenu()
        let custom = settings.modelFolder.map { ($0 as NSString).lastPathComponent }
        if let custom {
            let entry = NSMenuItem(title: custom, action: nil, keyEquivalent: "")
            entry.subtitle = "modelFolder in settings.json"
            entry.state = .on
            entry.isEnabled = false
            menu.addItem(entry)
            menu.addItem(.separator())
        }
        let current = SpeechModel.chosen(settings)
        for model in SpeechModel.all {
            let entry = item(model.title, #selector(chooseModel(_:)))
            let where_ = model.isOnDisk ? nil : ModelProgress.shared.isDownloading(model) ? "downloading…" : "download"
            entry.subtitle = [model.note, where_].compactMap { $0 }.joined(separator: " · ")
            entry.state = custom == nil && model == current ? .on : .off
            entry.representedObject = model.id
            menu.addItem(entry)
        }
        return menu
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

    /// The next call is transcribed with this model; one not on disk is downloaded now.
    @objc private func chooseModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let model = SpeechModel.named(id) else { return }
        settings.transcriptionModel = model.id
        settings.modelFolder = nil
        settings.save()
        log("settings: calls are transcribed with \(model.title) from now on")
        guard !model.isOnDisk else { return }
        Task.detached {
            do {
                try await ModelDownloads.shared.ensure(model)
            } catch {
                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = "\(model.title) could not be downloaded"
                    alert.informativeText = "\(error.localizedDescription)\n\nIt is tried again when the next call is transcribed."
                    NSApp.activate()
                    alert.runModal()
                }
            }
        }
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

    /// The transcript when there is one, else the call's folder. With Option, or from the
    /// row's folder button: the folder.
    @objc private func openCall(_ sender: NSMenuItem) {
        guard let directory = sender.representedObject as? URL else { return }
        let transcript = directory.appendingPathComponent(CallStore.transcriptText)
        if FileManager.default.fileExists(atPath: transcript.path), !NSEvent.modifierFlags.contains(.option) {
            NSWorkspace.shared.open(transcript)
        } else {
            NSWorkspace.shared.open(directory)
        }
    }

    @objc private func openFolder() {
        NSWorkspace.shared.open(Paths.calls)
    }

    @objc private func openProjects() {
        try? FileManager.default.createDirectory(at: Paths.projects, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Paths.projects)
    }

    /// A window for the OpenRouter API key; it goes into the Keychain. The calls that could
    /// not be summarized without it are summarized now.
    @objc private func askForKey() {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 22))
        field.placeholderString = "sk-or-…"
        let alert = NSAlert()
        alert.messageText = "OpenRouter API Key"
        alert.informativeText = "Titles, summaries and projects come from \(settings.model) through OpenRouter: the transcript's text is sent there (never the audio), only to providers that do not keep or train on it. The key is kept in your Keychain. Keys: openrouter.ai/settings/keys"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if OpenRouter.apiKey != nil { alert.addButton(withTitle: "Remove Key") }
        NSApp.activate()
        alert.window.initialFirstResponder = field
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return }
            do {
                try Keychain.write(key, account: OpenRouter.keychainAccount)
                log("settings: the OpenRouter key is saved in the Keychain")
                for call in CallStore.list() where call.meta.status == .transcribed && call.meta.filing == .failed {
                    enqueue(call.directory)
                }
            } catch {
                log("settings: could not save the OpenRouter key (\(error))")
            }
        case .alertThirdButtonReturn:
            Keychain.delete(account: OpenRouter.keychainAccount)
            log("settings: the OpenRouter key is removed")
        default:
            break
        }
    }

    @objc private func openNotificationSettings() {
        NSWorkspace.shared.open(Notifier.settingsURL)
    }

    @objc private func answerFromMenu(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any], let key = info["key"] as? Int,
              let choice = info["answer"] as? String else { return }
        switch choice {
        case "skip": answer(key, .skip)
        case "choose": answer(key, .choose)
        case "open": answer(key, .open)
        default: answer(key, .project(String(choice.dropFirst("project:".count))))
        }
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
        if working == nil, queue.isEmpty {
            log("self-test: done")
            Log.flush()
            NSApp.terminate(nil)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.quitWhenIdle() }
        }
    }
}

/// The project window's popup and the field for a new project's name, shown when the popup
/// is on New Project….
private final class Chooser: NSObject {
    static let newProject = "New Project…"
    let popup: NSPopUpButton
    let field: NSTextField

    init(popup: NSPopUpButton, field: NSTextField) {
        self.popup = popup
        self.field = field
        super.init()
        popup.target = self
        popup.action = #selector(changed)
    }

    private var isNew: Bool { popup.titleOfSelectedItem == Self.newProject }

    @objc func changed() {
        field.isHidden = !isNew
    }

    /// The project chosen or named; nil for a new one without a name.
    var choice: String? {
        guard isNew else { return popup.titleOfSelectedItem }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}
