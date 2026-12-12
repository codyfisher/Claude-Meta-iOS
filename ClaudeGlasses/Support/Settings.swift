import Foundation

/// User settings. Everything except the API key lives in UserDefaults; the key lives in
/// the Keychain.
final class Settings: ObservableObject {
  static let shared = Settings()

  static let models = ["claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5"]
  static let efforts = ["low", "medium", "high"]
  static let wakeWords = ["claude", "hey claude"]

  private let defaults = UserDefaults.standard

  @Published var model: String { didSet { defaults.set(model, forKey: "model") } }
  @Published var effort: String { didSet { defaults.set(effort, forKey: "effort") } }
  @Published var userName: String { didSet { defaults.set(userName, forKey: "userName") } }
  @Published var handsFree: Bool { didSet { defaults.set(handsFree, forKey: "handsFree") } }
  @Published var speechRate: Double { didSet { defaults.set(speechRate, forKey: "speechRate") } }
  /// AVSpeechSynthesisVoice identifier; empty means "best installed US English voice".
  @Published var voiceID: String { didSet { defaults.set(voiceID, forKey: "voiceID") } }
  /// "always": our recognizer listens for "Claude" all the time (it holds the glasses mic,
  /// so "Hey Meta" only works after we step aside). "onDemand": Meta AI keeps the mic and
  /// "Hey Meta, open <spoken name>" hands it to us for one conversation.
  @Published var listenMode: String { didSet { defaults.set(listenMode, forKey: "listenMode") } }
  /// The name set for this app in Wearables Developer Center, used only in on-screen hints.
  @Published var spokenName: String { didSet { defaults.set(spokenName, forKey: "spokenName") } }
  /// Temple tap starts a question (and stops Claude mid-answer).
  @Published var tapToTalk: Bool { didSet { defaults.set(tapToTalk, forKey: "tapToTalk") } }
  /// Which touchpad gesture talks to Claude: "swipeBack" (taps stay normal) or "tap".
  @Published var claudeTrigger: String { didSet { defaults.set(claudeTrigger, forKey: "claudeTrigger") } }
  /// Log every glasses signal (pauses, touch events, device state) without acting on taps.
  @Published var gestureTest: Bool { didSet { defaults.set(gestureTest, forKey: "gestureTest") } }
  /// How long "always" mode steps aside after hearing "Hey Meta".
  @Published var metaPauseSeconds: Double {
    didSet { defaults.set(metaPauseSeconds, forKey: "metaPauseSeconds") }
  }
  /// The wearer's own instructions (e.g. copied from claude.ai). The app's rules win on conflict.
  @Published var customInstructions: String {
    didSet { defaults.set(customInstructions, forKey: "customInstructions") }
  }
  @Published var haURL: String { didSet { defaults.set(haURL, forKey: "haURL") } }
  @Published private(set) var hasHAToken: Bool
  /// Read once at launch: MockDeviceKit has to be switched on before anything talks to
  /// the SDK, so changing this takes effect the next time the app starts.
  @Published var useMockGlasses: Bool {
    didSet { defaults.set(useMockGlasses, forKey: "useMockGlasses") }
  }

  @Published private(set) var hasAPIKey: Bool

  private init() {
    _model = Published(initialValue: defaults.string(forKey: "model") ?? "claude-sonnet-5-5")
    _effort = Published(initialValue: defaults.string(forKey: "effort") ?? "low")
    _userName = Published(initialValue: defaults.string(forKey: "userName") ?? "")
    _handsFree = Published(initialValue: defaults.object(forKey: "handsFree") as? Bool ?? true)
    _speechRate = Published(initialValue: defaults.object(forKey: "speechRate") as? Double ?? 0.52)
    _useMockGlasses = Published(initialValue: defaults.bool(forKey: "useMockGlasses"))
    _voiceID = Published(initialValue: defaults.string(forKey: "voiceID") ?? "")
    _listenMode = Published(initialValue: defaults.string(forKey: "listenMode") ?? "always")
    _spokenName = Published(initialValue: defaults.string(forKey: "spokenName") ?? "Claude")
    _tapToTalk = Published(initialValue: defaults.object(forKey: "tapToTalk") as? Bool ?? false)
    _gestureTest = Published(initialValue: false)
    _claudeTrigger = Published(initialValue: defaults.string(forKey: "claudeTrigger") ?? "swipeBack")
    _metaPauseSeconds = Published(
      initialValue: defaults.object(forKey: "metaPauseSeconds") as? Double ?? 45)
    _customInstructions = Published(initialValue: defaults.string(forKey: "customInstructions") ?? "")
    _haURL = Published(initialValue: defaults.string(forKey: "haURL") ?? "")
    _hasHAToken = Published(initialValue: !(Keychain.read("ha_token") ?? "").isEmpty)
    _hasAPIKey = Published(initialValue: !(Keychain.read("anthropic_api_key") ?? "").isEmpty)
  }

  var apiKey: String? { Keychain.read("anthropic_api_key") }

  func setAPIKey(_ key: String) {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    Keychain.write("anthropic_api_key", value: trimmed)
    hasAPIKey = !trimmed.isEmpty
    Log.shared.info(trimmed.isEmpty ? "API key cleared" : "API key saved")
  }

  var haToken: String? { Keychain.read("ha_token") }

  func setHAToken(_ token: String) {
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    Keychain.write("ha_token", value: trimmed)
    hasHAToken = !trimmed.isEmpty
    Log.shared.info(trimmed.isEmpty ? "Home Assistant token cleared" : "Home Assistant token saved")
  }

  var homeAssistantConfigured: Bool {
    hasHAToken && URL(string: haURL.trimmingCharacters(in: .whitespaces))?.host != nil
  }
}
