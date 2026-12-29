import CryptoKit
import Foundation

// One local, revocable association. No raw device IDs, app lists or usage data.
struct UsageConnection: Codable, Equatable {
  let key: Data
  let tag: Data
  let peerDigest: Data

  init(key: Data, tag: Data, peer: UsagePeer) {
    self.key = key
    self.tag = tag
    self.peerDigest = Self.digest(id: peer.id, link: peer.link, key: key)
  }

  func matches(id: String, link: String) -> Bool {
    peerDigest == Self.digest(id: id, link: link, key: key)
  }

  private static func digest(id: String, link: String, key: Data) -> Data {
    // Both fields are restricted to ASCII letters, digits and hyphens.
    let input = Data("usage-peer\0\(id)\0\(link)".utf8)
    return Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: key)))
  }
}

protocol UsageConnectionStore {
  var enabled: Bool { get }
  func load() throws -> UsageConnection
  func save(_ connection: UsageConnection) throws
  func forget() throws
}

struct LocalUsageConnectionStore: UsageConnectionStore {
  private let preference = "rememberUsageConnection"
  var enabled: Bool { UserDefaults.standard.bool(forKey: preference) }

  private let item = LocalKeychainItem(
    service: "\(LocalKeychainItem.servicePrefix).usage", account: "confirmed-phone-v1")

  func load() throws -> UsageConnection {
    let connection = try JSONDecoder().decode(UsageConnection.self, from: item.read())
    guard connection.key.count == 32, connection.tag.count == 32, connection.peerDigest.count == 32
    else { throw UsageIssue.savedConnection }
    return connection
  }

  func save(_ connection: UsageConnection) throws {
    try item.save(JSONEncoder().encode(connection))
    UserDefaults.standard.set(true, forKey: preference)
  }

  func forget() throws {
    // Disable future reads even if the keychain is currently locked.
    UserDefaults.standard.removeObject(forKey: preference)
    try item.delete()
  }
}
