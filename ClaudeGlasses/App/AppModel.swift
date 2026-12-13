import MWDATCore
import Foundation
import SwiftUI

/// Ties the pieces together: glasses transcripts -> wake word -> Claude -> speech, and
/// handing the glasses to Meta AI and back.
@MainActor
final class AppModel: ObservableObject {
  enum Phase {
    case idle, listening, awaitingQuestion, thinking, speaking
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

  /// After an answer without the end marker, the next thing said is a follow-up (no wake
  /// word needed) until this time.
  private var followUpUntil = Date.distantPast
  private var awaitingQuestionUntil = Date.distantPast
  private var busy = false
  private let followUpWindow: TimeInterval = 12
  private let echoGuard: TimeInterval = 0.8

  /// One model for the app and for Shortcuts actions, which can launch the app in the
  /// background before any window exists.
  static let shared: AppModel = {
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    Log.shared.info("Claude Glasses \(version) starting")
    do {
      try Wearables.configure()
    } catch {
      Log.shared.error("Wearables.configure failed: \(error.localizedDescription)")
    }
    if Settings.shared.useMockGlasses {
      SimulatedGlasses.enable()
    }
    return AppModel()
  }()

  /// Shortcuts and the Action Button: Meta AI ↔ Claude.
  func switchAssistant() -> String {
    if glasses.isYielding {
      takeBackFromMeta()
      return "Claude has the glasses."
    }
    if !Settings.shared.handsFree {
      setHandsFree(true)
      return "Claude is listening."
    }
    handToMeta()
    return "Meta AI has the glasses for \(Int(Settings.shared.metaPauseSeconds)) seconds."
  }

  private init() {
    brain.look = { [weak self] in
      guard let self else { throw GlassesError.noSession }
      return try await self.glasses.takePhoto()
    }
    brain.onStatus = { [weak self] status in self?.status = status }
    glasses.onTranscript = { [weak self] text, isFinal in
      self?.heard(text, isFinal: isFinal)
    }
    glasses.onYieldEnded = { [weak self] in
      guard let self else { return }
      self.speaker.chime(.claudeBack)
      self.phase = Settings.shared.handsFree ? .listening : .idle
    }
    glasses.onReadyAfterDon = { [weak self] in
      // Same two rising notes as "Claude is back": you know Claude has the glasses.
      self?.speaker.chime(.claudeBack)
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
        phase = .listening
      } else {
        glasses.stopListening()
        phase = .idle
      }
    }
  }

  /// When the app comes to the foreground or Meta AI registration completes.
  func resumeIfNeeded() {
    guard Settings.shared.handsFree, glasses.isRegistered, !glasses.isYielding,
      ["off", "error", "stopped"].contains(glasses.speechState)
    else { return }
    Task {
      await glasses.startListening()
      if phase == .idle { phase = .listening }
    }
  }

  // MARK: Meta AI

  /// Gives the glasses to Meta AI for a while. Claude has the mic while it listens, so
  /// Meta AI can't hear "Hey Meta" until the app steps aside.
  func handToMeta() {
    guard !glasses.isYielding else { return }
    awaitingQuestionUntil = .distantPast
    followUpUntil = .distantPast
    speaker.stop()
    glasses.yieldToMeta(for: Settings.shared.metaPauseSeconds)
    speaker.chime(.metaTurn)
    phase = .idle
  }

  func takeBackFromMeta() {
    glasses.takeBackFromMeta()
  }

  // MARK: Input

  /// Each final with the moment its first words arrived: a question that starts inside a
  /// listening window counts even if the recognizer finishes it after the window.
  private var pendingFinals: [(text: String, startedAt: Date)] = []
  private var utteranceStartedAt: Date?
  private var batchTask: Task<Void, Never>?

  /// The glasses' recognizer sometimes stalls and then delivers several finals at once
  /// ("Hey Claude." and "Hey, Meta." in the same instant). Collect them briefly and act on
  /// the batch, so the two assistants don't both react.
  private func heard(_ text: String, isFinal: Bool) {
    lastHeard = text
    guard isFinal else {
      if utteranceStartedAt == nil { utteranceStartedAt = Date() }
      return
    }
    let startedAt = utteranceStartedAt ?? Date()
    utteranceStartedAt = nil
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    // The glasses mic hears the glasses speaker. Drop what sounds like our own voice but
    // keep anything else: people talk over "Yeah?".
    let speakingNow = speaker.isSpeaking || Date().timeIntervalSince(speaker.lastFinished) < echoGuard
    if speakingNow, Self.isEcho(trimmed, of: speaker.lastSpoken) { return }

    pendingFinals.append((trimmed, startedAt))
    batchTask?.cancel()
    batchTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 300_000_000)
      guard !Task.isCancelled else { return }
      self?.handleFinals()
    }
  }

  private func handleFinals() {
    let finals = pendingFinals
    pendingFinals = []
    guard !finals.isEmpty else { return }

    // "Hey Meta" wins over anything heard with it, and over a busy Claude.
    if finals.contains(where: { Self.isMetaCommand($0.text) }) {
      for final in finals { Log.shared.info("heard: \(final.text)") }
      guard !glasses.isYielding else { return }
      Log.shared.info("\"Hey Meta\" heard: handing the glasses to Meta AI")
      handToMeta()
      return
    }
    for final in finals { handleFinal(final.text, startedAt: final.startedAt) }
  }

  private func handleFinal(_ trimmed: String, startedAt: Date) {
    if busy {
      Log.shared.info("heard while busy: \(trimmed)")
      return
    }
    Log.shared.info("heard: \(trimmed)")

    let now = Date()
    if startedAt < awaitingQuestionUntil || startedAt < followUpUntil {
      if let match = WakeWord.match(trimmed) {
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
      Task {
        guard !glasses.isYielding else { return }
        await speaker.speak("Yeah?")
        // The 8 seconds start once "Yeah?" has finished, not when "Claude" was heard.
        if phase == .awaitingQuestion { awaitingQuestionUntil = Date().addingTimeInterval(8) }
      }
    } else {
      ask(match.remainder)
    }
  }

  /// Listen for one question without a wake word (phone button).
  func listenForQuestion() {
    guard !busy else { return }
    phase = .awaitingQuestion
    awaitingQuestionUntil = Date().addingTimeInterval(20)
    Task {
      await glasses.restartListening()
      guard phase == .awaitingQuestion else { return }
      await speaker.speak("Go ahead.")
      guard phase == .awaitingQuestion else { return }
      awaitingQuestionUntil = Date().addingTimeInterval(15)
    }
  }

  func ask(_ question: String) {
    let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty, !busy else { return }
    busy = true
    awaitingQuestionUntil = .distantPast
    followUpUntil = .distantPast
    phase = .thinking
    status = "Thinking…"
    exchanges.insert(Exchange(question: question, answer: ""), at: 0)

    Task {
      defer { busy = false }
      let answer: ClaudeBrain.Answer
      do {
        answer = try await brain.ask(question)
      } catch {
        Log.shared.error("ask failed: \(error.localizedDescription)")
        // Don't say "couldn't reach Claude" when the lights already changed.
        let text =
          brain.changedHouse
          ? "That went through, but I lost the connection before I could confirm it."
          : Self.spokenError(error)
        answer = .init(text: text, endsConversation: true)
      }
      if glasses.isYielding {
        // "Hey Meta" while Claude was thinking: keep the answer on the phone, say nothing.
        if !exchanges.isEmpty { exchanges[0].answer = answer.text }
        Log.shared.info("answer held (Meta AI has the glasses): \(answer.text.prefix(120))")
        return
      }
      if !exchanges.isEmpty { exchanges[0].answer = answer.text }
      Log.shared.info("answer: \(answer.text.prefix(160))\(answer.endsConversation ? " [end]" : "")")
      phase = .speaking
      status = ""
      await speaker.speak(answer.text)
      followUpUntil = answer.endsConversation ? .distantPast : Date().addingTimeInterval(followUpWindow)
      phase = Settings.shared.handsFree ? .listening : .idle
    }
  }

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
        status = ""
      } catch {
        status = error.localizedDescription
      }
    }
  }

  func testVoice() {
    Task { await speaker.speak("This is Claude, coming through your glasses.") }
  }

  // MARK: Helpers

  /// Something short enough to say out loud; the full error is in the log.
  static func spokenError(_ error: Error) -> String {
    switch error {
    case BrainError.noKey: return "Add your Anthropic API key in the app's settings first."
    case BrainError.api(401, _): return "Claude rejected the API key. Check it in settings."
    case BrainError.api(429, _): return "Claude is rate limiting us. Try again in a minute."
    case BrainError.api(let status, _) where status >= 500: return "Claude's servers had a problem. Try again."
    case BrainError.api: return "That request failed. The details are in the app's log."
    case is URLError: return "I couldn't reach Claude. Check your connection."
    default: return "Something went wrong. The details are in the app's log."
    }
  }

  /// True when `heard` is mostly words from `spoken` (the mic picking up the speaker).
  static func isEcho(_ heard: String, of spoken: String) -> Bool {
    func words(_ s: String) -> [String] {
      s.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
    }
    let heardWords = words(heard)
    let spokenWords = Set(words(spoken))
    guard !heardWords.isEmpty, !spokenWords.isEmpty else { return false }
    let overlap = heardWords.filter { spokenWords.contains($0) }.count
    return Double(overlap) / Double(heardWords.count) >= 0.6
  }

  static func isMetaCommand(_ text: String) -> Bool {
    let words = text.lowercased()
      .components(separatedBy: CharacterSet.letters.inverted)
      .filter { !$0.isEmpty }
    guard let first = words.first else { return false }
    if first == "meta" { return true }
    return ["hey", "hi", "ok", "okay"].contains(first) && words.dropFirst().first == "meta"
  }
}
