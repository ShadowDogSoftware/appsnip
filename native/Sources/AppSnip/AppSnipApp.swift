import SwiftUI

@main
@MainActor
struct AppSnipApp: App {
  @StateObject private var model = AppModel(
    connectionStore: LocalUsageConnectionStore(), keepStore: LocalKeepStore(),
    removalStore: LocalRemovalStore(previous: LocalRemovalStore.previousDirectory))

  var body: some Scene {
    Window("AppSnip", id: "appsnip") {
      RootView(model: model)
        .frame(minWidth: 910, minHeight: 600)
        .task { model.startIfRequested() }
    }
    .defaultSize(width: 1160, height: 780)
    .commands {
      SidebarCommands()
      CommandGroup(replacing: .help) {
        Button("Open-Source Licenses") {
          if let notices = Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt") {
            NSWorkspace.shared.open(notices)
          }
        }
      }
      CommandGroup(replacing: .appSettings) {
        Button("Privacy & Connections…") {
          model.page = .privacy
        }
        .keyboardShortcut(",", modifiers: .command)
        .disabled(model.busy || model.running)
      }
    }
  }
}
