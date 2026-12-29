import Foundation
import LocalAuthentication
import Security

struct LocalKeychainItem {
  static let servicePrefix = "com.shadowdog.appsnip"

  let service: String
  let account: String

  private struct Failure: Error {
    let status: OSStatus
  }

  private var query: [String: Any] {
    let context = LAContext()
    context.interactionNotAllowed = true
    return [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: false,
      kSecUseAuthenticationContext as String: context,
    ]
  }

  func read() throws -> Data {
    var request = query
    request[kSecReturnData as String] = true
    var item: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &item)
    guard status == errSecSuccess, let data = item as? Data else { throw Failure(status: status) }
    return data
  }

  func save(_ data: Data, createOnly: Bool = false) throws {
    let update = [kSecValueData as String: data]
    let request = query
    var status =
      createOnly
      ? errSecItemNotFound : SecItemUpdate(request as CFDictionary, update as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(request.merging(update) { _, value in value } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw Failure(status: status) }
  }

  func delete() throws {
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw Failure(status: status)
    }
  }
}
