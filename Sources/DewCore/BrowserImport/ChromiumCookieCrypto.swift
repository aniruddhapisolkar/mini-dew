import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Supplies a Chromium browser's cookie- and password-encryption password (the "<Browser> Safe Storage" Keychain
/// item). Reading it shows the system Keychain prompt, so the importer asks only once per read, at the first encrypted
/// value of a cookie or password import; tests inject a fixed password.
public protocol SafeStorageKeyProvider: Sendable {
  func safeStoragePassword(for browser: ImportBrowser) throws(BrowserImportError) -> String
}

/// Reads the Safe Storage password from the login Keychain (`SecItemCopyMatching`, not a
/// `security find-generic-password` shell). Blocks while the Keychain prompt is up: call it off the main actor.
public struct KeychainSafeStorageKeyProvider: SafeStorageKeyProvider {
  public init() {}

  public func safeStoragePassword(for browser: ImportBrowser) throws(BrowserImportError) -> String {
    guard let service = browser.safeStorageService else { throw .unsupported }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    return try Self.decode(status: status, result: result, service: service)
  }

  /// Translates `SecItemCopyMatching`'s status: a missing Safe Storage item when encrypted data is on disk means the
  /// data cannot be decrypted (`.unreadable`), never that the profile has nothing to import (`.notFound`).
  static func decode(status: OSStatus, result: Any?, service: String) throws(BrowserImportError) -> String {
    switch status {
    case errSecSuccess:
      guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
        throw .unreadable("The “\(service)” Keychain item is empty")
      }
      return password
    case errSecItemNotFound:
      throw .unreadable("The “\(service)” Keychain item wasn’t found")
    case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
      throw .keychainDenied
    default:
      throw .unreadable("Keychain error \(status)")
    }
  }
}

/// A fixed password (tests, or a password the user typed).
public struct StaticSafeStorageKeyProvider: SafeStorageKeyProvider {
  public let password: String
  public init(password: String) { self.password = password }
  public func safeStoragePassword(for browser: ImportBrowser) throws(BrowserImportError) -> String { password }
}

/// Chromium's macOS cookie encryption (`os_crypt_mac`): key = PBKDF2-SHA1(password, "saltysalt", 1003 rounds, 16
/// bytes); value = "v10" + AES-128-CBC(IV = 16 spaces, PKCS#7). Since cookie DB version 24 (Chrome 130) the plaintext
/// starts with SHA-256(host_key), stripped for every browser (Chrome, Brave and Edge as well as Arc), or their cookies
/// would be dropped.
public struct ChromiumCookieDecryptor: Sendable {
  public static let salt = Data("saltysalt".utf8)
  public static let rounds: UInt32 = 1003
  public static let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)

  public let key: Data
  /// Cookie DB `meta.version`; ≥ 24 means every value carries the domain hash.
  public var databaseVersion: Int?

  public init(password: String, databaseVersion: Int? = nil) {
    self.key = Self.deriveKey(password: password)
    self.databaseVersion = databaseVersion
  }

  public static func deriveKey(password: String) -> Data {
    let passwordBytes = Array(password.utf8)
    var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
    let status = salt.withUnsafeBytes { saltBuffer in
      passwordBytes.withUnsafeBufferPointer { passwordBuffer in
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                             passwordBuffer.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) },
                             passwordBytes.count,
                             saltBuffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                             CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), rounds, &key, key.count)
      }
    }
    return status == kCCSuccess ? Data(key) : Data()
  }

  /// The plaintext value, or nil when it can't be decrypted (other key, unknown version prefix, not UTF-8).
  public func decrypt(_ encrypted: Data, hostKey: String) -> String? {
    guard encrypted.count > 3 else { return nil }
    let prefix = encrypted.prefix(3)
    guard prefix == Data("v10".utf8) || prefix == Data("v11".utf8) else { return nil }
    guard let plaintext = Self.aesCBC(encrypted.dropFirst(3), key: key, iv: Self.iv, operation: CCOperation(kCCDecrypt)) else { return nil }
    let domainHash = Data(SHA256.hash(data: Data(hostKey.utf8)))
    if plaintext.count >= 32, plaintext.prefix(32) == domainHash || (databaseVersion ?? 0) >= 24 {
      return String(data: plaintext.dropFirst(32), encoding: .utf8)
    }
    if let value = String(data: plaintext, encoding: .utf8) { return value }
    // Unknown version but hashed (the hash is rarely valid UTF-8).
    return plaintext.count >= 32 ? String(data: plaintext.dropFirst(32), encoding: .utf8) : nil
  }

  /// A saved password (`Login Data`): "v10" / "v11" + AES-128-CBC, no domain hash.
  public func decryptPassword(_ encrypted: Data) -> String? {
    guard encrypted.count > 3 else { return nil }
    let prefix = encrypted.prefix(3)
    guard prefix == Data("v10".utf8) || prefix == Data("v11".utf8) else { return nil }
    guard let plaintext = Self.aesCBC(encrypted.dropFirst(3), key: key, iv: Self.iv, operation: CCOperation(kCCDecrypt)) else { return nil }
    return String(data: plaintext, encoding: .utf8)
  }

  /// "v10" + AES-128-CBC — the inverse of `decrypt`, for fixtures. `hashPrefix` adds the v24 domain hash.
  public func encrypt(_ value: String, hostKey: String, hashPrefix: Bool) -> Data {
    var plaintext = Data()
    if hashPrefix { plaintext.append(Data(SHA256.hash(data: Data(hostKey.utf8)))) }
    plaintext.append(Data(value.utf8))
    return Data("v10".utf8) + (Self.aesCBC(plaintext, key: key, iv: Self.iv, operation: CCOperation(kCCEncrypt)) ?? Data())
  }

  static func aesCBC(_ input: Data, key: Data, iv: Data, operation: CCOperation) -> Data? {
    guard key.count == kCCKeySizeAES128 else { return nil }
    let input = Data(input)
    var output = Data(count: input.count + kCCBlockSizeAES128)
    let outputCapacity = output.count
    var moved = 0
    let status = output.withUnsafeMutableBytes { outputBuffer in
      input.withUnsafeBytes { inputBuffer in
        key.withUnsafeBytes { keyBuffer in
          iv.withUnsafeBytes { ivBuffer in
            CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    keyBuffer.baseAddress, key.count, ivBuffer.baseAddress,
                    inputBuffer.baseAddress, input.count,
                    outputBuffer.baseAddress, outputCapacity, &moved)
          }
        }
      }
    }
    guard status == kCCSuccess else { return nil }
    return output.prefix(moved)
  }
}
