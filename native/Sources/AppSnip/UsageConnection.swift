import CryptoKit
import Foundation

// The synced device the owner chose for one iPhone. No raw device IDs, app lists or usage data.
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

// Every remembered iPhone shares one key, so a scan can recognize any of them.
protocol UsageConnectionStore {
  var enabled: Bool { get }
  func load() throws -> [UsageConnection]
  // Saving an empty list forgets everything.
  func save(_ connections: [UsageConnection]) throws
}

extension [UsageConnection] {
  static let limit = 20

  // Newest last. A different key means the older ones could never be recognized again.
  func remembering(_ connection: UsageConnection) -> [UsageConnection] {
    filter { $0.key == connection.key && $0.tag != connection.tag }.suffix(Self.limit - 1)
      + [connection]
  }

  var isValid: Bool {
    guard let key = first?.key else { return false }
    return count <= Self.limit && Set(map(\.tag)).count == count
      && allSatisfy {
        $0.key == key && key.count == 32 && $0.tag.count == 32 && $0.peerDigest.count == 32
      }
  }
}

struct LocalUsageConnectionStore: UsageConnectionStore {
  private let preference = "rememberUsageConnection"
  var enabled: Bool { UserDefaults.standard.bool(forKey: preference) }

  private let item = LocalKeychainItem(
    service: "\(LocalKeychainItem.servicePrefix).usage", account: "confirmed-phone-v1")

  func load() throws -> [UsageConnection] { try Self.decode(item.read()) }

  static func decode(_ data: Data) throws -> [UsageConnection] {
    let decoder = JSONDecoder()
    // Versions before 0.7.3 saved a single iPhone.
    let connections =
      try (try? decoder.decode([UsageConnection].self, from: data))
      ?? [decoder.decode(UsageConnection.self, from: data)]
    guard connections.isValid else { throw UsageIssue.savedConnection }
    return connections
  }

  func save(_ connections: [UsageConnection]) throws {
    guard !connections.isEmpty else {
      // Disable future reads even if the keychain is currently locked.
      UserDefaults.standard.removeObject(forKey: preference)
      return try item.delete()
    }
    try item.save(JSONEncoder().encode(connections))
    UserDefaults.standard.set(true, forKey: preference)
  }
}
