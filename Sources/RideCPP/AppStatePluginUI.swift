import AppKit
import EditorCore
import EditorWindow
import PluginCore
import PluginUI

extension AppState {
    /// Attaches plugin UI to a document once its editor has a real view hierarchy.
    ///
    /// Deferred by one run loop turn rather than called here: the editor's scroll view is
    /// put inside the container that owns the plugin panel strip when SwiftUI lays the
    /// editor out, which has not happened at the point a document opens. Attaching
    /// immediately found no container, so a plugin that wanted a panel got nothing and
    /// declined to attach — the panel never appeared.
    func attachPluginUILater(to document: DocumentModel) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.selectedDocument === document else { return }
            self.pluginCenter.attachPluginUIs(host: self.pluginUIHost,
                                              window: document.engine.textView.window,
                                              engine: document.engine)
        }
    }
}
