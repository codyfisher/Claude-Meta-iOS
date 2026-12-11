import Foundation
import MWDATMockDevice

/// Simulated glasses for testing without hardware. The phone's back camera stands in for
/// the glasses camera, and typed text can be injected as if the glasses heard it.
enum SimulatedGlasses {
  nonisolated(unsafe) private static var glasses: (any MockGlasses)?

  static var isActive: Bool { glasses != nil }

  static func enable() {
    let kit = MockDeviceKit.shared
    kit.enable()
    do {
      let device = try kit.pairGlasses(model: .rayBanMeta)
      device.powerOn()
      device.unfold()
      device.don()
      device.services.camera.setCameraFeed(cameraFacing: .back)
      device.services.speech.setTranscriptionSource(.injected)
      glasses = device
      Log.shared.info("mock: simulated Ray-Ban Meta paired")
    } catch {
      Log.shared.error("mock: could not pair simulated glasses: \(error.localizedDescription)")
    }
  }

  /// Pretend the glasses heard `text`.
  static func say(_ text: String) {
    guard let glasses else { return }
    glasses.services.speech.simulateTranscription(text: text, isFinal: true, confidence: 1)
  }
}
