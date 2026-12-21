import Combine
import Foundation

@MainActor
final class PlaybackResumeModel {
    private struct Session {
        let openID: UInt64
        let url: URL
        var position = 0.0
        var duration = 0.0
        var seekable = false
        var hasMedia = false
        var recorded = false
        var restorePosition: Double?
        var restoreRequested = false
        var restoreRequestedAt: Date?
        var restoreSettled = false
        var lastSave = Date.distantPast
    }

    private let player: Player
    private let recents: RecentMediaModel
    private var session: Session?
    private var timer: Timer?
    private var cancellables: Set<AnyCancellable> = []

    init(player: Player, recents: RecentMediaModel) {
        self.player = player
        self.recents = recents

        player.$openID.sink { [weak self] openID in
            self?.openChanged(openID)
        }.store(in: &cancellables)
        player.$paused.sink { [weak self] paused in
            self?.tick(force: paused)
        }.store(in: &cancellables)
        player.$seekable.combineLatest(player.$hasMedia).sink { [weak self] _ in
            DispatchQueue.main.async { self?.tick() }
        }.store(in: &cancellables)
        player.$duration.sink { [weak self] duration in
            if duration > 0 {
                DispatchQueue.main.async { self?.tick() }
            }
        }.store(in: &cancellables)
        player.$userSeekID.dropFirst().sink { [weak self] _ in
            self?.userSeeked()
        }.store(in: &cancellables)

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func saveNow() {
        tick(force: true, allowRestore: false)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        cancellables.removeAll()
        session = nil
    }

    private func openChanged(_ openID: UInt64) {
        captureSession()
        saveSession(force: true)
        session = nil
        guard let url = player.mediaURL else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.player.openID == openID, self.player.mediaURL == url else { return }
            let position = self.recents.resumePosition(for: url)
            self.session = Session(
                openID: openID,
                url: url,
                restorePosition: position,
                restoreSettled: position == nil
            )
            self.tick()
        }
    }

    private func tick(force: Bool = false, allowRestore: Bool = true) {
        guard var current = session,
              current.openID == player.openID,
              current.url == player.mediaURL else { return }
        captureSession()
        guard let captured = session else { return }
        current = captured

        if current.hasMedia, !current.recorded {
            recents.record(current.url, davServerID: player.mediaDAVServerID)
            current.recorded = true
            session = current
        }
        if allowRestore { attemptRestoreIfNeeded() }
        saveSession(force: force)
    }

    private func attemptRestoreIfNeeded() {
        guard var current = session,
              current.openID == player.openID,
              current.url == player.mediaURL,
              !current.restoreRequested,
              let target = current.restorePosition else { return }
        guard current.hasMedia, current.seekable,
              current.duration.isFinite, current.duration > 0 else { return }

        current.restoreRequested = true
        current.restoreRequestedAt = .now
        let endMargin = max(RecentMedia.minimumResumePosition, min(60, current.duration * 0.05))
        guard target >= RecentMedia.minimumResumePosition,
              target < current.duration - endMargin else {
            current.restoreSettled = true
            session = current
            recents.saveResume(for: current.url, position: target, duration: current.duration)
            return
        }
        session = current
        player.seek(to: target, restoringResume: true)
    }

    private func saveSession(force: Bool = false) {
        guard var current = session,
              current.hasMedia, current.seekable,
              current.position.isFinite, current.duration.isFinite,
              current.duration > 0 else { return }

        if let target = current.restorePosition, !current.restoreSettled {
            guard current.restoreRequested else { return }
            let reachedTarget = abs(current.position - target) <= 2 || current.position > target
            let restoreTimedOut = current.restoreRequestedAt.map {
                Date.now.timeIntervalSince($0) >= 2
            } ?? true
            guard reachedTarget || restoreTimedOut else { return }
            current.restoreSettled = true
        }

        let now = Date.now
        guard force || now.timeIntervalSince(current.lastSave) >= 5 else { return }
        current.lastSave = now
        session = current
        recents.saveResume(for: current.url, position: current.position, duration: current.duration)
    }

    private func userSeeked() {
        guard var current = session,
              current.restorePosition != nil,
              !current.restoreSettled else { return }
        current.restoreRequested = true
        current.restoreSettled = true
        session = current
    }

    private func captureSession() {
        guard var current = session else { return }
        current.position = player.position
        current.duration = player.duration
        current.seekable = player.seekable
        current.hasMedia = player.hasMedia
        session = current
    }
}
