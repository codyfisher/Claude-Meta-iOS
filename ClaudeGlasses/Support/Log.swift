import Foundation
import os

/// App-wide log: goes to the unified log (visible in Console.app on a Mac) and to an
/// in-app buffer you can copy from the Log screen. Never log the API key.
final class Log: ObservableObject, @unchecked Sendable {
  static let shared = Log()

  @Published private(set) var lines: [String] = []

  private let logger = Logger(subsystem: "com.codyfisher.claudeglasses", category: "app")
  private let formatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
  }()
  private let maxLines = 600

  func info(_ message: String) { write("I", message) }
  func error(_ message: String) { write("E", message) }

  var text: String { lines.joined(separator: "\n") }

  func clear() {
    DispatchQueue.main.async { self.lines.removeAll() }
  }

  private func write(_ level: String, _ message: String) {
    if level == "E" {
      logger.error("\(message, privacy: .public)")
    } else {
      logger.info("\(message, privacy: .public)")
    }
    let line = "\(formatter.string(from: Date())) \(level) \(message)"
    DispatchQueue.main.async {
      self.lines.append(line)
      if self.lines.count > self.maxLines {
        self.lines.removeFirst(self.lines.count - self.maxLines)
      }
    }
  }
}
