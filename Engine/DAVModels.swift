import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct DAVServer: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var root: URL
    var account: String

    init(id: UUID = UUID(), name: String, root: URL, account: String) throws {
        guard HTTPSOrigin(root) != nil, !account.contains(":"), !account.contains(where: \.isNewline),
              var components = URLComponents(url: root.absoluteURL, resolvingAgainstBaseURL: true),
              components.query == nil,
              components.fragment == nil,
              components.user == nil,
              components.password == nil
        else { throw DAVError.invalidServer }

        do {
            let path = try DAVPath.normalized(components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath)
            components.percentEncodedPath = path.hasSuffix("/") ? path : path + "/"
        } catch {
            throw DAVError.invalidServer
        }
        guard let normalizedRoot = components.url, HTTPSOrigin(normalizedRoot) != nil else {
            throw DAVError.invalidServer
        }

        self.id = id
        self.name = name
        self.root = normalizedRoot
        self.account = account
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, root, account
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: values.decode(UUID.self, forKey: .id),
            name: values.decode(String.self, forKey: .name),
            root: values.decode(URL.self, forKey: .root),
            account: values.decode(String.self, forKey: .account)
        )
    }
}

struct DAVEntry: Identifiable, Hashable, Sendable {
    var id: URL { url }
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: Int64?

    private static let videoExtensions: Set<String> = [
        "3g2", "3gp", "avi", "flv", "m2ts", "m4v", "mkv", "mov", "mp4",
        "mpeg", "mpg", "mts", "ogm", "ogv", "rm", "rmvb", "ts", "vob", "webm", "wmv"
    ]

    var playable: Bool {
        !isDirectory && Self.videoExtensions.contains(url.pathExtension.lowercased())
    }
}

enum DAVError: Error, LocalizedError {
    case invalidServer
    case unauthorized
    case invalidResponse
    case tooLarge
    case transport
    case credentials

    var errorDescription: String? {
        switch self {
        case .invalidServer: "Enter a valid HTTPS server address."
        case .unauthorized: "The server rejected the supplied credentials."
        case .invalidResponse: "The server returned an invalid WebDAV response."
        case .tooLarge: "The server response was too large."
        case .transport: "The server could not be reached."
        case .credentials: "The saved credentials are unavailable."
        }
    }
}

enum DAVParser {
    static func parse(_ data: Data, directory: URL, root: URL) throws -> [DAVEntry] {
        let normalizedRoot = try DAVPath.normalizedDirectory(root)
        let normalizedDirectory = try DAVPath.normalizedDirectory(directory)
        guard HTTPSOrigin(normalizedRoot) == HTTPSOrigin(normalizedDirectory),
              contains(normalizedDirectory, root: normalizedRoot)
        else { throw DAVError.invalidResponse }

        let delegate = MultistatusParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), !delegate.failure, delegate.sawMultistatus else { throw DAVError.invalidResponse }

        var entries: [URL: DAVEntry] = [:]
        for response in delegate.responses {
            let candidate = try DAVPath.resolve(response.href, relativeTo: normalizedDirectory)
            guard HTTPSOrigin(candidate) == HTTPSOrigin(normalizedRoot),
                  contains(candidate, root: normalizedRoot)
            else { throw DAVError.invalidResponse }

            if DAVPath.sameLocation(candidate, normalizedDirectory) { continue }
            guard directChild(candidate, of: normalizedDirectory, root: normalizedRoot) else {
                throw DAVError.invalidResponse
            }
            if let status = response.status, !DAVPath.successful(status) { continue }

            let successfulProperties = response.propstats.filter { DAVPath.successful($0.status) }
            guard !successfulProperties.isEmpty else { continue }
            let isDirectory = successfulProperties.contains { $0.isDirectory }
            let size = successfulProperties.compactMap(\.size).first

            var components = URLComponents(url: candidate, resolvingAgainstBaseURL: false)
            let hadTrailingSlash = components?.percentEncodedPath.hasSuffix("/") ?? false
            guard isDirectory || !hadTrailingSlash else { throw DAVError.invalidResponse }
            if isDirectory && !hadTrailingSlash { components?.percentEncodedPath += "/" }
            guard let url = components?.url else { throw DAVError.invalidResponse }
            let name = try DAVPath.name(of: url)

            let entry = DAVEntry(url: url, name: name, isDirectory: isDirectory, size: size)
            if entries[url] == nil { entries[url] = entry }
        }

        return entries.values.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            let order = $0.name.localizedStandardCompare($1.name)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.url.absoluteString < $1.url.absoluteString
        }
    }

    /// Returns whether `candidate` is the root itself or a path beneath it on the same HTTPS origin.
    /// Query items, fragments, credentials, encoded separators, and traversal segments are rejected.
    static func contains(_ candidate: URL, root: URL) -> Bool {
        guard let candidate = try? DAVPath.normalizedURL(candidate),
              let root = try? DAVPath.normalizedDirectory(root),
              HTTPSOrigin(candidate) == HTTPSOrigin(root),
              let path = URLComponents(url: candidate, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let rootPath = URLComponents(url: root, resolvingAgainstBaseURL: false)?.percentEncodedPath
        else { return false }
        return DAVPath.isPath(path, equalToOrBelow: rootPath)
    }

    /// Returns whether `candidate` is exactly one path component below `directory`.
    static func directChild(_ candidate: URL, of directory: URL, root: URL) -> Bool {
        guard contains(directory, root: root),
              contains(candidate, root: root),
              let candidate = try? DAVPath.normalizedURL(candidate),
              let directory = try? DAVPath.normalizedDirectory(directory),
              HTTPSOrigin(candidate) == HTTPSOrigin(directory),
              let path = URLComponents(url: candidate, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let directoryPath = URLComponents(url: directory, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              path.hasPrefix(directoryPath)
        else { return false }

        var remainder = path.dropFirst(directoryPath.count)
        if remainder.hasSuffix("/") { remainder = remainder.dropLast() }
        return !remainder.isEmpty && !remainder.contains("/")
    }
}

private enum DAVPath {
    static func normalizedDirectory(_ url: URL) throws -> URL {
        var components = try componentsForURL(url)
        let path = try normalized(components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath)
        components.percentEncodedPath = path.hasSuffix("/") ? path : path + "/"
        guard let result = components.url else { throw DAVError.invalidResponse }
        return result
    }

    static func normalizedURL(_ url: URL) throws -> URL {
        var components = try componentsForURL(url)
        components.percentEncodedPath = try normalized(components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath)
        guard let result = components.url else { throw DAVError.invalidResponse }
        return result
    }

    static func resolve(_ href: String, relativeTo directory: URL) throws -> URL {
        let href = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !href.isEmpty, !href.contains("\\"),
              var hrefComponents = URLComponents(string: href),
              hrefComponents.query == nil,
              hrefComponents.fragment == nil,
              hrefComponents.user == nil,
              hrefComponents.password == nil,
              hrefComponents.scheme == nil || hrefComponents.scheme?.lowercased() == "https"
        else { throw DAVError.invalidResponse }

        // Validate before resolving: URL resolution deliberately erases ".." segments.
        let rawPath = hrefComponents.percentEncodedPath
        _ = try normalized(rawPath.hasPrefix("/") ? rawPath : "/" + rawPath)
        guard let resolved = hrefComponents.url(relativeTo: directory)?.absoluteURL else {
            throw DAVError.invalidResponse
        }
        hrefComponents = try componentsForURL(resolved)
        hrefComponents.percentEncodedPath = try normalized(hrefComponents.percentEncodedPath)
        guard let result = hrefComponents.url else { throw DAVError.invalidResponse }
        return result
    }

    static func name(of url: URL) throws -> String {
        let path = try componentsForURL(url).percentEncodedPath
        var end = path.endIndex
        if path.hasSuffix("/") { end = path.index(before: end) }
        let start = path[..<end].lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
        let segment = String(path[start..<end])
        guard !segment.isEmpty,
              let decoded = segment.removingPercentEncoding,
              decoded != ".", decoded != "..",
              !decoded.contains("/"), !decoded.contains("\\"),
              !decoded.unicodeScalars.contains(where: { $0.value == 0 })
        else { throw DAVError.invalidResponse }
        return decoded
    }

    static func sameLocation(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhs = try? normalizedURL(lhs), let rhs = try? normalizedURL(rhs),
              HTTPSOrigin(lhs) == HTTPSOrigin(rhs),
              var left = URLComponents(url: lhs, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              var right = URLComponents(url: rhs, resolvingAgainstBaseURL: false)?.percentEncodedPath
        else { return false }
        if left.count > 1 && left.hasSuffix("/") { left.removeLast() }
        if right.count > 1 && right.hasSuffix("/") { right.removeLast() }
        return left == right
    }

    static func isPath(_ path: String, equalToOrBelow root: String) -> Bool {
        if path.hasPrefix(root) { return true }
        let rootWithoutSlash = root.hasSuffix("/") ? String(root.dropLast()) : root
        return path == rootWithoutSlash
    }

    static func successful(_ status: String) -> Bool {
        let fields = status.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count >= 2,
              fields[0].uppercased().hasPrefix("HTTP/"),
              let code = Int(fields[1])
        else { return false }
        return (200..<300).contains(code)
    }

    static func normalized(_ path: String) throws -> String {
        guard path.hasPrefix("/"), !path.contains("\\") else { throw DAVError.invalidResponse }
        let hasTrailingSlash = path.hasSuffix("/")
        var content = Substring(path.dropFirst())
        if hasTrailingSlash { content = content.dropLast() }
        let rawSegments = content.isEmpty ? [] : content.split(separator: "/", omittingEmptySubsequences: false)
        guard rawSegments.allSatisfy({ !$0.isEmpty }) else { throw DAVError.invalidResponse }

        var result = "/"
        for rawSegment in rawSegments {
            let segment = String(rawSegment)
            guard let decoded = segment.removingPercentEncoding,
                  decoded != ".", decoded != "..",
                  !decoded.contains("/"), !decoded.contains("\\"),
                  !decoded.unicodeScalars.contains(where: { $0.value == 0 })
            else { throw DAVError.invalidResponse }
            result += try normalizeSegment(segment)
            result += "/"
        }
        if !hasTrailingSlash && !rawSegments.isEmpty { result.removeLast() }
        return result
    }

    private static func normalizeSegment(_ segment: String) throws -> String {
        let bytes = Array(segment.utf8)
        var output: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count,
                      let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2])
                else { throw DAVError.invalidResponse }
                let value = high << 4 | low
                if isUnreserved(value) {
                    output.append(value)
                } else {
                    output.append(contentsOf: Array(String(format: "%%%02X", value).utf8))
                }
                index += 3
            } else {
                output.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func componentsForURL(_ url: URL) throws -> URLComponents {
        guard let components = URLComponents(url: url.absoluteURL, resolvingAgainstBaseURL: true),
              HTTPSOrigin(url) != nil,
              components.query == nil,
              components.fragment == nil,
              components.user == nil,
              components.password == nil
        else { throw DAVError.invalidResponse }
        return components
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ||
            byte == 45 || byte == 46 || byte == 95 || byte == 126
    }
}

private final class MultistatusParser: NSObject, XMLParserDelegate {
    struct Properties {
        var status = ""
        var isDirectory = false
        var size: Int64?
    }

    struct Response {
        var href = ""
        var status: String?
        var propstats: [Properties] = []
    }

    private enum TextField {
        case href
        case status
        case length
    }

    private struct Element {
        let name: String
        let namespace: String?
    }

    var responses: [Response] = []
    var failure = false
    var sawMultistatus = false
    private var stack: [Element] = []
    private var response: Response?
    private var properties: Properties?
    private var textField: TextField?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        stack.append(Element(name: elementName, namespace: namespaceURI))
        guard namespaceURI == "DAV:" else { return }
        switch elementName {
        case "multistatus" where stack.count == 1:
            sawMultistatus = true
        case "response" where stack.dropLast().last?.name == "multistatus":
            response = Response()
        case "propstat" where stack.dropLast().last?.name == "response":
            if response != nil { properties = Properties() }
        case "href" where stack.dropLast().last?.name == "response":
            begin(.href)
        case "status" where stack.dropLast().last?.name == "response" || stack.dropLast().last?.name == "propstat":
            begin(.status)
        case "getcontentlength" where stack.dropLast().last?.name == "prop":
            begin(.length)
        case "collection" where isDAVPath(["prop", "resourcetype", "collection"]):
            properties?.isDirectory = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if textField != nil { text += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if textField != nil { text += String(decoding: CDATABlock, as: UTF8.self) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        defer { stack.removeLast() }
        guard namespaceURI == "DAV:" else { return }
        switch elementName {
        case "href" where textField == .href:
            response?.href = finishedText()
        case "status" where textField == .status:
            let value = finishedText()
            if properties != nil { properties?.status = value } else { response?.status = value }
        case "getcontentlength" where textField == .length:
            let value = finishedText()
            properties?.size = Int64(value).flatMap { $0 >= 0 ? $0 : nil }
        case "propstat" where properties != nil:
            if let properties { response?.propstats.append(properties) }
            properties = nil
        case "response" where response != nil:
            if let response { responses.append(response) }
            response = nil
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        failure = true
    }

    func parser(_ parser: XMLParser, validationErrorOccurred validationError: Error) {
        failure = true
    }

    func parser(_ parser: XMLParser, foundSkippedEntityWithName name: String) {
        rejectDTD(parser)
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        rejectDTD(parser)
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        rejectDTD(parser)
    }

    func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?, notationName: String?) {
        rejectDTD(parser)
    }

    func parser(_ parser: XMLParser, foundNotationDeclarationWithName name: String, publicID: String?, systemID: String?) {
        rejectDTD(parser)
    }

    func parser(_ parser: XMLParser, foundElementDeclarationWithName name: String, model: String) {
        rejectDTD(parser)
    }

    func parser(_ parser: XMLParser, foundAttributeDeclarationWithName attributeName: String, forElement elementName: String, type: String?, defaultValue: String?) {
        rejectDTD(parser)
    }

    private func begin(_ field: TextField) {
        textField = field
        text = ""
    }

    private func finishedText() -> String {
        defer { textField = nil; text = "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isDAVPath(_ names: [String]) -> Bool {
        stack.suffix(names.count).map(\.name) == names && stack.suffix(names.count).allSatisfy { $0.namespace == "DAV:" }
    }

    private func rejectDTD(_ parser: XMLParser) {
        failure = true
        parser.abortParsing()
    }
}
