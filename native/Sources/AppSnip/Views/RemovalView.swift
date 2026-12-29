import SwiftUI

struct RemovalSheet: View {
  @ObservedObject var model: AppModel
  let plan: RemovalPlan
  @State var checks = RemovalChecks()

  private var careNames: String {
    let names = plan.needsCare.map(\.displayLabel)
    return names.count > 3
      ? "the \(names.count) apps marked above" : names.formatted(.list(type: .or))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      PageHeading(
        title: "Delete \(plan.title)?",
        subtitle: "From \(plan.device) · \(storageLabel(plan.apps.sum(\.totalBytes))) in use")
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          // Apps with an extra warning go first so they can't hide below the fold.
          ForEach(plan.needsCare + plan.apps.filter { !$0.needsCare }) { app in
            let warnings = DeletionRules.warnings(for: app)
            HStack {
              AppIdentity(
                app: app,
                subtitle: warnings.isEmpty
                  ? app.versionLabel : "⚠︎ " + warnings.joined(separator: " · "))
              Text(storageLabel(app.totalBytes)).monospacedDigit()
            }
          }
        }
        .padding(.trailing, 10)
      }
      .frame(height: min(CGFloat(plan.apps.count) * 50, 260))
      .scrollIndicators(.visible)
      Divider()
      VStack(alignment: .leading, spacing: 10) {
        Toggle(
          plan.apps.count == 1
            ? "This is my own app. Work or school doesn’t manage it."
            : "These are my own apps. Work or school doesn’t manage any of them.",
          isOn: $checks.personal)
        Toggle(
          "I made an encrypted backup of this iPhone in the last 24 hours.",
          isOn: $checks.backedUp)
        Toggle(
          "I’ve saved anything I need. Deleting also erases the data in \(plan.apps.count == 1 ? "this app" : "these apps").",
          isOn: $checks.savedData)
        if !plan.needsCare.isEmpty {
          Toggle(
            "I can still reach my accounts, money and messages without \(careNames).",
            isOn: $checks.keepsAccess)
        }
      }
      .toggleStyle(.checkbox)
      .disabled(model.checkingOwner)
      Text("Next, macOS asks for Touch ID or your Mac password. Keep the iPhone unlocked.")
        .font(.callout).foregroundStyle(.secondary)
      HStack {
        Button("Cancel", action: model.cancelRemoval).keyboardShortcut(.cancelAction)
        Spacer()
        if model.checkingOwner {
          ProgressView("Waiting for macOS…").controlSize(.small)
        } else {
          Button("Delete \(plan.title)", role: .destructive) {
            model.confirmRemoval(plan, checks: checks)
          }
          .buttonStyle(.borderedProminent).tint(.red)
          .disabled(!checks.complete(for: plan))
        }
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .padding(22)
    .frame(width: 540)
  }
}

struct RemovalProgress: View {
  @ObservedObject var model: AppModel
  let app: PhoneApp

  var body: some View {
    VStack(spacing: 16) {
      Text("Deleting \(app.displayLabel)").font(.title.bold())
      ProgressView(value: Double(model.removalsDone), total: Double(max(1, model.removalsTotal))) {
        Text("\(model.removalsDone) of \(model.removalsTotal) done")
      }
      Text(
        "Keep \(model.deviceName) connected and unlocked. AppSnip checks the app list after each one."
      )
      .multilineTextAlignment(.center).foregroundStyle(.secondary)
      if model.removalsTotal > 1 {
        Button(model.stoppingRemoval ? "Stopping…" : "Stop after this app") { model.stopRemoval() }
          .disabled(model.stoppingRemoval)
      }
    }
    .frame(maxWidth: 420)
  }
}

struct RemovalHistoryView: View {
  @ObservedObject var model: AppModel
  @State private var confirmClear = false

  private var runs: [RemovalRun] {
    var runs = [RemovalRun]()
    for record in model.removals {
      if let batch = record.batch, runs.last?.records.last?.batch == batch {
        runs[runs.count - 1].records.append(record)
      } else {
        runs.append(RemovalRun(records: [record]))
      }
    }
    return runs
  }

  var body: some View {
    if model.removals.isEmpty && !model.removalLogUnavailable {
      ContentUnavailableView(
        "No deletions yet", systemImage: "clock.arrow.circlepath",
        description: Text("Apps you delete with AppSnip will appear here."))
    } else {
      ContentPage {
        HStack(alignment: .top) {
          PageHeading(
            title: "Deletion history", subtitle: "Saved only on this Mac.")
          Spacer()
          Button("Clear history…") { confirmClear = true }
            .confirmationDialog("Clear the deletion history?", isPresented: $confirmClear) {
              Button("Clear history", role: .destructive, action: model.clearRemovalHistory)
            } message: {
              Text("This only removes AppSnip’s records. Nothing on your iPhone changes.")
            }
        }
        if model.removalLogUnavailable {
          Notice(
            title: "AppSnip can’t read its deletion history",
            message: "Deleting is off until you clear the history.", warning: true)
        }
        if let note = model.removalNote {
          Notice(title: "Not every app was deleted", message: note, warning: true)
        }
        ForEach(runs) { run in
          Card {
            HStack {
              Text(run.summary).font(.title3.bold())
              Spacer()
              Text(run.records[0].date.formatted()).foregroundStyle(.secondary)
            }
            Text("\(run.records[0].device) · Free space: \(run.freeSpaceLabel)")
              .foregroundStyle(.secondary)
            ForEach(run.records) { record in
              Divider()
              HStack(alignment: .firstTextBaseline) {
                Label(record.name, systemImage: record.outcome.symbol).font(.headline)
                Text(record.version).foregroundStyle(.secondary)
                Spacer()
                Text(storageLabel(record.bytes)).monospacedDigit()
              }
              .help(record.appID)
              if record.outcome != .removed {
                Text(
                  record.outcome == .refused
                    ? record.note : "\(record.outcome.label). \(record.note)"
                )
                .fixedSize(horizontal: false, vertical: true)
              }
            }
          }
        }
        if model.source != .none {
          Button("Back to Storage Review") { model.page = .review }
        }
      }
    }
  }
}

// Newest first, like the saved history.
struct RemovalRun: Identifiable {
  var records: [RemovalRecord]
  var id: UUID { records[0].id }

  var summary: String {
    let deleted = records.filter { $0.outcome == .removed }
    guard !deleted.isEmpty else { return "Nothing deleted" }
    let bytes = deleted.compactMap(\.bytes).reduce(0, +)
    return
      "\(deleted.count) \(deleted.count == 1 ? "app" : "apps") deleted · \(storageLabel(bytes))"
  }

  var freeSpaceLabel: String {
    guard let before = records.last?.availableBefore,
      let after = records.lazy.compactMap(\.availableAfter).first
    else { return "not reported by iOS" }
    return "\(storageLabel(before)) → \(storageLabel(after))"
  }
}

extension RemovalRecord.Outcome {
  fileprivate var label: String {
    switch self {
    case .started: "In progress"
    case .removed: "Deleted"
    case .refused: "Not deleted · iOS declined"
    case .unknown: "Result unknown · not retried"
    case .notSent: "Not deleted · nothing was sent"
    }
  }

  fileprivate var symbol: String {
    switch self {
    case .started: "hourglass"
    case .removed: "checkmark.circle.fill"
    case .refused, .notSent: "xmark.circle"
    case .unknown: "questionmark.circle"
    }
  }
}
