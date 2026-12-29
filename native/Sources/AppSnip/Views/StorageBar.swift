import SwiftUI

struct StorageBar: View {
  let app: Int64?
  let data: Int64?
  var compact = false

  private var description: String {
    "App size: \(storageLabel(app)) · Documents & data: \(storageLabel(data))"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let app, let data, app >= 0, data >= 0, app > 0 || data > 0 {
        GeometryReader { proxy in
          let fraction = Double(app) / (Double(app) + Double(data))
          HStack(spacing: 0) {
            Color.blue.frame(width: proxy.size.width * fraction)
            Color.purple
          }
          .clipShape(.rect(cornerRadius: compact ? 3 : 6))
        }
        .frame(height: compact ? 6 : 15)
      }
      if !compact {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 20) { legend }
          VStack(alignment: .leading, spacing: 6) { legend }
        }
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(description)
    .help(description)
  }

  @ViewBuilder private var legend: some View {
    legendItem("App size", value: app, color: .blue)
    legendItem("Documents & data", value: data, color: .purple)
  }

  private func legendItem(_ title: String, value: Int64?, color: Color) -> some View {
    HStack(spacing: 6) {
      Circle().fill(color).frame(width: 9, height: 9)
      Text(title).foregroundStyle(.secondary)
      Text(storageLabel(value)).fontWeight(.semibold).monospacedDigit()
    }
  }
}

func storageLabel(_ bytes: Int64?) -> String {
  guard let bytes, bytes >= 0 else { return "Unknown" }
  return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
}

extension Array where Element == PhoneApp {
  func sum(_ key: KeyPath<PhoneApp, Int64?>) -> Int64? {
    guard !isEmpty else { return nil }
    var bytes: Int64 = 0
    for item in self {
      guard let size = item[keyPath: key], size >= 0, size <= Int64.max - bytes else { return nil }
      bytes += size
    }
    return bytes
  }
}
