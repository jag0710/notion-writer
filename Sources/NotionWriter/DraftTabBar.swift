import AppKit

/// The active tab shares the white writing surface. The plus stays reachable on overflow.
final class DraftTabBar: NSView {
    private let scroll = NSScrollView()
    private let strip = NSView()
    private(set) var buttons: [DraftTabButton] = []
    let add = QuietButton(title: "", target: nil, action: nil)
    let close = QuietButton(title: "", target: nil, action: nil)
    var select: ((Int) -> Void)?
    private var selection = 0
    private var scale: CGFloat = 1
    private var reveal = true

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.936, alpha: 1).cgColor
        scroll.drawsBackground = false
        scroll.documentView = strip
        scroll.hasHorizontalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        addSubview(scroll)
        for (button, name, help) in [(add, "plus", "新しいタブ（⌘T）"), (close, "xmark", "タブを閉じる（⌘W）")] {
            button.image = NSImage(systemSymbolName: name, accessibilityDescription: help)
            button.imagePosition = .imageOnly
            button.toolTip = help
            button.setAccessibilityLabel(help)
        }
        addSubview(add)
        strip.addSubview(close)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ state: AppState) {
        let count = state.tabs.count
        let changed = buttons.count != count || selection != state.selectedIndex || scale != state.display.scale
        selection = state.selectedIndex
        scale = state.display.scale
        while buttons.count > count { buttons.removeLast().removeFromSuperview() }
        while buttons.count < count {
            let button = DraftTabButton(frame: .zero)
            button.tag = buttons.count
            button.target = self
            button.action = #selector(selected(_:))
            button.isBordered = false
            button.focusRingType = .none
            buttons.append(button)
            strip.addSubview(button, positioned: .below, relativeTo: close)
        }
        for (index, button) in buttons.enumerated() {
            let draft = state.tabs[index].draft
            let sample = (draft.title.isEmpty ? draft.body : draft.title).prefix(60)
            let description = sample.isEmpty ? (draft.isEmpty ? "空の下書き" : "下書き") : String(sample)
            button.toolTip = description
            button.setAccessibilityLabel("タブ \(index + 1) " + description)
            button.setAccessibilityValue(index == selection ? "選択中" : "")
            button.active = index == selection
            button.divider = index != selection && index + 1 != selection
            button.filled = !draft.isEmpty
            button.pending = draft.submissionPending
            button.isEnabled = state.canChangeTabs
            button.needsDisplay = true
        }
        add.isEnabled = state.canChangeTabs
        close.isEnabled = state.canChangeTabs && !state.draft.submissionPending
        close.isHidden = count == 1 || state.draft.submissionPending
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9 * scale, weight: .medium))
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12 * scale, weight: .medium))
        if changed { revealSelection() }
    }

    @objc private func selected(_ button: NSButton) { select?(button.tag) }
    func revealSelection() { reveal = true; needsLayout = true }

    override func layout() {
        super.layout()
        guard buttons.indices.contains(selection), bounds.width > 0 else { return }
        let h = bounds.height, w = 82 * scale, margin = 8 * scale
        let documentWidth = 2 * margin + CGFloat(buttons.count) * w
        let available = max(1, bounds.width - 34 * scale)
        let width = min(documentWidth, available)
        scroll.frame = NSRect(x: 0, y: 0, width: width, height: h)
        strip.frame = NSRect(x: 0, y: 0, width: documentWidth, height: h)
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: margin + CGFloat(index) * w, y: 0, width: w, height: h)
        }
        add.frame = NSRect(x: width, y: 0, width: 28 * scale, height: h)
        close.frame = NSRect(x: buttons[selection].frame.maxX - 23 * scale, y: 2 * scale,
                             width: 19 * scale, height: h - 4 * scale)
        if reveal {
            strip.scrollToVisible(buttons[selection].frame)
            reveal = false
        }
    }
}

final class DraftTabButton: NSButton {
    var active = false
    var filled = false
    var pending = false
    var divider = false
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        // NSButton has a flipped coordinate system. Only round the lower corners.
        let scale = bounds.height / 25
        if active {
            NSColor.white.setFill()
            let path = NSBezierPath(roundedRect: bounds.offsetBy(dx: 0, dy: -3 * scale),
                                    xRadius: 7 * scale, yRadius: 7 * scale)
            path.fill()
            NSRect(x: 0, y: 0, width: bounds.width, height: 10 * scale).fill()
        } else if divider {
            NSColor(white: 0.80, alpha: 1).setFill()
            NSRect(x: bounds.width - 1, y: 6 * scale, width: 1, height: 13 * scale).fill()
        }
        let color: NSColor = pending ? .systemOrange : (active || isHighlighted ? .systemBlue : WriterStyle.muted)
        color.set()
        let dot = NSBezierPath(ovalIn: NSRect(x: bounds.midX - 3 * scale, y: bounds.midY - (active ? 4 : 3) * scale,
                                              width: 6 * scale, height: 6 * scale))
        dot.lineWidth = scale
        if filled { dot.fill() } else { dot.stroke() }
    }
}
