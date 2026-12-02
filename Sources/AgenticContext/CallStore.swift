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
}

/// The calls on disk. One folder per call in Calls/:
///
///   meta.json        what, when, how long, where it is in its life
///   audio.m4a        left channel: the microphone, right channel: the system's audio
///   transcript.md    the conversation, for reading
///   transcript.json  the same as segments with times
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

    /// The newest calls first (the folders' names start with the date).
    static func list(limit: Int = .max) -> [(directory: URL, meta: CallMeta)] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: Paths.calls, includingPropertiesForKeys: nil)) ?? []
        var calls: [(directory: URL, meta: CallMeta)] = []
        for folder in folders.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            guard let meta = read(folder) else { continue }
            calls.append((folder, meta))
            if calls.count >= limit { break }
        }
        return calls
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
