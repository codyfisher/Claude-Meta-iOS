import SwiftUI
import UIKit

struct LogView: View {
  @EnvironmentObject private var log: Log
  @Environment(\.dismiss) private var dismiss
  @State private var exportURL: ExportFile?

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
      .sheet(item: $exportURL) { file in
        ActivityView(items: [file.url])
      }
      .navigationTitle("Log")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button("Clear") { log.clear() }
        }
        ToolbarItem(placement: .principal) {
          HStack {
            Button("Copy all") { UIPasteboard.general.string = log.text }
            Button {
              exportURL = ExportFile(url: writeExport())
            } label: {
              Image(systemName: "square.and.arrow.up")
            }
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
  }

  /// Writes the log to a .txt file with a short header (version, model, mode; never keys).
  private func writeExport() -> URL {
    let settings = Settings.shared
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String ?? "?"
    let build = info?["CFBundleVersion"] as? String ?? "?"
    let stamp = ISO8601DateFormatter().string(from: Date())
      .replacingOccurrences(of: ":", with: "-")
    let header = """
      Claude Glasses \(version) (\(build))
      Exported \(Date().formatted(date: .abbreviated, time: .standard))
      Model \(settings.model), effort \(settings.effort), hands-free \(settings.handsFree ? "on" : "off"), \
      Meta handoff \(Int(settings.metaPauseSeconds))s, Home Assistant \(settings.homeAssistantConfigured ? "on" : "off")
      iOS \(UIDevice.current.systemVersion)

      """
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("ClaudeGlasses-log-\(stamp).txt")
    try? (header + log.text + "\n").write(to: url, atomically: true, encoding: .utf8)
    return url
  }
}

struct ExportFile: Identifiable {
  let url: URL
  var id: URL { url }
}

/// The system share sheet.
struct ActivityView: UIViewControllerRepresentable {
  let items: [Any]

  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: items, applicationActivities: nil)
  }

  func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
