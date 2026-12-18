import AVFoundation
import Accelerate
import FluidAudio
import WhisperKit

struct TranscriptSegment: Codable, Equatable {
    /// "me" (the microphone) or "others" (what the Mac played).
    var speaker: String
    var start: Double
    var end: Double
    var text: String
    /// Who of the others it was, when the meeting app said so (BrowserContext).
    var name: String?

    /// How the transcript names the speaker.
    var label: String { speaker == "me" ? "Me" : name ?? "Others" }
}

/// A screenshot of a shared screen in the call's folder (shots/), `at` seconds into it.
struct TranscriptShot: Codable, Equatable {
    var at: Double
    var file: String
    var presenter: String?
}

/// transcript.json.
struct Transcript: Codable {
    var language: String
    var model: String
    var duration: Double
    var segments: [TranscriptSegment]
    var shots: [TranscriptShot]?
}

/// A WhisperKit model on disk, and the folder its tokenizer is looked up in.
struct ModelLocation {
    let folder: URL
    let tokenizers: URL
    var name: String { folder.lastPathComponent }
}

struct TranscribeError: Error, CustomStringConvertible {
    let description: String
}

/// Turns a call's audio.m4a into a transcript on this Mac, with the speech model the
/// settings choose (Whisper or Parakeet, on Core ML). The two channels are transcribed
/// apart, so the text knows who spoke: the left one is "me", the right one "others".
actor Transcriber {
    private var engine: SpeechEngine?
    private var loaded: String?

    // MARK: The model

    /// Where Whisper models are looked for: our own Models folder, then MacWhisper's.
    static var whisperBases: [URL] {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return [SpeechModel.folder, support.appendingPathComponent("MacWhisper/models/whisperkit", isDirectory: true)]
    }

    /// Whether a call can be transcribed: the chosen model is on disk or is fetched when
    /// needed, or, with no choice made, some Whisper model is on disk.
    static func hasModel(_ settings: Settings) -> Bool {
        settings.transcriptionModel != nil && SpeechModel.named(settings.transcriptionModel) != nil
            || SpeechModel.chosen(settings).isOnDisk || findModel(settings) != nil
    }

    /// A Whisper model on disk: `modelFolder` from the settings, else one in our own Models
    /// folder, else one MacWhisper has downloaded. Nothing is downloaded here.
    static func findModel(_ settings: Settings) -> ModelLocation? {
        let files = FileManager.default
        func isModel(_ url: URL) -> Bool { SpeechModel.isWhisperModel(url) }
        let own = SpeechModel.folder
        if let custom = settings.modelFolder, !custom.isEmpty {
            let folder = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
            guard isModel(folder) else { return nil }
            // <base>/models/argmaxinc/whisperkit-coreml/<model>: the tokenizer is under the same base
            let base = folder.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let hasTokenizers = files.fileExists(atPath: base.appendingPathComponent("models/openai").path)
            return ModelLocation(folder: folder, tokenizers: hasTokenizers ? base : own)
        }
        let bases = whisperBases
        let preferred = Self.preferredWhisper
        for base in bases {
            let repository = base.appendingPathComponent("models/argmaxinc/whisperkit-coreml", isDirectory: true)
            let found = ((try? files.contentsOfDirectory(at: repository, includingPropertiesForKeys: nil)) ?? []).filter(isModel)
            let choice = preferred.lazy.compactMap { name in found.first { $0.lastPathComponent == name } }.first
                ?? found.sorted { $0.lastPathComponent < $1.lastPathComponent }.first
            if let choice { return ModelLocation(folder: choice, tokenizers: base) }
        }
        return nil
    }

    /// Which Whisper model to take when there are several, best first. large-v3-v20240930 is
    /// large-v3-turbo: close to large-v3 in quality, several times faster.
    static let preferredWhisper = [
        "openai_whisper-large-v3-v20240930", "openai_whisper-large-v3-v20240930_turbo",
        "openai_whisper-large-v3-v20240930_626MB", "openai_whisper-large-v3_turbo", "openai_whisper-large-v3",
        "openai_whisper-medium", "openai_whisper-small", "openai_whisper-base", "openai_whisper-tiny",
    ]

    /// The engine for the settings' model, loaded once and kept until another is chosen.
    /// A model chosen in the menu and not on disk yet is downloaded first.
    private func speechEngine(_ settings: Settings) async throws -> SpeechEngine {
        enum Choice { case whisper(ModelLocation), parakeet(SpeechModel, AsrModelVersion) }
        let choice: Choice
        let model = SpeechModel.chosen(settings)
        if let custom = settings.modelFolder, !custom.isEmpty {
            guard let location = Self.findModel(settings) else {
                throw TranscribeError(description: "modelFolder in settings.json is not a WhisperKit model folder: \(custom)")
            }
            choice = .whisper(location)
        } else {
            switch model.kind {
            case .whisper(let variant):
                if let location = SpeechModel.whisper(variant) {
                    choice = .whisper(location)
                } else if settings.transcriptionModel != nil {
                    try await ModelDownloads.shared.ensure(model)
                    guard let location = SpeechModel.whisper(variant) else {
                        throw TranscribeError(description: "\(model.title) was downloaded but is not where it should be")
                    }
                    choice = .whisper(location)
                } else if let location = Self.findModel(settings) {
                    choice = .whisper(location)  // no choice made: any Whisper model on disk
                } else {
                    throw TranscribeError(description: "no speech model on disk: choose one in the menu (Transcription Model), or download Whisper in MacWhisper")
                }
            case .parakeet(let version):
                try await ModelDownloads.shared.ensure(model)
                choice = .parakeet(model, version)
            }
        }
        let key: String
        switch choice {
        case .whisper(let location): key = location.folder.path
        case .parakeet(let model, _): key = model.id
        }
        if let engine, loaded == key { return engine }
        await unload()
        let started = Date()
        let engine: SpeechEngine
        switch choice {
        case .whisper(let location): engine = try await WhisperEngine(location)
        case .parakeet(let model, let version): engine = try await ParakeetEngine(model, version: version)
        }
        log("transcriber: loaded \(engine.name) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        self.engine = engine
        loaded = key
        return engine
    }

    /// Frees the model's memory (well over a gigabyte for Whisper); it is loaded again for
    /// the next call.
    func unload() async {
        guard let engine else { return }
        await engine.unload()
        self.engine = nil
        loaded = nil
        log("transcriber: model unloaded")
    }

    // MARK: A call

    /// Finishes a call's folder: audio.m4a if the tracks are still apart, then the
    /// transcript. The result, good or bad, is in meta.json.
    func process(_ directory: URL, settings: Settings) async {
        guard var meta = CallStore.read(directory) else { return }
        do {
            if !CallStore.has(CallStore.audio, in: directory) {
                try CallStore.mixdown(directory, keepRaw: settings.keepRawTracks)
            }
            meta.status = .transcribing
            meta.error = nil
            CallStore.write(meta, to: directory)

            let started = Date()
            var transcript = try await transcribe(audio: directory.appendingPathComponent(CallStore.audio), settings: settings)
            // the others' names and the shared screen, when the browser extension saw the call
            BrowserContext.apply(to: &transcript, meta: &meta, in: directory)
            meta.language = transcript.language
            meta.model = transcript.model
            if meta.duration == nil { meta.duration = transcript.duration }
            // the language model reads it next (a call filed already stays where it is)
            if settings.summarize, meta.filing == nil || meta.filing == .failed { meta.filing = .pending }
            try CallStore.write(transcript, named: CallStore.transcriptData, to: directory)
            try Data(Self.markdown(meta, transcript).utf8)
                .write(to: directory.appendingPathComponent(CallStore.transcriptText), options: .atomic)
            meta.status = .transcribed
            CallStore.write(meta, to: directory)
            log("transcriber: \(meta.id): \(transcript.segments.count) segments from \(clock(transcript.duration)) of audio in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        } catch {
            meta.status = .failed
            meta.error = "\(error)"
            CallStore.write(meta, to: directory)
            log("transcriber: \(meta.id) failed: \(error)")
        }
    }

    func transcribe(audio: URL, settings: Settings) async throws -> Transcript {
        let engine = try await speechEngine(settings)
        let analysis = try Self.analyze(audio)
        let speakers = ["me", "others"]
        var blocks: [Block] = []
        for (index, channel) in analysis.channels.prefix(speakers.count).enumerated() {
            blocks += Self.blocks(channel.regions).map { Block(channel: index, start: $0.start, end: $0.end) }
            if channel.gain >= Levels.least {
                log("transcriber: the \(index == 0 ? "microphone" : "system") channel is quiet, amplified by \(Int(channel.gain.rounded())) dB")
            }
        }
        blocks.sort { $0.start < $1.start }

        // one language for the call; a model that does not tell (Parakeet) finds it as it goes
        var language: String? = settings.language.lowercased()
        if language?.isEmpty != false || language == "auto" {
            language = await detectLanguage(engine, audio, blocks, gains: analysis.channels.map(\.gain))
        }

        var segments: [TranscriptSegment] = []
        var faint = 0, doubted = 0, retried = 0
        for block in blocks {
            var samples = try AudioProcessor.loadAudioAsFloatArray(
                fromPath: audio.path, channelMode: .specificChannel(block.channel), startTime: block.start, endTime: block.end)
            guard samples.count >= WhisperKit.sampleRate / 4 else { continue }
            let count = samples.count
            let channel = analysis.channels[block.channel]
            samples.withUnsafeMutableBufferPointer { buffer in
                Levels.apply(channel.gain, to: buffer.baseAddress!, count: count)
                // the frames that are only the loudspeakers become silence
                let rate = Double(WhisperKit.sampleRate)
                var index = 0
                while index < count, !channel.echo.isEmpty {
                    let frame = Int((block.start + Double(index) / rate) / Self.frame)
                    let next = min(count, max(index + 1, Int((Double(frame + 1) * Self.frame - block.start) * rate)))
                    if frame < channel.echo.count, channel.echo[frame] {
                        for sample in index..<next { buffer[sample] = 0 }
                    }
                    index = next
                }
            }
            var heard = try await engine.transcribe(samples, language: language, insist: false)
            // a stretch of plain speech that gave no words is read once more (Whisper's first
            // word can seem too unlikely at every temperature)
            if engine is WhisperEngine, heard.allSatisfy({ Self.clean($0.text).isEmpty }), channel.spoken(block.start, block.end) >= 1.5 {
                heard = try await engine.transcribe(samples, language: language, insist: true)
                retried += 1
            }
            for segment in heard {
                let text = Self.clean(segment.text)
                let start = Self.hundredths(block.start + segment.start)
                let end = Self.hundredths(min(block.end, block.start + segment.end))
                if ProcessInfo.processInfo.environment["AGENTIC_CONTEXT_DEBUG"] != nil {
                    log(String(format: "debug: %@ block %.1f-%.1f seg %.1f-%.1f %@ peak %.1f spoken %.2f: %@",
                               speakers[block.channel], block.start, block.end, segment.start, segment.end, segment.scores,
                               channel.peak(start, end) - (channel.speech ?? 0), channel.spoken(start, end), text))
                }
                guard !text.isEmpty, !Self.isHallucination(text) else { continue }
                // words over a sound far quieter than this side's speech
                if let speech = channel.speech, channel.peak(start, end) < speech - Self.fainter {
                    faint += 1
                    continue
                }
                // the model's own doubt (Whisper: a mean log probability under -1, for the
                // whole window) is noise read as words, unless the segment holds a second of speech
                if segment.doubtful, channel.spoken(start, end) < 1 {
                    doubted += 1
                    continue
                }
                segments.append(TranscriptSegment(speaker: speakers[block.channel], start: start, end: max(start, end), text: text))
            }
        }
        if faint + doubted > 0 {
            log("transcriber: left out \(faint) segments over sounds too faint to be speech and \(doubted) the model doubted")
        }
        if retried > 0 { log("transcriber: \(retried) stretches of speech gave no words and were read again") }
        // only when the microphone hears the loudspeakers: with headphones, the same words on
        // both sides are a conversation ("Yes, the URL." after "…the URL")
        if analysis.channels.first?.echo.contains(true) == true {
            let heard = segments.count
            segments = Self.withoutEcho(segments)
            if segments.count < heard {
                log("transcriber: dropped \(heard - segments.count) microphone segments that repeat the other side (the loudspeakers' echo)")
            }
        }
        segments.sort { ($0.start, $0.speaker) < ($1.start, $1.speaker) }
        let spoken = language ?? languageOf(segments.map(\.text)) ?? "unknown"
        return Transcript(language: spoken, model: engine.name, duration: analysis.duration, segments: segments)
    }

    /// One language for the whole call, voted by its three longest stretches of speech; nil
    /// when the model does not tell.
    private func detectLanguage(_ engine: SpeechEngine, _ audio: URL, _ blocks: [Block], gains: [Float]) async -> String? {
        guard engine is WhisperEngine else { return nil }
        var votes: [String: Double] = [:]
        for block in blocks.sorted(by: { $0.length > $1.length }).prefix(3) where block.length >= 1.5 {
            guard var samples = try? AudioProcessor.loadAudioAsFloatArray(
                fromPath: audio.path, channelMode: .specificChannel(block.channel),
                startTime: block.start, endTime: min(block.end, block.start + 30)), !samples.isEmpty
            else { continue }
            let count = samples.count
            samples.withUnsafeMutableBufferPointer { Levels.apply(gains[block.channel], to: $0.baseAddress!, count: count) }
            guard let detected = await engine.language(of: samples) else { continue }
            votes[detected, default: 0] += min(block.length, 30)
        }
        return votes.max { $0.value < $1.value }?.key
    }

    // MARK: Where the speech is

    struct Block {
        let channel: Int
        let start: Double
        let end: Double
        var length: Double { end - start }
    }

    private static let frame = Levels.frame

    /// What one channel holds: where its speech is, how much to amplify it and, for the
    /// microphone, which frames are only the loudspeakers playing the other side.
    struct Channel {
        var regions: [(start: Double, end: Double)]
        var gain: Float
        var echo: [Bool] = []
        /// The voice band's level, frame by frame, and how loud this channel's speech is in
        /// it (the 90th percentile of its speech frames): what a segment is held against.
        var levels: [Float] = []
        var speech: Float?

        /// The loudest frame from `start` to `end`, half a second either side: Whisper's
        /// times are that loose.
        func peak(_ start: Double, _ end: Double) -> Float {
            let first = max(0, Int((start - 0.5) / Levels.frame))
            let last = min(levels.count, Int((end + 0.5) / Levels.frame) + 1)
            return first < last ? levels[first..<last].max() ?? -200 : -200
        }

        /// The seconds from `start` to `end` as loud as this channel's speech.
        func spoken(_ start: Double, _ end: Double) -> Double {
            guard let speech else { return 0 }
            let first = max(0, Int(start / Levels.frame))
            let last = min(levels.count, Int(end / Levels.frame) + 1)
            guard first < last else { return 0 }
            return Double(levels[first..<last].filter { $0 > speech - Transcriber.fainter }.count) * Levels.frame
        }
    }

    /// A segment whose loudest moment is this many dB below the channel's speech is not
    /// speech: it is Whisper writing words ("Thank you.") over a breath, a key or the room.
    static let fainter: Float = 18

    /// Each channel's stretches of speech and its gain. Whisper invents text for silence,
    /// and in a call each side is silent about half of the time, so only these stretches
    /// are given to it.
    static func analyze(_ url: URL) throws -> (duration: Double, channels: [Channel]) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let size = max(1, Int(format.sampleRate * frame))
        let capacity = AVAudioFrameCount(size * 400)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity), let data = buffer.floatChannelData else {
            throw TranscribeError(description: "could not read \(url.lastPathComponent)")
        }
        let channels = Int(format.channelCount)
        var whole = [[Float]](repeating: [], count: channels) // the full spectrum: for the gain
        var voice = [[Float]](repeating: [], count: channels) // the voice band: for finding speech
        let bands = (0..<channels).map { _ in VoiceBand(sampleRate: format.sampleRate) }
        var filtered = [Float](repeating: 0, count: Int(capacity))
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(capacity), file.length - file.framePosition)))
            let count = Int(buffer.frameLength)
            if count == 0 { break }
            for channel in 0..<channels {
                Levels.append(data[channel], count: count, frameSize: size, to: &whole[channel])
                bands[channel].filter(data[channel], count: count, into: &filtered)
                Levels.append(filtered, count: count, frameSize: size, to: &voice[channel])
            }
        }
        let duration = Double(file.length) / format.sampleRate
        // channel 0 is the microphone, channel 1 what the Mac played
        let echo = channels > 1 ? Self.echo(microphone: voice[0], system: voice[1]) : []
        if echo.contains(true) {
            let seconds = Double(echo.filter { $0 }.count) * frame
            log("transcriber: the microphone hears the loudspeakers: \(clock(seconds)) of it is the other side's sound and is left out")
        }
        return (duration, (0..<channels).map { channel in
            let mask = channel == 0 ? echo : []
            let found = regions(voice[channel], duration: duration, excluding: mask)
            // the gain comes from the frames that are speech, not from the whole track
            var speech: [Float] = []
            var voiced: [Float] = [] // the voice band of the frames above the floor
            let limit = threshold(voice[channel])
            for region in found {
                let frames = Int(region.start / frame)..<min(whole[channel].count, Int(region.end / frame))
                for index in frames where !(index < mask.count && mask[index]) {
                    speech.append(whole[channel][index])
                    if index < voice[channel].count, voice[channel][index] > limit { voiced.append(voice[channel][index]) }
                }
            }
            voiced.sort()
            return Channel(regions: found, gain: Levels.gain(speech), echo: mask, levels: voice[channel],
                           speech: voiced.count >= 20 ? voiced[voiced.count * 90 / 100] : nil)
        })
    }

    /// The microphone's frames that hold nothing but the loudspeakers. Without headphones
    /// the microphone hears the other side from the speakers, often louder than the person
    /// sitting at the Mac, and Whisper would write those words down a second time as "me",
    /// garbled. What the Mac played is known exactly (the other channel), so: while it
    /// plays, the microphone's level follows it at a steady distance (how loud the
    /// speakers reach the microphone), and a frame is the echo unless it rises above that.
    /// With headphones the microphone does not follow the system at all, and nothing is
    /// marked.
    static func echo(microphone: [Float], system: [Float]) -> [Bool] {
        let count = min(microphone.count, system.count)
        var frames = [Bool](repeating: false, count: microphone.count)
        guard count > 0 else { return frames }
        // the loudest the Mac played in the last 300 ms: the playback's delay and the room's tail
        var played = [Float](repeating: -200, count: count)
        for index in 0..<count { played[index] = system[max(0, index - 10)...index].max() ?? -200 }
        let playing = (0..<count).filter { system[$0] > -60 }
        guard playing.count >= 30 else { return frames }

        let heard = playing.map { microphone[$0] }.sorted()
        let quiet = microphone.sorted()[microphone.count / 10]
        // the microphone is no louder while the Mac plays than in silence: headphones
        guard heard[heard.count / 2] - quiet >= 6 else { return frames }

        let distances = playing.map { microphone[$0] - played[$0] }.sorted()
        let reach = distances[distances.count * 85 / 100]
        for index in 0..<count where played[index] > -60 {
            frames[index] = microphone[index] < played[index] + reach + 5
        }
        return frames
    }

    /// 9 dB above the channel's own floor (its quietest tenth) in the voice band.
    static func threshold(_ levels: [Float]) -> Float {
        guard !levels.isEmpty else { return -72 }
        let sorted = levels.sorted()
        let floor = min(max(sorted[sorted.count / 10], -100), -45)
        return max(floor + 9, -72)
    }

    /// Frames whose voice band is above the threshold, joined over short pauses and padded.
    static func regions(_ levels: [Float], duration: Double, excluding echo: [Bool] = []) -> [(start: Double, end: Double)] {
        guard !levels.isEmpty else { return [] }
        let threshold = threshold(levels)

        var runs: [(first: Int, end: Int)] = []
        var first: Int?
        for (index, level) in levels.enumerated() {
            if level > threshold, !(index < echo.count && echo[index]) {
                if first == nil { first = index }
            } else if let begun = first {
                if index - begun >= 3 { runs.append((begun, index)) } // shorter is a click or a key
                first = nil
            }
        }
        if let begun = first, levels.count - begun >= 3 { runs.append((begun, levels.count)) }

        var joined: [(first: Int, end: Int)] = []
        let pause = Int(0.9 / frame)
        for run in runs {
            if let last = joined.last, run.first - last.end <= pause {
                joined[joined.count - 1].end = run.end
            } else {
                joined.append(run)
            }
        }
        let pad = 0.35
        return joined.filter { Double($0.end - $0.first) * frame >= 0.25 }.map {
            (max(0, Double($0.first) * frame - pad), min(duration, Double($0.end) * frame + pad))
        }
    }

    /// Stretches packed into pieces of at most 28 seconds, one Whisper window each, so the
    /// times inside a piece are reliable. A longer unbroken stretch stays whole.
    static func blocks(_ regions: [(start: Double, end: Double)]) -> [(start: Double, end: Double)] {
        var blocks: [(start: Double, end: Double)] = []
        for region in regions {
            if let last = blocks.last, region.start - last.end <= 2.5, region.end - last.start <= 28 {
                blocks[blocks.count - 1].end = max(last.end, region.end)
            } else {
                blocks.append(region)
            }
        }
        return blocks
    }

    // MARK: The text

    private static func hundredths(_ seconds: Double) -> Double { (seconds * 100).rounded() / 100 }

    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func words(_ text: String) -> [String] {
        let letters = String(text.lowercased().map { character -> Character in
            character.isLetter || character.isNumber ? character : " "
        })
        return letters.split(separator: " ").map { String($0) }
    }

    /// What Whisper says when it hears nothing: credits it learned from subtitles.
    static func isHallucination(_ text: String) -> Bool {
        let normalized = words(text).joined(separator: " ")
        if normalized.isEmpty { return true }
        // a sound described, not words said: "ТЕЛЕФОННЫЙ ЗВОНОК", "[музыка]", "(смех)"; or a
        // lone letter, which is what a click becomes
        let letters = text.filter(\.isLetter)
        if letters.count < 2, !text.contains(where: \.isNumber) { return true }
        if letters.count >= 4, letters == letters.uppercased(), letters != letters.lowercased() { return true }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for (open, close) in [("[", "]"), ("(", ")"), ("*", "*")] where trimmed.hasPrefix(open) && trimmed.hasSuffix(close) && trimmed.count > 2 {
            return true
        }
        let markers = [
            "dimatorzok", "субтитры сделал", "субтитры создавал", "субтитры делал", "редактор субтитров",
            "корректор субтитров", "amara org", "subtitles by",
        ]
        if markers.contains(where: { normalized.contains($0) }) { return true }
        let whole: Set = [
            "продолжение следует", "спасибо за просмотр", "подписывайтесь на канал",
            "thanks for watching", "thank you for watching",
        ]
        return whole.contains(normalized)
    }

    /// Without headphones the microphone also hears the loudspeakers, and what the others
    /// said comes back as "me". A microphone segment whose words are mostly the ones the
    /// others said at that moment is dropped.
    static func withoutEcho(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let others = segments.filter { $0.speaker == "others" }
        guard !others.isEmpty else { return segments }
        return segments.filter { segment -> Bool in
            guard segment.speaker == "me" else { return true }
            let mine = words(segment.text)
            guard !mine.isEmpty else { return true }
            var theirs = Set<String>()
            for other in others where other.start < segment.end + 1.5 && other.end > segment.start - 1.5 {
                theirs.formUnion(words(other.text))
            }
            guard !theirs.isEmpty else { return true }
            let shared = mine.filter { theirs.contains($0) }.count
            return Double(shared) / Double(mine.count) < 0.6
        }
    }

    /// transcript.md: a heading, a few facts, the summary when there is one, then the
    /// conversation in turns.
    static func markdown(_ meta: CallMeta, _ transcript: Transcript) -> String {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_GB")
        date.dateFormat = "d MMMM yyyy, HH:mm"
        let when = date.string(from: meta.started)
        var lines: [String]
        if let title = meta.title {
            lines = ["# \(title)", "", "- When: \(when)\(meta.app.map { ", \($0.name)" } ?? "")"]
        } else {
            lines = ["# \(meta.app.map { "Call in \($0.name)" } ?? "Recording"), \(when)", ""]
        }
        if let project = meta.project { lines.append("- Project: \(project)") }
        if let participants = meta.participants, !participants.isEmpty {
            lines.append("- With: \(participants.joined(separator: ", "))\(meta.meeting.map { " (\($0))" } ?? "")")
        }
        lines += [
            "- Duration: \(clock(meta.duration ?? transcript.duration))",
            "- Language: \(transcript.language)",
            "- Model: \(transcript.model)",
            "- Audio: \(CallStore.audio) (left: me, right: others)",
        ]
        if let tags = meta.tags, !tags.isEmpty { lines.append("- Tags: \(tags.joined(separator: ", "))") }
        lines.append("")
        if let summary = meta.summary {
            lines += ["## Summary", "", summary, "", "## Transcript", ""]
        }
        if transcript.segments.isEmpty { lines.append("No speech was found in this recording.") }
        // a shared screen's picture where it was shown, before the words said over it
        var shots = (transcript.shots ?? []).sorted { $0.at < $1.at }[...]
        func picture(_ shot: TranscriptShot) {
            lines.append("![Screen\(shot.presenter.map { " shared by \($0)" } ?? ""), \(clock(shot.at))](\(shot.file))")
            lines.append("")
        }
        for turn in turns(transcript.segments) {
            while let shot = shots.first, shot.at <= turn.start {
                picture(shot)
                shots.removeFirst()
            }
            lines.append("**[\(clock(turn.start))] \(turn.label):** \(turn.text)")
            lines.append("")
        }
        shots.forEach(picture)
        return lines.joined(separator: "\n")
    }

    /// Segments joined into turns: one speaker's segments that follow each other closely.
    static func turns(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        var turns: [TranscriptSegment] = []
        for segment in segments {
            if let current = turns.last, current.speaker == segment.speaker, current.name == segment.name,
               segment.start - current.end < 2, current.text.count < 700 {
                turns[turns.count - 1].text += " " + segment.text
                turns[turns.count - 1].end = segment.end
            } else {
                turns.append(segment)
            }
        }
        return turns
    }
}
