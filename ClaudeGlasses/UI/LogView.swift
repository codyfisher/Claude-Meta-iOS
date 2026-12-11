import SwiftUI
import UIKit

struct LogView: View {
  @EnvironmentObject private var log: Log
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(Array(log.lines.enumerated()), id: \.offset) { index, line in
              Text(line)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(line.contains(" E ") ? .red : .primary)
                .textSelection(.enabled)
                .id(index)
            }
          }
          .padding(.horizontal)
        }
        .onAppear { proxy.scrollTo(log.lines.count - 1, anchor: .bottom) }
      }
      .navigationTitle("Log")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button("Clear") { log.clear() }
        }
        ToolbarItem(placement: .principal) {
          Button("Copy all") { UIPasteboard.general.string = log.text }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
  }
}
