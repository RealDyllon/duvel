import AVFoundation
import CoreMedia
import Foundation
import QuartzCore

func appleFormatSupported(profile: Int32, compatibility: Int32) -> Bool {
    switch profile {
    case 0, 5:
        return true
    case 8 where compatibility == 4:
        return true
    case 8 where compatibility == 1:
        if #available(macOS 27.0, *) { return true }
        return false
    default:
        return false
    }
}

private final class AppleReaderState: @unchecked Sendable {
    var reader: OpaquePointer?
    var generation: UInt64 = 0
    var timeline: UInt64 = 0
    var hasAudio = false
    var endOfStream = false
    var prerollReported = false
    var lastSampleEnd = 0.0
}

@MainActor
final class ApplePlayback {
    let layer = AVSampleBufferDisplayLayer()

    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private nonisolated let audioRenderer = AVSampleBufferAudioRenderer()
    private nonisolated let videoRenderer: AVSampleBufferVideoRenderer
    private let readerQueue = DispatchQueue(label: "duvel.apple.reader", qos: .userInitiated)
    private let state = AppleReaderState()

    private var generation: UInt64 = 0
    private var timeline: UInt64 = 0
    private var active = false
    private var readerReady = false
    private var requestedPaused = true
    private var prerollComplete = false
    private var readyDelivered = false
    private var readerEnded = false
    private var ended = false
    private(set) var duration = 0.0
    private var profile = -1
    private var outputVolume: Float = 1
    private var outputMuted = false
    private var hasAudio = false
    private(set) var audioIndex = -1
    private var fallbackPosition = 0.0
    private var lastSampleEnd = 0.0
    private var lastProgressPosition = 0.0
    private var lastProgressDate = Date.distantPast
    private var presentationStarted = Date.distantPast
    private var statusOverride: String?
    private var readyCallback: (() -> Void)?
    private var failureCallback: ((String) -> Void)?
    private var diagnosticTimer: Timer?
    private var videoStatusObservation: NSKeyValueObservation?
    private var audioStatusObservation: NSKeyValueObservation?

    init() {
        videoRenderer = layer.sampleBufferRenderer
        layer.videoGravity = .resizeAspect
        layer.preventsDisplaySleepDuringVideoPlayback = true
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        synchronizer.addRenderer(videoRenderer)
        synchronizer.addRenderer(audioRenderer)

        videoStatusObservation = videoRenderer.observe(\.status, options: [.new]) { [weak self] renderer, _ in
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                if renderer.status == .failed {
                    self.fail("Apple video renderer failed: \(Self.errorDescription(renderer.error))")
                } else {
                    self.updateDiagnostics()
                }
            }
        }
        audioStatusObservation = audioRenderer.observe(\.status, options: [.new]) { [weak self] renderer, _ in
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                if renderer.status == .failed {
                    self.fail("Apple audio renderer failed: \(Self.errorDescription(renderer.error))")
                } else {
                    self.updateDiagnostics()
                }
            }
        }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        diagnosticTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        updateDiagnostics()
    }

    deinit {
        videoRenderer.stopRequestingMediaData()
        audioRenderer.stopRequestingMediaData()
        diagnosticTimer?.invalidate()
        let state = state
        readerQueue.async {
            if let reader = state.reader {
                dv_close(reader)
                state.reader = nil
            }
        }
    }

    var position: Double {
        if ended || !active { return fallbackPosition }
        let value = synchronizer.currentTime().seconds
        guard value.isFinite else { return fallbackPosition }
        let position = max(0, value)
        if duration > 0 { return min(position, duration) }
        return position
    }

    var paused: Bool { requestedPaused }
    var hasMedia: Bool { active }
    var seekable: Bool { active && readerReady }
    var buffering: Bool { active && !prerollComplete }
    var bufferedUntil: Double? { nil }

    private(set) var diagnostics = "vo=apple | dv=n/a | audio=none | time=0.0/0.0 | status=idle"

    func open(
        _ url: URL,
        at: Double,
        paused: Bool,
        onReady: @escaping () -> Void,
        onFailure: @escaping (String) -> Void
    ) {
        guard url.isFileURL else {
            onFailure("Apple playback requires a local file.")
            return
        }
        deactivate(removeImage: true)
        generation &+= 1
        timeline &+= 1
        let generation = self.generation
        let timeline = self.timeline
        let target = sanitizedTime(at)

        active = true
        readerReady = false
        requestedPaused = paused
        audioRenderer.volume = outputVolume
        audioRenderer.isMuted = outputMuted
        readyCallback = onReady
        failureCallback = onFailure
        prerollComplete = false
        readyDelivered = false
        readerEnded = false
        ended = false
        duration = 0
        profile = -1
        hasAudio = false
        audioIndex = -1
        fallbackPosition = target
        lastSampleEnd = target
        lastProgressPosition = target
        lastProgressDate = Date()
        presentationStarted = Date()
        statusOverride = nil
        synchronizer.setRate(0, time: cmTime(target))
        updateDiagnostics()

        readerQueue.async { [state] in
            guard let reader = url.path.withCString({ dv_open($0) }) else {
                self.failOnMain(generation: generation, "Apple reader could not open this media.")
                return
            }
            let openedProfile = dv_profile(reader)
            let compatibility = dv_compatibility(reader)
            guard appleFormatSupported(profile: openedProfile, compatibility: compatibility) else {
                dv_close(reader)
                self.failOnMain(generation: generation, "Apple playback does not support this media format.")
                return
            }
            state.reader = reader
            state.generation = generation
            state.timeline = timeline
            state.hasAudio = dv_has_audio(reader)
            state.endOfStream = false
            state.prerollReported = false
            state.lastSampleEnd = target
            if target > 0, !dv_seek(reader, target) {
                self.closeAndFail(reader, generation: generation, "Apple reader could not seek this media.")
                return
            }

            let duration = dv_duration(reader)
            let profile = Int(openedProfile)
            let hasAudio = state.hasAudio
            let audioIndex = hasAudio ? Int(dv_audio_index(reader)) : -1
            DispatchQueue.main.async {
                guard self.active, self.generation == generation else { return }
                self.duration = duration.isFinite && duration > 0 ? duration : 0
                self.readerReady = true
                self.profile = profile
                self.hasAudio = hasAudio
                self.audioIndex = audioIndex
                self.updateDiagnostics()
            }
            self.startRequests(generation: generation, timeline: timeline)
        }
    }

    func seek(_ seconds: Double) {
        guard active, seconds.isFinite else { return }
        seek(to: position + seconds)
    }

    func seek(to seconds: Double) {
        guard active, seconds.isFinite else { return }
        var target = max(0, seconds)
        if duration > 0 { target = min(target, duration) }
        beginSeek(to: target, resume: !requestedPaused)
    }

    func setVolume(_ volume: Double) {
        guard volume.isFinite else { return }
        outputVolume = Float(min(1, max(0, volume)))
        audioRenderer.volume = outputVolume
    }

    func setMuted(_ muted: Bool) {
        outputMuted = muted
        audioRenderer.isMuted = muted
    }

    func togglePause() {
        guard active else { return }
        if ended {
            beginSeek(to: 0, resume: true)
            return
        }
        requestedPaused.toggle()
        if requestedPaused {
            fallbackPosition = position
            synchronizer.setRate(0, time: .invalid)
        } else {
            lastProgressPosition = position
            lastProgressDate = Date()
            synchronizer.setRate(1, time: .invalid)
        }
        updateDiagnostics()
    }

    func stop() {
        deactivate(removeImage: true)
        requestedPaused = true
        statusOverride = nil
        fallbackPosition = 0
        duration = 0
        profile = -1
        hasAudio = false
        audioIndex = -1
        updateDiagnostics()
    }

    private func beginSeek(to target: Double, resume: Bool) {
        timeline &+= 1
        let generation = self.generation
        let timeline = self.timeline
        requestedPaused = !resume
        prerollComplete = false
        readerEnded = false
        ended = false
        fallbackPosition = target
        lastSampleEnd = target
        lastProgressPosition = target
        lastProgressDate = Date()
        presentationStarted = Date()
        statusOverride = nil
        synchronizer.setRate(0, time: cmTime(target))
        updateDiagnostics()

        readerQueue.async { [state] in
            guard state.generation == generation, let reader = state.reader else { return }
            self.videoRenderer.stopRequestingMediaData()
            self.audioRenderer.stopRequestingMediaData()
            state.timeline = timeline
            self.videoRenderer.flush()
            self.audioRenderer.flush()
            guard dv_seek(reader, target) else {
                self.closeAndFail(reader, generation: generation, "Apple reader could not seek this media.")
                return
            }
            state.endOfStream = false
            state.prerollReported = false
            state.lastSampleEnd = target
            self.startRequests(generation: generation, timeline: timeline)
        }
    }

    private nonisolated func startRequests(generation: UInt64, timeline: UInt64) {
        requestVideo(generation: generation, timeline: timeline)
        if state.hasAudio {
            requestAudio(generation: generation, timeline: timeline)
        }
    }

    private nonisolated func requestVideo(generation: UInt64, timeline: UInt64) {
        videoRenderer.requestMediaDataWhenReady(on: readerQueue) { [weak self] in
            self?.pump(generation: generation, timeline: timeline)
        }
    }

    private nonisolated func requestAudio(generation: UInt64, timeline: UInt64) {
        audioRenderer.requestMediaDataWhenReady(on: readerQueue) { [weak self] in
            self?.pump(generation: generation, timeline: timeline)
        }
    }

    private nonisolated func pump(generation: UInt64, timeline: UInt64) {
        let videoRenderer = videoRenderer
        let audioRenderer = audioRenderer
        guard state.generation == generation,
              state.timeline == timeline,
              let reader = state.reader else { return }
        guard !state.endOfStream else {
            videoRenderer.stopRequestingMediaData()
            audioRenderer.stopRequestingMediaData()
            return
        }

        while videoRenderer.isReadyForMoreMediaData,
              (!state.hasAudio || audioRenderer.isReadyForMoreMediaData) {
            var output: Unmanaged<CMSampleBuffer>?
            let result = dv_next(reader, &output)
            guard result != 0 else {
                state.endOfStream = true
                videoRenderer.stopRequestingMediaData()
                audioRenderer.stopRequestingMediaData()
                let end = state.lastSampleEnd
                DispatchQueue.main.async {
                    guard self.active,
                          self.generation == generation,
                          self.timeline == timeline else { return }
                    self.readerEnded = true
                    self.lastSampleEnd = end
                }
                return
            }
            guard result > 0, let output else {
                videoRenderer.stopRequestingMediaData()
                audioRenderer.stopRequestingMediaData()
                closeAndFail(reader, generation: generation, "Apple reader or decoder failed.")
                return
            }
            let sample = output.takeRetainedValue()
            let presentation = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let sampleDuration = CMSampleBufferGetDuration(sample).seconds
            if presentation.isFinite {
                let end = presentation + (sampleDuration.isFinite && sampleDuration > 0 ? sampleDuration : 0)
                state.lastSampleEnd = max(state.lastSampleEnd, end)
            }

            switch result {
            case 1:
                videoRenderer.enqueue(sample)
                if !state.prerollReported {
                    state.prerollReported = true
                    DispatchQueue.main.async {
                        self.didPreroll(generation: generation, timeline: timeline)
                    }
                }
            case 2 where state.hasAudio:
                audioRenderer.enqueue(sample)
            default:
                videoRenderer.stopRequestingMediaData()
                audioRenderer.stopRequestingMediaData()
                closeAndFail(reader, generation: generation, "Apple reader returned an invalid sample stream.")
                return
            }

            if state.generation != generation || state.timeline != timeline || state.reader == nil {
                return
            }
            if videoRenderer.status == .failed || audioRenderer.status == .failed {
                videoRenderer.stopRequestingMediaData()
                audioRenderer.stopRequestingMediaData()
                return
            }
        }
        let videoReady = videoRenderer.isReadyForMoreMediaData
        let audioReady = audioRenderer.isReadyForMoreMediaData
        if videoReady && state.hasAudio && !audioReady {
            videoRenderer.stopRequestingMediaData()
            requestAudio(generation: generation, timeline: timeline)
        } else if audioReady && !videoReady {
            audioRenderer.stopRequestingMediaData()
            requestVideo(generation: generation, timeline: timeline)
        } else if !videoReady && (!state.hasAudio || !audioReady) {
            requestVideo(generation: generation, timeline: timeline)
            if state.hasAudio {
                requestAudio(generation: generation, timeline: timeline)
            }
        }
    }

    private func didPreroll(generation: UInt64, timeline: UInt64) {
        guard active, self.generation == generation, self.timeline == timeline else { return }
        if !prerollComplete {
            prerollComplete = true
            lastProgressPosition = position
            lastProgressDate = Date()
            synchronizer.setRate(requestedPaused ? 0 : 1, time: .invalid)
        }
        updateDiagnostics()
        deliverReadyIfPossible()
    }

    private func tick() {
        guard active else { return }
        deliverReadyIfPossible()
        guard active else { return }

        if videoRenderer.status == .failed {
            fail("Apple video renderer failed: \(Self.errorDescription(videoRenderer.error))")
            return
        }
        if audioRenderer.status == .failed {
            fail("Apple audio renderer failed: \(Self.errorDescription(audioRenderer.error))")
            return
        }

        let now = Date()
        let current = position
        if readerEnded {
            let end = playbackEnd
            if end > 0, current >= end - 0.08 {
                ended = true
                requestedPaused = true
                fallbackPosition = end
                synchronizer.setRate(0, time: cmTime(end))
                updateDiagnostics()
                return
            }
        }

        let frameVisible = layer.isReadyForDisplay &&
            (!requestedPaused || videoRenderer.displayedPixelBuffer() != nil)
        if !frameVisible, now.timeIntervalSince(presentationStarted) > 10 {
            fail("Apple video presentation stalled before displaying a frame.")
            return
        }
        if prerollComplete, !requestedPaused, !ended {
            if current > lastProgressPosition + 0.02 {
                lastProgressPosition = current
                lastProgressDate = now
            } else if now.timeIntervalSince(lastProgressDate) > 8 {
                fail("Apple media presentation stalled.")
                return
            }
        }
        updateDiagnostics()
    }

    private var playbackEnd: Double {
        if duration > 0 { return duration }
        return max(0, lastSampleEnd)
    }

    private func deliverReadyIfPossible() {
        guard active, !readyDelivered, prerollComplete, layer.isReadyForDisplay,
              videoRenderer.status == .rendering,
              !hasAudio || audioRenderer.status == .rendering else { return }
        if requestedPaused && videoRenderer.displayedPixelBuffer() == nil { return }
        readyDelivered = true
        lastProgressPosition = position
        lastProgressDate = Date()
        let callback = readyCallback
        readyCallback = nil
        callback?()
    }

    private nonisolated func closeAndFail(_ reader: OpaquePointer, generation: UInt64, _ message: String) {
        guard state.generation == generation, state.reader == reader else { return }
        dv_close(reader)
        state.reader = nil
        failOnMain(generation: generation, message)
    }

    private nonisolated func failOnMain(generation: UInt64, _ message: String) {
        DispatchQueue.main.async {
            guard self.active, self.generation == generation else { return }
            self.fail(message)
        }
    }

    private func fail(_ message: String) {
        guard active else { return }
        let callback = failureCallback
        fallbackPosition = position
        statusOverride = "failed"
        deactivate(removeImage: false)
        updateDiagnostics()
        callback?(message)
    }

    private func deactivate(removeImage: Bool) {
        generation &+= 1
        active = false
        readerReady = false
        prerollComplete = false
        readerEnded = false
        ended = false
        readyCallback = nil
        failureCallback = nil
        synchronizer.setRate(0, time: .invalid)
        videoRenderer.stopRequestingMediaData()
        audioRenderer.stopRequestingMediaData()

        let state = state
        readerQueue.async {
            state.generation = 0
            if let reader = state.reader {
                dv_close(reader)
                state.reader = nil
            }
            if removeImage {
                self.videoRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            } else {
                self.videoRenderer.flush()
            }
            self.audioRenderer.flush()
        }
    }

    private func updateDiagnostics() {
        let profileText = profile >= 0 ? String(profile) : "n/a"
        let audio: String
        if !hasAudio {
            audio = "none"
        } else {
            audio = rendererStatus(audioRenderer.status)
        }
        let status = statusOverride ?? presentationStatus
        diagnostics = "vo=apple | dv=\(profileText) | audio=\(audio) | " +
            "time=\(Self.decimal(position))/\(Self.decimal(playbackEnd)) | status=\(status)"
    }

    private var presentationStatus: String {
        if !active { return "idle" }
        if ended { return "ended" }
        if videoRenderer.status == .failed || audioRenderer.status == .failed { return "failed" }
        if layer.isReadyForDisplay, videoRenderer.status == .rendering,
           !hasAudio || audioRenderer.status == .rendering,
           !requestedPaused || videoRenderer.displayedPixelBuffer() != nil { return "rendering" }
        return "preroll"
    }

    private func rendererStatus(_ status: AVQueuedSampleBufferRenderingStatus) -> String {
        switch status {
        case .unknown: return "unknown"
        case .rendering: return "rendering"
        case .failed: return "failed"
        @unknown default: return "unknown"
        }
    }

    private func sanitizedTime(_ value: Double) -> Double {
        value.isFinite && value > 0 ? value : 0
    }

    private func cmTime(_ value: Double) -> CMTime {
        CMTime(seconds: sanitizedTime(value), preferredTimescale: 600)
    }

    private static func decimal(_ value: Double) -> String {
        String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), max(0, value))
    }

    private static func errorDescription(_ error: Error?) -> String {
        error?.localizedDescription ?? "unknown AVFoundation error"
    }
}
