import Foundation

enum HomeAssistantError: LocalizedError {
  case notConfigured
  case unreachable(String)
  case http(Int, String)

  var errorDescription: String? {
    switch self {
    case .notConfigured: "Home Assistant isn't set up in Settings."
    case .unreachable(let why):
      "Couldn't reach Home Assistant (\(why)). A local address only works on your home Wi-Fi."
    case .http(let status, let body): "Home Assistant returned \(status): \(body)"
    }
  }
}

/// Small REST client for Home Assistant, used as Claude tools.
/// Docs: https://developers.home-assistant.io/docs/api/rest/
enum HomeAssistant {
  /// Actions that must be confirmed out loud before Claude may run them.
  static func needsConfirmation(domain: String, service: String, entityID: String) -> Bool {
    switch domain {
    case "lock": return service != "lock"
    case "alarm_control_panel": return service.hasPrefix("alarm_disarm")
    case "cover":
      let id = entityID.lowercased()
      let isEntry = id.contains("garage") || id.contains("gate") || id.contains("door")
      return isEntry && service != "close_cover"
    default: return false
    }
  }

  static func ping() async -> String {
    do {
      let json = try await request("api/")
      return (json as? [String: Any])?["message"] as? String ?? "Connected"
    } catch {
      return error.localizedDescription
    }
  }

  /// Compact entity list: "entity_id | name | state", filtered by domain and/or search text.
  static func findEntities(search: String?, domain: String?) async throws -> String {
    guard let states = try await request("api/states") as? [[String: Any]] else {
      return "No entities returned."
    }
    let terms = (search ?? "").lowercased()
      .split(separator: " ").map(String.init).filter { !$0.isEmpty }
    let domain = domain?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
    var lines: [String] = []
    for state in states {
      guard let id = state["entity_id"] as? String else { continue }
      if !domain.isEmpty, !id.hasPrefix(domain + ".") { continue }
      let attributes = state["attributes"] as? [String: Any] ?? [:]
      let name = attributes["friendly_name"] as? String ?? ""
      let haystack = (id + " " + name).lowercased()
      if !terms.isEmpty, !terms.allSatisfy({ haystack.contains($0) }) { continue }
      lines.append("\(id) | \(name) | \(state["state"] as? String ?? "?")")
    }
    if lines.isEmpty { return "No matching entities." }
    let shown = lines.prefix(60)
    let more = lines.count > shown.count ? "\n(\(lines.count - shown.count) more; narrow the search)" : ""
    return shown.joined(separator: "\n") + more
  }

  static func state(of entityID: String) async throws -> String {
    let json = try await request("api/states/\(entityID)")
    let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    let text = String(data: data, encoding: .utf8) ?? ""
    return String(text.prefix(2500))
  }

  static func callService(
    domain: String, service: String, entityID: String?, data: [String: Any]
  ) async throws -> String {
    var body = data
    if let entityID, !entityID.isEmpty { body["entity_id"] = entityID }
    let json = try await request("api/services/\(domain)/\(service)", method: "POST", body: body)
    let changed = (json as? [[String: Any]])?
      .compactMap { item -> String? in
        guard let id = item["entity_id"] as? String else { return nil }
        return "\(id) is now \(item["state"] as? String ?? "?")"
      } ?? []
    return changed.isEmpty ? "Done." : changed.joined(separator: "\n")
  }

  private static func request(_ path: String, method: String = "GET", body: [String: Any]? = nil)
    async throws -> Any
  {
    let settings = Settings.shared
    let base = settings.haURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let token = settings.haToken, !token.isEmpty,
      var url = URL(string: base.hasSuffix("/") ? base : base + "/")
    else { throw HomeAssistantError.notConfigured }
    url = URL(string: path, relativeTo: url)!.absoluteURL

    var request = URLRequest(url: url)
    request.httpMethod = method
    request.timeoutInterval = 8
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }

    let result: (Data, URLResponse)
    do {
      result = try await URLSession.shared.data(for: request)
    } catch {
      Log.shared.error("ha: \(method) \(path) failed: \(error.localizedDescription)")
      throw HomeAssistantError.unreachable(error.localizedDescription)
    }
    let (data, response) = result
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    Log.shared.info("ha: \(method) \(path) -> \(status)")
    guard (200..<300).contains(status) else {
      throw HomeAssistantError.http(status, String(data: data.prefix(200), encoding: .utf8) ?? "")
    }
    if data.isEmpty { return [String: Any]() }
    return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
  }
}
