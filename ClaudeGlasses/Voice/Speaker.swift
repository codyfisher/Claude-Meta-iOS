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
  /// The last thing spoken, so the glasses hearing their own speaker can be filtered out.
  private(set) var lastSpoken = ""

  override init() {
    super.init()
    synthesizer.delegate = self
  }

  func speak(_ text: String) async {
    stop()
    activateAudio()
    lastSpoken = text
    let utterance = AVSpeechUtterance(string: text)
    let voice = Self.selectedVoice()
    utterance.voice = voice
    utterance.rate = Float(Settings.shared.speechRate)
    current = utterance
    isSpeaking = true
    let route = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName).joined(separator: ", ")
    Log.shared.info("speaker: \"\(text.prefix(40))\" via \(route.isEmpty ? "?" : route)")
    // AVSpeechSynthesizer sometimes drops an utterance started right after stopping another
    // and never calls back. Don't wait forever: give up after a generous estimate.
    let limit = 4 + Double(text.count) / 8
    let watchdog = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
      guard let self, !Task.isCancelled, self.current === utterance else { return }
      Log.shared.error("speaker: no finish after \(Int(limit))s; moving on")
      self.synthesizer.stopSpeaking(at: .immediate)
      self.finish(utterance)
    }
    await withCheckedContinuation { continuation in
      self.continuation = continuation
      synthesizer.speak(utterance)
    }
    watchdog.cancel()
    isSpeaking = false
    lastFinished = Date()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  enum Chime {
    /// Two falling notes: the glasses are Meta AI's now, say "Hey Meta" again.
    case metaTurn
    /// Two rising notes: Claude is listening again.
    case claudeBack
  }

  private var chimePlayer: AVAudioPlayer?

  /// Short tone through the glasses speakers, so you know who has the mic without looking.
  func chime(_ chime: Chime) {
    activateAudio()
    let notes: [Double] = chime == .metaTurn ? [880, 587] : [587, 880]
    guard let player = try? AVAudioPlayer(data: Self.toneWAV(notes)) else { return }
    player.volume = 0.5
    chimePlayer = player
    player.play()
    Task { [weak self] in
      try? await Task.sleep(nanoseconds: 700_000_000)
      guard let self, !self.isSpeaking else { return }
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
  }

  /// A 16-bit mono WAV of the given notes, each 0.14s with soft edges.
  private static func toneWAV(_ frequencies: [Double]) -> Data {
    let rate = 22_050.0
    let noteSamples = Int(rate * 0.14)
    var samples: [Int16] = []
    for frequency in frequencies {
      for i in 0..<noteSamples {
        let t = Double(i) / rate
        let edge = min(1, Double(i) / 300, Double(noteSamples - i) / 600)
        samples.append(Int16(sin(2 * .pi * frequency * t) * edge * 0.6 * Double(Int16.max)))
      }
    }
    var data = Data()
    func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
    let byteCount = UInt32(samples.count * 2)
    data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + byteCount).littleEndian)
    data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16).littleEndian)
    append(UInt16(1).littleEndian); append(UInt16(1).littleEndian)
    append(UInt32(rate).littleEndian); append(UInt32(rate * 2).littleEndian)
    append(UInt16(2).littleEndian); append(UInt16(16).littleEndian)
    data.append(contentsOf: Array("data".utf8)); append(byteCount.littleEndian)
    for sample in samples { append(sample.littleEndian) }
    return data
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

  /// The voice chosen in Settings, or the best installed US English voice. Premium and
  /// Enhanced voices sound far better; download them in iOS Settings > Accessibility >
  /// Spoken Content > Voices.
  static func selectedVoice() -> AVSpeechSynthesisVoice? {
    let id = Settings.shared.voiceID
    if !id.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: id) { return voice }
    let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" }
    return english.first { $0.quality == .premium }
      ?? english.first { $0.quality == .enhanced }
      ?? AVSpeechSynthesisVoice(language: "en-US")
  }

  /// English voices installed on this phone, best first. Personal Voice shows up here only
  /// after the user allows it.
  static func englishVoices() -> [AVSpeechSynthesisVoice] {
    AVSpeechSynthesisVoice.speechVoices()
      .filter { $0.language.hasPrefix("en") }
      .sorted { rank($0) == rank($1) ? $0.name < $1.name : rank($0) < rank($1) }
  }

  private static func rank(_ voice: AVSpeechSynthesisVoice) -> Int {
    if voice.voiceTraits.contains(.isPersonalVoice) { return 0 }
    if voice.voiceTraits.contains(.isNoveltyVoice) { return 5 }
    switch voice.quality {
    case .premium: return 1
    case .enhanced: return 2
    default: return voice.language == "en-US" ? 3 : 4
    }
  }

  static func requestPersonalVoice() async -> String {
    await withCheckedContinuation { continuation in
      AVSpeechSynthesizer.requestPersonalVoiceAuthorization { status in
        let text: String
        switch status {
        case .authorized: text = "Allowed"
        case .denied: text = "Denied"
        case .unsupported: text = "Not supported on this iPhone"
        case .notDetermined: text = "Not decided"
        @unknown default: text = "Unknown"
        }
        continuation.resume(returning: text)
      }
    }
  }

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
