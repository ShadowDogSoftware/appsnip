import SwiftUI

struct SetupView: View {
  @ObservedObject var model: AppModel
  @State private var showHelp = false

  var body: some View {
    ContentPage {
      VStack(spacing: 19) {
        ZStack {
          Circle().stroke(.blue.opacity(0.14), lineWidth: 2).frame(width: 180)
          Circle().fill(.blue.opacity(0.1)).frame(width: 150)
          PhoneArt(width: 74).rotationEffect(.degrees(-9))
          SymbolTile(symbol: "cable.connector", side: 46).offset(x: 45, y: 45)
        }
        VStack(spacing: 7) {
          Text("Connect your iPhone").font(.largeTitle.bold())
          Text(
            "Connect one paired iPhone by USB and unlock it. AppSnip reads the inventory without removing anything."
          )
          .multilineTextAlignment(.center).foregroundStyle(.secondary)
        }
        Button("Analyze connected iPhone", systemImage: "iphone", action: model.scanUSB)
          .buttonStyle(.borderedProminent)
          .controlSize(.large)
        DisclosureGroup("Having trouble connecting?", isExpanded: $showHelp) {
          Text(
            "Already trusted this Mac? Just reconnect and unlock your iPhone. No reset is needed. Check Finder → Locations and use a cable that supports data, not just charging. Only confirm Trust if Apple asks and you recognize this Mac. Enter any passcode on the phone, never in AppSnip."
          )
          .foregroundStyle(.secondary)
          .padding(.top, 6)
        }
        Card {
          Label("Optional usage insights", systemImage: "chart.bar.fill").font(.headline)
          Text(
            model.hasSavedUsage
              ? "When you scan an iPhone you asked AppSnip to remember, its usage loads automatically. Manage this in Privacy."
              : "After the scan, AppSnip can guide you through connecting Screen Time. No extra setup is needed to review storage."
          )
          .foregroundStyle(.secondary)
          Divider()
          HStack(spacing: 13) {
            SymbolTile(symbol: "play.fill", color: .indigo)
            VStack(alignment: .leading, spacing: 4) {
              Text("Try the guided demo").font(.headline)
              Text("Explore a fictional iPhone and simulate a cleanup. No connection needed.")
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Start demo", action: model.loadDemo)
          }
        }
      }
      .frame(maxWidth: 525)
      .frame(maxWidth: .infinity)
    }
  }

}

struct PrivacyView: View {
  @ObservedObject var model: AppModel
  @Binding var confirmDisconnect: Bool

  var body: some View {
    ContentPage {
      PageHeading(
        title: "Privacy & connections", subtitle: "Start with storage. Usage evidence is optional.")
      Card {
        Label("Inventory · \(model.source.label)", systemImage: "iphone").font(.title3.bold())
        if model.source != .none {
          Text(model.deviceName).font(.headline)
          if !model.deviceDetail.isEmpty { Text(model.deviceDetail) }
          if let date = model.lastScan {
            Text("Last loaded \(date.formatted(date: .abbreviated, time: .shortened))")
              .foregroundStyle(.secondary)
          }
          HStack {
            if model.source == .usb { Button("Switch iPhone…", action: model.refresh) }
            Button("Disconnect") { confirmDisconnect = true }
          }
        } else {
          Text(
            "Connect a paired iPhone or try the guided demo. No connection starts automatically."
          )
        }
        Divider()
        Label("Usage insights", systemImage: "chart.bar").font(.title3.bold())
        if let activity = model.activity {
          Text(
            "\(activity.observedApps) apps with observed activity · \(activity.indexedDays) of \(activity.windowDays) days indexed"
          )
          .fixedSize(horizontal: false, vertical: true)
        }
        switch model.source {
        case .none:
          Text(
            model.hasSavedUsage
              ? "Remembered iPhones reconnect to usage insights only when you scan them."
              : "Analyze your wired iPhone first. Then set up usage insights here or from Overview."
          )
          .fixedSize(horizontal: false, vertical: true)
          Button("Go to setup") { model.page = .connect }
        case .usb:
          UsageActions(model: model)
        case .demo:
          Text(
            "These are fictional usage insights. No Screen Time information is read in the demo.")
        }
        if model.hasSavedUsage && !(model.rememberedPhone && model.usageChecked != nil) {
          Button(
            model.rememberedPhone ? "Forget this iPhone" : "Forget all remembered iPhones",
            action: model.forgetUsage)
        }
        DisclosureGroup("About Mac permissions") {
          Text(
            "USB scans don’t need Screen Time. Disconnect clears the results, not your Mac permissions.\n\nReview folder access in System Settings → Privacy & Security → Files & Folders."
          )
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.top, 6)
        }
      }
      .lineLimit(nil)
      .fixedSize(horizontal: false, vertical: true)
      Card {
        Label("Agent access", systemImage: "point.3.connected.trianglepath.dotted").font(
          .title3.bold())
        Text(
          "Off by default. If you turn it on, an agent you allow can see your app list and suggest apps. It can’t delete anything."
        )
        if model.source != .none {
          Button("Manage agent access") { model.page = .agents }
        }
        Divider()
        Label("History", systemImage: "clock.arrow.circlepath").font(.title3.bold())
        Text(
          model.source == .demo
            ? "These are simulated cleanups. No real phone changed."
            : "Deletion results are saved only on this Mac. You can clear them in History."
        )
        .foregroundStyle(.secondary)
        Button("View history") { model.page = .history }
      }
    }
  }
}

struct AgentView: View {
  @ObservedObject var model: AppModel

  private enum Format: String, CaseIterable {
    case json = "Claude, Cursor and most others"
    case codex = "Codex"
  }
  @State private var format = Format.json

  private var settings: String {
    switch format {
    case .json:
      """
      {
        "mcpServers": {
          "appsnip": {
            "command": "\(model.agentPath)"
          }
        }
      }
      """
    case .codex:
      """
      [mcp_servers.appsnip]
      command = "\(model.agentPath)"
      """
    }
  }

  var body: some View {
    ContentPage {
      PageHeading(
        title: "Agent access", subtitle: "Let an AI agent suggest apps to delete. Off by default.")
      Card {
        Toggle(
          "Allow agents to connect",
          isOn: Binding(get: { model.agentEnabled }, set: { model.setAgentEnabled($0) })
        )
        .toggleStyle(.switch).font(.headline)
        .disabled(!model.agentEnabled && !model.canUseAgent)
        Text(
          model.source == .demo
            ? "In the demo, agents see only made-up apps."
            : "AppSnip asks once for each app you use agents in. Access ends when you turn this off, scan again, disconnect or quit."
        )
        .foregroundStyle(.secondary)
        Divider()
        LabeledContent("Agents can see") {
          Text("Names, sizes, warnings and any usage of apps you could delete")
        }
        LabeledContent("Agents can’t see") {
          Text("Your iPhone’s name, app IDs, or protected apps")
        }
        LabeledContent("Agents can do") { Text("Suggest a list. Only you can approve and delete.") }
        ForEach(model.allowedAgents) { client in
          Label("\(client.name) is allowed", systemImage: "checkmark.circle")
        }
      }
      Card {
        Text("Connect your agent").font(.title3.bold())
        Picker("Agent", selection: $format) {
          ForEach(Format.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .fixedSize()
        Text(
          format == .codex
            ? "Add this to ~/.codex/config.toml and restart Codex. Then ask it which apps you could delete."
            : "Add this to your agent’s MCP settings and restart it. Then ask it which apps you could delete."
        )
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        Text(settings)
          .font(.system(.callout, design: .monospaced))
          .textSelection(.enabled)
          .padding(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(.quaternary, in: .rect(cornerRadius: 8))
        HStack {
          Button("Copy settings", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(settings, forType: .string)
          }
          if model.source == .demo {
            Button("Show a sample suggestion", systemImage: "sparkles", action: model.previewDraft)
              .disabled(!model.agentEnabled)
          }
        }
      }
    }
  }
}
