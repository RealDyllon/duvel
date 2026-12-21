import Foundation
import Security

actor DAVStore {
    private struct CredentialIdentity: Codable, Hashable {
        let origin: String
        let account: String
    }

    private struct StoredState: Codable {
        var servers: [DAVServer]
        var pendingCredentialCleanup: [CredentialIdentity]
    }

    private let metadataURL: URL
    private let keychainServicePrefix: String

    init() {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        metadataURL = applicationSupport
            .appendingPathComponent("Duvel", isDirectory: true)
            .appendingPathComponent("WebDAVServers.json", isDirectory: false)
        keychainServicePrefix = "com.duvel.webdav."
    }

#if DAV_SMOKE
    private var testKeychain: SecKeychain?
    private var shouldFailNextCredentialDeletion = false
    init(metadataURL: URL, keychainServicePrefix: String, testKeychain: SecKeychain? = nil) {
        self.testKeychain = testKeychain
        self.metadataURL = metadataURL
        self.keychainServicePrefix = keychainServicePrefix
    }
#endif

    func servers() throws -> [DAVServer] {
        try loadState().servers
    }

#if DAV_SMOKE
    func failNextCredentialDeletion() {
        shouldFailNextCredentialDeletion = true
    }
#endif

    /// A nil or empty password preserves only a credential with exactly the same
    /// origin and account. Changed identities require a destination credential
    /// or a new password.
    /// An empty account denotes an anonymous server and never has a credential.
    func save(_ server: DAVServer, password: String?) throws {
        let server = try DAVServer(
            id: server.id,
            name: server.name,
            root: server.root,
            account: server.account
        )
        if server.account.isEmpty, let password, !password.isEmpty {
            throw DAVError.invalidServer
        }

        var state = try loadState()
        let previous = state.servers.first(where: { $0.id == server.id })
        let oldIdentity = previous.flatMap(identity(for:))
        let newIdentity = identity(for: server)
        var wrotePassword = false
        var passwordToRestore: Data?

        if let newIdentity {
            if let password, !password.isEmpty {
                passwordToRestore = try readPassword(for: newIdentity)
                try writePassword(Data(password.utf8), for: newIdentity)
                wrotePassword = true
            } else if previous != nil, oldIdentity != newIdentity,
                      try readPassword(for: newIdentity) == nil {
                throw DAVError.credentials
            }
        }

        if let index = state.servers.firstIndex(where: { $0.id == server.id }) {
            state.servers[index] = server
        } else {
            state.servers.append(server)
        }
        if let oldIdentity, oldIdentity != newIdentity,
           !state.servers.contains(where: { identity(for: $0) == oldIdentity }),
           !state.pendingCredentialCleanup.contains(oldIdentity) {
            state.pendingCredentialCleanup.append(oldIdentity)
        }
        do {
            try writeState(state)
        } catch {
            if wrotePassword, let newIdentity {
                if let passwordToRestore {
                    try? writePassword(passwordToRestore, for: newIdentity)
                } else {
                    try? deletePassword(for: newIdentity)
                }
            }
            throw error
        }
        try cleanUpCredentials(in: &state)
    }

    func remove(_ server: DAVServer) throws {
        var state = try loadState()
        guard let index = state.servers.firstIndex(where: { $0.id == server.id }) else {
            try cleanUpCredentials(in: &state)
            return
        }

        let removedIdentity = identity(for: state.servers[index])
        state.servers.remove(at: index)
        if let removedIdentity,
           !state.servers.contains(where: { identity(for: $0) == removedIdentity }),
           !state.pendingCredentialCleanup.contains(removedIdentity) {
            state.pendingCredentialCleanup.append(removedIdentity)
        }
        try writeState(state)
        try cleanUpCredentials(in: &state)
    }

    func authorization(for server: DAVServer) throws -> String? {
        guard let identity = identity(for: server),
              let password = try readPassword(for: identity)
        else { return nil }

        var credential = Data(server.account.utf8)
        credential.append(0x3a)
        credential.append(password)
        return "Basic " + credential.base64EncodedString()
    }

    private func loadState() throws -> StoredState {
        guard FileManager.default.fileExists(atPath: metadataURL.path) else {
            return StoredState(servers: [], pendingCredentialCleanup: [])
        }
        do {
            let data = try Data(contentsOf: metadataURL)
            let decoder = JSONDecoder()
            if var state = try? decoder.decode(StoredState.self, from: data) {
                state.servers = try state.servers.map {
                    try DAVServer(id: $0.id, name: $0.name, root: $0.root, account: $0.account)
                }
                return state
            }
            let servers = try decoder.decode([DAVServer].self, from: data).map {
                try DAVServer(id: $0.id, name: $0.name, root: $0.root, account: $0.account)
            }
            return StoredState(servers: servers, pendingCredentialCleanup: [])
        } catch {
            throw DAVError.invalidResponse
        }
    }

    private func writeState(_ state: StoredState) throws {
        do {
            let directory = metadataURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(state)
            try data.write(to: metadataURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: metadataURL.path
            )
        } catch {
            throw DAVError.transport
        }
    }

    private func cleanUpCredentials(in state: inout StoredState) throws {
        guard !state.pendingCredentialCleanup.isEmpty else { return }
        let referenced = Set(state.servers.compactMap { identity(for: $0) })
        for identity in state.pendingCredentialCleanup where !referenced.contains(identity) {
            try deletePassword(for: identity)
        }
        state.pendingCredentialCleanup.removeAll()
        try writeState(state)
    }

    private func identity(for server: DAVServer) -> CredentialIdentity? {
        guard !server.account.isEmpty,
              let host = server.root.host?.lowercased(),
              !host.isEmpty
        else { return nil }

        let port = server.root.port ?? 443
        return CredentialIdentity(
            origin: "https://\(host):\(port)",
            account: server.account
        )
    }

    private func keychainQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private func scopedQuery(for identity: CredentialIdentity) -> [String: Any] {
        var query = keychainQuery(
            service: "\(keychainServicePrefix)\(identity.origin)",
            account: identity.account
        )
        #if DAV_SMOKE
        if let testKeychain { query[kSecMatchSearchList as String] = [testKeychain] }
        #endif
        return query
    }

    private func readPassword(for identity: CredentialIdentity) throws -> Data? {
        var query = scopedQuery(for: identity)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let password = result as? Data else {
            throw DAVError.credentials
        }
        return password
    }

    private func writePassword(_ password: Data, for identity: CredentialIdentity) throws {
        let query = scopedQuery(for: identity)
        let status = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: password] as CFDictionary
        )
        if status == errSecSuccess {
            return
        }
        guard status == errSecItemNotFound else {
            throw DAVError.credentials
        }

        var item = query
        #if DAV_SMOKE
        if let testKeychain {
            item.removeValue(forKey: kSecMatchSearchList as String)
            item[kSecUseKeychain as String] = testKeychain
        }
        #endif
        item[kSecValueData as String] = password
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw DAVError.credentials
        }
    }

    private func deletePassword(for identity: CredentialIdentity) throws {
        #if DAV_SMOKE
        if shouldFailNextCredentialDeletion {
            shouldFailNextCredentialDeletion = false
            throw DAVError.credentials
        }
        #endif
        let status = SecItemDelete(scopedQuery(for: identity) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DAVError.credentials
        }
    }
}
