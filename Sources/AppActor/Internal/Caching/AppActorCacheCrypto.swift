import Foundation
import CryptoKit
import Security
import os

/// Provides hardware/keychain-backed AES-GCM authenticated encryption for disk cache entries.
///
/// Every persisted cache file is encrypted and authenticated with `AES-GCM-256` and bound to its
/// logical `cacheKey` via AAD so plaintext JSON tampering, truncated files, and cross-resource file
/// swaps are rejected cleanly.
enum AppActorCacheCrypto {

    private static let magic = Data("AAC2".utf8)
    private static let keyByteCount = 32
    private static let keychainService = "com.appactor.sdk.cache.key"
    private static var keychainAccount: String {
        let bundleId = Bundle.main.bundleIdentifier ?? "com.appactor.sdk"
        return "\(bundleId).cache.v2"
    }

    private static let cachedKeyLock = OSAllocatedUnfairLock<SymmetricKey?>(initialState: nil)

    /// Encrypts and authenticates `plaintext`, binding it to `cacheKey`.
    static func seal(_ plaintext: Data, cacheKey: String) -> Data? {
        let key = resolveSymmetricKey()
        guard let box = try? AES.GCM.seal(
            plaintext,
            using: key,
            authenticating: aad(for: cacheKey)
        ),
        let combined = box.combined else {
            return nil
        }
        var output = Data(capacity: magic.count + combined.count)
        output.append(magic)
        output.append(combined)
        return output
    }

    /// Decrypts and authenticates `ciphertext`, verifying binding to `cacheKey`.
    /// Returns `nil` for unauthenticated plaintext, unknown versions, tampered payloads, or swapped keys.
    static func open(_ ciphertext: Data, cacheKey: String) -> Data? {
        guard ciphertext.count > magic.count,
              ciphertext.starts(with: magic) else {
            return nil
        }
        let payload = ciphertext.dropFirst(magic.count)
        guard let box = try? AES.GCM.SealedBox(combined: payload) else {
            return nil
        }
        let key = resolveSymmetricKey()
        return try? AES.GCM.open(box, using: key, authenticating: aad(for: cacheKey))
    }

    private static func aad(for cacheKey: String) -> Data {
        Data("appactor-cache-v2:\(cacheKey)".utf8)
    }

    private static func resolveSymmetricKey() -> SymmetricKey {
        cachedKeyLock.withLock { cachedKey in
            if let existing = cachedKey {
                return existing
            }
            if let stored = readKeyFromKeychain() {
                cachedKey = stored
                return stored
            }
            let generated = SymmetricKey(size: .bits256)
            _ = writeKeyToKeychain(generated)
            // Re-read in case another caller raced on SecItemAdd before writeKeyToKeychain checked duplicate.
            if let persisted = readKeyFromKeychain() {
                cachedKey = persisted
                return persisted
            }
            cachedKey = generated
            return generated
        }
    }

    private static func readKeyFromKeychain() -> SymmetricKey? {
        var query = baseKeychainQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              data.count == keyByteCount else {
            return nil
        }
        return SymmetricKey(data: data)
    }

    private static func writeKeyToKeychain(_ key: SymmetricKey) -> Bool {
        let keyData = key.withUnsafeBytes { Data($0) }
        var query = baseKeychainQuery()
        query[kSecValueData as String] = keyData as AnyObject
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as AnyObject

        let status = SecItemAdd(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    private static func baseKeychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
    }
}
