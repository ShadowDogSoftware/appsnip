import SwiftUI

struct UsageActions: View {
  @ObservedObject var model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      actions
    }
    .lineLimit(nil)
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private var actions: some View {
    if model.reconnectingUsage {
      ProgressView("Checking usage insights…")
      Button("Continue without usage", action: model.skipUsage)
    } else if let checked = model.usageChecked {
      Text("Last checked \(checked.formatted(date: .abbreviated, time: .shortened))")
        .foregroundStyle(.secondary)
      if model.rememberedPhone {
        Text(
          "Usage insights reconnect when you scan this iPhone. Disconnect insights to forget it.")
      }
      HStack {
        Button("Check again", action: model.startUsage)
        Button("Disconnect insights", action: model.clearUsage)
      }
    } else if model.stale {
      Text("Refresh your iPhone inventory before connecting usage insights.")
    } else {
      if let issue = model.reconnectIssue {
        Text(issue.message)
      } else {
        Text("Use Screen Time on this Mac to see recent app activity. This is optional.")
      }
      Button(
        model.reconnectIssue == nil ? "Set up usage insights…" : "Review connection…",
        action: model.startUsage
      )
      .buttonStyle(.borderedProminent)
      if model.page == .overview {
        Button("Not now", action: model.skipUsage)
      }
    }
  }
}

struct UsageSetupView: View {
  @ObservedObject var model: AppModel
  @State private var settingsError = false
  @State private var remember = false

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 12) {
        SymbolTile(symbol: "chart.bar.fill", color: .indigo, side: 45)
        PageHeading(title: "Usage insights", subtitle: "Optional · On this Mac only")
      }
      Divider()
      ViewThatFits(in: .vertical) {
        instructions
        ScrollView { instructions }
      }
      Divider()
      controls
    }
    .padding(24)
    .frame(width: 530)
    .frame(maxHeight: 520)
  }

  private var phoneModel: String { model.phoneModel ?? "iPhone" }

  private var instructions: some View {
    VStack(alignment: .leading, spacing: 12) {
      switch model.usageStep {
      case .setup:
        Text(
          "Use synced Screen Time to show days with observed use for the apps in your current scan."
        )
        step(
          "1", "On your iPhone",
          "Open Settings → Screen Time. Check App & Website Activity and Share Across Devices under Manage Screen Time."
        )
        step(
          "2", "On your Mac",
          "Use the same Apple Account. Check Screen Time sharing, then look for this iPhone in App & Website Activity."
        )
        Button("Open Screen Time settings…", systemImage: "arrow.up.forward.app") {
          if let settings = URL(
            string: "x-apple.systempreferences:com.apple.Screen-Time-Settings.extension")
          {
            settingsError = !NSWorkspace.shared.open(settings)
          } else {
            settingsError = true
          }
        }
        if settingsError {
          Text("Open System Settings → Screen Time manually.").foregroundStyle(.secondary)
        }
        Notice(
          title: "Already set up? Go straight to Check connection.",
          message:
            "Sharing may also sync schedules and limits. AppSnip checks device metadata first. It won’t read app activity until you confirm the phone."
        )
      case .checking:
        ProgressView("Matching this scan with synced device information…")
      case .choose(let peers):
        Text("Which one is \(model.deviceName)?").font(.title2.bold())
        Text(
          peers.contains { $0.name == nil }
            ? "This Mac has activity from more than one device that could be it. Screen Time didn’t share all of their names."
            : "This Mac has activity from more than one device that could be it.")
        let likely = UsagePeer.likely(peers)
        ForEach(peers) { peer in
          let title = peer.title(model: phoneModel)
          Card(inset: 14) {
            HStack(spacing: 14) {
              VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                  Text(title).font(.headline)
                  if peer == likely {
                    StatusPill(
                      title: "Likely \(model.deviceName)", symbol: "checkmark.circle", color: .green
                    )
                  }
                }
                Text(peer.summary).font(.callout).foregroundStyle(.secondary)
              }
              Spacer()
              Button("Choose") { model.chooseUsage(peer) }
                .accessibilityLabel("Choose \(title), \(peer.summary)")
            }
          }
        }
        if likely == nil {
          Text("Not sure? The phone you use every day should have synced most recently.")
            .font(.callout).foregroundStyle(.secondary)
        }
      case .confirm(let peer):
        Text("Is this the same iPhone?").font(.title2.bold())
        Text("Compare this scan with Mac Screen Time. A model match isn’t unique.")
        Card(inset: 14) {
          HStack(spacing: 14) {
            PhoneArt(width: 28)
            VStack(alignment: .leading, spacing: 4) {
              Text(model.deviceName).font(.headline)
              if !model.deviceDetail.isEmpty { Text(model.deviceDetail) }
            }
          }
          VStack(alignment: .leading, spacing: 5) {
            LabeledContent("Name in Screen Time", value: peer.name ?? "Not shared")
            LabeledContent("Model", value: peer.model.label)
            LabeledContent(
              "iOS version",
              value: peer.build == .differs
                ? "Different · may not have synced yet" : peer.build.label)
          }
        }
        Text(
          "Read 30 days of synced app use locally, not browsing history. Confirm only if you recognize this phone."
        )
        Toggle("Remember this iPhone on this Mac", isOn: $remember)
          .toggleStyle(.checkbox)
        Text(
          model.hasSavedUsage
            ? "Replace the saved connection for future scans. No activity is saved. Forget it in Privacy."
            : "Save a match in Keychain to include usage on future scans. No activity is saved. Forget it in Privacy."
        ).font(.callout).foregroundStyle(.secondary)
      case .reading:
        ProgressView("Matching activity with the current inventory…")
      case .issue(let issue):
        Notice(title: "Usage insights aren’t connected", message: issue.message, warning: true)
        if case .permission(let folder) = issue {
          Text(folder.displayPath)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
          Text(
            "If the picker already shows “\(folder.folderName)” at the top, click Allow folder without choosing a subfolder. Otherwise use ⇧⌘G with the path above. If it’s missing, cancel. Don’t create it or grant access to a parent folder."
          )
          Button("Allow folder access…", systemImage: "folder") { model.authorize(folder) }
        }
      case nil:
        EmptyView()
      }
    }
    .lineLimit(nil)
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var controls: some View {
    HStack {
      Button("Continue without usage", action: model.cancelUsage).keyboardShortcut(.cancelAction)
      Spacer()
      switch model.usageStep {
      case .setup:
        Button("Check connection", action: model.checkUsage).buttonStyle(.borderedProminent)
      case .confirm:
        Button("Confirm & read activity") { model.confirmUsage(remember: remember) }
          .buttonStyle(.borderedProminent)
      case .issue(.unavailable):
        Button("Back to storage") {
          model.cancelUsage()
          model.page = .overview
        }
      case .issue:
        Button("Recheck", action: model.checkUsage).buttonStyle(.borderedProminent)
      default: EmptyView()
      }
    }
  }

  private func step(_ number: String, _ title: String, _ detail: String) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: "\(number).circle.fill").font(.title2).foregroundStyle(.blue)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.headline)
        Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

extension UsagePeer {
  // Screen Time often leaves out the name. The model is the next best thing.
  func title(model phoneModel: String) -> String {
    name ?? (model == .matches ? phoneModel : "Unknown device")
  }

  // The only device with the same model and the same name or iOS version, if there is one.
  static func likely(_ peers: [UsagePeer]) -> UsagePeer? {
    let matches = peers.filter {
      $0.model == .matches && ($0.nameMatch == .matches || $0.build == .matches)
    }
    return matches.count == 1 ? matches[0] : nil
  }

  var summary: String {
    var parts = [String]()
    if nameMatch == .matches { parts.append("Same name") }
    parts.append(model == .matches ? "Same model" : "Model unknown")
    if build == .matches { parts.append("Same iOS version") }
    if let lastSynced {
      parts.append("Last synced \(lastSynced.formatted(date: .abbreviated, time: .omitted))")
    }
    return parts.joined(separator: " · ")
  }
}

extension UsagePeer.Evidence {
  var label: String {
    switch self {
    case .matches: "Matches"
    case .differs: "Different"
    case .unknown: "Unavailable"
    }
  }
}
