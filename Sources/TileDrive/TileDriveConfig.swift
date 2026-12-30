import Foundation

/// Connection settings for TileDrive Cloud or a self-hosted installation.
///
/// `url` is the TileDrive origin, for example `https://app.tiledrive.com`.
/// `basemapUrl` defaults to `{url}/basemap-svc`.
///
/// `apiKey` is sent only to the origin (scheme, host, and port) of `url`. It is
/// not sent to other hosts, including a `basemapUrl` on a different origin, and
/// it is not forwarded through cross-origin redirects. Leave `apiKey` unset to
/// load public published maps anonymously.
public struct TileDriveConfig: Sendable {
    public var url: URL
    public var apiKey: String?
    public var basemapUrl: URL?
    public var timeout: TimeInterval

    public init(url: URL, apiKey: String? = nil, basemapUrl: URL? = nil, timeout: TimeInterval = 60) {
        self.url = url
        self.apiKey = apiKey
        self.basemapUrl = basemapUrl
        self.timeout = timeout
    }

    /// Creates a configuration from strings and validates it.
    public init(urlString: String, apiKey: String? = nil, basemapUrlString: String? = nil, timeout: TimeInterval = 60) throws {
        guard let url = URLText.parse(urlString) else {
            throw TileDriveError("Invalid TileDrive URL", kind: .invalidConfiguration)
        }
        var basemap: URL?
        if let basemapUrlString {
            guard let parsed = URLText.parse(basemapUrlString) else {
                throw TileDriveError("Invalid Basemap Server URL", kind: .invalidConfiguration)
            }
            basemap = parsed
        }
        self.init(url: url, apiKey: apiKey, basemapUrl: basemap, timeout: timeout)
        try validate()
    }

    public var origin: URL { url }

    public var basemapOrigin: URL {
        if let basemapUrl { return basemapUrl }
        return URL(string: URLText.trimmingTrailingSlashes(url.absoluteString) + "/basemap-svc") ?? URLText.invalid
    }

    /// Throws when a URL, the token, or the timeout cannot be used.
    public func validate() throws {
        try URLText.validateBase(url, name: "TileDrive URL")
        if let basemapUrl { try URLText.validateBase(basemapUrl, name: "Basemap Server URL") }
        guard timeout.isFinite, timeout > 0 else {
            throw TileDriveError("Timeout must be greater than zero", kind: .invalidConfiguration)
        }
        if let token, !token.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) {
            throw TileDriveError("API token contains invalid characters", kind: .invalidConfiguration)
        }
    }

    var token: String? {
        guard let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return apiKey
    }
}

extension TileDriveConfig: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private var redactedKey: String {
        guard apiKey != nil else { return "nil" }
        return token == nil ? "\"\"" : "<redacted>"
    }

    /// Keeps the API token out of logs.
    public var description: String {
        "TileDriveConfig(url: \(URLText.redacted(url)), apiKey: \(redactedKey), "
            + "basemapUrl: \(basemapUrl.map(URLText.redacted) ?? "nil"), timeout: \(timeout))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "url": URLText.redacted(url),
            "apiKey": redactedKey,
            "basemapUrl": basemapUrl.map(URLText.redacted) ?? "nil",
            "timeout": timeout,
        ], displayStyle: .struct)
    }
}
