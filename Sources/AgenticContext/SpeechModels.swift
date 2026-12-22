import FluidAudio
import Foundation
import NaturalLanguage
import WhisperKit

/// A speech-to-text model the app can transcribe with. All of them run on this Mac, on Core
/// ML: OpenAI's Whisper in three sizes (WhisperKit), NVIDIA's Parakeet (FluidAudio).
struct SpeechModel: Equatable {
    enum Kind: Equatable {
        /// A WhisperKit model, by its folder's name in argmaxinc/whisperkit-coreml.
        case whisper(String)
        case parakeet(AsrModelVersion)
    }

    /// settings.json's transcriptionModel.
    let id: String
    let title: String
    /// What it is good for and how big it is, under its title in the menu.
    let note: String
    let kind: Kind

    static let all = [
        SpeechModel(id: "whisper-large-v3-turbo", title: "Whisper large-v3 turbo",
                    note: "99 languages · 1.6 GB", kind: .whisper("openai_whisper-large-v3-v20240930")),
        SpeechModel(id: "whisper-large-v3", title: "Whisper large-v3",
                    note: "99 languages, slower · 3.1 GB", kind: .whisper("openai_whisper-large-v3")),
        SpeechModel(id: "whisper-small", title: "Whisper small",
                    note: "99 languages, fast, less accurate · 0.5 GB", kind: .whisper("openai_whisper-small")),
        SpeechModel(id: "parakeet-v3", title: "Parakeet TDT v3",
                    note: "25 European languages, fast · 0.5 GB", kind: .parakeet(.v3)),
        SpeechModel(id: "parakeet-ultra", title: "Parakeet Ultra",
                    note: "25 European languages, more accurate · 0.6 GB", kind: .parakeet(.ultra)),
        SpeechModel(id: "parakeet-v2", title: "Parakeet TDT v2",
                    note: "English only · 0.5 GB", kind: .parakeet(.v2)),
    ]

    /// Without a choice: Whisper's turbo, or the Whisper model MacWhisper has.
    static let standard = all[0]

    static func named(_ id: String?) -> SpeechModel? {
        all.first { $0.id == id }
    }

    /// The one settings.json names, or the standard one.
    static func chosen(_ settings: Settings) -> SpeechModel {
        named(settings.transcriptionModel) ?? standard
    }

    /// With no choice made and the standard model not here: the Whisper model found on disk
    /// (MacWhisper's) that calls are transcribed with, by its folder's name.
    static func found(_ settings: Settings) -> String? {
        guard settings.transcriptionModel == nil, settings.modelFolder?.isEmpty ?? true, !standard.isOnDisk else { return nil }
        return Transcriber.findModel(settings)?.name
    }

    /// After its note in the lists: here, coming, or not here (choosing it downloads it).
    var whereabouts: String {
        if ModelProgress.shared.isDownloading(self) { return "downloading…" }
        return isOnDisk ? "on this Mac" : "not downloaded"
    }

    // MARK: On disk

    /// Our own models: Whisper's under models/argmaxinc/whisperkit-coreml/, Parakeet's in a
    /// folder each.
    static var folder: URL { Paths.home.appendingPathComponent("Models", isDirectory: true) }

    /// Where its files are, when they are all there.
    var isOnDisk: Bool {
        switch kind {
        case .whisper(let variant): return Self.whisper(variant) != nil
        case .parakeet(let version): return AsrModels.modelsExist(at: parakeetDirectory, version: version)
        }
    }

    /// A WhisperKit model folder of this name, ours or MacWhisper's.
    static func whisper(_ variant: String) -> ModelLocation? {
        for base in Transcriber.whisperBases {
            let folder = base.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(variant)", isDirectory: true)
            if isWhisperModel(folder) { return ModelLocation(folder: folder, tokenizers: base) }
        }
        return nil
    }

    /// The WhisperKit model in a folder chosen by hand: the folder itself, or one inside it (a
    /// download of argmaxinc/whisperkit-coreml keeps it a folder or two down); of several, the
    /// best (Transcriber.preferredWhisper).
    static func whisperModel(in folder: URL) -> URL? {
        if isWhisperModel(folder) { return folder }
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return nil }
        var found: [URL] = []
        while let url = walk.nextObject() as? URL {
            // a model's parts are folders too: no model is inside them, nor inside a model
            if url.pathExtension == "mlmodelc" || walk.level > 5 {
                walk.skipDescendants()
                continue
            }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true, isWhisperModel(url) {
                found.append(url)
                walk.skipDescendants()
            }
        }
        let rank = { (url: URL) in Transcriber.preferredWhisper.firstIndex(of: url.lastPathComponent) ?? Int.max }
        return found.min { (rank($0), $0.lastPathComponent) < (rank($1), $1.lastPathComponent) }
    }

    /// Whether a WhisperKit model folder has all its parts. A download under way has some:
    /// each file comes in whole (it is downloaded beside and moved in), the folders at once.
    static func isWhisperModel(_ folder: URL) -> Bool {
        ["AudioEncoder.mlmodelc/weights/weight.bin", "AudioEncoder.mlmodelc/coremldata.bin",
         "MelSpectrogram.mlmodelc/coremldata.bin", "TextDecoder.mlmodelc/weights/weight.bin",
         "TextDecoder.mlmodelc/coremldata.bin", "config.json", "generation_config.json"]
            .allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    /// FluidAudio keeps a version's files in a folder named after its repository, beside the
    /// folder it is given.
    var parakeetDirectory: URL { Self.folder.appendingPathComponent(id, isDirectory: true) }
}

/// Downloads a model once, however many ask for it, and says how far along it is (the
/// menu's status line reads it).
actor ModelDownloads {
    static let shared = ModelDownloads()

    private var running: [String: Task<Void, Error>] = [:]

    /// The model's files, downloaded when they are not on disk.
    func ensure(_ model: SpeechModel) async throws {
        if model.isOnDisk { return }
        if let task = running[model.id] { return try await task.value }
        let task = Task {
            defer { ModelProgress.shared.set(model, nil) }
            ModelProgress.shared.set(model, 0)
            log("models: downloading \(model.title)")
            let started = Date()
            switch model.kind {
            case .whisper(let variant):
                try FileManager.default.createDirectory(at: SpeechModel.folder, withIntermediateDirectories: true)
                _ = try await WhisperKit.download(variant: variant, downloadBase: SpeechModel.folder) { progress in
                    ModelProgress.shared.set(model, progress.fractionCompleted)
                }
            case .parakeet(let version):
                try FileManager.default.createDirectory(at: SpeechModel.folder, withIntermediateDirectories: true)
                _ = try await AsrModels.download(to: model.parakeetDirectory, version: version) { progress in
                    ModelProgress.shared.set(model, progress.fractionCompleted)
                }
            }
            log("models: \(model.title) downloaded in \(Int(Date().timeIntervalSince(started))) s")
        }
        running[model.id] = task
        defer { running[model.id] = nil }
        do {
            try await task.value
        } catch {
            log("models: \(model.title) could not be downloaded (\(error))")
            throw error
        }
    }
}

/// How far along the downloads are, read from the main thread without waiting.
final class ModelProgress: @unchecked Sendable {
    static let shared = ModelProgress()
    private let lock = NSLock()
    private var fractions: [String: (title: String, fraction: Double)] = [:]

    func set(_ model: SpeechModel, _ fraction: Double?) {
        lock.withLock { fractions[model.id] = fraction.map { (model.title, $0) } }
    }

    /// "Downloading Parakeet TDT v3: 42%…", or nil.
    var status: String? {
        lock.withLock {
            fractions.values.first.map { "Downloading \($0.title): \(Int(($0.fraction * 100).rounded()))%…" }
        }
    }

    /// 0...1 while the model is being downloaded, else nil.
    func fraction(_ model: SpeechModel) -> Double? {
        lock.withLock { fractions[model.id]?.fraction }
    }

    func isDownloading(_ model: SpeechModel) -> Bool { fraction(model) != nil }
}

// MARK: Engines

/// What a model heard in one piece of one channel; the times are from the piece's start.
struct Heard {
    var start: Double
    var end: Double
    var text: String
    /// The model doubts its own words (Whisper: a mean log probability under -1).
    var doubtful: Bool
    /// The model's own scores, for AGENTIC_CONTEXT_DEBUG.
    var scores: String
}

/// A loaded model: pieces of speech in, timed text out.
protocol SpeechEngine: AnyObject {
    /// The model's name, as transcript.json and meta.json keep it.
    var name: String { get }
    /// The language of a piece of speech, or nil when the model does not tell (it finds the
    /// language itself as it goes).
    func language(of samples: [Float]) async -> String?
    /// 16 kHz mono samples. `insist`: the piece is plain speech that gave no words.
    func transcribe(_ samples: [Float], language: String?, insist: Bool) async throws -> [Heard]
    func unload() async
}

/// Whisper (WhisperKit). It writes words over silence and noise, so the transcriber gives
/// it only stretches of speech and checks what comes back.
final class WhisperEngine: SpeechEngine {
    let name: String
    private let pipe: WhisperKit

    init(_ model: ModelLocation) async throws {
        let config = WhisperKitConfig(
            modelFolder: model.folder.path,
            tokenizerFolder: model.tokenizers,
            verbose: false,
            logLevel: .error,
            prewarm: false,
            load: true,
            download: false
        )
        pipe = try await WhisperKit(config)
        name = model.name
    }

    func language(of samples: [Float]) async -> String? {
        try? await pipe.detectLangauge(audioArray: samples).language
    }

    func transcribe(_ samples: [Float], language: String?, insist: Bool) async throws -> [Heard] {
        var options = DecodingOptions(
            task: .transcribe,
            language: language,
            temperature: 0,
            temperatureFallbackCount: 3,
            usePrefillPrompt: true,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            suppressBlank: true
        )
        // now and then Whisper gives no words for a stretch of plain speech: its first word
        // seemed too unlikely, at every temperature. Asked again, without that check.
        if insist { options.firstTokenLogProbThreshold = nil }
        let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
        return results.flatMap(\.segments).map { segment in
            Heard(start: Double(max(0, segment.start)), end: Double(segment.end), text: segment.text,
                  doubtful: segment.avgLogprob < -1,
                  scores: String(format: "logprob %.2f nospeech %.2f compression %.2f",
                                 segment.avgLogprob, segment.noSpeechProb, segment.compressionRatio))
        }
    }

    func unload() async {
        await pipe.unloadModels()
    }
}

/// NVIDIA's Parakeet TDT (FluidAudio): a transducer, which seldom writes words that were
/// not said. It gives a time for every token; the transcript gets sentences.
final class ParakeetEngine: SpeechEngine {
    let name: String
    private let manager: AsrManager

    init(_ model: SpeechModel, version: AsrModelVersion) async throws {
        let models = try await AsrModels.load(from: model.parakeetDirectory, version: version)
        manager = AsrManager(config: .default, models: models)
        name = model.id
    }

    func language(of samples: [Float]) async -> String? { nil }

    func transcribe(_ samples: [Float], language: String?, insist: Bool) async throws -> [Heard] {
        var state = TdtDecoderState.make()
        let hint = language.flatMap { Language(rawValue: $0) }
        let result = try await manager.transcribe(samples, decoderState: &state, language: hint)
        var ended = true  // a piece starts a sentence
        return Self.sentences(result).compactMap { sentence in
            var sentence = sentence
            sentence.text = Self.fluent(sentence.text)
            guard let first = sentence.text.first else { return nil }
            // a sentence made at a pause may start in lower case; after a full stop it should not
            if ended, first.isLowercase { sentence.text = first.uppercased() + sentence.text.dropFirst() }
            ended = sentence.text.last.map { ".?!…".contains($0) } ?? false
            return sentence
        }
    }

    /// Parakeet writes what was said word for word: "Uh she wanted to make some adjustments in
    /// in in in demo". Whisper, and people, leave out the hesitations: "uh", "um", "эм", and a
    /// word said again and again is said once.
    static func fluent(_ text: String) -> String {
        let fillers: Set<String> = ["uh", "um", "uhm", "umm", "erm", "er", "hmm", "э", "ээ", "эм", "эмм", "мм", "ммм"]
        func bare(_ word: Substring) -> String { word.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        var kept: [Substring] = []
        for word in text.split(separator: " ") {
            let core = bare(word)
            if fillers.contains(core) {
                // the punctuation a filler carried stays with the word before it
                if let mark = word.last, ".?!".contains(mark), let last = kept.popLast() {
                    kept.append(Substring(last.trimmingCharacters(in: .punctuationCharacters) + String(mark)))
                }
                continue
            }
            if let last = kept.last, !core.isEmpty, bare(last) == core, last.last.map({ !$0.isPunctuation }) ?? true {
                kept[kept.count - 1] = word
                continue
            }
            kept.append(word)
        }
        var result = kept.joined(separator: " ")
        if let first = result.first, first.isLowercase, let original = text.first, original.isUppercase {
            result = first.uppercased() + result.dropFirst()
        }
        return result
    }

    func unload() async {
        await manager.cleanup()
    }

    /// The words grouped into sentences: a sentence ends at its full stop, question or
    /// exclamation mark, at a pause of more than 0.8 s, or after 40 words.
    static func sentences(_ result: ASRResult) -> [Heard] {
        guard let tokens = result.tokenTimings, !tokens.isEmpty else {
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [Heard(start: 0, end: result.duration, text: text, doubtful: false,
                                              scores: String(format: "confidence %.2f", result.confidence))]
        }
        // (WhisperKit has a WordTiming of its own: FluidAudio's is read without its name)
        let all = buildWordTimings(from: tokens).map { (word: $0.word, start: $0.startTime, end: $0.endTime) }
        var sentences: [Heard] = []
        var words: [(word: String, start: Double, end: Double)] = []
        func flush() {
            guard let first = words.first, let last = words.last else { return }
            let confidences = tokens.filter { $0.startTime >= first.start && $0.endTime <= last.end }.map { $0.confidence }
            let confidence = confidences.isEmpty ? result.confidence : confidences.reduce(0, +) / Float(confidences.count)
            sentences.append(Heard(start: first.start, end: last.end, text: words.map { $0.word }.joined(separator: " "),
                                   doubtful: false, scores: String(format: "confidence %.2f", confidence)))
            words = []
        }
        for word in all {
            if let last = words.last, word.start - last.end > 0.8 { flush() }
            words.append(word)
            if let mark = word.word.last, ".?!…".contains(mark) || words.count >= 40 { flush() }
        }
        flush()
        return sentences
    }
}

/// The language of a transcript's text, for a model that does not say (Parakeet).
func languageOf(_ texts: [String]) -> String? {
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(texts.joined(separator: " "))
    return recognizer.dominantLanguage?.rawValue
}
