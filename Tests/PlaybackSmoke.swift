import AppKit
import CoreVideo
import MachO
import QuartzCore
import SwiftUI

// Capture only the AppKit-hosted controls. Video, the desktop, and other windows
// are siblings of this view and therefore cannot enter the image.
@MainActor
private func captureControls(_ window: NSWindow) throws {
    guard let hosting = window.contentView?.subviews.compactMap({ $0 as? NSHostingView<PlayerChrome> }).first else {
        throw NSError(domain: "Smoke", code: 2, userInfo: [NSLocalizedDescriptionKey: "controls hosting view"])
    }
    hosting.layoutSubtreeIfNeeded()
    guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
        throw NSError(domain: "Smoke", code: 3, userInfo: [NSLocalizedDescriptionKey: "controls bitmap"])
    }
    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "Smoke", code: 4, userInfo: [NSLocalizedDescriptionKey: "controls PNG"])
    }
    try png.write(to: URL(fileURLWithPath: "chrome.png"))
}

@MainActor
func startSmoke(window: NSWindow, player: Player, layer: CAMetalLayer, surface: OpaquePointer) {
    DispatchQueue.global().asyncAfter(deadline: .now() + 150) {
        fputs("Playback smoke timeout (including shutdown)\n", stderr)
        exit(2)
    }
    Task { @MainActor in
        func settle(_ seconds: Double) async {
            try? await Task.sleep(for: .seconds(seconds))
        }
        @MainActor func check(_ label: String, allowingError: Bool = false, timeout: Double = 5, _ predicate: @MainActor () -> Bool) async throws {
            for _ in 0..<Int(timeout / 0.05) {
                if predicate() { return }
                if !allowingError && player.error != nil { break }
                await settle(0.05)
            }
            throw NSError(domain: "Smoke", code: 1, userInfo: [NSLocalizedDescriptionKey: label])
        }
        @MainActor func report(_ label: String) {
            print("\(label): swaps=\(duvel_frames(surface)), drawable=\(layer.drawableSize), format=\(layer.pixelFormat.rawValue), space=\(layer.colorspace?.name as String? ?? "unknown"), EDR=\(layer.wantsExtendedDynamicRangeContent), headroom=\(window.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 0)")
            print(player.diagnostics)
            print("Apple: \(player.apple.diagnostics)")
            if let error = player.error { print(error) }
            fflush(stdout)
        }
        do {
            try await check("initial playback") { duvel_frames(surface) > 8 && player.diagnostics.contains("videotoolbox") }
            report("4K HEVC")
            let images = (0..<_dyld_image_count()).compactMap { _dyld_get_image_name($0).map(String.init(cString:)) }
            let bundled = images.filter { $0.contains("/Duvel.app/Contents/Frameworks/") }
            for name in ["libmpv", "libplacebo", "libMoltenVK", "libavcodec"] {
                try await check("bundled \(name)") { bundled.contains { $0.contains("/" + name) } }
            }
            try await check("no developer libraries") { !images.contains { $0.hasPrefix("/opt/homebrew/") || $0.hasPrefix("/usr/local/") } }
            try await check("single window and gpu-next") {
                NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }.count == 1 && player.diagnostics.contains("gpu-next")
            }
            @MainActor func press(_ key: Int) throws {
                let char = String(UnicodeScalar(key)!)
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil,
                                                   characters: char, charactersIgnoringModifiers: char,
                                                   isARepeat: false, keyCode: 0),
                      NSApp.mainMenu?.performKeyEquivalent(with: event) == true else {
                    throw NSError(domain: "Menu", code: key)
                }
            }
            @MainActor func appleRendering(_ label: String, requireRendering: Bool = true, expectedMode: PictureMode = .apple, expectedWidth: Int? = nil, expectedHeight: Int? = nil, expectedPQ: Bool = false) async throws {
                try await check(label, timeout: 15) {
                    player.appleActive && player.mode == expectedMode && !player.apple.layer.isHidden &&
                        player.apple.diagnostics.contains("vo=apple") &&
                        (!requireRendering || player.apple.diagnostics.contains("status=rendering"))
                }
                try await check("\(label) presented frame", timeout: 15) {
                    guard let frame = player.apple.layer.sampleBufferRenderer.displayedPixelBuffer(),
                          CVPixelBufferGetWidth(frame) > 0, CVPixelBufferGetHeight(frame) > 0,
                          expectedWidth == nil || CVPixelBufferGetWidth(frame) == expectedWidth,
                          expectedHeight == nil || CVPixelBufferGetHeight(frame) == expectedHeight else { return false }
                    let attachments = CVBufferCopyAttachments(frame, .shouldPropagate) as? [String: Any]
                    let primaries = attachments?[kCVImageBufferColorPrimariesKey as String] ?? "unspecified"
                    let transfer = attachments?[kCVImageBufferTransferFunctionKey as String] ?? "unspecified"
                    guard !expectedPQ || (transfer as? String) == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) else { return false }
                    print("Apple frame \(CVPixelBufferGetWidth(frame))x\(CVPixelBufferGetHeight(frame)) primaries=\(primaries) transfer=\(transfer)")
                    return true
                }
            }
            @MainActor func samePausedPosition(_ label: String, _ expected: Double) async throws {
                try await check(label) { player.paused && abs(player.position - expected) < 0.25 }
            }
            @MainActor func sliders(in root: NSView) -> [NSSlider] {
                if let slider = root as? NSSlider { return [slider] }
                return root.subviews.flatMap { sliders(in: $0) }
            }
            @MainActor func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws {
                guard let event = NSEvent.mouseEvent(with: type, location: point,
                                                     modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                     clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                    throw NSError(domain: "Smoke", code: 5, userInfo: [NSLocalizedDescriptionKey: "control mouse event"])
                }
                NSApp.postEvent(event, atStart: false)
            }
            @MainActor func click(_ fraction: Double, in view: NSAccessibilityProtocol) async throws {
                let frame = window.convertFromScreen(view.accessibilityFrame())
                let inset = view.accessibilityIdentifier() == "duvel.timeline" ? 0.0 : 8.0
                let point = NSPoint(x: frame.minX + inset + (frame.width - 2 * inset) * fraction, y: frame.midY)
                try mouse(.leftMouseDown, at: view.accessibilityIdentifier() == "duvel.timeline" ? NSPoint(x: frame.midX, y: frame.midY) : point)
                try mouse(.leftMouseDragged, at: point)
                try mouse(.leftMouseUp, at: point)
                await settle(0.2)
            }
            @MainActor func numericValue(of view: NSAccessibilityProtocol) -> Double? {
                if let number = view.accessibilityValue() as? NSNumber { return number.doubleValue }
                guard let text = view.accessibilityValue() as? String else { return nil }
                if text.hasSuffix("%"), let percent = Double(text.dropLast()) { return percent / 100 }
                return Double(text)
            }
            @MainActor func exerciseControls(_ renderer: String, captureChrome: Bool = false) async throws {
                guard let hosting = window.contentView?.subviews.compactMap({ $0 as? NSHostingView<PlayerChrome> }).first else {
                    throw NSError(domain: "Smoke", code: 6, userInfo: [NSLocalizedDescriptionKey: "\(renderer) controls hosting"])
                }
                let controls = sliders(in: hosting)
                guard let volume = controls.first(where: { $0.maxValue == 1 && $0.bounds.width < 100 }),
                      let timeline = controls.first(where: { $0.accessibilityIdentifier() == "duvel.timeline" }) else {
                    throw NSError(domain: "Smoke", code: 10, userInfo: [NSLocalizedDescriptionKey: "\(renderer) playback controls"])
                }
                try await check("\(renderer) elapsed and remaining labels") {
                    let times = (timeline.accessibilityValueDescription() ?? "").split(separator: " ")
                        .filter { $0.contains(":") }.map { $0.split(separator: ":").compactMap { Double($0) }.reduce(0) { $0 * 60 + $1 } }
                    return times.count == 2 && abs(times[0] - player.position) <= 1.01 &&
                        abs(times[1] - max(0, player.duration - player.position)) <= 1.01
                }
                @MainActor func pressMute() throws {
                    // SwiftUI draws the speaker button directly beside the AppKit volume slider.
                    let frame = window.convertFromScreen(volume.accessibilityFrame())
                    let point = NSPoint(x: frame.minX - 21, y: frame.midY)
                    try mouse(.leftMouseDown, at: point)
                    try mouse(.leftMouseUp, at: point)
                }
                let oldVolume = player.volume
                let oldMuted = player.muted
                if oldMuted {
                    try pressMute()
                    try await check("\(renderer) initial unmute") { !player.muted }
                }
                let requestedVolume = oldVolume < 0.55 ? 0.7 : 0.35
                try await click(requestedVolume, in: volume)
                try await check("\(renderer) volume slider input") { abs(player.volume - requestedVolume) < 0.08 }
                try await check("\(renderer) volume slider value") { abs(volume.doubleValue - player.volume) < 0.08 }
                try pressMute()
                try await check("\(renderer) mute button") { player.muted }
                try pressMute()
                try await check("\(renderer) unmute button") { !player.muted }
                try await click(oldVolume, in: volume)
                print("Volume: \(oldVolume) restored=\(player.volume) slider=\(volume.doubleValue)")
                try await check("\(renderer) volume restored") { abs(player.volume - oldVolume) < 0.08 }
                if oldMuted {
                    try pressMute()
                    try await check("\(renderer) mute restored") { player.muted }
                }
                if captureChrome {
                    await settle(0.1)
                    try captureControls(window)
                }
            }
            @MainActor func exerciseTracks(replacingWith sdr: URL, includeAppleHandoffs: Bool = true) async throws {
                // Generated multi-program media exercises discovery and real selection changes.
                player.open(URL(fileURLWithPath: "tracks.mkv"))
                try await check("audio and subtitle track discovery") {
                    player.audioTracks.count == 2 && player.subtitleTracks.count == 2 &&
                        player.audioTracks.contains { $0.title == "English AAC" } &&
                        player.audioTracks.contains { $0.title == "French AAC" } &&
                        player.subtitleTracks.contains { $0.title == "English subtitles" } &&
                        player.subtitleTracks.contains { $0.title == "French subtitles" } &&
                        player.selectedAudioID != nil
                }
                try press(32)
                try await check("multi-track playback paused") { player.paused }
                guard let englishAudio = player.audioTracks.first(where: { $0.title == "English AAC" }),
                      let frenchAudio = player.audioTracks.first(where: { $0.title == "French AAC" }),
                      let englishSubtitles = player.subtitleTracks.first(where: { $0.title == "English subtitles" }),
                      let frenchSubtitles = player.subtitleTracks.first(where: { $0.title == "French subtitles" }) else {
                    throw NSError(domain: "Smoke", code: 11, userInfo: [NSLocalizedDescriptionKey: "generated track identities"])
                }
                player.selectAudio(frenchAudio.id)
                try await check("audio track switch") { player.selectedAudioID == frenchAudio.id }
                player.selectAudio(englishAudio.id)
                try await check("audio track switch back") { player.selectedAudioID == englishAudio.id }
                if includeAppleHandoffs {
                    try press(NSF12FunctionKey)
                    try await appleRendering("multi-track Apple rendering")
                    player.selectAudio(frenchAudio.id)
                    try await check("audio selection hands off from Apple") {
                        !player.appleActive && player.paused && player.selectedAudioID == frenchAudio.id
                    }
                    player.selectAudio(englishAudio.id)
                    try await check("audio restored after Apple handoff") { player.selectedAudioID == englishAudio.id }
                }
                player.selectSubtitle(frenchSubtitles.id)
                try await check("subtitle track switch") { player.selectedSubtitleID == frenchSubtitles.id }
                player.selectSubtitle(englishSubtitles.id)
                try await check("subtitle track switch back") { player.selectedSubtitleID == englishSubtitles.id }
                player.selectSubtitle(nil)
                try await check("subtitles Off") { player.selectedSubtitleID == nil }
                if includeAppleHandoffs {
                    try press(NSF12FunctionKey)
                    try await appleRendering("Apple rendering with subtitles Off")
                    try await check("Apple preserves subtitles Off") { player.selectedSubtitleID == nil }
                    player.selectSubtitle(frenchSubtitles.id)
                    try await check("subtitle selection hands off from Apple") {
                        !player.appleActive && player.paused && player.selectedSubtitleID == frenchSubtitles.id
                    }
                }

                // A replacement must not expose selections belonging to the previous file.
                player.open(sdr)
                guard player.audioTracks.isEmpty && player.subtitleTracks.isEmpty &&
                        player.selectedAudioID == nil && player.selectedSubtitleID == nil else {
                    throw NSError(domain: "Smoke", code: 12, userInfo: [NSLocalizedDescriptionKey: "track state cleared on replacement"])
                }
                try await check("SDR reopened") {
                    player.diagnostics.contains("decoder=h264") && player.diagnostics.contains("/12.0s")
                }
                try await check("replacement has no stale tracks") {
                    player.audioTracks.isEmpty && player.subtitleTracks.isEmpty
                }
            }
            if ProcessInfo.processInfo.environment["DUVEL_TRACKS_ONLY"] == "1" {
                try await exerciseTracks(replacingWith: URL(fileURLWithPath: "SDR.mov"), includeAppleHandoffs: false)
                print("PASS: playback tracks")
                NSApp.terminate(nil)
                return
            }
            try press(NSF6FunctionKey)
            await settle(0.2)
            try press(NSF6FunctionKey)
            try press(32)
            try await check("pause") { player.paused }

            // Exercise the real SwiftUI hit targets, not Player's seek API.
            guard let hosting = window.contentView?.subviews.compactMap({ $0 as? NSHostingView<PlayerChrome> }).first else {
                throw NSError(domain: "Smoke", code: 8, userInfo: [NSLocalizedDescriptionKey: "timeline hosting"])
            }
            await settle(0.3)
            try captureControls(window)
            guard let timeline = sliders(in: hosting).first(where: { $0.accessibilityIdentifier() == "duvel.timeline" }),
                  player.seekable, player.duration > 0 else {
                throw NSError(domain: "Smoke", code: 9, userInfo: [NSLocalizedDescriptionKey: "seekable timeline"])
            }
            let scrubTarget = player.duration * 0.65
            try await click(0.65, in: timeline)
            print("Scrub: paused=\(player.paused) position=\(player.position) slider=\(numericValue(of: timeline) ?? -1)")
            try captureControls(window)
            try await check("UI scrubber seeks while paused") {
                player.paused && abs(player.position - scrubTarget) < 0.6 &&
                    abs((numericValue(of: timeline) ?? -1) - scrubTarget) < 0.6
            }
            try await exerciseControls("mpv", captureChrome: true)

            // Real menu equivalents must hand off the same clip, time and pause intent.
            let handoff = player.position
            try press(NSF12FunctionKey)
            try await appleRendering("F12 Apple presentation", requireRendering: false, expectedWidth: 3840, expectedHeight: 2160)
            try await samePausedPosition("F12 preserves paused time", handoff)
            try await exerciseControls("Apple")
            try await click(0.10, in: timeline)
            let early = player.duration * 0.10
            try await check("Apple backward scrub while paused") { player.paused && abs(player.position - early) < 0.25 }
            player.seek(1)
            try await check("Apple relative seek") { player.position > early + 0.6 }
            let seekHandoff = player.position
            try press(NSF10FunctionKey)
            try await check("F10 returns to mpv Dolby Vision") {
                !player.appleActive && player.mode == .dolbyVision && player.apple.layer.isHidden &&
                    player.diagnostics.contains("gpu-next")
            }
            try await samePausedPosition("F10 preserves paused time", seekHandoff)
            try press(NSF12FunctionKey)
            try await appleRendering("second Apple presentation", requireRendering: false)
            try press(NSF11FunctionKey)
            try await check("F11 returns to mpv automatic") {
                !player.appleActive && player.mode == .automatic && player.diagnostics.contains("gpu-next")
            }
            try await samePausedPosition("F11 preserves paused time", seekHandoff)

            // Progress is based on media time, not merely a scheduled sample.
            try press(NSF12FunctionKey)
            try await appleRendering("Apple progress start")
            player.togglePause()
            let progressStart = player.position
            try await check("Apple playback progress") { !player.paused && player.position > progressStart + 0.2 }
            player.togglePause()
            try await check("Apple pause") { player.paused }
            try press(NSF11FunctionKey)
            try await check("automatic after Apple progress") { !player.appleActive && player.paused }

            // Repeated requests also exercise stale ready/failure callbacks during handoff.
            for iteration in 0..<3 {
                let before = player.position
                try press(NSF12FunctionKey)
                try await appleRendering("rapid Apple switch \(iteration)", requireRendering: false)
                try await samePausedPosition("rapid Apple time \(iteration)", before)
                try press(iteration.isMultiple(of: 2) ? NSF10FunctionKey : NSF11FunctionKey)
                try await check("rapid mpv switch \(iteration)") { !player.appleActive && player.paused }
                try await samePausedPosition("rapid mpv time \(iteration)", before)
            }

            let oldSize = layer.drawableSize
            let width: CGFloat = window.frame.width == 824 ? 896 : 824
            window.setContentSize(NSSize(width: width, height: 464))
            try await check("paused resize") { layer.drawableSize != oldSize && layer.drawableSize.width > 1 }
            await settle(0.25)
            player.togglePause()
            try await check("resume") { !player.paused }
            player.seek(1)
            for (key, mode) in zip(NSF8FunctionKey...NSF11FunctionKey, [PictureMode.sdr, .hdr10, .dolbyVision, .automatic]) {
                let swaps = duvel_frames(surface)
                try press(key)
                try await check("\(mode) presentation") { player.mode == mode && duvel_frames(surface) > swaps + 8 }
                let hdr = mode == .hdr10 || mode == .dolbyVision
                try await check("observed \(mode) transfer") {
                    let target = player.diagnostics.components(separatedBy: "target=").last?.components(separatedBy: " | ").first
                    let comparing = mode == .sdr || mode == .hdr10
                    return target?.hasSuffix(hdr ? "/pq" : "/gamma2.2") == true &&
                        layer.wantsExtendedDynamicRangeContent == hdr &&
                        player.diagnostics.contains(comparing ? "comparison=on" : "comparison=off")
                }
                report(mode.rawValue)
            }
            try press(NSF7FunctionKey)
            try await check("software decoding") { !player.diagnostics.contains("videotoolbox") && player.diagnostics.contains("gpu-next") }
            report("Software")
            player.toggleHardware()
            try await check("hardware return") { player.diagnostics.contains("videotoolbox") }
            try press(102) // F
            try await check("fullscreen") { window.styleMask.contains(.fullScreen) && layer.drawableSize.width > width * window.backingScaleFactor }
            await settle(0.9)
            report("Fullscreen")
            window.toggleFullScreen(nil)
            try await check("fullscreen exit") { !window.styleMask.contains(.fullScreen) }
            await settle(0.9)
            window.miniaturize(nil)
            try await check("minimize") { window.isMiniaturized }
            window.deminiaturize(nil)
            let swaps = duvel_frames(surface)
            try await check("restore") { !window.isMiniaturized && duvel_frames(surface) > swaps + 3 }
            let sdr = URL(fileURLWithPath: "SDR.mov")
            player.open(sdr)
            player.open(URL(fileURLWithPath: "PQ test.mov"))
            player.open(sdr)
            try await check("SDR replacement") {
                duvel_frames(surface) > swaps + 14 && player.diagnostics.contains("decoder=h264") &&
                    player.diagnostics.contains("input=bt.709/bt.709/") && !layer.wantsExtendedDynamicRangeContent
            }
            report("SDR")
            try press(NSF12FunctionKey)
            try await appleRendering("SDR H264 Apple rendering", expectedWidth: 1280, expectedHeight: 720)
            let sdrStart = player.position
            try await check("SDR Apple progress") { player.position > sdrStart + 0.2 }
            try press(102)
            try await check("Apple fullscreen") {
                window.styleMask.contains(.fullScreen) && !player.apple.layer.isHidden &&
                    player.apple.diagnostics.contains("status=rendering")
            }
            await settle(0.9)
            report("Apple Fullscreen")
            window.toggleFullScreen(nil)
            try await check("Apple fullscreen exit") { !window.styleMask.contains(.fullScreen) }
            await settle(0.9)
            try press(NSF11FunctionKey)
            try await check("SDR return") { !player.appleActive && player.diagnostics.contains("decoder=h264") }

            // Generated H264/AAC in a local Matroska container exercises demuxing and audio.
            let mkv = URL(fileURLWithPath: "local test.mkv")
            player.open(mkv)
            try await check("MKV mpv decode") {
                player.diagnostics.contains("decoder=h264") && player.diagnostics.contains("/8.0s")
            }
            try press(NSF12FunctionKey)
            try await appleRendering("MKV Apple rendering")
            try await check("quiet AAC reaches Apple audio renderer") {
                player.apple.diagnostics.contains("audio=rendering")
            }
            report("MKV AAC")
            let mkvSeek = player.position
            player.seek(1)
            try await check("MKV Apple seek") { player.position > mkvSeek + 0.6 }
            try press(NSF10FunctionKey)
            try await check("MKV F10 return") {
                !player.appleActive && player.mode == .dolbyVision && player.diagnostics.contains("decoder=h264")
            }
            try press(NSF12FunctionKey)
            try await appleRendering("MKV second Apple rendering")
            try press(NSF11FunctionKey)
            try await check("MKV automatic return") { !player.appleActive && player.mode == .automatic }

            try await exerciseTracks(replacingWith: sdr)
            player.seek(30)
            try await check("end of file") { player.paused }
            let finalSwaps = duvel_frames(surface)
            try press(32)
            try await check("replay") { !player.paused && duvel_frames(surface) > finalSwaps + 5 }

            // Optional public conformance fixtures; generic coverage never depends on them.
            if let fixture = ProcessInfo.processInfo.environment["DUVEL_DV5"], !fixture.isEmpty,
               (window.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1 {
                let directory = URL(fileURLWithPath: fixture, isDirectory: false).deletingLastPathComponent()
                let profile7 = directory.appendingPathComponent("dovi-p7-hvce.mp4")
                if FileManager.default.fileExists(atPath: profile7.path) {
                    try press(NSF11FunctionKey)
                    player.open(profile7)
                    try await check("DV7 automatic fallback") {
                        !player.appleActive && player.error == nil && player.mode == .automatic &&
                            player.diagnostics.contains("dv=7") && player.diagnostics.contains("gpu-next")
                    }
                    try press(NSF12FunctionKey)
                    try await check("DV7 explicit fallback is not Apple", allowingError: true) {
                        !player.appleActive && player.error == "Apple playback unavailable: unsupported Dolby Vision profile; using gpu-next." &&
                            player.diagnostics.contains("dv=7") && player.diagnostics.contains("gpu-next") &&
                            !player.diagnostics.contains("vo=apple")
                    }
                    report("DV7 fallback")
                }
                let profile81 = directory.appendingPathComponent("dovi-p81.mp4")
                if FileManager.default.fileExists(atPath: profile81.path) {
                    try press(NSF11FunctionKey)
                    player.open(profile81)
                    if #available(macOS 27.0, *) {
                        try await appleRendering("DV8.1 automatic Apple rendering", expectedMode: .automatic)
                        try await check("DV8.1 profile") { player.apple.diagnostics.contains("dv=8") }
                        try press(NSF11FunctionKey)
                        try await check("DV8.1 return") { !player.appleActive && player.mode == .automatic }
                    } else {
                        try await check("DV8.1 automatic fallback") {
                            !player.appleActive && player.error == nil && player.mode == .automatic &&
                                player.diagnostics.contains("dv=8") && player.diagnostics.contains("gpu-next")
                        }
                        try press(NSF12FunctionKey)
                        try await check("DV8.1 explicit fallback is not Apple", allowingError: true) {
                            !player.appleActive && player.error == "Apple playback unavailable: unsupported Dolby Vision profile; using gpu-next." &&
                                player.diagnostics.contains("dv=8") && player.diagnostics.contains("gpu-next") &&
                                !player.diagnostics.contains("vo=apple")
                        }
                        report("DV8.1 fallback")
                    }
                }
                try press(NSF11FunctionKey)
                player.open(URL(fileURLWithPath: fixture, isDirectory: false))
                try await appleRendering("DV5 automatic Apple rendering", expectedMode: .automatic,
                                         expectedWidth: 1024, expectedHeight: 576, expectedPQ: true)
                try await check("DV5 normalized origin and profile") {
                    abs(player.position) < 0.25 && player.apple.diagnostics.contains("dv=5")
                }
                report("DV5 automatic normalized origin")
                let dv5Start = player.position
                player.seek(1)
                try await check("DV5 exact relative seek") { abs(player.position - (dv5Start + 1)) < 0.25 }
                try press(32)
                try await check("DV5 paused after seek") { player.paused }
                let dv5Seek = player.position
                report("DV5 seek plus one paused")
                try press(NSF10FunctionKey)
                try await check("DV5 F10 mpv postfilter") {
                    !player.appleActive && player.mode == .dolbyVision &&
                        player.diagnostics.contains("post-filter=dolbyvision")
                }
                try await samePausedPosition("DV5 F10 normalized timestamp", dv5Seek)
                try await check("DV5 F10 observed mpv video pts") {
                    guard let field = player.diagnostics.components(separatedBy: "pts=").last?
                        .components(separatedBy: " ").first,
                          let pts = Double(field) else { return false }
                    return abs(pts - dv5Seek) < 0.25
                }
                report("DV5 F10 normalized timestamp")
                try press(NSF12FunctionKey)
                try await appleRendering("DV5 final Apple rendering", requireRendering: false,
                                         expectedWidth: 1024, expectedHeight: 576, expectedPQ: true)
                try await check("DV5 final profile") { player.apple.diagnostics.contains("dv=5") }
                try await samePausedPosition("DV5 F12 normalized timestamp", dv5Seek)
                report("DV5 F12 normalized timestamp")
            }
            if !player.appleActive {
                player.open(mkv)
                await settle(0.4)
                try await check("shutdown MKV loaded") {
                    player.diagnostics.contains("decoder=h264") && player.diagnostics.contains("/8.0s")
                }
                try press(NSF12FunctionKey)
                try await appleRendering("active Apple shutdown")
            }
            print("PASS: playback")
        } catch {
            report("FAIL: \(error.localizedDescription)")
        }
        fflush(stdout)
        NSApp.terminate(nil)
    }
}
