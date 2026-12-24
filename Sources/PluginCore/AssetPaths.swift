import Foundation

/// An in-app update can replace the test bundle's Info.plist with the release one.
public enum AssetPaths {
    public static let isTest = Bundle.main.bundleIdentifier == "com.ridecpp.RideCPPTest"
        || Bundle.main.bundleURL.lastPathComponent.lowercased() == "ridecpp-test.app"
        || Bundle.main.bundleURL.path.contains("/Build/Products/Debug/")
        || ProcessInfo.processInfo.environment["RIDECPP_SELFTEST"] != nil
    public static let name = isTest ? "RideCpp-Test" : "RideCPP"

    public static func root(_ kind: FileManager.SearchPathDirectory, name: String = name) -> URL {
        if let report = ProcessInfo.processInfo.environment["RIDECPP_SELFTEST"] {
            return URL(fileURLWithPath: report).deletingLastPathComponent()
                .appendingPathComponent("SelfTest-\(kind.rawValue)/\(name)")
        }
        return FileManager.default.urls(for: kind, in: .userDomainMask)[0].appendingPathComponent(name, isDirectory: true)
    }
}
