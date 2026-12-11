import Foundation
import Security

/// The language model, through OpenRouter (https://openrouter.ai): one request per call for a
/// JSON answer. OpenRouter is asked to send the transcript only to providers that do not
/// keep or train on what they are sent.
struct OpenRouter {
    static let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    static let keychainAccount = "openrouter"

    let model: String
    private let key: String

    /// The key: the Keychain (set from the menu, or with `--openrouter-key`), else the
    /// OPENROUTER_API_KEY environment variable.
    static var apiKey: String? {
        if let key = Keychain.read(account: keychainAccount), !key.isEmpty { return key }
        if let key = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"], !key.isEmpty { return key }
        return nil
    }

    init(model: String) throws {
        guard let key = Self.apiKey else {
            throw SummarizeError("no OpenRouter API key: set it from the menu (OpenRouter API Key…)")
        }
        let model = model.trimmingCharacters(in: .whitespaces)
        self.model = model.isEmpty ? Settings.defaultModel : model
        self.key = key
    }

    /// Asked first with a strict JSON schema, routed only to providers that take it; when
    /// that is refused, asked again for plain JSON.
    func analyze(system: String, user: String) async throws -> CallAnalysis {
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            // a title and a summary need little thinking; what thinking there is stays out of the answer
            "reasoning": ["effort": "low", "exclude": true],
            "provider": ["data_collection": "deny"],
        ]
        var strict = body
        strict["response_format"] = ["type": "json_schema", "json_schema": ["name": "call", "strict": true, "schema": Summarizer.schema]]
        strict["provider"] = ["data_collection": "deny", "require_parameters": true]

        let reply: String
        do {
            reply = try await complete(strict)
        } catch let error as HTTPError where [400, 404, 422, 503].contains(error.status) {
            log("summarizer: OpenRouter refused the JSON schema (\(error)); asking for plain JSON")
            body["response_format"] = ["type": "json_object"]
            reply = try await complete(body)
        }
        let text = reply.replacingOccurrences(of: "<think>[\\s\\S]*?</think>", with: "", options: .regularExpression)
        guard let json = text.firstJSON(open: "{", close: "}") else {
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

    struct HTTPError: Error, CustomStringConvertible {
        let status: Int
        let message: String
        var description: String { "OpenRouter \(status): \(message.prefix(300))" }
    }

    private func complete(_ body: [String: Any]) async throws -> String {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 300
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        struct Reply: Decodable {
            struct Failure: Decodable {
                let code: Int?
                let message: String?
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
            throw HTTPError(status: failure.code ?? status, message: failure.message ?? String(decoding: data, as: UTF8.self))
        }
        guard status == 200 else { throw HTTPError(status: status, message: String(decoding: data, as: UTF8.self)) }
        guard let choice = reply?.choices?.first, let content = choice.message?.content, !content.isEmpty else {
            throw SummarizeError("OpenRouter gave no answer: \(String(decoding: data, as: UTF8.self).prefix(300))")
        }
        if choice.finish_reason == "length" { log("summarizer: the model's answer was cut at its length limit") }
        return content
    }
}

/// Secrets in the login Keychain, under the app's name. Only this app (signed as it is) reads
/// them without asking.
enum Keychain {
    static let service = "dev.kcrz.agentic-context"

    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ value: String, account: String) throws {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let data = Data(value.utf8)
        var status = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = match
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Agentic Context: \(account)"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw StoreError("the Keychain said \(status): \(SecCopyErrorMessageString(status, nil) as String? ?? "")")
        }
    }

    static func delete(account: String) {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(match as CFDictionary)
    }
}
