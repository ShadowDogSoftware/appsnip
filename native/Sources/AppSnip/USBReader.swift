import Foundation

enum HelperTool {
  struct Output {
    let bytes: Data
    let status: Int32
    let reason: Process.TerminationReason
  }

  static let directory = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")

  // Throws only if the helper never started. After that, callers get whatever it reported.
  static func run(
    _ name: String, in directory: URL, argument: String, request: Data, limit: Int,
    timeout seconds: Double
  ) throws -> Output {
    let helper = directory.appendingPathComponent(name)
    guard FileManager.default.isExecutableFile(atPath: helper.path) else {
      throw ScanError.missingHelper
    }
    let task = Process()
    let input = Pipe()
    let pipe = Pipe()
    task.executableURL = helper
    task.arguments = [argument]
    task.environment = [:]
    task.standardOutput = pipe
    task.standardInput = input
    task.standardError = FileHandle.nullDevice
    do {
      // A request fits in an empty pipe. Close it before launch so the helper can
      // validate the complete request before opening any device connection.
      try input.fileHandleForWriting.write(contentsOf: request)
      try input.fileHandleForWriting.close()
      try task.run()
    } catch {
      throw ScanError.unavailable
    }
    defer { try? pipe.fileHandleForReading.close() }
    let timeout = DispatchWorkItem {
      if task.isRunning { task.terminate() }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timeout)
    defer { timeout.cancel() }
    var bytes = Data()
    while let chunk = try? pipe.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
      bytes.append(chunk)
      if bytes.count > limit {
        task.terminate()
        break
      }
    }
    task.waitUntilExit()
    return Output(bytes: bytes, status: task.terminationStatus, reason: task.terminationReason)
  }
}

enum USBReader {
  static func scan(_ request: Data, helpers: URL = HelperTool.directory) throws -> Inventory {
    let output = try HelperTool.run(
      "AppSnipUSB", in: helpers, argument: "--read-only", request: request,
      limit: InventoryReader.limit,
      timeout: 40)
    return try decode(output.bytes, status: output.status, reason: output.reason)
  }

  static func decode(_ bytes: Data, status: Int32, reason: Process.TerminationReason) throws
    -> Inventory
  {
    guard reason == .exit else { throw ScanError.unavailable }
    if status == 0 { return try InventoryReader.decode(bytes) }
    throw failure(status)
  }

  static func failure(_ status: Int32) -> ScanError {
    switch status {
    case 10: return .noPhone
    case 11: return .phoneMismatch
    case 12: return .trust
    case 13: return .timeout
    case 14: return .multipleDevices
    case 15: return .differentPhone
    case 16: return .usbDenied
    case 17: return .usbService
    case 18: return .usbDiscovery
    case 19: return .usbSession
    case 20: return .usbInventory
    case 21: return .phoneLocked
    case 22: return .usbRecheck
    case 23: return .pairingLookup
    default: return .unavailable
    }
  }
}
