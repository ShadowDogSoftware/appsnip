import SwiftUI

struct ContentPage<Content: View>: View {
  @ViewBuilder let content: Content

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) { content }
        .frame(maxWidth: 1050, alignment: .leading)
        .padding(24)
        .frame(maxWidth: .infinity)
    }
  }
}

struct Card<Content: View>: View {
  var inset: CGFloat = 18
  @ViewBuilder let content: Content
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    VStack(alignment: .leading, spacing: 14) { content }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(inset)
      .background(
        scheme == .dark ? Color.white.opacity(0.055) : Color.white, in: .rect(cornerRadius: 15)
      )
      .overlay {
        RoundedRectangle(cornerRadius: 15)
          .strokeBorder(.primary.opacity(contrast == .increased ? 0.45 : 0.1))
      }
      .shadow(color: .black.opacity(0.035), radius: 2, y: 1)
  }
}

struct PageHeading: View {
  let title: String
  let subtitle: String

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
      Text(subtitle).foregroundStyle(.secondary)
    }
  }
}

struct StatusPill: View {
  let title: String
  let symbol: String
  var color: Color = .blue

  var body: some View {
    Label(title, systemImage: symbol)
      .font(.callout.weight(.medium))
      .foregroundStyle(color)
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(color.opacity(0.1), in: Capsule())
  }
}

struct Notice: View {
  let title: String
  let message: String
  var warning = false

  var body: some View {
    HStack(alignment: .top, spacing: 11) {
      Image(systemName: warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
        .font(.title3)
        .foregroundStyle(warning ? Color.orange : Color.blue)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.headline)
        Text(message).fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .background((warning ? Color.orange : Color.blue).opacity(0.1), in: .rect(cornerRadius: 12))
    .accessibilityElement(children: .combine)
  }
}

struct SymbolTile: View {
  let symbol: String
  var color: Color = .blue
  var side: CGFloat = 38

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: side * 0.48, weight: .medium))
      .foregroundStyle(.white)
      .frame(width: side, height: side)
      .background(color.gradient, in: .rect(cornerRadius: side * 0.25))
      .accessibilityHidden(true)
  }
}

struct PhoneArt: View {
  var width: CGFloat = 65

  var body: some View {
    RoundedRectangle(cornerRadius: width * 0.24)
      .fill(
        LinearGradient(
          colors: [.cyan, .blue, .indigo], startPoint: .top, endPoint: .bottomTrailing)
      )
      .overlay {
        Circle()
          .fill(LinearGradient(colors: [.mint, .cyan, .blue], startPoint: .top, endPoint: .bottom))
          .frame(width: width * 1.8)
          .offset(x: -width * 0.48, y: -width)
        Circle()
          .fill(
            LinearGradient(
              colors: [.cyan, .blue, .indigo], startPoint: .topLeading, endPoint: .bottom)
          )
          .frame(width: width * 1.9)
          .offset(x: width * 0.68, y: width * 0.7)
      }
      .clipShape(.rect(cornerRadius: width * 0.24))
      .overlay(alignment: .top) {
        Capsule().fill(.black).frame(width: width * 0.34, height: width * 0.09).padding(
          .top, width * 0.09)
      }
      .overlay(alignment: .bottom) {
        Capsule().fill(.white).frame(width: width * 0.38, height: width * 0.025).padding(
          .bottom, width * 0.08)
      }
      .overlay {
        RoundedRectangle(cornerRadius: width * 0.24).strokeBorder(.black, lineWidth: width * 0.055)
        RoundedRectangle(cornerRadius: width * 0.24).strokeBorder(.gray, lineWidth: 1)
      }
      .frame(width: width, height: width * 2)
      .shadow(color: .black.opacity(0.15), radius: 5, y: 4)
      .accessibilityHidden(true)
  }
}
