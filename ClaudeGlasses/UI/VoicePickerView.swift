import AVFoundation
import SwiftUI

/// Pick the voice Claude speaks with. Tapping a voice selects it and plays a sample.
struct VoicePickerView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var settings: Settings
  @State private var voices: [AVSpeechSynthesisVoice] = []
  @State private var personalVoiceStatus = ""

  var body: some View {
    List {
      Section {
        Button("Request Personal Voice") {
          Task {
            personalVoiceStatus = await Speaker.requestPersonalVoice()
            reload()
          }
        }
        if !personalVoiceStatus.isEmpty {
          Text("Personal Voice: \(personalVoiceStatus)").foregroundStyle(.secondary)
        }
      } footer: {
        Text(
          "Personal Voice is your own voice, made in iOS Settings > Accessibility > Personal Voice. Turn on \"Allow Apps to Request to Use\" there first. For better stock voices, download Premium or Enhanced ones in Settings > Accessibility > Spoken Content > Voices > English."
        )
      }

      Section("Voices on this iPhone") {
        voiceRow(name: "Automatic (best US English)", detail: "", id: "")
        ForEach(voices, id: \.identifier) { voice in
          voiceRow(name: voice.name, detail: Self.detail(voice), id: voice.identifier)
        }
      }
    }
    .navigationTitle("Voice")
    .onAppear(perform: reload)
  }

  private func voiceRow(name: String, detail: String, id: String) -> some View {
    Button {
      settings.voiceID = id
      model.testVoice()
    } label: {
      HStack {
        VStack(alignment: .leading) {
          Text(name).foregroundStyle(.primary)
          if !detail.isEmpty {
            Text(detail).font(.caption).foregroundStyle(.secondary)
          }
        }
        Spacer()
        if settings.voiceID == id {
          Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
        }
      }
    }
  }

  private func reload() {
    voices = Speaker.englishVoices()
  }

  private static func detail(_ voice: AVSpeechSynthesisVoice) -> String {
    var parts = [voice.language]
    if voice.voiceTraits.contains(.isPersonalVoice) {
      parts.append("Personal Voice")
    } else {
      switch voice.quality {
      case .premium: parts.append("Premium")
      case .enhanced: parts.append("Enhanced")
      default: parts.append("Standard")
      }
    }
    return parts.joined(separator: " · ")
  }
}
