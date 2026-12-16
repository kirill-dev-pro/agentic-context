import Foundation
import Security

/// OpenRouter (https://openrouter.ai): one key for many language models. The key is in the
/// Keychain (set in Settings, or with `--openrouter-key`), else in OPENROUTER_API_KEY.
enum OpenRouter {
    static let endpoint = URL(string: "https://openrouter.ai/api/v1")!
    static let keychainAccount = "openrouter"

    static var apiKey: String? {
        if let key = Keychain.read(account: keychainAccount), !key.isEmpty { return key }
        if let key = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"], !key.isEmpty { return key }
        return nil
    }
}

/// Secrets in the login Keychain, under the app's name. Only this app (signed as it is) reads
/// them without asking.
enum Keychain {
    static let service = "dev.kcrz.agentic-context"
    /// Tests that run a build not signed as the app: macOS would ask the user for access.
    nonisolated(unsafe) static var disabled = false

    static func read(account: String) -> String? {
        if disabled { return nil }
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
