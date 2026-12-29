import SwiftUI

struct RootView: View {
  @ObservedObject var model: AppModel
  @State private var detail: PhoneApp?
  @State private var filters = AppFilters()
  @State private var group: Decision = .remove
  @State private var confirmDisconnect = false
  @State private var confirmRefresh = false

  var body: some View {
    NavigationSplitView {
      sidebar
        .navigationSplitViewColumnWidth(min: 195, ideal: 210, max: 250)
        .disabled(model.busy || model.running)
    } detail: {
      Group {
        if model.running {
          SimulationProgress(model: model)
        } else if let app = model.removing {
          RemovalProgress(model: model, app: app)
        } else if model.busy {
          ProgressView("Reading inventory and preparing suggestions…")
            .accessibilityAddTraits(.updatesFrequently)
        } else {
          VStack(spacing: 0) {
            if model.stale {
              Notice(
                title: "Previous snapshot · refresh failed",
                message: "Showing the last successful result, not a current scan.", warning: true
              )
              .padding([.horizontal, .top])
            } else if model.needsRescan {
              Notice(
                title: "Scan this iPhone again",
                message:
                  "The app list may have changed. Go to Overview and choose Refresh. AppSnip keeps your review list.",
                warning: true
              )
              .padding([.horizontal, .top])
            } else if model.source == .usb && model.keepsUnavailable {
              Notice(
                title: "Always Keep is unavailable",
                message:
                  "AppSnip couldn’t read saved keeps. All apps stay protected. Check your Mac keychain, then refresh.",
                warning: true
              )
              .padding([.horizontal, .top])
            }
            page.id(model.page)
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(nsColor: .windowBackgroundColor))
      .navigationTitle(model.running ? "Simulation" : title(model.page))
      .toolbar { toolbar }
    }
    .sheet(item: $detail) { app in
      AppDetails(model: model, app: app)
    }
    .sheet(
      isPresented: Binding(
        get: { model.usageStep != nil },
        set: { if !$0 { model.cancelUsage() } })
    ) {
      UsageSetupView(model: model)
    }
    .sheet(
      item: Binding(get: { model.removalPlan }, set: { if $0 == nil { model.cancelRemoval() } })
    ) { plan in
      RemovalSheet(model: model, plan: plan)
    }
    .alert(
      "Allow \(model.agentRequest?.name ?? "an agent") to see your apps?",
      isPresented: .constant(model.agentRequest != nil), presenting: model.agentRequest
    ) { client in
      Button("Allow") { model.answerAgent(client, allow: true) }
      Button("Don’t Allow", role: .cancel) { model.answerAgent(client, allow: false) }
    } message: { _ in
      Text(
        "It will see the names, sizes, warnings and any usage of apps you could delete. If it uses an online AI service, that service may see them too. It can suggest apps, but only you can delete them."
      )
    }
    .alert(
      "AppSnip",
      isPresented: Binding(
        get: { model.error != nil }, set: { if !$0 { model.error = nil } }
      )
    ) {
      Button("OK") { model.error = nil }
    } message: {
      Text(model.error ?? "")
    }
    .confirmationDialog("Close this inventory?", isPresented: $confirmDisconnect) {
      Button("Disconnect") { model.disconnect() }
    } message: {
      Text("Leave this review and return to setup. Nothing on your iPhone will change.")
    }
    .confirmationDialog("Refresh the inventory?", isPresented: $confirmRefresh) {
      Button("Refresh and clear selection") {
        model.refresh()
      }
    } message: {
      Text("You'll need to review the new results and select apps again.")
    }
    .sheet(
      isPresented: Binding(
        get: { model.choosingDevice },
        set: { if !$0 && model.choosingDevice { model.cancelDeviceChoice() } }
      )
    ) {
      VStack(alignment: .leading, spacing: 18) {
        PageHeading(
          title: "Which iPhone is connected?",
          subtitle:
            "Connect only one unlocked iPhone. For a new phone, confirm Trust in Finder and on the iPhone first."
        )
        Text(
          model.needsRescan
            ? "Refresh reads the app list on \(model.deviceName) again and keeps your review list. Switching clears it and ends temporary keeps."
            : model.storageReviewIDs.isEmpty
              ? "Refresh compares apps on \(model.deviceName). Switching starts a separate scan and ends temporary keeps. Both clear your storage review list."
              : "Refresh compares sizes for your review on \(model.deviceName). Starting a scan clears the list. Switching also clears temporary keeps and skips the comparison."
        )
        .fixedSize(horizontal: false, vertical: true)
        HStack {
          Button("Cancel", action: model.cancelDeviceChoice).keyboardShortcut(.cancelAction)
          Spacer()
          Button("Switch & scan", action: model.switchPhone)
          Button("Refresh same iPhone", action: model.scanUSB).buttonStyle(.borderedProminent)
        }
      }.padding(24).frame(width: 490)
    }
    .onChange(of: model.lastScan) {
      detail = nil
      filters = AppFilters()
      group = model.firstSuggestion
    }
    .onChange(of: model.apps) {
      if let current = detail, current.isUSBUserApp {
        detail = model.apps.first { $0.id == current.id }
      }
      if model.source == .usb && !model.apps.contains(where: { $0.decision == group }) {
        group = model.firstSuggestion
      }
    }
    .onChange(of: model.page) { old, new in
      if old == .systemItems || new == .systemItems { filters = AppFilters() }
      if new == .suggestions && filters.policy == .savedKeeps { filters.policy = .all }
      if new != .apps && filters.policy == .deletable { filters.policy = .all }
    }
    .onChange(of: model.draftRevision) {
      if model.agentDraft {
        filters = AppFilters()
        if model.source == .demo { group = .remove }
      }
    }
  }

  @ViewBuilder private var page: some View {
    switch model.page {
    case .connect:
      SetupView(model: model)
    case .overview:
      Overview(model: model, detail: $detail) { decision in
        filters = AppFilters()
        group = decision
        model.page = .suggestions
      } exploreUnknown: {
        filters = AppFilters()
        filters.activity = .unknown
        model.page = .apps
      } exploreLargeUnknown: {
        filters = AppFilters(activity: .unknown, storage: .large)
        group = .unknown
        model.page = .suggestions
      }
    case .suggestions, .apps, .protected, .systemItems:
      InventoryView(model: model, filters: $filters, group: $group, detail: $detail)
    case .review:
      if model.source == .usb {
        StorageReviewView(model: model) { policy in
          filters = AppFilters(policy: policy, sort: filters.sort)
          model.page = .apps
        }
      } else {
        ReviewView(model: model)
      }
    case .history:
      if model.source == .demo {
        HistoryView(model: model)
      } else {
        RemovalHistoryView(model: model)
      }
    case .privacy:
      PrivacyView(model: model, confirmDisconnect: $confirmDisconnect)
    case .agents:
      AgentView(model: model)
    }
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        SymbolTile(symbol: "scissors", side: 39)
        VStack(alignment: .leading, spacing: 0) {
          Text("AppSnip").font(.title.bold())
          Text("by Shadowdog").font(.callout).foregroundStyle(.secondary)
        }
      }
      .padding(17)
      ScrollView {
        VStack(alignment: .leading, spacing: 4) {
          section("Workspace")
          if model.source == .none {
            link(.connect, "iphone")
          } else {
            link(.overview, "square.grid.2x2")
            if model.source == .demo || model.apps.contains(where: { $0.decision != .protected }) {
              link(.suggestions, "sparkles", count: model.apps.filter(\.canSelect).count)
            }
            link(.apps, "square.grid.3x3", count: model.apps.count)
            link(.protected, "checkmark.shield")
            if !model.systemItems.isEmpty {
              link(.systemItems, "gearshape", count: model.systemItems.count)
            }
          }
          if model.source == .usb {
            link(.review, "checklist", count: model.storageReviewIDs.count)
            link(.history, "clock.arrow.circlepath")
          } else {
            section("Cleanup")
            if model.source == .demo {
              link(.review, "checklist", count: model.selected.count)
            }
            link(.history, "clock.arrow.circlepath")
          }
          section("Settings")
          link(.privacy, "lock")
          if model.source != .none {
            link(.agents, "point.3.connected.trianglepath.dotted")
          }
        }
        .padding(.horizontal, 10)
        .padding(.bottom)
      }
      if model.source != .none {
        Divider()
        HStack(spacing: 12) {
          PhoneArt(width: 22)
          VStack(alignment: .leading, spacing: 4) {
            Text(model.deviceName).font(.headline).lineLimit(2)
            Text(model.source.label).font(.callout).foregroundStyle(.secondary)
          }
        }
        .padding(16)
      }
    }
  }

  private func section(_ title: String) -> some View {
    Text(title)
      .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
      .padding(.leading, 10).padding(.top, 12).padding(.bottom, 2)
      .accessibilityAddTraits(.isHeader)
  }

  private func title(_ page: Page) -> String {
    if model.source == .usb {
      if page == .apps { return "User Apps" }
      if page == .review { return "Storage Review" }
    }
    return page.title
  }

  private func link(_ page: Page, _ symbol: String, count: Int = 0) -> some View {
    let current = page == model.page
    return Button {
      model.page = page
    } label: {
      HStack(spacing: 9) {
        Image(systemName: symbol).frame(width: 17)
          .foregroundStyle(current ? Color.white : .accentColor)
        Text(page == .privacy ? "Privacy" : title(page))
        Spacer(minLength: 2)
        if count > 0 {
          Text("\(count)").font(.callout.monospacedDigit())
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(.primary.opacity(0.12), in: Capsule())
        }
      }
      .font(.body.weight(.medium))
      .foregroundStyle(current ? Color.white : .primary)
      .padding(.horizontal, 10).padding(.vertical, 9)
      .background(current ? Color.blue : .clear, in: .rect(cornerRadius: 9))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(model.needsDemoRecheck && page != .history && page != .privacy)
    .accessibilityAddTraits(current ? .isSelected : [])
  }

  @ToolbarContentBuilder private var toolbar: some ToolbarContent {
    if !model.busy && !model.running && model.source != .none {
      ToolbarItem {
        StatusPill(
          title: model.source.label, symbol: model.source == .demo ? "play.circle" : "lock")
      }
      if [.overview, .suggestions, .apps, .protected, .systemItems].contains(model.page) {
        ToolbarItemGroup {
          Button("Refresh", systemImage: "arrow.clockwise") {
            if model.selected.isEmpty {
              model.refresh()
            } else {
              confirmRefresh = true
            }
          }
          .keyboardShortcut("r", modifiers: .command)
          .help("Refresh inventory")
          if model.source == .usb && !model.storageReviewIDs.isEmpty {
            Button("Review (\(model.storageReviewIDs.count))", systemImage: "checklist") {
              model.page = .review
            }
            .labelStyle(.titleAndIcon)
          } else if model.source == .demo {
            Button("Review (\(model.selected.count))", systemImage: "checklist") {
              model.page = .review
            }
            .labelStyle(.titleAndIcon)
            .disabled(!model.canReview)
          }
        }
      }
      ToolbarItem {
        Button("Disconnect", systemImage: "eject") { confirmDisconnect = true }
          .help("Disconnect and return to setup")
      }
    }
  }
}

extension Page {
  fileprivate var title: String {
    switch self {
    case .connect: "Get Started"
    case .overview: "Overview"
    case .suggestions: "Suggestions"
    case .apps: "All Apps"
    case .protected: "Protected"
    case .systemItems: "System & Other"
    case .review: "Review"
    case .history: "History"
    case .privacy: "Privacy & Connections"
    case .agents: "Agent Access"
    }
  }
}

extension Source {
  var label: String {
    switch self {
    case .none: "Not connected"
    case .demo: "Demo · Simulation only"
    case .usb: "Connected by USB"
    }
  }
}
