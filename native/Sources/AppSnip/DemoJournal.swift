import Foundation

struct DemoReview: Identifiable, Equatable {
  let id: UUID
  let phoneID: String
  let device: String
  let apps: [PhoneApp]
  let inventory: [PhoneApp]
  let scan: Date
  let backup: DemoBackup
}

struct DemoObservation {
  enum Reply { case completed, refused }
  let stepID: UUID
  let phoneID: String
  let reply: Reply
  let complete: Bool
  let apps: [PhoneApp]
}

struct DemoListing {
  let phoneID: String
  let complete: Bool
  let apps: [PhoneApp]

  func recheck(_ target: PhoneApp, against previous: [PhoneApp]) -> Receipt.Recheck? {
    guard phoneID == Demo.phoneID, complete, previous.contains(target) else { return nil }
    if matches(previous) { return .listed }
    return matches(previous.filter { $0.id != target.id }) ? .notListed : nil
  }

  func matches(_ expected: [PhoneApp]) -> Bool {
    apps.count == expected.count && Set(apps.map(\.id)).count == expected.count
      && Set(apps) == Set(expected)
  }
}

struct DemoStep {
  let id = UUID()
  let phoneID: String
  let target: PhoneApp
  let inventory: [PhoneApp]

  enum Resolution: Equatable {
    case removed([PhoneApp])
    case refused
  }

  enum VerificationFailure: String, Error {
    case wrongStep = "Result belongs to another step."
    case wrongPhone = "The simulated phone changed."
    case incomplete = "The new inventory is incomplete."
    case stillPresent = "The app is still listed."
    case changed = "Other app records changed."
    case conflictingRefusal = "The refusal conflicts with the new inventory."
  }

  func verify(_ observation: DemoObservation) -> Result<Resolution, VerificationFailure> {
    guard observation.stepID == id else { return .failure(.wrongStep) }
    guard observation.phoneID == phoneID else { return .failure(.wrongPhone) }
    guard observation.complete else { return .failure(.incomplete) }
    let refused = observation.reply == .refused
    if !refused && observation.apps.contains(where: { $0.id == target.id }) {
      return .failure(.stillPresent)
    }
    let expected = refused ? inventory : inventory.filter { $0.id != target.id }
    // Enumeration order isn't evidence. Match each full record exactly once.
    let listing = DemoListing(
      phoneID: observation.phoneID, complete: observation.complete, apps: observation.apps)
    guard inventory.filter({ $0.id == target.id }) == [target], listing.matches(expected)
    else { return .failure(refused ? .conflictingRefusal : .changed) }
    return .success(refused ? .refused : .removed(expected))
  }
}

// A checkpoint contains no approval and has no operation that resumes a run.
struct DemoCheckpoint {
  enum Phase: String { case ready, pending, refused }
  let id: UUID
  let before: Int
  let targets: [PhoneApp]
  var verifiedCount = 0
  var phase: Phase = .ready

  func receipt(message: String) -> Receipt {
    let remaining = targets.dropFirst(verifiedCount)
    return Receipt(
      id: id, before: before, after: before - verifiedCount,
      removed: Array(targets.prefix(verifiedCount)),
      refused: phase == .refused ? remaining.first : nil,
      unverified: phase == .pending ? remaining.first : nil,
      skipped: Array(remaining.dropFirst(phase == .ready ? 0 : 1)), message: message)
  }
}

struct DemoJournal {
  private(set) var receipts = [Receipt]()
  var pendingRecheck: Receipt? {
    guard let receipt = receipts.first, receipt.unverified != nil, receipt.recheck == nil else {
      return nil
    }
    return receipt
  }
  private(set) var checkpoint: DemoCheckpoint?
  private let write: ((DemoCheckpoint) throws -> Void)?

  init(write: ((DemoCheckpoint) throws -> Void)? = nil) {
    self.write = write
  }

  mutating func start(_ review: DemoReview, before: Int) {
    checkpoint = DemoCheckpoint(id: review.id, before: before, targets: review.apps)
  }

  mutating func recordIntent(for target: PhoneApp) throws {
    guard var next = checkpoint, next.phase == .ready,
      next.targets.dropFirst(next.verifiedCount).first == target
    else { throw ScanError.untrusted }
    next.phase = .pending
    try write?(next)
    checkpoint = next
  }

  mutating func recordVerification(_ result: DemoStep.Resolution) throws {
    guard var next = checkpoint, next.phase == .pending else { throw ScanError.untrusted }
    switch result {
    case .removed:
      next.phase = .ready
      next.verifiedCount += 1
    case .refused:
      next.phase = .refused
    }
    try write?(next)
    checkpoint = next
  }

  mutating func finish(_ message: String) {
    guard let checkpoint else { return }
    reconcile(checkpoint, message: message)
    self.checkpoint = nil
  }

  mutating func reconcile(_ record: DemoCheckpoint, message: String) {
    guard !receipts.contains(where: { $0.id == record.id }) else { return }
    receipts.insert(record.receipt(message: message), at: 0)
  }

  mutating func recordRecheck(_ result: Receipt.Recheck, for id: UUID) {
    guard pendingRecheck?.id == id else { return }
    receipts[0].recheck = result
  }

  mutating func clear() {
    checkpoint = nil
    receipts.removeAll()
  }
}
