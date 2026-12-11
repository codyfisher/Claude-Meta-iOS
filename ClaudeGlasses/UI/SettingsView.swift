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

  var body: some View {
    NavigationStack {
      Form {
        Section {
          SecureField(settings.hasAPIKey ? "Key saved (enter to replace)" : "sk-ant-…", text: $keyDraft)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          Button("Save key") {
            settings.setAPIKey(keyDraft)
            keyDraft = ""
          }
          .disabled(keyDraft.isEmpty)
          if settings.hasAPIKey {
            Button("Remove key", role: .destructive) { settings.setAPIKey("") }
          }
        } header: {
          Text("Anthropic API key")
        } footer: {
          Text("Stored in the iPhone Keychain on this device only. Get one at platform.claude.com.")
        }

        Section("Claude") {
          Picker("Model", selection: $settings.model) {
            ForEach(Settings.models, id: \.self) { Text($0) }
          }
          Picker("Effort", selection: $settings.effort) {
            ForEach(Settings.efforts, id: \.self) { Text($0) }
          }
          TextField("Your name (optional)", text: $settings.userName)
          Button("Start a new conversation") { model.newConversation() }
        }

        Section {
          Toggle(
            "Touchpad talks to Claude",
            isOn: Binding(get: { settings.tapToTalk }, set: { model.setTapToTalk($0) }))
          if settings.tapToTalk {
            Picker("Gesture", selection: $settings.claudeTrigger) {
              Text("Swipe back").tag("swipeBack")
              Text("Tap").tag("tap")
            }
          }
          Picker(
            "Mode",
            selection: Binding(get: { settings.listenMode }, set: { model.setListenMode($0) })
          ) {
            Text("Always").tag("always")
            Text("Tap / on request").tag("onDemand")
          }
          .pickerStyle(.segmented)
          if settings.listenMode == "onDemand" {
            HStack {
              Text("Spoken name")
              TextField("Claude", text: $settings.spokenName)
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
            }
          }
          if settings.listenMode == "always" {
            Stepper(
              "Step aside for Meta: \(Int(settings.metaPauseSeconds))s",
              value: $settings.metaPauseSeconds, in: 15...180, step: 15)
          }
        } header: {
          Text("Listening")
        } footer: {
          Text(
            settings.listenMode == "always"
              ? "Always: say \"Claude, …\" any time. This holds the glasses microphone, so when the app hears \"Hey Meta\" it steps aside for the time above. Say \"Hey Meta\" again and Meta AI answers."
              : "Tap / on request: Meta AI keeps the microphone and \"Hey Meta\" works normally. Swipe back (or tap, per the setting) to ask Claude; swipe back again to give the mic to Meta AI. Or say \"Hey Meta, open the \(settings.spokenName) app\" (the name set in Wearables Developer Center; needs a release-channel build, see README), ask your question, and the microphone goes back to Meta AI when you're done."
          )
        }

        Section {
          TextEditor(text: $settings.customInstructions)
            .frame(minHeight: 160)
            .font(.callout)
            .autocorrectionDisabled()
          if !settings.customInstructions.isEmpty {
            Button("Clear instructions", role: .destructive) { settings.customInstructions = "" }
          }
        } header: {
          Text("Your instructions")
        } footer: {
          Text(
            "Paste the instructions you use on claude.ai. Claude follows them on the glasses, but the app's own rules win where they clash (spoken plain text, short answers, Home Assistant safety). Changes start a new conversation."
          )
        }

        Section("Voice") {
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
          VStack(alignment: .leading) {
            Text("Speaking rate")
            Slider(value: $settings.speechRate, in: 0.4...0.62)
          }
          Button("Test voice") { model.testVoice() }
        }

        Section {
          TextField("http://ha.internal:8123", text: $settings.haURL)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          SecureField(settings.hasHAToken ? "Token saved (enter to replace)" : "Long-lived access token", text: $haTokenDraft)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          Button("Save token") {
            settings.setHAToken(haTokenDraft)
            haTokenDraft = ""
          }
          .disabled(haTokenDraft.isEmpty)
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
          Text(
            "Create a token in Home Assistant under your profile > Security > Long-lived access tokens. A local address only works on your home Wi-Fi. Claude asks before unlocking doors, opening the garage, or disarming an alarm."
          )
        }

        Section {
          permissionRow(.microphone)
          permissionRow(.camera)
          Button("Refresh") { Task { await glasses.refreshPermissions() } }
            .disabled(!glasses.isRegistered)
        } header: {
          Text("Glasses permissions")
        } footer: {
          Text(
            glasses.isRegistered
              ? "Request opens Meta AI to approve. Microphone is for hands-free listening, camera is for photos."
              : "Connect glasses first, then request permissions here.")
        }

        Section {
          Toggle("Gesture test (log only)", isOn: $settings.gestureTest)
        } header: {
          Text("Diagnostics")
        } footer: {
          Text(
            "While on, taps don't start Claude. Every pause, touch event and device change is logged as a GESTURE line with the time since the last one. Turn it off when you're done."
          )
        }

        Section {
          Button("Test glasses photo") { model.testPhoto() }
            .disabled(!glasses.isRegistered)
          if glasses.isRegistered {
            Button("Disconnect from Meta AI", role: .destructive) {
              Task { await glasses.unregister() }
            }
          }
          Toggle("Use simulated glasses", isOn: $settings.useMockGlasses)
        } header: {
          Text("Glasses")
        } footer: {
          Text(
            "Simulated glasses use the phone's back camera and let you type what the glasses \"hear\". Quit and reopen the app after changing this."
          )
        }

        Section("About") {
          Text(
            "iOS port of martucc/rayban-claude (MIT). Not affiliated with Meta or Anthropic."
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Settings")
      .task { await glasses.refreshPermissions() }
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
  }

  private func permissionRow(_ permission: Permission) -> some View {
    HStack {
      Text(GlassesService.name(of: permission))
      Spacer()
      Text(glasses.permissions[permission] ?? "—")
        .foregroundStyle(glasses.permissions[permission] == "Granted" ? Color.green : Color.secondary)
      Button("Request") { Task { await glasses.request(permission) } }
        .buttonStyle(.bordered)
        .disabled(!glasses.isRegistered)
    }
  }
}
