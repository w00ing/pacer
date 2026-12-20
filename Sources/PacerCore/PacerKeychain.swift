import Foundation
import Security

public enum PacerKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.wooyeong.pacer",
         kSecAttrAccount as String: "opencode-go-api-key"]
    }

    public static func hasOpenCodeGoKey() -> Bool {
        var request = query
        request[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        return SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess
    }

    public static func readOpenCodeGoKey(allowUI: Bool) -> String? {
        // Legacy file Keychain ACL prompts are not suppressed by LAContext.
        guard allowUI else { return nil }
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func saveOpenCodeGoKey(_ key: String) throws {
        let attributes = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        if status != errSecSuccess { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    public static func deleteOpenCodeGoKey() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
