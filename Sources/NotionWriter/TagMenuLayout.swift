import AppKit

struct TagMenuLayout {
    static let screenMargin: CGFloat = 20
    let frame: NSRect
    init(screen: NSRect, width: CGFloat, height: CGFloat) {
        let margin = Self.screenMargin
        let actualWidth = min(width, screen.width - 2 * margin)
        let actualHeight = min(height, screen.height - 2 * margin)
        frame = NSRect(x: screen.midX - actualWidth / 2, y: screen.midY - actualHeight / 2,
                       width: actualWidth, height: actualHeight)
    }
}

final class TagOptionsPanel: NSPanel {
    var saveRequested: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if (parent as? WriterPanel)?.performClearShortcut(event, responder: firstResponder) == true { return true }
        if Shortcut.send.matches(event) {
            if let editor = firstResponder as? NSTextView, editor.hasMarkedText() { return true }
            saveRequested?(); return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if (parent as? WriterPanel)?.handlePropertyEscape(event, responder: firstResponder) == true { return }
        if event.type == .keyDown,
           (parent as? WriterPanel)?.performClearShortcut(event, responder: firstResponder) == true { return }
        super.sendEvent(event)
    }
}
