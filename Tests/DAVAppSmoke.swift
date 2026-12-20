import SwiftUI

@MainActor
func startDAVSmoke(window: NSWindow, player: Player, model: DAVBrowserModel) {
    DispatchQueue.global().asyncAfter(deadline: .now() + 25) {
        print("FAIL: dav timeout")
        fflush(stdout)
        exit(2)
    }
    Task { @MainActor in
        func require(_ success: Bool, _ label: String) throws {
            if !success { throw DAVTestFailure(label: label) }
        }
        func eventually(_ label: String, _ ready: () -> Bool) async throws {
            for _ in 0..<240 {
                if ready() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw DAVTestFailure(label: label)
        }
        func listing(_ names: [String]) -> Data {
            let rows = names.map { name in
                let kind = name.hasSuffix("/") ? "<collection/>" : ""
                return "<response><href>/\(name)</href><propstat><prop><resourcetype>\(kind)</resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>"
            }.joined()
            return Data("<multistatus xmlns=\"DAV:\">\(rows)</multistatus>".utf8)
        }
        var phase = "protocol"
        do {
            try await runDAVControlledTests()
            print("PASS: dav controlled protocol parser and store")
            phase = "sidebar"
            guard let item = NSApp.mainMenu?.items.first(where: { $0.title == "File" })?.submenu?.items.first(where: { $0.title == "WebDAV Browser" }), let action = item.action,
                  let sidebar = window.contentView?.subviews.compactMap({ $0 as? NSHostingView<DAVBrowser> }).first else { throw DAVTestFailure(label: phase) }
            try require(item.keyEquivalent == "o" && item.keyEquivalentModifierMask.contains(.control) && sidebar.isHidden, phase)
            for visible in [true, false, true] {
                try require(NSApp.sendAction(action, to: item.target, from: item), phase)
                try await eventually(phase) { sidebar.isHidden != visible }
            }
            print("PASS: dav native sidebar")
            phase = "navigation"
            let server = try DAVServer(name: "Test Library", root: URL(string: "https://origin.dav.test/")!, account: "")
            DAVTestProtocol.fixture = listing(["media/"])
            try await model.saveServer(server, password: nil)
            try await eventually("list root") { model.entries.first?.name == "media" }
            let movies = listing(["media/two.mp4", "media/one.mp4"])
            DAVTestProtocol.fixture = movies
            model.open(model.entries[0])
            try await eventually("open directory") { model.entries.count == 2 && model.canGoBack }
            model.search = "two"
            try require(model.filteredEntries.map(\.name) == ["two.mp4"], "filter")
            model.search = ""
            DAVTestProtocol.fixture = listing(["media/"])
            model.goBack()
            try await eventually("back") { model.entries.count == 1 && model.canGoForward }
            DAVTestProtocol.fixture = movies
            model.goForward()
            try await eventually("forward") { model.entries.count == 2 && model.canGoUp }
            print("PASS: dav navigation")
            phase = "visual evidence"
            try await Task.sleep(for: .milliseconds(300))
            sidebar.layoutSubtreeIfNeeded()
            guard let rep = sidebar.bitmapImageRepForCachingDisplay(in: sidebar.bounds) else { throw DAVTestFailure(label: phase) }
            sidebar.cacheDisplay(in: sidebar.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { throw DAVTestFailure(label: phase) }
            try png.write(to: URL(fileURLWithPath: "dav-browser.png"))
            print("PASS: dav visual evidence")
            phase = "queue"
            DAVTestProtocol.reset()
            model.open(model.entries[0])
            try await eventually("first media") { player.hasMedia && player.position > 0 }
            try await eventually("second media") { DAVTestProtocol.requests.contains { $0.url.path == "/media/two.mp4" } && player.hasMedia && player.position > 0 }
            let gets = DAVTestProtocol.requests.filter { $0.method == "GET" }
            try require(gets.first?.url.path == "/media/one.mp4" && gets.allSatisfy { $0.authorization == nil }, phase)
            print("PASS: dav remote queue")
        } catch let failure as DAVTestFailure {
            print("FAIL: dav " + failure.label.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" })
        } catch {
            print("FAIL: dav " + phase + " " + String(describing: type(of: error)))
        }
        fflush(stdout)
        NSApp.terminate(nil)
    }
}
