import Foundation

/// URL construction that percent-encodes strictly and never traps.
enum URLText {
    /// Returned by non-throwing URL builders when their input is invalid.
    static let invalid = URL(string: "https://invalid.tiledrive.invalid/")!

    private static let hex = Array("0123456789ABCDEF".utf8)

    static func parse(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }
        return URL(string: trimmed)
    }

    static func trimmingTrailingSlashes(_ text: String) -> String {
        var result = text
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }

    static func validateBase(_ url: URL, name: String) throws {
        guard Origin(url) != nil else {
            throw TileDriveError("\(name) must be an absolute http or https URL", kind: .invalidConfiguration)
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            throw TileDriveError("\(name) is not valid", kind: .invalidConfiguration)
        }
        if components.user != nil || components.password != nil {
            throw TileDriveError("\(name) must not contain credentials", kind: .invalidConfiguration)
        }
        if components.query != nil || components.fragment != nil {
            throw TileDriveError("\(name) must not contain a query or fragment", kind: .invalidConfiguration)
        }
    }

    static func redacted(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.user != nil || components.password != nil else { return url.absoluteString }
        components.user = "redacted"
        components.password = nil
        return components.string ?? "<redacted>"
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    static func encode(_ text: String, keeping extra: String = "", preserveEscapes: Bool = false) -> String {
        let allowed = Set(extra.utf8)
        let bytes = Array(text.utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        for (index, byte) in bytes.enumerated() {
            if isUnreserved(byte) || allowed.contains(byte) {
                out.append(byte)
            } else if preserveEscapes, byte == 0x25, index + 2 < bytes.count,
                      isHex(bytes[index + 1]), isHex(bytes[index + 2]) {
                out.append(byte)
            } else {
                out.append(0x25)
                out.append(hex[Int(byte >> 4)])
                out.append(hex[Int(byte & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Encodes one path segment. Colons stay literal for CRS codes and IPv6 addresses.
    static func segment(_ value: String) throws -> String {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value != ".", value != ".." else {
            throw TileDriveError("Invalid path parameter", kind: .invalidRequest)
        }
        return encode(value, keeping: ":")
    }

    /// Encodes query parameters in a stable order. `+` becomes `%2B`.
    static func query(_ query: [String: String?]) -> String {
        query.keys.sorted().compactMap { key -> String? in
            guard let value = query[key] ?? nil else { return nil }
            return encode(key) + "=" + encode(value)
        }.joined(separator: "&")
    }

    /// Appends a caller-supplied path to a validated base URL.
    /// The result always stays on the origin of `base`.
    static func join(_ base: URL, _ path: String, query parameters: [String: String?] = [:]) throws -> URL {
        guard let origin = Origin(base) else {
            throw TileDriveError("Invalid base URL", kind: .invalidConfiguration)
        }
        let withoutFragment = path.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let parts = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var suffix = String(parts[0])
        if !suffix.hasPrefix("/") { suffix = "/" + suffix }
        let pathSafe = "/:@!$&'()*+,;="
        suffix = encode(suffix, keeping: pathSafe, preserveEscapes: true)
        for part in suffix.split(separator: "/") {
            let decoded = String(part).removingPercentEncoding ?? String(part)
            if decoded == "." || decoded == ".." {
                throw TileDriveError("Path must not contain relative segments", kind: .invalidRequest)
            }
        }
        var queryParts: [String] = []
        if parts.count > 1, !parts[1].isEmpty {
            queryParts.append(encode(String(parts[1]), keeping: pathSafe + "?", preserveEscapes: true))
        }
        let added = query(parameters)
        if !added.isEmpty { queryParts.append(added) }
        var text = trimmingTrailingSlashes(base.absoluteString) + suffix
        if !queryParts.isEmpty { text += "?" + queryParts.joined(separator: "&") }
        guard let url = URL(string: text), Origin(url) == origin else {
            throw TileDriveError("Invalid request URL", kind: .invalidRequest)
        }
        return url
    }
}

/// Scheme, host, and effective port of an http or https URL.
struct Origin: Hashable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    init?(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = url.port ?? (scheme == "https" ? 443 : 80)
    }
}
