import Foundation

/// Removes API tokens and signed delivery tokens from text that may be logged.
enum Redaction {
    static let mask = "<redacted>"

    private static let lock = NSLock()
    private static var secrets = Set<String>()

    private static let rules: [(NSRegularExpression, String)] = {
        let patterns: [(String, String)] = [
            (#"\bh[bmc]d1\.[0-9A-Za-z_.-]*[0-9A-Za-z_-]"#, mask),
            (#"\bsct_[0-9A-Za-z_-]+"#, mask),
            (#"((?:^|[?&;(\s"']|&amp;|\\u0026|%26|%3F)(?:delivery|key|token|access_token|api_key|apikey)(?:=|%3D))[^&\s"'<>\\)#]+"#, "$1" + mask),
            (#"(\bBearer\s+)[^\s"'<>]+"#, "$1" + mask),
            (#"(\bX-Spatial-Token["']?\s*[:=]\s*["']?)[^\s"'<>,;]+"#, "$1" + mask),
        ]
        return patterns.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])).map { ($0, template) }
        }
    }()

    /// Remembers a configured token, whatever its format.
    static func register(_ secret: String?) {
        guard let secret, secret.count >= 4 else { return }
        lock.lock(); defer { lock.unlock() }
        secrets.insert(secret)
        secrets.insert(URLText.encode(secret))
    }

    static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        lock.lock()
        let known = secrets
        lock.unlock()
        var out = text
        for secret in known where out.contains(secret) {
            out = out.replacingOccurrences(of: secret, with: mask)
        }
        for (rule, template) in rules {
            let range = NSRange(out.startIndex..., in: out)
            out = rule.stringByReplacingMatches(in: out, range: range, withTemplate: template)
        }
        return out
    }
}

/// A signed, expiring delivery token issued by TileDrive Cloud.
struct DeliveryToken: Equatable, Sendable, CustomStringConvertible {
    static let publicMap = "hmd1"
    static let basemap = "hbd1"
    static let community = "hcd1"

    let value: String
    let kind: String
    /// Map ID for public maps, tileset ID for Community tilesets, grant for basemaps.
    let subject: String
    let expires: Int
    /// Everything the token grants. A replacement must have the same identity.
    let identity: String

    var description: String { "DeliveryToken(\(kind), expires: \(expires))" }

    init?(_ value: String?) {
        guard let value, value.utf8.count <= 256, value.utf8.count >= 70 else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let kind = parts[0]
        switch kind {
        case Self.publicMap: guard parts.count == 5 else { return nil }
        case Self.basemap: guard parts.count == 6 else { return nil }
        case Self.community: guard parts.count == 5 || parts.count == 6 else { return nil }
        default: return nil
        }
        let signature = parts[parts.count - 1]
        guard signature.utf8.count == 64, signature.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        for index in 1..<(parts.count - 1) {
            let part = parts[index]
            if kind == Self.basemap && index == 2 {
                guard ["m", "s", "ms"].contains(part) else { return nil }
            } else {
                guard !part.isEmpty, part.utf8.count <= 18, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            }
        }
        guard let expires = Int(parts[3]) else { return nil }
        var fields = Array(parts.dropLast())
        fields.remove(at: 3)
        self.value = value
        self.kind = kind
        self.subject = parts[2]
        self.expires = expires
        self.identity = fields.joined(separator: ".")
    }

    private static let marker = Data("delivery=h".utf8)

    static func mayContain(_ data: Data) -> Bool { data.range(of: marker) != nil }

    /// Rewrites the delivery value in URL text that may contain `{z}` placeholders.
    static func rewriting(_ text: String, _ change: (String) -> String?) -> String {
        guard text.contains("delivery=") else { return text }
        let parts = split(text)
        guard !parts.pairs.isEmpty else { return text }
        let query = parts.pairs.map { pair -> String in
            guard pair.hasPrefix("delivery="), let value = change(String(pair.dropFirst(9))) else { return pair }
            return "delivery=" + value
        }.joined(separator: "&")
        return parts.head + "?" + query + parts.fragment
    }

    /// Tokens found in a document, in order and without repeats.
    static func scan(_ data: Data) -> [DeliveryToken] {
        guard var found = data.range(of: marker) else { return [] }
        var seen = Set<String>()
        var tokens: [DeliveryToken] = []
        while true {
            let start = found.lowerBound + 9
            var end = start
            while end < data.endIndex, end - start <= 256, isTokenByte(data[end]) { end += 1 }
            let text = String(decoding: data[start..<end], as: UTF8.self)
            if seen.insert(text).inserted, let token = DeliveryToken(text) { tokens.append(token) }
            guard end < data.endIndex, let next = data.range(of: marker, in: end..<data.endIndex) else { break }
            found = next
        }
        return tokens
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        byte == 0x2E || (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A)
    }

    static func find(in url: URL?) -> DeliveryToken? {
        guard let text = url?.absoluteString, text.contains("delivery=h") else { return nil }
        return split(text).pairs.lazy.compactMap { pair -> DeliveryToken? in
            pair.hasPrefix("delivery=") ? DeliveryToken(String(pair.dropFirst(9))) : nil
        }.first
    }

    /// Replaces the delivery token and leaves the rest of the query untouched.
    static func replacing(in url: URL, with token: DeliveryToken) -> URL {
        let parts = split(url.absoluteString)
        guard !parts.pairs.isEmpty else { return url }
        let query = parts.pairs.map { $0.hasPrefix("delivery=") ? "delivery=" + token.value : $0 }.joined(separator: "&")
        return URL(string: parts.head + "?" + query + parts.fragment) ?? url
    }

    /// The URL text without its delivery token, for comparisons.
    static func unsigned(_ text: String) -> String {
        let parts = split(text)
        let kept = parts.pairs.filter { !$0.hasPrefix("delivery=") }
        return parts.head + (kept.isEmpty ? "" : "?" + kept.joined(separator: "&")) + parts.fragment
    }

    private static func split(_ text: String) -> (head: String, pairs: [String], fragment: String) {
        var body = text
        var fragment = ""
        if let hash = text.firstIndex(of: "#") {
            body = String(text[..<hash])
            fragment = String(text[hash...])
        }
        guard let question = body.firstIndex(of: "?") else { return (body, [], fragment) }
        let query = body[body.index(after: question)...]
        return (String(body[..<question]), query.split(separator: "&", omittingEmptySubsequences: false).map(String.init), fragment)
    }
}

/// Keeps signed delivery URLs usable for as long as a client lives.
///
/// TileDrive Cloud signs the URLs inside styles and TileJSON for 12 hours. This
/// class remembers the newest token for each grant and swaps it into outgoing
/// requests. The map keeps its style, camera, and overlays, and usage stays
/// attributed to the account that the original token named.
final class DeliveryRenewal: @unchecked Sendable {
    /// Response of a document that may issue delivery tokens.
    struct Issued: Sendable {
        let status: Int
        let body: Data
        let serverTime: Int?
    }

    typealias Fetch = @Sendable (_ url: URL, _ authenticate: Bool) async throws -> Issued

    static let maxLead = 600
    static let minBackoff = 15
    static let maxBackoff = 300
    static let minInterval = 30
    private static let clockTolerance = 60
    private static let idleLimit = 7 * 24 * 3600
    private static let maxGrants = 512
    private static let failure = "Could not renew signed delivery URLs"

    private final class Grant {
        var current: DeliveryToken
        var lead: Int
        var issuer: URL?
        var pending: Task<DeliveryToken?, Never>?
        var retryAt = 0
        var failures = 0
        var renewedAt = 0
        var lastUsed: Int

        init(_ token: DeliveryToken, now: Int) {
            current = token
            lead = DeliveryRenewal.lead(for: token, now: now)
            lastUsed = now
        }
    }

    private let origin: URL
    private let basemap: URL
    private let trusted: Origin?
    private let canAuthenticate: Bool
    private let lock = NSLock()
    private var grants: [String: Grant] = [:]
    private var listeners: [UUID: @Sendable (TileDriveError) -> Void] = [:]
    private var fetcher: Fetch?
    private var clockSource: @Sendable () -> Int = { Int(Date().timeIntervalSince1970) }
    private var followsServer = true
    private var skew = 0

    init(origin: URL, basemap: URL?, canAuthenticate: Bool) {
        self.origin = origin
        self.basemap = basemap
            ?? URL(string: URLText.trimmingTrailingSlashes(origin.absoluteString) + "/basemap-svc") ?? origin
        trusted = Origin(origin)
        self.canAuthenticate = canAuthenticate
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    func configure(fetch: @escaping Fetch) { locked { fetcher = fetch } }

    /// Tests replace the clock to simulate expiry.
    func setClock(_ clock: @escaping @Sendable () -> Int, followServer: Bool = false) {
        locked {
            clockSource = clock
            followsServer = followServer
            skew = 0
        }
    }

    func addListener(_ listener: @escaping @Sendable (TileDriveError) -> Void) -> UUID {
        let id = UUID()
        locked { listeners[id] = listener }
        return id
    }

    func removeListener(_ id: UUID) { locked { listeners[id] = nil } }

    var hasGrants: Bool { locked { !grants.isEmpty } }

    private func isTrusted(_ url: URL?) -> Bool {
        guard let trusted, let candidate = Origin(url) else { return false }
        return candidate == trusted
    }

    /// The delivery token carried by `url`, when `url` is on the TileDrive origin.
    func token(in url: URL?) -> DeliveryToken? {
        guard let token = DeliveryToken.find(in: url), isTrusted(url) else { return nil }
        return token
    }

    private func canRenew(_ token: DeliveryToken) -> Bool {
        token.kind == DeliveryToken.publicMap || canAuthenticate
    }

    // The helpers below expect the lock to be held.

    private var now: Int { clockSource() + skew }

    /// Renews ten minutes early, or a quarter of the lifetime early for short-lived tokens.
    private static func lead(for token: DeliveryToken, now: Int) -> Int {
        let lifetime = token.expires - now
        return lifetime <= 0 ? maxLead : min(maxLead, max(1, lifetime / 4))
    }

    private func learnClock(_ serverTime: Int?) {
        guard followsServer, let serverTime else { return }
        let difference = serverTime - clockSource()
        skew = abs(difference) > Self.clockTolerance ? difference : 0
    }

    private func grant(for token: DeliveryToken) -> Grant {
        if let existing = grants[token.identity] { return existing }
        if grants.count >= Self.maxGrants, let oldest = grants.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            grants[oldest.key] = nil
        }
        let created = Grant(token, now: now)
        grants[token.identity] = created
        return created
    }

    private func adopt(_ token: DeliveryToken, in grant: Grant) {
        grant.current = token
        grant.lead = Self.lead(for: token, now: now)
        grant.failures = 0
        grant.retryAt = 0
    }

    private func isDue(_ grant: Grant) -> Bool { grant.current.expires - now <= grant.lead }

    /// Records tokens found in a document. `issuer` is the URL that issued them
    /// when that URL was requested without a delivery token of its own.
    func observe(_ data: Data, issuer: URL?, serverTime: Int?) {
        let tokens = DeliveryToken.scan(data)
        guard !tokens.isEmpty else { return }
        locked {
            if issuer != nil { learnClock(serverTime) }
            for token in tokens {
                let grant = grant(for: token)
                if token.expires > grant.current.expires { adopt(token, in: grant) }
                guard let issuer, token.kind != DeliveryToken.publicMap else { continue }
                let path = issuer.path
                // A listing is an expensive way to renew one tileset.
                if token.kind != DeliveryToken.community || path.contains("/\(token.subject)/") || path.hasSuffix("/\(token.subject)") {
                    grant.issuer = issuer
                }
            }
        }
    }

    /// The token to send for `url` in place of `presented`.
    func current(_ presented: DeliveryToken, for url: URL) async -> DeliveryToken {
        let (latest, due): (DeliveryToken, Bool) = locked {
            let grant = grant(for: presented)
            grant.lastUsed = now
            if presented.expires > grant.current.expires { adopt(presented, in: grant) }
            return (grant.current, isDue(grant))
        }
        guard due, canRenew(presented) else { return latest }
        if let fresh = await renew(latest, url: url, forced: false) { return fresh }
        return locked { grant(for: presented).current }
    }

    /// A replacement for `rejected` after HTTP 401, or nil when there is none.
    func replacement(for rejected: DeliveryToken, url: URL) async -> DeliveryToken? {
        let latest = locked { grant(for: rejected).current }
        if latest != rejected, latest.expires >= rejected.expires { return latest }
        guard canRenew(rejected) else { return nil }
        return await renew(rejected, url: url, forced: true)
    }

    /// Renews every recently used token that is due. Called when an app returns to the foreground.
    func refreshDue() async {
        let due: [DeliveryToken] = locked {
            grants.values.filter { now - $0.lastUsed <= Self.idleLimit && isDue($0) && canRenew($0.current) }.map(\.current)
        }
        for token in due { _ = await renew(token, url: nil, forced: false) }
    }

    private enum Step {
        case done(DeliveryToken?)
        case wait(Task<DeliveryToken?, Never>)
    }

    private func renew(_ stale: DeliveryToken, url: URL?, forced: Bool) async -> DeliveryToken? {
        let step: Step = locked {
            let grant = grant(for: stale)
            if grant.current != stale { return .done(grant.current) }
            if let pending = grant.pending { return .wait(pending) }
            let time = now
            if time < grant.retryAt { return .done(nil) }
            // A token issued moments ago will not be improved by asking again.
            if forced, grant.renewedAt != 0, time - grant.renewedAt < Self.minInterval { return .done(nil) }
            guard let fetch = fetcher else { return .done(nil) }
            let candidates = issuers(for: stale, remembered: grant.issuer, url: url)
            // An unstructured task keeps running when the tile request that started it is cancelled.
            let task = Task<DeliveryToken?, Never> { [self] in
                let (fresh, error) = await obtain(stale, from: candidates, fetch: fetch)
                let notify: [@Sendable (TileDriveError) -> Void] = locked {
                    let grant = self.grant(for: stale)
                    grant.pending = nil
                    if let fresh {
                        adopt(fresh, in: grant)
                        grant.renewedAt = now
                        return []
                    }
                    grant.failures += 1
                    grant.retryAt = now + min(Self.maxBackoff, Self.minBackoff << min(grant.failures - 1, 5))
                    return Array(listeners.values)
                }
                if let error { for listener in notify { listener(error) } }
                return fresh
            }
            grant.pending = task
            return .wait(task)
        }
        switch step {
        case .done(let token): return token
        case .wait(let task): return await task.value
        }
    }

    private func obtain(_ stale: DeliveryToken, from candidates: [URL], fetch: Fetch) async -> (DeliveryToken?, TileDriveError?) {
        var status: Int?
        for issuer in candidates {
            let issued: Issued
            do {
                issued = try await fetch(issuer, stale.kind != DeliveryToken.publicMap)
            } catch {
                return (nil, TileDriveError(Self.failure + ": network error"))
            }
            guard (200..<300).contains(issued.status) else {
                status = issued.status
                // Other documents will not help while the server is limiting or failing.
                if issued.status == 429 || issued.status >= 500 { break }
                continue
            }
            let time: Int = locked {
                learnClock(issued.serverTime)
                return now
            }
            let fresh = DeliveryToken.scan(issued.body)
                .filter { $0.identity == stale.identity && $0 != stale && $0.expires >= stale.expires && $0.expires > time }
                .max { $0.expires < $1.expires }
            if let fresh {
                if stale.kind != DeliveryToken.publicMap { locked { grant(for: stale).issuer = issuer } }
                return (fresh, nil)
            }
        }
        if let status { return (nil, TileDriveError(Self.failure + " (HTTP \(status))", status: status)) }
        return (nil, TileDriveError(Self.failure + ": no replacement was issued", kind: .invalidResponse))
    }

    private func issuers(for token: DeliveryToken, remembered: URL?, url: URL?) -> [URL] {
        var candidates: [URL] = []
        func add(_ candidate: URL?) {
            if let candidate, isTrusted(candidate), !candidates.contains(candidate) { candidates.append(candidate) }
        }
        func add(_ base: URL, _ path: String) { add(try? URLText.join(base, path)) }

        switch token.kind {
        case DeliveryToken.publicMap:
            add(origin, "/maps/\(token.subject)/style.json")
            add(origin, "/api/public/view/maps/\(token.subject)")
        case DeliveryToken.community:
            add(remembered)
            add(origin, "/api/v1/tilesets/\(token.subject)/tilejson")
            add(origin, "/api/public/view/tiles/\(token.subject)")
            add(origin, "/api/v1/tilesets/\(token.subject)/style.json")
        default:
            add(remembered)
            let prefix = URLText.trimmingTrailingSlashes(basemap.path) + "/"
            if let path = url?.path, path.hasPrefix(prefix) {
                let parts = path.dropFirst(prefix.count).split(separator: "/").map(String.init)
                if parts.count > 4, parts[0] == "tiles", parts[1] == "rendered" {
                    add(basemap, "/tiles/rendered/\(parts[2])/\(parts[3]).json")
                } else if parts.count > 2, parts[0] == "tiles", !parts[1].contains(".") {
                    add(basemap, "/tiles/\(parts[1]).json")
                } else if parts.count > 2, parts[0] == "elevation" {
                    add(basemap, "/elevation/\(parts[1])/terrain.json")
                }
            }
            add(basemap, "/ogc")
            add(basemap, "/ogc/collections")
        }
        return candidates
    }

    static func serverTime(_ response: HTTPURLResponse) -> Int? {
        guard let text = response.value(forHTTPHeaderField: "Date") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text).map { Int($0.timeIntervalSince1970) }
    }
}
