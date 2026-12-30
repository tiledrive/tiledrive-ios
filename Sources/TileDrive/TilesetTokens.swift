import Foundation

/// Access tokens of private tilesets, one per tileset.
///
/// A token belongs only to the delivery routes of its own tileset.
/// ``OriginScopedAuth`` decides whether the request is on the trusted origin.
final class TilesetTokens: @unchecked Sendable, CustomStringConvertible, CustomReflectable {
    static let headerName = "X-Spatial-Token"

    private static let routes = ["/tiles/services/", "/raster/s/", "/tiles/ogc/collections/"]

    private let basePath: String
    private let lock = NSLock()
    private var tokens: [String: String] = [:]

    init(origin: URL) {
        basePath = URLText.trimmingTrailingSlashes(Self.encodedPath(origin))
    }

    private static func encodedPath(_ url: URL) -> String {
        guard let rest = URLParts(url.absoluteString)?.rest else { return "" }
        return String(rest.prefix { $0 != "?" && $0 != "#" })
    }

    private static func isID(_ id: String) -> Bool {
        (1...18).contains(id.utf8.count) && id.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    func set(_ token: String, for id: String) throws {
        guard Self.isID(id) else {
            throw TileDriveError("A private tileset ID must be a number", kind: .invalidRequest)
        }
        // The message must not repeat the token.
        guard !token.isEmpty, token.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else {
            throw TileDriveError("Tileset token is empty or contains invalid characters", kind: .invalidRequest)
        }
        Redaction.register(token)
        lock.lock(); defer { lock.unlock() }
        tokens[id] = token
    }

    func remove(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        tokens[id] = nil
    }

    func has(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return tokens[id] != nil
    }

    var isEmpty: Bool {
        lock.lock(); defer { lock.unlock() }
        return tokens.isEmpty
    }

    /// The token for `url`, or nil when the request must not carry one.
    func token(for url: URL) -> String? {
        lock.lock()
        let known = tokens
        lock.unlock()
        guard !known.isEmpty, let id = tileset(path: Self.encodedPath(url)), let token = known[id] else { return nil }
        // Signed delivery URLs, such as those of public maps, authorize themselves.
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if components.queryItems?.contains(where: { $0.name == "delivery" }) == true { return nil }
        return token
    }

    /// The tileset whose delivery route `path` is.
    func tileset(path: String) -> String? {
        guard basePath.isEmpty || path.hasPrefix(basePath) else { return nil }
        let relative = path.dropFirst(basePath.count)
        // Encoded separators and dot segments could lead outside the route on the server.
        let lower = relative.lowercased()
        if ["%2f", "%5c", "%2e", "\\"].contains(where: { lower.contains($0) }) { return nil }
        if relative.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) { return nil }
        for route in Self.routes where relative.hasPrefix(route) {
            let tail = relative.dropFirst(route.count)
            let id = String(tail.prefix { $0.isASCII && $0.isNumber })
            guard Self.isID(id) else { return nil }
            let next = tail.dropFirst(id.count).first
            return next == nil || next == "/" || next == "." ? id : nil
        }
        return nil
    }

    var description: String {
        lock.lock(); defer { lock.unlock() }
        return "TilesetTokens(\(tokens.count))"
    }

    var customMirror: Mirror { Mirror(self, children: [:]) }
}
