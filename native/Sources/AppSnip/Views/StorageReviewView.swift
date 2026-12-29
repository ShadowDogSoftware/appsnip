import SwiftUI

struct StorageReviewView: View {
  @ObservedObject var model: AppModel
  let browse: (AppFilters.Policy) -> Void

  var body: some View {
    let items = model.storageReviewApps
    if items.isEmpty, let reviewed = model.changes?.reviewed, !reviewed.isEmpty {
      comparison(reviewed)
    } else if items.isEmpty {
      ContentUnavailableView {
        Label("No apps in storage review", systemImage: "checklist")
      } description: {
        Text(
          model.stale
            ? "Refresh this iPhone before starting a new review."
            : "Choose Add to review next to the apps you want to delete or compare."
        )
      } actions: {
        if model.stale {
          Button("Refresh iPhone…", action: model.refresh)
        } else {
          browseActions
        }
      }
    } else {
      ContentPage {
        PageHeading(
          title: "Review storage", subtitle: "\(model.deviceName) · \(items.count) in review")
        summary(items)
        HStack {
          browseActions
          Spacer()
          Button("Compare sizes…", systemImage: "arrow.clockwise", action: model.refresh)
            .disabled(model.busy || model.choosingDevice || model.reconnectingUsage)
          Button("Clear list", action: model.clearStorageReview)
        }
        Card {
          LazyVStack(spacing: 12) {
            ForEach(items) { app in
              row(app)
              if app.id != items.last?.id { Divider() }
            }
          }
        }
      }
    }
  }

  private func row(_ app: PhoneApp) -> some View {
    HStack(spacing: 14) {
      VStack(alignment: .leading, spacing: 6) {
        AppIdentity(app: app, subtitle: app.reason)
        if let restriction = DeletionRules.restriction(for: app) {
          Label("Won’t be deleted. \(restriction.rawValue)", systemImage: "checkmark.shield")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      VStack(alignment: .trailing, spacing: 6) {
        Text(storageLabel(app.totalBytes)).fontWeight(.semibold).monospacedDigit()
        StorageBar(app: app.appBytes, data: app.dataBytes, compact: true)
      }
      .frame(width: 85)
      KeepMenu(model: model, app: app)
      Button("Remove from list", systemImage: "xmark") { model.toggleStorageReview(app) }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
        .help("Remove from this list. The app stays on your iPhone.")
        .accessibilityLabel("Remove \(app.displayLabel) from the list")
    }
  }

  private var browseActions: some View {
    Button("Add more apps") { browse(.deletable) }
  }

  private func comparison(_ reviewed: [ScanChanges.ReviewedApp]) -> some View {
    ContentPage {
      PageHeading(
        title: "Reviewed apps · last comparison",
        subtitle: "\(model.deviceName) · \(reviewed.count) reviewed · Read-only")
      Text(
        "These results compare the two most recent scans. A missing listing doesn’t prove deletion. A smaller footprint doesn’t measure free space."
      )
      .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        browseActions
        Spacer()
        Button("Back to overview") { model.page = .overview }
      }
      LazyVStack(spacing: 12) {
        ForEach(reviewed) { item in
          Card {
            VStack(alignment: .leading, spacing: 4) {
              Text(item.name).font(.headline)
              Text(item.id).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
            LabeledContent("Before", value: storageLabel(item.before))
            if let now = item.now { LabeledContent("Now", value: storageLabel(now)) }
            Text(comparisonLabel(item.outcome)).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
  }

  private func comparisonLabel(_ outcome: ScanChanges.ReviewedApp.Outcome) -> String {
    switch outcome {
    case .measured(let delta):
      if delta == 0 { return "Still listed · same measured footprint" }
      return "Still listed · \(storageLabel(abs(delta))) \(delta < 0 ? "smaller" : "larger")"
    case .notListed: return "No longer listed by iOS"
    case .identityConflict: return "The app ID changed in capitalization. Identity is uncertain."
    case .restricted: return "Now protected or classified differently. Sizes weren’t compared."
    case .updated: return "Version or build changed. Sizes aren’t directly comparable."
    case .unknownVersion: return "Still listed · version or build information is incomplete."
    case .unknownSize: return "Still listed · a complete size measurement is unavailable."
    }
  }

  private func summary(_ items: [PhoneApp]) -> some View {
    let measured = items.filter { $0.totalBytes != nil }
    return Card {
      HStack {
        Text("Measured footprint").font(.headline)
        Spacer()
        Text(storageLabel(measured.sum(\.totalBytes))).font(.title2.bold()).monospacedDigit()
      }
      StorageBar(app: measured.sum(\.appBytes), data: measured.sum(\.dataBytes))
      if measured.count < items.count {
        Text(
          "Complete measurements: \(measured.count) of \(items.count). Totals exclude incomplete entries."
        )
        .fixedSize(horizontal: false, vertical: true)
      }
      let deletable = model.deletableApps
      HStack(alignment: .firstTextBaseline) {
        Text(
          model.removalLogUnavailable
            ? "Deleting is off because AppSnip can’t read its history. Clear it in History first."
            : "You’ll see the full list and confirm once before anything is deleted."
        )
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Spacer()
        Button(
          deletable.count == 1 ? "Delete 1 app…" : "Delete \(deletable.count) apps…",
          role: .destructive, action: model.planRemoval
        )
        .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
        .disabled(!model.canRemove)
      }
    }
  }
}
