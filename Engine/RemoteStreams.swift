import Foundation

private final class RemoteStreamConnection {
    weak var owner: RemoteStreams?
    let reader: HTTPReader

    init(owner: RemoteStreams, reader: HTTPReader) {
        self.owner = owner
        self.reader = reader
    }
}

final class RemoteStreams {
    private let lock = NSLock()
    private var current: (uri: String, resource: MediaResource)?
    private var connections: [ObjectIdentifier: RemoteStreamConnection] = [:]
    private var installed = false

    deinit {
        clear()
    }

    func install(on handle: OpaquePointer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !installed else { return false }

        // EngineCore owns this object until after mpv_terminate_destroy,
        // which is when mpv guarantees protocol callbacks have stopped.
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = "duvelstream".withCString { scheme in
            mpv_stream_cb_add_ro(handle, scheme, context, remoteStreamOpen)
        }
        guard status >= 0 else { return false }
        installed = true
        return true
    }

    func replace(with resource: MediaResource) -> URL {
        let uri = "duvelstream://\(UUID().uuidString.lowercased())"
        let stale = updateCurrent((uri, resource))
        for connection in stale { connection.reader.cancel() }
        return URL(string: uri)!
    }

    func clear() {
        let stale = updateCurrent(nil)
        for connection in stale { connection.reader.cancel() }
    }

    fileprivate func open(_ uri: String, info: UnsafeMutablePointer<mpv_stream_cb_info>) -> Int32 {
        lock.lock()
        let resource = current?.uri == uri ? current?.resource : nil
        lock.unlock()
        guard let resource else { return MPV_ERROR_LOADING_FAILED.rawValue }

        // Reader construction and all I/O stay outside the registry lock.
        #if DAV_SMOKE
        let reader = HTTPReader(resource, configuration: .davSmoke)
        #elseif SMOKE
        let reader = HTTPReader(resource, configuration: .playbackSmoke)
        #else
        let reader = HTTPReader(resource)
        #endif
        let connection = RemoteStreamConnection(owner: self, reader: reader)
        let identifier = ObjectIdentifier(connection)

        lock.lock()
        guard current?.uri == uri else {
            lock.unlock()
            connection.reader.cancel()
            return MPV_ERROR_LOADING_FAILED.rawValue
        }
        connections[identifier] = connection
        lock.unlock()

        let cookie = Unmanaged.passRetained(connection).toOpaque()
        info.pointee.cookie = cookie
        info.pointee.read_fn = remoteStreamRead
        info.pointee.seek_fn = remoteStreamSeek
        info.pointee.size_fn = remoteStreamSize
        info.pointee.close_fn = remoteStreamClose
        info.pointee.cancel_fn = remoteStreamCancel
        return 0
    }

    fileprivate func close(_ connection: RemoteStreamConnection) {
        lock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
        connection.reader.cancel()
    }

    private func updateCurrent(
        _ value: (uri: String, resource: MediaResource)?
    ) -> [RemoteStreamConnection] {
        lock.lock()
        current = value
        let stale = Array(connections.values)
        lock.unlock()
        return stale
    }
}

private func remoteStreamOpen(
    _ userData: UnsafeMutableRawPointer?,
    _ uri: UnsafeMutablePointer<CChar>?,
    _ info: UnsafeMutablePointer<mpv_stream_cb_info>?
) -> Int32 {
    guard let userData, let uri, let info,
          let uriString = String(validatingUTF8: uri) else {
        return MPV_ERROR_LOADING_FAILED.rawValue
    }
    let streams = Unmanaged<RemoteStreams>.fromOpaque(userData).takeUnretainedValue()
    return streams.open(uriString, info: info)
}

private func remoteStreamConnection(_ cookie: UnsafeMutableRawPointer?) -> RemoteStreamConnection? {
    guard let cookie else { return nil }
    return Unmanaged<RemoteStreamConnection>.fromOpaque(cookie).takeUnretainedValue()
}

private func remoteStreamRead(
    _ cookie: UnsafeMutableRawPointer?,
    _ buffer: UnsafeMutablePointer<CChar>?,
    _ count: UInt64
) -> Int64 {
    guard count <= UInt64(Int.max), let connection = remoteStreamConnection(cookie) else { return -1 }
    if count == 0 { return 0 }
    guard let buffer else { return -1 }
    return connection.reader.read(UnsafeMutableRawPointer(buffer), count: Int(count))
}

private func remoteStreamSeek(_ cookie: UnsafeMutableRawPointer?, _ offset: Int64) -> Int64 {
    guard let connection = remoteStreamConnection(cookie) else { return Int64(MPV_ERROR_GENERIC.rawValue) }
    let position = connection.reader.seek(offset)
    return position >= 0 ? position : Int64(MPV_ERROR_GENERIC.rawValue)
}

private func remoteStreamSize(_ cookie: UnsafeMutableRawPointer?) -> Int64 {
    guard let connection = remoteStreamConnection(cookie) else { return Int64(MPV_ERROR_GENERIC.rawValue) }
    let size = connection.reader.size()
    return size >= 0 ? size : Int64(MPV_ERROR_UNSUPPORTED.rawValue)
}

private func remoteStreamClose(_ cookie: UnsafeMutableRawPointer?) {
    guard let cookie else { return }
    let connection = Unmanaged<RemoteStreamConnection>.fromOpaque(cookie).takeRetainedValue()
    connection.owner?.close(connection)
    connection.reader.cancel()
}

private func remoteStreamCancel(_ cookie: UnsafeMutableRawPointer?) {
    remoteStreamConnection(cookie)?.reader.cancel()
}
