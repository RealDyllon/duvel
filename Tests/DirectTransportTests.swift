import Foundation

// All controlled requests use a non-routable test suffix. No request is sent to a network interface.
private final class DirectTestProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest {
        let url: String
        let authorization: String?
        let range: String?
    }

    private static let lock = NSLock()
    private static var recorded: [RecordedRequest] = []
    private static let payload = Data((0..<8192).map { UInt8($0 & 0xff) })

    static func reset() {
        lock.withLock { recorded = [] }
    }

    static var requests: [RecordedRequest] {
        lock.withLock { recorded }
    }

    static func waitForRequest(path: String) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if requests.contains(where: { URL(string: $0.url)?.path == path }) { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return host.hasSuffix(".direct.test")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.withLock {
            Self.recorded.append(.init(
                url: url.absoluteString,
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                range: request.value(forHTTPHeaderField: "Range")
            ))
        }

        switch url.path {
        case "/redirect":
            redirect(to: "https://other.direct.test/final")
        case "/downgrade":
            redirect(to: "http://origin.direct.test/final")
        case "/final":
            respond(status: 200, headers: [:], body: Data("redirected".utf8))
        case "/error":
            respond(status: 404, headers: [:], body: Data("missing".utf8))
        case "/ranges" where request.value(forHTTPHeaderField: "Range") == "bytes=0-":
            respond(status: 200, headers: ["Accept-Ranges": "bytes"], body: Self.payload)
        case "/full200":
            respond(status: 200, headers: [:], body: Self.payload)
        case "/bad-range":
            respond(status: 206, headers: [
                "Content-Range": "bytes 0-\(Self.payload.count - 1)/\(Self.payload.count)"
            ], body: Self.payload)
        case "/invalid-range":
            respond(status: 206, headers: ["Content-Range": "invalid"], body: Self.payload)
        case "/truncated":
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Length": "\(Self.payload.count + 100)"
            ])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.payload)
            client?.urlProtocol(self, didFailWithError: NSError(
                domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost
            ))
        case "/unknown":
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.payload)
            client?.urlProtocolDidFinishLoading(self)
        case "/stall":
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Length": "\(Self.payload.count)"
            ])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            // Deliberately remain open until cancellation calls stopLoading().
        default:
            if let range = request.value(forHTTPHeaderField: "Range") {
                let prefix = "bytes="
                let suffix = "-"
                guard range.hasPrefix(prefix), range.hasSuffix(suffix),
                      let offset = Int(range.dropFirst(prefix.count).dropLast(suffix.count)),
                      offset >= 0, offset < Self.payload.count else {
                    respond(status: 416, headers: [:], body: Data())
                    return
                }
                let body = Self.payload.subdata(in: offset..<Self.payload.count)
                respond(status: 206, headers: [
                    "Content-Range": "bytes \(offset)-\(Self.payload.count - 1)/\(Self.payload.count)"
                ], body: body)
            } else {
                respond(status: 200, headers: [:], body: Self.payload)
            }
        }
    }

    override func stopLoading() {}

    private func redirect(to location: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: nil, headerFields: [
            "Location": location
        ])!
        client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: response)
    }

    private func respond(status: Int, headers: [String: String], body: Data) {
        var fields = headers
        fields["Content-Length"] = fields["Content-Length"] ?? "\(body.count)"
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: fields)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct DirectTestFailure: Error {
    let label: String
}

private func expect(_ condition: @autoclosure () -> Bool, _ label: String) throws {
    if !condition() { throw DirectTestFailure(label: label) }
}

private func resource(_ text: String, authorization: String? = nil) -> MediaResource {
    MediaResource(url: URL(string: text)!, authorization: authorization)
}

private func controlledReader(_ resource: MediaResource) -> HTTPReader {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DirectTestProtocol.self]
    return HTTPReader(resource, configuration: configuration)
}

private func readAll(_ reader: HTTPReader) throws -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while true {
        let count = buffer.withUnsafeMutableBytes { reader.read($0.baseAddress!, count: $0.count) }
        if count == 0 { return result }
        if count < 0 { throw DirectTestFailure(label: "read") }
        result.append(contentsOf: buffer.prefix(Int(count)))
    }
}

private func expectReadFailure(_ reader: HTTPReader, _ label: String) throws {
    var byte: UInt8 = 0
    let result = withUnsafeMutablePointer(to: &byte) { reader.read($0, count: 1) }
    try expect(result == -1, label)
}

// Called only by the DIRECT_SMOKE executable, away from the main actor.
func runDirectTransportTests() throws {
    DirectTestProtocol.reset()

    let plain = "https://origin.direct.test/media"
    try expect(MediaResource.direct(plain)?.url.absoluteString == plain, "direct HTTPS")
    try expect(MediaResource.direct(plain)?.authorization == nil, "direct never authorizes")
    try expect(MediaResource.direct("  \(plain)\n")?.url.absoluteString == plain, "trim direct input")
    try expect(MediaResource.direct(plain + "#fragment") == nil, "reject fragment")
    for rejected in [
        "http://origin.direct.test/media", "ftp://origin.direct.test/media",
        "https:///missing-host", "not a URL", "https://user:password@origin.direct.test/media"
    ] {
        try expect(MediaResource.direct(rejected) == nil, "reject direct input")
    }
    try expect(HTTPSOrigin(URL(string: "https://user@origin.direct.test/media")!) == nil, "origin userinfo")

    let signed = "https://origin.direct.test/media?response-content-disposition=attachment%3B%20filename%3D%22a%20b.mp4%22&X-Amz-Signature=a%2Bb%2Fc%3D&x-empty=&x-escaped=%252F"
    let authorized = resource(signed, authorization: "Basic controlled-test-value")
    let signedRequest = authorized.request(for: authorized.url, offset: 123)
    try expect(signedRequest?.url?.absoluteString == signed, "signed query bytes")
    try expect(signedRequest?.value(forHTTPHeaderField: "Range") == "bytes=123-", "range header")
    try expect(signedRequest?.value(forHTTPHeaderField: "Authorization") == "Basic controlled-test-value", "same-origin authorization")
    try expect(authorized.request(for: URL(string: "https://origin.direct.test:443/final")!, offset: 0)?.value(forHTTPHeaderField: "Authorization") == "Basic controlled-test-value", "default-port authorization")
    try expect(resource(plain, authorization: "Bearer controlled-test-value").request(for: URL(string: plain)!, offset: 0)?.value(forHTTPHeaderField: "Authorization") == nil, "Basic only")
    try expect(authorized.request(for: URL(string: "https://other.direct.test/final")!, offset: 0)?.value(forHTTPHeaderField: "Authorization") == nil, "cross-origin authorization")
    try expect(authorized.request(for: URL(string: "https://origin.direct.test:444/final")!, offset: 0)?.value(forHTTPHeaderField: "Authorization") == nil, "cross-port authorization")
    try expect(authorized.request(for: URL(string: "http://origin.direct.test/final")!, offset: 0) == nil, "downgrade request")
    try expect(resource("https://user@origin.direct.test/media", authorization: "Basic controlled-test-value").request(for: URL(string: "https://user@origin.direct.test/media")!, offset: 0) == nil, "userinfo request")

    let reader = controlledReader(resource(plain))
    try expect(reader.size() == 8192, "200 size")
    let all = try readAll(reader)
    try expect(all == Data((0..<8192).map { UInt8($0 & 0xff) }), "200 bytes and EOF")

    let seeking = controlledReader(resource(plain))
    try expect(seeking.seek(1024) == 1024, "seek return")
    let tail = try readAll(seeking)
    try expect(tail.count == 7168 && tail.first == 0 && tail[1] == 1, "206 seek bytes")
    try expect(DirectTestProtocol.requests.contains { $0.range == "bytes=1024-" }, "206 range request")

    let advertised = controlledReader(resource("https://origin.direct.test/ranges"))
    _ = try readAll(advertised)
    try expect(advertised.seek(1025) == 1025, "advertised ranges after full response")
    let suffix = try readAll(advertised)
    try expect(suffix == all.dropFirst(1025), "range bytes after full response")

    let full200 = controlledReader(resource("https://origin.direct.test/full200"))
    var firstByte: UInt8 = 0
    try expect(withUnsafeMutablePointer(to: &firstByte) { full200.read($0, count: 1) } == 1, "200 initial read")
    try expect(full200.seek(2) == -1, "200 cannot seek after response")
    let rejectedSeek = controlledReader(resource("https://origin.direct.test/full200"))
    try expect(rejectedSeek.seek(1) == 1, "200 seek starts request")
    try expectReadFailure(rejectedSeek, "200 range response")
    let mismatchedRange = controlledReader(resource("https://origin.direct.test/bad-range"))
    try expect(mismatchedRange.seek(1024) == 1024, "mismatched range starts request")
    try expectReadFailure(mismatchedRange, "mismatched range")
    let invalidRange = controlledReader(resource("https://origin.direct.test/invalid-range"))
    try expect(invalidRange.seek(1024) == 1024, "invalid range starts request")
    try expectReadFailure(invalidRange, "invalid range")
    try expectReadFailure(controlledReader(resource("https://origin.direct.test/error")), "HTTP error")
    try expectReadFailure(controlledReader(resource("https://origin.direct.test/truncated")), "truncated response")

    let unknown = controlledReader(resource("https://origin.direct.test/unknown"))
    try expect(unknown.size() == -1, "unknown size")
    let unknownBody = try readAll(unknown)
    try expect(unknownBody.count == 8192, "unknown-size body")

    let redirected = controlledReader(resource("https://origin.direct.test/redirect", authorization: "Basic controlled-test-value"))
    let redirectedBody = try readAll(redirected)
    try expect(redirectedBody == Data("redirected".utf8), "redirect body")
    let redirectRequests = DirectTestProtocol.requests.filter { $0.url.contains("/redirect") || $0.url.contains("/final") }
    try expect(redirectRequests.count == 2, "redirect request count")
    try expect(redirectRequests[0].authorization == "Basic controlled-test-value", "redirect source authorization")
    try expect(redirectRequests[1].authorization == nil, "redirect destination authorization")
    try expectReadFailure(controlledReader(resource("https://origin.direct.test/downgrade")), "downgrade redirect")

    let signedReader = controlledReader(authorized)
    _ = try readAll(signedReader)
    try expect(DirectTestProtocol.requests.contains { $0.url == signed }, "transport preserves signed query")

    let cancelling = controlledReader(resource("https://origin.direct.test/stall"))
    let group = DispatchGroup()
    let resultLock = NSLock()
    var cancellationResult: Int64?
    group.enter()
    DispatchQueue.global().async {
        var byte: UInt8 = 0
        let result = withUnsafeMutablePointer(to: &byte) { cancelling.read($0, count: 1) }
        resultLock.withLock { cancellationResult = result }
        group.leave()
    }
    try expect(DirectTestProtocol.waitForRequest(path: "/stall"), "cancellation started")
    cancelling.cancel()
    try expect(group.wait(timeout: .now() + 2) == .success, "cancellation prompt")
    try expect(resultLock.withLock { cancellationResult } == -1, "cancellation error")
    cancelling.cancel()

    print("PASS: direct controlled transport")
}
