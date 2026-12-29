import SwiftUI

struct ReviewView: View {
  @ObservedObject var model: AppModel
  @State private var backup = false
  @State private var loss = false
  @State private var recovered: Set<String> = []
  @State private var signoff: DemoReview?

  private var ready: Bool {
    model.source == .demo && model.canReview && !model.selected.isEmpty
      && model.selectedApps.allSatisfy { $0.canSelect && !$0.isProtected }
      && Set(model.selectedApps.map(\.id)) == model.selected
      && backup && model.demoBackup != nil && loss && recovered == model.selected
  }

  var body: some View {
    if model.source != .demo || model.selectedApps.isEmpty {
      ContentUnavailableView {
        Label("Nothing selected", systemImage: "checklist")
      } description: {
        Text(
          model.source == .demo
            ? "Add individual apps from Suggestions, or keep everything."
            : "This inventory is read-only. Only the fictional demo supports a cleanup simulation.")
      } actions: {
        Button("View suggestions") { model.page = .suggestions }
      }
    } else {
      ContentPage {
        PageHeading(
          title: "Review your selection",
          subtitle:
            "\(model.selected.count) selected for \(model.deviceName) · \(storageLabel(model.selectedApps.sum(\.totalBytes))) estimated footprint"
        )
        Notice(
          title: "Deletion is not offloading.",
          message:
            "Real deletion removes local data. Reinstalling may not restore files, progress, purchases or account access. All checks below refer to the fictional demo.",
          warning: true)
        Card {
          ForEach(model.selectedApps) { app in
            HStack(alignment: .top) {
              AppIdentity(app: app, subtitle: app.reason, showIdentifier: true)
              VStack(alignment: .trailing, spacing: 7) {
                Text(storageLabel(app.totalBytes)).fontWeight(.semibold)
                Button("Remove from list") { model.toggle(app) }
                  .buttonStyle(.link)
                  .accessibilityLabel("Remove \(app.name) from review")
              }
            }
            Toggle(recoveryPrompt(for: app), isOn: recoveryBinding(app.id))
            if app.id != model.selectedApps.last?.id { Divider() }
          }
        }
        Card {
          if let issue = model.backupIssue(for: model.demoBackup) {
            Notice(title: "Backup check blocked", message: issue, warning: true)
          } else if let evidence = model.demoBackup {
            LabeledContent(
              "Fictional backup · \(model.deviceName)",
              value: evidence.completedAt.formatted(date: .abbreviated, time: .shortened))
            Toggle(
              "I confirm this encrypted demo backup is less than 24 hours old and includes the latest important changes.",
              isOn: $backup)
          }
          Divider()
          Toggle(
            "I accept possible permanent data loss. A backup doesn’t guarantee recovery.",
            isOn: $loss)
        }
        HStack {
          Button("Cancel review", action: model.cancelReview)
            .keyboardShortcut(.cancelAction)
            .disabled(signoff != nil)
          Spacer()
          Button("Continue to sign-off") {
            signoff = model.demoReview
          }
          .buttonStyle(.borderedProminent)
          .disabled(!ready || model.backupIssue(for: model.demoBackup) != nil)
        }
        Text("Simulation only. AppSnip never asks for a backup password or changes a real iPhone.")
          .foregroundStyle(.secondary)
      }
      .toggleStyle(.checkbox)
      .onChange(of: model.selectedApps) { reset() }
      .onChange(of: model.lastScan) { reset() }
      .onChange(of: model.demoBackup) { reset() }
      .sheet(item: $signoff) { plan in
        DemoConfirmation(model: model, plan: plan, ready: ready) { verifyOwner, loseFirstReply in
          model.simulateRemoval(
            review: backup ? plan : nil, loss: loss, recovered: recovered, verifyOwner: verifyOwner,
            loseFirstReply: loseFirstReply)
        } cancel: {
          model.cancelOwnerCheck()
          signoff = nil
        }
      }
    }
  }

  private func recoveryPrompt(for app: PhoneApp) -> String {
    switch app.demoEligibility?.recovery {
    case .independentlyVerified:
      "I checked that I can restore \(app.displayLabel) and its important data."
    case .redownloadable:
      "I can download \(app.displayLabel) again and it has no unique local data."
    case .unknown, nil:
      "Recovery is unverified for \(app.displayLabel)."
    }
  }

  private func recoveryBinding(_ id: String) -> Binding<Bool> {
    Binding(
      get: { recovered.contains(id) },
      set: { checked in
        if checked { recovered.insert(id) } else { recovered.remove(id) }
      })
  }

  private func reset() {
    signoff = nil
    recovered = []
    backup = false
    loss = false
  }

}

struct DemoConfirmation: View {
  @ObservedObject var model: AppModel
  let plan: DemoReview
  let ready: Bool
  let confirm: (Bool, Bool) -> Void
  let cancel: () -> Void
  @State private var verifyOwner = false
  @State private var loseFirstReply = false

  var body: some View {
    let count = plan.apps.count
    let noun = count == 1 ? "app" : "apps"
    return VStack(alignment: .leading, spacing: 12) {
      PageHeading(
        title: "Confirm simulation",
        subtitle: "Simulate deleting \(count) \(noun) from \(plan.device)?")
      LabeledContent(
        "Fictional encrypted backup",
        value: plan.backup.completedAt.formatted(date: .abbreviated, time: .shortened))
      Divider()
      ScrollView {
        VStack(spacing: 10) {
          ForEach(plan.apps) { app in
            AppIdentity(
              app: app, subtitle: "\(storageLabel(app.totalBytes)) · \(app.reason)",
              showIdentifier: true)
          }
        }
      }
      .scrollIndicators(.visible)
      Notice(
        title: "Simulation only",
        message:
          "Only this fictional list changes. Real deletion can permanently erase local data."
      )
      VStack(alignment: .leading, spacing: 5) {
        Toggle("Practice Mac authentication", isOn: $verifyOwner)
        Text(
          "If selected, macOS may ask for Touch ID or your Mac password. AppSnip receives neither."
        )
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Toggle("Simulate a lost reply after the first app", isOn: $loseFirstReply)
          .padding(.top, 3)
        if loseFirstReply {
          Text("The run will stop. Check the fictional phone again in History without retrying.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
      }
      .toggleStyle(.checkbox)
      .disabled(model.checkingOwner)
      HStack {
        Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
        Spacer()
        if model.checkingOwner {
          ProgressView("Waiting for macOS…").controlSize(.small)
        } else {
          Button(
            verifyOwner
              ? "Verify & simulate deleting \(count) \(noun)"
              : "Simulate deleting \(count) \(noun)",
            role: .destructive
          ) {
            confirm(verifyOwner, loseFirstReply)
          }
          .buttonStyle(.borderedProminent)
          .disabled(!ready)
        }
      }
    }
    .onDisappear { model.cancelOwnerCheck() }
    .padding(22)
    .frame(width: 620, height: 530)
  }
}

struct SimulationProgress: View {
  @ObservedObject var model: AppModel
  @State private var stopping = false

  var body: some View {
    VStack(spacing: 20) {
      SymbolTile(symbol: "arrow.triangle.2.circlepath", side: 58)
      Text("Simulating one app at a time").font(.title.bold())
      Text(model.deviceName).foregroundStyle(.secondary)
      ProgressView(value: Double(model.completed), total: Double(max(1, model.total))) {
        Text("\(model.completed) of \(model.total) completed")
      }
      Button(stopping ? "Stopping…" : "Stop after current app") {
        stopping = true
        model.stop()
      }
      .disabled(stopping)
      Text("Stopping prevents further requests. It won’t undo a change already in progress.")
        .multilineTextAlignment(.center).foregroundStyle(.secondary)
    }
    .frame(maxWidth: 420)
  }
}

struct HistoryView: View {
  @ObservedObject var model: AppModel

  var body: some View {
    if model.receipts.isEmpty {
      ContentUnavailableView(
        "No cleanups yet", systemImage: "clock.arrow.circlepath",
        description: Text("Simulation receipts will appear here."))
    } else {
      ContentPage {
        PageHeading(
          title: "Simulation history",
          subtitle: "These receipts describe fictional inventory changes only.")
        ForEach(model.receipts) { receipt in
          Card {
            HStack {
              Label(
                receipt.message,
                systemImage: receipt.verified ? "checkmark.circle.fill" : "pause.circle.fill"
              )
              .font(.title3.bold())
              Spacer()
              Text(receipt.date.formatted()).foregroundStyle(.secondary)
            }
            LabeledContent(
              "Inventory before → last verified", value: "\(receipt.before) → \(receipt.after) apps"
            )
            LabeledContent(
              "Removed footprint",
              value: receipt.removed.isEmpty
                ? "None" : storageLabel(receipt.removed.sum(\.totalBytes)))
            LabeledContent("Change in available space", value: "Not measured")
            outcomes(receipt.removed, "Removed in demo")
            if let refused = receipt.refused {
              outcomes([refused], "Refused · still installed in demo")
            }
            if let unverified = receipt.unverified {
              outcomes([unverified], "Result unknown · not retried")
              if let result = receipt.recheck {
                let count = receipt.after - (result == .notListed ? 1 : 0)
                Label(
                  result == .listed
                    ? "Recheck: still listed · \(count) apps"
                    : "Recheck: no longer listed · \(count) apps",
                  systemImage: "list.bullet.clipboard")
                Text("This later check doesn’t prove what happened during the original request.")
                  .font(.callout).foregroundStyle(.secondary)
              } else if model.journal.pendingRecheck?.id == receipt.id {
                Text("Review is paused. Check the fictional phone’s current list without retrying.")
                  .fixedSize(horizontal: false, vertical: true)
                Button("Recheck demo inventory") { model.recheckDemo(receiptID: receipt.id) }
                  .buttonStyle(.borderedProminent)
              }
            }
            outcomes(receipt.skipped, "Skipped")
          }
        }
        if model.source != .none && !model.needsDemoRecheck {
          Button("Back to overview") { model.page = .overview }
        }
      }
    }
  }

  @ViewBuilder private func outcomes(_ apps: [PhoneApp], _ title: String) -> some View {
    if !apps.isEmpty {
      Divider()
      Text("\(title) · \(apps.count)").font(.headline)
      ForEach(apps) { app in
        AppIdentity(app: app, subtitle: storageLabel(app.totalBytes), showIdentifier: true)
      }
    }
  }
}
