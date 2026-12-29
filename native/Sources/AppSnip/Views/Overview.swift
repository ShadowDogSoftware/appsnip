import SwiftUI

struct Overview: View {
  @ObservedObject var model: AppModel
  @Binding var detail: PhoneApp?
  let suggest: (Decision) -> Void
  let exploreUnknown: () -> Void
  let exploreLargeUnknown: () -> Void
  @State private var showingChanges = false

  var body: some View {
    ContentPage {
      storage
      if let changes = model.changes {
        Card {
          HStack {
            Label("Since the previous scan", systemImage: "arrow.triangle.2.circlepath")
              .font(.title3.bold())
            Spacer()
            Button("View changes") { showingChanges = true }
              .sheet(isPresented: $showingChanges) { ScanChangesView(changes: changes) }
          }
          Text(
            "\(changes.added.count) new · \(changes.absent.count) no longer listed · \(changes.updated.count) updated · \(changes.unchanged.count) unchanged · \(changes.unknown.count) uncertain"
          )
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          if !changes.reviewed.isEmpty && model.storageReviewIDs.isEmpty {
            Button("Compare reviewed apps (\(changes.reviewed.count))") { model.page = .review }
          }
        }
      }
      if !model.systemItems.isEmpty {
        HStack {
          Text(
            "\(model.systemItems.count) system and unclassified items are kept separate from user apps."
          )
          .foregroundStyle(.secondary)
          Spacer()
          Button("View items") { model.page = .systemItems }.buttonStyle(.link)
        }
      }
      HStack(alignment: .top, spacing: 16) {
        VStack(spacing: 16) {
          if model.source == .demo {
            suggestions(.remove, "Consider removing")
          } else {
            readOnlySummary
          }
          if model.source == .demo || model.apps.contains(where: { $0.decision == .data }) {
            suggestions(.data, "Review data instead")
          }
          if model.apps.contains(where: { $0.decision == .unknown }) {
            suggestions(.unknown, "Needs information")
          }
        }
        VStack(spacing: 16) {
          insights
          Card {
            Label(
              "\(model.apps.filter(\.isBlocked).count) protected apps",
              systemImage: "checkmark.shield.fill"
            )
            .font(.title3.bold())
            Text(
              model.source == .usb
                ? "AppSnip won’t delete apps you keep or apps iOS reports as managed or restricted."
                : "Keep rules and unresolved risks take priority over size or activity."
            )
            .foregroundStyle(.secondary)
            Button("View protections") { model.page = .protected }
          }
        }
        .frame(width: 250)
      }
    }
  }

  private var readOnlySummary: some View {
    let measured = model.apps.filter { $0.totalBytes != nil }
    let items =
      measured.isEmpty
      ? model.apps : measured.sorted { ($0.totalBytes ?? -1) > ($1.totalBytes ?? -1) }
    return Card {
      HStack {
        Label(
          measured.isEmpty ? "Inventory" : "Largest measured apps", systemImage: "square.grid.2x2"
        )
        .font(.title3.bold())
        Spacer()
        Button("See all") { model.page = .apps }.buttonStyle(.link)
      }
      Text(
        "User apps reported by iOS. Initials appear when the phone doesn’t provide an icon. The list may be incomplete."
      )
      .foregroundStyle(.secondary)
      if model.activity != nil {
        let largeUnknown = model.apps.filter { $0.decision == .unknown && $0.large }
        if !largeUnknown.isEmpty {
          Notice(
            title: "\(largeUnknown.count) large apps with unknown use",
            message:
              "App or data size is at least 500 MB. Check these apps first, but don’t assume they went unused."
          )
          Button("Explore large apps with unknown use") { exploreLargeUnknown() }
            .buttonStyle(.link)
        }
      }
      ForEach(items.prefix(4)) { app in overviewRow(app) }
      if model.source == .usb && !model.stale && model.apps.contains(where: \.canReviewStorage) {
        Divider()
        if model.storageReviewIDs.isEmpty {
          Button("Choose apps to review") { model.page = .apps }
            .buttonStyle(.borderedProminent)
        } else {
          Button("Review storage (\(model.storageReviewIDs.count))") { model.page = .review }
            .buttonStyle(.borderedProminent)
        }
      }
    }
  }

  private var storage: some View {
    let measured = model.apps.filter { $0.appBytes != nil && $0.dataBytes != nil }
    return Card(inset: 23) {
      HStack(spacing: 24) {
        PhoneArt()
        VStack(alignment: .leading, spacing: 10) {
          HStack {
            Text(model.deviceName).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            if model.source == .usb {
              Spacer()
              Button("Switch iPhone…", action: model.refresh).buttonStyle(.link)
            }
          }
          if !model.deviceDetail.isEmpty {
            Text(model.deviceDetail).foregroundStyle(.secondary)
          }
          HStack {
            Text("\(model.apps.count) apps · \(measured.count) measured")
            if let date = model.lastScan {
              Text(
                "· Scanned \(date.formatted(date: .abbreviated, time: .shortened))"
              )
            }
          }
          .foregroundStyle(.secondary)
          HStack(alignment: .firstTextBaseline) {
            Text(storageLabel(measured.sum(\.totalBytes))).font(.title2.bold()).monospacedDigit()
            Text("Measured app footprint · Not device capacity").foregroundStyle(.secondary)
          }
          .padding(.top, 4)
          StorageBar(app: measured.sum(\.appBytes), data: measured.sum(\.dataBytes))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  private func suggestions(_ decision: Decision, _ title: String) -> some View {
    let items = model.apps.filter { $0.decision == decision }
    let preview = items.sorted { ($0.totalBytes ?? -1) > ($1.totalBytes ?? -1) }.prefix(3)
    return Card {
      HStack {
        Label(title, systemImage: decision.symbol).font(.title3.bold())
        Spacer()
        if !items.isEmpty {
          Button("See all") { suggest(decision) }.buttonStyle(.link)
            .accessibilityLabel("See all: \(title)")
        }
      }
      if items.isEmpty {
        Text(
          decision == .remove
            ? "Nothing meets the review criteria. Keeping everything is fine."
            : "No data suggestions. Compare measured sizes in All Apps."
        )
        .foregroundStyle(.secondary)
        Button("Browse all apps") { model.page = .apps }
      }
      ForEach(preview) { app in overviewRow(app) }
      if decision == .remove && !items.isEmpty {
        Divider()
        HStack {
          Text("\(storageLabel(items.sum(\.totalBytes))) estimated footprint")
            .font(.callout.weight(.medium))
          Spacer()
          Button("Review suggestions") { suggest(.remove) }
            .buttonStyle(.borderedProminent)
        }
      }
    }
  }

  @ViewBuilder private func overviewRow(_ app: PhoneApp) -> some View {
    Divider()
    Button {
      detail = app
    } label: {
      HStack(spacing: 11) {
        AppIdentity(app: app, subtitle: app.reason)
        Text(storageLabel(app.totalBytes)).fontWeight(.semibold).monospacedDigit()
        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private var insights: some View {
    Card {
      Label("Usage insights", systemImage: "chart.bar.fill").font(.title3.bold())
      if let activity = model.activity {
        if model.source == .usb {
          Text("Synced · window ending \(activity.windowEnd)")
            .font(.callout).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 3) {
          Text("\(activity.observedApps) / \(model.apps.count) apps").font(.title.bold())
          Text("With observed activity").foregroundStyle(.secondary)
        }
        if activity.windowDays > 0 {
          VStack(alignment: .leading, spacing: 8) {
            Text("Index coverage · \(activity.indexedDays) of \(activity.windowDays) days")
              .font(.callout.weight(.medium))
            if activity.windowDays <= 60 {
              LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 10), spacing: 4
              ) {
                ForEach(0..<activity.windowDays, id: \.self) { index in
                  RoundedRectangle(cornerRadius: 4)
                    .fill(
                      index < activity.indexedDays
                        ? Color.blue.opacity(0.72) : Color.secondary.opacity(0.15)
                    )
                    .aspectRatio(1, contentMode: .fit)
                }
              }
              .accessibilityHidden(true)
              .help("Total days indexed, not a timeline of use")
            } else {
              ProgressView(
                value: Double(min(max(activity.indexedDays, 0), activity.windowDays)),
                total: Double(activity.windowDays)
              )
              .accessibilityHidden(true)
            }
          }
        }
        Text(
          "\(activity.matchedDays) days with matching events · \(activity.unmatchedGains) unmatched events · \(activity.skippedRecords) skipped records"
        )
        .font(.callout).foregroundStyle(.secondary)
      } else {
        if model.source == .usb {
          if model.usageSkipped {
            Text("Usage insights are off. You can set them up under Privacy anytime.")
            Button("Privacy & Connections") { model.page = .privacy }
          } else {
            UsageActions(model: model)
          }
        } else {
          Text("No activity summary. You can still compare sizes and review protections.")
        }
      }
      Divider()
      Text("Missing activity doesn’t mean an app went unused.").foregroundStyle(.secondary)
      Button("Explore unknown usage", action: exploreUnknown).buttonStyle(.link)
    }
    .lineLimit(nil)
    .fixedSize(horizontal: false, vertical: true)
  }
}

struct ScanChangesView: View {
  let changes: ScanChanges
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      PageHeading(
        title: "Changes since the previous scan",
        subtitle:
          "User apps on this iPhone only. A missing listing doesn’t prove deletion or recovered space."
      )
      List {
        section("Newly listed", changes.added)
        section("No longer listed", changes.absent)
        section("Version or build changed", changes.updated)
        section("Incomplete version information", changes.unknown)
        section("Same version and build", changes.unchanged)
      }
      HStack {
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 560, height: 485)
  }

  @ViewBuilder
  private func section(_ title: String, _ entries: [ScanChanges.Entry]) -> some View {
    if !entries.isEmpty {
      Section("\(title) · \(entries.count)") {
        ForEach(entries) { item in
          VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
              Text(item.name).font(.headline)
              Spacer()
              Text(item.version).foregroundStyle(.secondary)
            }
            Text(item.id).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
          }
          .padding(.vertical, 4)
          .accessibilityElement(children: .combine)
        }
      }
    }
  }
}
