import Foundation

/// Finds "Claude" (and the ways speech recognition mangles it) at the start of a phrase.
enum WakeWord {
  struct Match {
    /// Whatever was said after the wake word. Empty if they only said the wake word.
    let remainder: String
  }

  private static let names = ["claude", "claud", "clyde", "cloud", "clod", "klaud", "claudia"]
  private static let prefixes = ["hey ", "hi ", "ok ", "okay ", "yo ", ""]

  static func match(_ transcript: String) -> Match? {
    let cleaned = transcript
      .lowercased()
      .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    for prefix in prefixes {
      for name in names {
        let lead = prefix + name
        guard cleaned.hasPrefix(lead) else { continue }
        let rest = cleaned.dropFirst(lead.count)
        // Make sure we matched a whole word ("cloudy day" is not a wake word).
        if let next = rest.first, next.isLetter { continue }
        let remainder = rest.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
        return Match(remainder: remainder)
      }
    }
    return nil
  }
}
