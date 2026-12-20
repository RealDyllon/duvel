import Foundation
import Security

actor DAVStore {
    private struct CredentialIdentity: Hashable {
        let origin: String
        let account: String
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
    init(metadataURL: URL, keychainServicePrefix: String, testKeychain: SecKeychain? = nil) {
        self.testKeychain = testKeychain
        self.metadataURL = metadataURL
        self.keychainServicePrefix = keychainServicePrefix
    }
#endif

    func servers() throws -> [DAVServer] {
        try loadServers()
    }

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

        var servers = try loadServers()
        let previous = servers.first(where: { $0.id == server.id })
        let oldIdentity = previous.flatMap(identity(for:))
        let newIdentity = identity(for: server)

        if let newIdentity {
            if let password, !password.isEmpty {
                try writePassword(Data(password.utf8), for: newIdentity)
            } else if previous != nil, oldIdentity != newIdentity,
                      try readPassword(for: newIdentity) == nil {
                throw DAVError.credentials
            }
        }

        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
        } else {
            servers.append(server)
        }
        try writeServers(servers)

        if let oldIdentity, oldIdentity != newIdentity,
           !servers.contains(where: { identity(for: $0) == oldIdentity }) {
            try deletePassword(for: oldIdentity)
        }
    }

    func remove(_ server: DAVServer) throws {
        var servers = try loadServers()
        guard let index = servers.firstIndex(where: { $0.id == server.id }) else {
            return
        }

        let removedIdentity = identity(for: servers[index])
        servers.remove(at: index)
        try writeServers(servers)

        if let removedIdentity,
           !servers.contains(where: { identity(for: $0) == removedIdentity }) {
            try deletePassword(for: removedIdentity)
        }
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

    private func loadServers() throws -> [DAVServer] {
        guard FileManager.default.fileExists(atPath: metadataURL.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: metadataURL)
            return try JSONDecoder().decode([DAVServer].self, from: data).map {
                try DAVServer(id: $0.id, name: $0.name, root: $0.root, account: $0.account)
            }
        } catch {
            throw DAVError.invalidResponse
        }
    }

    private func writeServers(_ servers: [DAVServer]) throws {
        do {
            let directory = metadataURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(servers)
            try data.write(to: metadataURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: metadataURL.path
            )
        } catch {
            throw DAVError.transport
        }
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
        let status = SecItemDelete(scopedQuery(for: identity) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DAVError.credentials
        }
    }
}
