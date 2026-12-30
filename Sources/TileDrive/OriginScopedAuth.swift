import Foundation

/// Attaches the API token only to requests for the configured TileDrive origin.
struct OriginScopedAuth: Sendable, CustomStringConvertible, CustomReflectable {
    static let headerName = "Authorization"

    let trusted: Origin?
    private let token: String?
    let embedded: EmbeddedToken?

    init(origin: URL, apiKey: String?) {
        let trusted = Origin(origin)
        self.trusted = trusted
        if let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            token = apiKey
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
    private let forceKey: Bool

    init(auth: OriginScopedAuth, active: Bool, forceKey: Bool = false) {
        self.auth = auth
        self.active = active
        self.forceKey = forceKey
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    func next(_ request: URLRequest) -> URLRequest {
        var next = request
        lock.lock()
        if !auth.authorizes(next.url) { active = false }
        let keep = active
        lock.unlock()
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

    init(auth: OriginScopedAuth, session: URLSession?, timeout: TimeInterval) {
        self.auth = auth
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
        var request = original
        if let timeout { request.timeoutInterval = timeout }
        let callerAuthorized = request.value(forHTTPHeaderField: OriginScopedAuth.headerName) != nil
        let active = authenticate && !callerAuthorized && auth.authorizes(request.url)
        guard active, let embedded = auth.embedded, let url = request.url else {
            return try await perform(request, active: false, callerAuthorized: callerAuthorized, forceKey: false).result
        }
        let clean = auth.withoutToken(url)
        request.url = clean
        var outcome = try await perform(request, active: true, callerAuthorized: false, forceKey: false)

        let method = request.httpMethod ?? "GET"
        let status = outcome.result.1.statusCode
        if let id = embedded.tileset(path: clean.path), method == "GET" || method == "HEAD",
           !outcome.keyed, outcome.result.2, status == 401 || status == 404, !EmbeddedToken.hasCredential(clean) {
            // Community tilesets on TileDrive Cloud accept the token only in the query.
            outcome = try await perform(request, active: true, callerAuthorized: false, forceKey: true)
            if (200..<300).contains(outcome.result.1.statusCode) { embedded.remember(id) }
        }
        var (data, response, trusted) = outcome.result
        if trusted, response.statusCode != 206 {
            let type = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if type.contains("json") || clean.path.hasSuffix(".json"), let stripped = embedded.strip(data) {
                data = stripped
            }
        }
        return (data, response, trusted)
    }

    private func perform(
        _ original: URLRequest, active: Bool, callerAuthorized: Bool, forceKey: Bool
    ) async throws -> (result: (Data, HTTPURLResponse, Bool), keyed: Bool) {
        var request = original
        let keyed = active ? auth.authorize(&request, forceKey: forceKey) : false
        let guardian = RedirectGuard(auth: auth, active: active, forceKey: forceKey)
        let data: Data
        let response: URLResponse
        if callerAuthorized {
            (data, response) = try await session.data(for: request)
        } else {
            (data, response) = try await session.data(for: request, delegate: guardian)
        }
        guard let http = response as? HTTPURLResponse else {
            throw TileDriveError("Response is not HTTP", kind: .invalidResponse)
        }
        return ((data, http, guardian.isActive && auth.isTrusted(http.url)), keyed)
    }
}
