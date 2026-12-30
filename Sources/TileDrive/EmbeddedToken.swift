import Foundation

/// Keeps the API token out of URLs that MapLibre and the application see.
///
/// Some TileDrive servers copy the caller's token into the URLs of styles, TileJSON,
/// and tileset listings as a `key` query parameter. MapLibre can log and cache
/// such URLs. The parameter is removed from documents, and authentication
/// travels with the request instead.
final class EmbeddedToken: @unchecked Sendable {
    private let forms: [Data]
    private let basePath: String
    private let lock = NSLock()
    private var keyed: Set<String> = []

    private static let question = UInt8(ascii: "?")
    private static let ampersand = UInt8(ascii: "&")
    private static let equals = UInt8(ascii: "=")
    private static let entity = Array("&amp;".utf8)
    private static let escaped = Array("\\u0026".utf8)
    private static let terminators = Set("\"'#<>\\ \t\r\n".utf8)
    private static let boundaries = Set("\"'<> \t\r\n".utf8)
    private static let routes = [
        "/tiles/services/", "/raster/s/", "/tiles/ogc/collections/", "/view/tiles/", "/api/public/view/tiles/",
    ]

    init(token: String, origin: URL) {
        var forms = [Data(token.utf8)]
        let encoded = Data(URLText.encode(token).utf8)
        if encoded != forms[0] { forms.append(encoded) }
        self.forms = forms
        basePath = URLText.trimmingTrailingSlashes(origin.path)
    }

    func contains(_ data: Data) -> Bool { forms.contains { data.range(of: $0) != nil } }

    func strip(_ url: String) -> String {
        guard let clean = strip(Data(url.utf8)) else { return url }
        return String(decoding: clean, as: UTF8.self)
    }

    /// Removes query parameters that carry the token. Returns nil when nothing changed.
    func strip(_ data: Data) -> Data? {
        guard contains(data) else { return nil }
        let bytes = [UInt8](data)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var changed = false
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == Self.question || byte == Self.ampersand || byte == UInt8(ascii: "\\") {
                let lead = byte == Self.question ? 1 : separator(bytes, index)
                if lead > 0, let end = pairEnd(bytes, index + lead) {
                    let follow = separator(bytes, end)
                    if follow > 0 || end == bytes.count || Self.terminators.contains(bytes[end]) {
                        var start = index
                        while start > 0, !Self.boundaries.contains(bytes[start - 1]) { start -= 1 }
                        learn(String(decoding: bytes[start..<index], as: UTF8.self))
                        changed = true
                        index = end
                        if byte == Self.question, follow > 0 {
                            out.append(Self.question)
                            index += follow
                        }
                        continue
                    }
                }
            }
            out.append(byte)
            index += 1
        }
        return changed ? Data(out) : nil
    }

    private func matches(_ bytes: [UInt8], _ index: Int, _ word: [UInt8]) -> Bool {
        index + word.count <= bytes.count && bytes[index..<(index + word.count)].elementsEqual(word)
    }

    private func separator(_ bytes: [UInt8], _ index: Int) -> Int {
        guard index < bytes.count else { return 0 }
        if bytes[index] == Self.ampersand {
            return matches(bytes, index, Self.entity) ? Self.entity.count : 1
        }
        return matches(bytes, index, Self.escaped) ? Self.escaped.count : 0
    }

    /// End of a `name=token` pair that starts at `index`.
    private func pairEnd(_ bytes: [UInt8], _ index: Int) -> Int? {
        var cursor = index
        while cursor < bytes.count, Self.isNameByte(bytes[cursor]) { cursor += 1 }
        guard cursor > index, cursor < bytes.count, bytes[cursor] == Self.equals else { return nil }
        cursor += 1
        for form in forms where cursor + form.count <= bytes.count {
            if bytes[cursor..<(cursor + form.count)].elementsEqual(form) { return cursor + form.count }
        }
        return nil
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
    }

    private func learn(_ url: String) {
        let clean = url.replacingOccurrences(of: "\\/", with: "/")
        let rest = URLParts(clean)?.rest ?? clean
        let path = String(rest.prefix { $0 != "?" })
        if let id = tileset(path: path) { remember(id) }
    }

    /// The tileset served by `path` when that route may ignore the `Authorization`
    /// header. TileDrive's web server drops the header on tile and raster routes.
    func tileset(path: String) -> String? {
        guard path.hasPrefix(basePath) || basePath.isEmpty else { return nil }
        let relative = path.dropFirst(basePath.count)
        for route in Self.routes where relative.hasPrefix(route) {
            let tail = relative.dropFirst(route.count)
            let id = tail.prefix { $0.isASCII && $0.isNumber }
            guard !id.isEmpty else { return nil }
            let next = tail.dropFirst(id.count).first
            return next == nil || next == "/" || next == "." ? String(id) : nil
        }
        return nil
    }

    func needsKey(_ tileset: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return keyed.contains(tileset)
    }

    func remember(_ tileset: String) {
        lock.lock(); defer { lock.unlock() }
        keyed.insert(tileset)
    }

    static func hasCredential(_ url: URL) -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return items.contains { $0.name == "key" || $0.name == "delivery" }
    }
}
