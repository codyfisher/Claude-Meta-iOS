import AVFoundation
import AVKit
import SwiftUI

/// The system AirPlay/Bluetooth picker: with AirPods connected too, iOS plays through
/// whichever connected last, and only the wearer can pick another output.
struct AudioRoutePicker: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let view = AVRoutePickerView()
    view.activeTintColor = UIColor(Theme.claude)
    view.tintColor = .label
    view.prioritizesVideoDevices = false
    return view
  }

  func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}

  static func currentOutput() -> String {
    let names = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName)
    return names.isEmpty ? "Unknown" : names.joined(separator: ", ")
  }
}
