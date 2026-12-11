import Foundation
import SwiftUI

/// Ties the pieces together: glasses transcripts -> wake word -> Claude -> speech.
@MainActor
final class AppModel: ObservableObject {
  enum Phase: String {
    case idle = "Idle"
    case waiting = "Waiting for \"Claude\""
    case awaitingQuestion = "Go ahead…"
    case thinking = "Thinking…"
    case speaking = "Speaking"
  }

  struct Exchange: Identifiable {
    let id = UUID()
    let question: String
    var answer: String
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var status = ""
  @Published private(set) var lastHeard = ""
  @Published private(set) var exchanges: [Exchange] = []

  let glasses = GlassesService()
  private let brain = ClaudeBrain()
  private let speaker = Speaker()

  /// True right after Claude answers without the end marker: the next thing they say is
  /// a follow-up, no wake word needed.
  private var followUpUntil = Date.distantPast
  private var awaitingQuestionUntil = Date.distantPast
  private var busy = false
  private let followUpWindow: TimeInterval = 12
  private let echoGuard: TimeInterval = 0.8

  init() {
    brain.look = { [weak self] in
      guard let self else { throw GlassesError.noSession }
      return try await self.glasses.takePhoto()
    }
    brain.onStatus = { [weak self] status in self?.status = status }
    glasses.onTranscript = { [weak self] text, isFinal in
      self?.heard(text, isFinal: isFinal)
    }
    glasses.start()
  }

  // MARK: Lifecycle

  func handle(url: URL) { glasses.handle(url: url) }

  func setHandsFree(_ on: Bool) {
    Settings.shared.handsFree = on
    Task {
      if on {
        await glasses.startListening()
        phase = .waiting
      } else {
        glasses.stopListening()
        phase = .idle
      }
    }
  }

  /// Called once the app is registered with Meta AI, and when it comes to the foreground.
  func resumeIfNeeded() {
    guard Settings.shared.handsFree, glasses.isRegistered,
      ["off", "error", "stopped"].contains(glasses.speechState)
    else { return }
    Task {
      await glasses.startListening()
      if phase == .idle { phase = .waiting }
    }
  }

  // MARK: Input

  private func heard(_ text: String, isFinal: Bool) {
    lastHeard = text
    guard isFinal else { return }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    // The glasses mic can pick up the glasses speaker.
    if speaker.isSpeaking || Date().timeIntervalSince(speaker.lastFinished) < echoGuard {
      Log.shared.info("heard (ignored, was speaking): \(trimmed)")
      return
    }
    guard !busy else {
      Log.shared.info("heard (ignored, busy): \(trimmed)")
      return
    }
    Log.shared.info("heard: \(trimmed)")

    // "Hey Meta" hands the mic to Meta AI, and our recognizer comes back deaf afterwards.
    // Let Meta finish, then restart ours (twice, since some Meta actions run long).
    if Self.isMetaCommand(trimmed) {
      Log.shared.info("Meta AI command heard; will restart listening after it finishes")
      glasses.refreshSpeech(reason: "after Hey Meta", after: 8)
      glasses.refreshSpeech(reason: "after Hey Meta (second pass)", after: 25, ifQuietFor: 12)
      return
    }

    let now = Date()
    if now < awaitingQuestionUntil || now < followUpUntil {
      if let match = WakeWord.match(trimmed) {
        // They said the wake word again during a follow-up. Use what came after it.
        ask(match.remainder.isEmpty ? trimmed : match.remainder)
      } else {
        ask(trimmed)
      }
      return
    }

    guard let match = WakeWord.match(trimmed) else { return }
    if match.remainder.isEmpty {
      awaitingQuestionUntil = now.addingTimeInterval(8)
      phase = .awaitingQuestion
      Task { await speaker.speak("Yeah?") }
    } else {
      ask(match.remainder)
    }
  }

  static func isMetaCommand(_ text: String) -> Bool {
    let words = text.lowercased()
      .components(separatedBy: CharacterSet.letters.inverted)
      .filter { !$0.isEmpty }
    guard let first = words.first else { return false }
    if first == "meta" { return true }
    return ["hey", "hi", "ok", "okay"].contains(first) && words.dropFirst().first == "meta"
  }

  /// Ask from the phone (typed), bypassing the wake word.
  func ask(_ question: String) {
    let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty, !busy else { return }
    busy = true
    awaitingQuestionUntil = .distantPast
    followUpUntil = .distantPast
    phase = .thinking
    status = "Thinking…"
    exchanges.insert(Exchange(question: question, answer: "…"), at: 0)

    Task {
      defer { busy = false }
      let answer: ClaudeBrain.Answer
      do {
        answer = try await brain.ask(question)
      } catch {
        Log.shared.error("ask failed: \(error.localizedDescription)")
        answer = .init(text: error.localizedDescription, endsConversation: true)
      }
      if !exchanges.isEmpty { exchanges[0].answer = answer.text }
      Log.shared.info("answer: \(answer.text.prefix(160))\(answer.endsConversation ? " [end]" : "")")
      phase = .speaking
      status = ""
      await speaker.speak(answer.text)
      if answer.endsConversation {
        followUpUntil = .distantPast
      } else {
        followUpUntil = Date().addingTimeInterval(followUpWindow)
      }
      phase = Settings.shared.handsFree ? .waiting : .idle
    }
  }

  /// "What am I looking at?" without saying anything.
  func lookAndDescribe() {
    ask("Take a look and tell me what I'm looking at.")
  }

  func stopSpeaking() { speaker.stop() }

  func newConversation() {
    brain.reset()
    followUpUntil = .distantPast
    exchanges.removeAll()
  }

  func testPhoto() {
    Task {
      do {
        status = "Taking photo…"
        _ = try await glasses.takePhoto()
        status = "Photo OK"
      } catch {
        status = error.localizedDescription
        Log.shared.error("test photo: \(error.localizedDescription)")
      }
    }
  }

  func testVoice() {
    Task { await speaker.speak("This is Claude, coming through your glasses.") }
  }
}
