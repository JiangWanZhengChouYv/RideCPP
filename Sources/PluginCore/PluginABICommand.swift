import Foundation

/// The command interface: giving a plugin a document, and applying what it returns.
///
/// Versioned separately from the descriptor and the UI interface. A plugin that only
/// draws a theme never touches any of this.
public extension PluginABI {

    /// What the editor gives a command to work on.
    ///
    /// Only what a command legitimately needs: the text, where the caret is, and which
    /// file. A plugin can reach far more than this by importing AppKit — the payload is
    /// a convenience, not a boundary.
    struct Invocation: Equatable, Sendable {
        public let commandID: String
        public let text: String
        /// UTF-16 offset of the caret.
        public let caret: Int
        /// UTF-16 length of the selection, when there is one.
        public let selectionLength: Int
        /// Base file name, for a command that wants to branch on it.
        public let fileName: String

        public init(commandID: String, text: String, caret: Int,
                    selectionLength: Int, fileName: String) {
            self.commandID = commandID
            self.text = text
            self.caret = caret
            self.selectionLength = selectionLength
            self.fileName = fileName
        }
    }

    /// What a command wants the editor to do to the document.
    ///
    /// A closed set rather than a callback the plugin invokes later: a command that
    /// kept running after returning could touch the document while the user types.
    /// A plugin that wants to act asynchronously can attach a UI object instead, where
    /// the lifecycle is explicit.
    enum Outcome: Equatable, Sendable {
        /// Replace the whole document.
        case replaceDocument(String)
        /// Do nothing.
        case noChange
        /// Report a message without touching the text.
        case message(String)
    }

    enum RunFailure: Error, Equatable {
        case symbolMissing
        case returnedNothing
        case notJSON
        case unknownAction(String)
        case missingText

        public var message: String {
            switch self {
            case .symbolMissing:
                return PluginRuntimeStrings.text("pluginRuntime.error.symbolMissing",
                                                 PluginABI.commandSymbol)
            case .returnedNothing:
                return PluginRuntimeStrings.text("pluginRuntime.error.returnedNothing")
            case .notJSON:
                return PluginRuntimeStrings.text("pluginRuntime.error.notJSON")
            case .unknownAction(let action):
                return PluginRuntimeStrings.text("pluginRuntime.error.unknownAction", action)
            case .missingText:
                return PluginRuntimeStrings.text("pluginRuntime.error.missingText")
            }
        }
    }

    /// Encodes an invocation for the plugin to read.
    static func encode(_ invocation: Invocation) -> String {
        let object: [String: Any] = [
            "command": invocation.commandID,
            "text": invocation.text,
            "caret": invocation.caret,
            "selectionLength": invocation.selectionLength,
            "fileName": invocation.fileName
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// Reads what a command wants to do.
    static func parseOutcome(_ reply: String) -> Result<Outcome, RunFailure> {
        guard let raw = reply.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return .failure(.notJSON)
        }
        let action = (root["action"] as? String) ?? ""
        switch action {
        case "replace":
            guard let text = root["text"] as? String else {
                return .failure(.missingText)
            }
            return .success(.replaceDocument(text))
        case "message":
            return .success(.message(root["text"] as? String ?? ""))
        case "none":
            return .success(.noChange)
        default:
            // An unrecognised action is refused rather than treated as "none": a
            // plugin written for a newer host would otherwise appear to work and
            // silently do nothing.
            return .failure(.unknownAction(action))
        }
    }
}
