import Foundation

struct HTTPSOrigin: Hashable, Sendable {
    private let host: String
    private let port: Int

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              !url.absoluteString.contains("\\"),
              let host = url.host?.lowercased(),
              !host.isEmpty,
              !host.hasPrefix("."),
              !host.contains(".."),
              url.port.map({ (1...65535).contains($0) }) ?? true
        else { return nil }

        self.host = host
        self.port = url.port ?? 443
    }
}

struct MediaResource: Sendable {
    let url: URL
    let authorization: String?
    let davServerID: UUID?

    static func direct(_ text: String) -> MediaResource? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("\\"),
              let url = URL(string: text, encodingInvalidCharacters: false),
              HTTPSOrigin(url) != nil,
              url.fragment == nil
        else { return nil }

        return MediaResource(url: url)
    }

    init(url: URL, authorization: String? = nil, davServerID: UUID? = nil) {
        self.url = url
        self.authorization = authorization
        self.davServerID = davServerID
    }

    func request(for target: URL, offset: Int64) -> URLRequest? {
        guard offset >= 0,
              target.fragment == nil,
              let targetOrigin = HTTPSOrigin(target)
        else { return nil }

        var request = URLRequest(url: target)
        request.httpMethod = "GET"
        request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        if let authorization,
           authorization.hasPrefix("Basic "),
           authorization.count > 6,
           HTTPSOrigin(url) == targetOrigin {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }

        return request
    }
}
