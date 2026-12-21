import Combine
import Foundation

struct RecentMedia: Codable, Hashable, Identifiable, Sendable {
    static let minimumResumePosition = 15.0

    let url: URL
    let playedAt: Date
    let resumePosition: Double?
    let davServerID: UUID?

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

    init?(url: URL, playedAt: Date = .now, resumePosition: Double? = nil, davServerID: UUID? = nil) {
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
        self.resumePosition = resumePosition.flatMap {
            $0.isFinite && $0 >= Self.minimumResumePosition ? $0 : nil
        }
        self.davServerID = url.isFileURL ? nil : davServerID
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
            items = stored.compactMap {
                RecentMedia(
                    url: $0.url,
                    playedAt: $0.playedAt,
                    resumePosition: $0.resumePosition,
                    davServerID: $0.davServerID
                )
            }
        } else {
            items = []
        }
    }

    func willOpen() {
        homeRequested = false
    }

    func resumePosition(for url: URL) -> Double? {
        guard let recent = RecentMedia(url: url) else { return nil }
        return items.first { $0.id == recent.id }?.resumePosition
    }

    func record(_ url: URL, davServerID: UUID? = nil) {
        let existing = items.first { $0.id == RecentMedia(url: url)?.id }
        guard let recent = RecentMedia(
            url: url,
            resumePosition: existing?.resumePosition,
            davServerID: davServerID
        ) else { return }
        items.removeAll { $0.id == recent.id }
        items.insert(recent, at: 0)
        if items.count > limit { items.removeLast(items.count - limit) }
        save()
    }

    func showHome() {
        homeRequested = true
    }

    func saveResume(for url: URL, position: Double, duration: Double) {
        guard position.isFinite, duration.isFinite, duration > 0,
              let key = RecentMedia(url: url)?.id,
              let index = items.firstIndex(where: { $0.id == key }) else { return }
        let item = items[index]
        let endMargin = max(RecentMedia.minimumResumePosition, min(60, duration * 0.05))
        let resumable = position >= RecentMedia.minimumResumePosition && position < duration - endMargin
        let position = resumable ? (position * 10).rounded() / 10 : nil
        guard item.resumePosition != position else { return }
        guard let updated = RecentMedia(
            url: item.url,
            playedAt: item.playedAt,
            resumePosition: position,
            davServerID: item.davServerID
        ) else { return }
        items[index] = updated
        save()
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
