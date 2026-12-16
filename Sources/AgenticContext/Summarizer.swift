import Foundation

/// What the language model says about a call.
struct CallAnalysis: Codable {
    var title: String
    var summary: String
    var tags: [String]?
    var project: String?
    var confidence: Double?
    var alternatives: [String]?
    var newProject: String?
}

/// After the transcript: a language model gives the call a title, a summary and tags, and
/// says which project it belongs to. Sure enough, the call is filed there; not sure, it
/// waits in Calls/ for the user to choose (the app asks).
///
/// The model is the settings' (SummaryModels): through OpenRouter, the transcript's text
/// (not the audio) leaves the Mac for providers that do not keep or train on it; a local
/// server or Apple's on-device model keep it here.
actor Summarizer {
    /// Fewer words than this in a whole call (a test, "can you hear me?") and it is not
    /// filed and nobody is asked.
    static let fewestWords = 30
    /// What a cloud model reads at once (some four hours of talk); a longer call, or one
    /// longer than a small model's context, is read in parts first.
    static let longestTranscript = 600_000

    // MARK: A call

    /// Reads the call's transcript, writes what the model made of it into meta.json and
    /// transcript.md, and files the call when the model is sure of its project. Returns the
    /// call where it is now (its folder is renamed after its title), nil when there was
    /// nothing to do.
    func process(_ directory: URL, settings: Settings) async -> (directory: URL, meta: CallMeta)? {
        guard var meta = CallStore.read(directory), let transcript = CallStore.transcript(in: directory) else { return nil }
        let previous = meta.filing
        let words = transcript.segments.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        if transcript.segments.isEmpty {
            meta.filing = .skipped
            CallStore.write(meta, to: directory)
            log("summarizer: \(meta.id): no speech, nothing to file")
            return (directory, meta)
        }

        let projects = Projects.list()
        let started = Date()
        let analysis: CallAnalysis
        let model: String
        do {
            let client = try await SummaryModels.make(settings)
            model = client.name
            if #available(macOS 26.0, *), settings.summaryProvider == .apple {
                let code = Self.languageCode(settings.summaryLanguage, transcript)
                if !AppleModel.speaks(code) {
                    throw SummarizeError("Apple's model does not speak \(Self.languageName(code)): choose another summary model in Settings")
                }
            }
            analysis = try await read(meta, transcript, projects: projects, with: client, language: settings.summaryLanguage)
        } catch {
            meta.filing = .failed
            meta.summaryError = "\(error)"
            CallStore.write(meta, to: directory)
            log("summarizer: \(meta.id) failed: \(error)")
            return (directory, meta)
        }

        meta.title = CallStore.safeName(analysis.title, limit: 90)
        meta.summary = analysis.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        meta.tags = (analysis.tags ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(6).map { $0 }
        meta.summaryModel = model
        meta.summaryError = nil
        if meta.title?.isEmpty != false { meta.title = nil }

        // the model's answer against the projects that exist: a name it made up is a new one
        let matched = analysis.project.flatMap { Projects.named($0, in: projects) }
        var suggestions = ([matched?.name] + (analysis.alternatives ?? []).map { Projects.named($0, in: projects)?.name })
            .compactMap { $0 }
        var newProject = analysis.newProject.map { CallStore.safeName($0) }.flatMap { $0.isEmpty ? nil : $0 }
        if matched == nil, newProject == nil, let made = analysis.project, Projects.named(made, in: projects) == nil {
            newProject = CallStore.safeName(made)
        }
        if let name = newProject, let existing = Projects.named(name, in: projects) {
            suggestions.append(existing.name)
            newProject = nil
        }
        var seen = Set<String>()
        meta.suggestions = suggestions.filter { seen.insert($0).inserted }.prefix(3).map { $0 }
        meta.newProject = newProject
        meta.confidence = matched == nil ? 0 : min(1, max(0, analysis.confidence ?? 0))

        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        log("summarizer: \(meta.id): \"\(meta.title ?? "")\" in \(seconds) s; project \(matched?.name ?? "none") (\(String(format: "%.2f", meta.confidence ?? 0))), suggested \(meta.suggestions ?? []), new \(newProject ?? "none")")

        do {
            // read again (--summarize) after the user filed it: it stays where they put it
            let parent = directory.deletingLastPathComponent()
            if parent.deletingLastPathComponent().standardizedFileURL == Paths.projects.standardizedFileURL, previous != .auto {
                meta.filing = .chosen
                meta.project = parent.lastPathComponent
                return try CallStore.place(directory, meta, in: parent)
            }
            if let matched, (meta.confidence ?? 0) >= settings.fileConfidence, words >= Self.fewestWords {
                meta.filing = .auto
                meta.project = matched.name
                let placed = try CallStore.place(directory, meta, in: matched.directory)
                log("projects: \(placed.meta.id) filed in \(matched.name) (auto)")
                return placed
            }
            meta.filing = words < Self.fewestWords ? .skipped : .asking
            if meta.filing == .skipped { log("summarizer: \(meta.id): \(words) words, not filed") }
            return try CallStore.place(directory, meta, in: Paths.calls)
        } catch {
            log("summarizer: \(meta.id): could not move the call (\(error))")
            CallStore.write(meta, to: directory)
            CallStore.writeTranscriptText(meta, in: directory)
            return (directory, meta)
        }
    }

    /// The model reads the transcript; one too long for it (its context, or a cloud model's
    /// four hours) is read in parts first, and the model then reads its notes on them.
    private func read(_ meta: CallMeta, _ transcript: Transcript, projects: [Project], with model: SummaryModel,
                      language: String) async throws -> CallAnalysis {
        let text = Self.transcriptText(transcript)
        var budget = model.budget
        while true {
            do {
                if text.count <= budget {
                    return try await model.analyze(system: Self.instructions,
                                                   user: Self.prompt(meta, transcript, projects: projects, language: language, body: text))
                }
                let parts = Self.parts(text, budget: budget)
                log("summarizer: \(meta.id): \(text.count) characters, more than \(model.name) reads at once; read in \(parts.count) parts")
                var notes: [String] = []
                for (index, part) in parts.enumerated() {
                    let note = try await model.notes(system: Self.notesInstructions,
                                                     user: Self.notesPrompt(part, index: index, of: parts.count, language: Self.languageName(Self.languageCode(language, transcript))))
                    notes.append("Part \(index + 1) of \(parts.count):\n\(note)")
                }
                return try await model.analyze(system: Self.instructions,
                                               user: Self.prompt(meta, transcript, projects: projects, language: language,
                                                                 body: notes.joined(separator: "\n\n"), fromNotes: true))
            } catch let error as SummarizeError where error.tooLong && budget > 3_000 {
                budget /= 2
                log("summarizer: \(meta.id): too long for \(model.name) (\(error)); parts of \(budget) characters now")
            }
        }
    }

    // MARK: The prompt

    static let instructions = """
        You read the transcript of a call recorded on the user's Mac, and you title it, \
        summarize it and file it into one of the user's projects. "Me" is the user. The \
        others on the call are named when the meeting app said who spoke; "Others" is \
        someone else on it whose name is not known. The transcript is made by speech \
        recognition: names and some words come out wrong, so read them for what was meant. \
        Answer with one JSON object and nothing else.
        """

    static let notesInstructions = """
        You read one part of the transcript of a call recorded on the user's Mac. "Me" is the \
        user. The transcript is made by speech recognition: some words come out wrong, so read \
        them for what was meant. Write notes on this part only: what was discussed, what was \
        decided, who will do what, with the names, products, numbers and dates as they were said. \
        Plain text, no preamble.
        """

    static func notesPrompt(_ part: String, index: Int, of count: Int, language: String) -> String {
        "Part \(index + 1) of \(count) of the call:\n\n\(part)\n\nNotes on this part, at most 120 words, in \(language):"
    }

    /// The transcript as the model reads it: "[12:03] Nuno Carvalho: …", a turn a line.
    static func transcriptText(_ transcript: Transcript) -> String {
        Transcriber.turns(transcript.segments)
            .map { "[\(clock($0.start))] \($0.label): \($0.text)" }
            .joined(separator: "\n")
    }

    /// The transcript cut at turns into parts of at most `budget` characters (a longer turn
    /// is cut where it must).
    static func parts(_ text: String, budget: Int) -> [String] {
        var parts: [String] = []
        var current = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = Substring(line)
            while line.count > budget {
                if !current.isEmpty { parts.append(current); current = "" }
                parts.append(String(line.prefix(budget)))
                line = line.dropFirst(budget)
            }
            if current.count + line.count + 1 > budget, !current.isEmpty {
                parts.append(current)
                current = ""
            }
            current += (current.isEmpty ? "" : "\n") + line
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// The language titles and summaries are written in: the settings', else the call's.
    static func languageCode(_ setting: String, _ transcript: Transcript) -> String {
        let code = setting.lowercased()
        return code.isEmpty || code == "auto" ? transcript.language : code
    }

    /// "Russian": a model told "in the call's language" alone answers in English.
    static func languageName(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    static func prompt(_ meta: CallMeta, _ transcript: Transcript, projects: [Project], language: String,
                       body: String, fromNotes: Bool = false) -> String {
        var lines = ["The user's projects (the folders calls are filed in):"]
        if projects.isEmpty { lines.append("(none yet)") }
        for project in projects {
            var line = "- \"\(project.name)\""
            if let about = project.about {
                line += ": " + String(about.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(400))
            }
            let titles = project.calls.prefix(8).map { call in
                "\"\(call.title ?? call.id)\"" + (call.tags.map { $0.isEmpty ? "" : " (\($0.joined(separator: ", ")))" } ?? "")
            }
            if !titles.isEmpty { line += ". Calls filed in it: " + titles.joined(separator: "; ") }
            lines.append(line)
        }

        let date = DateFormatter()
        date.locale = Locale(identifier: "en_GB")
        date.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        lines += ["", "The call: \(meta.app.map { "in \($0.name), " } ?? "")\(date.string(from: meta.started)), \(clock(meta.duration ?? transcript.duration)) long."]
        if let participants = meta.participants, !participants.isEmpty {
            lines.append("With: \(participants.joined(separator: ", "))\(meta.meeting.map { " (as \($0) named them)" } ?? "").")
        }
        lines += ["", fromNotes ? "Notes on the call, part by part (it is too long to read at once):" : "Transcript:"]
        lines.append(body)

        let inLanguage = "in \(languageName(languageCode(language, transcript)))"
        lines += [
            "",
            "Return a JSON object with:",
            "- title: what the call was about, at most 8 words, \(inLanguage). Specific: the company, product, person or topic. Never generic (\"Call in Slack\", \"Meeting\", \"Discussion\").",
            "- summary: 2 to 4 sentences, \(inLanguage): what was discussed, what was decided, the next steps. Plain text.",
            "- tags: 2 to 5 short topic tags, \(inLanguage).",
            "- project: the project above this call belongs to, its name exactly as written; \"\" when none clearly fits.",
            "- confidence: 0 to 1, how sure you are of that project. 1: the call is plainly about it; under 0.5: a guess.",
            "- alternatives: up to 2 other projects above it could belong to, the likelier first; [] when none.",
            "- newProject: when no project above fits, a short name (1 to 4 words) for a new project this call would start; else \"\".",
        ]
        return lines.joined(separator: "\n")
    }

    /// The answer's shape. Plain strings ("" for none), not nullable ones: every provider's
    /// strict mode takes them.
    static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "title": ["type": "string"],
            "summary": ["type": "string"],
            "tags": ["type": "array", "items": ["type": "string"]],
            "project": ["type": "string"],
            "confidence": ["type": "number"],
            "alternatives": ["type": "array", "items": ["type": "string"]],
            "newProject": ["type": "string"],
        ],
        "required": ["title", "summary", "tags", "project", "confidence", "alternatives", "newProject"],
        "additionalProperties": false,
    ]
}

extension String {
    /// Without a reasoning model's <think>…</think>.
    var withoutThinking: String {
        replacingOccurrences(of: "<think>[\\s\\S]*?</think>", with: "", options: .regularExpression)
    }

    /// The first balanced {…} or […] in the text (strings inside are skipped over).
    func firstJSON(open: Character, close: Character) -> String? {
        guard let start = firstIndex(of: open) else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < endIndex {
            let character = self[index]
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
            } else if character == "\"" {
                inString = true
            } else if character == open {
                depth += 1
            } else if character == close {
                depth -= 1
                if depth == 0 { return String(self[start...index]) }
            }
            index = self.index(after: index)
        }
        return nil
    }
}
