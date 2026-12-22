import Foundation

/// Where the app keeps everything: settings, the log and the calls.
enum Paths {
    /// ~/Library/Application Support/Agentic Context. AGENTIC_CONTEXT_HOME moves it, so a
    /// test run never writes into the real one.
    static let home: URL = {
        if let custom = ProcessInfo.processInfo.environment["AGENTIC_CONTEXT_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Agentic Context", isDirectory: true)
    }()

    static var calls: URL { home.appendingPathComponent("Calls", isDirectory: true) }
    static var settings: URL { home.appendingPathComponent("settings.json") }
    static var log: URL { home.appendingPathComponent("app.log") }

    /// The projects: one folder each, the calls filed into a project inside its folder.
    /// `projectsFolder` in settings.json moves it (read at launch, like the other settings).
    static let projects: URL = {
        if let custom = Settings.load().projectsFolder, !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return home.appendingPathComponent("Projects", isDirectory: true)
    }()
}

/// Lines in app.log (and on stderr). The log is the only record of why a call was or was
/// not recorded, so the detector and the recorder write every decision here.
enum Log {
    private static let queue = DispatchQueue(label: "dev.kcrz.agentic-context.log")
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    static func write(_ message: String) {
        let now = Date()
        queue.async {
            let line = Data("\(stamp.string(from: now)) \(message)\n".utf8)
            FileHandle.standardError.write(line)
            let url = Paths.log
            let files = FileManager.default
            try? files.createDirectory(at: Paths.home, withIntermediateDirectories: true)
            if let size = (try? files.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 2_000_000 {
                let old = url.appendingPathExtension("1")
                try? files.removeItem(at: old)
                try? files.moveItem(at: url, to: old)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url)
            }
        }
    }

    /// Waits until everything written so far is in the file.
    static func flush() { queue.sync {} }
}

func log(_ message: String) { Log.write(message) }

/// settings.json. Every key is optional in the file: a missing one keeps its default.
struct Settings: Codable, Equatable {
    /// Start and stop recording by itself when an app takes the microphone.
    var autoRecord = true
    /// Bundle identifiers of apps whose use of the microphone is not a call: dictation,
    /// voice assistants, recorders.
    var ignoredApps = Settings.defaultIgnoredApps
    /// "auto" (detected per call), or a Whisper language code such as "ru" or "en".
    var language = "auto"
    /// The speech-to-text model (SpeechModel.all: "whisper-large-v3-turbo", "parakeet-v3",
    /// …), chosen in the menu and downloaded when chosen. nil: Whisper's turbo, or the
    /// Whisper model MacWhisper has.
    var transcriptionModel: String?
    /// A WhisperKit model folder (the one that holds AudioEncoder.mlmodelc); it wins over
    /// transcriptionModel. nil: see Transcriber.findModel.
    var modelFolder: String?
    /// A call the app started by itself and that was shorter than this is thrown away.
    var minimumCallSeconds = 15.0
    /// Keep mic.caf and system.caf beside audio.m4a.
    var keepRawTracks = false
    /// macOS has asked about the system audio, or the setup is over.
    var permissionsPrimed = false
    /// The first start's steps (SetupWindow) were gone through, or closed.
    var setupDone = false
    /// Look for new versions on GitHub by itself (Updater).
    var checkForUpdates = true

    /// After the transcript, a language model (through OpenRouter) gives the call a title,
    /// a summary and tags, and files it into a project (or asks which one).
    var summarize = true
    /// The projects' folder; nil: Projects/ beside Calls/.
    var projectsFolder: String?
    /// Where the language model runs: "openrouter", "local" (a server on this Mac: LM
    /// Studio, Ollama) or "apple" (Apple's on-device model).
    var summaryProvider = SummaryProvider.openrouter
    /// The model on OpenRouter ("anthropic/claude-sonnet-5.5"). The API key is in the
    /// Keychain (Settings).
    var model = Settings.defaultModel
    /// The local server's address ("127.0.0.1:8000"); "": the first that answers of oMLX,
    /// LM Studio and Ollama.
    var localServer = ""
    /// The local server's model; "": the first it offers.
    var localModel = ""
    /// How many tokens the local model is loaded with; a longer call is read in parts.
    var localContext = 16_384
    /// The language of titles and summaries: "auto" is the call's own, or a code ("ru", "en").
    var summaryLanguage = "auto"
    /// How sure (0...1) the model must be of a project to file a call without asking.
    var fileConfidence = 0.8

    static let defaultModel = "anthropic/claude-haiku-5.5"

    static let defaultIgnoredApps = [
        "com.goodsnooze.MacWhisper", "com.superduper.superwhisper", "com.electron.wispr-flow",
        "com.prakashjoshipax.VoiceInk", "com.openai.chat", "com.openai.codex",
        "com.anthropic.claudefordesktop", "com.raycast.macos", "com.t3tools.t3code",
        "com.apple.VoiceMemos", "com.apple.QuickTimePlayerX", "com.apple.garageband10",
    ]

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Settings()
        autoRecord = try values.decodeIfPresent(Bool.self, forKey: .autoRecord) ?? defaults.autoRecord
        ignoredApps = try values.decodeIfPresent([String].self, forKey: .ignoredApps) ?? defaults.ignoredApps
        language = try values.decodeIfPresent(String.self, forKey: .language) ?? defaults.language
        transcriptionModel = try values.decodeIfPresent(String.self, forKey: .transcriptionModel)
        modelFolder = try values.decodeIfPresent(String.self, forKey: .modelFolder)
        minimumCallSeconds = try values.decodeIfPresent(Double.self, forKey: .minimumCallSeconds) ?? defaults.minimumCallSeconds
        keepRawTracks = try values.decodeIfPresent(Bool.self, forKey: .keepRawTracks) ?? defaults.keepRawTracks
        permissionsPrimed = try values.decodeIfPresent(Bool.self, forKey: .permissionsPrimed) ?? defaults.permissionsPrimed
        // an app set up before there was a setup is not asked to do it again
        setupDone = try values.decodeIfPresent(Bool.self, forKey: .setupDone) ?? permissionsPrimed
        checkForUpdates = try values.decodeIfPresent(Bool.self, forKey: .checkForUpdates) ?? defaults.checkForUpdates
        summarize = try values.decodeIfPresent(Bool.self, forKey: .summarize) ?? defaults.summarize
        projectsFolder = try values.decodeIfPresent(String.self, forKey: .projectsFolder)
        summaryProvider = (try? values.decodeIfPresent(SummaryProvider.self, forKey: .summaryProvider)) ?? defaults.summaryProvider
        model = try values.decodeIfPresent(String.self, forKey: .model) ?? defaults.model
        localServer = try values.decodeIfPresent(String.self, forKey: .localServer) ?? defaults.localServer
        localModel = try values.decodeIfPresent(String.self, forKey: .localModel) ?? defaults.localModel
        localContext = try values.decodeIfPresent(Int.self, forKey: .localContext) ?? defaults.localContext
        summaryLanguage = try values.decodeIfPresent(String.self, forKey: .summaryLanguage) ?? defaults.summaryLanguage
        fileConfidence = try values.decodeIfPresent(Double.self, forKey: .fileConfidence) ?? defaults.fileConfidence
    }

    static func load() -> Settings {
        guard let data = try? Data(contentsOf: Paths.settings) else { return Settings() }
        do {
            return try JSONDecoder().decode(Settings.self, from: data)
        } catch {
            log("settings: \(Paths.settings.path) is not valid, using the defaults (\(error))")
            return Settings()
        }
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            try FileManager.default.createDirectory(at: Paths.home, withIntermediateDirectories: true)
            try encoder.encode(self).write(to: Paths.settings, options: .atomic)
        } catch {
            log("settings: could not save (\(error))")
        }
    }
}

/// "5:07" or "1:02:03".
func clock(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded(.down)))
    let (hours, minutes, rest) = (total / 3600, total / 60 % 60, total % 60)
    return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
}
