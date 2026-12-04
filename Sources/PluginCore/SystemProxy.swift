import Foundation
import CFNetwork

/// Reads the system proxy configuration so downloads work behind a proxy.
///
/// Lives in `PluginCore` rather than in either downloader: both the app updater and
/// the plugin installer need it, and this module is the one they can share.
public enum SystemProxy {

    /// A `URLSession`-shaped proxy dictionary, or nil when no proxy is configured.
    public static func settings() -> [AnyHashable: Any]? {
        guard let proxy = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [AnyHashable: Any] else {
            return nil
        }
        // HTTP/HTTPS are what this app needs; SOCKS is passed through too because
        // some setups expose only that.
        var result: [AnyHashable: Any] = [:]
        apply(proxy, enable: kCFNetworkProxiesHTTPEnable as String,
              hostKey: kCFNetworkProxiesHTTPProxy as String,
              portKey: kCFNetworkProxiesHTTPPort as String, into: &result)
        apply(proxy, enable: kCFNetworkProxiesHTTPSEnable as String,
              hostKey: kCFNetworkProxiesHTTPSProxy as String,
              portKey: kCFNetworkProxiesHTTPSPort as String, into: &result)
        apply(proxy, enable: kCFNetworkProxiesSOCKSEnable as String,
              hostKey: kCFNetworkProxiesSOCKSProxy as String,
              portKey: kCFNetworkProxiesSOCKSPort as String, into: &result)
        return result.isEmpty ? nil : result
    }

    private static func apply(_ proxy: [AnyHashable: Any],
                              enable: String, hostKey: String, portKey: String,
                              into result: inout [AnyHashable: Any]) {
        guard let enabled = proxy[enable] as? Int, enabled == 1,
              let host = proxy[hostKey] as? String, !host.isEmpty else { return }
        result[enable] = 1
        result[hostKey] = host
        result[portKey] = proxy[portKey] as? Int ?? 0
    }

    /// A session configuration that goes through the system proxy when there is
    /// one, and straight out when there is not.
    public static func sessionConfiguration(timeout: TimeInterval = 15) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        configuration.waitsForConnectivity = false
        if let proxy = settings() {
            configuration.connectionProxyDictionary = proxy
        }
        return configuration
    }
}
