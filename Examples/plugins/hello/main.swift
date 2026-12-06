import Foundation

/// Copies a Swift string out as a C string the host will copy immediately.
///
/// Deliberately never freed: the plugin cannot know when the host is finished with
/// it, and leaking a few bytes per call is cheaper than a dangling read.
private func copyOut(_ text: String) -> UnsafePointer<CChar>? {
    let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: text.utf8.count + 1)
    _ = text.withCString { strcpy(buffer, $0) }
    return UnsafePointer(buffer)
}

/// Describes what the plugin offers.
///
/// `@_cdecl` gives the symbol a stable C name, so the host does not need this
/// plugin to have been built against the identical Swift runtime.
@_cdecl("ridecpp_plugin_entry")
public func ridecppPluginEntry() -> UnsafePointer<CChar>? {
    copyOut("""
    {
      "abi": 1,
      "commands": [
        { "id": "upper", "title": "Uppercase Document" },
        { "id": "count", "title": "Count Characters" }
      ]
    }
    """)
}

/// Runs one command and says what the editor should do with the result.
@_cdecl("ridecpp_plugin_command")
public func ridecppPluginCommand(_ input: UnsafePointer<CChar>?) -> UnsafePointer<CChar>? {
    guard let input,
          let data = String(cString: input).data(using: .utf8),
          let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let command = request["command"] as? String,
          let text = request["text"] as? String else {
        return copyOut(#"{"action":"none"}"#)
    }

    switch command {
    case "upper":
        return reply(action: "replace", text: text.uppercased())
    case "count":
        // Reports a result without touching the document.
        return reply(action: "message",
                     text: "\(text.count) characters, \(text.split(separator: "\n").count) lines")
    default:
        return copyOut(#"{"action":"none"}"#)
    }
}

private func reply(action: String, text: String) -> UnsafePointer<CChar>? {
    let object: [String: Any] = ["action": action, "text": text]
    guard let data = try? JSONSerialization.data(withJSONObject: object),
          let json = String(data: data, encoding: .utf8) else {
        return copyOut(#"{"action":"none"}"#)
    }
    return copyOut(json)
}
