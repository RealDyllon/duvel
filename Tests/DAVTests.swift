import Foundation
import Security

final class DAVTestProtocol: URLProtocol, @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let url: URL
        let depth: String?
        let authorization: String?
    }

    private static let lock = NSLock()
    private static var recorded: [Request] = []
    private static var body = Data()

    static var fixture: Data {
        get { lock.withLock { body } }
        set { lock.withLock { body = newValue } }
    }

    static var requests: [Request] { lock.withLock { recorded } }

    static func reset() {
        lock.withLock { recorded = [] }
    }

    static func waitForRequest(path: String) async -> Bool {
        for _ in 0..<200 {
            if requests.contains(where: { $0.url.path == path }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".dav.test") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.withLock {
            Self.recorded.append(Request(
                method: request.httpMethod ?? "",
                url: url,
                depth: request.value(forHTTPHeaderField: "Depth"),
                authorization: request.value(forHTTPHeaderField: "Authorization")
            ))
        }
        if url.path == "/media/one.mp4" || url.path == "/media/two.mp4" {
            serveMedia(at: url)
            return
        }
        switch url.path {
        case "/redirect":
            respond(status: 307, headers: ["Location": "https://origin.dav.test/dav/"], body: Data())
        case "/redirect-other":
            respond(status: 307, headers: ["Location": "https://other.dav.test/dav/"], body: Data())
        case "/unauthorized":
            respond(status: 401, headers: [:], body: Data())
        case "/missing":
            respond(status: 404, headers: [:], body: Data())
        case "/failure":
            respond(status: 503, headers: [:], body: Data())
        case "/not-multistatus":
            respond(status: 200, headers: [:], body: Self.fixture)
        case "/too-large":
            respond(status: 207, headers: ["Content-Length": "67108865"], body: Data())
        case "/stall":
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self else { return }
                self.respond(status: 207, headers: [:], body: Self.fixture)
            }
        default:
            respond(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Self.fixture)
        }
    }

    override func stopLoading() {}

    private func serveMedia(at url: URL) {
        guard let root = ProcessInfo.processInfo.environment["DUVEL_DAV_TEST_ROOT"] else {
            respond(status: 404, headers: [:], body: Data())
            return
        }
        let name = url.lastPathComponent
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(name)) else {
            respond(status: 404, headers: [:], body: Data())
            return
        }
        var offset = 0
        if let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=") {
            let value = range.dropFirst(6).split(separator: "-", maxSplits: 1).first.flatMap { Int($0) } ?? 0
            offset = max(0, min(value, data.count - 1))
        }
        let body = data.subdata(in: offset..<data.count)
        var headers = ["Accept-Ranges": "bytes", "Content-Type": "video/mp4"]
        if offset > 0 {
            headers["Content-Range"] = "bytes \(offset)-\(data.count - 1)/\(data.count)"
        }
        respond(status: offset > 0 ? 206 : 200, headers: headers, body: body)
    }

    private func respond(status: Int, headers: [String: String], body: Data) {
        var fields = headers
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("Content-Length") == .orderedSame }) {
            fields["Content-Length"] = "\(body.count)"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: fields)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension URLSessionConfiguration {
    static var davSmoke: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DAVTestProtocol.self]
        return configuration
    }
}

extension DAVStore {
    static var davSmoke: DAVStore {
        let root = ProcessInfo.processInfo.environment["DUVEL_DAV_TEST_ROOT"]
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let token = UUID().uuidString
        return DAVStore(
            metadataURL: URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("metadata/servers.json"),
            keychainServicePrefix: "Duvel.DAVSmoke.\(token)."
        )
    }
}

struct DAVTestFailure: Error {
    let label: String
}

private func expect(_ condition: Bool, _ label: String) throws {
    if !condition { throw DAVTestFailure(label: label) }
}

private func server(_ text: String = "https://origin.dav.test/dav") throws -> DAVServer {
    try DAVServer(name: "Controlled", root: URL(string: text)!, account: "fixture")
}

private func client() -> DAVClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DAVTestProtocol.self]
    return DAVClient(configuration: configuration)
}

private func xml(_ body: String) -> Data {
    Data("""
    <?xml version="1.0" encoding="utf-8"?>
    <D:multistatus xmlns:D="DAV:" xmlns:Z="urn:fixture">\(body)</D:multistatus>
    """.utf8)
}

private func href(_ value: String, display: String? = nil, collection: Bool = false,
                  size: String? = nil, status: Int = 200) -> String {
    """
    <D:response><D:href>\(value)</D:href><D:propstat><D:prop>\
    \(display.map { "<D:displayname>\($0)</D:displayname>" } ?? "")\
    \(collection ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/>")\
    \(size.map { "<D:getcontentlength>\($0)</D:getcontentlength>" } ?? "")\
    </D:prop><D:status>HTTP/1.1 \(status) \(status == 200 ? "OK" : "Not Found")</D:status></D:propstat></D:response>
    """
}

private func isError(_ error: Error, _ expected: DAVError) -> Bool {
    switch (error, expected) {
    case (DAVError.invalidServer, DAVError.invalidServer),
         (DAVError.unauthorized, DAVError.unauthorized),
         (DAVError.invalidResponse, DAVError.invalidResponse),
         (DAVError.tooLarge, DAVError.tooLarge),
         (DAVError.transport, DAVError.transport),
         (DAVError.credentials, DAVError.credentials):
        return true
    default:
        return false
    }
}

private func parserTests() throws {
    let root = URL(string: "https://origin.dav.test/dav/")!
    let encoded = "Folder%20%26%20%E2%9C%93"
    let document = xml([
        href("/dav/", collection: true),
        href("/dav/item10.mp4", size: "10"),
        href("/dav/item2.mp4", size: "2"),
        href("/dav/item1.mp4", size: "1"),
        href("/dav/\(encoded)", display: "Ignored &amp; unsafe display name", collection: true),
        href("/dav/missing.mp4", size: "99", status: 404)
    ].joined())
    let entries = try DAVParser.parse(document, directory: root, root: root)
    try expect(entries.map(\.name) == ["Folder & ✓", "item1.mp4", "item2.mp4", "item10.mp4"], "natural sort entities and bounds")
    try expect(entries.first?.url.absoluteString == "https://origin.dav.test/dav/\(encoded)/", "encoded path preservation")
    try expect(entries.first?.isDirectory == true, "collection")
    try expect(entries.dropFirst().allSatisfy { $0.playable && !$0.isDirectory }, "playable files")
    try expect(entries.map(\.size) == [nil, 1, 2, 10], "sizes and failed propstat")

    for unsafe in [
        "/dav/../escape.mp4", "/outside.mp4", "https://other.dav.test/dav/foreign.mp4",
        "https://origin.dav.test:444/dav/foreign-port.mp4", "/dav/encoded%2Fseparator.mp4"
    ] {
        do {
            _ = try DAVParser.parse(xml(href(unsafe)), directory: root, root: root)
            throw DAVTestFailure(label: "unsafe href accepted")
        } catch let error as DAVTestFailure { throw error } catch {
            try expect(isError(error, .invalidResponse), "unsafe href rejection")
        }
    }

    let explicit = try DAVParser.parse(xml(href("https://origin.dav.test:443/dav/default.mp4")),
                                      directory: root, root: root)
    try expect(explicit.map(\.name) == ["default.mp4"], "explicit default port")

    let alternateNamespace = Data("""
    <x:multistatus xmlns:x="DAV:"><x:response><x:href>/dav/item2.mp4</x:href>
    <x:propstat><x:prop><x:resourcetype/><x:getcontentlength>2</x:getcontentlength></x:prop>
    <x:status>HTTP/1.1 200 OK</x:status></x:propstat></x:response></x:multistatus>
    """.utf8)
    try expect(try DAVParser.parse(alternateNamespace, directory: root, root: root).count == 1, "namespace prefix independence")
    let mixedProperties = """
    <D:response><D:href>/dav/mixed.mp4</D:href>
    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype><D:getcontentlength>999</D:getcontentlength></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>
    <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>7</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
    </D:response>
    """
    let mixed = try DAVParser.parse(xml(mixedProperties), directory: root, root: root)
    try expect(mixed.count == 1 && mixed[0].size == 7 && !mixed[0].isDirectory, "207 propstat selection")
    do {
        _ = try DAVParser.parse(Data("not xml".utf8), directory: root, root: root)
        throw DAVTestFailure(label: "malformed XML accepted")
    } catch let error as DAVTestFailure { throw error } catch {
        try expect(isError(error, .invalidResponse), "malformed XML rejected")
    }
}

private func validationTests() throws {
    try expect(try server().root.absoluteString == "https://origin.dav.test/dav/", "root normalization")
    for value in [
        "http://origin.dav.test/dav", "https://user:pw@origin.dav.test/dav",
        "https://origin.dav.test/dav?x=1", "https://origin.dav.test/dav#fragment",
        "https://origin.dav.test", "not a URL"
    ] {
        do {
            _ = try server(value)
            if value != "https://origin.dav.test" { throw DAVTestFailure(label: "invalid server accepted") }
        } catch let error as DAVTestFailure { throw error } catch {}
    }
}

private func transportTests() async throws {
    let controlled = client()
    let fixtureServer = try server()
    DAVTestProtocol.reset()
    DAVTestProtocol.fixture = xml([
        href("/dav/", collection: true),
        href("/dav/item2.mp4", size: "2"),
        href("/dav/item1.mp4", size: "1")
    ].joined())
    let entries = try await controlled.list(server: fixtureServer, directory: fixtureServer.root, authorization: "Basic controlled")
    try expect(entries.map(\.name) == ["item1.mp4", "item2.mp4"], "list sorting")
    guard let propfind = DAVTestProtocol.requests.first else { throw DAVTestFailure(label: "missing PROPFIND") }
    try expect(propfind.method == "PROPFIND" && propfind.depth == "1", "PROPFIND method depth")
    try expect(propfind.authorization == "Basic controlled", "list authorization")

    let redirectServer = try server("https://origin.dav.test/")
    for (path, expected) in [("/unauthorized", DAVError.unauthorized), ("/missing", DAVError.transport),
                             ("/failure", DAVError.transport), ("/not-multistatus", DAVError.transport),
                             ("/too-large", DAVError.tooLarge)] {
        do {
            _ = try await controlled.list(server: redirectServer, directory: URL(string: "https://origin.dav.test\(path)")!, authorization: nil)
            throw DAVTestFailure(label: "status accepted \(path)")
        } catch let error as DAVTestFailure { throw error } catch {
            try expect(isError(error, expected), "status mapping \(path)")
        }
    }

    DAVTestProtocol.reset()
    _ = try await controlled.list(server: redirectServer, directory: URL(string: "https://origin.dav.test/redirect")!, authorization: "Basic controlled")
    try expect(DAVTestProtocol.requests.contains { $0.url == fixtureServer.root && $0.method == "PROPFIND" && $0.authorization == "Basic controlled" }, "same origin redirect")
    DAVTestProtocol.reset()
    do {
        _ = try await controlled.list(server: redirectServer, directory: URL(string: "https://origin.dav.test/redirect-other")!, authorization: "Basic controlled")
        throw DAVTestFailure(label: "cross origin redirect accepted")
    } catch let error as DAVTestFailure { throw error } catch {
        try expect(isError(error, .invalidResponse), "cross origin redirect rejected")
    }
    try expect(DAVTestProtocol.requests.allSatisfy { $0.url.host == "origin.dav.test" }, "cross origin redirect not followed")

    DAVTestProtocol.reset()
    let stalled = Task {
        try await controlled.list(server: redirectServer, directory: URL(string: "https://origin.dav.test/stall")!, authorization: nil)
    }
    try expect(await DAVTestProtocol.waitForRequest(path: "/stall"), "stall request")
    stalled.cancel()
    do {
        _ = try await stalled.value
        throw DAVTestFailure(label: "cancellation ignored")
    } catch is DAVTestFailure { throw DAVTestFailure(label: "cancellation ignored") } catch {}
}

private func storeTests() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let token = UUID().uuidString
    var disposable: SecKeychain?
    let passphrase = UUID().uuidString
    let status = SecKeychainCreate(directory.appendingPathComponent("isolated.keychain").path,
                                   UInt32(passphrase.utf8.count), passphrase, false, nil, &disposable)
    guard status == errSecSuccess, let disposable else { throw DAVTestFailure(label: "isolated keychain") }
    defer { SecKeychainDelete(disposable) }
    let store = DAVStore(
        metadataURL: directory.appendingPathComponent("servers.json"),
        keychainServicePrefix: "Duvel.DAVTests.\(token).",
        testKeychain: disposable
    )
    let value = try server()
    print("STAGE: dav synthetic keychain")
    fflush(stdout)
    try await store.save(value, password: "controlled-password")
    try expect(try await store.servers().contains(value), "save server")
    try expect(try await store.authorization(for: value) == "Basic Zml4dHVyZTpjb250cm9sbGVkLXBhc3N3b3Jk", "in-memory authorization")
    let other = try DAVServer(id: value.id, name: value.name, root: URL(string: "https://other.dav.test/")!, account: value.account)
    do {
        try await store.save(other, password: nil)
        throw DAVTestFailure(label: "cross origin edit accepted")
    } catch DAVError.credentials {}
    try expect(try await store.authorization(for: other) == nil, "cross origin credential isolation")
    try await store.save(value, password: nil)
    try expect(try await store.servers() == [value], "save without replacing password")
    try await store.remove(value)
    try expect(try await store.servers().isEmpty, "remove server")
    try expect(try await store.authorization(for: value) == nil, "remove credentials")

    let shared = try DAVServer(name: "Shared", root: value.root, account: value.account)
    try await store.save(value, password: "shared-password")
    try await store.save(shared, password: nil)
    try await store.remove(value)
    try expect(try await store.authorization(for: shared) != nil, "shared identity survives removal")
    try await store.remove(shared)
    try expect(try await store.authorization(for: shared) == nil, "last shared identity removes credentials")

    try await store.save(value, password: "old-password")
    let moved = try DAVServer(id: value.id, name: value.name,
                              root: URL(string: "https://moved.dav.test/")!, account: value.account)
    await store.failNextCredentialDeletion()
    do {
        try await store.save(moved, password: "new-password")
        throw DAVTestFailure(label: "failed save cleanup accepted")
    } catch DAVError.credentials {}
    try expect(try await store.servers() == [moved], "save persists before deferred cleanup")
    try expect(try await store.authorization(for: value) != nil, "failed save cleanup retains old credential")
    let reopenedForSave = DAVStore(
        metadataURL: directory.appendingPathComponent("servers.json"),
        keychainServicePrefix: "Duvel.DAVTests.\(token).",
        testKeychain: disposable
    )
    try await reopenedForSave.save(moved, password: nil)
    try expect(try await reopenedForSave.authorization(for: value) == nil, "save retries persisted cleanup")
    try await reopenedForSave.remove(moved)

    try await reopenedForSave.save(value, password: "remove-password")
    await reopenedForSave.failNextCredentialDeletion()
    do {
        try await reopenedForSave.remove(value)
        throw DAVTestFailure(label: "failed remove cleanup accepted")
    } catch DAVError.credentials {}
    try expect(try await reopenedForSave.servers().isEmpty, "remove persists before deferred cleanup")
    try expect(try await reopenedForSave.authorization(for: value) != nil, "failed remove cleanup retains credential")
    let reopenedForRemove = DAVStore(
        metadataURL: directory.appendingPathComponent("servers.json"),
        keychainServicePrefix: "Duvel.DAVTests.\(token).",
        testKeychain: disposable
    )
    try await reopenedForRemove.remove(value)
    try expect(try await reopenedForRemove.authorization(for: value) == nil, "remove retries persisted cleanup")

    let blockedParent = directory.appendingPathComponent("blocked-parent")
    try Data().write(to: blockedParent)
    let blockedStore = DAVStore(
        metadataURL: blockedParent.appendingPathComponent("servers.json"),
        keychainServicePrefix: "Duvel.DAVTests.\(token).Blocked.",
        testKeychain: disposable
    )
    let unsaved = try server("https://unsaved.dav.test/")
    do {
        try await blockedStore.save(unsaved, password: "orphaned-password")
        throw DAVTestFailure(label: "unwritable metadata accepted")
    } catch DAVError.transport {}
    try expect(try await blockedStore.authorization(for: unsaved) == nil, "failed save rolls back new credential")
}

func runDAVControlledTests() async throws {
    try validationTests()
    try parserTests()
    print("STAGE: dav protocol")
    fflush(stdout)
    try await transportTests()
    try await storeTests()
}
