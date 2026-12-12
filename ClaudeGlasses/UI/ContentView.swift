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
      ScrollView {
        VStack(spacing: 16) {
          if !isReady { setupCard }
          micCard
          actions
          askField
          if SimulatedGlasses.isActive { simulatedCard }
          if let photo = glasses.lastPhoto { photoCard(photo) }
          conversation
        }
        .padding(.horizontal)
        .padding(.bottom, 32)
      }
      .background(Theme.page)
      .navigationTitle("Claude")
      .toolbar {
        ToolbarItem(placement: .topBarLeading) { glassesBadge }
        ToolbarItemGroup(placement: .topBarTrailing) {
          Button { showLog = true } label: { Image(systemName: "text.alignleft") }
          Button { showSettings = true } label: { Image(systemName: "gearshape") }
        }
      }
      .sheet(isPresented: $showSettings) { SettingsView() }
      .sheet(isPresented: $showLog) { LogView() }
      .onChange(of: glasses.isRegistered) { _, registered in
        if registered { model.resumeIfNeeded() }
      }
    }
    .tint(Theme.claude)
  }

  // MARK: Setup

  private var isReady: Bool {
    settings.hasAPIKey && glasses.isRegistered
      && glasses.permissions[.microphone] != "Not granted"
  }

  private var setupCard: some View {
    Card {
      Text("Get set up").font(.headline)
      setupRow("Anthropic API key", done: settings.hasAPIKey, action: "Add") { showSettings = true }
      setupRow("Connect glasses to Meta AI", done: glasses.isRegistered, action: "Connect") {
        Task { await glasses.register() }
      }
      if glasses.isRegistered {
        setupRow(
          "Microphone permission", done: glasses.permissions[.microphone] == "Granted",
          action: "Allow"
        ) { Task { await glasses.request(.microphone) } }
      }
    }
    .task { await glasses.refreshPermissions() }
  }

  private func setupRow(_ title: String, done: Bool, action: String, perform: @escaping () -> Void)
    -> some View
  {
    HStack {
      Image(systemName: done ? "checkmark.circle.fill" : "circle")
        .foregroundStyle(done ? Color.green : Color.secondary)
      Text(title)
      Spacer()
      if !done {
        Button(action, action: perform)
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
      }
    }
    .font(.subheadline)
  }

  // MARK: Who has the mic

  private enum MicOwner { case claude, meta, busy, connecting, off }

  private var owner: MicOwner {
    if glasses.isYielding { return .meta }
    switch model.phase {
    case .thinking, .speaking, .awaitingQuestion: return .busy
    default: break
    }
    if !settings.handsFree { return .off }
    return glasses.speechState == "started" ? .claude : .connecting
  }

  private var micCard: some View {
    let color = owner == .meta ? Theme.meta : Theme.claude
    return Card {
      HStack(alignment: .center, spacing: 16) {
        ZStack {
          Circle().fill(color.opacity(owner == .off ? 0.08 : 0.16)).frame(width: 64, height: 64)
          Image(systemName: micIcon)
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(owner == .off ? Color.secondary : color)
            .symbolEffect(.pulse, isActive: owner == .claude || owner == .busy)
        }
        VStack(alignment: .leading, spacing: 4) {
          Text(micTitle).font(.title3.weight(.semibold))
          micSubtitle
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }

      if !model.lastHeard.isEmpty, owner != .meta {
        Text("“\(model.lastHeard)”")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }

      if owner == .meta {
        Button("Take the glasses back now") { model.takeBackFromMeta() }
          .buttonStyle(PillButtonStyle(tint: Theme.meta))
      } else if owner == .claude {
        Button("Hand to Meta AI") { model.handToMeta() }
          .buttonStyle(PillButtonStyle(tint: Theme.meta))
      } else if owner == .busy, model.phase == .speaking {
        Button("Stop talking") { model.stopSpeaking() }
          .buttonStyle(PillButtonStyle())
      } else if owner == .off {
        Button("Turn on hands-free") { model.setHandsFree(true) }
          .buttonStyle(PillButtonStyle(filled: true))
          .disabled(!glasses.isRegistered)
      }
    }
  }

  private var micIcon: String {
    switch owner {
    case .meta: return "arrow.left.arrow.right"
    case .claude: return "waveform"
    case .busy: return model.phase == .speaking ? "speaker.wave.2.fill" : "sparkles"
    case .connecting: return "antenna.radiowaves.left.and.right"
    case .off: return "mic.slash"
    }
  }

  private var micTitle: String {
    switch owner {
    case .meta: return "Meta AI has the glasses"
    case .claude: return "Claude is listening"
    case .busy:
      if model.phase == .awaitingQuestion { return "Go ahead…" }
      if model.phase == .speaking { return "Claude is talking" }
      return model.status.isEmpty ? "Thinking…" : model.status
    case .connecting: return glasses.isRegistered ? "Connecting to your glasses…" : "Glasses not connected"
    case .off: return "Hands-free is off"
    }
  }

  @ViewBuilder private var micSubtitle: some View {
    switch owner {
    case .meta:
      TimelineView(.periodic(from: .now, by: 1)) { context in
        let left = max(0, Int((glasses.metaUntil ?? context.date).timeIntervalSince(context.date)))
        Text("Say “Hey Meta…” now · Claude back in \(left)s")
      }
    case .claude:
      Text("Say “Claude…”. Saying “Hey Meta” hands off.")
    case .busy:
      Text(verbatim: model.phase == .awaitingQuestion ? "Ask your question." : " ")
    case .connecting:
      Text(glasses.isRegistered ? "Put them on and unfold them." : "Finish setup above.")
    case .off:
      Text("Meta AI has the mic. Claude only answers from the phone.")
    }
  }

  // MARK: Actions

  private var actions: some View {
    HStack(spacing: 10) {
      Button { model.listenForQuestion() } label: { Label("Ask", systemImage: "mic.fill") }
        .buttonStyle(PillButtonStyle(filled: true))
        .disabled(!glasses.isRegistered)
      Button { model.lookAndDescribe() } label: { Label("Look", systemImage: "eye") }
        .buttonStyle(PillButtonStyle())
        .disabled(!glasses.isRegistered)
      Button { model.newConversation() } label: { Label("New", systemImage: "plus.bubble") }
        .buttonStyle(PillButtonStyle())
    }
  }

  private var askField: some View {
    HStack(spacing: 8) {
      TextField("Type a question", text: $typed)
        .submitLabel(.send)
        .onSubmit(sendTyped)
      Button(action: sendTyped) {
        Image(systemName: "arrow.up.circle.fill").font(.title2)
      }
      .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(Theme.card, in: Capsule())
  }

  private var simulatedCard: some View {
    Card {
      Text("Simulated glasses").font(.headline)
      HStack {
        TextField("Pretend the glasses heard…", text: $simulated)
          .onSubmit(sendSimulated)
        Button("Hear", action: sendSimulated).disabled(simulated.isEmpty)
      }
    }
  }

  private func photoCard(_ photo: UIImage) -> some View {
    Image(uiImage: photo)
      .resizable()
      .scaledToFill()
      .frame(height: 180)
      .frame(maxWidth: .infinity)
      .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
  }

  // MARK: Conversation

  @ViewBuilder private var conversation: some View {
    if !model.exchanges.isEmpty {
      VStack(spacing: 10) {
        ForEach(model.exchanges) { exchange in
          VStack(spacing: 6) {
            HStack {
              Spacer(minLength: 48)
              Text(exchange.question)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .foregroundStyle(.white)
                .background(Theme.claude, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            HStack {
              Group {
                if exchange.answer.isEmpty {
                  ProgressView()
                } else {
                  Text(exchange.answer)
                }
              }
              .padding(.horizontal, 14).padding(.vertical, 9)
              .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
              Spacer(minLength: 48)
            }
          }
          .font(.subheadline)
        }
      }
    }
  }

  // MARK: Toolbar

  private var glassesBadge: some View {
    HStack(spacing: 4) {
      Image(systemName: "eyeglasses")
      if glasses.linkConnected {
        if let battery = glasses.battery { Text("\(battery)%") }
        if glasses.isFolded == true {
          Text("folded")
        } else if glasses.isWorn == false {
          Text("off face")
        }
      } else {
        Text("offline")
      }
    }
    .font(.caption.weight(.medium))
    .foregroundStyle(glasses.linkConnected ? Color.primary : Color.secondary)
    .padding(.horizontal, 10).padding(.vertical, 5)
    .background(Theme.card, in: Capsule())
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
