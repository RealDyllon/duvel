import AppKit
import Combine
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let duvelToggleBrowser = Notification.Name("duvelToggleBrowser")
}

private final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@main
enum DuvelApp {
    @MainActor static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private var window: NSWindow?
    private var videoView: MetalVideoView?
    private var appleVideoView: AppleVideoView?
    private var hostingView: NSHostingView<PlayerChrome>?
    private var homeHostingView: NSHostingView<AppHomeView>?
    private var loadingHostingView: PassthroughHostingView<PlaybackLoadingView>?
    private var browserHostingView: NSHostingView<DAVBrowser>?
    #if SMOKE || DIRECT_SMOKE || DAV_SMOKE
    private let recentMedia = RecentMediaModel(defaults: nil)
    #else
    private let recentMedia = RecentMediaModel()
    #endif
    private var homeObserver: AnyCancellable?
    private var playbackResume: PlaybackResumeModel?
    private var browserModel: DAVBrowserModel?
    private weak var browserReturnFocus: NSResponder?
    private var browserVisible = false
    private var browserObserver: NSObjectProtocol?
    private var metalLayer: CAMetalLayer?
    private var surface: OpaquePointer?
    private var player: Player?
    private var interface: InterfaceState?
    private let directURLPanel = DirectURLPanel()
    private let davStore = DAVStore()
    private var shortcutMonitor: Any?
    private var pendingURL: URL?
    private var openRequest: UInt64 = 0
    private var terminationRequested = false
    private var cleanedUp = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        installDirectURLShortcuts()

        let layer = DuvelMetalLayer()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Duvel"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.minSize = NSSize(width: 640, height: 400)
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("DuvelMainWindow")
        window.delegate = self

        let container = NSView(frame: window.contentLayoutRect)
        container.autoresizingMask = [.width, .height]
        window.contentView = container

        let videoView = MetalVideoView(metalLayer: layer) { [weak self] in
            self?.publishSurfaceState()
        }
        videoView.frame = container.bounds
        videoView.autoresizingMask = [.width, .height]
        container.addSubview(videoView)

        guard let surface = duvel_create(Unmanaged.passUnretained(layer).toOpaque()) else {
            NSAlert(error: NSError(domain: "Duvel", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The video surface could not be created."
            ])).runModal()
            NSApp.terminate(nil)
            return
        }

        let player = Player(surface: surface)
        let interface = InterfaceState(player: player, layer: layer, surface: surface)

        let appleVideoView = AppleVideoView(layer: player.apple.layer)
        appleVideoView.frame = container.bounds
        appleVideoView.autoresizingMask = [.width, .height]
        container.addSubview(appleVideoView, positioned: .above, relativeTo: videoView)

        let hostingView = NSHostingView(rootView: PlayerChrome(
            model: interface,
            player: player,
            onOpen: { [weak self] in self?.presentOpenPanel() },
            onOpenDirect: { [weak self] in self?.presentDirectURL() },
            onOpenDroppedURL: { [weak self] url in self?.open(url) },
            onHome: { [weak self] in self?.showHome() },
            onFullscreen: { [weak self] in self?.window?.toggleFullScreen(nil) }
        ))
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        hostingView.layer?.backgroundColor = .clear
        container.addSubview(hostingView)

        let homeHostingView = NSHostingView(rootView: AppHomeView(
            player: player,
            recents: recentMedia,
            onOpen: { [weak self] in self?.presentOpenPanel() },
            onOpenURL: { [weak self] in self?.presentDirectURL() },
            onOpenWebDAV: { [weak self] in self?.setBrowserVisible(true) },
            onOpenRecent: { [weak self] recent in self?.openRecent(recent) },
            onResume: { [weak self] in self?.resumePlayback() }
        ))
        homeHostingView.clipsToBounds = true
        homeHostingView.frame = container.bounds
        homeHostingView.autoresizingMask = [.width, .height]
        homeHostingView.layer?.backgroundColor = .clear
        container.addSubview(homeHostingView, positioned: .above, relativeTo: hostingView)

        let loadingHostingView = PassthroughHostingView(rootView: PlaybackLoadingView(player: player))
        loadingHostingView.frame = container.bounds
        loadingHostingView.autoresizingMask = [.width, .height]
        loadingHostingView.layer?.backgroundColor = .clear
        container.addSubview(loadingHostingView, positioned: .above, relativeTo: homeHostingView)

        self.window = window
        self.videoView = videoView
        self.appleVideoView = appleVideoView
        self.hostingView = hostingView
        self.homeHostingView = homeHostingView
        self.loadingHostingView = loadingHostingView
        self.metalLayer = layer
        self.surface = surface
        self.player = player
        self.interface = interface
        playbackResume = PlaybackResumeModel(player: player, recents: recentMedia)
        homeObserver = recentMedia.$homeRequested
            .combineLatest(player.$hasMedia)
            .sink { [weak self] requested, hasMedia in
                guard let self else { return }
                self.homeHostingView?.isHidden = !(requested || !hasMedia)
                if requested, hasMedia, !player.paused {
                    player.togglePause()
                }
            }

        #if DAV_SMOKE
        let browserModel = DAVBrowserModel(
            player: player,
            store: DAVStore.davSmoke,
            client: DAVClient(configuration: .davSmoke),
            willOpen: { [weak self] in self?.prepareForOpen() }
        )
        #else
        let browserModel = DAVBrowserModel(
            player: player,
            willOpen: { [weak self] in self?.prepareForOpen() }
        )
        #endif
        let browserHostingView = NSHostingView(rootView: DAVBrowser(
            model: browserModel,
            close: { [weak self] in self?.setBrowserVisible(false) }
        ))
        browserHostingView.isHidden = true
        browserHostingView.autoresizingMask = [.minXMargin, .height]
        container.addSubview(browserHostingView, positioned: .above, relativeTo: hostingView)
        self.browserModel = browserModel
        self.browserHostingView = browserHostingView
        updateBrowserFrame()

        browserObserver = NotificationCenter.default.addObserver(
            forName: .duvelToggleBrowser,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.toggleBrowser() }
        }

        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        publishSurfaceState()

        #if SMOKE
        startSmoke(window: window, player: player, layer: layer, surface: surface)
        #endif
        #if DIRECT_SMOKE
        startDirectSmoke(window: window, player: player, surface: surface)
        #endif
        #if DAV_SMOKE
        startDAVSmoke(window: window, player: player, model: browserModel)
        #endif

        if let url = pendingURL ?? commandLineMediaURL() {
            open(url)
        }
        pendingURL = nil
    }

    func applicationShouldHandleReopen(_ application: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window?.makeKeyAndOrderFront(nil) }
        return true
    }

    func application(_ application: NSApplication, openFiles filenames: [String]) {
        guard let path = filenames.first else {
            application.reply(toOpenOrPrint: .failure)
            return
        }
        open(URL(fileURLWithPath: path))
        application.reply(toOpenOrPrint: .success)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first { open(url) }
    }

    func applicationShouldTerminate(_ application: NSApplication) -> NSApplication.TerminateReply {
        if cleanedUp { return .terminateNow }
        if terminationRequested { return .terminateLater }
        terminationRequested = true

        guard let player, let surface else {
            cleanedUp = true
            return .terminateNow
        }
        playbackResume?.saveNow()
        window?.orderOut(nil)
        player.shutdown { [weak self] in
            guard let self else { return }
            duvel_release(surface)
            self.surface = nil
            self.interface?.surface = nil
            self.finishTermination()
        }
        return .terminateLater
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func windowDidChangeScreen(_ notification: Notification) { publishSurfaceState() }
    func windowDidChangeBackingProperties(_ notification: Notification) { publishSurfaceState() }
    func windowDidChangeOcclusionState(_ notification: Notification) { publishSurfaceState() }
    func windowDidMiniaturize(_ notification: Notification) { publishSurfaceState() }
    func windowDidDeminiaturize(_ notification: Notification) { publishSurfaceState() }
    func windowDidResize(_ notification: Notification) { updateBrowserFrame() }
    func windowDidEnterFullScreen(_ notification: Notification) {
        interface?.isFullscreen = true
        updateBrowserFrame()
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        interface?.isFullscreen = false
        updateBrowserFrame()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard !terminationRequested else { return false }
        if isBrowserTextEntry {
            switch menuItem.action {
            case #selector(togglePause(_:)), #selector(seekBackward(_:)), #selector(seekForward(_:)):
                return false
            default:
                break
            }
        }
        switch menuItem.action {
        case #selector(toggleBrowser(_:)):
            menuItem.state = browserVisible ? .on : .off
        case #selector(toggleDiagnostics(_:)):
            menuItem.state = interface?.showingDiagnostics == true ? .on : .off
        case #selector(selectSDR(_:)):
            menuItem.state = player?.mode == .sdr ? .on : .off
        case #selector(selectHDR10(_:)):
            menuItem.state = player?.mode == .hdr10 ? .on : .off
        case #selector(selectDolbyVision(_:)):
            menuItem.state = player?.mode == .dolbyVision ? .on : .off
        case #selector(selectAutomatic(_:)):
            menuItem.state = player?.mode == .automatic ? .on : .off
        case #selector(selectApple(_:)):
            menuItem.state = player?.mode == .apple ? .on : .off
        default:
            break
        }
        return true
    }

    @objc private func presentDirectURL() {
        guard let window, window.attachedSheet == nil else { return }
        directURLPanel.present(from: window) { [weak self] text in
            guard let resource = MediaResource.direct(text) else { return }
            self?.open(resource.url)
        }
    }

    @objc private func presentOpenPanel() {
        guard let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Open Movie"
        panel.prompt = "Play"
        panel.allowedContentTypes = [.audiovisualContent]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url { self?.open(url) }
        }
    }

    @objc private func togglePause(_ sender: Any?) { player?.togglePause() }
    @objc private func seekBackward(_ sender: Any?) { player?.seek(-5) }
    @objc private func seekForward(_ sender: Any?) { player?.seek(5) }
    @objc private func toggleHardware(_ sender: Any?) { player?.toggleHardware() }
    @objc private func selectSDR(_ sender: Any?) { player?.select(.sdr) }
    @objc private func selectHDR10(_ sender: Any?) { player?.select(.hdr10) }
    @objc private func selectDolbyVision(_ sender: Any?) { player?.select(.dolbyVision) }
    @objc private func selectAutomatic(_ sender: Any?) { player?.select(.automatic) }
    @objc private func selectApple(_ sender: Any?) { player?.select(.apple) }

    @objc private func toggleDiagnostics(_ sender: Any?) {
        guard let interface else { return }
        interface.showingDiagnostics.toggle()
    }

    @objc private func toggleBrowser(_ sender: Any?) {
        toggleBrowser()
    }

    private func toggleBrowser() {
        if browserVisible {
            setBrowserVisible(false)
        } else {
            guard window?.attachedSheet == nil else { return }
            setBrowserVisible(true)
        }
    }

    private func setBrowserVisible(_ visible: Bool) {
        guard !terminationRequested, visible != browserVisible,
              let window, let browserHostingView else { return }
        if visible {
            browserReturnFocus = window.firstResponder
            browserVisible = true
            updateBrowserFrame()
            browserHostingView.isHidden = false
            window.makeFirstResponder(browserHostingView)
        } else {
            browserVisible = false
            browserHostingView.isHidden = true
            updateBrowserFrame()
            let returnFocus = browserReturnFocus
            browserReturnFocus = nil
            window.makeFirstResponder(returnFocus ?? hostingView)
        }
    }

    private var isBrowserTextEntry: Bool {
        guard browserVisible, let browserHostingView,
              let view = window?.firstResponder as? NSView,
              view.isDescendant(of: browserHostingView) else { return false }
        if let editor = view as? NSTextView { return editor.isFieldEditor }
        return view is NSTextField
    }

    private func updateBrowserFrame() {
        guard let container = window?.contentView, let browserHostingView else { return }
        let width = browserVisible ? min(400, max(330, container.bounds.width - 300)) : 0
        let contentFrame = NSRect(
            x: 0,
            y: 0,
            width: max(0, container.bounds.width - width),
            height: container.bounds.height
        )
        hostingView?.frame = contentFrame
        homeHostingView?.frame = contentFrame
        loadingHostingView?.frame = contentFrame
        browserHostingView.frame = NSRect(
            x: container.bounds.width - width,
            y: 0,
            width: width,
            height: container.bounds.height
        )
    }

    private func publishSurfaceState() {
        guard !terminationRequested, let window, let videoView, let surface else { return }
        let scale = window.backingScaleFactor
        let width = Int((videoView.bounds.width * scale).rounded())
        let height = Int((videoView.bounds.height * scale).rounded())
        let screen = window.screen
        let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        let visible = window.isVisible && window.occlusionState.contains(.visible) && width > 0 && height > 0
        duvel_update(
            surface,
            Int32(width),
            Int32(height),
            scale,
            displayID,
            Double(screen?.maximumFramesPerSecond ?? 60),
            visible
        )
        player?.displayChanged(hdr: (screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1)
    }

    private func prepareForOpen() {
        openRequest &+= 1
        recentMedia.willOpen()
    }

    private func open(_ url: URL) {
        openRequest &+= 1
        guard let player else {
            pendingURL = url
            return
        }
        recentMedia.willOpen()
        if url.isFileURL {
            player.open(url)
        } else if let resource = MediaResource.direct(url.absoluteString) {
            player.openRemote(resource)
        }
    }

    private func openRecent(_ recent: RecentMedia) {
        guard recent.isRemote, let davServerID = recent.davServerID else {
            open(recent.url)
            return
        }
        prepareForOpen()
        let request = openRequest
        Task { [weak self] in
            guard let self, let player = self.player else { return }
            let servers = (try? await self.davStore.servers()) ?? []
            guard request == self.openRequest else { return }
            guard let server = servers.first(where: {
                $0.id == davServerID && DAVParser.contains(recent.url, root: $0.root)
            }) else {
                self.showUnavailableDAVServer()
                return
            }
            let authorization = try? await self.davStore.authorization(for: server)
            guard request == self.openRequest else { return }
            player.openRemote(MediaResource(
                url: recent.url,
                authorization: authorization,
                davServerID: davServerID
            ))
        }
    }

    private func showUnavailableDAVServer() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "WebDAV Server Unavailable"
        alert.informativeText = "The server for this recent item is no longer configured or no longer contains this file. Repair or add the server in WebDAV Browser, then try again."
        alert.addButton(withTitle: "Open WebDAV Browser")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            setBrowserVisible(true)
        }
    }

    @objc private func showHome() {
        recentMedia.showHome()
        setBrowserVisible(false)
        if player?.hasMedia == true, player?.paused == false {
            player?.togglePause()
        }
        window?.makeFirstResponder(homeHostingView)
    }

    private func resumePlayback() {
        recentMedia.willOpen()
        if player?.hasMedia == true, player?.paused == true {
            player?.togglePause()
        }
        window?.makeFirstResponder(hostingView)
    }

    private func installDirectURLShortcuts() {
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  NSApp.keyWindow == self.window,
                  self.window?.attachedSheet == nil else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let isPaste = event.charactersIgnoringModifiers == "v" && modifiers == [.command]
            let isDirect = event.charactersIgnoringModifiers == "u" && modifiers == [.control]
            let isBrowser = event.charactersIgnoringModifiers == "o" && modifiers == [.control]
            guard isPaste || isDirect || isBrowser else { return event }
            if isBrowser {
                self.toggleBrowser()
                return nil
            }
            if let editor = self.window?.firstResponder as? NSTextView, editor.isFieldEditor { return event }
            self.presentDirectURL()
            return nil
        }
    }

    private func commandLineMediaURL() -> URL? {
        let fileManager = FileManager.default
        for argument in CommandLine.arguments.dropFirst() where !argument.hasPrefix("-") {
            let url = URL(fileURLWithPath: argument, relativeTo: URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true))
            if fileManager.fileExists(atPath: url.path) { return url.standardizedFileURL }
        }
        return nil
    }

    private func finishTermination() {
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        shortcutMonitor = nil
        if let browserObserver { NotificationCenter.default.removeObserver(browserObserver) }
        browserObserver = nil
        homeObserver?.cancel()
        homeObserver = nil
        videoView?.onUpdate = nil
        playbackResume?.stop()
        playbackResume = nil
        browserHostingView?.removeFromSuperview()
        loadingHostingView?.removeFromSuperview()
        homeHostingView?.removeFromSuperview()
        hostingView?.removeFromSuperview()
        appleVideoView?.removeFromSuperview()
        videoView?.removeFromSuperview()
        window?.contentView = nil
        window?.delegate = nil
        browserHostingView = nil
        loadingHostingView = nil
        browserModel = nil
        browserReturnFocus = nil
        homeHostingView = nil
        hostingView = nil
        appleVideoView = nil
        videoView = nil
        metalLayer = nil
        interface = nil
        player = nil
        window = nil
        cleanedUp = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private func installMenus() {
        let mainMenu = NSMenu()
        NSApp.mainMenu = mainMenu

        let appMenu = NSMenu()
        let aboutItem = item("About Duvel", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), key: "")
        aboutItem.target = NSApp
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())
        let quitItem = item("Quit Duvel", action: #selector(NSApplication.terminate(_:)), key: "q")
        quitItem.target = NSApp
        appMenu.addItem(quitItem)
        mainMenu.addItem(menu(title: "Duvel", menu: appMenu))

        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(item("Open Movie…", action: #selector(presentOpenPanel), key: "o"))
        fileMenu.addItem(item("Open URL…", action: #selector(presentDirectURL), key: "o", modifiers: [.command, .shift]))
        fileMenu.addItem(item("WebDAV Browser", action: #selector(toggleBrowser(_:)), key: "o", modifiers: [.control]))
        fileMenu.addItem(.separator())
        fileMenu.addItem(item("Home", action: #selector(showHome), key: "h", modifiers: [.command, .shift]))
        fileMenu.addItem(.separator())
        fileMenu.addItem(windowItem("Close Window", action: #selector(NSWindow.performClose(_:)), key: "w"))
        mainMenu.addItem(menu(title: "File", menu: fileMenu))

        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(windowItem("Undo", action: Selector(("undo:")), key: "z"))
        editMenu.addItem(windowItem("Redo", action: Selector(("redo:")), key: "z", modifiers: [.command, .shift]))
        editMenu.addItem(.separator())
        editMenu.addItem(windowItem("Cut", action: #selector(NSText.cut(_:)), key: "x"))
        editMenu.addItem(windowItem("Copy", action: #selector(NSText.copy(_:)), key: "c"))
        editMenu.addItem(windowItem("Paste", action: #selector(NSText.paste(_:)), key: "v"))
        editMenu.addItem(windowItem("Delete", action: #selector(NSText.delete(_:)), key: ""))
        editMenu.addItem(windowItem("Select All", action: #selector(NSText.selectAll(_:)), key: "a"))
        mainMenu.addItem(menu(title: "Edit", menu: editMenu))

        let playbackMenu = NSMenu(title: "Playback")
        playbackMenu.addItem(item("Play / Pause", action: #selector(togglePause(_:)), key: " ", modifiers: []))
        playbackMenu.addItem(item("Back 5 Seconds", action: #selector(seekBackward(_:)), key: functionKey(NSLeftArrowFunctionKey), modifiers: []))
        playbackMenu.addItem(item("Forward 5 Seconds", action: #selector(seekForward(_:)), key: functionKey(NSRightArrowFunctionKey), modifiers: []))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(item("Toggle Hardware Decoding", action: #selector(toggleHardware(_:)), key: functionKey(NSF7FunctionKey), modifiers: []))
        mainMenu.addItem(menu(title: "Playback", menu: playbackMenu))

        let pictureMenu = NSMenu(title: "Picture")
        pictureMenu.addItem(item("SDR Comparison", action: #selector(selectSDR(_:)), key: functionKey(NSF8FunctionKey), modifiers: []))
        pictureMenu.addItem(item("HDR10 Comparison", action: #selector(selectHDR10(_:)), key: functionKey(NSF9FunctionKey), modifiers: []))
        pictureMenu.addItem(item("Dolby Vision with HDR (libplacebo)", action: #selector(selectDolbyVision(_:)), key: functionKey(NSF10FunctionKey), modifiers: []))
        pictureMenu.addItem(item("Automatic (libplacebo)", action: #selector(selectAutomatic(_:)), key: functionKey(NSF11FunctionKey), modifiers: []))
        pictureMenu.addItem(item("Apple Native (Experimental)", action: #selector(selectApple(_:)), key: functionKey(NSF12FunctionKey), modifiers: []))
        mainMenu.addItem(menu(title: "Picture", menu: pictureMenu))

        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(item("Diagnostics", action: #selector(toggleDiagnostics(_:)), key: functionKey(NSF6FunctionKey), modifiers: []))
        viewMenu.addItem(.separator())
        viewMenu.addItem(windowItem("Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), key: "f", modifiers: [.command, .control]))
        let fullScreenShortcut = windowItem("Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), key: "f", modifiers: [])
        fullScreenShortcut.isHidden = true
        fullScreenShortcut.allowsKeyEquivalentWhenHidden = true
        viewMenu.addItem(fullScreenShortcut)
        mainMenu.addItem(menu(title: "View", menu: viewMenu))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(windowItem("Minimize", action: #selector(NSWindow.performMiniaturize(_:)), key: "m"))
        windowMenu.addItem(windowItem("Zoom", action: #selector(NSWindow.performZoom(_:)), key: ""))
        mainMenu.addItem(menu(title: "Window", menu: windowMenu))
        NSApp.windowsMenu = windowMenu
    }

    private func item(_ title: String, action: Selector?, key: String, modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    private func windowItem(_ title: String, action: Selector?, key: String, modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = nil
        return item
    }

    private func menu(title: String, menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private func functionKey(_ value: Int) -> String {
        String(UnicodeScalar(value)!)
    }
}
