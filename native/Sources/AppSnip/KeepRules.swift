import CryptoKit
import Foundation

struct KeepRules: Codable, Equatable {
  let key: Data
  private var entries = [Data: Data]()

  init() {
    key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
  }

  var isValid: Bool {
    key.count == 32 && entries.allSatisfy { $0.key.count == 32 && $0.value.count == 32 }
  }
  var isEmpty: Bool { entries.isEmpty }

  private func token(_ id: String, phone: Data) -> Data {
    Data(
      HMAC<SHA256>.authenticationCode(
        for: Data(id.utf8), using: SymmetricKey(data: phone)))
  }

  enum Match { case exact, caseConflict }

  // A case-only match adds protection but cannot edit the original rule.
  func match(_ id: String, phone: Data) -> Match? {
    guard let original = entries[token(id.lowercased(), phone: phone)] else { return nil }
    return original == token(id, phone: phone) ? .exact : .caseConflict
  }

  mutating func set(_ id: String, phone: Data, remembered: Bool) throws {
    let lookup = token(id.lowercased(), phone: phone)
    let exact = token(id, phone: phone)
    guard remembered ? entries[lookup] == nil : entries[lookup] == exact else {
      throw ScanError.untrusted
    }
    entries[lookup] = remembered ? exact : nil
  }
}

protocol KeepStore {
  func load() throws -> KeepRules?
  func save(_ rules: KeepRules, replacing previous: KeepRules) throws
}

struct LocalKeepStore: KeepStore {
  private let preference = "hasSavedKeeps"
  private let item = LocalKeychainItem(
    service: "\(LocalKeychainItem.servicePrefix).keeps", account: "owner-keeps-v1")

  func load() throws -> KeepRules? {
    guard UserDefaults.standard.bool(forKey: preference) else { return nil }
    let rules = try JSONDecoder().decode(KeepRules.self, from: item.read())
    guard rules.isValid, !rules.isEmpty else { throw ScanError.untrusted }
    return rules
  }

  func save(_ rules: KeepRules, replacing previous: KeepRules) throws {
    guard try load() == (previous.isEmpty ? nil : previous) else { throw ScanError.untrusted }
    if rules.isEmpty {
      try item.delete()
      UserDefaults.standard.removeObject(forKey: preference)
    } else {
      try item.save(JSONEncoder().encode(rules), createOnly: previous.isEmpty)
      UserDefaults.standard.set(true, forKey: preference)
    }
  }
}
