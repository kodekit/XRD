import Foundation
import LocalAuthentication
import Security

/// Passwords, one item per device. Nothing else in XRD ever stores a secret.
enum Keychain {
    static let service = "XRD Remote Desktop"

    private static func query(_ id: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString]
    }
    static func password(for id: UUID) -> String? {
        var q = query(id)
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    /// Checks without reading the secret, so it never asks the user for anything.
    static func hasPassword(for id: UUID) -> Bool {
        SecItemCopyMatching(query(id) as CFDictionary, nil) == errSecSuccess
    }
    @discardableResult
    static func set(_ password: String, for id: UUID, label: String) -> Bool {
        if password.isEmpty { return delete(id) }
        let data = Data(password.utf8)
        let update = SecItemUpdate(query(id) as CFDictionary, [kSecValueData: data, kSecAttrLabel: "XRD: \(label)"] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var q = query(id)
        q[kSecValueData] = data
        q[kSecAttrLabel] = "XRD: \(label)"
        q[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
    @discardableResult
    static func delete(_ id: UUID) -> Bool {
        let s = SecItemDelete(query(id) as CFDictionary)
        return s == errSecSuccess || s == errSecItemNotFound
    }

    /// Touch ID or the login password.
    static func authenticate(_ reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}
