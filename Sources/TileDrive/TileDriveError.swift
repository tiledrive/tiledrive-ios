import Foundation

public struct TileDriveError: Error, LocalizedError, Sendable {
    /// Broad category of a ``TileDriveError``.
    public enum Kind: String, Sendable {
        case authentication
        case permission
        case notFound
        case rateLimited
        case serviceUnavailable
        case http
        case invalidConfiguration
        case invalidRequest
        case invalidResponse
        case invalidState
        case unknown
    }

    public let message: String
    public let status: Int?
    public let detail: String?
    public let kind: Kind

    public init(_ message: String, status: Int? = nil, detail: String? = nil) {
        self.init(message, status: status, detail: detail, kind: status.map(Kind.init(status:)) ?? .unknown)
    }

    public init(_ message: String, status: Int? = nil, detail: String? = nil, kind: Kind) {
        self.message = message
        self.status = status
        self.detail = detail
        self.kind = kind
    }

    public var errorDescription: String? { message }

    public static func from(status: Int, data: Data) -> TileDriveError {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        var detail: String?
        for key in ["detail", "error", "message"] {
            if let text = describe(object?[key]) {
                detail = text
                break
            }
        }
        return TileDriveError(detail ?? "HTTP \(status)", status: status, detail: detail)
    }

    func redacting(_ secret: String?) -> TileDriveError {
        func clean(_ text: String) -> String {
            guard let secret, !secret.isEmpty else { return Redaction.redact(text) }
            return Redaction.redact(text.replacingOccurrences(of: secret, with: "<redacted>"))
        }
        return TileDriveError(clean(message), status: status, detail: detail.map(clean), kind: kind)
    }

    /// Removes credentials from any error before it reaches the application or a log.
    static func sanitized(_ error: Error) -> Error {
        if let known = error as? TileDriveError { return known.redacting(nil) }
        let original = error as NSError
        let description = original.localizedDescription
        let clean = Redaction.redact(description)
        let carriesURL = original.userInfo.keys.contains { $0.contains("URL") }
        guard carriesURL || clean != description else { return error }
        var info: [String: Any] = [NSLocalizedDescriptionKey: clean]
        if let failing = (original.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString,
           let safe = URL(string: DeliveryToken.unsigned(failing)) {
            info[NSURLErrorFailingURLErrorKey] = safe
        }
        return NSError(domain: original.domain, code: original.code, userInfo: info)
    }

    /// Reads a string, a FastAPI validation list, or a nested error object.
    private static func describe(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        case let list as [Any]:
            let parts = list.compactMap { describe($0) }
            return parts.isEmpty ? nil : parts.joined(separator: "; ")
        case let object as [String: Any]:
            for key in ["msg", "message", "detail", "error"] {
                if let text = describe(object[key]) { return text }
            }
            return nil
        default:
            return nil
        }
    }
}

/// A tile, or the TileJSON of a tile source, that failed to load.
public struct TileLoadError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    /// HTTP status, or `nil` for a network failure.
    public let status: Int?
    /// The failed URL with API tokens and signed delivery tokens removed.
    public let url: String
    /// Tile coordinates. They are `nil` when a source description failed.
    public let z: Int?
    public let x: Int?
    public let y: Int?

    public var errorDescription: String? { message }
}

/// A map request that failed.
struct MapFailure: Sendable {
    let request: URL
    let status: Int?
    let reason: String?
    /// The request carried a private tileset token.
    var isPrivate = false

    var url: String { Redaction.redact(request.absoluteString) }

    var tile: (z: Int, x: Int, y: Int)? { Self.coordinates(request.path) }

    func message(_ what: String) -> String {
        let cause = status.map { "HTTP \($0)" } ?? reason ?? "network error"
        return "\(what) failed to load (\(cause)): \(url)"
    }

    var styleError: TileDriveError { TileDriveError(message("Map style"), status: status) }

    /// The tile error to report, or nil for failures MapLibre treats as expected.
    var tileError: TileLoadError? {
        let path = request.path
        let tile = Self.coordinates(path)
        // TileDrive answers 404 when a private tileset's access token is wrong.
        if status == 404, tile != nil || !isPrivate { return nil }
        if tile == nil, ["/fonts/", "/glyphs/", "/sprites/"].contains(where: { path.contains($0) }) { return nil }
        return TileLoadError(message: message(tile == nil ? "Tile source" : "Tile"), status: status, url: url,
                             z: tile?.z, x: tile?.x, y: tile?.y)
    }

    private static let pattern = try? NSRegularExpression(
        pattern: #"/([0-9]{1,2})/([0-9]{1,8})/([0-9]{1,8})(?:@[0-9]+x)?(?:\.[A-Za-z0-9]+)?$"#)

    static func coordinates(_ path: String) -> (z: Int, x: Int, y: Int)? {
        let text = path as NSString
        guard let match = pattern?.firstMatch(in: path, range: NSRange(location: 0, length: text.length)),
              let z = Int(text.substring(with: match.range(at: 1))),
              let x = Int(text.substring(with: match.range(at: 2))),
              let y = Int(text.substring(with: match.range(at: 3))) else { return nil }
        return (z, x, y)
    }
}

extension TileDriveError.Kind {
    init(status: Int) {
        switch status {
        case 401: self = .authentication
        case 403: self = .permission
        case 404: self = .notFound
        case 429: self = .rateLimited
        case 503: self = .serviceUnavailable
        default: self = .http
        }
    }
}
