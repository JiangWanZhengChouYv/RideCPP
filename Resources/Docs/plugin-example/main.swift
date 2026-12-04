import Foundation

/// The one symbol the host looks up.
///
/// `@_cdecl` gives it a stable C name, so the host does not need the plugin to be
/// built against the identical Swift runtime — a Swift type layout would not
/// survive that, a C function signature does.
///
/// The reply is JSON describing what the plugin offers. It is returned as a C
/// string the host copies immediately; ownership stays here and the buffer is
/// deliberately never freed, because the plugin has no way to know when the host is
/// finished with it and leaking a few bytes once is cheaper than a dangling read.
@_cdecl("ridecpp_plugin_entry")
public func ridecppPluginEntry() -> UnsafePointer<CChar>? {
    let reply = """
    {
      "abi": 1,
      "commands": [
        { "id": "hello", "title": "Say Hello" }
      ]
    }
    """
    let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: reply.utf8.count + 1)
    _ = reply.withCString { strcpy(buffer, $0) }
    return UnsafePointer(buffer)
}
