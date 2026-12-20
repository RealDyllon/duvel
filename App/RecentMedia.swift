import Combine
import Foundation

struct RecentMedia: Codable, Hashable, Identifiable, Sendable {
    let url: URL
    let playedAt: Date

    var id: String { url.absoluteString }

    var title: String {
        let name = url.lastPathComponent
        return name.isEmpty ? (url.host ?? url.absoluteString) : name
    }

    var location: String {
        if url.isFileURL {
            return url.deletingLastPathComponent().path(percentEncoded: false)
        }
        return url.host(percentEncoded: false) ?? "HTTPS stream"
    }

    var isRemote: Bool { !url.isFileURL }

    init?(url: URL, playedAt: Date = .now) {
        if url.isFileURL {
            guard url.host == nil || url.host?.isEmpty == true || url.host == "localhost" else { return nil }
            self.url = url.standardizedFileURL
        } else {
            // Never turn a signed or authenticated URL into a different resource
            // just to make it suitable for history.
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.scheme?.lowercased() == "https",
                  components.user == nil,
                  components.password == nil,
                  components.query == nil,
                  components.fragment == nil,
                  components.host?.isEmpty == false,
                  MediaResource.direct(url.absoluteString) != nil
            else { return nil }
            self.url = url
        }
        self.playedAt = playedAt
    }
}

@MainActor
final class RecentMediaModel: ObservableObject {
    @Published private(set) var items: [RecentMedia]
    @Published private(set) var homeRequested = false

    private let defaults: UserDefaults?
    private let storageKey = "duvel.recent-media.v1"
    private let limit = 10

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: storageKey),
           let stored = try? JSONDecoder().decode([RecentMedia].self, from: data) {
            items = stored.compactMap { RecentMedia(url: $0.url, playedAt: $0.playedAt) }
        } else {
            items = []
        }
    }

    func willOpen() {
        homeRequested = false
    }

    func record(_ url: URL) {
        guard let recent = RecentMedia(url: url) else { return }
        items.removeAll { $0.id == recent.id }
        items.insert(recent, at: 0)
        if items.count > limit { items.removeLast(items.count - limit) }
        save()
    }

    func showHome() {
        homeRequested = true
    }

    func clear() {
        items = []
        defaults?.removeObject(forKey: storageKey)
    }

    private func save() {
        guard let defaults, let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
