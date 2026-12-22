import AppKit
import SwiftUI

// Agentic Context: a menu bar app that records every call on this Mac and transcribes it
// with a local Whisper model.
//
//   Agentic Context                    the app
//   Agentic Context --list             the processes Core Audio knows, who reads the microphone
//   Agentic Context --transcribe DIR [--model ID]   transcribe a call's folder (audio.m4a, or the two
//                                      tracks), with the settings' model or ID (SpeechModel.all)
//   Agentic Context --summarize DIR…   title, summarize and file transcribed calls (also older ones)
//   Agentic Context --context DIR…     the others' names and the shared screen from the browser extension
//   Agentic Context --file DIR [NAME]  file a call into project NAME (made if new); no NAME: into none
//   Agentic Context --openrouter-key   read the OpenRouter API key from stdin into the Keychain
//   Agentic Context --self-test N      record N seconds, transcribe, quit
//   Agentic Context --tap-test         which way of reading the system audio works here
//   Agentic Context --hold-mic N       read the microphone for N seconds, as a calling app would (tests)
//   Agentic Context --menu             print the menu as text (tests)
//   Agentic Context --settings-snapshot FILE   the settings window as a PNG, never shown (tests)
//   Agentic Context --setup-snapshot FOLDER [--dark]   the setup's steps as PNGs, never shown (tests)
//   Agentic Context --system-audio-permission  allowed, denied, notAsked or unknown (the app asks it)
//   Agentic Context chrome-extension://…/   started by a browser: the extension's host (BrowserBridge)

let arguments = CommandLine.arguments

if BrowserBridge.isHostLaunch(arguments) {
    BrowserBridge.runHost()
}

if arguments.contains("--system-audio-permission") {
    // what macOS answers now about recording the system audio: the running app asks this
    // way, since its own process keeps the first answer (SystemAudioPermission)
    print(SystemAudioPermission.preflight.rawValue)
    exit(0)
}

if arguments.contains("--list") {
    print(CallDetector.describeProcesses())
    exit(0)
}

if arguments.contains("--tap-test") {
    // which way of reading the system audio tap works on this system: the tap alone, or
    // with the output device as the aggregate's clock (three seconds each, into app.log)
    for withOutputDevice in [false, true] {
        let tap = SystemTap()
        let queue = DispatchQueue(label: "dev.kcrz.agentic-context.tap-test")
        var cycles = 0
        var peak: Float = 0
        do {
            try tap.start(queue: queue, withOutputDevice: withOutputDevice) { buffer, _, _ in
                cycles += 1
                guard let data = buffer.mData else { return }
                let samples = UnsafeBufferPointer(
                    start: data.assumingMemoryBound(to: Float32.self), count: Int(buffer.mDataByteSize) / MemoryLayout<Float32>.size)
                peak = max(peak, samples.map(abs).max() ?? 0)
            }
            Thread.sleep(forTimeInterval: 3)
            tap.stop()
            queue.sync {}
            log("tap-test: \(withOutputDevice ? "with the output device" : "the tap alone"): \(cycles) cycles in 3 s, peak \(peak)")
        } catch {
            log("tap-test: \(withOutputDevice ? "with the output device" : "the tap alone"): \(error)")
        }
    }
    Log.flush()
    exit(0)
}

if let index = arguments.firstIndex(of: "--hold-mic") {
    // stands in for a calling app in tests: reads the default microphone for N seconds
    let seconds = (index + 1 < arguments.count ? Double(arguments[index + 1]) : nil) ?? 20
    guard let device = defaultDevice(input: true) else { exit(2) }
    let reader = DeviceReader(device: device)
    do {
        try reader.start(queue: DispatchQueue(label: "dev.kcrz.agentic-context.hold-mic")) { _, _ in }
    } catch {
        log("hold-mic: \(error)")
        Log.flush()
        exit(3)
    }
    Thread.sleep(forTimeInterval: seconds)
    reader.stop()
    exit(0)
}

if let index = arguments.firstIndex(of: "--transcribe"), index + 1 < arguments.count {
    let directory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    var settings = Settings.load()
    if let flag = arguments.firstIndex(of: "--model"), flag + 1 < arguments.count {
        guard SpeechModel.named(arguments[flag + 1]) != nil else {
            print("no such model: \(arguments[flag + 1]); one of: \(SpeechModel.all.map(\.id).joined(separator: ", "))")
            exit(2)
        }
        settings.transcriptionModel = arguments[flag + 1]
        settings.modelFolder = nil
    }
    if CallStore.read(directory) == nil {
        CallStore.write(
            CallMeta(id: directory.lastPathComponent, app: nil, trigger: "manual", started: Date(), status: .recorded),
            to: directory)
    }
    Task.detached { [settings] in
        await Transcriber().process(directory, settings: settings)
        Log.flush()
        exit(CallStore.read(directory)?.status == .transcribed ? 0 : 1)
    }
    dispatchMain()
}

if let index = arguments.firstIndex(of: "--summarize"), index + 1 < arguments.count {
    // the language model reads these calls (again): title, summary, tags, project. A call it
    // is sure of is filed; the others wait in Calls/ for the running app's menu.
    let directories = arguments[(index + 1)...].filter { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0, isDirectory: true) }
    Task.detached {
        let settings = Settings.load()
        let summarizer = Summarizer()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var failed = false
        for directory in directories {
            guard let meta = CallStore.read(directory), meta.status == .transcribed else {
                log("summarize: \(directory.lastPathComponent) has no transcript")
                failed = true
                continue
            }
            guard let result = await summarizer.process(directory, settings: settings) else { failed = true; continue }
            if result.meta.filing == .failed { failed = true }
            print("\(result.directory.path)\n" + String(decoding: (try? encoder.encode(result.meta)) ?? Data(), as: UTF8.self))
        }
        Log.flush()
        exit(failed ? 1 : 0)
    }
    dispatchMain()
}

if let index = arguments.firstIndex(of: "--context"), index + 1 < arguments.count {
    // what the browser extension saw (Browser/), put into transcribed calls again: the
    // others' names, the screenshots, the participants; transcript.md is written anew
    var failed = false
    for path in arguments[(index + 1)...].filter({ !$0.hasPrefix("--") }) {
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        guard var meta = CallStore.read(directory), var transcript = CallStore.transcript(in: directory) else {
            log("context: \(directory.lastPathComponent) has no transcript")
            failed = true
            continue
        }
        BrowserContext.apply(to: &transcript, meta: &meta, in: directory)
        do {
            try CallStore.write(transcript, named: CallStore.transcriptData, to: directory)
            CallStore.write(meta, to: directory)
            CallStore.writeTranscriptText(meta, in: directory)
            let named = transcript.segments.filter { $0.name != nil }.count
            print("\(directory.path)\n  \(meta.meeting ?? "no browser session"): \((meta.participants ?? []).joined(separator: ", ")); \(named) segments named, \(transcript.shots?.count ?? 0) screenshots")
        } catch {
            log("context: \(directory.lastPathComponent): \(error)")
            failed = true
        }
    }
    Log.flush()
    exit(failed ? 1 : 0)
}

if arguments.contains("--openrouter-key") {
    // the key comes on stdin, so it is never an argument anyone can see in the process list
    let key = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else {
        log("openrouter-key: nothing on stdin")
        Log.flush()
        exit(1)
    }
    do {
        try Keychain.write(key, account: OpenRouter.keychainAccount)
        log("openrouter-key: saved in the Keychain")
        Log.flush()
        exit(0)
    } catch {
        log("openrouter-key: \(error)")
        Log.flush()
        exit(1)
    }
}

if let index = arguments.firstIndex(of: "--file"), index + 1 < arguments.count {
    let directory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    let project = index + 2 < arguments.count ? arguments[index + 2] : nil
    guard let meta = CallStore.read(directory) else {
        log("file: \(directory.path) is not a call's folder")
        Log.flush()
        exit(1)
    }
    do {
        let placed = try Projects.file(key: meta.key, into: project, by: project == nil ? .skipped : .chosen)
        print(placed.directory.path)
        Log.flush()
        exit(0)
    } catch {
        log("file: \(error)")
        Log.flush()
        exit(1)
    }
}

let app = NSApplication.shared
let controller = AppController()
if let index = arguments.firstIndex(of: "--self-test") {
    controller.selfTestSeconds = (index + 1 < arguments.count ? Double(arguments[index + 1]) : nil) ?? 10
}
if arguments.contains("--menu") {
    // the menu as text, without showing it (tests)
    func dump(_ menu: NSMenu, _ indent: String) {
        for item in menu.items {
            print(indent + (item.isSeparatorItem ? "--------" : (item.state == .on ? "✓ " : "  ") + item.title + (item.isEnabled ? "" : "   (disabled)")))
            if let subtitle = item.subtitle { print(indent + "    " + subtitle) }
            if let submenu = item.submenu { dump(submenu, indent + "      ") }
        }
    }
    let menu = NSMenu()
    controller.menuNeedsUpdate(menu)
    dump(menu, "")
    exit(0)
}
if let index = arguments.firstIndex(of: "--settings-snapshot"), index + 1 < arguments.count {
    // drawn in a window that is never put on screen: no focus is taken, and no Keychain
    // question either (a test build is not signed as the app)
    app.setActivationPolicy(.prohibited)
    Keychain.disabled = true
    let file = URL(fileURLWithPath: arguments[index + 1])
    MainActor.assumeIsolated {
        let model = SettingsModel(host: controller)
        let view = NSHostingView(rootView: SettingsView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 1500), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        Task { @MainActor in
            await model.refresh()
            try? await Task.sleep(for: .milliseconds(500))
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: file)
            exit(0)
        }
    }
    app.run()
}

if let index = arguments.firstIndex(of: "--setup-snapshot"), index + 1 < arguments.count {
    // the first start's window at each of its steps, drawn as the settings above
    app.setActivationPolicy(.prohibited)
    Keychain.disabled = true
    let folder = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    app.appearance = NSAppearance(named: arguments.contains("--dark") ? .darkAqua : .aqua)
    // (the bare binary has no icon of its own)
    if let icon = NSImage(contentsOfFile: "Resources/AppIcon.icns") { app.applicationIconImage = icon }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    Task { @MainActor in
        for step in SetupStep.allCases {
            let model = SettingsModel(host: controller)
            let view = NSHostingView(rootView: SetupView(model: model, step: step) {}.background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = view
            await model.refresh()
            try? await Task.sleep(for: .milliseconds(700))
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(step.rawValue + 1)-\(step).png"))
        }
        exit(0)
    }
    app.run()
}

app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
