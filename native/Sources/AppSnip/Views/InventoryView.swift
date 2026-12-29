import SwiftUI

struct AppFilters {
  enum Activity: String, CaseIterable {
    case all = "Any activity"
    case active = "Observed use"
    case unknown = "Unknown usage"
  }
  enum Storage: String, CaseIterable {
    case all = "Any size"
    case large = "App or data ≥ 500 MB"
    case gigabyte = "Total ≥ 1 GB"
    case unknown = "Size unknown"
  }
  enum Policy: String, CaseIterable {
    case all = "Any protection"
    case protected = "Protected only"
    case reviewable = "Reviewable only"
    case storageReview = "Storage review"
    case deletable = "Can be deleted"
    case savedKeeps = "Always Keep"
  }
  enum Sort: String, CaseIterable {
    case size = "Largest first"
    case data = "Most data"
    case usage = "Most active days"
    case recent = "Most recent use"
    case name = "Name A–Z"
  }

  var activity: Activity = .all
  var storage: Storage = .all
  var policy: Policy = .all
  var category: String?
  var query = ""
  var sort: Sort = .size

  func matches(_ app: PhoneApp) -> Bool {
    let observed = (app.activeDays ?? 0) > 0
    if activity == .active && !observed || activity == .unknown && observed { return false }
    if storage == .large && !app.large {
      return false
    }
    if storage == .gigabyte && (app.totalBytes ?? -1) < 1_000_000_000 { return false }
    if storage == .unknown && app.totalBytes != nil { return false }
    if policy == .protected && !app.isBlocked
      || policy == .reviewable && !app.canSelect
      || policy == .storageReview && !app.canReviewStorage
      || policy == .deletable && DeletionRules.restriction(for: app) != nil
      || policy == .savedKeeps && !app.alwaysKept
    {
      return false
    }
    if let category, category != app.category { return false }
    let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty
      || [app.displayLabel, app.id, app.category].contains {
        $0.localizedCaseInsensitiveContains(text)
      }
  }

  func ordered(_ a: PhoneApp, _ b: PhoneApp) -> Bool {
    switch sort {
    case .size where a.totalBytes != b.totalBytes:
      return (a.totalBytes ?? -1) > (b.totalBytes ?? -1)
    case .data where a.dataBytes != b.dataBytes: return (a.dataBytes ?? -1) > (b.dataBytes ?? -1)
    case .usage where a.activeDays != b.activeDays:
      return (a.activeDays ?? -1) > (b.activeDays ?? -1)
    case .recent where a.daysAgo != b.daysAgo:
      return (a.daysAgo ?? Int.max) < (b.daysAgo ?? Int.max)
    default:
      let order = a.displayLabel.localizedStandardCompare(b.displayLabel)
      return order == .orderedSame ? a.id < b.id : order == .orderedAscending
    }
  }
}

struct InventoryView: View {
  @ObservedObject var model: AppModel
  @Binding var filters: AppFilters
  @Binding var group: Decision
  @Binding var detail: PhoneApp?

  private var groups: [Decision] {
    if model.source == .demo { return [.remove, .data, .unknown, .keep] }
    if model.apps.contains(where: { $0.decision == .checkAccess }) {
      return [.data, .unknown, .checkAccess, .keep]
    }
    return [.data, .unknown, .keep]
  }

  private var visible: [PhoneApp] {
    if filters.policy == .deletable && !model.canEditUSBReview { return [] }
    return records.filter { app in
      if model.page == .suggestions && app.decision != group { return false }
      if model.page == .protected && !app.isBlocked { return false }
      if suggesting && !model.draftIDs.contains(app.id) { return false }
      return filters.matches(app)
    }.sorted(by: filters.ordered)
  }

  // An agent's suggestions for a real iPhone replace the full list until they're dealt with.
  private var suggesting: Bool {
    model.source == .usb && model.agentDraft && model.page == .apps
  }

  private var records: [PhoneApp] {
    model.page == .systemItems ? model.systemItems : model.apps
  }

  var body: some View {
    let rows = visible
    let list = model.source == .usb ? model.storageReviewIDs : model.selected
    let hidden = list.subtracting(rows.map(\.id)).count
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 13) {
        heading
        filterControls
        HStack {
          Text("\(rows.count) of \(records.count) \(model.page == .systemItems ? "items" : "apps")")
            .fontWeight(.medium)
          if hidden > 0 { Text("· \(hidden) selected outside this view") }
          Spacer()
          menu("Sort by", selection: $filters.sort).frame(width: 150)
        }
        .foregroundStyle(.secondary)
      }
      .padding(20)
      Divider()
      List(rows) { app in
        HStack(spacing: 16) {
          Button {
            detail = app
          } label: {
            AppIdentity(
              app: app,
              subtitle: model.page == .apps
                ? "\(app.category) · \(app.activityLabel)" : app.reason
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          if model.page == .apps {
            if app.alwaysKept {
              StatusPill(title: "Always Keep", symbol: "checkmark.shield", color: .secondary)
            } else {
              app.decision.badge
            }
          } else if model.page == .suggestions && model.agentDraft
            && model.draftIDs.contains(app.id)
          {
            StatusPill(title: "In draft", symbol: "sparkles", color: .indigo)
          }
          VStack(alignment: .leading, spacing: 6) {
            Text(storageLabel(app.totalBytes)).fontWeight(.semibold).monospacedDigit()
            StorageBar(app: app.appBytes, data: app.dataBytes, compact: true)
          }
          .frame(width: 85, alignment: .leading)
          if model.source == .usb && app.canReviewStorage && !model.stale
            && model.page != .protected
          {
            StorageReviewButton(model: model, app: app)
          } else if app.canSelect && !app.isProtected && model.source == .demo
            && model.page != .protected
          {
            SelectionButton(model: model, app: app)
          } else {
            Button("Details") { detail = app }
              .buttonStyle(.bordered)
              .accessibilityLabel("Details for \(app.displayLabel)")
              .frame(width: 105)
          }
        }
        .padding(.vertical, 8)
      }
      .listStyle(.inset)
      .overlay {
        if model.page == .protected && model.source == .usb
          && !model.apps.contains(where: \.isBlocked)
        {
          ContentUnavailableView(
            "No protected apps", systemImage: "checkmark.shield",
            description: Text(
              "iOS didn’t report any of your apps as work-managed or restricted, and you haven’t kept any. To protect one, open it in User Apps and choose Keep. Built-in apps are under System & Other and can’t be deleted here."
            ))
        } else if rows.isEmpty {
          ContentUnavailableView {
            Label(
              model.page == .systemItems ? "No matching items" : "No matching apps",
              systemImage: "line.3.horizontal.decrease.circle")
          } description: {
            Text(
              filters.policy == .deletable
                ? "No apps AppSnip can delete match this view. It leaves out protected apps and apps with missing details."
                : "Change the filters or browse the full inventory.")
          } actions: {
            Button(model.page == .systemItems ? "Clear filters" : "Show all apps") {
              clear()
              if model.page != .systemItems { model.page = .apps }
            }
          }
        }
      }
      Divider()
      HStack {
        if model.source == .usb && !list.isEmpty {
          Text("\(list.count) in storage review").font(.headline)
          Spacer()
          Button("Review storage") { model.page = .review }
            .buttonStyle(.borderedProminent)
        } else if !model.selected.isEmpty {
          Text(
            "\(model.selected.count) selected · \(storageLabel(model.selectedApps.sum(\.totalBytes))) estimated footprint"
          )
          .font(.headline)
          Spacer()
          Button("Review selection") { model.page = .review }
            .buttonStyle(.borderedProminent).disabled(!model.canReview)
        } else {
          Label("App size", systemImage: "circle.fill").foregroundStyle(.blue)
          Label("Documents & data", systemImage: "circle.fill").foregroundStyle(.purple)
          Spacer()
          Text("Unknown sizes excluded from estimates.").foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 13)
    }
  }

  @ViewBuilder private var heading: some View {
    if model.page == .suggestions {
      if model.agentDraft {
        HStack {
          Label(
            "Demo draft · \(model.draftIDs.count) proposed. You choose what to add.",
            systemImage: "sparkles")
          Spacer()
          Button("Dismiss") { model.dismissDraft() }
        }
      }
      Picker("Suggestion", selection: $group) {
        ForEach(groups, id: \.self) { decision in
          Text("\(decision.label) · \(model.apps.filter { $0.decision == decision }.count)").tag(
            decision)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      Text(group.guidance).foregroundStyle(.secondary)
    } else if model.page == .systemItems {
      PageHeading(
        title: "System & other items",
        subtitle:
          "Built-in apps, iOS services and records not identified as user apps. Some have no Home Screen icon. All are protected and excluded from cleanup."
      )
    } else if model.page == .protected {
      PageHeading(
        title: "Protected apps",
        subtitle: model.source == .usb
          ? "AppSnip never deletes an app without your confirmation, and never deletes apps with a Protected badge."
          : "Protection takes priority over storage or activity. These apps can’t be selected.")
    } else if suggesting {
      let items = model.apps.filter { model.draftIDs.contains($0.id) }
      HStack(alignment: .firstTextBaseline) {
        PageHeading(
          title: "Suggested by an agent",
          subtitle:
            "\(items.count) apps · \(storageLabel(items.sum(\.totalBytes))). Suggestions can be wrong, so check each one."
        )
        Spacer()
        Button("Dismiss") { model.dismissDraft() }
        Button("Add all to review") { model.reviewDraft() }
          .buttonStyle(.borderedProminent).disabled(!model.canEditUSBReview)
      }
    } else if model.source == .usb && filters.policy == .deletable {
      PageHeading(
        title: "Apps you can delete",
        subtitle:
          "Choose Add to review for each one you don’t need, then open Storage Review."
      )
    } else {
      PageHeading(
        title: model.source == .usb ? "User apps" : "All apps",
        subtitle: model.source == .usb
          ? "Add the apps you don’t need to Storage Review. Nothing is deleted until you confirm the list."
          : "Combine filters to explore the inventory. Select an app name to see the evidence.")
    }
  }

  private var filterControls: some View {
    VStack(spacing: 10) {
      filterMenus
      HStack {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("Search apps, identifiers or categories", text: $filters.query)
          .textFieldStyle(.roundedBorder)
        Button("Clear filters", action: clear).buttonStyle(.link)
      }
    }
  }

  private var filterMenus: some View {
    HStack {
      menu("Activity", selection: $filters.activity)
      menu("Storage", selection: $filters.storage)
      if model.page != .systemItems {
        Picker("Protection", selection: $filters.policy) {
          Text(AppFilters.Policy.all.rawValue).tag(AppFilters.Policy.all)
          Text(AppFilters.Policy.protected.rawValue).tag(AppFilters.Policy.protected)
          if model.source == .usb {
            Text(AppFilters.Policy.storageReview.rawValue).tag(AppFilters.Policy.storageReview)
            if model.page == .apps {
              Text(AppFilters.Policy.deletable.rawValue).tag(AppFilters.Policy.deletable)
                .disabled(!model.canEditUSBReview)
            }
            if model.page != .suggestions {
              Text(AppFilters.Policy.savedKeeps.rawValue).tag(AppFilters.Policy.savedKeeps)
            }
          } else if model.source == .demo {
            Text(AppFilters.Policy.reviewable.rawValue).tag(AppFilters.Policy.reviewable)
          }
        }
        .labelsHidden()
        .help("Protection")
      }
      Picker("App type", selection: $filters.category) {
        Text("Any app type").tag(String?.none)
        ForEach(Set(records.map(\.category)).sorted(), id: \.self) { category in
          Text(category).tag(Optional(category))
        }
      }
      .labelsHidden()
    }
  }

  private func menu<T: CaseIterable & RawRepresentable & Hashable>(
    _ title: String, selection: Binding<T>
  ) -> some View
  where T.RawValue == String {
    Picker(title, selection: selection) {
      ForEach(Array(T.allCases), id: \.self) { item in Text(item.rawValue).tag(item) }
    }
    .labelsHidden()
    .help(title)
  }

  private func clear() {
    filters = AppFilters(sort: filters.sort)
  }
}
