import AppIntents

// Shortcuts actions for who has the glasses mic. Each runs without opening the app, so
// they work from the Action Button, Back Tap, Control Center, Siri and automations.

struct SwitchAssistantIntent: AppIntent {
  static let title: LocalizedStringResource = "Switch Between Claude and Meta AI"
  static let description: IntentDescription? = IntentDescription(
    "Hands the glasses to Meta AI, or takes them back for Claude when Meta AI has them. After handing off, say “Hey Meta” once.")
  static let openAppWhenRun = false

  @MainActor
  func perform() async throws -> some IntentResult & ProvidesDialog {
    let message = AppModel.shared.switchAssistant()
    return .result(dialog: "\(message)")
  }
}

struct HandToMetaIntent: AppIntent {
  static let title: LocalizedStringResource = "Give Glasses to Meta AI"
  static let description: IntentDescription? = IntentDescription(
    "Claude steps aside so “Hey Meta” works on the first try. Claude takes the glasses back after the Meta AI time set in the app.")
  static let openAppWhenRun = false

  @MainActor
  func perform() async throws -> some IntentResult {
    AppModel.shared.handToMeta()
    return .result()
  }
}

struct TakeBackIntent: AppIntent {
  static let title: LocalizedStringResource = "Give Glasses Back to Claude"
  static let description: IntentDescription? = IntentDescription(
    "Ends Meta AI's turn early and Claude starts listening again.")
  static let openAppWhenRun = false

  @MainActor
  func perform() async throws -> some IntentResult {
    AppModel.shared.takeBackFromMeta()
    return .result()
  }
}

struct ListenForQuestionIntent: AppIntent {
  static let title: LocalizedStringResource = "Ask Claude"
  static let description: IntentDescription? = IntentDescription(
    "Claude says “Go ahead.” through the glasses and listens for one question, no wake word needed.")
  static let openAppWhenRun = false

  @MainActor
  func perform() async throws -> some IntentResult {
    AppModel.shared.listenForQuestion()
    return .result()
  }
}

struct SetHandsFreeIntent: AppIntent {
  static let title: LocalizedStringResource = "Set Claude Hands-Free"
  static let description: IntentDescription? = IntentDescription(
    "On: Claude listens for its name. Off: Meta AI keeps the glasses until you turn it back on. Useful in automations, like off while driving.")
  static let openAppWhenRun = false

  @Parameter(title: "Hands-free", default: true)
  var on: Bool

  static var parameterSummary: some ParameterSummary {
    Summary("Turn Claude hands-free \(\.$on)")
  }

  @MainActor
  func perform() async throws -> some IntentResult {
    AppModel.shared.setHandsFree(on)
    return .result()
  }
}

struct ClaudeGlassesShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: SwitchAssistantIntent(),
      phrases: ["Switch \(.applicationName)", "Switch assistants in \(.applicationName)"],
      shortTitle: "Switch Assistant",
      systemImageName: "arrow.left.arrow.right")
    AppShortcut(
      intent: HandToMetaIntent(),
      phrases: ["Give \(.applicationName) to Meta", "Hand \(.applicationName) to Meta"],
      shortTitle: "Give to Meta AI",
      systemImageName: "arrow.uturn.right")
    AppShortcut(
      intent: TakeBackIntent(),
      phrases: ["Give \(.applicationName) back to Claude", "Take back \(.applicationName)"],
      shortTitle: "Back to Claude",
      systemImageName: "arrow.uturn.left")
    AppShortcut(
      intent: ListenForQuestionIntent(),
      phrases: ["Ask \(.applicationName)", "Ask Claude on \(.applicationName)"],
      shortTitle: "Ask Claude",
      systemImageName: "mic.fill")
  }
}
