import CryptoKit
import Foundation
import Security

enum RelayDeviceKey {
    static func load(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "RelayKeyGroup") as? String else {
            throw CocoaError(.fileReadUnknown)
        }
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: group,
            kSecAttrService as String: "Prometheus push v1",
            kSecAttrAccount as String: "device"
        ]
        var query = identity
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let bytes = item as? Data {
            return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes)
        }
        guard create, status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        var record = identity
        record[kSecValueData as String] = key.rawRepresentation
        record[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(record as CFDictionary, nil)
        if added == errSecDuplicateItem { return try load(create: false) }
        guard added == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(added)) }
        return key
    }
}
