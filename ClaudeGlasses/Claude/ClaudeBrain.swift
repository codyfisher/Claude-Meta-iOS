import Foundation

enum BrainError: LocalizedError {
  case noKey
  case api(Int, String)
  case badResponse

  var errorDescription: String? {
    switch self {
    case .noKey: "No API key yet. Add your Anthropic key in Settings."
    case .api(let status, let message): "Claude API error \(status): \(message)"
    case .badResponse: "Claude sent back something I couldn't read."
    }
  }
}

/// Talks to the Claude Messages API directly from the phone. Keeps the running conversation,
/// runs the client-side "look" tool through the glasses camera, and lets Anthropic run web
/// search server-side.
@MainActor
final class ClaudeBrain {
  struct Answer {
    let text: String
    let endsConversation: Bool
  }

  static let endMarker = "[[end]]"

  /// Takes a photo through the glasses and returns JPEG bytes.
  var look: (() async throws -> Data)?
  /// Short status updates for the UI ("Looking…", "Thinking…").
  var onStatus: ((String) -> Void)?

  private var history: [[String: Any]] = []
  private var lastActivity = Date.distantPast
  private let maxSteps = 8
  private let idleReset: TimeInterval = 10 * 60

  func reset() {
    history.removeAll()
    Log.shared.info("claude: conversation reset")
  }

  func ask(_ question: String) async throws -> Answer {
    let settings = Settings.shared
    guard let key = settings.apiKey, !key.isEmpty else { throw BrainError.noKey }

    if Date().timeIntervalSince(lastActivity) > idleReset || history.count > 40 {
      history.removeAll()
    }
    lastActivity = Date()
    history.append(["role": "user", "content": question])
    Log.shared.info("claude: asking (\(settings.model), effort \(settings.effort))")

    for _ in 0..<maxSteps {
      onStatus?("Thinking…")
      let response = try await send(key: key)
      guard let content = response["content"] as? [[String: Any]] else {
        throw BrainError.badResponse
      }
      // Send the assistant turn back exactly as received (thinking and search blocks included).
      history.append(["role": "assistant", "content": content])

      switch response["stop_reason"] as? String ?? "" {
      case "tool_use":
        var results: [[String: Any]] = []
        for block in content where block["type"] as? String == "tool_use" {
          let id = block["id"] as? String ?? ""
          let name = block["name"] as? String ?? ""
          results.append(await runTool(name: name, id: id))
        }
        history.append(["role": "user", "content": results])
      case "pause_turn":
        continue
      case "refusal":
        return Answer(text: "I can't help with that one.", endsConversation: true)
      default:
        let text = content
          .filter { $0["type"] as? String == "text" }
          .compactMap { $0["text"] as? String }
          .joined()
        return Self.parse(text)
      }
    }
    return Answer(text: "That took too many steps. Try asking a different way.", endsConversation: true)
  }

  // MARK: Tools

  private var tools: [[String: Any]] {
    [
      [
        "type": "web_search_20260318",
        "name": "web_search",
        "max_uses": 3,
        "allowed_callers": ["direct"],
        "user_location": ["type": "approximate", "timezone": TimeZone.current.identifier],
      ],
      [
        "name": "look",
        "description":
          "Take a photo with the camera on the user's glasses to see what is in front of them right now. Use it whenever the question is about something they can see: what is this, read this, translate this sign, how much is this, what plant or part is this.",
        "input_schema": ["type": "object", "properties": [String: Any]()] as [String: Any],
      ],
    ]
  }

  private func runTool(name: String, id: String) async -> [String: Any] {
    switch name {
    case "look":
      onStatus?("Looking…")
      guard let look else { return Self.textResult(id, "The camera isn't connected.", error: true) }
      do {
        let jpeg = ImageUtil.prepareForClaude(try await look())
        Log.shared.info("claude: sending photo (\(jpeg.count / 1024) KB)")
        return [
          "type": "tool_result",
          "tool_use_id": id,
          "content": [
            [
              "type": "image",
              "source": [
                "type": "base64",
                "media_type": "image/jpeg",
                "data": jpeg.base64EncodedString(),
              ],
            ]
          ],
        ]
      } catch {
        Log.shared.error("claude: look failed: \(error.localizedDescription)")
        return Self.textResult(id, "Couldn't take a photo: \(error.localizedDescription)", error: true)
      }
    default:
      return Self.textResult(id, "Unknown tool \(name).", error: true)
    }
  }

  private static func textResult(_ id: String, _ text: String, error: Bool = false) -> [String: Any] {
    ["type": "tool_result", "tool_use_id": id, "content": text, "is_error": error]
  }

  // MARK: HTTP

  private func send(key: String) async throws -> [String: Any] {
    let settings = Settings.shared
    var body: [String: Any] = [
      "model": settings.model,
      "max_tokens": 4096,
      "system": systemPrompt(),
      "messages": history,
      "tools": tools,
    ]
    if !settings.effort.isEmpty {
      body["output_config"] = ["effort": settings.effort]
    }

    var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 90
    request.setValue(key, forHTTPHeaderField: "x-api-key")
    request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let started = Date()
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    let ms = Int(Date().timeIntervalSince(started) * 1000)

    guard status == 200, let json else {
      let message =
        ((json?["error"] as? [String: Any])?["message"] as? String)
        ?? String(data: data.prefix(300), encoding: .utf8) ?? "no body"
      Log.shared.error("claude: HTTP \(status) after \(ms) ms: \(message)")
      throw BrainError.api(status, message)
    }
    Log.shared.info("claude: HTTP 200 in \(ms) ms, stop=\(json["stop_reason"] as? String ?? "?")")
    return json
  }

  // MARK: Prompt

  private func systemPrompt() -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "EEEE, MMMM d, yyyy, h:mm a"
    let now = formatter.string(from: Date())
    let name = Settings.shared.userName.trimmingCharacters(in: .whitespaces)
    let who = name.isEmpty ? "" : " The wearer's name is \(name)."
    return """
      You are Claude, running on the Ray-Ban Meta glasses of whoever is wearing them.\(who) \
      They talk to you through the glasses microphone and hear you through the glasses \
      speakers while they're doing something else: working, driving, walking around.

      How to answer:
      - Short. One or two sentences unless they ask for more.
      - Plain speech only. No markdown, lists, emoji, URLs or symbols: everything you write is read aloud.
      - Speech recognition gets words wrong. Go with the most likely meaning.
      - Be direct and useful, like a sharp friend. Skip filler and pleasantries.

      Tools:
      - look: see what's in front of them. Use it on your own whenever the question is about something \
      they can see. Don't announce it; the app already says it's looking.
      - web_search: for anything current, like news, prices, hours, scores or weather.

      Ending: after you answer, the app keeps listening for a follow-up. If you don't expect a reply \
      (they said thanks, that's all, or you finished what they asked), end your answer with \(Self.endMarker) \
      and the app stops listening. If you asked them something, leave it off. Never mention the marker.

      Current date and time: \(now) (\(TimeZone.current.identifier)).
      """
  }

  static func parse(_ raw: String) -> Answer {
    let ends = raw.contains(endMarker)
    var text = raw.replacingOccurrences(of: endMarker, with: "")
    for symbol in ["**", "*", "#", "`"] {
      text = text.replacingOccurrences(of: symbol, with: "")
    }
    text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty { text = "Done." }
    return Answer(text: text, endsConversation: ends)
  }
}
