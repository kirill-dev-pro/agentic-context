import Foundation
import FoundationModels

/// Where the language model that titles, summarizes and files a call runs.
enum SummaryProvider: String, Codable, CaseIterable {
    /// OpenRouter: a model in the cloud; the transcript's text leaves the Mac.
    case openrouter
    /// A server on this Mac (or the network) that speaks OpenAI's chat completions: oMLX,
    /// LM Studio, Ollama, llama.cpp. Nothing leaves the Mac.
    case local
    /// Apple's on-device model (Apple Intelligence, macOS 26 and later).
    case apple

    var title: String {
        switch self {
        case .openrouter: return "OpenRouter"
        case .local: return "Local server (oMLX, LM Studio, Ollama)"
        case .apple: return "Apple Intelligence (on this Mac)"
        }
    }
}

/// A language model that reads a call.
protocol SummaryModel {
    /// As meta.json keeps it: "anthropic/claude-haiku-5.5", "local: qwen3.8-27b".
    var name: String { get }
    /// How much of a transcript (characters) one request holds, with the instructions and
    /// the answer. A longer call is read in parts first (Summarizer).
    var budget: Int { get }
    /// The answer to the call's prompt, as JSON in the shape of Summarizer.schema.
    func analyze(system: String, user: String) async throws -> CallAnalysis
    /// Plain text: notes on part of a long call.
    func notes(system: String, user: String) async throws -> String
}

struct SummarizeError: Error, CustomStringConvertible {
    let description: String
    /// The request was longer than the model's context: read the call in smaller parts.
    var tooLong = false
    init(_ description: String, tooLong: Bool = false) {
        self.description = description
        self.tooLong = tooLong
    }
}

enum SummaryModels {
    /// The model the settings choose, ready to ask.
    static func make(_ settings: Settings) async throws -> SummaryModel {
        switch settings.summaryProvider {
        case .openrouter:
            guard let key = OpenRouter.apiKey else {
                throw SummarizeError("no OpenRouter API key: set it in Settings")
            }
            let model = settings.model.trimmingCharacters(in: .whitespaces)
            return ChatModel(endpoint: OpenRouter.endpoint, key: key, model: model.isEmpty ? Settings.defaultModel : model,
                             label: nil, openRouter: true, budget: Summarizer.longestTranscript)
        case .local:
            guard let server = await LocalServer.find(settings.localServer) else {
                throw SummarizeError(settings.localServer.isEmpty
                    ? "no local server answers (oMLX, LM Studio, Ollama): start one, or set its address in Settings"
                    : "no server answers at \(settings.localServer)")
            }
            var model = settings.localModel.trimmingCharacters(in: .whitespaces)
            if model.isEmpty {
                guard let best = try await LocalServer.models(server).first else {
                    throw SummarizeError("the local server at \(server.endpoint.absoluteString) has no language model")
                }
                model = best
            }
            // tokens to characters: some three a token in most languages
            let budget = max(4_000, (settings.localContext - 2_000) * 3)
            return ChatModel(endpoint: server.endpoint, key: server.key, model: model, label: "local: \(model)",
                             openRouter: false, budget: budget)
        case .apple:
            guard #available(macOS 26.0, *) else {
                throw SummarizeError("Apple Intelligence needs macOS 26 or later")
            }
            return try AppleModel()
        }
    }

    /// Whether calls can be summarized with these settings, in a few words: ("ready", "Claude
    /// Haiku through OpenRouter") or (not ready, what to do).
    static func check(_ settings: Settings) async -> (ready: Bool, detail: String) {
        guard settings.summarize else { return (false, "Off: calls are transcribed, not titled or filed") }
        switch settings.summaryProvider {
        case .openrouter:
            return OpenRouter.apiKey == nil
                ? (false, "No OpenRouter key")
                : (true, "\(settings.model) through OpenRouter")
        case .local:
            guard let server = await LocalServer.find(settings.localServer) else {
                return (false, settings.localServer.isEmpty
                    ? "No local server answers: start oMLX, LM Studio or Ollama"
                    : "No server answers at \(settings.localServer)")
            }
            do {
                let models = try await LocalServer.models(server)
                let chosen = settings.localModel.trimmingCharacters(in: .whitespaces)
                let at = "\(server.name) at \(server.endpoint.host ?? ""):\(server.endpoint.port.map(String.init) ?? "")"
                if chosen.isEmpty {
                    return models.first.map { (true, "\($0), \(at)") } ?? (false, "\(at) has no language model")
                }
                return models.contains(chosen) ? (true, "\(chosen), \(at)") : (false, "\(at) has no model \(chosen)")
            } catch {
                return (false, "\(server.name): \(error)")
            }
        case .apple:
            guard #available(macOS 26.0, *) else { return (false, "Needs macOS 26 or later") }
            return AppleModel.check()
        }
    }
}

// MARK: OpenAI's chat completions: OpenRouter and local servers

/// A model behind OpenAI's chat completions API. OpenRouter is asked to send the transcript
/// only to providers that do not keep or train on it; a local server keeps it on the Mac.
struct ChatModel: SummaryModel {
    let endpoint: URL
    let key: String?
    let model: String
    let label: String?
    let openRouter: Bool
    let budget: Int

    var name: String { label ?? model }

    /// Asked first with a strict JSON schema; when that is refused, for plain JSON.
    func analyze(system: String, user: String) async throws -> CallAnalysis {
        var body = request(system: system, user: user)
        var strict = body
        strict["response_format"] = ["type": "json_schema", "json_schema": ["name": "call", "strict": true, "schema": Summarizer.schema]]
        if openRouter { strict["provider"] = ["data_collection": "deny", "require_parameters": true] }

        let reply: String
        do {
            reply = try await complete(strict)
        } catch let error as HTTPError where [400, 404, 422, 503].contains(error.status) && !error.tooLong {
            log("summarizer: \(name) refused the JSON schema (\(error)); asking for plain JSON")
            if openRouter { body["response_format"] = ["type": "json_object"] }
            reply = try await complete(body)
        }
        return try CallAnalysis.parse(reply)
    }

    func notes(system: String, user: String) async throws -> String {
        try await complete(request(system: system, user: user)).withoutThinking
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func request(system: String, user: String) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
        ]
        if openRouter {
            // a title and a summary need little thinking; what thinking there is stays out of the answer
            body["reasoning"] = ["effort": "low", "exclude": true]
            body["provider"] = ["data_collection": "deny"]
        } else {
            body["temperature"] = 0.2
        }
        return body
    }

    struct HTTPError: Error, CustomStringConvertible {
        let server: String
        let status: Int
        let message: String
        var description: String { "\(server) \(status): \(message.prefix(300))" }
        /// LM Studio: "…greater than the context length…"; llama.cpp: "exceeds the available
        /// context size"; Ollama and OpenAI: "maximum context length".
        var tooLong: Bool {
            let text = message.lowercased()
            return text.contains("context") && (text.contains("length") || text.contains("size") || text.contains("exceed") || text.contains("overflow"))
        }
    }

    private func complete(_ body: [String: Any]) async throws -> String {
        var request = URLRequest(url: endpoint.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        // a local model on a long call reads for minutes
        request.timeoutInterval = openRouter ? 300 : 900
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let server = openRouter ? "OpenRouter" : "the local server"
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        struct Reply: Decodable {
            struct Failure: Decodable {
                let code: Int?
                let message: String?
                init(from decoder: Decoder) throws {
                    // OpenRouter: {"error": {"code": 400, "message": …}}; LM Studio: {"error": "…"}
                    if let text = try? decoder.singleValueContainer().decode(String.self) {
                        code = nil
                        message = text
                        return
                    }
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    code = try? values.decode(Int.self, forKey: .code)
                    message = try? values.decode(String.self, forKey: .message)
                }
                enum CodingKeys: String, CodingKey { case code, message }
            }
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
                let finish_reason: String?
            }
            let error: Failure?
            let choices: [Choice]?
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        // an error can come with 200 too
        if let failure = reply?.error {
            let error = HTTPError(server: server, status: failure.code ?? status, message: failure.message ?? String(decoding: data, as: UTF8.self))
            if error.tooLong { throw SummarizeError("\(error)", tooLong: true) }
            throw error
        }
        guard status == 200 else {
            let error = HTTPError(server: server, status: status, message: String(decoding: data, as: UTF8.self))
            if error.tooLong { throw SummarizeError("\(error)", tooLong: true) }
            throw error
        }
        guard let choice = reply?.choices?.first, let content = choice.message?.content, !content.isEmpty else {
            throw SummarizeError("\(server) gave no answer: \(String(decoding: data, as: UTF8.self).prefix(300))")
        }
        if choice.finish_reason == "length" { log("summarizer: the model's answer was cut at its length limit") }
        return content
    }
}

/// A server that speaks OpenAI's API on this Mac: oMLX (127.0.0.1:8000), LM Studio
/// (localhost:1234), Ollama (localhost:11434), llama.cpp.
struct LocalServer {
    let name: String
    let endpoint: URL
    let key: String?

    static let keychainAccount = "local-server"
    /// The servers looked for when no address is set, in this order.
    static let known = [("oMLX", "http://127.0.0.1:8000/v1"), ("LM Studio", "http://localhost:1234/v1"), ("Ollama", "http://localhost:11434/v1")]

    /// "localhost:1234" or "http://localhost:1234" mean http://localhost:1234/v1.
    static func endpoint(_ text: String) throws -> URL {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "http://" + text }
        guard var components = URLComponents(string: text), components.host != nil else {
            throw SummarizeError("not a server address: \(text)")
        }
        if components.path.isEmpty || components.path == "/" { components.path = "/v1" }
        while components.path.hasSuffix("/") { components.path.removeLast() }
        guard let url = components.url else { throw SummarizeError("not a server address: \(text)") }
        return url
    }

    /// The server at `address`, or with none, the first known one that answers.
    static func find(_ address: String) async -> LocalServer? {
        let candidates: [(String, String)] = address.trimmingCharacters(in: .whitespaces).isEmpty
            ? known : [(name(of: address), address)]
        for (name, address) in candidates {
            guard let endpoint = try? endpoint(address) else { continue }
            var request = URLRequest(url: endpoint.appendingPathComponent("models"))
            request.timeoutInterval = 2
            // 200, or 401 from a server that wants a key, is a server
            guard let (_, response) = try? await URLSession.shared.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode, status == 200 || status == 401 || status == 403
            else { continue }
            return LocalServer(name: name, endpoint: endpoint, key: key(for: endpoint))
        }
        return nil
    }

    private static func name(of address: String) -> String {
        guard let endpoint = try? endpoint(address) else { return "The server" }
        return known.first { (try? Self.endpoint($0.1))?.port == endpoint.port && isLocal(endpoint) }?.0 ?? (endpoint.host ?? "The server")
    }

    private static func isLocal(_ url: URL) -> Bool {
        ["localhost", "127.0.0.1", "::1"].contains(url.host ?? "")
    }

    /// The key set in Settings (Keychain); else, for oMLX on this Mac, the one in its own
    /// settings (~/.omlx/settings.json), which only goes back to it.
    static func key(for endpoint: URL) -> String? {
        if let key = Keychain.read(account: keychainAccount), !key.isEmpty { return key }
        guard isLocal(endpoint), endpoint.port == 8000 else { return nil }
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".omlx/settings.json")
        guard let data = try? Data(contentsOf: file),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = settings["auth"] as? [String: Any], let key = auth["api_key"] as? String, !key.isEmpty
        else { return nil }
        return key
    }

    /// The language models it offers, the biggest first by the size in their names ("35B");
    /// speech, embedding and reranking models are left out.
    static func models(_ server: LocalServer) async throws -> [String] {
        var request = URLRequest(url: server.endpoint.appendingPathComponent("models"))
        request.timeoutInterval = 3
        if let key = server.key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw SummarizeError(status == 401 || status == 403 ? "it wants an API key: set it in Settings" : "it answered \(status)")
        }
        struct List: Decodable {
            struct Model: Decodable {
                let id: String
                let model_type: String?
            }
            let data: [Model]
        }
        let skipped = ["embed", "rerank", "tts", "stt", "whisper", "parakeet", "kokoro"]
        let models = try JSONDecoder().decode(List.self, from: data).data.filter { model in
            let text = (model.id + " " + (model.model_type ?? "")).lowercased()
            return !skipped.contains { text.contains($0) } && !(model.model_type ?? "").hasPrefix("audio")
        }
        func size(_ id: String) -> Double {
            guard let match = id.range(of: "[0-9]+(\\.[0-9]+)?[bB]", options: .regularExpression) else { return 0 }
            return Double(id[match].dropLast()) ?? 0
        }
        return models.map(\.id).enumerated().sorted { (size($0.element), -$0.offset) > (size($1.element), -$1.offset) }.map(\.element)
    }
}

// MARK: Apple Intelligence

/// The answer, generated in this shape by Apple's model (guided generation).
@available(macOS 26.0, *)
@Generable
struct AppleAnswer {
    @Guide(description: "What the call was about, at most 8 words")
    var title: String
    @Guide(description: "2 to 4 sentences: what was discussed, decided, the next steps")
    var summary: String
    @Guide(description: "2 to 5 short topic tags")
    var tags: [String]
    @Guide(description: "The project the call belongs to, exactly as named; empty when none fits")
    var project: String
    @Guide(description: "0 to 1: how sure the project is right")
    var confidence: Double
    @Guide(description: "Up to 2 other projects it could belong to")
    var alternatives: [String]
    @Guide(description: "A short name for a new project when none fits; else empty")
    var newProject: String
}

/// Apple's on-device model: free, private, small. Its context is a few thousand tokens, so
/// most calls are read in parts first; and it speaks only Apple Intelligence's languages.
@available(macOS 26.0, *)
struct AppleModel: SummaryModel {
    let name = "apple: on-device"
    let budget: Int

    init() throws {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            throw SummarizeError("Apple Intelligence is not available: \(Self.check().detail)")
        }
        budget = max(3_000, (model.contextSize - 1_800) * 3)
    }

    static func check() -> (ready: Bool, detail: String) {
        switch SystemLanguageModel.default.availability {
        case .available:
            return (true, "Apple's on-device model, \(SystemLanguageModel.default.contextSize) tokens of context")
        case .unavailable(.appleIntelligenceNotEnabled):
            return (false, "Apple Intelligence is off: turn it on in System Settings")
        case .unavailable(.deviceNotEligible):
            return (false, "This Mac cannot run Apple Intelligence")
        case .unavailable(.modelNotReady):
            return (false, "Apple's model is still downloading")
        case .unavailable(let reason):
            return (false, "Not available (\(reason))")
        }
    }

    /// Whether the model speaks the call's language ("ru": not yet).
    static func speaks(_ code: String) -> Bool {
        SystemLanguageModel.default.supportedLanguages.contains { $0.languageCode?.identifier == code }
    }

    func analyze(system: String, user: String) async throws -> CallAnalysis {
        let session = LanguageModelSession(instructions: system)
        do {
            let answer = try await session.respond(to: user, generating: AppleAnswer.self).content
            return CallAnalysis(title: answer.title, summary: answer.summary, tags: answer.tags,
                                project: answer.project.isEmpty ? nil : answer.project, confidence: answer.confidence,
                                alternatives: answer.alternatives, newProject: answer.newProject.isEmpty ? nil : answer.newProject)
        } catch let error as LanguageModelSession.GenerationError {
            throw Self.explain(error)
        }
    }

    func notes(system: String, user: String) async throws -> String {
        let session = LanguageModelSession(instructions: system)
        do {
            return try await session.respond(to: user).content.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch let error as LanguageModelSession.GenerationError {
            throw Self.explain(error)
        }
    }

    private static func explain(_ error: LanguageModelSession.GenerationError) -> SummarizeError {
        if case .exceededContextWindowSize = error { return SummarizeError("Apple's model: \(error)", tooLong: true) }
        if case .unsupportedLanguageOrLocale = error {
            return SummarizeError("Apple's model does not speak this call's language: choose another summary model in Settings")
        }
        return SummarizeError("Apple's model: \(error)")
    }
}

extension CallAnalysis {
    /// A model's answer: the first JSON object in it, after any thinking.
    static func parse(_ reply: String) throws -> CallAnalysis {
        guard let json = reply.withoutThinking.firstJSON(open: "{", close: "}") else {
            throw SummarizeError("the model's answer has no JSON: \(reply.prefix(300))")
        }
        do {
            var analysis = try JSONDecoder().decode(CallAnalysis.self, from: Data(json.utf8))
            // "" means none
            if analysis.project?.trimmingCharacters(in: .whitespaces).isEmpty == true { analysis.project = nil }
            if analysis.newProject?.trimmingCharacters(in: .whitespaces).isEmpty == true { analysis.newProject = nil }
            return analysis
        } catch {
            throw SummarizeError("the model's JSON is not the expected one (\(error)): \(json.prefix(300))")
        }
    }
}
