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
        guard let secret, !secret.isEmpty else { return self }
        return TileDriveError(
            message.replacingOccurrences(of: secret, with: "<redacted>"),
            status: status,
            detail: detail?.replacingOccurrences(of: secret, with: "<redacted>"),
            kind: kind
        )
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
