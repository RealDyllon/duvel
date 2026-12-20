import Foundation

struct DAVClient: Sendable {
    private static let maximumBodySize = 8 * 1024 * 1024
    private static let maximumRedirects = 5
    private static let propertyRequest = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:">
          <d:prop>
            <d:resourcetype />
            <d:displayname />
            <d:getcontentlength />
          </d:prop>
        </d:propfind>
        """.utf8)

    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.httpAdditionalHeaders = nil
        session = URLSession(
            configuration: configuration,
            delegate: DAVRedirectDelegate(),
            delegateQueue: nil
        )
    }

    func list(
        server: DAVServer,
        directory: URL,
        authorization: String?
    ) async throws -> [DAVEntry] {
        guard Self.isAllowed(directory, root: server.root) else {
            throw DAVError.invalidServer
        }
        if let authorization {
            guard authorization.hasPrefix("Basic "),
                  authorization.count > 6,
                  !authorization.contains(where: \.isNewline)
            else { throw DAVError.credentials }
        }
        try Task.checkCancellation()

        var directory = directory
        var redirectCount = 0

        while true {
            var request = URLRequest(url: directory)
            request.httpMethod = "PROPFIND"
            request.httpBody = Self.propertyRequest
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("1", forHTTPHeaderField: "Depth")
            request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue("application/xml, text/xml", forHTTPHeaderField: "Accept")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if let authorization {
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
            }

            let bytes: URLSession.AsyncBytes
            let response: URLResponse
            do {
                (bytes, response) = try await session.bytes(for: request)
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw DAVError.transport
            }

            guard let response = response as? HTTPURLResponse else {
                bytes.task.cancel()
                throw DAVError.invalidResponse
            }

            if Self.redirectStatuses.contains(response.statusCode) {
                bytes.task.cancel()
                guard redirectCount < Self.maximumRedirects,
                      let location = response.value(forHTTPHeaderField: "Location"),
                      let destination = URL(string: location, relativeTo: directory)?.absoluteURL,
                      Self.isAllowed(destination, root: server.root)
                else { throw DAVError.invalidResponse }

                directory = destination
                redirectCount += 1
                try Task.checkCancellation()
                continue
            }

            guard response.statusCode != 401, response.statusCode != 403 else {
                bytes.task.cancel()
                throw DAVError.unauthorized
            }
            guard response.statusCode == 207 else {
                bytes.task.cancel()
                throw DAVError.transport
            }
            guard response.expectedContentLength <= Self.maximumBodySize else {
                bytes.task.cancel()
                throw DAVError.tooLarge
            }

            let data: Data
            do {
                data = try await Self.collect(bytes, limit: Self.maximumBodySize)
            } catch let error as DAVError {
                bytes.task.cancel()
                throw error
            } catch let error as URLError where error.code == .cancelled {
                bytes.task.cancel()
                throw CancellationError()
            } catch {
                bytes.task.cancel()
                try Task.checkCancellation()
                throw DAVError.transport
            }

            do {
                return try DAVParser.parse(data, directory: directory, root: server.root)
            } catch let error as DAVError {
                throw error
            } catch {
                throw DAVError.invalidResponse
            }
        }
    }

    private static func collect(
        _ bytes: URLSession.AsyncBytes,
        limit: Int
    ) async throws -> Data {
        var data = Data()
        data.reserveCapacity(min(limit, 64 * 1024))
        for try await byte in bytes {
            if data.count == limit {
                throw DAVError.tooLarge
            }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    private static func isAllowed(_ url: URL, root: URL) -> Bool {
        DAVParser.contains(url, root: root)
    }

    private static let redirectStatuses: Set<Int> = [301, 302, 303, 307, 308]
}

private final class DAVRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
