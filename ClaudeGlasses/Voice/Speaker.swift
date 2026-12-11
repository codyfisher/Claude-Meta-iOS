import AVFoundation

/// Text to speech. With the glasses connected as the phone's Bluetooth audio output, this
/// plays through the glasses speakers.
@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
  private let synthesizer = AVSpeechSynthesizer()
  private var current: AVSpeechUtterance?
  private var continuation: CheckedContinuation<Void, Never>?

  private(set) var isSpeaking = false
  /// When speech last finished. Used to ignore the glasses hearing their own speaker.
  private(set) var lastFinished = Date.distantPast

  override init() {
    super.init()
    synthesizer.delegate = self
  }

  func speak(_ text: String) async {
    stop()
    activateAudio()
    let utterance = AVSpeechUtterance(string: text)
    utterance.voice = Self.voice
    utterance.rate = Float(Settings.shared.speechRate)
    current = utterance
    isSpeaking = true
    await withCheckedContinuation { continuation in
      self.continuation = continuation
      synthesizer.speak(utterance)
    }
    isSpeaking = false
    lastFinished = Date()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  func stop() {
    if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    finish(current)
  }

  private func finish(_ utterance: AVSpeechUtterance?) {
    guard let utterance, utterance === current else { return }
    current = nil
    continuation?.resume()
    continuation = nil
  }

  private func activateAudio() {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers])
      try session.setActive(true)
    } catch {
      Log.shared.error("speaker: audio session: \(error.localizedDescription)")
    }
  }

  /// Best installed US English voice. Premium/enhanced voices sound far better; download
  /// them in iOS Settings > Accessibility > Spoken Content > Voices.
  private static let voice: AVSpeechSynthesisVoice? = {
    let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" }
    return english.first { $0.quality == .premium }
      ?? english.first { $0.quality == .enhanced }
      ?? AVSpeechSynthesisVoice(language: "en-US")
  }()

  nonisolated func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance
  ) {
    Task { @MainActor in self.finish(utterance) }
  }

  nonisolated func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance
  ) {
    Task { @MainActor in self.finish(utterance) }
  }
}
