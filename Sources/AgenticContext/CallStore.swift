import AVFoundation

/// meta.json of a call's folder.
struct CallMeta: Codable {
    enum Status: String, Codable {
        case recording, recorded, transcribing, transcribed, failed
    }

    /// The folder's name: "2026-12-02 15-04-10 Telegram".
    var id: String
    /// The app that had the microphone; nil for a recording started by hand.
    var app: AppIdentity?
    /// "auto" (the app took the microphone) or "manual" (Start Recording).
    var trigger: String
    var started: Date
    var ended: Date?
    var duration: Double?
    var status: Status
    var microphone: String?
    /// The loudest sample of each track, 0...1. A system peak of 0 over a whole call means
    /// macOS gave silence: the System Audio Recording permission is missing.
    var microphonePeak: Float?
    var systemPeak: Float?
    var language: String?
    var model: String?
    var error: String?

    /// Where the call stands with the language model and the projects.
    enum Filing: String, Codable {
        /// The model is to read the transcript (set when the transcript is written).
        case pending
        /// The model was not sure which project it belongs to: the user is asked.
        case asking
        /// In a project, put there by the model.
        case auto
        /// In a project, put there by the user.
        case chosen
        /// Not in any project: the user said so, or nothing much was said.
        case skipped
        /// The model could not be reached or gave no answer; tried again at the next launch.
        case failed
    }

    /// What the call was about, in a few words (from the model).
    var title: String?
    var summary: String?
    var tags: [String]?
    var filing: Filing?
    /// The project the call is filed in: the name of its folder.
    var project: String?
    /// When the model was not sure: the projects it thought of, best first, and a name for
    /// a new one.
    var suggestions: [String]?
    var newProject: String?
    /// How sure the model was of its project, 0...1.
    var confidence: Double?
    var summaryModel: String?
    var summaryError: String?

    /// When the recording's first sample was taken, in seconds since 1970, to the
    /// millisecond (`started` is whole seconds in meta.json): what the transcript's times
    /// count from. Older calls have none.
    var clock: Double?
    /// The call as the meeting app saw it (the browser extension, Browser/): its name
    /// ("Google Meet") and the others in it, the most heard first.
    var meeting: String?
    var participants: [String]?

    /// The same call whatever its folder is called now: the second it started.
    var key: Int { Int(started.timeIntervalSince1970) }
}

/// The calls on disk. One folder per call in Calls/:
///
///   meta.json        what, when, how long, where it is in its life
///   audio.m4a        left channel: the microphone, right channel: the system's audio
///   transcript.md    the conversation, for reading
///   transcript.json  the same as segments with times
///   shots/           the screen someone shared, at the times the transcript names
///   mic.caf, system.caf   the tracks while recording, removed once audio.m4a is written
enum CallStore {
    static let audio = "audio.m4a"
    static let micTrack = "mic.caf"
    static let systemTrack = "system.caf"
    static let transcriptText = "transcript.md"
    static let transcriptData = "transcript.json"

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static func read(_ directory: URL) -> CallMeta? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("meta.json")) else { return nil }
        return try? decoder.decode(CallMeta.self, from: data)
    }

    static func write(_ meta: CallMeta, to directory: URL) {
        do {
            try encoder.encode(meta).write(to: directory.appendingPathComponent("meta.json"), options: .atomic)
        } catch {
            log("store: could not write meta.json in \(directory.lastPathComponent) (\(error))")
        }
    }

    static func write<T: Encodable>(_ value: T, named name: String, to directory: URL) throws {
        try encoder.encode(value).write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    /// Every call, the newest first: the ones in Calls/ (not filed) and the ones in each
    /// project's folder. A call's project is the folder it is in, so moving a call's folder
    /// by hand in the Finder files it too.
    static func list(limit: Int = .max) -> [(directory: URL, meta: CallMeta)] {
        let files = FileManager.default
        func folders(in url: URL) -> [URL] {
            ((try? files.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }
        var calls: [(directory: URL, meta: CallMeta)] = []
        for folder in folders(in: Paths.calls) {
            guard var meta = read(folder) else { continue }
            if meta.project != nil, meta.filing == .auto || meta.filing == .chosen { meta.filing = .skipped } // moved out by hand
            meta.project = nil
            calls.append((folder, meta))
        }
        for project in folders(in: Paths.projects) {
            for folder in folders(in: project) {
                guard var meta = read(folder) else { continue }
                if meta.filing == .asking || meta.filing == .skipped { meta.filing = .chosen } // moved in by hand
                meta.project = project.lastPathComponent
                calls.append((folder, meta))
            }
        }
        calls.sort { $0.meta.started > $1.meta.started }
        return Array(calls.prefix(limit))
    }

    /// A call by its `key`, wherever its folder is now.
    static func find(key: Int) -> (directory: URL, meta: CallMeta)? {
        list().first { $0.meta.key == key }
    }

    /// "2026-12-10 14-55 S-Pankki core services mockups": the date, then the title when
    /// there is one, else the app.
    static func folderName(_ meta: CallMeta) -> String {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = meta.title == nil ? "yyyy-MM-dd HH-mm-ss" : "yyyy-MM-dd HH-mm"
        let label = safeName(meta.title ?? meta.app?.name ?? "Recording", limit: 80)
        return "\(stamp.string(from: meta.started)) \(label.isEmpty ? "Call" : label)"
    }

    /// A name that can be a folder's: no slashes or colons, no line breaks, not too long.
    static func safeName(_ text: String, limit: Int = 60) -> String {
        let cleaned = text.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.newlines).union(.controlCharacters))
            .joined(separator: " ")
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .").union(.whitespaces))
        guard cleaned.count > limit else { return cleaned }
        let cut = String(cleaned.prefix(limit))
        // at a word's end when there is one near
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > limit * 2 / 3 {
            return String(cut[..<space]).trimmingCharacters(in: .whitespaces)
        }
        return cut
    }

    /// Moves a call's folder into `parent` (Calls/ or a project's folder) under the name
    /// `folderName` gives it, writes meta.json with the new id and transcript.md again (its
    /// heading names the title and the project). Returns where the call is now.
    @discardableResult
    static func place(_ directory: URL, _ meta: CallMeta, in parent: URL) throws -> (directory: URL, meta: CallMeta) {
        let files = FileManager.default
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        var meta = meta
        let name = folderName(meta)
        var target = parent.appendingPathComponent(name, isDirectory: true)
        if target.standardizedFileURL != directory.standardizedFileURL {
            var number = 2
            while files.fileExists(atPath: target.path) {
                target = parent.appendingPathComponent("\(name) \(number)", isDirectory: true)
                number += 1
            }
            try files.moveItem(at: directory, to: target)
        }
        meta.id = target.lastPathComponent
        write(meta, to: target)
        writeTranscriptText(meta, in: target)
        return (target, meta)
    }

    /// transcript.md from transcript.json and meta.json.
    static func writeTranscriptText(_ meta: CallMeta, in directory: URL) {
        guard let transcript = transcript(in: directory) else { return }
        do {
            try Data(Transcriber.markdown(meta, transcript).utf8)
                .write(to: directory.appendingPathComponent(transcriptText), options: .atomic)
        } catch {
            log("store: could not write \(transcriptText) in \(directory.lastPathComponent) (\(error))")
        }
    }

    static func transcript(in directory: URL) -> Transcript? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(transcriptData)) else { return nil }
        return try? decoder.decode(Transcript.self, from: data)
    }

    static func has(_ name: String, in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }

    /// mic.caf and system.caf into audio.m4a (AAC, stereo: the microphone left, the system
    /// right), then the two tracks are removed. Keeping the sides apart in one file is what
    /// lets the transcript say who spoke.
    static func mixdown(_ directory: URL, keepRaw: Bool) throws {
        let files = FileManager.default
        let tracks = [micTrack, systemTrack].map { name -> AVAudioFile? in
            let file = try? AVAudioFile(forReading: directory.appendingPathComponent(name))
            return (file?.length ?? 0) > 0 ? file : nil
        }
        let total = tracks.compactMap { $0?.length }.max() ?? 0
        guard total > 0 else { throw StoreError("the recording has no audio") }

        let rate = TrackWriter.sampleRate
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 96_000,
        ]
        let partial = directory.appendingPathComponent("audio.partial.m4a")
        try? files.removeItem(at: partial)
        let output = try AVAudioFile(forWriting: partial, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunk = AVAudioFrameCount(rate * 5)
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let stereo = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: chunk),
              let track = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: chunk)
        else { throw StoreError("could not allocate audio buffers") }

        var position: Int64 = 0
        while position < total {
            let count = AVAudioFrameCount(min(Int64(chunk), total - position))
            stereo.frameLength = count
            for (channel, file) in tracks.enumerated() {
                let destination = stereo.floatChannelData![channel]
                memset(destination, 0, Int(count) * MemoryLayout<Float>.size)
                guard let file, file.processingFormat.sampleRate == rate, file.framePosition < file.length else { continue }
                try file.read(into: track, frameCount: AVAudioFrameCount(min(Int64(count), file.length - file.framePosition)))
                destination.update(from: track.floatChannelData![0], count: Int(track.frameLength))
            }
            try output.write(from: stereo)
            position += Int64(count)
        }
        output.close()

        let final = directory.appendingPathComponent(audio)
        try? files.removeItem(at: final)
        try files.moveItem(at: partial, to: final)
        if !keepRaw {
            for name in [micTrack, systemTrack] { try? files.removeItem(at: directory.appendingPathComponent(name)) }
        }
    }
}

struct StoreError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
