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
  /// True once a Home Assistant action succeeded during the current question.
  private(set) var changedHouse = false
  private var lastActivity = Date.distantPast
  private let maxSteps = 8
  private let idleReset: TimeInterval = 10 * 60

  /// The system prompt is fixed for the life of a conversation. Thinking blocks in the
  /// history are bound to the prompt they were made under; changing it (it used to carry the
  /// current minute) makes the API reject the whole conversation.
  private var conversationSystem: String?

  func reset() {
    history.removeAll()
    conversationSystem = nil
    Log.shared.info("claude: conversation reset")
  }

  func ask(_ question: String) async throws -> Answer {
    let settings = Settings.shared
    guard let key = settings.apiKey, !key.isEmpty else { throw BrainError.noKey }

    if Date().timeIntervalSince(lastActivity) > idleReset || history.count > 40 {
      history.removeAll()
    }
    // A changed prompt (new instructions, name, Home Assistant set up) starts a new
    // conversation; mixing prompts mid-conversation gets thinking blocks rejected.
    let prompt = systemPrompt()
    if prompt != conversationSystem {
      if !history.isEmpty { Log.shared.info("claude: settings changed; starting a new conversation") }
      history.removeAll()
      conversationSystem = prompt
    }
    lastActivity = Date()
    changedHouse = false
    // The time rides on each question instead of the system prompt (see conversationSystem).
    history.append(["role": "user", "content": "(\(Self.timestamp())) \(question)"])
    Log.shared.info("claude: asking (\(settings.model), effort \(settings.effort))")

    for _ in 0..<maxSteps {
      onStatus?("Thinking…")
      let response: [String: Any]
      do {
        response = try await send(key: key)
      } catch BrainError.api(400, let message) where message.contains("signature") {
        // Safety net: drop stored thinking blocks and try once more.
        Log.shared.info("claude: thinking blocks rejected; retrying without them")
        stripThinking()
        response = try await send(key: key)
      }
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
          let input = block["input"] as? [String: Any] ?? [:]
          results.append(await runTool(name: name, id: id, input: input))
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
    var tools = baseTools
    if Settings.shared.homeAssistantConfigured { tools += homeAssistantTools }
    return tools
  }

  private var homeAssistantTools: [[String: Any]] {
    [
      [
        "name": "ha_find_entities",
        "description":
          "Search the user's Home Assistant entities. Returns lines of 'entity_id | friendly name | state'. Use it to find the right entity before changing anything, or to answer questions like 'is the back door locked'.",
        "input_schema": [
          "type": "object",
          "properties": [
            "search": ["type": "string", "description": "Words to match in the entity id or name, e.g. 'fireplace' or 'kitchen light'."],
            "domain": ["type": "string", "description": "Optional domain filter, e.g. light, switch, lock, cover, climate, sensor, binary_sensor."],
          ] as [String: Any],
        ] as [String: Any],
      ],
      [
        "name": "ha_get_state",
        "description": "Full state and attributes of one Home Assistant entity.",
        "input_schema": [
          "type": "object",
          "properties": ["entity_id": ["type": "string"]] as [String: Any],
          "required": ["entity_id"],
        ] as [String: Any],
      ],
      [
        "name": "ha_call_service",
        "description":
          "Call a Home Assistant service (action), e.g. domain 'light' service 'turn_on'. Unlocking, opening a garage door or gate, and disarming an alarm are refused unless 'confirmed' is true: ask the user out loud first and only set confirmed after they clearly say yes.",
        "input_schema": [
          "type": "object",
          "properties": [
            "domain": ["type": "string"],
            "service": ["type": "string"],
            "entity_id": ["type": "string"],
            "data": ["type": "object", "description": "Extra service data, e.g. {\"brightness_pct\": 40} or {\"temperature\": 68}."],
            "confirmed": ["type": "boolean", "description": "True only after the user said yes to a security-sensitive action."],
          ] as [String: Any],
          "required": ["domain", "service"],
        ] as [String: Any],
      ],
    ]
  }

  private var baseTools: [[String: Any]] {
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

  private func runTool(name: String, id: String, input: [String: Any]) async -> [String: Any] {
    switch name {
    case "ha_find_entities":
      onStatus?("Checking the house…")
      return await homeAssistant(id) {
        try await HomeAssistant.findEntities(
          search: input["search"] as? String, domain: input["domain"] as? String)
      }
    case "ha_get_state":
      onStatus?("Checking the house…")
      let entity = input["entity_id"] as? String ?? ""
      return await homeAssistant(id) { try await HomeAssistant.state(of: entity) }
    case "ha_call_service":
      let domain = input["domain"] as? String ?? ""
      let service = input["service"] as? String ?? ""
      let entity = input["entity_id"] as? String ?? ""
      let confirmed = input["confirmed"] as? Bool ?? false
      if HomeAssistant.needsConfirmation(domain: domain, service: service, entityID: entity),
        !confirmed
      {
        Log.shared.info("ha: \(domain).\(service) \(entity) held for confirmation")
        return Self.textResult(
          id,
          "Not done. This action needs the user's spoken confirmation. Ask them, briefly, and call again with confirmed=true only if they say yes.",
          error: true)
      }
      onStatus?("Updating the house…")
      Log.shared.info("ha: calling \(domain).\(service) \(entity)")
      let data = input["data"] as? [String: Any] ?? [:]
      return await homeAssistant(id) {
        let result = try await HomeAssistant.callService(
          domain: domain, service: service, entityID: entity, data: data)
        self.changedHouse = true
        return result
      }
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

  private func homeAssistant(_ id: String, _ work: () async throws -> String) async -> [String: Any] {
    do {
      return Self.textResult(id, try await work())
    } catch {
      return Self.textResult(id, error.localizedDescription, error: true)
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
      "system": conversationSystem ?? systemPrompt(),
      "messages": history,
      "tools": tools,
      // Automatic prompt caching: the system prompt, tools and earlier turns are read from
      // cache on follow-ups at a fraction of the input price.
      "cache_control": ["type": "ephemeral"],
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

    var started = Date()
    var result: (Data, URLResponse)
    do {
      result = try await URLSession.shared.data(for: request)
    } catch let error as URLError where error.code == .networkConnectionLost {
      // iOS reuses a connection the network already dropped (switching Wi-Fi to cellular,
      // or one that sat idle). A fresh attempt almost always works.
      Log.shared.info("claude: connection dropped (\(Int(Date().timeIntervalSince(started)))s); retrying once")
      started = Date()
      result = try await URLSession.shared.data(for: request)
    }
    let (data, response) = result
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

  private func stripThinking() {
    history = history.map { message in
      guard message["role"] as? String == "assistant",
        let content = message["content"] as? [[String: Any]]
      else { return message }
      var copy = message
      copy["content"] = content.filter {
        let type = $0["type"] as? String
        return type != "thinking" && type != "redacted_thinking"
      }
      return copy
    }
  }

  private static func timestamp() -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "EEEE, MMMM d, yyyy, h:mm a"
    return formatter.string(from: Date())
  }

  private func systemPrompt() -> String {
    let custom = Settings.shared.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !custom.isEmpty else { return appRules() }
    // The wearer's text goes first and the app's rules last, with an explicit precedence
    // statement, so nothing pasted in can override how the glasses app has to behave.
    return """
      The wearer has written their own instructions for Claude, usually meant for the Claude \
      chat app. Follow them where they fit a spoken, hands-free assistant.

      <wearer_instructions>
      \(String(custom.prefix(8000)))
      </wearer_instructions>

      Below are the glasses app's rules. They take priority over the wearer's instructions \
      above whenever the two conflict, for example on formatting, length, tools or features \
      that don't exist here (such as searching past chats or memory), the end marker, and the \
      rule about confirming before unlocking doors, opening garage doors or disarming alarms.

      \(appRules())
      """
  }

  private func appRules() -> String {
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
      \(homeAssistantPrompt)
      Ending: after you answer, the app keeps listening for a follow-up. If you don't expect a reply \
      (they said thanks, that's all, or you finished what they asked), end your answer with \(Self.endMarker) \
      and the app stops listening. If you asked them something, leave it off. Never mention the marker.

      Each of the user's messages starts with the current date and time in parentheses. Use it \
      for anything about time or dates, and don't mention it otherwise. Time zone: \(TimeZone.current.identifier).
      """
  }

  private var homeAssistantPrompt: String {
    guard Settings.shared.homeAssistantConfigured else { return "" }
    return """
      - Home Assistant (ha_find_entities, ha_get_state, ha_call_service): control and check the \
      user's house. Find the entity first unless you already know its id. After a change, confirm \
      in a few words ("Fireplace is on."). Never unlock a door, open a garage door or gate, or disarm \
      an alarm without asking first and hearing yes. If Home Assistant is unreachable, say so; they're \
      probably away from home Wi-Fi.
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
