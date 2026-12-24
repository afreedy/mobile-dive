import Foundation
import Security

/// Keys and sign-ins, one item for each service. They stay in this phone's
/// Keychain and are never part of a backup or a report.
enum ProviderVault {
    private static func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MobileDive") + ".provider",
         kSecAttrAccount as String: name]
    }
    static func data(_ name: String) -> Data? {
        var q = query(name)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess ? item as? Data : nil
    }
    static func write(_ data: Data, _ name: String) throws {
        // A renewed sign-in must be saved even if the phone locks that moment.
        let fields: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(name) as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query(name).merging(fields) { _, new in new } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw GlideError.account("Unlock your phone to save this.") }
    }
    static func clear(_ name: String) throws {
        let status = SecItemDelete(query(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GlideError.account("Couldn’t remove it. Unlock your iPhone and try again.") }
    }

    /// OpenRouter's key is shared with the older mix of models.
    static func key(_ kind: ProviderKind) -> String? {
        kind == .openRouter ? RouterVault.read() : data(kind.rawValue).flatMap { String(data: $0, encoding: .utf8) }
    }
    static func save(_ key: String, for kind: ProviderKind) throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count < 1000, !key.contains(where: \.isWhitespace) else { throw GlideError.account("That isn’t a key.") }
        if kind == .openRouter { try RouterVault.write(key) } else { try write(Data(key.utf8), kind.rawValue) }
    }
    static func remove(_ kind: ProviderKind) throws { if kind == .openRouter { try RouterVault.clear() } else { try clear(kind.rawValue) } }

    static func ready(_ kind: ProviderKind, _ book: ProviderBook = .saved) -> Bool {
        switch kind {
        case .chatGPT, .mac: data(kind.rawValue) != nil
        case .compatible: URL(string: book[kind].base)?.host() != nil && !book[kind].model.isEmpty
        default: key(kind) != nil
        }
    }
}
