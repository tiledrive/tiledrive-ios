import Foundation

/// Attaches the API token only to requests for the configured TileDrive origin.
struct OriginScopedAuth: Sendable, CustomStringConvertible, CustomReflectable {
    static let headerName = "Authorization"

    let trusted: Origin?
    private let token: String?
    let embedded: EmbeddedToken?
    /// Access tokens of private tilesets. They follow the same origin rules as the API token.
    let tilesetTokens: TilesetTokens

    init(origin: URL, apiKey: String?) {
        let trusted = Origin(origin)
        self.trusted = trusted
        tilesetTokens = TilesetTokens(origin: origin)
        if let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            token = apiKey
            Redaction.register(apiKey)
            embedded = trusted == nil ? nil : EmbeddedToken(token: apiKey, origin: origin)
        } else {
            token = nil
            embedded = nil
        }
    }

    var isEnabled: Bool { trusted != nil && token != nil }

    func isTrusted(_ url: URL?) -> Bool {
        guard let trusted, let origin = Origin(url) else { return false }
        return origin == trusted
    }

    func authorizes(_ url: URL?) -> Bool { isEnabled && isTrusted(url) }

    /// The private tileset token for `url`, or nil when `url` must not carry one.
    func tilesetToken(for url: URL?) -> String? {
        guard let url, !tilesetTokens.isEmpty, isTrusted(url) else { return nil }
        return tilesetTokens.token(for: url)
    }

    /// Adds the private tileset token for the request's URL. Returns true when one was added.
    @discardableResult
    func authorizeTileset(_ request: inout URLRequest) -> Bool {
        guard let token = tilesetToken(for: request.url) else { return false }
        request.setValue(token, forHTTPHeaderField: TilesetTokens.headerName)
        return true
    }

    /// Adds the token. Returns true when it was also added to the query.
    @discardableResult
    func authorize(_ request: inout URLRequest, forceKey: Bool = false) -> Bool {
        guard let token, let url = request.url, authorizes(url) else { return false }
        request.setValue("Bearer \(token)", forHTTPHeaderField: Self.headerName)
        guard let embedded, let id = embedded.tileset(path: url.path),
              forceKey || embedded.needsKey(id), !EmbeddedToken.hasCredential(url) else { return false }
        var text = url.absoluteString
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        text += (text.contains("?") ? "&" : "?") + "key=" + URLText.encode(token)
        guard let keyed = URL(string: text), authorizes(keyed) else { return false }
        request.url = keyed
        return true
    }

    /// Removes the token from the query of a URL.
    func withoutToken(_ url: URL) -> URL {
        guard let embedded else { return url }
        let text = url.absoluteString
        let clean = embedded.strip(text)
        return clean == text ? url : (URL(string: clean) ?? url)
    }

    func redact(_ error: TileDriveError) -> TileDriveError { error.redacting(token) }

    var description: String { "OriginScopedAuth(enabled: \(isEnabled))" }
    var customMirror: Mirror { Mirror(self, children: ["enabled": isEnabled]) }
}

/// Decides, hop by hop, whether one request may keep its token.
/// Once a redirect leaves the trusted origin the token stays revoked.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let auth: OriginScopedAuth
    private let lock = NSLock()
    private var active: Bool
    private var stayed = true
    private let forceKey: Bool
    private let tilesets: Bool
    private let supplied: String?
    private let callerAuthorized: Bool

    /// `tilesets` lets each hop carry the private tileset token of its own URL.
    /// `supplied` is a tileset token the caller set. `callerAuthorized` keeps the
    /// caller's own `Authorization` header.
    init(auth: OriginScopedAuth, active: Bool, forceKey: Bool = false, tilesets: Bool = false,
         supplied: String? = nil, callerAuthorized: Bool = false) {
        self.auth = auth
        self.active = active
        self.forceKey = forceKey
        self.tilesets = tilesets
        self.supplied = supplied
        self.callerAuthorized = callerAuthorized
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    /// True when every hop stayed on the trusted origin, with or without a token.
    var stayedOnOrigin: Bool {
        lock.lock(); defer { lock.unlock() }
        return stayed
    }

    func next(_ request: URLRequest) -> URLRequest {
        var next = request
        lock.lock()
        if !auth.authorizes(next.url) { active = false }
        if !auth.isTrusted(next.url) { stayed = false }
        let keep = active
        let home = stayed
        lock.unlock()
        // URLSession forwards custom headers across redirects, so decide again on every hop.
        next.setValue(nil, forHTTPHeaderField: TilesetTokens.headerName)
        if home {
            if let supplied {
                next.setValue(supplied, forHTTPHeaderField: TilesetTokens.headerName)
            } else if tilesets {
                auth.authorizeTileset(&next)
            }
        }
        if callerAuthorized { return next }
        next.setValue(nil, forHTTPHeaderField: OriginScopedAuth.headerName)
        if let url = next.url { next.url = auth.withoutToken(url) }
        if keep { auth.authorize(&next, forceKey: forceKey) }
        return next
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(next(request))
    }
}

/// Sends requests under the origin-scoped authentication policy.
final class Transport: @unchecked Sendable {
    let auth: OriginScopedAuth
    let session: URLSession
    private let ownsSession: Bool
    private let timeout: TimeInterval?
    let renewal: DeliveryRenewal?

    /// Result of one exchange.
    struct Reply {
        var data: Data
        var response: HTTPURLResponse
        /// Every hop stayed authenticated on the trusted origin.
        var trusted: Bool
        /// Every hop stayed on the trusted origin.
        var onOrigin: Bool
    }

    init(auth: OriginScopedAuth, session: URLSession?, timeout: TimeInterval, renewal: DeliveryRenewal? = nil) {
        self.auth = auth
        self.renewal = renewal
        if let session {
            self.session = session
            ownsSession = false
            self.timeout = nil
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            let interval = timeout.isFinite && timeout > 0 ? timeout : 60
            configuration.timeoutIntervalForRequest = interval
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            self.session = URLSession(configuration: configuration)
            ownsSession = true
            self.timeout = interval
        }
        renewal?.configure { [weak self] url, authenticate in
            guard let self else { throw URLError(.cancelled) }
            var request = URLRequest(url: url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let reply = try await self.deliver(request, authenticate: authenticate, learn: false)
            return DeliveryRenewal.Issued(
                status: reply.response.statusCode,
                body: reply.onOrigin ? reply.data : Data(),
                serverTime: DeliveryRenewal.serverTime(reply.response))
        }
    }

    deinit {
        if ownsSession { session.finishTasksAndInvalidate() }
    }

    func send(_ original: URLRequest, authenticate: Bool = true) async throws -> (Data, HTTPURLResponse) {
        let (data, response, _) = try await exchange(original, authenticate: authenticate)
        return (data, response)
    }

    /// Sends a request and reports whether every hop stayed authenticated on the trusted origin.
    func exchange(_ original: URLRequest, authenticate: Bool = true) async throws -> (Data, HTTPURLResponse, Bool) {
        let reply = try await reply(to: original, authenticate: authenticate)
        return (reply.data, reply.response, reply.trusted)
    }

    /// Sends a request. A signed request carries the newest delivery token for
    /// the same grant, so usage stays with the account that the token names.
    func reply(to original: URLRequest, authenticate: Bool = true) async throws -> Reply {
        guard let renewal, let url = original.url,
              original.value(forHTTPHeaderField: OriginScopedAuth.headerName) == nil,
              let presented = renewal.token(in: url) else {
            return try await deliver(original, authenticate: authenticate, learn: true)
        }
        func signed(_ token: DeliveryToken) -> URLRequest {
            var request = original
            if token != presented { request.url = DeliveryToken.replacing(in: url, with: token) }
            return request
        }
        let sent = await renewal.current(presented, for: url)
        try Task.checkCancellation()
        var reply = try await deliver(signed(sent), authenticate: authenticate, learn: true)
        let method = original.httpMethod ?? "GET"
        if reply.response.statusCode == 401, reply.onOrigin, method == "GET" || method == "HEAD",
           let fresh = await renewal.replacement(for: sent, url: url), fresh != sent {
            try Task.checkCancellation()
            reply = try await deliver(signed(fresh), authenticate: authenticate, learn: true)
        }
        return reply
    }

    private func deliver(_ original: URLRequest, authenticate: Bool, learn: Bool) async throws -> Reply {
        var request = original
        if let timeout { request.timeoutInterval = timeout }
        let callerAuthorized = request.value(forHTTPHeaderField: OriginScopedAuth.headerName) != nil
        let active = authenticate && !callerAuthorized && auth.authorizes(request.url)
        let tilesets = authenticate && !callerAuthorized && auth.isTrusted(request.url) && !auth.tilesetTokens.isEmpty
        guard active, let embedded = auth.embedded, let url = request.url else {
            let reply = try await perform(request, active: false, callerAuthorized: callerAuthorized,
                                          forceKey: false, tilesets: tilesets).result
            if learn, !callerAuthorized, let url = request.url, reply.onOrigin { observe(reply, from: url, method: request.httpMethod) }
            return reply
        }
        let clean = auth.withoutToken(url)
        request.url = clean
        var outcome = try await perform(request, active: true, callerAuthorized: false, forceKey: false, tilesets: tilesets)

        let method = request.httpMethod ?? "GET"
        let status = outcome.result.response.statusCode
        // A private tileset answers 404 to a wrong access token, and the API token would not help.
        // HTTP 401 comes from Community tilesets, which do accept the API token.
        let refused = status == 401 || (status == 404 && !outcome.usedTilesetToken)
        if let id = embedded.tileset(path: clean.path), method == "GET" || method == "HEAD",
           !outcome.keyed, outcome.result.trusted, refused, !EmbeddedToken.hasCredential(clean) {
            // Community tilesets on TileDrive Cloud accept the token only in the query.
            outcome = try await perform(request, active: true, callerAuthorized: false, forceKey: true, tilesets: tilesets)
            if (200..<300).contains(outcome.result.response.statusCode) { embedded.remember(id) }
        }
        var reply = outcome.result
        if reply.trusted, Self.isJSON(reply.response, path: clean.path) {
            if learn { observe(reply, from: clean, method: method) }
            if let stripped = embedded.strip(reply.data) { reply.data = stripped }
        }
        return reply
    }

    private static func isJSON(_ response: HTTPURLResponse, path: String) -> Bool {
        guard response.statusCode != 206 else { return false }
        let type = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        return type.contains("json") || path.hasSuffix(".json")
    }

    private func observe(_ reply: Reply, from url: URL, method: String?) {
        guard let renewal, (200..<300).contains(reply.response.statusCode),
              Self.isJSON(reply.response, path: url.path), DeliveryToken.mayContain(reply.data) else { return }
        let issuer = (method ?? "GET") == "GET" && !url.absoluteString.contains("delivery=") ? url : nil
        renewal.observe(reply.data, issuer: issuer, serverTime: DeliveryRenewal.serverTime(reply.response))
    }

    private func perform(
        _ original: URLRequest, active: Bool, callerAuthorized: Bool, forceKey: Bool, tilesets: Bool
    ) async throws -> (result: Reply, keyed: Bool, usedTilesetToken: Bool) {
        var request = original
        var supplied = request.value(forHTTPHeaderField: TilesetTokens.headerName)
        if supplied != nil, !auth.isTrusted(request.url) {
            request.setValue(nil, forHTTPHeaderField: TilesetTokens.headerName)
            supplied = nil
        }
        let usedTilesetToken = tilesets && supplied == nil && auth.authorizeTileset(&request)
        let keyed = active ? auth.authorize(&request, forceKey: forceKey) : false
        let guardian = RedirectGuard(auth: auth, active: active, forceKey: forceKey, tilesets: tilesets,
                                     supplied: supplied, callerAuthorized: callerAuthorized)
        let data: Data
        let response: URLResponse
        if callerAuthorized && supplied == nil {
            (data, response) = try await session.data(for: request)
        } else {
            (data, response) = try await session.data(for: request, delegate: guardian)
        }
        guard let http = response as? HTTPURLResponse else {
            throw TileDriveError("Response is not HTTP", kind: .invalidResponse)
        }
        let trustedHost = auth.isTrusted(http.url)
        let reply = Reply(data: data, response: http, trusted: guardian.isActive && trustedHost,
                          onOrigin: guardian.stayedOnOrigin && trustedHost && auth.isTrusted(original.url))
        return (reply, keyed, usedTilesetToken)
    }
}
