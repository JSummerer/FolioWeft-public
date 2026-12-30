import CryptoKit
import FolioWeftCore
import Foundation
import Security

/// SecItem calls can block while macOS asks for access. Keep them off the main actor.
actor ModelKeychain {
    static let shared = ModelKeychain()
    private let service = (Bundle.main.bundleIdentifier ?? "local.folioweft.reader") + ".provider-keys"

    /// A preference edited outside the app must never redirect an existing key.
    /// Include the full path and port, but allow all model IDs at this endpoint.
    private func query(_ model: ReviewedModel) throws -> [String: Any] {
        guard let id = model.credentialID else { throw Failure(errSecItemNotFound) }
        let scope = "\(id.uuidString)\n\(model.provider.rawValue)\n\(model.endpoint.absoluteString)"
        let account = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func save(_ value: String, for model: ReviewedModel) throws {
        let data = try Data(ReviewedModel.validatedKey(value).utf8)
        let identity = try query(model)
        var item = identity
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "FolioWeft · " + model.name
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(identity as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw Failure(status) }
    }

    func remove(for model: ReviewedModel) throws {
        let status = try SecItemDelete(query(model) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status) }
    }

    func key(for model: ReviewedModel) throws -> String {
        try Task.checkCancellation()
        if model.credentialID == nil && !model.provider.requiresKey { return "" }
        var item = try query(model)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        guard status == errSecSuccess, let bytes = result as? Data,
              let value = String(data: bytes, encoding: .utf8) else { throw Failure(status) }
        try Task.checkCancellation()
        return try ReviewedModel.validatedKey(value)
    }

    private struct Failure: LocalizedError {
        let status: OSStatus
        init(_ status: OSStatus) { self.status = status }
        var errorDescription: String? {
            switch status {
            case errSecItemNotFound: "The API key is missing. Edit the provider in Settings → Models."
            case errSecUserCanceled: "Keychain access was cancelled."
            default: "Couldn’t access the API key in Keychain (\(status)). Check Keychain access and try again."
            }
        }
    }
}
