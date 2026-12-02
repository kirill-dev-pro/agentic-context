import AVFoundation
import Accelerate
import WhisperKit

struct TranscriptSegment: Codable, Equatable {
    /// "me" (the microphone) or "others" (what the Mac played).
    var speaker: String
    var start: Double
    var end: Double
    var text: String
}

/// transcript.json.
struct Transcript: Codable {
    var language: String
    var model: String
    var duration: Double
    var segments: [TranscriptSegment]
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

/// Turns a call's audio.m4a into a transcript with Whisper, on this Mac (WhisperKit, Core
/// ML). The two channels are transcribed apart, so the text knows who spoke: the left one
/// is "me", the right one "others".
actor Transcriber {
    private var pipe: WhisperKit?
    private var loaded: ModelLocation?

    // MARK: The model

    /// The model to use: `modelFolder` from the settings, else one in our own Models
    /// folder, else one MacWhisper has downloaded. Nothing is downloaded here.
    static func findModel(_ settings: Settings) -> ModelLocation? {
        let files = FileManager.default
        func isModel(_ url: URL) -> Bool {
            files.fileExists(atPath: url.appendingPathComponent("AudioEncoder.mlmodelc").path)
        }
        let own = Paths.home.appendingPathComponent("Models", isDirectory: true)
        if let custom = settings.modelFolder, !custom.isEmpty {
            let folder = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
            guard isModel(folder) else { return nil }
            // <base>/models/argmaxinc/whisperkit-coreml/<model>: the tokenizer is under the same base
            let base = folder.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let hasTokenizers = files.fileExists(atPath: base.appendingPathComponent("models/openai").path)
            return ModelLocation(folder: folder, tokenizers: hasTokenizers ? base : own)
        }
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let bases = [own, support.appendingPathComponent("MacWhisper/models/whisperkit", isDirectory: true)]
        // large-v3-v20240930 is large-v3-turbo: close to large-v3 in quality, several times faster
        let preferred = [
            "openai_whisper-large-v3-v20240930", "openai_whisper-large-v3-v20240930_turbo",
            "openai_whisper-large-v3-v20240930_626MB", "openai_whisper-large-v3_turbo", "openai_whisper-large-v3",
            "openai_whisper-medium", "openai_whisper-small", "openai_whisper-base", "openai_whisper-tiny",
        ]
        for base in bases {
            let repository = base.appendingPathComponent("models/argmaxinc/whisperkit-coreml", isDirectory: true)
            let found = ((try? files.contentsOfDirectory(at: repository, includingPropertiesForKeys: nil)) ?? []).filter(isModel)
            let choice = preferred.lazy.compactMap { name in found.first { $0.lastPathComponent == name } }.first
                ?? found.sorted { $0.lastPathComponent < $1.lastPathComponent }.first
            if let choice { return ModelLocation(folder: choice, tokenizers: base) }
        }
        return nil
    }

    private func whisper(_ settings: Settings) async throws -> (WhisperKit, ModelLocation) {
        guard let model = Self.findModel(settings) else {
            throw TranscribeError(description: "no Whisper model found: download one in MacWhisper, or set modelFolder in settings.json to a WhisperKit model folder")
        }
        if let pipe, loaded?.folder == model.folder { return (pipe, model) }
        let started = Date()
        let config = WhisperKitConfig(
            modelFolder: model.folder.path,
            tokenizerFolder: model.tokenizers,
            verbose: false,
            logLevel: .error,
            prewarm: false,
            load: true,
            download: false
        )
        let pipe = try await WhisperKit(config)
        log("transcriber: loaded \(model.name) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        self.pipe = pipe
        loaded = model
        return (pipe, model)
    }

    /// Frees the model's memory (well over a gigabyte); it is loaded again for the next call.
    func unload() async {
        guard let pipe else { return }
        await pipe.unloadModels()
        self.pipe = nil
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
            let transcript = try await transcribe(audio: directory.appendingPathComponent(CallStore.audio), settings: settings)
            meta.language = transcript.language
            meta.model = transcript.model
            if meta.duration == nil { meta.duration = transcript.duration }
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
        let (pipe, model) = try await whisper(settings)
        let analysis = try Self.analyze(audio)
        let speakers = ["me", "others"]
        var blocks: [Block] = []
        for (channel, regions) in analysis.channels.prefix(speakers.count).enumerated() {
            blocks += Self.blocks(regions).map { Block(channel: channel, start: $0.start, end: $0.end) }
        }
        blocks.sort { $0.start < $1.start }

        var language = settings.language.lowercased()
        if language.isEmpty || language == "auto" { language = await detectLanguage(pipe, audio, blocks) }
        let options = DecodingOptions(
            task: .transcribe,
            language: language,
            temperature: 0,
            temperatureFallbackCount: 3,
            usePrefillPrompt: true,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            suppressBlank: true
        )

        var segments: [TranscriptSegment] = []
        for block in blocks {
            let samples = try AudioProcessor.loadAudioAsFloatArray(
                fromPath: audio.path, channelMode: .specificChannel(block.channel), startTime: block.start, endTime: block.end)
            guard samples.count >= WhisperKit.sampleRate / 4 else { continue }
            let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
            for segment in results.flatMap(\.segments) {
                let text = Self.clean(segment.text)
                guard !text.isEmpty, !Self.isHallucination(text) else { continue }
                let start = Self.hundredths(block.start + Double(max(0, segment.start)))
                let end = Self.hundredths(min(block.end, block.start + Double(segment.end)))
                segments.append(TranscriptSegment(speaker: speakers[block.channel], start: start, end: max(start, end), text: text))
            }
        }
        let heard = segments.count
        segments = Self.withoutEcho(segments).sorted { ($0.start, $0.speaker) < ($1.start, $1.speaker) }
        if segments.count < heard {
            log("transcriber: dropped \(heard - segments.count) microphone segments that repeat the other side (the loudspeakers' echo)")
        }
        return Transcript(language: language, model: model.name, duration: analysis.duration, segments: segments)
    }

    /// One language for the whole call, voted by its three longest stretches of speech.
    private func detectLanguage(_ pipe: WhisperKit, _ audio: URL, _ blocks: [Block]) async -> String {
        var votes: [String: Double] = [:]
        for block in blocks.sorted(by: { $0.length > $1.length }).prefix(3) where block.length >= 1.5 {
            guard let samples = try? AudioProcessor.loadAudioAsFloatArray(
                fromPath: audio.path, channelMode: .specificChannel(block.channel),
                startTime: block.start, endTime: min(block.end, block.start + 30)),
                let detected = try? await pipe.detectLangauge(audioArray: samples)
            else { continue }
            votes[detected.language, default: 0] += min(block.length, 30)
        }
        return votes.max { $0.value < $1.value }?.key ?? "en"
    }

    // MARK: Where the speech is

    struct Block {
        let channel: Int
        let start: Double
        let end: Double
        var length: Double { end - start }
    }

    private static let frame = 0.03

    /// Each channel's stretches of sound, from the loudness of 30 ms frames. Whisper invents
    /// text for silence, and in a call each side is silent about half of the time, so only
    /// these stretches are given to it.
    static func analyze(_ url: URL) throws -> (duration: Double, channels: [[(start: Double, end: Double)]]) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let size = max(1, Int(format.sampleRate * frame))
        let capacity = AVAudioFrameCount(size * 400)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity), let data = buffer.floatChannelData else {
            throw TranscribeError(description: "could not read \(url.lastPathComponent)")
        }
        var levels = [[Float]](repeating: [], count: Int(format.channelCount))
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(capacity), file.length - file.framePosition)))
            let count = Int(buffer.frameLength)
            if count == 0 { break }
            for channel in levels.indices {
                var offset = 0
                while offset + size <= count {
                    var rms: Float = 0
                    vDSP_rmsqv(data[channel] + offset, 1, &rms, vDSP_Length(size))
                    levels[channel].append(20 * log10(rms + 1e-9))
                    offset += size
                }
            }
        }
        let duration = Double(file.length) / format.sampleRate
        return (duration, levels.map { regions($0, duration: duration) })
    }

    /// Frames louder than the channel's own floor, joined over short pauses and padded.
    static func regions(_ levels: [Float], duration: Double) -> [(start: Double, end: Double)] {
        guard !levels.isEmpty else { return [] }
        let sorted = levels.sorted()
        let floor = min(max(sorted[sorted.count / 10], -90), -50)
        let threshold = max(floor + 10, -55)

        var runs: [(first: Int, end: Int)] = []
        var first: Int?
        for (index, level) in levels.enumerated() {
            if level > threshold {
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
            guard mine.count >= 2 else { return true }
            var theirs = Set<String>()
            for other in others where other.start < segment.end + 1.5 && other.end > segment.start - 1.5 {
                theirs.formUnion(words(other.text))
            }
            guard !theirs.isEmpty else { return true }
            let shared = mine.filter { theirs.contains($0) }.count
            return Double(shared) / Double(mine.count) < 0.6
        }
    }

    /// transcript.md: a heading, a few facts, then the conversation in turns.
    static func markdown(_ meta: CallMeta, _ transcript: Transcript) -> String {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_GB")
        date.dateFormat = "d MMMM yyyy, HH:mm"
        var lines = [
            "# \(meta.app.map { "Call in \($0.name)" } ?? "Recording"), \(date.string(from: meta.started))",
            "",
            "- Duration: \(clock(meta.duration ?? transcript.duration))",
            "- Language: \(transcript.language)",
            "- Model: \(transcript.model)",
            "- Audio: \(CallStore.audio) (left: me, right: others)",
            "",
        ]
        if transcript.segments.isEmpty { lines.append("No speech was found in this recording.") }

        var turn: TranscriptSegment?
        func flush() {
            guard let turn else { return }
            lines.append("**[\(clock(turn.start))] \(turn.speaker == "me" ? "Me" : "Others"):** \(turn.text)")
            lines.append("")
        }
        for segment in transcript.segments {
            if let current = turn, current.speaker == segment.speaker, segment.start - current.end < 2, current.text.count < 700 {
                turn?.text += " " + segment.text
                turn?.end = segment.end
            } else {
                flush()
                turn = segment
            }
        }
        flush()
        return lines.joined(separator: "\n")
    }
}
