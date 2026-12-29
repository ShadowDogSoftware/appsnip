import AppKit
import ImageIO

enum ScanError: String, LocalizedError {
  case invalid = "The iPhone’s app list was incomplete or unreadable. Try the scan again."
  case untrusted = "This snapshot has conflicting, unprotected or duplicate app records."
  case missingHelper =
    "The USB reader is missing. Open the packaged AppSnip app."
  case noPhone =
    "No wired iPhone detected. Unlock it, reconnect with a data cable and check Finder → Locations. If this Mac is already trusted, you don’t need to reset trust. Try Analyze again."
  case multipleDevices =
    "More than one wired mobile device detected. Leave only the iPhone you want to scan connected, then try again."
  case phoneMismatch =
    "Could not verify one physical iPhone. Disconnect other devices and check your connection."
  case differentPhone =
    "This isn’t the iPhone you last scanned. Choose Switch iPhone in Overview or Privacy, then Switch & scan."
  case trust =
    "The iPhone didn’t accept this Mac’s pairing. Unlock it, select it in Finder and confirm Trust if prompted. (USB-12)"
  case usbDenied =
    "macOS denied AppSnip access to the USB connection. Don’t reset trust or grant Full Disk Access. (USB-16)"
  case usbService =
    "AppSnip couldn’t reach the Mac’s USB device service. The iPhone’s trust status wasn’t checked. (USB-17)"
  case usbDiscovery =
    "The Mac’s USB service didn’t return a device list. Check the cable and whether the iPhone appears in Finder. (USB-18)"
  case usbSession =
    "AppSnip couldn’t complete the iPhone connection. Keep the iPhone unlocked and connected, then try again. (USB-19)"
  case usbInventory =
    "AppSnip verified the iPhone but couldn’t confirm the full app list. No new inventory was saved. Keep the iPhone unlocked and try again. (USB-20)"
  case phoneLocked =
    "The iPhone is locked. Unlock it and try Analyze again. (USB-21)"
  case usbRecheck =
    "AppSnip lost contact with the Mac’s USB service during the final check. The new scan was discarded. (USB-22)"
  case pairingLookup =
    "AppSnip found the iPhone but couldn’t read its pairing information. Select the unlocked phone in Finder and check for a Trust prompt. (USB-23)"
  case timeout = "The phone did not respond in time. No new scan was saved."
  case appsChanged =
    "The apps on this iPhone changed since the last scan. Nothing was deleted. Refresh, then review the app again."
  case appProtected =
    "This app is protected or isn’t a normal installation. Nothing was deleted."
  case unavailable =
    "Could not read the app inventory. No changes were made. Check the connection and try again."

  var errorDescription: String? { rawValue }
}

// Decodes and checks the app list printed by the USB helper.
enum InventoryReader {
  static let limit = 32 * 1024 * 1024

  private struct Envelope: Decodable {
    let phone: PhoneHints?
    let usbTag: Data?
    let keepTag: Data?
    let inventoryTag: Data?
    let apps: [Row]
    let appCount: Int
    let unmatchedKeeps: Int
  }

  private struct Row: Decodable {
    struct Storage: Decodable {
      let staticDiskUsage: Int64?
      let dynamicDiskUsage: Int64?
    }
    struct Flags: Decodable {
      let removable: Bool?
      let defaultApp: Bool?
      let builtByDeveloper: Bool?
      let internalApp: Bool?
      let appClip: Bool?
      let demoted: Bool?
    }
    let bundleId: String
    let name: String?
    let bundleName: String?
    let iconPNG: String?
    let version: String?
    let build: String?
    let unverifiedStorage: Storage?
    let deviceFlags: Flags?
    let reason: String?
    let protected: Bool?
    let keepById: Bool?
    let reviewRank: Int?
    let applicationType: String?
  }

  static func decode(_ bytes: Data) throws -> Inventory {
    guard !bytes.isEmpty, bytes.count <= limit,
      let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes)
    else { throw ScanError.invalid }
    guard envelope.appCount == envelope.apps.count, envelope.unmatchedKeeps == 0,
      envelope.apps.allSatisfy({ $0.protected == true && $0.keepById == true })
    else { throw ScanError.untrusted }
    let rows = envelope.apps
    guard (1...5000).contains(rows.count) else { throw ScanError.invalid }
    var seen = Set<String>()
    let apps = try rows.map { row -> PhoneApp in
      guard row.protected != false, row.keepById != false, row.reviewRank == nil,
        validID(row.bundleId), seen.insert(row.bundleId.lowercased()).inserted
      else {
        throw ScanError.untrusted
      }
      let app = row.unverifiedStorage?.staticDiskUsage
      let data = row.unverifiedStorage?.dynamicDiskUsage
      guard [app, data].compactMap({ $0 }).allSatisfy({ (0...100_000_000_000_000).contains($0) })
      else {
        throw ScanError.invalid
      }
      let system =
        row.bundleId.lowercased().hasPrefix("com.apple.") || row.deviceFlags?.defaultApp == true
        || row.deviceFlags?.removable == false || row.applicationType == "System"
      let personal = row.applicationType == "User"
      let displayName = clean(row.name)
      let bundleName = clean(row.bundleName)
      let fallback: PhoneApp.NameSource = bundleName == nil ? .identifier : .bundle
      let category =
        personal ? "User app" : system ? "System" : "Unclassified"
      let special =
        row.deviceFlags?.builtByDeveloper == true || row.deviceFlags?.internalApp == true
        || row.deviceFlags?.appClip == true
      let reason: String
      let decision: Decision
      if row.reason == "Work or managed" || row.applicationType == "Managed"
        || row.applicationType == "Enterprise"
      {
        (decision, reason) = (.protected, "Work or managed installation. Keep protected.")
      } else if !personal {
        decision = .protected
        reason =
          system
          ? "iOS lists this as a system item. It may be a built-in app or a background service."
          : "iOS did not identify this record as a user app. It is excluded from cleanup."
      } else if row.deviceFlags?.demoted == true {
        (decision, reason) = (
          .protected, "iOS doesn’t report a full installation. Check its status in iPhone Storage."
        )
      } else if system || special || row.reason == "System or restricted" {
        (decision, reason) = (
          .protected, "System, restricted or special installation. Keep protected."
        )
      } else if row.reason == "Sensitive category signal" {
        (decision, reason) = (
          .sensitive,
          "This app may hold money, sign-in codes, records or messages. Check that you can do without it."
        )
      } else if row.reason == "VPN keyword" || row.reason == "Mail keyword" {
        decision = .checkAccess
        reason =
          row.reason == "VPN keyword"
          ? "VPN keyword detected. Check whether you need this app to connect to a private network."
          : "Mail keyword detected. Check for messages or drafts stored only on this iPhone."
      } else if let data, data >= 500_000_000 {
        (decision, reason) = (
          .data, "Holds a lot of data. You may be able to clear downloads inside the app instead."
        )
      } else {
        (decision, reason) = (
          .unknown, "No usage information for this app."
        )
      }
      return PhoneApp(
        id: row.bundleId, name: displayName ?? bundleName ?? "Unknown name",
        version: clean(row.version), build: clean(row.build), appBytes: app, dataBytes: data,
        activeDays: nil, daysAgo: nil,
        category: category,
        decision: decision, reason: reason, symbol: system ? "gearshape.fill" : "app.fill",
        removable: row.deviceFlags?.removable, isDemo: false,
        icon: personal ? deviceIcon(row.iconPNG) : nil,
        isUSBUserApp: personal,
        nameSource: displayName == nil ? fallback : .display)
    }
    return Inventory(
      apps: apps, activity: nil, phone: envelope.phone, usbTag: envelope.usbTag,
      keepTag: envelope.keepTag, inventoryTag: envelope.inventoryTag)
  }

  private static func deviceIcon(_ encoded: String?) -> NSImage? {
    guard let encoded, encoded.utf8.count <= 350_000,
      let bytes = Data(base64Encoded: encoded), bytes.count <= 256 * 1024,
      bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
      let source = CGImageSourceCreateWithData(bytes as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      width == properties[kCGImagePropertyPixelHeight] as? Int,
      (1...1024).contains(width),
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceThumbnailMaxPixelSize: 96,
          kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    else { return nil }
    return NSImage(cgImage: image, size: NSSize(width: 48, height: 48))
  }

  static func validID(_ id: String) -> Bool {
    id.utf8.count <= 255 && id.contains(".")
      && id.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
        !part.isEmpty
          && part.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
          }
      }
  }

  private static func clean(_ text: String?) -> String? {
    guard let text, text.utf8.count <= 512,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    else { return nil }
    return text
  }
}
