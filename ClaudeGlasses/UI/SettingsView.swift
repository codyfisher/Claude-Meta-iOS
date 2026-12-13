import AVFoundation
import MWDATCore
import SwiftUI

struct SettingsView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var glasses: GlassesService
  @EnvironmentObject private var settings: Settings
  @Environment(\.dismiss) private var dismiss
  @State private var keyDraft = ""
  @State private var haTokenDraft = ""
  @State private var haStatus = ""
  @State private var output = AudioRoutePicker.currentOutput()

  var body: some View {
    NavigationStack {
      Form {
        claudeSection
        listeningSection
        voiceSection
        homeAssistantSection
        glassesSection
        developerSection
      }
      .navigationTitle("Settings")
      .navigationBarTitleDisplayMode(.inline)
      .task { await glasses.refreshPermissions() }
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .tint(Theme.claude)
  }

  // MARK: Claude

  private var claudeSection: some View {
    Section {
      HStack {
        SecureField(settings.hasAPIKey ? "Key saved · paste to replace" : "Anthropic API key", text: $keyDraft)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        if !keyDraft.isEmpty {
          Button("Save") {
            settings.setAPIKey(keyDraft)
            keyDraft = ""
          }
        } else if settings.hasAPIKey {
          Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
        }
      }

      choicePicker("Model", selection: $settings.model, choices: Settings.models, recommended: "Sonnet 5.5")
      choicePicker("Effort", selection: $settings.effort, choices: Settings.efforts, recommended: "Low")

      NavigationLink {
        InstructionsView()
      } label: {
        HStack {
          Text("Your instructions")
          Spacer()
          Text(settings.customInstructions.isEmpty ? "None" : "\(settings.customInstructions.count) chars")
            .foregroundStyle(.secondary)
        }
      }
      TextField("Your name (optional)", text: $settings.userName)
      Button("Start a new conversation") { model.newConversation() }
    } header: {
      Text("Claude")
    } footer: {
      Text("The key stays in this iPhone's Keychain. Get one at platform.claude.com.")
    }
  }

  private func choicePicker(
    _ title: String, selection: Binding<String>, choices: [Settings.Choice], recommended: String
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Picker(title, selection: selection) {
        ForEach(choices) { Text($0.name).tag($0.id) }
      }
      if let chosen = choices.first(where: { $0.id == selection.wrappedValue }) {
        Text(chosen.note).font(.caption).foregroundStyle(.secondary)
      }
      Recommended(text: "Recommended: \(recommended)")
    }
  }

  // MARK: Listening

  private var listeningSection: some View {
    Section {
      VStack(alignment: .leading, spacing: 6) {
        Toggle(
          "Hands-free",
          isOn: Binding(get: { settings.handsFree }, set: { model.setHandsFree($0) })
        )
        .disabled(!glasses.isRegistered)
        Recommended(text: "Recommended: On")
      }
      VStack(alignment: .leading, spacing: 6) {
        Stepper(
          "Meta AI gets the glasses for \(Int(settings.metaPauseSeconds))s",
          value: $settings.metaPauseSeconds, in: 15...180, step: 15)
        Recommended(text: "Recommended: 60s")
      }
    } header: {
      Text("Listening")
    } footer: {
      Text(
        "Say “Claude…” any time. Claude holds the glasses mic while it listens, so the first “Hey Meta” hands the glasses to Meta AI: you hear two falling notes, then say “Hey Meta…” again. Two rising notes mean Claude is listening again."
      )
    }
  }

  // MARK: Voice

  private var voiceSection: some View {
    Section {
      NavigationLink {
        VoicePickerView()
      } label: {
        HStack {
          Text("Voice")
          Spacer()
          Text(settings.voiceID.isEmpty ? "Automatic" : (Speaker.selectedVoice()?.name ?? "?"))
            .foregroundStyle(.secondary)
        }
      }
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Image(systemName: "tortoise").foregroundStyle(.secondary)
          Slider(value: $settings.speechRate, in: 0.4...0.62)
          Image(systemName: "hare").foregroundStyle(.secondary)
        }
        Recommended(text: "Recommended: middle of the slider")
      }
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Speaks through")
          Text(output).font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        AudioRoutePicker().frame(width: 36, height: 36)
      }
      .onReceive(
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
          .receive(on: RunLoop.main)
      ) { _ in output = AudioRoutePicker.currentOutput() }
      Button("Play a sample") { model.testVoice() }
    } header: {
      Text("Voice")
    } footer: {
      Text("With AirPods also connected, iOS speaks through whichever connected last; tap the picker to choose your glasses. Premium and Enhanced voices sound far better. Download them in iOS Settings › Accessibility › Spoken Content › Voices.")
    }
  }

  // MARK: Home Assistant

  private var homeAssistantSection: some View {
    Section {
      TextField("http://ha.internal:8123", text: $settings.haURL)
        .keyboardType(.URL)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      HStack {
        SecureField(settings.hasHAToken ? "Token saved · paste to replace" : "Long-lived access token", text: $haTokenDraft)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        if !haTokenDraft.isEmpty {
          Button("Save") {
            settings.setHAToken(haTokenDraft)
            haTokenDraft = ""
          }
        }
      }
      Button("Test connection") {
        haStatus = "Testing…"
        Task { haStatus = await HomeAssistant.ping() }
      }
      .disabled(!settings.homeAssistantConfigured)
      if !haStatus.isEmpty {
        Text(haStatus).font(.footnote).foregroundStyle(.secondary)
      }
      if settings.hasHAToken {
        Button("Remove token", role: .destructive) { settings.setHAToken("") }
      }
    } header: {
      Text("Home Assistant")
    } footer: {
      Text("Create a token in Home Assistant under your profile › Security. A local address only works on home Wi-Fi or your VPN. Claude always asks before unlocking, opening the garage, or disarming an alarm.")
    }
  }

  // MARK: Glasses

  private var glassesSection: some View {
    Section {
      HStack {
        Text("Meta AI")
        Spacer()
        if glasses.isRegistered {
          Label("Connected", systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
        } else {
          Button("Connect") { Task { await glasses.register() } }
        }
      }
      permissionRow(.microphone)
      permissionRow(.camera)
      if let problem = glasses.firmwareProblem {
        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
      }
      Button("Take a test photo") { model.testPhoto() }
        .disabled(!glasses.isRegistered)
      if glasses.isRegistered {
        Button("Disconnect from Meta AI", role: .destructive) {
          Task { await glasses.unregister() }
        }
      }
    } header: {
      Text("Glasses")
    } footer: {
      Text("Microphone is for listening, camera is for “what am I looking at”. Photos need a paid Apple developer account to sign the app.")
    }
  }

  private func permissionRow(_ permission: Permission) -> some View {
    HStack {
      Text(GlassesService.name(of: permission))
      Spacer()
      if glasses.permissions[permission] == "Granted" {
        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
      } else {
        Button("Allow") { Task { await glasses.request(permission) } }
          .disabled(!glasses.isRegistered)
      }
    }
  }

  // MARK: Developer

  private var developerSection: some View {
    Section {
      Toggle("Simulated glasses", isOn: $settings.useMockGlasses)
    } header: {
      Text("Developer")
    } footer: {
      Text("For testing without glasses: uses the phone's camera and lets you type what the glasses “hear”. Restart the app after changing. iOS port of martucc/rayban-claude (MIT). Not affiliated with Meta or Anthropic.")
    }
  }
}

struct InstructionsView: View {
  @EnvironmentObject private var settings: Settings

  var body: some View {
    Form {
      Section {
        TextEditor(text: $settings.customInstructions)
          .frame(minHeight: 320)
          .font(.callout)
          .autocorrectionDisabled()
      } footer: {
        Text("Paste what you use on claude.ai. Claude follows it on the glasses, but the app's own rules win where they clash: short spoken answers, plain text, and Home Assistant safety. Changes start a new conversation.")
      }
      if !settings.customInstructions.isEmpty {
        Button("Clear", role: .destructive) { settings.customInstructions = "" }
      }
    }
    .navigationTitle("Your instructions")
    .navigationBarTitleDisplayMode(.inline)
  }
}
