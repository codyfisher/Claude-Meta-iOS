import MWDATCore
import SwiftUI

@main
struct ClaudeGlassesApp: App {
  @StateObject private var model: AppModel
  @Environment(\.scenePhase) private var scenePhase

  init() {
    _model = StateObject(wrappedValue: AppModel.shared)
  }

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(model)
        .environmentObject(model.glasses)
        .environmentObject(Settings.shared)
        .environmentObject(Log.shared)
        .onOpenURL { model.handle(url: $0) }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { model.resumeIfNeeded() }
    }
  }
}
