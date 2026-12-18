import Foundation
import Security
import SonoraCore

enum Vault {
  static func query(_ name: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "SONORA",
      kSecAttrAccount as String: name,
    ]
  }
  static func read(_ name: String) -> String? {
    try? readChecked(name)
  }
  static func readChecked(_ name: String) throws -> String? {
    var request = query(name)
    request[kSecReturnData as String] = true
    var value: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = value as? Data,
      let text = String(data: data, encoding: .utf8)
    else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return text
  }
  static func save(_ value: String, _ name: String) throws {
    var request = query(name)
    let data = [kSecValueData as String: Data(value.utf8)]
    let result = SecItemUpdate(request as CFDictionary, data as CFDictionary)
    if result == errSecSuccess { return }
    guard result == errSecItemNotFound else { throw Problem.setup }
    request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    request.merge(data) { _, new in new }
    guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else { throw Problem.setup }
  }
}
