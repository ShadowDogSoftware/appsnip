import SwiftUI

extension Decision {
  var label: String {
    switch self {
    case .remove: "Consider removing"
    case .data: "Review data"
    case .unknown: "Needs info"
    case .checkAccess: "Check access"
    case .sensitive: "Sensitive"
    case .protected: "Protected"
    case .keep: "Keep"
    }
  }

  var symbol: String {
    switch self {
    case .remove: "sparkles"
    case .data: "externaldrive"
    case .unknown: "questionmark.circle"
    case .checkAccess, .sensitive: "exclamationmark.triangle"
    case .protected: "checkmark.shield"
    case .keep: "checkmark.circle"
    }
  }

  var guidance: String {
    switch self {
    case .remove: "Review only apps you no longer need. Nothing is selected for you."
    case .data:
      "Keep the app. Check for replaceable downloads inside it before considering deletion."
    case .unknown:
      "Missing evidence is not inactivity. Keep these apps until you can verify what’s missing."
    case .checkAccess:
      "A keyword alone doesn’t mean the app is managed. Check how to restore access before deciding."
    case .sensitive:
      "You can delete this app, but check what you’d lose first."
    case .protected:
      "This app is excluded from removal. Size or usage can’t override its protection."
    case .keep: "Keep installed. Size alone is not a reason to remove an app."
    }
  }

  var tint: Color {
    switch self {
    case .remove: .blue
    case .data: .indigo
    case .unknown, .checkAccess, .sensitive: .orange
    case .protected: .secondary
    case .keep: .teal
    }
  }

  var badge: some View { StatusPill(title: label, symbol: symbol, color: tint) }
}

extension PhoneApp {
  var tileColor: Color {
    switch symbol {
    case "mountain.2.fill", "book.fill", "sun.max.fill": .orange
    case "gamecontroller.fill", "building.columns.fill": .teal
    case "triangle.fill", "briefcase.fill": .purple
    case "play.rectangle.fill", "heart.fill": .pink
    case "music.note", "pencil.tip": .indigo
    case "gearshape.fill", "camera.fill": .gray
    default: .blue
    }
  }

  var activityLabel: String {
    guard let days = activeDays, days > 0 else { return "Usage unknown" }
    return "\(days) active \(days == 1 ? "day" : "days")"
  }

}

struct AppIdentity: View {
  let app: PhoneApp
  let subtitle: String
  var showIdentifier = false

  @ViewBuilder private var artwork: some View {
    let side: CGFloat = showIdentifier ? 46 : 38
    if let icon = app.icon {
      Image(nsImage: icon).resizable().scaledToFit()
        .frame(width: side, height: side)
        .clipShape(.rect(cornerRadius: side * 0.23))
        .accessibilityHidden(true)
    } else if app.isDemo {
      SymbolTile(symbol: app.symbol, color: app.tileColor, side: side)
    } else {
      let letters = app.displayLabel.split(whereSeparator: \.isWhitespace).prefix(2).compactMap(
        \.first)
      Text(String(letters).uppercased())
        .font(.system(size: side * 0.4, weight: .semibold, design: .rounded))
        .lineLimit(1).minimumScaleFactor(0.6)
        .foregroundStyle(.secondary)
        .frame(width: side, height: side)
        .background(.quaternary, in: .rect(cornerRadius: side * 0.23))
        .help("Placeholder · original icon unavailable")
        .accessibilityHidden(true)
    }
  }

  var body: some View {
    HStack(spacing: 12) {
      artwork
      VStack(alignment: .leading, spacing: 4) {
        Text(app.displayLabel).font(.headline)
        if app.nameSource != .display {
          Text(app.nameSource == .bundle ? "Bundle name" : "From bundle ID")
            .font(.caption).foregroundStyle(.secondary)
        }
        if showIdentifier {
          Text("\(app.id) · \(app.versionLabel)")
            .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
        }
        Text(subtitle)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

struct SelectionButton: View {
  @ObservedObject var model: AppModel
  let app: PhoneApp

  var body: some View {
    let selected = model.selected.contains(app.id)
    Button {
      model.toggle(app)
    } label: {
      Label(selected ? "Added" : "Add to review", systemImage: selected ? "checkmark" : "plus")
    }
    .buttonStyle(.bordered)
    .accessibilityLabel("\(selected ? "Remove from review" : "Add to review"): \(app.name)")
    .help(selected ? "Remove from review" : "Add to review")
  }
}

struct KeepMenu: View {
  @ObservedObject var model: AppModel
  let app: PhoneApp
  var onChoose: () -> Void = {}
  @State private var confirming = false

  var body: some View {
    Menu("Keep", systemImage: "checkmark.shield") {
      Button("Keep for this connection") {
        model.setKeep(.connection, for: app)
        onChoose()
      }
      Button("Always Keep…") { confirming = true }
        .disabled(!model.canSaveKeeps)
    }
    .fixedSize()
    .disabled(model.reconnectingUsage)
    .accessibilityLabel("Keep \(app.displayLabel)")
    .confirmationDialog("Always keep \(app.displayLabel)?", isPresented: $confirming) {
      Button("Always Keep") {
        model.setKeep(.always, for: app)
        onChoose()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "Save this choice in this Mac’s Keychain for \(model.deviceName). The app stays out of suggestions and storage review, even after reinstalling it. Nothing on the iPhone changes."
      )
    }
  }
}

struct StorageReviewButton: View {
  @ObservedObject var model: AppModel
  let app: PhoneApp

  var body: some View {
    let included = model.storageReviewIDs.contains(app.id)
    Button {
      model.toggleStorageReview(app)
    } label: {
      Label(included ? "Added" : "Add to review", systemImage: included ? "checkmark" : "plus")
    }
    .buttonStyle(.bordered)
    .accessibilityLabel(
      "\(included ? "Remove from storage review" : "Add to storage review"): \(app.displayLabel)"
    )
    .help(
      included ? "Remove from storage review" : "Nothing is deleted until you confirm the list.")
  }
}

struct AppDetails: View {
  @ObservedObject var model: AppModel
  let app: PhoneApp
  @Environment(\.dismiss) private var dismiss
  @State private var confirmForget = false

  var body: some View {
    VStack(spacing: 0) {
      ContentPage {
        AppIdentity(app: app, subtitle: app.category, showIdentifier: true)
        app.decision.badge
        Text(app.reason).font(.headline)
        if app.needsCare && model.source == .usb && !model.stale {
          Notice(
            title: "Before you delete this app",
            message:
              "Move any money out, set up another way to get sign-in codes, and save messages or records you need. Then add it to Storage Review. Deleting the app doesn’t close your account.",
            warning: true)
        } else if model.source == .usb && app.removalBlocker == .readOnly {
          Notice(
            title: model.stale ? "This scan is out of date" : "Want to delete this app?",
            message: model.stale
              ? "It may not match what’s on the iPhone now. Refresh first."
              : "Add it to Storage Review. AppSnip asks you to confirm and authenticate before deleting anything."
          )
        }
        if !app.isDemo {
          LabeledContent(
            "Icon", value: app.icon == nil ? "Initials · original unavailable" : "From iPhone")
        }
        StorageBar(app: app.appBytes, data: app.dataBytes)
        Divider()
        LabeledContent("Total footprint", value: storageLabel(app.totalBytes))
        LabeledContent("Observed activity", value: app.activityLabel)
        if model.source != .demo, let activity = model.activity {
          LabeledContent("Activity window end", value: activity.windowEnd)
        }
        if let daysAgo = app.daysAgo {
          LabeledContent(
            "Last observed use",
            value: daysAgo == 0
              ? "On the last day of the window" : "\(daysAgo) days before window end")
        }
        LabeledContent(
          "Removable on device", value: app.removable.map { $0 ? "Yes" : "No" } ?? "Unknown")
        if let date = model.lastScan {
          LabeledContent(
            "Inventory checked",
            value: date.formatted(date: .abbreviated, time: .shortened))
        }
        if model.source != .usb || app.decision == .protected {
          Notice(
            title: "What would change?",
            message: app.canSelect && model.source == .demo
              ? "Only the simulated inventory would change. Real deletion would also remove local data. Reinstalling might not restore it."
              : app.decision.guidance)
        }
      }
      Divider()
      HStack {
        if model.source == .usb && app.canReviewStorage && !model.stale {
          KeepMenu(model: model, app: app) { dismiss() }
          Spacer()
          StorageReviewButton(model: model, app: app)
        } else if model.source == .usb && app.alwaysKept && !model.stale {
          Button("Forget saved keep…") { confirmForget = true }
            .disabled(model.reconnectingUsage)
            .confirmationDialog(
              "Forget Always Keep for \(app.displayLabel)?", isPresented: $confirmForget
            ) {
              Button("Forget saved keep") {
                model.setKeep(.forget, for: app)
                dismiss()
              }
              Button("Cancel", role: .cancel) {}
            } message: {
              Text(
                "This app stays excluded until you disconnect. Other protections still apply. Nothing on the iPhone changes."
              )
            }
          Spacer()
        } else if app.canConfirmIntent && model.source == .demo {
          Button("I no longer need this app") {
            model.confirmIntent(app)
            dismiss()
          }
          Spacer()
        } else if app.canSelect && !app.isProtected && model.source == .demo {
          Button("Always keep", systemImage: "checkmark.shield") {
            model.keep(app)
            dismiss()
          }
          Spacer()
          SelectionButton(model: model, app: app)
        } else {
          Spacer()
        }
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      .padding(16)
    }
    .frame(width: 530, height: 555)
  }
}
