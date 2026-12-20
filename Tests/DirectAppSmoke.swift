import AppKit
import QuartzCore

@MainActor
func startDirectSmoke(window: NSWindow, player: Player, surface: OpaquePointer) {
    DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
        fputs("FAIL: direct smoke timeout\n", stderr)
        exit(2)
    }

    Task { @MainActor in
        @MainActor func settle(_ seconds: Double) async {
            try? await Task.sleep(for: .seconds(seconds))
        }
        @MainActor func check(_ label: String, attempts: Int = 100, predicate: @MainActor () -> Bool) async throws {
            for _ in 0..<attempts {
                if predicate() { return }
                if player.error != nil { break }
                await settle(0.05)
            }
            throw NSError(domain: "DirectSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: label])
        }
        @MainActor func view<View: NSView>(in root: NSView, identifier: String, as type: View.Type) -> View? {
            if let match = root as? View, root.accessibilityIdentifier() == identifier { return match }
            for child in root.subviews {
                if let match = view(in: child, identifier: identifier, as: type) { return match }
            }
            return nil
        }
        @MainActor func firstView<View: NSView>(in root: NSView, as type: View.Type) -> View? {
            if let match = root as? View { return match }
            for child in root.subviews {
                if let match = firstView(in: child, as: type) { return match }
            }
            return nil
        }
        @MainActor func directField(in root: NSView) -> NSTextField? {
            view(in: root, identifier: "directURL.field", as: NSTextField.self)
                ?? firstView(in: root, as: NSTextField.self).flatMap { $0.isEditable ? $0 : nil }
        }
        @MainActor func directOpenButton(in root: NSView) -> NSButton? {
            if let identified = view(in: root, identifier: "directURL.open", as: NSButton.self) {
                return identified
            }
            if let button = root as? NSButton, button.title == "Open" { return button }
            for child in root.subviews {
                if let button = directOpenButton(in: child) { return button }
            }
            return nil
        }

        do {
            try await Task.detached(priority: .userInitiated) {
                try runDirectTransportTests()
            }.value

            guard let fileMenu = NSApp.mainMenu?.items.first(where: { $0.title == "File" })?.submenu,
                  let directItem = fileMenu.items.first(where: { $0.title == "Open Direct URL…" }),
                  let action = directItem.action,
                  directItem.keyEquivalent == "o",
                  directItem.keyEquivalentModifierMask == [.command, .shift],
                  NSApp.sendAction(action, to: directItem.target, from: directItem) else {
                throw NSError(domain: "DirectSmoke", code: 2)
            }
            try await check("direct menu sheet") {
                window.attachedSheet?.title == "Open Direct URL"
            }
            guard let sheet = window.attachedSheet, let content = sheet.contentView else {
                throw NSError(domain: "DirectSmoke", code: 3)
            }
            try await check("direct field") { directField(in: content) != nil }
            guard let field = directField(in: content) else {
                throw NSError(domain: "DirectSmoke", code: 4)
            }

            // Public conformance media supplied for this test; type directly, never consult the pasteboard.
            let media = "https://media.w3.org/2010/05/sintel/trailer.mp4"
            sheet.makeFirstResponder(field)
            if let editor = field.currentEditor() {
                editor.insertText(media)
            } else {
                field.stringValue = media
            }
            sheet.makeFirstResponder(nil)
            try await check("direct URL entry") { field.stringValue == media }
            try await check("direct Open enabled") {
                directOpenButton(in: content)?.isEnabled == true
            }
            guard let open = directOpenButton(in: content) else {
                throw NSError(domain: "DirectSmoke", code: 5)
            }
            open.performClick(nil)
            try await check("direct sheet submission") { window.attachedSheet == nil }
            print("PASS: direct native menu")

            try await check("direct native playback", attempts: 400) {
                player.error == nil && duvel_frames(surface) > 8 && player.diagnostics.contains("decoder=")
            }
            player.togglePause()
            try await check("direct native pause") { player.paused }
            let position = player.position
            player.seek(5)
            try await check("direct native seek", attempts: 200) {
                player.error == nil && player.position >= position + 4
            }
            print("PASS: direct native playback and seek")
            fflush(stdout)
            NSApp.terminate(nil)
        } catch let failure as DirectTestFailure {
            // Labels are fixed test constants and never contain request values.
            fputs("FAIL: direct controlled \(failure.label)\n", stderr)
            fflush(stderr)
            NSApp.terminate(nil)
        } catch {
            // Check labels are fixed constants; never print localized Foundation/network errors.
            let failure = error as NSError
            if failure.domain == "DirectSmoke", failure.code == 1,
               let label = failure.userInfo[NSLocalizedDescriptionKey] as? String {
                fputs("FAIL: direct native \(label)\n", stderr)
            } else {
                fputs("FAIL: direct native stage \(failure.code)\n", stderr)
            }
            fflush(stderr)
            NSApp.terminate(nil)
        }
    }
}
