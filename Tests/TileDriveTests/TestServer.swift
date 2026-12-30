import Foundation
import XCTest
@testable import TileDrive

/// Minimal HTTP/1.1 server on 127.0.0.1 for tests.
final class TestServer: @unchecked Sendable {
    struct Request {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data

        var path: String { String(target.split(separator: "?", maxSplits: 1).first ?? "") }
        var query: String? {
            let parts = target.split(separator: "?", maxSplits: 1)
            return parts.count > 1 ? String(parts[1]) : nil
        }
        var authorization: String? { headers["authorization"] }
    }

    struct Response {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()

        static func json(_ text: String, status: Int = 200) -> Response {
            Response(status: status, headers: ["Content-Type": "application/json"], body: Data(text.utf8))
        }
        static func json(_ object: Any, status: Int = 200) -> Response {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return Response(status: status, headers: ["Content-Type": "application/json"], body: data)
        }
        static func bytes(_ data: Data, type: String) -> Response {
            Response(headers: ["Content-Type": type], body: data)
        }
        static func redirect(_ location: String, status: Int = 302) -> Response {
            Response(status: status, headers: ["Location": location])
        }
        static var notFound: Response { Response.json(#"{"detail":"not found"}"#, status: 404) }
    }

    typealias Handler = (Request) -> Response

    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var recorded: [Request] = []
    private var handler: Handler = { _ in .json("{}") }
    private var running = true

    var origin: String { "http://127.0.0.1:\(port)" }
    var url: URL { URL(string: origin)! }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw -> Bool in
                Darwin.bind(fd, raw, length) == 0 && listen(fd, 128) == 0 && getsockname(fd, raw, &length) == 0
            }
        }
        guard bound else {
            close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        listener = fd
        port = UInt16(bigEndian: address.sin_port)
        let thread = Thread { [weak self] in
            while true {
                let connection = accept(fd, nil, nil)
                guard let self, self.isRunning else {
                    if connection >= 0 { close(connection) }
                    close(fd)
                    return
                }
                if connection < 0 { continue }
                DispatchQueue.global().async { self.serve(connection) }
            }
        }
        thread.start()
    }

    deinit { stop() }

    private var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        guard wasRunning else { return }
        // Wake the accept loop.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        _ = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        close(fd)
    }

    func handle(_ handler: @escaping Handler) {
        lock.lock(); defer { lock.unlock() }
        self.handler = handler
    }

    var requests: [Request] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func requests(prefix: String) -> [Request] { requests.filter { $0.path.hasPrefix(prefix) } }

    func client(token: String? = "sct_test", basemap: URL? = nil, session: URLSession? = nil) -> TileDriveClient {
        TileDriveClient(config: TileDriveConfig(url: url, apiKey: token, basemapUrl: basemap, timeout: 10), session: session)
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        let terminator = Data("\r\n\r\n".utf8)
        var headEnd: Range<Data.Index>?
        while headEnd == nil {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count <= 0 { return }
            buffer.append(contentsOf: chunk[0..<count])
            headEnd = buffer.range(of: terminator)
        }
        guard let headEnd else { return }
        let lines = String(decoding: buffer[..<headEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count >= 2 else { return }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var body = Data(buffer[headEnd.upperBound...])
        let expected = Int(headers["content-length"] ?? "0") ?? 0
        while body.count < expected {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count <= 0 { break }
            body.append(contentsOf: chunk[0..<count])
        }
        let request = Request(method: String(start[0]), target: String(start[1]), headers: headers, body: body)
        lock.lock()
        recorded.append(request)
        let handler = self.handler
        lock.unlock()

        let response = handler(request)
        var head = "HTTP/1.1 \(response.status) Status\r\nContent-Length: \(response.body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        let output = [UInt8](Data(head.utf8) + response.body)
        var sent = 0
        while sent < output.count {
            let count = output[sent...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            if count <= 0 { return }
            sent += count
        }
    }
}

func expectError(
    _ kind: TileDriveError.Kind,
    status: Int? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ work: () async throws -> Void
) async {
    do {
        try await work()
        XCTFail("Expected \(kind) error", file: file, line: line)
    } catch let error as TileDriveError {
        XCTAssertEqual(error.kind, kind, error.message, file: file, line: line)
        if let status { XCTAssertEqual(error.status, status, file: file, line: line) }
    } catch {
        XCTFail("Unexpected error \(error)", file: file, line: line)
    }
}
