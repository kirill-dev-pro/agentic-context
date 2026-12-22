import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI

/// What the settings window needs from the app: the settings, and what follows a change.
@MainActor
protocol SettingsHost: AnyObject {
    var currentSettings: Settings { get }
    func apply(_ settings: Settings)
    var notificationsAllowed: Bool? { get }
    /// This version, and what the updater knows of a newer one.
    var updateLine: Check { get }
    /// Summarizes again the calls that could not be summarized; how many there were.
    func summarizeFailed() -> Int
    /// macOS's questions; after an answer the window they were asked from comes forward again.
    func askMicrophone()
    func askSystemAudio()
    func askNotifications()
    /// The first start's steps, one at a time (SetupWindow), and what follows when it closes.
    func openSetup()
    func setupEnded()
}

/// One line of the checklist: is this part ready for a call?
struct Check: Identifiable {
    enum State { case ready, waiting, problem }
    let id: String
    let title: String
    var detail: String
    let state: State
    var action: (title: String, run: () -> Void)?
}

@MainActor
final class SettingsModel: ObservableObject {
    @Published var settings: Settings
    @Published var checks: [Check] = []
    @Published var localModels: [String] = []
    @Published var localServerName = ""
    @Published var failedSummaries = 0
    @Published var update: Check?
    /// Why the last model asked for here could not be downloaded.
    @Published var downloadError: String?
    @Published var hasOpenRouterKey = OpenRouter.apiKey != nil
    @Published var hasLocalKey = Keychain.read(account: LocalServer.keychainAccount) != nil

    private weak var host: SettingsHost?
    private var refreshing = false

    init(host: SettingsHost) {
        self.host = host
        settings = host.currentSettings
    }

    /// A change from the window: saved, and the app acts on it.
    func update(_ change: (inout Settings) -> Void) {
        // from the app's own, not this window's copy: that one is as old as the last refresh
        let current = host?.currentSettings ?? settings
        var next = current
        change(&next)
        guard next != current else { return }
        settings = next
        host?.apply(next)
        Task { await refresh() }
    }

    /// Calls are transcribed with this model from now on.
    func choose(_ speech: SpeechModel) {
        update {
            $0.transcriptionModel = speech.id
            $0.modelFolder = nil
        }
    }

    /// The same for a model that is not on this Mac yet.
    func download(_ speech: SpeechModel) {
        downloadError = nil
        choose(speech)
        Task {
            do { try await ModelDownloads.shared.ensure(speech) } catch { downloadError = error.localizedDescription }
            await refresh()
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log("app: launch at login could not be changed (\(error))")
        }
        Task { await refresh() }
    }

    func openSetup() { host?.openSetup() }

    /// Calls are recorded whole: both sides, and transcribed (a model being downloaded will
    /// be there when one ends).
    var ready: Bool {
        !checks.contains { $0.state == .problem && ["microphone", "system", "speech"].contains($0.id) }
            && checks.first { $0.id == "microphone" }?.state == .ready
    }

    func refresh() async {
        guard !refreshing, let host else { return }
        refreshing = true
        defer { refreshing = false }
        settings = host.currentSettings
        failedSummaries = CallStore.list().filter { $0.meta.status == .transcribed && $0.meta.filing == .failed }.count
        hasOpenRouterKey = OpenRouter.apiKey != nil
        hasLocalKey = Keychain.read(account: LocalServer.keychainAccount) != nil

        BrowserBridge.register()
        await SystemAudioPermission.refresh()
        var checks = [microphone(), systemAudio(), notifications(host.notificationsAllowed), speechModel()]
        checks.append(await summaries())
        checks += [browser(), automatic(), login()]
        self.checks = checks
        update = host.updateLine

        if settings.summaryProvider == .local, let server = await LocalServer.find(settings.localServer) {
            localServerName = "\(server.name) at \(server.endpoint.host ?? ""):\(server.endpoint.port.map(String.init) ?? "")"
            localModels = (try? await LocalServer.models(server)) ?? []
        } else {
            localServerName = ""
            localModels = []
        }
    }

    // MARK: The checks

    private func microphone() -> Check {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return Check(id: "microphone", title: "Microphone", detail: "Allowed", state: .ready)
        case .notDetermined:
            return Check(id: "microphone", title: "Microphone", detail: "Not asked yet", state: .waiting,
                         action: ("Allow…", { [weak self] in self?.host?.askMicrophone() }))
        default:
            return Check(id: "microphone", title: "Microphone", detail: "Denied: your side of calls is not recorded", state: .problem,
                         action: ("Open Privacy Settings", { Self.open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") }))
        }
    }

    /// macOS does not tell whether the system audio may be recorded; the last call does.
    private func systemAudio() -> Check {
        let title = "System audio (the other side)"
        let open = ("Open Privacy Settings", { _ = NSWorkspace.shared.open(SystemAudioPermission.settingsURL) })
        let last = CallStore.list(limit: 20).first(where: { $0.meta.systemPeak != nil && ($0.meta.duration ?? 0) >= 30 })
        switch SystemAudioPermission.status {
        case .allowed:
            if let last, (last.meta.systemPeak ?? 0) > 0 {
                return Check(id: "system", title: title, detail: "Allowed, and heard in the last call, \(Self.relative(last.meta.started))", state: .ready)
            }
            return Check(id: "system", title: title, detail: "Allowed", state: .ready)
        case .denied:
            return Check(id: "system", title: title, detail: "Not allowed: only your side of calls is recorded. Turn on Agentic Context under System Audio Recording Only",
                         state: .problem, action: open)
        case .notAsked:
            return Check(id: "system", title: title, detail: "Not allowed yet: only your side of calls would be recorded", state: .problem,
                         action: ("Allow…", { [weak self] in self?.host?.askSystemAudio() }))
            // (a tap asks too: the first call would)
        case .unknown:
            break
        }
        // macOS did not say: the last call does
        guard let last else {
            let detail = settings.permissionsPrimed ? "macOS asked at the first start; the first call shows it is heard" : "macOS asks on the first call"
            return Check(id: "system", title: title, detail: detail, state: .waiting,
                         action: settings.permissionsPrimed ? nil : ("Allow…", { [weak self] in self?.host?.askSystemAudio() }))
        }
        if (last.meta.systemPeak ?? 0) > 0 {
            return Check(id: "system", title: title, detail: "Heard in the last call, \(Self.relative(last.meta.started))", state: .ready)
        }
        return Check(id: "system", title: title,
                     detail: "The last call's system audio was silent: allow Agentic Context in Screen & System Audio Recording",
                     state: .problem, action: open)
    }

    private func notifications(_ allowed: Bool?) -> Check {
        switch allowed {
        case true?:
            return Check(id: "notifications", title: "Notifications", detail: "Allowed: questions about projects come as notifications", state: .ready)
        case false?:
            return Check(id: "notifications", title: "Notifications", detail: "Off: questions wait in the menu", state: .problem,
                         action: ("Open Notification Settings", { NSWorkspace.shared.open(Notifier.settingsURL) }))
        case nil:
            return Check(id: "notifications", title: "Notifications", detail: "Not asked yet", state: .waiting,
                         action: ("Allow…", { [weak self] in self?.host?.askNotifications() }))
        }
    }

    private func speechModel() -> Check {
        if let custom = settings.modelFolder, !custom.isEmpty {
            return Transcriber.findModel(settings) == nil
                ? Check(id: "speech", title: "Speech model", detail: "The folder chosen is not a WhisperKit model (any more): \(custom)", state: .problem,
                        action: ("Choose Folder…", { [weak self] in
                            if let folder = HandModel.choose() { self?.update { $0.modelFolder = folder.path } }
                        }))
                : Check(id: "speech", title: "Speech model", detail: "\((custom as NSString).lastPathComponent), chosen by hand", state: .ready)
        }
        let model = SpeechModel.chosen(settings)
        if ModelProgress.shared.isDownloading(model) {
            return Check(id: "speech", title: "Speech model", detail: ModelProgress.shared.status ?? "Downloading…", state: .waiting)
        }
        if model.isOnDisk {
            return Check(id: "speech", title: "Speech model", detail: "\(model.title), on this Mac", state: .ready)
        }
        if settings.transcriptionModel == nil, let found = Transcriber.findModel(settings) {
            return Check(id: "speech", title: "Speech model", detail: "\(found.name), from MacWhisper", state: .ready)
        }
        return Check(id: "speech", title: "Speech model", detail: "\(model.title) is not downloaded", state: .problem,
                     action: ("Download", { Task.detached { try? await ModelDownloads.shared.ensure(model) } }))
    }

    /// Ready, or what to do: with no OpenRouter key, Apple's model when this Mac has it,
    /// else where the key comes from.
    private func summaries() async -> Check {
        let summary = await SummaryModels.check(settings)
        var check = Check(id: "summaries", title: "Titles and summaries", detail: summary.detail,
                          state: summary.ready ? .ready : settings.summarize ? .problem : .waiting)
        guard !summary.ready, settings.summarize, settings.summaryProvider == .openrouter, OpenRouter.apiKey == nil else { return check }
        if #available(macOS 26.0, *), AppleModel.check().ready {
            check.detail = "No OpenRouter key: paste one below, or use Apple's model on this Mac"
            check.action = ("Use Apple Intelligence", { [weak self] in self?.update { $0.summaryProvider = .apple } })
        } else {
            check.detail = "No OpenRouter key: paste one below"
            check.action = ("Get a Key", { Self.open("https://openrouter.ai/settings/keys") })
        }
        return check
    }

    private func browser() -> Check {
        let sessions = (try? FileManager.default.contentsOfDirectory(at: BrowserBridge.folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let latest = sessions.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
        let install = ("Install…", { BrowserBridge.install() })
        guard let latest else {
            return Check(id: "browser", title: "Browser extension (names, shared screens)",
                         detail: "No call seen yet in Meet, Teams or Telemost", state: .waiting, action: install)
        }
        return Check(id: "browser", title: "Browser extension (names, shared screens)",
                     detail: "Saw a call \(Self.relative(latest))", state: .ready)
    }

    private func automatic() -> Check {
        settings.autoRecord
            ? Check(id: "auto", title: "Automatic recording", detail: "A call is recorded when an app takes the microphone", state: .ready)
            : Check(id: "auto", title: "Automatic recording", detail: "Off: start a recording from the menu", state: .problem,
                    action: ("Turn On", { [weak self] in self?.update { $0.autoRecord = true } }))
    }

    private func login() -> Check {
        SMAppService.mainApp.status == .enabled
            ? Check(id: "login", title: "Launch at login", detail: "On", state: .ready)
            : Check(id: "login", title: "Launch at login", detail: "Off: no calls are recorded until the app is started", state: .waiting,
                    action: ("Turn On", { [weak self] in self?.setLaunchAtLogin(true) }))
    }

    private static func open(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }

    private static func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    // MARK: Keys

    func saveOpenRouterKey(_ key: String) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        do {
            try Keychain.write(key, account: OpenRouter.keychainAccount)
            log("settings: the OpenRouter key is saved in the Keychain")
            _ = host?.summarizeFailed()
        } catch {
            log("settings: could not save the OpenRouter key (\(error))")
        }
        Task { await refresh() }
    }

    func removeOpenRouterKey() {
        Keychain.delete(account: OpenRouter.keychainAccount)
        log("settings: the OpenRouter key is removed")
        Task { await refresh() }
    }

    func saveLocalKey(_ key: String) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            Keychain.delete(account: LocalServer.keychainAccount)
        } else {
            try? Keychain.write(key, account: LocalServer.keychainAccount)
        }
        Task { await refresh() }
    }

    func summarizeFailed() {
        _ = host?.summarizeFailed()
        Task { await refresh() }
    }
}

// MARK: The window

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var openRouterKey = ""
    @State private var localKey = ""

    private static let languages: [(String, String)] = [
        ("auto", "The call's own"), ("en", "English"), ("ru", "Russian"), ("de", "German"), ("fr", "French"),
        ("es", "Spanish"), ("it", "Italian"), ("pt", "Portuguese"), ("uk", "Ukrainian"), ("pl", "Polish"),
        ("nl", "Dutch"), ("fi", "Finnish"), ("sv", "Swedish"), ("ja", "Japanese"), ("zh", "Chinese"),
    ]

    var body: some View {
        Form {
            Section {
                header
                ForEach(model.checks) { check in row(check) }
            }

            Section("Recording") {
                Toggle("Record calls automatically", isOn: binding(\.autoRecord))
                Text("A call is an app taking the microphone. Apps in Ignored Apps (the menu) are left alone.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Transcription") {
                Picker("Speech model", selection: Binding(
                    get: {
                        if let folder = model.settings.modelFolder, !folder.isEmpty { return "folder" }
                        return SpeechModel.found(model.settings) == nil ? SpeechModel.chosen(model.settings).id : ""
                    },
                    set: { id in if !["", "folder"].contains(id) { model.update { $0.transcriptionModel = id; $0.modelFolder = nil } } }
                )) {
                    if let folder = model.settings.modelFolder, !folder.isEmpty {
                        Text("\((folder as NSString).lastPathComponent) — chosen by hand").tag("folder")
                    } else if let found = SpeechModel.found(model.settings) {
                        Text("\(found) — MacWhisper's · on this Mac").tag("")
                    }
                    ForEach(SpeechModel.all, id: \.id) { speech in
                        Text("\(speech.title) — \(speech.note) · \(speech.whereabouts)").tag(speech.id)
                    }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("A model on disk")
                        Text(model.settings.modelFolder.flatMap { $0.isEmpty ? nil : $0 } ?? "A WhisperKit model's folder, downloaded by hand")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Button("How to Get One…") { use(HandModel.howTo()) }
                    Button("Choose Folder…") { use(HandModel.choose()) }
                }
                Picker("Language", selection: binding(\.language)) {
                    ForEach(Self.options(Self.languages, current: model.settings.language), id: \.0) { Text($0.1).tag($0.0) }
                }
                Text("A model that is not downloaded yet is downloaded when you choose it, once. Whisper finds one language per call by itself; Parakeet as it goes. Parakeet knows 25 European languages.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Titles, summaries and projects") {
                Toggle("Title, summarize and file calls", isOn: binding(\.summarize))
                if model.settings.summarize {
                    Picker("Model runs on", selection: binding(\.summaryProvider)) {
                        ForEach(SummaryProvider.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    switch model.settings.summaryProvider {
                    case .openrouter: openRouter
                    case .local: local
                    case .apple:
                        Text("Free and private, but small: a long call is read in parts, and it does not speak every language (Russian, for one).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Language of titles and summaries", selection: binding(\.summaryLanguage)) {
                        ForEach(Self.options(Self.languages, current: model.settings.summaryLanguage), id: \.0) { Text($0.1).tag($0.0) }
                    }
                    if model.failedSummaries > 0 {
                        HStack {
                            Text("\(model.failedSummaries) \(model.failedSummaries == 1 ? "call was" : "calls were") not summarized")
                            Spacer()
                            Button("Summarize Again") { model.summarizeFailed() }
                        }
                    }
                }
            }

            Section("Updates") {
                if let update = model.update { row(update) }
                Toggle("Look for new versions by itself", isOn: binding(\.checkForUpdates))
                Text("From the app's releases on GitHub, a few times a day. A new version is downloaded and checked in the background, and installed when you choose Restart to Update, never during a call.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 560, idealWidth: 600, minHeight: 640, idealHeight: 820)
        .task {
            await model.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await model.refresh()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: model.ready ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 30))
                .foregroundStyle(model.ready ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.checks.isEmpty ? "Checking…" : model.ready ? "Ready to record calls" : "Not ready yet")
                    .font(.title2.weight(.semibold))
                Text(model.ready ? "Calls are recorded, transcribed and filed on their own." : "See what is missing below.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Step by Step…") { model.openSetup() }
        }
        .padding(.vertical, 6)
    }

    private func row(_ check: Check) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: check.state == .ready ? "checkmark.circle.fill" : check.state == .waiting ? "circle.dotted" : "xmark.circle.fill")
                .foregroundStyle(check.state == .ready ? .green : check.state == .waiting ? .secondary : .red)
            VStack(alignment: .leading, spacing: 2) {
                Text(check.title)
                Text(check.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if let action = check.action {
                Button(action.title) {
                    action.run()
                    Task { await model.refresh() }
                }
                .controlSize(.small)
            }
        }
    }

    private var openRouter: some View {
        Group {
            HStack {
                SecureField("API key", text: $openRouterKey, prompt: Text(model.hasOpenRouterKey ? "Saved in the Keychain" : "sk-or-…"))
                Button("Save") {
                    model.saveOpenRouterKey(openRouterKey)
                    openRouterKey = ""
                }
                .disabled(openRouterKey.isEmpty)
                if model.hasOpenRouterKey { Button("Remove") { model.removeOpenRouterKey() } }
            }
            TextField("Model", text: binding(\.model), prompt: Text(Settings.defaultModel))
            Text("The transcript's text (never the audio) goes to OpenRouter, only to providers that do not keep or train on it. Keys: openrouter.ai/settings/keys")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var local: some View {
        Group {
            TextField("Server", text: binding(\.localServer), prompt: Text("Found by itself: oMLX, LM Studio, Ollama"))
            if !model.localServerName.isEmpty {
                Text("Found: \(model.localServerName)").font(.caption).foregroundStyle(.secondary)
            }
            Picker("Model", selection: binding(\.localModel)) {
                Text(model.localModels.first.map { "The biggest it has (\($0))" } ?? "The biggest it has").tag("")
                ForEach(Self.withCurrent(model.localModels, model.settings.localModel), id: \.self) { Text($0).tag($0) }
            }
            HStack {
                SecureField("API key", text: $localKey, prompt: Text(model.hasLocalKey ? "Saved in the Keychain" : "None: oMLX's own key is used"))
                Button("Save") {
                    model.saveLocalKey(localKey)
                    localKey = ""
                }
                .disabled(localKey.isEmpty)
                if model.hasLocalKey { Button("Remove") { model.saveLocalKey("") } }
            }
            Stepper(value: binding(\.localContext), in: 4_096...131_072, step: 4_096) {
                Text("Context: \(model.settings.localContext) tokens")
            }
            Text("Nothing leaves the Mac. A call longer than the context is read in parts first.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// A model's folder chosen by hand: calls are transcribed with it, where it is.
    private func use(_ folder: URL?) {
        guard let folder else { return }
        model.update { $0.modelFolder = folder.path }
    }

    private func binding<Value>(_ path: WritableKeyPath<Settings, Value>) -> Binding<Value> {
        Binding(get: { model.settings[keyPath: path] }, set: { value in model.update { $0[keyPath: path] = value } })
    }

    /// The choices, with a value from settings.json that is not among them kept as it is.
    private static func options(_ list: [(String, String)], current: String) -> [(String, String)] {
        list.contains { $0.0 == current } ? list : list + [(current, current)]
    }

    private static func withCurrent(_ list: [String], _ current: String) -> [String] {
        current.isEmpty || list.contains(current) ? list : list + [current]
    }
}

/// The settings window, made when it is opened and let go when it is closed (its checks
/// run every few seconds only while it is open).
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    var isOpen: Bool { window != nil }

    func show(host: SettingsHost) {
        if window == nil {
            let model = SettingsModel(host: host)
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            window.title = "Agentic Context"
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(NSSize(width: 600, height: 820))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            // no field has the focus at first: the key's secure field would bring up
            // macOS's Passwords button over the window
            window.initialFirstResponder = window.contentView
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        // in front even when macOS keeps another app active (the Finder the app was opened from)
        window?.orderFrontRegardless()
        DispatchQueue.main.async { [weak window] in
            if window?.firstResponder is NSText { window?.makeFirstResponder(window?.contentView) }
        }
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
    }
}
