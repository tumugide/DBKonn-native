import DBKonnCore
import Foundation
import Security

/// Connection secrets in the macOS Keychain.
///
/// Same items the Rust app wrote with the `keyring` crate: generic passwords
/// under service `DBKonn`, with account `<id>` for the database password,
/// `<id>:ssh` for the SSH password, and `<id>:ssh-key` for the SSH key
/// passphrase. Secrets never touch `connections.json`.
public enum Keychain {
    public static let service = "DBKonn"

    public enum Account {
        public static func database(_ id: String) -> String { id }
        public static func ssh(_ id: String) -> String { "\(id):ssh" }
        public static func sshKey(_ id: String) -> String { "\(id):ssh-key" }
    }

    /// Reading can block on a native "Allow / Deny" dialog (common after a
    /// rebuild changes the code signature). Unanswered, that looks like an
    /// endless "Connecting…" spinner, so reads give up after this long with an
    /// error that says what is happening.
    public static let readTimeout: Duration = .seconds(15)

    public static func password(for account: String) async throws -> String? {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                // Off the cooperative pool: the call may block for minutes.
                try await withCheckedThrowingContinuation { continuation in
                    Thread.detachNewThread {
                        continuation.resume(with: Result { try readSync(account) })
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: readTimeout)
                throw DBKonnError.storage(
                    "Timed out waiting for macOS Keychain access. Check for a system permission dialog "
                        + "(it may be behind this window) and click Allow.")
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    private static func readSync(_ account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return nil }
            return String(decoding: data, as: UTF8.self)
        case errSecItemNotFound:
            return nil
        default:
            throw DBKonnError.storage("Keychain read failed: \(message(status))")
        }
    }

    public static func setPassword(_ password: String, for account: String) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let data = Data(password.utf8)
        var status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw DBKonnError.storage("Keychain write failed: \(message(status))")
        }
    }

    public static func deletePassword(for account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
    }
}
