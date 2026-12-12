import SwiftUI

enum Theme {
  /// Warm clay for Claude.
  static let claude = Color(red: 0.85, green: 0.47, blue: 0.34)
  /// Cool blue for when Meta AI has the glasses.
  static let meta = Color(red: 0.30, green: 0.52, blue: 0.98)
  static let card = Color(.secondarySystemGroupedBackground)
  static let page = Color(.systemGroupedBackground)
}

struct Card<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 12) { content }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
  }
}

/// "Recommended: …" label shown next to a setting.
struct Recommended: View {
  let text: String
  var body: some View {
    Label(text, systemImage: "star.fill")
      .font(.caption.weight(.medium))
      .foregroundStyle(Theme.claude)
      .labelStyle(.titleAndIcon)
  }
}

struct PillButtonStyle: ButtonStyle {
  var tint: Color = Theme.claude
  var filled = false

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.subheadline.weight(.semibold))
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .frame(maxWidth: .infinity)
      .foregroundStyle(filled ? Color.white : tint)
      .background(
        filled ? tint : tint.opacity(0.14),
        in: Capsule()
      )
      .opacity(configuration.isPressed ? 0.7 : 1)
  }
}
