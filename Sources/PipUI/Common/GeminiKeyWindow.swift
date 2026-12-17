import AppKit
import PipPlatformMac
import PipServices

/// Quick API key window (also integrated directly inside the Control Center Intelligence pane).
@MainActor
public final class GeminiKeyWindowController: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    private static var current: GeminiKeyWindowController?

    public static func show(store: GeminiKeyStore, onSaved: @escaping () -> Void, onRemoved: @escaping () -> Void = {}) {
        let controller = current ?? GeminiKeyWindowController()
        current = controller
        controller.store = store
        controller.onSaved = onSaved
        controller.onRemoved = onRemoved
        controller.present()
    }

    private var store: GeminiKeyStore?
    private var onSaved: () -> Void = {}
    private var onRemoved: () -> Void = {}
    private let window: NSWindow
    private let field = NSSecureTextField()
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private let removeButton = NSButton(title: "Remove", target: nil, action: nil)
    private let errorLabel = NSTextField(labelWithString: "")

    private override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 290),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Gemini API Key"
        window.isReleasedWhenClosed = false
        window.delegate = self
        build()
    }

    private func build() {
        field.placeholderString = "Paste your key"
        field.delegate = self

        let link = NSButton(title: "Get a free key at aistudio.google.com/apikey", target: self, action: #selector(openLink))
        link.isBordered = false
        link.contentTintColor = .linkColor
        link.alignment = .left

        let note = NSTextField(wrappingLabelWithString:
            "Use a key from a Free-tier Google AI Studio project. Your key is stored exclusively in the macOS Keychain and never logged.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor

        errorLabel.textColor = .systemRed
        errorLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        errorLabel.isHidden = true

        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.keyEquivalent = "\r"
        removeButton.target = self
        removeButton.action = #selector(remove)
        let buttons = NSStackView(views: [removeButton, saveButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [field, link, note, errorLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setCustomSpacing(16, after: note)
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            field.widthAnchor.constraint(equalTo: stack.widthAnchor),
            note.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
    }

    private func present() {
        field.stringValue = ""
        errorLabel.isHidden = true
        refreshButtons()
        window.layoutIfNeeded()
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
    }

    private var trimmedKey: String { field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func refreshButtons() {
        saveButton.isEnabled = !trimmedKey.isEmpty
        removeButton.isEnabled = store?.hasKey ?? false
    }

    public func controlTextDidChange(_ obj: Notification) { refreshButtons() }

    @objc private func openLink() {
        if let u = URL(string: "https://aistudio.google.com/apikey") { NSWorkspace.shared.open(u) }
    }

    @objc private func save() {
        let key = trimmedKey
        guard !key.isEmpty, let store else { return }
        do {
            try store.save(key)
        } catch {
            PipLog.error("gemini key save failed")
            errorLabel.stringValue = "Couldn't save the key to the Keychain."
            errorLabel.isHidden = false
            return
        }
        field.stringValue = ""
        PipLog.info("gemini key saved")
        window.close()
        onSaved()
    }

    @objc private func remove() {
        guard let store, store.hasKey else { return }
        do {
            try store.remove()
        } catch {
            PipLog.error("gemini key remove failed")
            errorLabel.stringValue = "Couldn't remove the key from the Keychain."
            errorLabel.isHidden = false
            return
        }
        PipLog.info("gemini key removed")
        refreshButtons()
        onRemoved()
    }

    public func windowWillClose(_ notification: Notification) {
        field.stringValue = ""
    }
}
