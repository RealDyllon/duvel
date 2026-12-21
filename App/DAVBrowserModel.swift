import Foundation
import Combine

protocol DAVServerStoring {
    func servers() async throws -> [DAVServer]
    func save(_ server: DAVServer, password: String?) async throws
    func remove(_ server: DAVServer) async throws
    func authorization(for server: DAVServer) async throws -> String?
}

protocol DAVDirectoryListing {
    func list(server: DAVServer, directory: URL, authorization: String?) async throws -> [DAVEntry]
}

extension DAVStore: DAVServerStoring {}
extension DAVClient: DAVDirectoryListing {}

@MainActor
final class DAVBrowserModel: ObservableObject {
    @Published private(set) var servers: [DAVServer] = []
    @Published private(set) var currentServer: DAVServer?
    @Published private(set) var currentDirectory: URL?
    @Published private(set) var entries: [DAVEntry] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var needsAccountRepair = false
    @Published var search = ""

    var filteredEntries: [DAVEntry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool {
        guard let server = currentServer, let directory = currentDirectory else { return false }
        return directory != server.root
    }

    private let player: Player
    private let store: DAVServerStoring
    private let client: DAVDirectoryListing
    private let willOpen: () -> Void
    private var backStack: [URL] = []
    private var forwardStack: [URL] = []
    private var navigationTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var navigationGeneration = 0
    private var playbackGeneration = 0
    private var serverGeneration = 0

    init(
        player: Player,
        store: DAVServerStoring = DAVStore(),
        client: DAVDirectoryListing = DAVClient(),
        willOpen: @escaping () -> Void = {}
    ) {
        self.player = player
        self.store = store
        self.client = client
        self.willOpen = willOpen
        Task { [weak self] in
            await self?.loadServers()
        }
    }

    func load() async {
        await loadServers()
    }

    func selectServer(_ server: DAVServer) {
        cancel()
        errorMessage = nil
        needsAccountRepair = false
        currentServer = server
        currentDirectory = server.root
        entries = []
        search = ""
        backStack.removeAll()
        forwardStack.removeAll()
        requestDirectory(server.root, server: server, history: .reset)
    }

    func navigate(to directory: URL) {
        guard let server = currentServer,
              let currentDirectory,
              contains(directory, root: server.root),
              directory != currentDirectory
        else { return }
        requestDirectory(directory, server: server, history: .push(previous: currentDirectory))
    }

    func goBack() {
        guard let server = currentServer,
              let currentDirectory,
              let directory = backStack.last
        else { return }
        requestDirectory(
            directory,
            server: server,
            history: .back(previous: currentDirectory)
        )
    }

    func goForward() {
        guard let server = currentServer,
              let currentDirectory,
              let directory = forwardStack.last
        else { return }
        requestDirectory(
            directory,
            server: server,
            history: .forward(previous: currentDirectory)
        )
    }

    func goUp() {
        guard let server = currentServer,
              let directory = currentDirectory,
              directory != server.root
        else { return }
        let parent = directory.deletingLastPathComponent()
        navigate(to: contains(parent, root: server.root) ? parent : server.root)
    }

    func goRoot() {
        guard let server = currentServer else { return }
        navigate(to: server.root)
    }

    func refresh() {
        guard let server = currentServer, let directory = currentDirectory else { return }
        requestDirectory(directory, server: server, history: .unchanged)
    }

    func cancel() {
        navigationGeneration &+= 1
        navigationTask?.cancel()
        navigationTask = nil
        isLoading = false
        playbackGeneration &+= 1
        playbackTask?.cancel()
        playbackTask = nil
    }

    func open(_ entry: DAVEntry) {
        if entry.isDirectory {
            navigate(to: entry.url)
        } else {
            play(entry)
        }
    }


    func saveServer(_ server: DAVServer, password: String?) async throws {
        do {
            let wasCurrent = currentServer?.id == server.id
            let rootChanged = wasCurrent && currentServer?.root != server.root
            try await store.save(server, password: password)
            await loadServers()
            guard wasCurrent else {
                selectServer(server)
                return
            }
            if rootChanged {
                if let updated = servers.first(where: { $0.id == server.id }) {
                    selectServer(updated)
                }
            } else {
                refresh()
            }
        } catch {
            errorMessage = Self.message(for: error)
            throw error
        }
    }

    func removeServer(_ server: DAVServer) async throws {
        do {
            try await store.remove(server)
            if currentServer?.id == server.id {
                cancel()
                currentServer = nil
                currentDirectory = nil
                entries = []
                backStack.removeAll()
                forwardStack.removeAll()
                needsAccountRepair = false
            }
            await loadServers()
        } catch {
            errorMessage = Self.message(for: error)
            throw error
        }
    }

    func repairAccount(server: DAVServer, account: String, password: String?) async throws {
        do {
            let repaired = try DAVServer(
                id: server.id,
                name: server.name,
                root: server.root,
                account: account
            )
            try await store.save(repaired, password: password)
            await loadServers()
            if currentServer?.id == server.id {
                needsAccountRepair = false
                refresh()
            }
        } catch {
            errorMessage = Self.message(for: error)
            throw error
        }
    }

    private enum HistoryChange {
        case reset
        case unchanged
        case push(previous: URL)
        case back(previous: URL)
        case forward(previous: URL)
    }

    private func requestDirectory(
        _ directory: URL,
        server: DAVServer,
        history: HistoryChange
    ) {
        navigationGeneration &+= 1
        let generation = navigationGeneration
        navigationTask?.cancel()
        isLoading = true
        errorMessage = nil
        navigationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let authorization = try await self.store.authorization(for: server)
                try Task.checkCancellation()
                let result = try await self.client.list(
                    server: server,
                    directory: directory,
                    authorization: authorization
                )
                try Task.checkCancellation()
                guard generation == self.navigationGeneration else { return }
                self.apply(history, to: directory)
                self.currentServer = server
                self.currentDirectory = directory
                self.entries = result
                self.isLoading = false
                self.needsAccountRepair = false
                self.navigationTask = nil
            } catch {
                guard generation == self.navigationGeneration else { return }
                self.isLoading = false
                self.navigationTask = nil
                guard !Self.isCancellation(error) else { return }
                self.errorMessage = Self.message(for: error)
                if let davError = error as? DAVError, case .unauthorized = davError {
                    self.needsAccountRepair = true
                }
            }
        }
    }

    private func apply(_ change: HistoryChange, to directory: URL) {
        switch change {
        case .reset:
            backStack.removeAll()
            forwardStack.removeAll()
        case .unchanged:
            break
        case .push(let previous):
            backStack.append(previous)
            forwardStack.removeAll()
        case .back(let previous):
            if !backStack.isEmpty { backStack.removeLast() }
            forwardStack.append(previous)
        case .forward(let previous):
            if !forwardStack.isEmpty { forwardStack.removeLast() }
            backStack.append(previous)
        }
    }

    private func play(_ entry: DAVEntry) {
        guard !entry.isDirectory,
              entry.playable,
              let server = currentServer,
              contains(entry.url, root: server.root)
        else { return }

        let following = entries
            .drop(while: { $0.url != entry.url })
            .dropFirst()
            .filter { !$0.isDirectory && $0.playable }
        let queue = [entry] + following

        playbackGeneration &+= 1
        let generation = playbackGeneration
        playbackTask?.cancel()
        errorMessage = nil
        willOpen()
        playbackTask = Task { [weak self] in
            guard let self else { return }
            do {
                let authorization = try await self.store.authorization(for: server)
                try Task.checkCancellation()
                guard generation == self.playbackGeneration,
                      self.currentServer?.id == server.id
                else { return }

                let resources = queue.map {
                    MediaResource(url: $0.url, authorization: authorization, davServerID: server.id)
                }
                self.player.openRemoteQueue(resources)
                self.playbackTask = nil
            } catch {
                guard generation == self.playbackGeneration else { return }
                self.playbackTask = nil
                guard !Self.isCancellation(error) else { return }
                self.errorMessage = Self.message(for: error)
                if let davError = error as? DAVError, case .unauthorized = davError {
                    self.needsAccountRepair = true
                }
            }
        }
    }

    private func loadServers() async {
        serverGeneration &+= 1
        let generation = serverGeneration
        do {
            let result = try await store.servers()
            guard generation == serverGeneration else { return }
            servers = result
            if let selected = currentServer {
                currentServer = result.first(where: { $0.id == selected.id })
                if currentServer == nil {
                    cancel()
                    currentDirectory = nil
                    entries = []
                    backStack.removeAll()
                    forwardStack.removeAll()
                }
            }
            errorMessage = nil
        } catch {
            guard generation == serverGeneration else { return }
            errorMessage = Self.message(for: error)
        }
    }

    private func contains(_ url: URL, root: URL) -> Bool {
        DAVParser.contains(url, root: root)
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        return (error as? URLError)?.code == .cancelled
    }

    private static func message(for error: Error) -> String {
        guard let davError = error as? DAVError else {
            return "The WebDAV operation could not be completed."
        }
        switch davError {
        case .invalidServer:
            return "Enter a valid HTTPS WebDAV server address and account."
        case .unauthorized:
            return "The server rejected the account credentials. Repair the account and try again."
        case .invalidResponse:
            return "The server returned an invalid WebDAV response."
        case .tooLarge:
            return "The server response was too large to read safely."
        case .transport:
            return "The WebDAV server could not be reached."
        case .credentials:
            return "The account credentials could not be accessed."
        }
    }
}
