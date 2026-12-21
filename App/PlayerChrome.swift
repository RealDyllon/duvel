import AppKit
import Metal
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class InterfaceState: ObservableObject {
    let player: Player
    let layer: CAMetalLayer
    var surface: OpaquePointer?
    @Published var isFullscreen = false
    @Published var showingDiagnostics = false

    init(player: Player, layer: CAMetalLayer, surface: OpaquePointer) {
        self.player = player
        self.layer = layer
        self.surface = surface
    }

    var diagnostics: String {
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        let currentHeadroom = screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
        let potentialHeadroom = screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1
        if player.appleActive {
            return """
            \(player.diagnostics.replacingOccurrences(of: " | ", with: "\n"))

            Requested mode: \(player.mode.title)
            Display: \(screen?.localizedName ?? "unavailable")
            EDR headroom: \(String(format: "%.2f", currentHeadroom))× current / \(String(format: "%.2f", potentialHeadroom))× potential
            """
        }
        let colorSpace: String
        if let name = layer.colorspace?.name {
            colorSpace = name as String
        } else {
            colorSpace = "default"
        }
        let frames = surface.map { duvel_frames($0) } ?? 0
        return """
        \(player.diagnostics.replacingOccurrences(of: " | ", with: "\n"))

        Requested mode: \(player.mode.title)
        Display: \(screen?.localizedName ?? "unavailable")
        Metal format: \(pixelFormatName(layer.pixelFormat))
        Layer color space: \(colorSpace)
        Layer EDR: \(layer.wantsExtendedDynamicRangeContent ? "enabled" : "disabled")
        EDR headroom: \(String(format: "%.2f", currentHeadroom))× current / \(String(format: "%.2f", potentialHeadroom))× potential
        Drawable: \(Int(layer.drawableSize.width)) × \(Int(layer.drawableSize.height)) @ \(String(format: "%.2f", layer.contentsScale))×
        Swap calls: \(frames)
        """
    }

    private func pixelFormatName(_ format: MTLPixelFormat) -> String {
        switch format {
        case .bgra8Unorm: return "BGRA8 unorm"
        case .bgra8Unorm_srgb: return "BGRA8 sRGB"
        case .rgba16Float: return "RGBA16 float"
        case .bgr10a2Unorm: return "BGR10A2 unorm"
        case .rgb10a2Unorm: return "RGB10A2 unorm"
        case .bgr10_xr: return "BGR10 XR"
        case .bgr10_xr_srgb: return "BGR10 XR sRGB"
        default: return "raw value \(format.rawValue)"
        }
    }
}

private enum ChromeFocus: Hashable {
    case mute, volume, skipBack, playPause, skipForward
    case audio, subtitles, dynamicRange, fullscreen, more
}

private enum TrackMenuKind {
    case audio, subtitles
}

struct PlaybackLoadingView: View {
    @ObservedObject var player: Player

    private var isVisible: Bool {
        player.error == nil && (player.isLoading || player.buffering)
    }

    var body: some View {
        Group {
            if isVisible {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(player.isLoading ? "Opening media…" : "Buffering…")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(.regularMaterial, in: Capsule())
                .overlay {
                    Capsule().stroke(.white.opacity(0.16), lineWidth: 1)
                }
                .padding(.top, 24)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("playbackLoadingIndicator")
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.15), value: isVisible)
    }
}

struct PlayerChrome: View {
    @ObservedObject var model: InterfaceState
    @ObservedObject var player: Player
    let onOpen: () -> Void
    let onOpenDirect: () -> Void
    let onOpenDroppedURL: (URL) -> Void
    let onHome: () -> Void
    let onFullscreen: () -> Void

    @State private var scrubbing = false
    @State private var chromeVisible = true
    @State private var lastInteraction = Date()
    @State private var menuDepth = 0
    @FocusState private var focus: ChromeFocus?
    private let hideTimer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geometry in
            VStack {
                diagnosticsOverlay

                Spacer()

                errorOverlay

                controlsOverlay(width: geometry.size.width)
                    .opacity(chromeVisible ? 1 : 0)
                    .allowsHitTesting(chromeVisible)
                    .accessibilityHidden(!chromeVisible)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { revealChrome() }
            }
            .onHover { inside in
                if inside { revealChrome() }
            }
            .onTapGesture { revealChrome() }
        }
        .background(Color.clear)
        .onReceive(hideTimer) { _ in updateChromeVisibility() }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            menuDepth += 1
            revealChrome()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            menuDepth = max(0, menuDepth - 1)
            revealChrome()
        }
        .onChange(of: player.paused) { revealChrome() }
        .onChange(of: player.hasMedia) { revealChrome() }
        .onChange(of: player.volume) { revealChrome() }
        .onChange(of: scrubbing) { revealChrome() }
        .onChange(of: focus) { revealChrome() }
        .onChange(of: model.showingDiagnostics) { revealChrome() }
        .onDrop(of: [.fileURL, .url, .plainText], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) ||
                provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        onOpenDroppedURL(url)
                    }
                }
                return true
            }
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                guard let text else { return }
                Task { @MainActor in
                    if let resource = MediaResource.direct(text) {
                        onOpenDroppedURL(resource.url)
                    }
                }
            }
            return true
        }
    }

    @ViewBuilder
    private var diagnosticsOverlay: some View {
        if model.showingDiagnostics {
            HStack {
                Spacer()
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    ScrollView {
                        Text(model.diagnostics)
                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: 520, maxHeight: 280)
                    .padding(14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding(18)
                }
            }
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var errorOverlay: some View {
        if let error = player.error {
            Text(error)
                .font(.callout)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(12)
                .background(.red.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
                .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private func controlsOverlay(width: Double) -> some View {
        if player.hasMedia {
            VStack(spacing: 8) {
                PlaybackTimeline(player: player, scrubbing: $scrubbing)
                    .frame(maxWidth: .infinity)
                controlRow(compact: width < 680, narrow: width < 430)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(.white.opacity(0.12), lineWidth: 1)
            }
            .environment(\.colorScheme, .dark)
            .frame(maxWidth: 650)
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
        }
    }

    private func controlRow(compact: Bool, narrow: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                chromeButton(
                    player.muted ? "Unmute" : "Mute",
                    systemImage: player.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    identifier: "duvel.mute",
                    focus: .mute
                ) {
                    player.toggleMute()
                }
                if !compact {
                    Slider(value: Binding(
                        get: { player.volume },
                        set: { player.setVolume($0) }
                    ), in: 0...1) {
                        Text("Volume")
                    }
                    .labelsHidden()
                    .tint(.white)
                    .controlSize(.small)
                    .frame(width: 76)
                    .focused($focus, equals: .volume)
                    .accessibilityLabel("Volume")
                    .accessibilityIdentifier("duvel.volume")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 12) {
                chromeButton("Back 5 seconds", systemImage: "gobackward.5", identifier: "duvel.skipBack", focus: .skipBack) {
                    player.seek(-5)
                }
                Button {
                    revealChrome()
                    player.togglePause()
                } label: {
                    Image(systemName: player.paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .frame(width: 38, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ChromeButtonStyle())
                .focused($focus, equals: .playPause)
                .accessibilityLabel(player.paused ? "Play" : "Pause")
                .accessibilityIdentifier("duvel.playPause")
                .help(player.paused ? "Play" : "Pause")
                chromeButton("Forward 5 seconds", systemImage: "goforward.5", identifier: "duvel.skipForward", focus: .skipForward) {
                    player.seek(5)
                }
            }

            HStack(spacing: 5) {
                if !player.audioTracks.isEmpty {
                    trackMenu(.audio, compact: compact)
                }
                trackMenu(.subtitles, compact: compact)

                Menu {
                    ForEach(PictureMode.allCases, id: \.self) { mode in
                        Button {
                            revealChrome()
                            player.select(mode)
                        } label: {
                            HStack {
                                Text(mode.title)
                                if player.mode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "circle.lefthalf.filled")
                        Text(player.mode.compactTitle)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .frame(minHeight: 28)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .focused($focus, equals: .dynamicRange)
                .accessibilityLabel("Dynamic range")
                .accessibilityValue(player.mode.title)
                .accessibilityIdentifier("duvel.dynamicRange")
                .help("Dynamic range (F8–F12)")

                if !narrow {
                    chromeButton(
                        model.isFullscreen ? "Exit Full Screen" : "Enter Full Screen",
                        systemImage: model.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                        identifier: "duvel.fullscreen",
                        focus: .fullscreen,
                        action: onFullscreen
                    )

                    Menu {
                        Section("Open") {
                            Button("Home", systemImage: "house", action: onHome)
                            Button("Open Movie…", action: onOpen)
                            Button("Open Direct URL…", action: onOpenDirect)
                            Button("WebDAV Browser…", systemImage: "network", action: toggleWebDAVBrowser)
                        }
                        Section("Playback") {
                            subtitleOptions
                            Button("Toggle Hardware Decoding") {
                                player.toggleHardware()
                            }
                            Button(model.showingDiagnostics ? "Hide Diagnostics" : "Show Diagnostics") {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    model.showingDiagnostics.toggle()
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 28, height: 28)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .focused($focus, equals: .more)
                    .accessibilityLabel("More player controls")
                    .accessibilityIdentifier("duvel.more")
                    .help("More player controls")
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .foregroundStyle(.white)
        .frame(minHeight: 36)
    }

    private func chromeButton(
        _ label: String,
        systemImage: String,
        identifier: String,
        focus focusValue: ChromeFocus,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            revealChrome()
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(ChromeButtonStyle())
        .focused($focus, equals: focusValue)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
        .help(label)
    }

    private var subtitleOptions: some View {
        Menu("Subtitle Options", systemImage: "textformat.size") {
            Picker("Size", selection: $player.subtitleStyle.size) {
                ForEach([75, 90, 100, 110, 125, 150, 200], id: \.self) { size in
                    Text("\(size)%").tag(size)
                }
            }
            Picker("Font", selection: $player.subtitleStyle.font) {
                ForEach(SubtitleStyle.Font.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Toggle("Bold", isOn: $player.subtitleStyle.bold)
            Picker("Text Color", selection: $player.subtitleStyle.color) {
                ForEach(SubtitleStyle.TextColor.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Background", selection: $player.subtitleStyle.background) {
                ForEach(SubtitleStyle.Background.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Divider()
            Button("Reset to Defaults") { player.subtitleStyle = SubtitleStyle() }
                .disabled(player.subtitleStyle == SubtitleStyle())
        }
        .pickerStyle(.menu)
    }

    private func trackMenu(_ kind: TrackMenuKind, compact: Bool) -> some View {
        let tracks = kind == .audio ? player.audioTracks : player.subtitleTracks
        let selectedID = kind == .audio ? player.selectedAudioID : player.selectedSubtitleID
        let fallback = kind == .audio ? "Audio" : "Off"
        let selected = tracks.first(where: { $0.id == selectedID })

        return Menu {
            if kind == .subtitles {
                Button {
                    revealChrome()
                    player.selectSubtitle(nil)
                } label: {
                    trackChoiceLabel("Off", selected: selectedID == nil)
                }
                if !tracks.isEmpty { Divider() }
            }
            ForEach(tracks, id: \.id) { track in
                Button {
                    revealChrome()
                    switch kind {
                    case .audio: player.selectAudio(track.id)
                    case .subtitles: player.selectSubtitle(track.id)
                    }
                } label: {
                    trackChoiceLabel(track.menuTitle, selected: selectedID == track.id)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: kind == .audio ? "waveform" : "captions.bubble")
                if !compact {
                    Text(selected?.title ?? fallback)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 64, alignment: .leading)
                }
            }
            .font(.system(size: 12, weight: .medium))
            .frame(minWidth: 28, minHeight: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .focused($focus, equals: kind == .audio ? ChromeFocus.audio : .subtitles)
        .accessibilityLabel(kind == .audio ? "Audio track" : "Subtitle track")
        .accessibilityValue(selected?.menuTitle ?? fallback)
        .accessibilityIdentifier(kind == .audio ? "duvel.audio" : "duvel.subtitles")
        .help(kind == .audio ? "Audio track" : "Subtitle track")
    }

    private func trackChoiceLabel(_ title: String, selected: Bool) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            if selected { Image(systemName: "checkmark") }
        }
    }

    private func toggleWebDAVBrowser() {
        NotificationCenter.default.post(name: .duvelToggleBrowser, object: nil)
    }

    private func revealChrome() {
        lastInteraction = Date()
        if !chromeVisible {
            withAnimation(.easeInOut(duration: 0.15)) {
                chromeVisible = true
            }
        }
    }

    private func updateChromeVisibility() {
        let canHide = player.hasMedia && !player.paused && !scrubbing &&
            focus == nil && menuDepth == 0 && !model.showingDiagnostics
        if canHide, Date().timeIntervalSince(lastInteraction) >= 3 {
            if chromeVisible {
                withAnimation(.easeInOut(duration: 0.2)) {
                    chromeVisible = false
                }
            }
        } else if !canHide && !chromeVisible {
            withAnimation(.easeInOut(duration: 0.15)) {
                chromeVisible = true
            }
        }
    }
}

private struct ChromeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .background(.white.opacity(configuration.isPressed ? 0.16 : 0), in: Circle())
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

private extension PictureMode {
    var compactTitle: String {
        switch self {
        case .sdr: return "SDR"
        case .hdr10: return "HDR10"
        case .dolbyVision: return "DV HDR"
        case .automatic: return "Auto"
        case .apple: return "Apple"
        }
    }

    var title: String {
        switch self {
        case .sdr: return "SDR"
        case .hdr10: return "HDR10"
        case .dolbyVision: return "Dolby Vision → HDR (libplacebo)"
        case .automatic: return "Automatic (libplacebo)"
        case .apple: return "Apple Native (Experimental)"
        }
    }
}
