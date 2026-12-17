import AppKit

final class SiteWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {}
}

private final class CenteredAddressCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var result = super.drawingRect(forBounds: rect)
        let font = self.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let height = min(result.height, ceil(font.ascender - font.descender + font.leading))
        result.origin.y += (result.height - height) / 2
        result.size.height = height
        return result
    }
}

final class CopyableTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { CenteredAddressCell.self }
        set { }
    }

    override func keyDown(with event: NSEvent) {
        if handleControlCombo(event) { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleControlCombo(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    private func handleControlCombo(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.control), !flags.contains(.command), !flags.contains(.option),
              isActive,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch key {
        case "c":
            copySelection()
            return true
        case "a":
            selectAllInEditor()
            return true
        default:
            return false
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let copyItem = NSMenuItem(title: WebHubLanguage.text("Copy Address"), action: #selector(copyAll(_:)), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)
        return menu
    }

    @objc private func copyAll(_ sender: Any?) {
        guard let editor = ensureEditor() else { return }
        editor.selectAll(nil)
        editor.copy(nil)
    }

    private func copySelection() {
        guard let editor = ensureEditor() as? NSTextView else { return }
        if editor.selectedRange().length == 0 { editor.selectAll(nil) }
        editor.copy(nil)
    }

    private func selectAllInEditor() {
        guard let editor = ensureEditor() else { return }
        editor.selectAll(nil)
    }

    private var isActive: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === self { return true }
        if let editor = currentEditor(), responder === editor { return true }
        return false
    }

    private func ensureEditor() -> NSText? {
        if currentEditor() == nil, let window {
            window.makeFirstResponder(self)
        }
        return currentEditor()
    }
}
