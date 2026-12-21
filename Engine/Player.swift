import Foundation
import Combine

enum PictureMode: String, CaseIterable {
    case sdr, hdr10, dolbyVision, automatic, apple
}

struct SubtitleStyle: Codable, Equatable, Sendable {
    enum Font: String, Codable, CaseIterable {
        case automatic = "Default", helvetica = "Helvetica Neue", avenir = "Avenir Next"
        case georgia = "Georgia", menlo = "Menlo"
    }

    enum TextColor: String, Codable, CaseIterable {
        case white = "White", yellow = "Yellow", cyan = "Cyan"

        var hex: String {
            switch self {
            case .white: "#FFFFFF"
            case .yellow: "#FFFF00"
            case .cyan: "#00FFFF"
            }
        }
    }

    enum Background: String, Codable, CaseIterable {
        case none = "None", translucent = "Translucent Black", black = "Solid Black"
    }

    var size = 100
    var font = Font.automatic
    var bold = false
    var color = TextColor.white
    var background = Background.none

    var properties: [(String, String)] {
        // Scaling alone can preserve authored ASS styles and positioning.
        let override = font != .automatic || bold || color != .white || background != .none
        let boxed = background != .none
        return [
            ("sub-scale", String(Double(size) / 100)),
            ("sub-ass-override", override ? "force" : "scale"),
            ("sub-font", font == .automatic ? "sans-serif" : font.rawValue),
            ("sub-bold", bold ? "yes" : "no"),
            ("sub-color", color.hex),
            ("sub-border-style", boxed ? "background-box" : "outline-and-shadow"),
            ("sub-back-color", background == .black ? "#FF000000" : "#AF000000"),
            ("sub-shadow-offset", boxed ? "4" : "0")
        ]
    }

    private static let key = "subtitleStyle"

    static func load() -> Self {
        guard let data = UserDefaults.standard.data(forKey: key),
              let style = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return style
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}

struct PlaybackTrack: Identifiable, Equatable, Sendable {
    let id: Int
    let title: String
    let language: String?
    let codec: String?

    var channels: Int64 = 0
    var bitrate: Int64 = 0
    var profile: String = ""
    var isDefault = false
    var forced = false
    var commentary = false

    static func preferred(_ tracks: [PlaybackTrack], subtitles: Bool,
                          languages: [String] = Locale.preferredLanguages) -> PlaybackTrack? {
        // Match the same normalized language names used by the menu, including
        // ISO 639-2 aliases such as fra/fre and regional system tags like fr-CA.
        let locale = Locale(identifier: "en")
        let names = languages.compactMap { locale.localizedString(forLanguageCode: $0) }
        let primary = tracks.filter { !$0.commentary && !$0.title.localizedCaseInsensitiveContains("commentary") }
        let available = primary.isEmpty ? tracks : primary
        let match = names.first { name in available.contains { $0.language == name } }
        if subtitles && match == nil { return nil }
        let language = match ?? (available.first(where: \.isDefault) ?? available.first)?.language
        return available.filter { $0.language == language }.max {
            $0.rank(subtitles: subtitles).lexicographicallyPrecedes($1.rank(subtitles: subtitles))
        }
    }

    private func rank(subtitles: Bool) -> [Int64] {
        let codec = codec?.lowercased() ?? ""
        let quality: Int64
        if subtitles {
            switch codec {
            case "subrip", "srt": quality = 3
            case "webvtt", "mov_text", "text": quality = 2
            case "ass", "ssa": quality = 1
            default: quality = 0
            }
            return [forced ? 0 : 1, quality, isDefault ? 1 : 0]
        }
        let details = (profile + " " + title).lowercased()
        switch codec {
        case "truehd", "flac", "alac", "mlp": quality = 4
        case "dts": quality = details.contains("dts-hd ma") ? 4 : 3
        case "eac3": quality = 3
        case "ac3", "aac", "opus", "vorbis": quality = 2
        default: quality = codec.hasPrefix("pcm_") ? 4 : 1
        }
        return [channels, quality, details.contains("atmos") ? 1 : 0, bitrate, isDefault ? 1 : 0]
    }

    var menuTitle: String {
        let name = language ?? title
        guard let codec, !codec.isEmpty, codec.lowercased() != "unknown" else {
            return name == title ? name : "\(name) — \(title)"
        }
        let format: String
        switch codec.lowercased() {
        case "subrip": format = "SRT"
        case "hdmv_pgs_subtitle": format = "PGS"
        case "dvd_subtitle": format = "VobSub"
        case "mov_text": format = "TX3G"
        default: format = codec.uppercased()
        }
        let label = "\(name) [\(format)]"
        let detail = title.lowercased()
        let generic = [name, "\(name) subtitles", "\(name) \(format)", label, format]
        return generic.contains(where: { $0.lowercased() == detail }) ? label : "\(label) — \(title)"
    }
}

private enum CoreUpdate {
    case diagnostics(String)
    case position(Double)
    case paused(Bool)
    case duration(Double)
    case seekable(Bool)
    case media(Bool)
    case loading(Bool)
    case buffering(Bool)
    case bufferedUntil(Double?)
    case volume(Double)
    case muted(Bool)
    case needsMPVTracks(URL)
    case tracks(URL, [PlaybackTrack], [PlaybackTrack], Int?, Int?)
    case endOfFile(UInt64)
    case error(String?)
    case shutdown
}

private enum CoreEvent {
    case startFile(Int64)
    case endFile(Int64, mpv_end_file_reason, Int32)
    case fileLoaded
    case playbackRestart
    case presentation
    case pause(Bool?)
    case buffering
    case transport
    case tracks
    case endOfFile
    case commandReply(UInt64, Int32)
    case shutdown
}

private struct AppliedPicture: Equatable {
    let transfer: String
    let primaries: String
    let hint: String
    let comparisonFilter: Bool
}

private struct CoreHandoff {
    let position: Double
    let paused: Bool
}

private struct NativeProbe {
    let profile: Int32
    let compatibility: Int32
}

private final class EngineCore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "duvel.mpv.core", qos: .userInitiated)
    private let lock = NSLock()
    private var stopped = false
    private var handle: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private var onUpdate: (CoreUpdate) -> Void
    private let remoteStreams = RemoteStreams()

    private var generation: UInt64 = 0
    private var nextRequestID: UInt64 = 1
    private var loadRequests: [UInt64: UInt64] = [:]
    private var currentURL: URL?
    private var sourceURL: URL?
    private var currentRemote = false
    private var audioTracks: [PlaybackTrack] = []
    private var subtitleTracks: [PlaybackTrack] = []
    private var selectedAudioID: Int?
    private var selectedSubtitleID: Int?
    private var appleTrackDefaults = false
    private var appleNativeAudioIndex: Int?
    private var activeEntry: Int64?
    private var staleEntries: Set<Int64> = []
    private var mode: PictureMode = .automatic
    private var preferInitialDV = true
    private var hdrDisplay = false
    private var appliedPicture: AppliedPicture?
    private var hardwareEnabled = true
    private var pauseIntent = false
    private var paused = false
    private var hasActiveFile = false
    private var presented = false
    private var reportedEndOfFile = false
    private var pendingSeekTarget: Double?
    private var pendingAppleRestore: CoreHandoff?
    private var lastAppleHandoff: CoreHandoff?
    private var shuttingDown = false

    init(surface: OpaquePointer, hdr: Bool = false, onUpdate: @escaping (CoreUpdate) -> Void) {
        self.onUpdate = onUpdate
        self.hdrDisplay = hdr
        queue.async { self.start(surface: surface) }
    }

    func open(_ url: URL, request: UInt64) {
        queue.async {
            self.playbackRequest = request
            self.load(url)
        }
    }

    #if SMOKE
    func trackOutput() -> (audioPTS: Double?, subtitle: String?) {
        queue.sync {
            guard let handle else { return (nil, nil) }
            return (double(handle, "audio-pts"), string(handle, "sub-text"))
        }
    }
    #endif

    func applySubtitleStyle(_ style: SubtitleStyle) {
        queue.async {
            guard let handle = self.handle else { return }
            for (name, value) in style.properties {
                self.setProperty(handle, name, value)
            }
        }
    }

    func selectAudio(_ id: Int) {
        queue.async {
            guard let handle = self.handle, self.hasActiveFile,
                  self.audioTracks.contains(where: { $0.id == id }) else { return }
            self.switchTrack(handle, property: "aid", id: id)
        }
    }

    func selectSubtitle(_ id: Int?) {
        queue.async {
            guard let handle = self.handle, self.hasActiveFile else { return }
            if let id {
                guard self.subtitleTracks.contains(where: { $0.id == id }) else { return }
            }
            self.switchTrack(handle, property: "sid", id: id)
        }
    }

    private func switchTrack(_ handle: OpaquePointer, property: String, id: Int?) {
        let position = lastAppleHandoff?.position ?? observedPosition(handle)
        let status = setProperty(handle, property, id.map(String.init) ?? "no")
        guard status >= 0 else {
            update(.error("Unable to switch tracks: \(errorDescription(status))."))
            refreshTracks(nativeDefaults: appleTrackDefaults)
            return
        }
        // Read-ahead can leave the newly enabled stream without packets at
        // the playhead. Re-prime it there, including a cue already in progress.
        if id != nil, let position, boolean(handle, "seekable") == true {
            let result = seekAbsolute(handle, position)
            if result < 0 {
                update(.error("Unable to resync playback: \(errorDescription(result))."))
            }
        }
        refreshTracks(nativeDefaults: appleTrackDefaults)
    }

    private var playbackRequest: UInt64 = 0

    func openRemote(_ resource: MediaResource, request: UInt64) {
        queue.async {
            self.playbackRequest = request
            self.load(resource.url, remoteResource: resource)
        }
    }

    func togglePause() {
        queue.async {
            guard let handle = self.handle, self.hasActiveFile else { return }
            if self.boolean(handle, "eof-reached") == true {
                _ = withArguments(["seek", "0", "absolute"]) { mpv_command(handle, $0) }
                self.pendingSeekTarget = 0
                self.setPauseIntent(false)
            } else {
                self.setPauseIntent(!self.pauseIntent)
            }
        }
    }

    func seek(_ seconds: Double) {
        queue.async {
            guard let handle = self.handle, self.hasActiveFile, seconds.isFinite else { return }
            let current = self.pendingSeekTarget ?? self.lastAppleHandoff?.position ?? self.observedPosition(handle) ?? 0
            self.performSeek(to: current + seconds, reportPosition: true)
        }
    }

    func seek(to seconds: Double, reportPosition: Bool = true) {
        queue.async {
            self.performSeek(to: seconds, reportPosition: reportPosition)
        }
    }

    private func performSeek(to seconds: Double, reportPosition: Bool) {
        guard let handle, hasActiveFile, seconds.isFinite,
              boolean(handle, "seekable") != false else { return }
        var target = max(0, seconds)
        if let duration = duration(handle) { target = min(target, duration) }
        let wasPaused = paused
        guard seekAbsolute(handle, target) >= 0 else { return }
        pendingSeekTarget = target
        // Exact seeks must not alter pause intent, including network demuxers and EOF.
        pauseIntent = wasPaused
        setProperty(handle, "pause", wasPaused)
        paused = wasPaused
        if lastAppleHandoff != nil {
            lastAppleHandoff = CoreHandoff(position: target, paused: wasPaused)
        }
        if reportPosition { update(.position(target)) }
        update(.paused(wasPaused))
        refreshDiagnostics()
    }

    func setVolume(_ volume: Double) {
        queue.async {
            guard let handle = self.handle, volume.isFinite else { return }
            let value = min(1, max(0, volume))
            self.setProperty(handle, "volume", String(value * 100))
            self.update(.volume(value))
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async {
            guard let handle = self.handle else { return }
            self.setProperty(handle, "mute", muted)
            self.update(.muted(muted))
        }
    }

    func prepareForApple(_ url: URL, restart: Bool, request: UInt64, completion: @escaping (CoreHandoff) -> Void) {
        queue.async {
            guard !self.shuttingDown, let handle = self.handle else { return }
            self.playbackRequest = request
            if restart || self.currentURL != url {
                // Stop the previous file before replacing it, and never read
                // its clock or EOF pause state for the new native timeline.
                self.setProperty(handle, "pause", true)
                self.load(url, initiallyPaused: true)
                self.appleTrackDefaults = true
                self.appleNativeAudioIndex = nil
                self.refreshDiagnostics()
                completion(CoreHandoff(position: 0, paused: false))
                return
            }
            // Only an unfinished return seek may supersede the observed clock;
            // normal playback always uses mpv's current rebased time-pos.
            let position = self.pendingAppleRestore?.position ?? self.lastAppleHandoff?.position ?? self.observedPosition(handle) ?? 0
            let wasPaused = self.pendingAppleRestore?.paused ?? self.lastAppleHandoff?.paused ?? self.boolean(handle, "pause") ?? self.pauseIntent
            self.pendingAppleRestore = nil
            self.lastAppleHandoff = nil
            // Pause synchronously on the core queue before Apple is allowed to
            // enqueue audio. Keep the original intent for the return handoff.
            self.setProperty(handle, "pause", true)
            self.pauseIntent = true
            self.paused = true
            // The native reader plays one FFmpeg audio stream and no subtitles.
            // Reset the dormant mpv instance as well so its published selection
            // describes what the Apple renderer is actually playing.
            self.setProperty(handle, "aid", "auto")
            self.setProperty(handle, "sid", "no")
            self.appleTrackDefaults = true
            self.appleNativeAudioIndex = nil
            self.refreshTracks(nativeDefaults: true)
            self.refreshDiagnostics()
            completion(CoreHandoff(position: max(0, position), paused: wasPaused))
        }
    }

    func appleAudioReady(_ index: Int) {
        queue.async {
            guard self.appleTrackDefaults else { return }
            self.appleNativeAudioIndex = index
            self.refreshTracks(nativeDefaults: true)
        }
    }

    func restoreFromApple(_ position: Double, paused: Bool, mode: PictureMode) {
        queue.async {
            guard !self.shuttingDown, let handle = self.handle else { return }
            self.mode = mode
            self.appleTrackDefaults = false
            self.preferInitialDV = false
            self.applyMode(force: true)
            self.setProperty(handle, "pause", true)
            let target = max(0, position.isFinite ? position : 0)
            let handoff = CoreHandoff(position: target, paused: paused)
            self.lastAppleHandoff = handoff
            let status = self.seekAbsolute(handle, target)
            if status < 0 {
                // A rapid initial Apple return can beat mpv's FILE_LOADED.
                // Stay silent and finish the exact seek as soon as it is legal.
                self.pendingAppleRestore = handoff
                self.pauseIntent = paused
                self.paused = paused
                self.update(.paused(paused))
            } else {
                self.pendingAppleRestore = nil
                self.setPauseIntent(paused)
            }
            self.refreshDiagnostics()
        }
    }

    func toggleHardware() {
        queue.async {
            guard let handle = self.handle else { return }
            self.hardwareEnabled.toggle()
            self.setProperty(handle, "hwdec", self.hardwareEnabled ? "auto-safe" : "no")
            self.refreshDiagnostics()
        }
    }

    func select(_ mode: PictureMode) {
        queue.async {
            self.mode = mode
            self.preferInitialDV = false
            self.applyMode()
            self.refreshDiagnostics()
        }
    }

    func displayChanged(hdr: Bool) {
        queue.async {
            guard self.hdrDisplay != hdr else { return }
            self.hdrDisplay = hdr
            self.applyMode()
            self.refreshDiagnostics()
        }
    }

    func shutdown() {
        queue.async {
            guard !self.shuttingDown else { return }
            self.shuttingDown = true
            self.timer?.cancel()
            self.timer = nil
            self.generation &+= 1
            self.loadRequests.removeAll()
            self.remoteStreams.clear()
            self.activeEntry = nil
            self.hasActiveFile = false
            guard let handle = self.handle else {
                self.finishDestroy()
                return
            }
            let status = withArguments(["quit"]) { mpv_command(handle, $0) }
            if status < 0 { self.finishDestroy() }
        }
    }

    private func start(surface: OpaquePointer) {
        if let manifest = Bundle.main.resourceURL?
            .appendingPathComponent("vulkan/icd.d/MoltenVK_icd.json").path,
           FileManager.default.fileExists(atPath: manifest) {
            setenv("VK_DRIVER_FILES", manifest, 1)
            // Metal heap allocations can misalign HDR LUT uploads.
            setenv("MVK_CONFIG_USE_MTLHEAP", "0", 1)
            setenv("VK_ICD_FILENAMES", manifest, 1)
        }
        guard let handle = mpv_create() else {
            update(.error("Unable to create the playback engine."))
            finishDestroy()
            return
        }
        self.handle = handle
        guard remoteStreams.install(on: handle) else {
            failInitialization(MPV_ERROR_GENERIC.rawValue, handle: handle, stage: "network playback")
            return
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        mpv_set_wakeup_callback(handle, { context in
            guard let context else { return }
            Unmanaged<EngineCore>.fromOpaque(context).takeUnretainedValue().signal()
        }, context)

        let options = [
            ("config", "no"),
            // Script runtimes and plugins are compiled out of this build.
            ("input-builtin-bindings", "no"),
            ("input-media-keys", "no"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("save-position-on-quit", "no"),
            ("resume-playback", "no"),
            ("cache-on-disk", "no"),
            ("keep-open", "yes"),
            ("cache", "yes"),
            ("rebase-start-time", "yes"),
            ("demuxer-lavf-probe-info", "yes"),
            ("demuxer-max-bytes", "1073741824"),
            ("demuxer-max-back-bytes", "268435456"),
            ("demuxer-readahead-secs", "120"),
            ("vo", "gpu-next"),
            ("gpu-api", "vulkan"),
            ("gpu-context", "macvk"),
            ("hwdec", "auto-safe")
        ]
        for (name, value) in options {
            let status = name.withCString { name in
                value.withCString { mpv_set_option_string(handle, name, $0) }
            }
            guard status >= 0 else {
                failInitialization(status, handle: handle, stage: name)
                return
            }
        }
        var wid = Int64(Int(bitPattern: surface))
        let widStatus = "wid".withCString { mpv_set_option(handle, $0, MPV_FORMAT_INT64, &wid) }
        guard widStatus >= 0 else {
            failInitialization(widStatus, handle: handle)
            return
        }
        let status = mpv_initialize(handle)
        guard status >= 0 else {
            failInitialization(status, handle: handle)
            return
        }

        mpv_hook_add(handle, 0, "on_preloaded", 50)
        observe(handle, "pause", MPV_FORMAT_FLAG)
        observe(handle, "paused-for-cache", MPV_FORMAT_FLAG)
        observe(handle, "eof-reached", MPV_FORMAT_FLAG)
        observe(handle, "duration", MPV_FORMAT_DOUBLE)
        observe(handle, "seekable", MPV_FORMAT_FLAG)
        observe(handle, "demuxer-cache-duration", MPV_FORMAT_DOUBLE)
        observe(handle, "volume", MPV_FORMAT_DOUBLE)
        observe(handle, "mute", MPV_FORMAT_FLAG)
        observe(handle, "track-list", MPV_FORMAT_NONE)
        observe(handle, "aid", MPV_FORMAT_NONE)
        observe(handle, "sid", MPV_FORMAT_NONE)
        applyMode()
        refreshDiagnostics()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self, self.hasActiveFile, !self.paused, !self.shuttingDown else { return }
            self.refreshDiagnostics()
        }
        self.timer = timer
        timer.resume()
    }

    private func failInitialization(_ status: Int32, handle: OpaquePointer, stage: String = "libmpv") {
        update(.error("Engine initialization failed (\(stage)): \(errorDescription(status))."))
        mpv_set_wakeup_callback(handle, nil, nil)
        stopEvents()
        mpv_terminate_destroy(handle)
        self.handle = nil
        shuttingDown = true
        update(.shutdown)
    }

    private func load(_ url: URL, initiallyPaused: Bool = false, remoteResource: MediaResource? = nil) {
        guard !shuttingDown, let handle else { return }
        remoteStreams.clear()
        let target = remoteResource.map { remoteStreams.replace(with: $0) } ?? url
        generation &+= 1
        let requestGeneration = generation
        currentRemote = remoteResource != nil
        currentURL = currentRemote ? target : target.standardizedFileURL
        sourceURL = remoteResource?.url ?? currentURL
        activeEntry = nil
        staleEntries.removeAll()
        hasActiveFile = false
        presented = false
        reportedEndOfFile = false
        pendingSeekTarget = nil
        pendingAppleRestore = nil
        lastAppleHandoff = nil
        audioTracks = []
        subtitleTracks = []
        selectedAudioID = nil
        selectedSubtitleID = nil
        appleTrackDefaults = false
        appleNativeAudioIndex = nil
        publishTracks()
        mode = .automatic
        preferInitialDV = true
        pauseIntent = initiallyPaused
        paused = initiallyPaused
        update(.paused(initiallyPaused))
        update(.media(false))
        update(.duration(0))
        update(.seekable(false))
        update(.loading(true))
        update(.buffering(false))
        update(.bufferedUntil(nil))
        update(.position(0))
        update(.error(nil))
        setProperty(handle, "pause", initiallyPaused)
        setProperty(handle, "aid", "auto")
        setProperty(handle, "sid", "no")
        resetPicture(handle)

        let externalOptions = currentRemote
            ? [("load-unsafe-playlists", "no"), ("audio-file-auto", "no"),
               ("sub-auto", "no"), ("cover-art-auto", "no"),
               ("demuxer-lavf-o", "protocol_whitelist=duvelstream")]
            : [("load-unsafe-playlists", "no"), ("audio-file-auto", "no"),
               ("sub-auto", "exact"), ("cover-art-auto", "exact"),
               ("demuxer-lavf-o", "")]
        for (name, value) in externalOptions {
            setProperty(handle, "file-local-options/\(name)", value)
        }

        let requestID = nextRequestID
        nextRequestID &+= 1
        loadRequests[requestID] = requestGeneration
        let input = currentRemote ? target.absoluteString : target.path
        let status = withArguments(["loadfile", input, "replace"]) {
            mpv_command_async(handle, requestID, $0)
        }
        if status < 0 {
            loadRequests.removeValue(forKey: requestID)
            guard generation == requestGeneration else { return }
            update(.loading(false))
            update(.error(currentRemote
                ? "Unable to open remote stream. The link may be invalid or expired."
                : "Unable to open the file: \(errorDescription(status))."))
        }
    }

    private func setPauseIntent(_ value: Bool) {
        guard !shuttingDown, let handle else { return }
        pauseIntent = value
        paused = value
        if let handoff = lastAppleHandoff {
            lastAppleHandoff = CoreHandoff(position: handoff.position, paused: value)
        }
        update(.paused(value))
        setProperty(handle, "pause", value)
        refreshDiagnostics()
    }

    private func resetPicture(_ handle: OpaquePointer) {
        if appliedPicture?.comparisonFilter == true { removeComparisonFilter(handle) }
        guard setTarget(handle, transfer: "auto", primaries: "auto", hint: "auto") else {
            appliedPicture = nil
            return
        }
        appliedPicture = AppliedPicture(
            transfer: "auto", primaries: "auto", hint: "auto", comparisonFilter: false
        )
    }

    private func applyMode(force: Bool = false) {
        guard let handle else { return }
        let picture: AppliedPicture
        switch mode {
        case .sdr:
            picture = AppliedPicture(
                transfer: "gamma2.2", primaries: "bt.709", hint: "no",
                comparisonFilter: canStripDolbyVision()
            )
        case .hdr10:
            if !canStripDolbyVision() {
                picture = AppliedPicture(
                    transfer: "auto", primaries: "auto", hint: "auto", comparisonFilter: false
                )
            } else {
                picture = AppliedPicture(
                    transfer: "pq", primaries: "bt.2020", hint: "yes", comparisonFilter: true
                )
            }
        case .dolbyVision:
            picture = AppliedPicture(
                transfer: "pq", primaries: "bt.2020", hint: "yes", comparisonFilter: false
            )
        case .automatic, .apple:
            if preferInitialDV && hdrDisplay && prefersDolbyVisionOnHDR() {
                picture = AppliedPicture(
                    transfer: "pq", primaries: "bt.2020", hint: "yes", comparisonFilter: false
                )
            } else {
                picture = AppliedPicture(
                    transfer: "auto", primaries: "auto", hint: "auto", comparisonFilter: false
                )
            }
        }
        guard force || picture != appliedPicture else { return }
        let actualFilter = string(handle, "vf").map { $0.contains("dvcompare") }
        let wasFiltered = actualFilter ?? (appliedPicture?.comparisonFilter == true)
        if wasFiltered && !picture.comparisonFilter {
            let status = removeComparisonFilter(handle)
            guard status >= 0 else {
                appliedPicture = nil
                update(.error("Unable to remove the comparison filter: \(errorDescription(status))."))
                return
            }
        }
        guard setTarget(handle, transfer: picture.transfer, primaries: picture.primaries, hint: picture.hint) else {
            appliedPicture = nil
            return
        }
        if !wasFiltered && picture.comparisonFilter {
            let status = addComparisonFilter(handle)
            guard status >= 0 else {
                appliedPicture = nil
                update(.error("Unable to add the comparison filter: \(errorDescription(status))."))
                return
            }
        }
        appliedPicture = picture
    }

    private func canStripDolbyVision() -> Bool {
        guard hasActiveFile, let handle else { return false }
        // This mpv revision exposes profile, not the Profile 8 base-layer
        // compatibility ID. Never infer an HDR10 base from PQ alone.
        if let profile = integer(handle, "current-tracks/video/dolby-vision-profile") {
            return profile == 7
        }
        guard let matrix = string(handle, "video-params/colormatrix") else { return false }
        return matrix != "dolbyvision"
    }

    private func prefersDolbyVisionOnHDR() -> Bool {
        guard let handle, let profile = integer(handle, "current-tracks/video/dolby-vision-profile") else {
            return false
        }
        return profile == 5 || profile == 7 || profile == 8
    }

    private func setTarget(_ handle: OpaquePointer, transfer: String, primaries: String, hint: String) -> Bool {
        for (name, value) in [("target-trc", transfer), ("target-prim", primaries), ("target-colorspace-hint", hint)] {
            let status = setProperty(handle, name, value)
            guard status >= 0 else {
                update(.error("Unable to set \(name): \(errorDescription(status))."))
                return false
            }
        }
        return true
    }

    @discardableResult
    private func removeComparisonFilter(_ handle: OpaquePointer) -> Int32 {
        withArguments(["vf", "remove", "@dvcompare"]) { mpv_command(handle, $0) }
    }

    @discardableResult
    private func addComparisonFilter(_ handle: OpaquePointer) -> Int32 {
        withArguments(["vf", "add", "@dvcompare:format=dolbyvision=no:enhancement-layer=no"]) {
            mpv_command(handle, $0)
        }
    }

    private func signal() {
        lock.lock()
        let shouldSchedule = !stopped
        lock.unlock()
        guard shouldSchedule else { return }
        queue.async { self.drainEvents() }
    }

    private func drainEvents() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        lock.unlock()
        guard let handle else { return }

        while let event = mpv_wait_event(handle, 0), event.pointee.event_id != MPV_EVENT_NONE {
            let value: CoreEvent?
            switch event.pointee.event_id {
            case MPV_EVENT_START_FILE:
                let data = event.pointee.data?.assumingMemoryBound(to: mpv_event_start_file.self)
                value = data.map { .startFile($0.pointee.playlist_entry_id) }
            case MPV_EVENT_END_FILE:
                let data = event.pointee.data?.assumingMemoryBound(to: mpv_event_end_file.self)
                value = data.map {
                    .endFile($0.pointee.playlist_entry_id, $0.pointee.reason, $0.pointee.error)
                }
            case MPV_EVENT_HOOK:
                if let hook = event.pointee.data?.assumingMemoryBound(to: mpv_event_hook.self).pointee {
                    selectInitialTracks(handle)
                    mpv_hook_continue(handle, hook.id)
                }
                value = nil
            case MPV_EVENT_FILE_LOADED:
                value = .fileLoaded
            case MPV_EVENT_PLAYBACK_RESTART:
                value = .playbackRestart
            case MPV_EVENT_PROPERTY_CHANGE:
                value = property(event.pointee.data)
            case MPV_EVENT_COMMAND_REPLY:
                value = .commandReply(event.pointee.reply_userdata, event.pointee.error)
            case MPV_EVENT_SHUTDOWN:
                value = .shutdown
            default:
                value = nil
            }
            if let value { receive(value) }
            // Shutdown destroys the handle, including the event storage.
            if self.handle == nil { return }
        }
    }

    private func property(_ pointer: UnsafeMutableRawPointer?) -> CoreEvent? {
        guard let property = pointer?.assumingMemoryBound(to: mpv_event_property.self).pointee,
              let name = property.name else { return nil }
        switch String(cString: name) {
        case "pause":
            guard property.format == MPV_FORMAT_FLAG, let data = property.data else {
                return .pause(nil)
            }
            return .pause(data.assumingMemoryBound(to: Int32.self).pointee != 0)
        case "paused-for-cache":
            return .buffering
        case "eof-reached":
            guard property.format == MPV_FORMAT_FLAG, let data = property.data,
                  data.assumingMemoryBound(to: Int32.self).pointee != 0 else { return nil }
            return .endOfFile
        case "duration", "seekable", "demuxer-cache-duration", "volume", "mute":
            return .transport
        case "video-frame-info/pts":
            guard property.format == MPV_FORMAT_DOUBLE, property.data != nil else { return nil }
            return .presentation
        case "track-list", "aid", "sid":
            return .tracks
        default:
            return nil
        }
    }

    private func receive(_ event: CoreEvent) {
        switch event {
        case .startFile(let entry):
            guard !shuttingDown else { return }
            guard isCurrentFile() else {
                staleEntries.insert(entry)
                return
            }
            staleEntries.remove(entry)
            activeEntry = entry
            hasActiveFile = true
            reportedEndOfFile = false
            update(.media(true))
            update(.error(nil))
            refreshDiagnostics()
        case .endFile(let entry, let reason, let code):
            guard !staleEntries.contains(entry) else {
                staleEntries.remove(entry)
                return
            }
            guard !shuttingDown, activeEntry == entry else { return }
            activeEntry = nil
            hasActiveFile = false
            update(.media(false))
            update(.seekable(false))
            update(.loading(false))
            update(.buffering(false))
            update(.bufferedUntil(nil))
            if reason == MPV_END_FILE_REASON_ERROR {
                update(.error(currentRemote
                    ? "Remote playback failed. The link may have expired or become unavailable."
                    : "Playback failed: \(errorDescription(code))."))
            }
            refreshDiagnostics()
        case .fileLoaded:
            guard !shuttingDown, isCurrentFile(), let handle else { return }
            hasActiveFile = true
            reportedEndOfFile = false
            update(.media(true))
            update(.error(nil))
            applyMode(force: true)
            updatePresentationObservation(handle)
            refreshTracks(nativeDefaults: appleTrackDefaults)
            if let pending = pendingAppleRestore {
                pendingAppleRestore = nil
                _ = seekAbsolute(handle, pending.position)
                setPauseIntent(pending.paused)
            }
            refreshDiagnostics()
        case .playbackRestart:
            guard !shuttingDown, isCurrentFile(), let handle else { return }
            hasActiveFile = true
            reportedEndOfFile = false
            lastAppleHandoff = nil
            applyMode(force: true)
            updatePresentationObservation(handle)
            refreshTracks(nativeDefaults: appleTrackDefaults)
            refreshDiagnostics()
        case .presentation:
            guard !shuttingDown, hasActiveFile, isCurrentFile(), let handle else { return }
            if !presented {
                presented = true
                updatePresentationObservation(handle)
                update(.loading(false))
            }
            refreshDiagnostics()
        case .pause(let value):
            if let value { paused = value }
            if let value { update(.paused(value)) }
            if let handle { updatePresentationObservation(handle) }
            refreshDiagnostics()
        case .buffering, .transport:
            refreshDiagnostics()
        case .tracks:
            guard !shuttingDown, hasActiveFile, isCurrentFile() else { return }
            refreshTracks(nativeDefaults: appleTrackDefaults)
        case .endOfFile:
            guard !shuttingDown, hasActiveFile, isCurrentFile(), !reportedEndOfFile,
                  let handle, boolean(handle, "eof-reached") == true else { return }
            reportedEndOfFile = true
            pendingSeekTarget = nil
            refreshDiagnostics(suppressBuffering: true)
            update(.endOfFile(playbackRequest))
        case .commandReply(let request, let code):
            guard let requestGeneration = loadRequests.removeValue(forKey: request) else { return }
            guard !shuttingDown, requestGeneration == generation, code < 0 else { return }
            update(.loading(false))
            update(.error(currentRemote
                ? "Unable to open remote stream. The link may be invalid or expired."
                : "Unable to open the file: \(errorDescription(code))."))
        case .shutdown:
            finishDestroy()
        }
    }

    private func isCurrentFile() -> Bool {
        guard let handle, let currentURL, let path = string(handle, "path") else { return false }
        if currentRemote { return path == currentURL.absoluteString }
        return URL(fileURLWithPath: path).standardizedFileURL == currentURL
    }

    private func refreshDiagnostics(suppressBuffering: Bool = false) {
        guard let handle else { return }
        let decoderDrops = integer(handle, "decoder-frame-drop-count").map(String.init) ?? "n/a"
        let outputDrops = integer(handle, "frame-drop-count").map(String.init) ?? "n/a"
        let buffer = double(handle, "demuxer-cache-duration").map { decimal($0) + "s" } ?? "n/a"
        let caching = boolean(handle, "paused-for-cache") == true ? "yes" : "no"
        let currentPosition = observedPosition(handle)
        // mpv can report the requested time-pos while still waiting for the
        // first frame. Don't treat that clock as a completed resume seek.
        if let currentPosition, pendingSeekTarget == nil || boolean(handle, "seeking") != true {
            pendingSeekTarget = nil
            update(.position(currentPosition))
        }
        let mediaDuration = duration(handle) ?? 0
        update(.duration(mediaDuration))
        update(.seekable(hasActiveFile && boolean(handle, "seekable") == true))
        let buffering = hasActiveFile && boolean(handle, "paused-for-cache") == true
        if !suppressBuffering { update(.buffering(buffering)) }
        if hasActiveFile, let currentPosition,
           let cached = double(handle, "demuxer-cache-duration"), cached.isFinite, cached >= 0 {
            let end = currentPosition + cached
            update(.bufferedUntil(mediaDuration > 0 ? min(end, mediaDuration) : end))
        } else {
            update(.bufferedUntil(nil))
        }
        if let volume = double(handle, "volume"), volume.isFinite {
            update(.volume(min(1, max(0, volume / 100))))
        }
        if let muted = boolean(handle, "mute") { update(.muted(muted)) }
        let position = currentPosition.map(decimal) ?? "n/a"
        let videoPTS = double(handle, "video-frame-info/pts").map(decimal) ?? "n/a"
        let demuxerStart = double(handle, "demuxer-start-time").map(decimal) ?? "n/a"
        let duration = double(handle, "duration").map { decimal($0) + "s" } ?? "n/a"
        update(.diagnostics([
            "vo=\(string(handle, "current-vo") ?? "n/a")",
            "dv=\(integer(handle, "current-tracks/video/dolby-vision-profile").map(String.init) ?? "n/a")",
            "decoder=\(string(handle, "current-tracks/video/decoder") ?? "n/a")",
            "hwdec=\(string(handle, "hwdec-current") ?? "n/a")",
            "input=\(colourDescription(handle, "video-params"))",
            "post-filter=\(colourDescription(handle, "video-out-params"))",
            "target=\(colourDescription(handle, "video-target-params"))",
            "target-options=trc:\(string(handle, "target-trc") ?? "n/a"),prim:\(string(handle, "target-prim") ?? "n/a"),hint:\(string(handle, "target-colorspace-hint") ?? "n/a")",
            "comparison=\(string(handle, "vf").map { $0.contains("dvcompare") ? "on" : "off" } ?? "n/a")",
            "drops=vo:\(outputDrops),decoder:\(decoderDrops)",
            "buffer=\(buffer),caching:\(caching)",
            "time=\(position)/\(duration) | pts=\(videoPTS) | demuxer-start=\(demuxerStart)"
        ].joined(separator: " | ")))
    }

    // After demuxing, before mpv starts decoding or reading ahead.
    private func selectInitialTracks(_ handle: OpaquePointer) {
        guard !shuttingDown, isCurrentFile(), let tracks = readTracks(handle) else { return }
        let audio = PlaybackTrack.preferred(tracks.audio, subtitles: false)?.id
        let subtitle = PlaybackTrack.preferred(tracks.subtitles, subtitles: true)?.id
        if let audio { setProperty(handle, "aid", String(audio)) }
        if let subtitle { setProperty(handle, "sid", String(subtitle)) }
    }

    private func refreshTracks(nativeDefaults: Bool = false) {
        guard let handle, let discovered = readTracks(handle) else { return }
        audioTracks = discovered.audio
        subtitleTracks = discovered.subtitles
        let preferredAudioID = PlaybackTrack.preferred(discovered.audio, subtitles: false)?.id
        if nativeDefaults {
            selectedAudioID = appleNativeAudioIndex.flatMap { discovered.nativeAudioIDs[$0] }
            selectedSubtitleID = nil
        } else {
            selectedAudioID = integer(handle, "current-tracks/audio/id").flatMap { Int(exactly: $0) }
            selectedSubtitleID = integer(handle, "current-tracks/sub/id").flatMap { Int(exactly: $0) }
        }
        publishTracks()
        if nativeDefaults, let nativeAudioIndex = appleNativeAudioIndex, let sourceURL {
            let nativeAudioID = discovered.nativeAudioIDs[nativeAudioIndex]
            let subtitle = PlaybackTrack.preferred(discovered.subtitles, subtitles: true)?.id
            if nativeAudioID != preferredAudioID || subtitle != nil {
                update(.needsMPVTracks(sourceURL))
            }
        }
    }

    private func publishTracks() {
        guard let sourceURL else { return }
        update(.tracks(sourceURL, audioTracks, subtitleTracks, selectedAudioID, selectedSubtitleID))
    }

    private func readTracks(_ handle: OpaquePointer) -> (
        audio: [PlaybackTrack], subtitles: [PlaybackTrack], nativeAudioIDs: [Int: Int]
    )? {
        var root = mpv_node()
        let status = "track-list".withCString {
            mpv_get_property(handle, $0, MPV_FORMAT_NODE, &root)
        }
        guard status >= 0 else { return nil }
        defer { mpv_free_node_contents(&root) }
        guard root.format == MPV_FORMAT_NODE_ARRAY, let list = root.u.list else { return nil }
        var audio: [PlaybackTrack] = []
        var subtitles: [PlaybackTrack] = []
        var nativeAudioIDs: [Int: Int] = [:]
        for index in 0..<max(0, Int(list.pointee.num)) {
            guard let item = list.pointee.values?[index], item.format == MPV_FORMAT_NODE_MAP,
                  let fields = item.u.list,
                  let idNode = trackField(fields, named: "id"), idNode.pointee.format == MPV_FORMAT_INT64,
                  let id = Int(exactly: idNode.pointee.u.int64),
                  let typeNode = trackField(fields, named: "type"), typeNode.pointee.format == MPV_FORMAT_STRING,
                  let typePointer = typeNode.pointee.u.string else { continue }
            let kind = String(cString: typePointer)
            guard kind == "audio" || kind == "sub" else { continue }
            let language = trackString(fields, named: "lang").flatMap { code -> String? in
                guard !code.isEmpty, code != "und" else { return nil }
                return Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
            }
            let title = trackString(fields, named: "title").flatMap { $0.isEmpty ? nil : $0 }
                ?? language ?? "\(kind == "audio" ? "Audio" : "Subtitle") \(id)"
            func number(_ key: String) -> Int64 {
                guard let node = trackField(fields, named: key), node.pointee.format == MPV_FORMAT_INT64 else { return 0 }
                return node.pointee.u.int64
            }
            func flag(_ key: String) -> Bool {
                guard let node = trackField(fields, named: key), node.pointee.format == MPV_FORMAT_FLAG else { return false }
                return node.pointee.u.flag != 0
            }
            var track = PlaybackTrack(id: id, title: title, language: language, codec: trackString(fields, named: "codec"))
            track.channels = number("demux-channel-count")
            track.bitrate = number("demux-bitrate")
            track.profile = trackString(fields, named: "codec-profile") ?? ""
            track.isDefault = flag("default")
            track.forced = flag("forced")
            track.commentary = flag("commentary")
            if kind == "audio" {
                audio.append(track)
                if let node = trackField(fields, named: "ff-index"), node.pointee.format == MPV_FORMAT_INT64,
                   let nativeIndex = Int(exactly: node.pointee.u.int64) {
                    nativeAudioIDs[nativeIndex] = id
                }
            } else {
                subtitles.append(track)
            }
        }
        return (audio, subtitles, nativeAudioIDs)
    }

    private func trackField(_ fields: UnsafePointer<mpv_node_list>, named name: String) -> UnsafeMutablePointer<mpv_node>? {
        for index in 0..<max(0, Int(fields.pointee.num)) {
            guard let key = fields.pointee.keys?[index], String(cString: key) == name else { continue }
            return fields.pointee.values?.advanced(by: index)
        }
        return nil
    }

    private func trackString(_ fields: UnsafePointer<mpv_node_list>, named name: String) -> String? {
        guard let node = trackField(fields, named: name), node.pointee.format == MPV_FORMAT_STRING,
              let value = node.pointee.u.string else { return nil }
        return String(cString: value)
    }

    private func observedPosition(_ handle: OpaquePointer) -> Double? {
        guard let position = double(handle, "time-pos"), position.isFinite else { return nil }
        return max(0, position)
    }

    private func duration(_ handle: OpaquePointer) -> Double? {
        guard let duration = double(handle, "duration"), duration.isFinite, duration > 0 else { return nil }
        return duration
    }

    private func seekAbsolute(_ handle: OpaquePointer, _ position: Double) -> Int32 {
        let target = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), position)
        return withArguments(["seek", target, "absolute+exact"]) { mpv_command(handle, $0) }
    }

    private func colourDescription(_ handle: OpaquePointer, _ root: String) -> String {
        let matrix = string(handle, "\(root)/colormatrix") ?? "n/a"
        let primaries = string(handle, "\(root)/primaries") ?? "n/a"
        let transfer = string(handle, "\(root)/gamma") ?? "n/a"
        return "\(matrix)/\(primaries)/\(transfer)"
    }

    private func finishDestroy() {
        timer?.cancel()
        timer = nil
        if let handle {
            mpv_set_wakeup_callback(handle, nil, nil)
            stopEvents()
            mpv_terminate_destroy(handle)
            self.handle = nil
        }
        shuttingDown = true
        hasActiveFile = false
        update(.loading(false))
        update(.buffering(false))
        update(.shutdown)
    }

    private func stopEvents() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private func update(_ value: CoreUpdate) {
        onUpdate(value)
    }

    private func observe(_ handle: OpaquePointer, _ name: String, _ format: mpv_format) {
        _ = name.withCString { mpv_observe_property(handle, 0, $0, format) }
    }

    private func updatePresentationObservation(_ handle: OpaquePointer) {
        if !presented {
            _ = "video-frame-info/pts".withCString {
                mpv_observe_property(handle, 3, $0, MPV_FORMAT_DOUBLE)
            }
        } else {
            _ = mpv_unobserve_property(handle, 3)
        }
    }

    @discardableResult
    private func setProperty(_ handle: OpaquePointer, _ name: String, _ value: String) -> Int32 {
        name.withCString { namePointer in
            value.withCString { valuePointer in
                var pointer: UnsafePointer<CChar>? = valuePointer
                return mpv_set_property(handle, namePointer, MPV_FORMAT_STRING, &pointer)
            }
        }
    }

    @discardableResult
    private func setProperty(_ handle: OpaquePointer, _ name: String, _ value: Bool) -> Int32 {
        var value: Int32 = value ? 1 : 0
        return name.withCString { mpv_set_property(handle, $0, MPV_FORMAT_FLAG, &value) }
    }

    private func string(_ handle: OpaquePointer, _ name: String) -> String? {
        var value: UnsafeMutablePointer<CChar>?
        let status = name.withCString { mpv_get_property(handle, $0, MPV_FORMAT_STRING, &value) }
        guard status >= 0, let value else { return nil }
        defer { mpv_free(value) }
        return String(cString: value)
    }

    private func integer(_ handle: OpaquePointer, _ name: String) -> Int64? {
        var value: Int64 = 0
        let status = name.withCString { mpv_get_property(handle, $0, MPV_FORMAT_INT64, &value) }
        return status >= 0 ? value : nil
    }

    private func double(_ handle: OpaquePointer, _ name: String) -> Double? {
        var value: Double = 0
        let status = name.withCString { mpv_get_property(handle, $0, MPV_FORMAT_DOUBLE, &value) }
        return status >= 0 ? value : nil
    }

    private func boolean(_ handle: OpaquePointer, _ name: String) -> Bool? {
        var value: Int32 = 0
        let status = name.withCString { mpv_get_property(handle, $0, MPV_FORMAT_FLAG, &value) }
        return status >= 0 ? value != 0 : nil
    }

    private func decimal(_ value: Double) -> String {
        String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func errorDescription(_ code: Int32) -> String {
        guard let description = mpv_error_string(code) else { return "unknown engine error" }
        return String(cString: description)
    }
}

@MainActor
final class Player: ObservableObject {
    @Published var subtitleStyle = SubtitleStyle.load() {
        didSet {
            subtitleStyle.save()
            core.applySubtitleStyle(subtitleStyle)
        }
    }

    @Published private(set) var diagnostics = "vo=n/a | dv=n/a | decoder=n/a | hwdec=n/a"
    @Published private(set) var paused = false
    @Published private(set) var position = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var seekable = false
    @Published private(set) var hasMedia = false
    @Published private(set) var isLoading = false
    @Published private(set) var buffering = false
    @Published private(set) var bufferedUntil: Double?
    @Published private(set) var volume = 1.0
    @Published private(set) var muted = false
    @Published private(set) var audioTracks: [PlaybackTrack] = []
    @Published private(set) var subtitleTracks: [PlaybackTrack] = []
    @Published private(set) var selectedAudioID: Int?
    @Published private(set) var selectedSubtitleID: Int?
    @Published private(set) var error: String?
    @Published private(set) var mode: PictureMode = .automatic
    @Published private(set) var appleActive = false
    @Published private(set) var mediaURL: URL?
    @Published private(set) var mediaDAVServerID: UUID?
    @Published private(set) var openID: UInt64 = 0
    @Published private(set) var userSeekID: UInt64 = 0

    let apple = ApplePlayback()
    let playbackActivity = PlaybackActivity()

    private var core: EngineCore!
    #if SMOKE
    var trackOutput: (audioPTS: Double?, subtitle: String?) { core.trackOutput() }
    func injectEndOfFileForTesting(request: UInt64) { receive(.endOfFile(request)) }
    #endif
    private var hdrDisplay = false
    private var engineStopped = false
    private var completions: [() -> Void] = []
    private var generation: UInt64 = 0
    private var currentURL: URL?
    private var currentRemote = false
    private var remoteQueue: [MediaResource] = []
    private var mpvRequested = false
    private var activatingApple = false
    private var appleSnapshot: CoreHandoff?
    private var appleFallback: PictureMode = .automatic
    private var pendingApplePause: Bool?
    private var pendingAppleOffset = 0.0
    private var pendingAppleRequest = false
    private var nativeProbe: NativeProbe?
    private var appleTimer: Timer?
    private var fallbackWarningTimer: Timer?

    init(surface: OpaquePointer) {
        apple.layer.isHidden = true
        core = EngineCore(surface: surface) { [weak self] update in
            // AppKit spins a modal run loop for .terminateLater. If quit was
            // initiated on the main queue, that queue cannot re-enter itself.
            if case .shutdown = update {
                RunLoop.main.perform(inModes: [.common, .modalPanel]) { [weak self] in
                    MainActor.assumeIsolated { self?.receive(.shutdown) }
                }
            } else {
                DispatchQueue.main.async { self?.receive(update) }
            }
        }
        core.applySubtitleStyle(subtitleStyle)
    }

    func open(_ url: URL) {
        guard !engineStopped else { return }
        remoteQueue.removeAll()
        guard url.isFileURL, url.host == nil || url.host?.isEmpty == true || url.host == "localhost" else {
            isLoading = false
            playbackActivity.stop()
            error = "Only local files are supported."
            return
        }
        let url = url.standardizedFileURL
        generation &+= 1
        stopApple()
        currentURL = url
        currentRemote = false
        mpvRequested = false
        appleSnapshot = nil
        nativeProbe = nil
        pendingAppleRequest = false
        pendingApplePause = nil
        pendingAppleOffset = 0
        clearFallbackWarning()
        mode = .automatic
        mediaURL = url
        mediaDAVServerID = nil
        openID = generation
        resetMediaState()
        error = nil
        isLoading = true

        let request = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var compatibility: Int32 = 0
            let profile = url.path.withCString { dv_probe($0, &compatibility) }
            DispatchQueue.main.async {
                self?.finishProbe(profile, compatibility: compatibility, url: url, request: request)
            }
        }
    }

    func openRemote(_ resource: MediaResource) {
        remoteQueue.removeAll()
        openRemote(resource, continuingQueue: false)
    }

    func openRemoteQueue(_ resources: [MediaResource]) {
        guard let first = resources.first else {
            remoteQueue.removeAll()
            return
        }
        remoteQueue = resources
        openRemote(first, continuingQueue: true)
    }

    private func openRemote(_ resource: MediaResource, continuingQueue: Bool) {
        guard !engineStopped else { return }
        if !continuingQueue { remoteQueue.removeAll() }
        generation &+= 1
        stopApple()
        currentURL = resource.url
        currentRemote = true
        mpvRequested = true
        appleSnapshot = nil
        nativeProbe = nil
        pendingAppleRequest = false
        pendingApplePause = nil
        pendingAppleOffset = 0
        clearFallbackWarning()
        mode = .automatic
        mediaURL = resource.url
        mediaDAVServerID = resource.davServerID
        openID = generation
        resetMediaState()
        error = nil
        isLoading = true
        core.openRemote(resource, request: generation)
    }

    func togglePause() {
        guard !engineStopped else { return }
        if appleActive {
            apple.togglePause()
            refreshApple()
        } else if activatingApple {
            let value = !(pendingApplePause ?? paused)
            pendingApplePause = value
            paused = value
        } else {
            core.togglePause()
        }
    }

    func seek(_ seconds: Double) {
        guard !engineStopped, seconds.isFinite else { return }
        userSeekID &+= 1
        if appleActive {
            apple.seek(seconds)
            refreshApple()
        } else if activatingApple {
            pendingAppleOffset += seconds
            position = clampedDuration(max(0, position + seconds))
        } else {
            core.seek(seconds)
        }
    }

    func seek(to seconds: Double, restoringResume: Bool = false) {
        guard !engineStopped, seconds.isFinite, hasMedia || activatingApple else { return }
        if !restoringResume { userSeekID &+= 1 }
        let target = clampedDuration(max(0, seconds))
        if appleActive {
            apple.seek(to: target)
            refreshApple()
        } else if activatingApple {
            pendingAppleOffset += target - position
            position = target
        } else {
            core.seek(to: target, reportPosition: !restoringResume)
        }
    }

    func setVolume(_ volume: Double) {
        guard !engineStopped, volume.isFinite else { return }
        let value = min(1, max(0, volume))
        self.volume = value
        apple.setVolume(value)
        core.setVolume(value)
    }

    func toggleMute() {
        guard !engineStopped else { return }
        muted.toggle()
        apple.setMuted(muted)
        core.setMuted(muted)
    }

    func toggleHardware() {
        guard !engineStopped else { return }
        // Apple always uses its native decoder. F7 updates the gpu-next path
        // without disturbing the audible native renderer.
        core.toggleHardware()
    }

    func selectAudio(_ id: Int) {
        guard !engineStopped, audioTracks.contains(where: { $0.id == id }) else { return }
        if pendingAppleRequest || (appleActive || activatingApple) && selectedAudioID != id {
            leaveAppleForTrackSelection()
        }
        core.selectAudio(id)
    }

    func selectSubtitle(_ id: Int?) {
        guard !engineStopped else { return }
        if let id {
            guard subtitleTracks.contains(where: { $0.id == id }) else { return }
        }
        if (appleActive || activatingApple || pendingAppleRequest), id != nil {
            leaveAppleForTrackSelection()
        }
        core.selectSubtitle(id)
    }

    private func leaveAppleForTrackSelection() {
        let target = appleActive
            ? apple.position
            : max(0, (appleSnapshot?.position ?? position) + pendingAppleOffset)
        let targetPause = appleActive ? apple.paused : (pendingApplePause ?? paused)
        generation &+= 1
        pendingAppleRequest = false
        stopApple()
        mode = appleFallback == .apple ? .automatic : appleFallback
        clearFallbackWarning()
        error = nil
        isLoading = true
        updatePlaybackActivity()
        core.restoreFromApple(target, paused: targetPause, mode: mode)
    }

    func select(_ mode: PictureMode) {
        guard !engineStopped else { return }
        if mode == .apple {
            if currentRemote {
                showFallbackWarning("Apple playback is available for local files only.")
                return
            }
            if appleActive || activatingApple || pendingAppleRequest {
                self.mode = .apple
                return
            }
            guard let url = currentURL else {
                self.mode = .apple
                return
            }
            appleFallback = self.mode == .apple ? .automatic : self.mode
            self.mode = .apple
            if let nativeProbe {
                if nativeSupported(nativeProbe, requiresHDR: false) {
                    beginApple(url)
                } else {
                    rejectNative(url)
                }
            } else {
                // F12 may arrive while the automatic background probe is in
                // flight. It must use the same compatibility decision.
                pendingAppleRequest = true
            }
            return
        }

        let wasApple = appleActive || activatingApple
        let handoffPosition = appleActive ? apple.position : (appleSnapshot?.position ?? position) + pendingAppleOffset
        let handoffPause = appleActive ? apple.paused : (pendingApplePause ?? paused)
        generation &+= 1
        pendingAppleRequest = false
        if wasApple { stopApple() }
        self.mode = mode
        clearFallbackWarning()
        error = nil
        if wasApple {
            isLoading = true
            updatePlaybackActivity()
            core.restoreFromApple(max(0, handoffPosition), paused: handoffPause, mode: mode)
        } else {
            if !mpvRequested, let url = currentURL {
                mpvRequested = true
                core.open(url, request: openID)
            }
            core.select(mode)
        }
    }

    func displayChanged(hdr: Bool) {
        guard hdrDisplay != hdr else { return }
        hdrDisplay = hdr
        guard !engineStopped else { return }
        core.displayChanged(hdr: hdr)
        if !hdr, mode == .automatic, appleActive || activatingApple {
            select(.automatic)
        }
    }

    func shutdown(_ completion: @escaping () -> Void) {
        if engineStopped {
            RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                MainActor.assumeIsolated { completion() }
            }
            return
        }
        generation &+= 1
        remoteQueue.removeAll()
        stopApple()
        currentURL = nil
        currentRemote = false
        mediaURL = nil
        mediaDAVServerID = nil
        openID = generation
        resetMediaState()
        completions.append(completion)
        guard completions.count == 1 else { return }
        core.shutdown()
    }

    private func finishProbe(_ profile: Int32, compatibility: Int32, url: URL, request: UInt64) {
        guard !engineStopped, request == generation, currentURL == url, !activatingApple else { return }
        let probe = NativeProbe(profile: profile, compatibility: compatibility)
        nativeProbe = probe
        if pendingAppleRequest {
            pendingAppleRequest = false
            if nativeSupported(probe, requiresHDR: false) {
                beginApple(url)
            } else {
                rejectNative(url)
            }
        } else if nativeSupported(probe, requiresHDR: true) {
            appleFallback = .automatic
            beginApple(url)
        } else {
            // Automatic unsupported fallback is intentionally warning-free.
            mpvRequested = true
            core.open(url, request: openID)
        }
    }

    private func nativeSupported(_ probe: NativeProbe, requiresHDR: Bool) -> Bool {
        if requiresHDR && (!hdrDisplay || probe.profile <= 0) { return false }
        return appleFormatSupported(profile: probe.profile, compatibility: probe.compatibility)
    }

    private func rejectNative(_ url: URL) {
        pendingAppleRequest = false
        mode = appleFallback
        if !mpvRequested {
            mpvRequested = true
            core.open(url, request: openID)
            core.select(appleFallback)
        }
        showFallbackWarning("Apple playback unavailable: unsupported Dolby Vision profile; using gpu-next.")
    }

    private func beginApple(_ url: URL) {
        generation &+= 1
        let request = generation
        stopApple()
        activatingApple = true
        isLoading = true
        updatePlaybackActivity()
        appleSnapshot = nil
        pendingApplePause = nil
        pendingAppleOffset = 0
        let restart = !mpvRequested
        mpvRequested = true
        clearFallbackWarning()
        error = nil
        core.prepareForApple(url, restart: restart, request: openID) { [weak self] snapshot in
            DispatchQueue.main.async {
                guard let self, !self.engineStopped, request == self.generation,
                      self.activatingApple, self.currentURL == url else { return }
                self.appleSnapshot = snapshot
                let start = max(0, snapshot.position + self.pendingAppleOffset)
                let startPaused = self.pendingApplePause ?? snapshot.paused
                self.pendingAppleOffset = 0
                self.position = start
                self.paused = startPaused
                self.apple.layer.isHidden = false
                self.apple.open(url, at: start, paused: startPaused, onReady: { [weak self] in
                    guard let self, !self.engineStopped, request == self.generation,
                          self.activatingApple else { return }
                    if let paused = self.pendingApplePause, self.apple.paused != paused {
                        self.apple.togglePause()
                    }
                    if self.pendingAppleOffset != 0 {
                        self.apple.seek(self.pendingAppleOffset)
                    }
                    self.pendingApplePause = nil
                    self.pendingAppleOffset = 0
                    self.activatingApple = false
                    self.appleActive = true
                    self.core.appleAudioReady(self.apple.audioIndex)
                    self.isLoading = false
                    self.apple.layer.isHidden = false
                    self.error = nil
                    self.startAppleTimer()
                    self.refreshApple()
                }, onFailure: { [weak self] reason in
                    self?.appleFailed(reason, request: request)
                })
            }
        }
    }

    private func appleFailed(_ reason: String, request: UInt64) {
        guard !engineStopped, request == generation, activatingApple || appleActive else { return }
        let target = appleActive
            ? apple.position
            : max(0, (appleSnapshot?.position ?? position) + pendingAppleOffset)
        let targetPause = appleActive ? apple.paused : (pendingApplePause ?? paused)
        let fallback = appleFallback
        stopApple()
        mode = fallback
        isLoading = true
        showFallbackWarning("Apple playback unavailable (\(reason)); using gpu-next.")
        updatePlaybackActivity()
        core.restoreFromApple(target, paused: targetPause, mode: fallback)
    }

    private func startAppleTimer() {
        appleTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshApple() }
        }
        appleTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshApple() {
        guard appleActive else { return }
        position = apple.position
        duration = apple.duration
        seekable = apple.seekable
        hasMedia = apple.hasMedia
        buffering = apple.buffering
        bufferedUntil = apple.bufferedUntil
        paused = apple.paused
        diagnostics = apple.diagnostics
        updatePlaybackActivity()
    }

    private func clampedDuration(_ value: Double) -> Double {
        duration > 0 ? min(value, duration) : value
    }

    private func resetMediaState() {
        paused = false
        position = 0
        duration = 0
        seekable = false
        hasMedia = false
        isLoading = false
        buffering = false
        bufferedUntil = nil
        audioTracks = []
        subtitleTracks = []
        selectedAudioID = nil
        selectedSubtitleID = nil
        playbackActivity.stop()
    }

    private func updatePlaybackActivity() {
        playbackActivity.update(
            isPlaying: !engineStopped && hasMedia && !paused && !buffering && error == nil
        )
    }

    private func showFallbackWarning(_ message: String) {
        fallbackWarningTimer?.invalidate()
        error = message
        updatePlaybackActivity()
        let request = generation
        let timer = Timer(timeInterval: 6, repeats: false) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.generation == request, self.error == message else { return }
                self.error = nil
                self.fallbackWarningTimer?.invalidate()
                self.fallbackWarningTimer = nil
                self.updatePlaybackActivity()
            }
        }
        fallbackWarningTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func clearFallbackWarning() {
        fallbackWarningTimer?.invalidate()
        fallbackWarningTimer = nil
    }

    private func stopApple() {
        appleTimer?.invalidate()
        appleTimer = nil
        activatingApple = false
        appleActive = false
        apple.stop()
        apple.layer.isHidden = true
    }

    private func receive(_ update: CoreUpdate) {
        switch update {
        case .diagnostics(let value):
            if !appleActive && !activatingApple { diagnostics = value }
        case .position(let value):
            if !appleActive && !activatingApple { position = value }
        case .paused(let value):
            if !appleActive && !activatingApple {
                paused = value
                updatePlaybackActivity()
            }
        case .duration(let value):
            if !appleActive && !activatingApple, duration != value { duration = value }
        case .seekable(let value):
            if !appleActive && !activatingApple, seekable != value { seekable = value }
        case .media(let value):
            if !appleActive && !activatingApple {
                hasMedia = value
                updatePlaybackActivity()
            }
        case .loading(let value):
            if !appleActive && !activatingApple { isLoading = value }
        case .buffering(let value):
            if !appleActive && !activatingApple {
                buffering = value
                updatePlaybackActivity()
            }
        case .bufferedUntil(let value):
            if !appleActive && !activatingApple, bufferedUntil != value { bufferedUntil = value }
        case .volume(let value):
            if volume != value { volume = value }
        case .muted(let value):
            if muted != value { muted = value }
        case .needsMPVTracks(let url):
            if currentURL == url, mode == .automatic, appleActive || activatingApple {
                leaveAppleForTrackSelection()
            }
        case .tracks(let url, let audio, let subtitles, let audioID, let subtitleID):
            guard currentURL == url else { return }
            audioTracks = audio
            subtitleTracks = subtitles
            selectedAudioID = audioID
            selectedSubtitleID = subtitleID
        case .endOfFile(let request):
            guard !appleActive && !activatingApple, openID == request else { return }
            isLoading = false
            buffering = false
            playbackActivity.stop()
            guard currentRemote, remoteQueue.count > 1 else { return }
            remoteQueue.removeFirst()
            openRemote(remoteQueue[0], continuingQueue: true)
        case .error(let value):
            if !appleActive && !activatingApple {
                if value == nil, fallbackWarningTimer != nil { return }
                if value != nil {
                    isLoading = false
                    buffering = false
                    playbackActivity.stop()
                    clearFallbackWarning()
                }
                error = value
                updatePlaybackActivity()
            }
        case .shutdown:
            generation &+= 1
            remoteQueue.removeAll()
            stopApple()
            resetMediaState()
            engineStopped = true
            let completions = completions
            self.completions.removeAll()
            completions.forEach { $0() }
        }
    }
}

private func withArguments<Result>(
    _ arguments: [String],
    _ body: (UnsafeMutablePointer<UnsafePointer<CChar>?>) -> Result
) -> Result {
    let storage = arguments.map { strdup($0) }
    defer { storage.forEach { free($0) } }
    var pointers: [UnsafePointer<CChar>?] = storage.map { $0.map { UnsafePointer($0) } }
    pointers.append(nil)
    return pointers.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
}
