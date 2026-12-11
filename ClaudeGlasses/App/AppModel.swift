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
  private var releaseTask: Task<Void, Never>?

  /// Meta AI keeps the microphone; "Hey Meta, open <spoken name>" lends it to us.
  var onDemand: Bool { Settings.shared.listenMode == "onDemand" }

  init() {
    brain.look = { [weak self] in
      guard let self else { throw GlassesError.noSession }
      return try await self.glasses.takePhoto()
    }
    brain.onStatus = { [weak self] status in self?.status = status }
    glasses.onTranscript = { [weak self] text, isFinal in
      self?.heard(text, isFinal: isFinal)
    }
    glasses.onVoiceLaunch = { [weak self] in self?.listenForQuestion(fromMeta: true) }
    glasses.onTap = { [weak self] in self?.tapped() }
    glasses.onSwipeBack = { [weak self] in self?.swipedBack() }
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

  func setListenMode(_ mode: String) {
    Settings.shared.listenMode = mode
    Log.shared.info("listening mode -> \(mode)")
    releaseTask?.cancel()
    if onDemand {
      glasses.stopListening()
      phase = .idle
    } else if Settings.shared.handsFree {
      setHandsFree(true)
    }
  }

  /// Starts listening for one question with no wake word. Used by "Hey Meta, open Claude
  /// Glasses" and the phone's Listen button.
  func listenForQuestion(fromMeta: Bool = false) {
    guard !busy else { return }
    releaseTask?.cancel()
    Log.shared.info(fromMeta ? "Meta AI handed over: listening for a question" : "listening for a question")
    // Open the question window now, not after the cue: people start talking right away.
    phase = .awaitingQuestion
    awaitingQuestionUntil = Date().addingTimeInterval(20)
    Task {
      // Always a fresh recognizer: after a tap (session pause) the old one is deaf.
      await glasses.restartListening()
      guard phase == .awaitingQuestion else { return }  // they already asked
      await speaker.speak("Go ahead.")
      guard phase == .awaitingQuestion else { return }
      awaitingQuestionUntil = Date().addingTimeInterval(15)
      scheduleRelease(at: awaitingQuestionUntil)
    }
  }

  /// In on-demand mode, gives the microphone back to Meta AI once the conversation is over.
  private func scheduleRelease(at date: Date) {
    guard onDemand else { return }
    releaseTask?.cancel()
    releaseTask = Task { [weak self] in
      let wait = max(0, date.timeIntervalSinceNow) + 0.5
      try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
      guard let self, !Task.isCancelled, self.onDemand, !self.busy else { return }
      let now = Date()
      guard now >= self.awaitingQuestionUntil, now >= self.followUpUntil else { return }
      Log.shared.info("conversation over; microphone back to Meta AI")
      self.glasses.stopListening()
      self.phase = .idle
    }
  }

  /// Temple tap: interrupt Claude if it's talking, otherwise listen for a question.
  /// Swipe back toggles between Claude and Meta AI. While Claude talks, it stops it.
  private func swipedBack() {
    if phase == .speaking {
      speaker.stop()
      return
    }
    if busy { return }
    if glasses.isYielding {
      resumeFromPause()
      listenForQuestion()
      return
    }
    let askingNow = phase == .awaitingQuestion && Date() < awaitingQuestionUntil
    if askingNow || (!onDemand && phase == .waiting && glasses.speechState == "started") {
      // Claude has the mic: hand it to Meta AI.
      Log.shared.info("swipe: microphone to Meta AI")
      awaitingQuestionUntil = .distantPast
      followUpUntil = .distantPast
      releaseTask?.cancel()
      if onDemand {
        glasses.stopListening()
        phase = .idle
      } else {
        pauseForMeta()
      }
      Task { await speaker.speak("Meta.") }
      return
    }
    listenForQuestion()
  }

  private func tapped() {
    if phase == .speaking {
      speaker.stop()
      return
    }
    if phase == .awaitingQuestion, Date() < awaitingQuestionUntil {
      Log.shared.info("tap ignored: already listening for a question")
      return
    }
    listenForQuestion()
  }

  func setTapToTalk(_ on: Bool) {
    Settings.shared.tapToTalk = on
    glasses.enableTap(on)
  }

  func pauseForMeta() {
    glasses.yieldMicrophone(for: Settings.shared.metaPauseSeconds)
    status = "Paused so Meta AI can listen"
  }

  func resumeFromPause() {
    glasses.resumeAfterYield()
    status = ""
  }

  /// Called once the app is registered with Meta AI, and when it comes to the foreground.
  func resumeIfNeeded() {
    if Settings.shared.tapToTalk, glasses.isRegistered, ["off", "error"].contains(glasses.inputsState) {
      glasses.enableTap(true)
    }
    guard !onDemand, Settings.shared.handsFree, glasses.isRegistered,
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

    // The glasses mic can pick up the glasses speaker. Drop what sounds like our own voice,
    // but keep anything else: people start talking over "Go ahead".
    let speakingNow = speaker.isSpeaking || Date().timeIntervalSince(speaker.lastFinished) < echoGuard
    if speakingNow, Self.isEcho(trimmed, of: speaker.lastSpoken) {
      Log.shared.info("heard (ignored, own voice): \(trimmed)")
      return
    }
    if speakingNow, busy {
      Log.shared.info("heard (ignored, Claude is answering): \(trimmed)")
      return
    }
    guard !busy else {
      Log.shared.info("heard (ignored, busy): \(trimmed)")
      return
    }
    Log.shared.info("heard: \(trimmed)")

    // While we listen we hold the glasses mic, so Meta AI can't hear "Hey Meta". Step aside;
    // the wearer says "Hey Meta" again and Meta AI answers. We take the mic back afterwards.
    if Self.isMetaCommand(trimmed) {
      Log.shared.info("\"Hey Meta\" heard; stepping aside for Meta AI")
      if onDemand {
        glasses.stopListening()
        phase = .idle
      } else {
        pauseForMeta()
      }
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

  /// True when `heard` is mostly words from `spoken`: the glasses mic picking up the glasses
  /// speaker.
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

  /// Ask from the phone (typed), bypassing the wake word.
  func ask(_ question: String) {
    let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty, !busy else { return }
    busy = true
    releaseTask?.cancel()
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
        answer = .init(text: Self.spokenError(error), endsConversation: true)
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
      if onDemand {
        phase = answer.endsConversation ? .idle : .awaitingQuestion
        busy = false
        scheduleRelease(at: followUpUntil)
      } else {
        phase = Settings.shared.handsFree ? .waiting : .idle
      }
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
