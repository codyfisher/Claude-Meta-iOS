import MWDATCore
import SwiftUI

@main
struct ClaudeGlassesApp: App {
  @StateObject private var model: AppModel
  @Environment(\.scenePhase) private var scenePhase

  init() {
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    Log.shared.info("Claude Glasses \(version) starting")
    do {
      try Wearables.configure()
    } catch {
      Log.shared.error("Wearables.configure failed: \(error.localizedDescription)")
    }
    if Settings.shared.useMockGlasses {
      SimulatedGlasses.enable()
    }
    _model = StateObject(wrappedValue: AppModel())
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
