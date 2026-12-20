import AppKit

@MainActor
final class DirectURLPanel: NSObject, NSTextFieldDelegate {
    private let window: NSWindow
    private let field: NSTextField
    private let statusLabel: NSTextField
    private let openButton: NSButton
    private var completion: ((String) -> Void)?

    override init() {
        field = NSTextField()
        field.translatesAutoresizingMaskIntoConstraints = false
        field.placeholderString = "https://example.com/movie.mp4"
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.focusRingType = .exterior
        field.lineBreakMode = .byTruncatingMiddle
        field.setAccessibilityIdentifier("directURL.field")
        field.setAccessibilityLabel("Direct URL")

        statusLabel = NSTextField(labelWithString: "Enter the address of an HTTPS video or audio stream.")
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 2
        statusLabel.setAccessibilityIdentifier("directURL.status")

        let titleLabel = NSTextField(labelWithString: "Open Direct URL")
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .boldSystemFont(ofSize: 15)

        let pasteButton = NSButton(title: "Paste", target: nil, action: nil)
        pasteButton.bezelStyle = .rounded
        pasteButton.setAccessibilityIdentifier("directURL.paste")

        let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.setAccessibilityIdentifier("directURL.cancel")

        openButton = NSButton(title: "Open", target: nil, action: nil)
        openButton.bezelStyle = .rounded
        openButton.keyEquivalent = "\r"
        openButton.isEnabled = false
        openButton.setAccessibilityIdentifier("directURL.open")

        let buttons = NSStackView(views: [pasteButton, NSView(), cancelButton, openButton])
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let content = NSView()
        content.addSubview(titleLabel)
        content.addSubview(field)
        content.addSubview(statusLabel)
        content.addSubview(buttons)

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 176),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Open Direct URL"
        window.contentView = content
        window.isReleasedWhenClosed = false
        window.setAccessibilityIdentifier("directURL.window")

        super.init()

        field.delegate = self
        pasteButton.target = self
        pasteButton.action = #selector(paste(_:))
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        openButton.target = self
        openButton.action = #selector(open(_:))

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            titleLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -22),

            field.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 16),
            field.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            field.heightAnchor.constraint(equalToConstant: 26),

            statusLabel.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: field.trailingAnchor),

            buttons.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 18),
            buttons.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            buttons.heightAnchor.constraint(equalToConstant: 26)
        ])
    }

    func present(from parent: NSWindow, completion: @escaping (String) -> Void) {
        guard window.sheetParent == nil else { return }
        self.completion = completion
        updateValidation()
        parent.beginSheet(window) { [weak self] _ in
            self?.finish()
        }
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func controlTextDidChange(_ notification: Notification) {
        updateValidation()
    }

    @objc private func paste(_ sender: Any?) {
        if let editor = field.currentEditor() {
            editor.paste(nil)
        } else if let text = NSPasteboard.general.string(forType: .string) {
            field.stringValue = text
            updateValidation()
        }
        window.makeFirstResponder(field)
    }

    @objc private func cancel(_ sender: Any?) {
        guard let parent = window.sheetParent else { return }
        parent.endSheet(window, returnCode: .cancel)
    }

    @objc private func open(_ sender: Any?) {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MediaResource.direct(text) != nil, let parent = window.sheetParent else {
            showInvalid()
            return
        }
        let completion = self.completion
        self.completion = nil
        parent.endSheet(window, returnCode: .OK)
        completion?(text)
    }

    private func updateValidation() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = MediaResource.direct(text) != nil
        openButton.isEnabled = valid
        statusLabel.stringValue = "Enter the address of an HTTPS video or audio stream."
        statusLabel.textColor = .secondaryLabelColor
    }

    private func showInvalid() {
        statusLabel.stringValue = "Enter a valid HTTPS URL."
        statusLabel.textColor = .systemRed
        NSSound.beep()
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func finish() {
        field.stringValue = ""
        statusLabel.stringValue = "Enter the address of an HTTPS video or audio stream."
        statusLabel.textColor = .secondaryLabelColor
        openButton.isEnabled = false
        completion = nil
    }
}
