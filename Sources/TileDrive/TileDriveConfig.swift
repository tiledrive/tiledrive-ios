import Foundation

/// Connection settings for TileDrive Cloud or a self-hosted installation.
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

    public var origin: URL { url }
    public var basemapOrigin: URL {
        if let basemapUrl { return basemapUrl }
        let prefix = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: prefix + "/basemap-svc")!
    }
}
