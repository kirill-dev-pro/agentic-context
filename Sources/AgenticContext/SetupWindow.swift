import AppKit
import ServiceManagement
import SwiftUI

/// The first start, one step at a time: what the app does, what macOS has to allow, the
/// speech model, who writes the summaries, the browser extension, and off it goes. Every
/// step can be left for later (Settings has the same parts in one list), and says beside its
/// name how it stands.
enum SetupStep: Int, CaseIterable, Identifiable {
    case welcome, permissions, speech, summaries, browser, finish

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .welcome: return "Welcome"
        case .permissions: return "Permissions"
        case .speech: return "Speech model"
        case .summaries: return "Summaries"
        case .browser: return "Browser"
        case .finish: return "Start"
        }
    }

    /// Under its title in the list, until there is something to say about how it stands.
    var note: String {
        switch self {
        case .welcome: return "What the app does"
        case .permissions: return "Hear both sides"
        case .speech: return "Speech to text"
        case .summaries: return "Titles and projects"
        case .browser: return "Names, optional"
        case .finish: return "Ready for a call"
        }
    }
}

struct SetupView: View {
    @ObservedObject var model: SettingsModel
    let finish: () -> Void
    @State private var step: SetupStep
    /// The steps gone past: one of these that is not ready is marked as left for later.
    @State private var passed: Set<SetupStep>
    /// The speech model picked in the list; nil: the one the settings have.
    @State private var picked: String?
    @State private var openRouterKey = ""

    init(model: SettingsModel, step: SetupStep, finish: @escaping () -> Void) {
        self.model = model
        self.finish = finish
        _step = State(initialValue: step)
        _passed = State(initialValue: Set(SetupStep.allCases.filter { $0.rawValue < step.rawValue }))
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                ScrollView {
                    page
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(.horizontal, 32)
                        .padding(.vertical, 28)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(step)
                Divider()
                footer
            }
        }
        .frame(width: 760, height: 580)
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: The steps' list

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            // a download's percentage moves between the checks
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(SetupStep.allCases) { entry($0) }
                }
            }
            Spacer()
        }
        .padding(12)
        .padding(.top, 8)
        .frame(width: 208)
        .background(Color.primary.opacity(0.04))
    }

    private func entry(_ entry: SetupStep) -> some View {
        let state = state(entry)
        return Button { go(entry) } label: {
            HStack(spacing: 10) {
                Image(systemName: state.symbol)
                    .foregroundStyle(state.color)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.title).fontWeight(entry == step ? .semibold : .regular)
                    Text(state.note ?? entry.note)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(entry == step ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(entry == step ? .isSelected : [])
    }

    private func check(_ id: String) -> Check? { model.checks.first { $0.id == id } }

    private func state(_ entry: SetupStep) -> (symbol: String, color: Color, note: String?) {
        let done = ("checkmark.circle.fill", Color.green)
        let later = ("circle.dotted", Color.secondary)
        let open = passed.contains(entry) ? later : ("circle", Color.secondary)
        switch entry {
        case .welcome:
            return passed.contains(entry) ? (done.0, done.1, nil) : (open.0, open.1, nil)
        case .permissions:
            if canHear { return (done.0, done.1, "Both sides are heard") }
            let denied = check("microphone")?.state == .problem || SystemAudioPermission.status == .denied
            return denied ? ("exclamationmark.circle.fill", .orange, "Something is not allowed") : (open.0, open.1, nil)
        case .speech:
            if let fraction = ModelProgress.shared.fraction(SpeechModel.chosen(model.settings)) {
                return ("arrow.down.circle", .accentColor, "Downloading, \(Int((fraction * 100).rounded()))%")
            }
            if model.downloadError != nil { return ("exclamationmark.circle.fill", .orange, "Not downloaded") }
            return check("speech")?.state == .ready ? (done.0, done.1, "On this Mac") : (open.0, open.1, nil)
        case .summaries:
            if !model.settings.summarize { return (later.0, later.1, "Off") }
            return check("summaries")?.state == .ready ? (done.0, done.1, "Ready") : (open.0, open.1, nil)
        case .browser:
            return check("browser")?.state == .ready ? (done.0, done.1, "Connected") : (open.0, open.1, nil)
        case .finish:
            return ("circle", .secondary, nil)
        }
    }

    private var canHear: Bool {
        check("microphone")?.state == .ready && check("system")?.state == .ready
    }

    // MARK: Going on

    private var footer: some View {
        HStack {
            if step != .welcome {
                Button("Back") { move(-1) }
            }
            Spacer()
            if step == .speech, needsDownload {
                Button("Not Now") {
                    picked = nil
                    move(1)
                }
                Button("Download and Continue") {
                    if let speech = SpeechModel.named(selection) { model.download(speech) }
                    picked = nil
                    move(1)
                }
                .keyboardShortcut(.defaultAction)
            } else if step == .finish {
                Button("Done") { finish() }.keyboardShortcut(.defaultAction)
            } else {
                Button("Continue") { move(1) }.keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 32)
        .padding(.vertical, 16)
    }

    private func move(_ by: Int) {
        if let next = SetupStep(rawValue: step.rawValue + by) { go(next) }
    }

    private func go(_ next: SetupStep) {
        // what was typed or picked is kept, not lost with the page
        saveKey()
        if let picked, let speech = SpeechModel.named(picked), speech.isOnDisk { model.choose(speech) }
        picked = nil
        passed.insert(step)
        step = next
    }

    private func saveKey() {
        guard !openRouterKey.isEmpty else { return }
        model.saveOpenRouterKey(openRouterKey)
        openRouterKey = ""
    }

    // MARK: The pages

    @ViewBuilder private var page: some View {
        switch step {
        case .welcome: welcome
        case .permissions: permissions
        case .speech: speech
        case .summaries: summaries
        case .browser: browser
        case .finish: ready
        }
    }

    private func page<Content: View>(_ title: String, _ text: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.title.weight(.semibold))
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            content()
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Agentic Context").font(.largeTitle.weight(.semibold))
                    Text("Every call on this Mac, as text").font(.title3).foregroundStyle(.secondary)
                }
            }
            Text("When an app takes the microphone for a call, the call is recorded, transcribed on this Mac and filed into a project: folders of plain text that you and your agents can read.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 16) {
                point("waveform", "Starts and stops by itself", "In any app: Meet, Teams, Zoom, Telegram, FaceTime. No bot joins the call.")
                point("lock", "The recording stays here", "The audio never leaves this Mac. You choose who reads the text to summarize it.")
                point("menubar.rectangle", "Lives in the menu bar", "It has no window of its own: calls, projects and settings are under its icon.")
            }
            Text("The setup takes a couple of minutes, and any step can wait. Tell the people you talk to that the call is recorded: in many places the law asks for it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func point(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(Color.accentColor).frame(width: 26).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var permissions: some View {
        page("Let it hear the call", "macOS asks about each of these once. The first two are what a recording is made of.") {
            card {
                permission("microphone", "mic", "Microphone", "Your side of the call.")
                Divider()
                permission("system", "speaker.wave.2", "System audio", "The other side: what the call plays. Only the sound is recorded, never the screen.")
                Divider()
                permission("notifications", "bell", "Notifications", "Optional: asks which project a call belongs to when it is not sure.")
            }
        }
    }

    private func permission(_ id: String, _ symbol: String, _ title: String, _ why: String) -> some View {
        let check = check(id)
        return HStack(alignment: .center, spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary).frame(width: 26).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(why).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let check, check.state == .problem, check.action?.title != "Allow…" {
                    Text(check.detail).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if check?.state == .ready {
                Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if let action = check?.action {
                Button(action.title) { run(action.run) }
            } else if check != nil {
                Text("Asked").foregroundStyle(.secondary)
            }
        }
        .padding(14)
    }

    private func run(_ action: () -> Void) {
        action()
        Task { await model.refresh() }
    }

    // MARK: Speech

    /// The tag of the model in use: "folder" (chosen by hand), "found" (MacWhisper's), or a
    /// SpeechModel's id.
    private var inUse: String {
        if let folder = model.settings.modelFolder, !folder.isEmpty { return "folder" }
        return SpeechModel.found(model.settings) == nil ? SpeechModel.chosen(model.settings).id : "found"
    }

    private var selection: String { picked ?? inUse }

    private var needsDownload: Bool {
        guard let speech = SpeechModel.named(selection) else { return false }
        return !speech.isOnDisk && !ModelProgress.shared.isDownloading(speech)
    }

    private var speech: some View {
        page("Choose a speech model", "It turns calls into text on this Mac, without the internet. It is downloaded once, while you go on; you can change it at any time.") {
            VStack(alignment: .leading, spacing: 12) {
                if let error = model.downloadError {
                    Label("The model could not be downloaded: \(error)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                card {
                    if inUse == "folder", let folder = model.settings.modelFolder {
                        choice("folder", (folder as NSString).lastPathComponent, "Chosen by hand", "On this Mac")
                        Divider()
                    } else if let found = SpeechModel.found(model.settings) {
                        choice("found", found, "MacWhisper's, already here", "On this Mac")
                        Divider()
                    }
                    ForEach(Array(SpeechModel.all.enumerated()), id: \.element.id) { index, speech in
                        if index > 0 { Divider() }
                        choice(speech.id, speech.title, speech.note, whereabouts(speech), recommended: speech == .standard)
                    }
                }
            }
        }
    }

    private func whereabouts(_ speech: SpeechModel) -> String? {
        if ModelProgress.shared.isDownloading(speech) { return "Downloading…" }
        return speech.isOnDisk ? "On this Mac" : nil
    }

    private func choice(_ id: String, _ title: String, _ note: String, _ whereabouts: String?, recommended: Bool = false) -> some View {
        option(selected: selection == id, action: { picked = id }) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    Text(title).fontWeight(.medium)
                    if recommended { Text("Recommended").font(.caption).foregroundStyle(Color.accentColor) }
                }
                Text(note).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if let whereabouts { Text(whereabouts).font(.callout).foregroundStyle(.secondary) }
        }
    }

    // MARK: Summaries

    private var summaries: some View {
        page("Who reads the transcript?", "A language model gives each call a title and a summary, and files it into a project.") {
            card {
                provider(.openrouter, "OpenRouter", "A cloud model: the best summaries, in any language. The text of a call (never the audio) goes to providers that do not keep it or train on it. Paid by use.") {
                    HStack {
                        SecureField("API key", text: $openRouterKey, prompt: Text(model.hasOpenRouterKey ? "Saved in the Keychain" : "Paste a key: sk-or-…"))
                            .labelsHidden().textFieldStyle(.roundedBorder).onSubmit(saveKey)
                        if !openRouterKey.isEmpty {
                            Button("Save", action: saveKey)
                        } else if !model.hasOpenRouterKey {
                            Button("Get a Key…") { NSWorkspace.shared.open(URL(string: "https://openrouter.ai/settings/keys")!) }
                        }
                    }
                }
                Divider()
                provider(.apple, "Apple Intelligence", "Free, and nothing leaves this Mac. A small model: simpler summaries, and not in every language (Russian, for one).") {
                    status("summaries")
                }
                Divider()
                provider(.local, "A model of your own", "A server on this Mac: oMLX, LM Studio or Ollama. Nothing leaves it.") {
                    status("summaries")
                    if model.localModels.count > 1 {
                        Picker("Model", selection: Binding(get: { model.settings.localModel }, set: { name in model.update { $0.localModel = name } })) {
                            Text("The biggest it has").tag("")
                            ForEach(model.localModels, id: \.self) { Text($0).tag($0) }
                        }
                        .fixedSize()
                    }
                }
                Divider()
                option(selected: !model.settings.summarize, action: { model.update { $0.summarize = false } }) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("No one").fontWeight(.medium)
                        Text("Calls are transcribed only: no titles, no projects.").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func provider<Details: View>(_ provider: SummaryProvider, _ title: String, _ text: String,
                                         @ViewBuilder details: () -> Details) -> some View {
        let selected = model.settings.summarize && model.settings.summaryProvider == provider
        return VStack(alignment: .leading, spacing: 0) {
            option(selected: selected, action: {
                model.update {
                    $0.summarize = true
                    $0.summaryProvider = provider
                }
            }) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(.medium)
                    Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            if selected {
                VStack(alignment: .leading, spacing: 8, content: details)
                    .padding(.leading, 42).padding(.trailing, 14).padding(.bottom, 12)
            }
        }
    }

    /// Whether the model chosen answers, in its check's words.
    @ViewBuilder private func status(_ id: String) -> some View {
        if let check = check(id) {
            Label(check.detail, systemImage: check.state == .ready ? "checkmark.circle.fill" : "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(check.state == .ready ? .green : .orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Browser

    private var browser: some View {
        page("Calls in the browser", "Optional. With the extension, a transcript of a call in Google Meet, Teams or Telemost says who spoke, and has pictures of the shared screen. Without it the others are simply “Others”.") {
            VStack(alignment: .leading, spacing: 16) {
                card {
                    HStack(spacing: 14) {
                        Image(systemName: "puzzlepiece.extension").font(.title3).foregroundStyle(.secondary).frame(width: 26).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Browser extension").fontWeight(.medium)
                            Text(check("browser")?.state == .ready ? check("browser")?.detail ?? "" : "For Chrome, Arc, Brave, Edge and Vivaldi")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        if check("browser")?.state == .ready {
                            Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Button("Install…") { run { BrowserBridge.install() } }
                        }
                    }
                    .padding(14)
                }
                Text("Install… opens the browser's Extensions page and the extension's folder: turn on Developer mode there and drag the folder in. It shows as connected here after the first call it sees.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Start

    /// What still keeps a call from being recorded whole and transcribed.
    private var missing: [(step: SetupStep, text: String)] {
        guard !model.checks.isEmpty else { return [] }
        var missing: [(SetupStep, String)] = []
        if check("microphone")?.state != .ready { missing.append((.permissions, "The microphone is not allowed: your side is not recorded")) }
        if let system = check("system"), system.state == .problem { missing.append((.permissions, "System audio is not allowed: the other side is not recorded")) }
        if check("speech")?.state == .problem { missing.append((.speech, "No speech model: calls are recorded, not transcribed")) }
        if model.settings.summarize, check("summaries")?.state != .ready { missing.append((.summaries, "No model for summaries: calls are transcribed, not titled or filed")) }
        return missing
    }

    private var ready: some View {
        page(missing.isEmpty ? "Ready for your next call" : "Almost ready",
             missing.isEmpty ? "Just join a call. It is recorded from the start, and its transcript is in the menu soon after it ends."
                             : "These can be finished now, or later in Settings.") {
            VStack(alignment: .leading, spacing: 16) {
                if !missing.isEmpty {
                    card {
                        ForEach(Array(missing.enumerated()), id: \.offset) { index, item in
                            if index > 0 { Divider() }
                            HStack(spacing: 12) {
                                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                                Text(item.text).fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button("Set Up") { go(item.step) }
                            }
                            .padding(14)
                        }
                    }
                }
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    if let downloading = ModelProgress.shared.status {
                        Label("\(downloading) You can close this window: it goes on, and calls wait for it.", systemImage: "arrow.down.circle")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                card {
                    toggle("Start with the Mac", "Else calls are recorded only after you open the app.", Binding(
                        get: { check("login")?.state == .ready }, set: { model.setLaunchAtLogin($0) }))
                    Divider()
                    toggle("Record calls automatically", "Else a recording is started from the menu.", Binding(
                        get: { model.settings.autoRecord }, set: { on in model.update { $0.autoRecord = on } }))
                }
                HStack(spacing: 12) {
                    Image(systemName: "waveform")
                        .font(.title3)
                        .frame(width: 40, height: 28)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityHidden(true)
                    Text("Look for this icon in the menu bar. It turns red while a call is recorded.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func toggle(_ title: String, _ text: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.medium)
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .padding(14)
    }

    // MARK: Pieces

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0, content: content)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)))
    }

    /// One of several: a radio button's mark, the whole row clickable.
    private func option<Label: View>(selected: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 16)
                label()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The setup's window, made when it opens and let go when it closes. Closing it, like Done,
/// ends the setup: what was left is in Settings and the menu. Quitting the app does not (nor
/// does macOS when it restarts the app after a permission): the next launch goes on.
@MainActor
final class SetupWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var host: SettingsHost?

    var isOpen: Bool { window != nil }

    func show(host: SettingsHost, step: SetupStep = .welcome) {
        self.host = host
        if window == nil {
            let view = SetupView(model: SettingsModel(host: host), step: step) { [weak self] in
                // after the click on Done is over: closing takes its button away
                DispatchQueue.main.async { self?.window?.close() }
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Set Up Agentic Context"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        // in front even when macOS keeps another app active (the Finder the app was opened from)
        window?.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
        host?.setupEnded()
    }
}
