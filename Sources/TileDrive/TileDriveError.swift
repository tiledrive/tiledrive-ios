import Foundation

public struct TileDriveError: Error, LocalizedError, Sendable {
    public let message: String
    public let status: Int?
    public let detail: String?

    public init(_ message: String, status: Int? = nil, detail: String? = nil) {
        self.message = message
        self.status = status
        self.detail = detail
    }

    public var errorDescription: String? { message }

    public static func from(status: Int, data: Data) -> TileDriveError {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let detail = (object?["detail"] as? String)
            ?? (object?["error"] as? String)
            ?? (object?["message"] as? String)
        return TileDriveError(detail ?? "HTTP \(status)", status: status, detail: detail)
    }
}
