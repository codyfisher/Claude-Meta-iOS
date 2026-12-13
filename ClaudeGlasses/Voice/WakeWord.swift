import Foundation

/// Finds "Claude" (and the ways speech recognition mangles it) at the start of a phrase, or
/// as a word anywhere in it.
enum WakeWord {
  struct Match {
    /// Whatever was said after the wake word. Empty if they only said the wake word.
    let remainder: String
  }

  private static let names = ["claude", "claud", "clyde", "cloud", "clod", "klaud", "claudia"]
  private static let prefixes = ["hey ", "hi ", "ok ", "okay ", "yo ", ""]

  /// Names accepted anywhere in a sentence. "Cloud" is left out: "...in the cloud" is common.
  private static let anywhereNames: Set<String> = ["claude", "claud", "clyde", "claudia"]

  static func match(_ transcript: String) -> Match? {
    if let match = matchStart(transcript) { return match }
    if endsWithGreeting(transcript) { return Match(remainder: "") }
    return matchAnywhere(transcript)
  }

  /// "What time is it, Claude?" -> "What time is it?"
  private static func matchAnywhere(_ transcript: String) -> Match? {
    var found = false
    var kept: [String] = []
    for token in transcript.split(separator: " ") {
      let word = token.lowercased().filter(\.isLetter)
      if !found, anywhereNames.contains(word) {
        found = true
        continue
      }
      kept.append(String(token))
    }
    guard found else { return nil }
    let question = kept.joined(separator: " ")
      .trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
    return Match(remainder: question)
  }

  /// "Never mind, hey Claude." is a wake-up, not a question: "hey/hi/ok Claude" at the end
  /// means they're about to ask. ("What time is it, Claude?" still asks.)
  private static func endsWithGreeting(_ transcript: String) -> Bool {
    let words = transcript.lowercased().split(separator: " ").map { $0.filter(\.isLetter) }
      .filter { !$0.isEmpty }
    guard words.count >= 2, let last = words.last, names.contains(last) else { return false }
    return ["hey", "hi", "ok", "okay", "yo"].contains(words[words.count - 2])
  }

  private static func matchStart(_ transcript: String) -> Match? {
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
