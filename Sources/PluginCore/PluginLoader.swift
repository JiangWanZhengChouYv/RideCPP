import Foundation

/// Loads a compiled plugin and asks it to describe itself.
///
/// Everything here is written on the assumption that the plugin is hostile or
/// broken, because it is code from the internet that runs inside this process:
///
/// - the dylib is only loaded after its archive checksum was verified;
/// - the exported symbol is looked up, not assumed;
/// - the reply is parsed as JSON, so nonsense becomes an error instead of a
///   misinterpreted pointer;
/// - nothing is cached on failure, so a fixed plugin is picked up next launch.
public final class PluginLoader {

    /// A loaded plugin, kept alive so the library is not unloaded while in use.
    public final class LoadedPlugin {
        public let id: String
        public let descriptor: PluginABI.Descriptor
        /// Handle from `dlopen`; the library stays resident until this is closed.
        let handle: UnsafeMutableRawPointer

        init(id: String, descriptor: PluginABI.Descriptor, handle: UnsafeMutableRawPointer) {
            self.id = id
            self.descriptor = descriptor
            self.handle = handle
        }

        deinit {
            dlclose(handle)
        }
    }

    public enum LoadFailure: Error, Equatable {
        case libraryMissing(String)
        case openFailed(String)
        case symbolMissing
        case returnedNothing
        case rejected(String)

        public var message: String {
            switch self {
            case .libraryMissing(let name):
                return PluginRuntimeStrings.text("pluginRuntime.error.libraryMissing", name)
            case .openFailed(let detail):
                return PluginRuntimeStrings.text("pluginRuntime.error.openFailed", detail)
            case .symbolMissing:
                return PluginRuntimeStrings.text("pluginRuntime.error.symbolMissing",
                                                 PluginABI.entrySymbol)
            case .returnedNothing:
                return PluginRuntimeStrings.text("pluginRuntime.error.returnedNothing")
            case .rejected(let detail):
                return detail
            }
        }
    }

    /// Calls one exported function that takes no arguments and returns a C string.
    typealias EntryFunction = @convention(c) () -> UnsafePointer<CChar>?

    public init() {}

    /// Loads the plugin in `directory` and reads its descriptor.
    ///
    /// `entry` is the module name from the index; the file is `<entry>.dylib`.
    public func load(id: String, directory: URL, entry: String) -> Result<LoadedPlugin, LoadFailure> {
        let library = directory.appendingPathComponent("\(entry).dylib")
        guard FileManager.default.fileExists(atPath: library.path) else {
            return .failure(.libraryMissing("\(entry).dylib"))
        }
        // RTLD_LOCAL: the plugin's own symbols do not leak into the global space and
        // collide with another plugin's.
        guard let handle = dlopen(library.path, RTLD_NOW | RTLD_LOCAL) else {
            let detail = dlerror().map { String(cString: $0) } ?? "dlopen failed"
            return .failure(.openFailed(detail))
        }
        guard let symbol = dlsym(handle, PluginABI.entrySymbol) else {
            dlclose(handle)
            return .failure(.symbolMissing)
        }
        let function = unsafeBitCast(symbol, to: EntryFunction.self)
        guard let reply = function() else {
            dlclose(handle)
            return .failure(.returnedNothing)
        }
        switch PluginABI.parse(String(cString: reply)) {
        case .success(let descriptor):
            return .success(LoadedPlugin(id: id, descriptor: descriptor, handle: handle))
        case .failure(let failure):
            dlclose(handle)
            return .failure(.rejected(failure.message))
        }
    }
}
