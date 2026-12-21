import Foundation

/// A synchronous, bounded view over an HTTP response for mpv's stream callbacks.
/// Delegate callbacks and callers are serialized with one condition; neither uses the main thread.
final class HTTPReader {
    private enum ResponseKind {
        case sequential
        case ranged(remaining: Int64, finalOffset: Int64)
        case unsatisfied
    }

    private let resource: MediaResource
    private let configuration: URLSessionConfiguration
    private let condition = NSCondition()
    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "duvel.http-reader"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private var delegateProxy: HTTPReaderDelegate?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var redirectCount = 0

    private var buffer = Data()
    private var bufferStart = 0
    private let bufferCapacity = 256 * 1024
    private var position: Int64 = 0
    private var requestedOffset: Int64 = 0

    private var responseReceived = false
    private var responseKind: ResponseKind?
    private var totalSize: Int64?
    private var seekable = false
    private var endOfStream = false
    private var failed = false
    private var cancelled = false

    init(_ resource: MediaResource) {
        self.resource = resource
        self.configuration = URLSessionConfiguration.ephemeral
    }

    /// Configuration injection keeps URLProtocol tests independent of the network.
    init(_ resource: MediaResource, configuration: URLSessionConfiguration) {
        self.resource = resource
        self.configuration = configuration.copy() as! URLSessionConfiguration
    }

    deinit {
        condition.lock()
        task?.cancel()
        session?.invalidateAndCancel()
        condition.unlock()
    }

    func read(_ destination: UnsafeMutableRawPointer, count: Int) -> Int64 {
        guard count >= 0 else { return -1 }
        if count == 0 { return 0 }

        condition.lock()
        defer { condition.unlock() }

        while availableBytes == 0 {
            if cancelled || failed { return -1 }
            if endOfStream { return 0 }
            if task == nil {
                startRequestLocked(resetRedirects: true)
                if failed { return -1 }
            }
            condition.wait()
        }

        let amount = min(count, availableBytes)
        let range = bufferStart..<(bufferStart + amount)
        buffer.copyBytes(to: destination.assumingMemoryBound(to: UInt8.self), from: range)
        bufferStart += amount
        position += Int64(amount)
        compactBufferLocked()
        condition.broadcast()
        return Int64(amount)
    }

    func seek(_ offset: Int64) -> Int64 {
        guard offset >= 0 else { return -1 }

        condition.lock()
        defer { condition.unlock() }

        if cancelled || failed { return -1 }
        if offset == position { return offset }
        if responseReceived && !seekable { return -1 }

        position = offset
        buffer.removeAll(keepingCapacity: true)
        bufferStart = 0
        endOfStream = false
        responseReceived = false
        responseKind = nil
        task?.cancel()
        task = nil
        startRequestLocked(resetRedirects: true)
        condition.broadcast()
        return failed ? -1 : offset
    }

    func size() -> Int64 {
        condition.lock()
        defer { condition.unlock() }

        if cancelled || failed { return -1 }
        if let totalSize { return totalSize }

        if !responseReceived && !endOfStream {
            if task == nil {
                startRequestLocked(resetRedirects: true)
            }
            while !responseReceived && !endOfStream && !failed && !cancelled {
                condition.wait()
            }
        }

        if cancelled || failed { return -1 }
        return totalSize ?? -1
    }

    func cancel() {
        condition.lock()
        if !cancelled {
            cancelled = true
            buffer.removeAll()
            bufferStart = 0
            task?.cancel()
            task = nil
            session?.invalidateAndCancel()
            session = nil
            condition.broadcast()
        }
        condition.unlock()
    }

    private var availableBytes: Int {
        buffer.count - bufferStart
    }

    private func compactBufferLocked() {
        if bufferStart == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            bufferStart = 0
        } else if bufferStart >= 64 * 1024 {
            buffer.removeSubrange(0..<bufferStart)
            bufferStart = 0
        }
    }

    private func makeSessionLocked() -> URLSession {
        if let session { return session }

        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData

        let proxy = HTTPReaderDelegate(owner: self)
        delegateProxy = proxy
        let session = URLSession(
            configuration: configuration,
            delegate: proxy,
            delegateQueue: delegateQueue
        )
        self.session = session
        return session
    }

    private func startRequestLocked(resetRedirects: Bool) {
        guard !cancelled && !failed else { return }
        guard var request = resource.request(for: resource.url, offset: position) else {
            failLocked()
            return
        }

        if resetRedirects { redirectCount = 0 }
        requestedOffset = position
        responseReceived = false
        responseKind = nil
        endOfStream = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        let newTask = makeSessionLocked().dataTask(with: request)
        task = newTask
        newTask.resume()
    }

    private func failLocked() {
        failed = true
        buffer.removeAll()
        bufferStart = 0
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        condition.broadcast()
    }

    fileprivate func receive(
        _ response: URLResponse,
        from responseTask: URLSessionDataTask,
        completion: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        condition.lock()
        guard responseTask === task, !cancelled && !failed else {
            condition.unlock()
            completion(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            failLocked()
            condition.unlock()
            completion(.cancel)
            return
        }

        if (300..<400).contains(http.statusCode) {
            // Redirection is handled separately so every target is rebuilt by MediaResource.
            condition.unlock()
            completion(.allow)
            return
        }

        var disposition: URLSession.ResponseDisposition = .allow
        switch http.statusCode {
        case 200:
            guard requestedOffset == 0 else {
                failLocked()
                disposition = .cancel
                break
            }
            // Some WebDAV servers return the full file for bytes=0- but
            // honor later byte ranges. Still require 206 for nonzero offsets.
            seekable = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes"
            responseKind = .sequential
            totalSize = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
            responseReceived = true

        case 206:
            guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                  let range = Self.contentRange(contentRange),
                  range.start == requestedOffset,
                  http.expectedContentLength < 0 || http.expectedContentLength == range.length
            else {
                failLocked()
                disposition = .cancel
                break
            }
            seekable = true
            responseKind = .ranged(remaining: range.length, finalOffset: range.end)
            totalSize = range.total
            responseReceived = true

        case 416:
            guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                  let size = Self.unsatisfiedSize(contentRange),
                  requestedOffset >= size
            else {
                failLocked()
                disposition = .cancel
                break
            }
            seekable = true
            responseKind = .unsatisfied
            totalSize = size
            responseReceived = true
            endOfStream = true

        default:
            failLocked()
            disposition = .cancel
        }

        condition.broadcast()
        condition.unlock()
        completion(disposition)
    }

    fileprivate func receive(_ data: Data, from dataTask: URLSessionDataTask) {
        condition.lock()
        defer { condition.unlock() }

        guard dataTask === task, !cancelled && !failed, responseReceived else { return }
        if endOfStream {
            if !data.isEmpty { failLocked() }
            return
        }

        var offset = 0
        while offset < data.count {
            guard dataTask === task, !cancelled && !failed else { return }

            if case .ranged(let remaining, _)? = responseKind, remaining == 0 {
                failLocked()
                return
            }

            while availableBytes == bufferCapacity && !cancelled && !failed && dataTask === task {
                condition.wait()
            }
            guard dataTask === task, !cancelled && !failed else { return }

            var amount = min(data.count - offset, bufferCapacity - availableBytes)
            if case .ranged(let remaining, _)? = responseKind {
                amount = min(amount, remaining > Int64(Int.max) ? Int.max : Int(remaining))
            }
            if amount == 0 { continue }

            let start = data.index(data.startIndex, offsetBy: offset)
            let end = data.index(start, offsetBy: amount)
            buffer.append(data[start..<end])
            offset += amount

            if case .ranged(let remaining, let finalOffset) = responseKind {
                responseKind = .ranged(remaining: remaining - Int64(amount), finalOffset: finalOffset)
            }
            condition.broadcast()
        }
    }

    fileprivate func complete(_ completedTask: URLSessionDataTask, error: Error?) {
        condition.lock()
        defer { condition.unlock() }
        guard completedTask === task else { return }

        task = nil
        if cancelled { return }
        if error != nil {
            failLocked()
            return
        }

        guard responseReceived, let responseKind else {
            failLocked()
            return
        }

        switch responseKind {
        case .ranged(let remaining, let finalOffset):
            guard remaining == 0 else {
                failLocked()
                return
            }
            if totalSize == nil { totalSize = finalOffset + 1 }
        case .sequential:
            if totalSize == nil { totalSize = position + Int64(availableBytes) }
        case .unsatisfied:
            break
        }

        endOfStream = true
        session?.finishTasksAndInvalidate()
        session = nil
        condition.broadcast()
    }

    fileprivate func redirect(
        _ redirectTask: URLSessionDataTask,
        to url: URL?,
        completion: @escaping (URLRequest?) -> Void
    ) {
        condition.lock()
        guard redirectTask === task, !cancelled && !failed else {
            condition.unlock()
            completion(nil)
            return
        }
        guard redirectCount < 8, let url,
              var request = resource.request(for: url, offset: requestedOffset)
        else {
            failLocked()
            condition.unlock()
            completion(nil)
            return
        }
        redirectCount += 1
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        condition.unlock()

        // Ignore URLSession's proposed request: it may replay headers or downgrade the target.
        completion(nil)

        condition.lock()
        defer { condition.unlock() }
        guard redirectTask === task, !cancelled && !failed else { return }
        redirectTask.cancel()
        task = nil
        let newTask = makeSessionLocked().dataTask(with: request)
        task = newTask
        newTask.resume()
    }

    private static func contentRange(_ value: String) -> (start: Int64, end: Int64, total: Int64?, length: Int64)? {
        let components = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard components.count == 2, components[0].lowercased() == "bytes" else { return nil }
        let rangeAndTotal = components[1].split(separator: "/", omittingEmptySubsequences: false)
        guard rangeAndTotal.count == 2 else { return nil }
        let offsets = rangeAndTotal[0].split(separator: "-", omittingEmptySubsequences: false)
        guard offsets.count == 2,
              let start = Int64(offsets[0]),
              let end = Int64(offsets[1]),
              start >= 0, end >= start, end < Int64.max
        else { return nil }

        let total: Int64?
        if rangeAndTotal[1] == "*" {
            total = nil
        } else {
            guard let parsedTotal = Int64(rangeAndTotal[1]), parsedTotal > end else { return nil }
            total = parsedTotal
        }
        return (start, end, total, end - start + 1)
    }

    private static func unsatisfiedSize(_ value: String) -> Int64? {
        let components = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard components.count == 2, components[0].lowercased() == "bytes" else { return nil }
        let rangeAndTotal = components[1].split(separator: "/", omittingEmptySubsequences: false)
        guard rangeAndTotal.count == 2, rangeAndTotal[0] == "*",
              let size = Int64(rangeAndTotal[1]), size >= 0
        else { return nil }
        return size
    }
}

/// URLSession retains its delegate; the weak proxy lets an abandoned reader deinitialize and cancel.
private final class HTTPReaderDelegate: NSObject, URLSessionDataDelegate {
    private weak var owner: HTTPReader?

    init(owner: HTTPReader) {
        self.owner = owner
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let owner else {
            completionHandler(.cancel)
            return
        }
        owner.receive(response, from: dataTask, completion: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        owner?.receive(data, from: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let dataTask = task as? URLSessionDataTask else { return }
        owner?.complete(dataTask, error: error)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let dataTask = task as? URLSessionDataTask else {
            completionHandler(nil)
            return
        }
        guard let owner else {
            completionHandler(nil)
            return
        }
        owner.redirect(dataTask, to: request.url, completion: completionHandler)
    }
}
