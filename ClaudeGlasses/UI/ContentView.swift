import SwiftUI
import UIKit

struct ContentView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var glasses: GlassesService
  @EnvironmentObject private var settings: Settings
  @State private var typed = ""
  @State private var simulated = ""
  @State private var showSettings = false
  @State private var showLog = false

  var body: some View {
    NavigationStack {
      List {
        if !settings.hasAPIKey {
          Section {
            Button("Add your Anthropic API key") { showSettings = true }
          } footer: {
            Text("Claude can't answer until there's a key in Settings.")
          }
        }

        glassesSection
        askSection

        if SimulatedGlasses.isActive {
          Section("Simulated glasses") {
            HStack {
              TextField("Say \"Claude, …\"", text: $simulated)
                .onSubmit(sendSimulated)
              Button("Hear", action: sendSimulated)
                .disabled(simulated.isEmpty)
            }
          }
        }

        if let photo = glasses.lastPhoto {
          Section("Last photo") {
            Image(uiImage: photo)
              .resizable()
              .scaledToFit()
              .frame(maxHeight: 240)
              .frame(maxWidth: .infinity)
          }
        }

        if !model.exchanges.isEmpty {
          Section("Conversation") {
            ForEach(model.exchanges) { exchange in
              VStack(alignment: .leading, spacing: 6) {
                Text(exchange.question).font(.subheadline.weight(.semibold))
                Text(exchange.answer).font(.subheadline).foregroundStyle(.secondary)
              }
              .padding(.vertical, 2)
            }
          }
        }
      }
      .navigationTitle("Claude Glasses")
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button("Log") { showLog = true }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button {
            showSettings = true
          } label: {
            Image(systemName: "gearshape")
          }
        }
      }
      .sheet(isPresented: $showSettings) { SettingsView() }
      .sheet(isPresented: $showLog) { LogView() }
      .onChange(of: glasses.isRegistered) { _, registered in
        if registered { model.resumeIfNeeded() }
      }
    }
  }

  private var glassesSection: some View {
    Section("Glasses") {
      row("Meta AI", glasses.isRegistered ? "Connected" : glasses.registration)
      row("Glasses", glasses.deviceCount == 0 ? "None found" : glasses.deviceSummary)
      row("Session", glasses.sessionState)
      if settings.tapToTalk { row("Touchpad", glasses.inputsState) }
      row("Speech", glasses.speechState + (glasses.lastTranscriptAt.map { " · heard \(Self.ago($0))" } ?? ""))
      row("Status", model.phase.rawValue + (model.status.isEmpty ? "" : " · \(model.status)"))
      if !model.lastHeard.isEmpty {
        row("Heard", model.lastHeard)
      }

      if !glasses.isRegistered {
        Button("Connect glasses") { Task { await glasses.register() } }
      }
      if settings.listenMode == "onDemand" {
        Text(
          settings.claudeTrigger == "tap"
            ? "Tap the temple to ask Claude. Meta AI keeps the microphone the rest of the time."
            : "Swipe back on the temple to ask Claude; swipe back again to hand the mic to Meta AI."
        )
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        Toggle(
          "Hands-free (say \"Claude…\")",
          isOn: Binding(get: { settings.handsFree }, set: { model.setHandsFree($0) })
        )
        .disabled(!glasses.isRegistered)
        if settings.handsFree {
          if glasses.isYielding {
            Button("Resume listening now") { model.resumeFromPause() }
          } else {
            Button("Pause so \"Hey Meta\" works") { model.pauseForMeta() }
          }
        }
      }
      Button("Listen for a question") { model.listenForQuestion() }
        .disabled(!glasses.isRegistered)
    }
  }

  private var askSection: some View {
    Section("Ask") {
      HStack {
        TextField("Type a question", text: $typed)
          .onSubmit(sendTyped)
        Button("Ask", action: sendTyped)
          .disabled(typed.isEmpty)
      }
      Button("What am I looking at?") { model.lookAndDescribe() }
        .disabled(!glasses.isRegistered)
      if model.phase == .speaking {
        Button("Stop talking", role: .destructive) { model.stopSpeaking() }
      }
    }
  }

  private func row(_ label: String, _ value: String) -> some View {
    HStack(alignment: .top) {
      Text(label).foregroundStyle(.secondary)
      Spacer()
      Text(value).multilineTextAlignment(.trailing)
    }
    .font(.subheadline)
  }

  private static func ago(_ date: Date) -> String {
    let seconds = Int(Date().timeIntervalSince(date))
    return seconds < 60 ? "\(seconds)s ago" : "\(seconds / 60)m ago"
  }

  private func sendTyped() {
    model.ask(typed)
    typed = ""
  }

  private func sendSimulated() {
    SimulatedGlasses.say(simulated)
    simulated = ""
  }
}
