import Foundation

@MainActor
final class PlaybackActivity {
    private let beginActivity: (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol
    private let endActivity: (NSObjectProtocol) -> Void
    private var activity: NSObjectProtocol?

    private(set) var isActive = false

    init(processInfo: ProcessInfo = .processInfo) {
        beginActivity = { options, reason in
            processInfo.beginActivity(options: options, reason: reason)
        }
        endActivity = { processInfo.endActivity($0) }
    }

    init(
        beginActivity: @escaping (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol,
        endActivity: @escaping (NSObjectProtocol) -> Void
    ) {
        self.beginActivity = beginActivity
        self.endActivity = endActivity
    }

    func update(isPlaying: Bool) {
        guard isPlaying != isActive else { return }
        if isPlaying {
            activity = beginActivity(
                [.userInitiated, .idleDisplaySleepDisabled],
                "Playing media"
            )
            isActive = true
        } else {
            stop()
        }
    }

    func stop() {
        guard let activity else { return }
        self.activity = nil
        isActive = false
        endActivity(activity)
    }

    deinit {
        if let activity {
            endActivity(activity)
        }
    }
}
