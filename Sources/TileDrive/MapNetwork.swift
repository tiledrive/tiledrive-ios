#if canImport(UIKit)
import Foundation
import MapLibre

/// Routes MapLibre requests for scoped alias URLs to ``ScopedMapProtocol``.
/// MapLibre holds its network delegate weakly, so this object lives for the process.
final class MapNetwork: NSObject, MLNNetworkConfigurationDelegate, @unchecked Sendable {
    static let shared = MapNetwork()

    private let lock = NSLock()
    private var cached: URLSession?

    /// Call before creating a map view.
    static func install() {
        let configuration = MLNNetworkConfiguration.sharedManager
        if configuration.delegate !== shared { configuration.delegate = shared }
    }

    // The explicit selector keeps this optional method wired whatever Swift name the importer picks.
    @objc(sessionForNetworkConfiguration:)
    func session(for configuration: MLNNetworkConfiguration) -> URLSession {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let settings = (configuration.sessionConfiguration.copy() as? URLSessionConfiguration) ?? .ephemeral
        settings.protocolClasses = [ScopedMapProtocol.self] + (settings.protocolClasses ?? [])
        settings.urlCache = nil
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: settings)
        cached = session
        return session
    }
}
#endif
