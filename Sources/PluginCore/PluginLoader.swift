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
        /// The command entry point, resolved once at load time.
        ///
        /// Resolved eagerly so a plugin that declares commands but exports no way to
        /// run them is caught at load, not the first time the user picks one.
        private let runCommand: CommandFunction?

        init(id: String, descriptor: PluginABI.Descriptor, handle: UnsafeMutableRawPointer,
             runCommand: CommandFunction?) {
            self.id = id
            self.descriptor = descriptor
            self.handle = handle
            self.runCommand = runCommand
        }

        /// Runs one of this plugin's commands.
        ///
        /// The invocation is handed over as a C string the plugin copies before
        /// returning; ownership of the reply stays with the plugin, and this side
        /// copies it out immediately.
        public func run(commandID: String, invocation: PluginABI.Invocation)
            -> Result<PluginABI.Outcome, PluginABI.RunFailure> {
            guard let runCommand else { return .failure(.symbolMissing) }
            let payload = PluginABI.encode(invocation)
            let reply = payload.withCString { pointer -> String? in
                guard let result = runCommand(pointer) else { return nil }
                return String(cString: result)
            }
            guard let reply else { return .failure(.returnedNothing) }
            return PluginABI.parseOutcome(reply)
        }

        // Deliberately no `dlclose`.
        //
        // Unloading a dylib that was built with Swift is not safe in-process: the
        // plugin's Swift metadata can still be referenced by the runtime after the
        // image is unmapped, and reclaiming it aborts the app (observed as an
        // uncaught C++ exception during teardown, several checks after the plugin
        // was checked). A failed plugin therefore leaks one mapped image for the
        // life of the process, which costs a few hundred kilobytes and cannot
        // corrupt anything.
        deinit {}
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

    /// Calls a command with a JSON argument and returns a JSON reply.
    typealias CommandFunction = @convention(c) (UnsafePointer<CChar>?) -> UnsafePointer<CChar>?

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
            return .failure(.symbolMissing)
        }
        let function = unsafeBitCast(symbol, to: EntryFunction.self)
        guard let reply = function() else {
            return .failure(.returnedNothing)
        }
        switch PluginABI.parse(String(cString: reply)) {
        case .success(let descriptor):
            // Resolved now: a plugin that offers commands without a way to run them
            // is broken, and finding that out at load is much better than when the
            // user picks the command from the menu.
            let commandFunction: CommandFunction? = descriptor.commands.isEmpty
                ? nil
                : dlsym(handle, PluginABI.commandSymbol).map { unsafeBitCast($0, to: CommandFunction.self) }
            if !descriptor.commands.isEmpty, commandFunction == nil {
                return .failure(.rejected(PluginABI.RunFailure.symbolMissing.message))
            }
            return .success(LoadedPlugin(id: id, descriptor: descriptor, handle: handle,
                                          runCommand: commandFunction))
        case .failure(let failure):
            return .failure(.rejected(failure.message))
        }
    }
}
