import Foundation

/// Credentials of one map instance.
///
/// MapLibre Native shares one network stack between all maps and does not say
/// which map made a request. Each scope therefore gives MapLibre URLs on its own
/// alias host. ``ScopedMapProtocol`` maps the alias back to the trusted origin and
/// adds that scope's token. The alias uses the reserved `.invalid` domain, so a
/// request that bypasses the protocol fails without exposing the token.
final class MapScope: @unchecked Sendable {
    static let domain = ".tiledrive-scope.invalid"

    let id: String
    let aliasHost: String
    let transport: Transport
    private let scheme: String
    private let authority: String
    private let anonymous: Bool

    private let lock = NSLock()
    private var handles: [String: String] = [:]
    private var hidden: [String: String] = [:]
    private var failureHandler: (@Sendable (MapFailure) -> Void)?
    private var styleHandler: (@Sendable (URL, Data) -> Void)?

    /// `allowAnonymous` creates a scope for a client without a token, so that
    /// public maps can renew their delivery tokens and report failures.
    init?(transport: Transport, origin: URL, allowAnonymous: Bool = false) {
        let anonymous = !transport.auth.isEnabled
        guard !anonymous || (allowAnonymous && transport.auth.trusted != nil && transport.renewal != nil),
              let parts = URLParts(origin.absoluteString) else { return nil }
        self.anonymous = anonymous
        id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        aliasHost = id + Self.domain
        scheme = parts.scheme
        authority = parts.authority
        self.transport = transport
        MapScopeRegistry.shared.insert(self)
    }

    deinit { MapScopeRegistry.shared.remove(aliasHost) }

    /// Stops serving requests for this scope.
    func invalidate() { MapScopeRegistry.shared.remove(aliasHost) }

    private func serves(_ url: URL?) -> Bool {
        anonymous ? transport.auth.isTrusted(url) : transport.auth.authorizes(url)
    }

    /// Receives failed requests and style documents, with their real URLs.
    func observe(failure: @escaping @Sendable (MapFailure) -> Void, style: @escaping @Sendable (URL, Data) -> Void) {
        lock.lock(); defer { lock.unlock() }
        failureHandler = failure
        styleHandler = style
    }

    func trusts(_ reply: Transport.Reply) -> Bool { anonymous ? reply.onOrigin : reply.trusted }

    func failed(_ failure: MapFailure) {
        lock.lock()
        let handler = failureHandler
        lock.unlock()
        handler?(failure)
    }

    /// MapLibre sees an opaque handle in place of each signed delivery token.
    private func hide(_ rest: String) -> String {
        DeliveryToken.rewriting(rest) { value in
            guard let token = DeliveryToken(value) else { return nil }
            lock.lock(); defer { lock.unlock() }
            if let handle = handles[token.identity] {
                if let known = hidden[handle].flatMap({ DeliveryToken($0) }), token.expires > known.expires {
                    hidden[handle] = value
                }
                return handle
            }
            let handle = "tiledrive\(handles.count + 1)"
            handles[token.identity] = handle
            hidden[handle] = value
            return handle
        }
    }

    private func reveal(_ rest: String) -> String {
        DeliveryToken.rewriting(rest) { value in
            lock.lock(); defer { lock.unlock() }
            return hidden[value]
        }
    }

    /// Replaces the trusted origin in a URL or URL template with this scope's alias.
    /// The token is removed from the query. URLs on any other origin are returned unchanged.
    func scoped(_ text: String) -> String {
        let prefix = "pmtiles://"
        if text.lowercased().hasPrefix(prefix) {
            return prefix + scoped(String(text.dropFirst(prefix.count)))
        }
        guard let parts = URLParts(text), !parts.hasUserInfo,
              serves(URL(string: "\(parts.scheme)://\(parts.authority)/")) else { return text }
        let rest = transport.auth.embedded?.strip(parts.rest) ?? parts.rest
        return "\(scheme)://\(aliasHost)\(hide(rest))"
    }

    func scoped(_ url: URL) -> URL { URL(string: scoped(url.absoluteString)) ?? url }

    /// The real URL behind an alias URL of this scope.
    func resolved(_ url: URL) -> URL? {
        guard let parts = URLParts(url.absoluteString), parts.authority.lowercased() == aliasHost,
              let real = URL(string: "\(scheme)://\(authority)\(reveal(parts.rest))"),
              serves(real) else { return nil }
        return real
    }

    /// Scopes every resource URL in a style document.
    func scopedStyle(_ style: [String: Any]) -> [String: Any] {
        var style = style
        if let glyphs = style["glyphs"] as? String { style["glyphs"] = scoped(glyphs) }
        if let sprite = style["sprite"] as? String {
            style["sprite"] = scoped(sprite)
        } else if let sprites = style["sprite"] as? [Any] {
            style["sprite"] = sprites.map(scopedEntry)
        }
        if let faces = style["font-faces"] as? [String: Any] {
            style["font-faces"] = faces.mapValues { face -> Any in
                if let url = face as? String { return scoped(url) }
                if let files = face as? [Any] { return files.map(scopedEntry) }
                return face
            }
        }
        if let sources = style["sources"] as? [String: Any] {
            style["sources"] = sources.mapValues { value -> Any in
                guard var source = value as? [String: Any] else { return value }
                for key in ["url", "data"] {
                    if let url = source[key] as? String { source[key] = scoped(url) }
                }
                if let tiles = source["tiles"] as? [Any] { source["tiles"] = scopedList(tiles) }
                return source
            }
        }
        return style
    }

    /// Scopes tile URLs in a TileJSON or style document fetched through this scope.
    func scopedDocument(_ data: Data, from url: URL? = nil) -> Data {
        guard data.first(where: { $0 > 0x20 }) == UInt8(ascii: "{"),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return data }
        if let tiles = object["tiles"] as? [String] {
            object["tiles"] = scopedList(tiles)
        } else if object["sources"] is [String: Any], object["layers"] is [Any] {
            if let url {
                lock.lock()
                let handler = styleHandler
                lock.unlock()
                handler?(url, data)
            }
            object = scopedStyle(object)
        } else {
            return data
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? data
    }

    private func scopedList(_ list: [Any]) -> [Any] {
        list.map { item -> Any in
            guard let url = item as? String else { return item }
            return scoped(url)
        }
    }

    private func scopedEntry(_ entry: Any) -> Any {
        guard var object = entry as? [String: Any], let url = object["url"] as? String else { return entry }
        object["url"] = scoped(url)
        return object
    }
}

/// Splits a URL without parsing it, so that `{z}` templates survive.
struct URLParts {
    let scheme: String
    let authority: String
    let rest: String

    var hasUserInfo: Bool { authority.contains("@") }

    init?(_ text: String) {
        guard let separator = text.range(of: "://") else { return nil }
        let scheme = text[..<separator.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        let remainder = text[separator.upperBound...]
        let end = remainder.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? remainder.endIndex
        let authority = String(remainder[..<end])
        guard !authority.isEmpty, !authority.contains("\\") else { return nil }
        self.scheme = scheme
        self.authority = authority
        self.rest = String(remainder[end...])
    }
}

final class MapScopeRegistry: @unchecked Sendable {
    static let shared = MapScopeRegistry()

    private final class Entry {
        weak var scope: MapScope?
        init(_ scope: MapScope) { self.scope = scope }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func insert(_ scope: MapScope) {
        lock.lock(); defer { lock.unlock() }
        entries[scope.aliasHost] = Entry(scope)
    }

    func remove(_ host: String) {
        lock.lock(); defer { lock.unlock() }
        entries[host] = nil
    }

    func scope(for url: URL?) -> MapScope? {
        guard let host = url?.host?.lowercased() else { return nil }
        lock.lock(); defer { lock.unlock() }
        return entries[host]?.scope
    }

    static func isAlias(_ url: URL?) -> Bool {
        url?.host?.lowercased().hasSuffix(MapScope.domain) == true
    }
}

/// Serves alias URLs through the transport of the map instance that owns them.
final class ScopedMapProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var work: Task<Void, Never>?
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { MapScopeRegistry.isAlias(request.url) }
    override class func canInit(with task: URLSessionTask) -> Bool {
        MapScopeRegistry.isAlias(task.currentRequest?.url ?? task.originalRequest?.url)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let original = request
        guard let alias = original.url, let scope = MapScopeRegistry.shared.scope(for: alias),
              let real = scope.resolved(alias) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        var outgoing = URLRequest(url: real)
        outgoing.httpMethod = original.httpMethod ?? "GET"
        for name in ["User-Agent", "Accept", "Range", "If-None-Match", "If-Modified-Since"] {
            if let value = original.value(forHTTPHeaderField: name) { outgoing.setValue(value, forHTTPHeaderField: name) }
        }
        let forwarded = outgoing
        let task = Task { [weak self] in
            do {
                let result = try await scope.transport.reply(to: forwarded)
                let response = result.response
                var body = result.data
                if response.statusCode >= 400, !Task.isCancelled {
                    let isPrivate = scope.transport.auth.tilesetToken(for: real) != nil
                    scope.failed(MapFailure(request: real, status: response.statusCode, reason: nil, isPrivate: isPrivate))
                }
                // After a cross-origin redirect the document is not treated as trusted.
                if response.statusCode == 200, scope.trusts(result) {
                    body = scope.scopedDocument(body, from: real)
                }
                guard let reply = Self.reply(for: alias, from: response, length: body.count) else {
                    throw URLError(.badServerResponse)
                }
                self?.finish { client, loader in
                    client.urlProtocol(loader, didReceive: reply, cacheStoragePolicy: .notAllowed)
                    client.urlProtocol(loader, didLoad: body)
                    client.urlProtocolDidFinishLoading(loader)
                }
            } catch {
                if !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    let reason = (error as? URLError).map { "network error \($0.code.rawValue)" }
                    scope.failed(MapFailure(request: real, status: nil, reason: reason))
                }
                self?.finish { client, loader in client.urlProtocol(loader, didFailWithError: error) }
            }
        }
        lock.lock()
        if stopped { task.cancel() } else { work = task }
        lock.unlock()
    }

    override func stopLoading() {
        lock.lock()
        stopped = true
        let task = work
        work = nil
        lock.unlock()
        task?.cancel()
    }

    private func finish(_ deliver: (URLProtocolClient, URLProtocol) -> Void) {
        lock.lock()
        let cancelled = stopped
        work = nil
        lock.unlock()
        guard !cancelled, let client else { return }
        deliver(client, self)
    }

    static func reply(for alias: URL, from response: HTTPURLResponse, length: Int) -> HTTPURLResponse? {
        // The body is already decoded. Keep only the headers MapLibre reads.
        var headers = ["Content-Length": String(length)]
        for name in ["Content-Type", "Content-Range", "Cache-Control", "Expires", "Last-Modified", "ETag", "Retry-After"] {
            if let value = response.value(forHTTPHeaderField: name) { headers[name] = value }
        }
        return HTTPURLResponse(url: alias, statusCode: response.statusCode, httpVersion: "HTTP/1.1", headerFields: headers)
    }
}
