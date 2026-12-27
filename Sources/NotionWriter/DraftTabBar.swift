import AppKit

/// The active tab shares the white writing surface. The plus stays reachable on overflow.
final class DraftTabBar: NSView {
    private let scroll = NSScrollView()
    private let strip = NSView()
    private(set) var buttons: [DraftTabButton] = []
    let add = QuietButton(title: "", target: nil, action: nil)
    let close = QuietButton(title: "", target: nil, action: nil)
    var select: ((Int) -> Void)?
    var move: ((Int, Int) -> Void)?
    private struct Drag {
        let source: Int
        let offset: CGFloat
        var target: Int
        var pointer: NSPoint
    }
    private var drag: Drag?
    private var scrollTimer: Timer?
    private var selection = 0
    private var scale: CGFloat = 1
    private var reveal = true
    private var tabWidth: CGFloat { 82 * scale }
    private var margin: CGFloat { 8 * scale }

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
        if changed || !state.canChangeTabs { cancelDrag() }
        selection = state.selectedIndex
        scale = state.display.scale
        while buttons.count > count { buttons.removeLast().removeFromSuperview() }
        while buttons.count < count {
            let button = DraftTabButton(frame: .zero)
            button.tag = buttons.count
            button.bar = self
            button.wantsLayer = true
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
        close.isHidden = drag != nil || count == 1 || state.draft.submissionPending
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9 * scale, weight: .medium))
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12 * scale, weight: .medium))
        if changed { revealSelection() }
    }

    @objc private func selected(_ button: NSButton) { select?(button.tag) }
    func revealSelection() { reveal = true; needsLayout = true }

    // Only animate the slots while tracking. Persist once, on mouse-up.
    fileprivate func track(_ button: DraftTabButton, start: NSPoint, pointer: NSPoint) {
        guard buttons.count > 1, button.isEnabled, !isHidden else { return }
        if drag == nil {
            let offset = strip.convert(start, from: nil).x - button.frame.minX
            drag = Drag(source: button.tag, offset: offset, target: button.tag, pointer: pointer)
            button.layer?.zPosition = 1
            button.isHighlighted = true
            close.isHidden = true
        }
        drag?.pointer = pointer
        previewMove()
    }

    private func previewMove() {
        guard var tracking = drag else { return }
        let visible = scroll.documentVisibleRect
        let point = strip.convert(tracking.pointer, from: nil)
        let edge = min(24 * scale, visible.width / 4)
        let step: CGFloat = point.x < visible.minX + edge ? -10 : (point.x > visible.maxX - edge ? 10 : 0)
        let x = max(0, min(strip.bounds.width - visible.width, visible.minX + step))
        if x != visible.minX {
            scroll.contentView.scroll(to: NSPoint(x: x, y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            if scrollTimer == nil {
                scrollTimer = Timer.scheduledTimer(timeInterval: 1.0 / 60, target: self,
                                                   selector: #selector(scrollTick), userInfo: nil, repeats: true)
            }
        } else { stopScrolling() }

        let width = tabWidth
        let left = min(strip.bounds.width - margin - width,
                       max(margin, strip.convert(tracking.pointer, from: nil).x - tracking.offset))
        tracking.target = min(buttons.count - 1, max(0, Int(((left - margin) / width).rounded())))
        drag = tracking
        buttons[tracking.source].frame.origin.x = left
        for (index, button) in buttons.enumerated() where index != tracking.source {
            var slot = index
            if index > tracking.source && index <= tracking.target { slot -= 1 }
            if index < tracking.source && index >= tracking.target { slot += 1 }
            let x = margin + CGFloat(slot) * width
            let delta = button.frame.minX - x
            guard abs(delta) > 0.5 else { continue }
            button.frame.origin.x = x
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let animation = CABasicAnimation(keyPath: "transform.translation.x")
                animation.fromValue = delta
                animation.toValue = 0
                animation.duration = 0.12
                button.layer?.add(animation, forKey: "tabSlide")
            }
        }
    }

    @objc private func scrollTick() {
        guard window?.isVisible == true, !isHidden, NSEvent.pressedMouseButtons & 1 != 0 else {
            cancelDrag()
            return
        }
        previewMove()
    }

    private func stopScrolling() {
        scrollTimer?.invalidate()
        scrollTimer = nil
    }

    func cancelDrag() {
        guard let tracking = drag else { return }
        stopScrolling()
        drag = nil
        let button = buttons[tracking.source]
        buttons.forEach { $0.layer?.removeAnimation(forKey: "tabSlide") }
        button.layer?.zPosition = 0
        button.isHighlighted = false
        close.isHidden = buttons.count == 1 || buttons[selection].pending
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    fileprivate func drop(at pointer: NSPoint) {
        guard let tracking = drag else { return }
        cancelDrag()
        guard !isHidden, window?.isVisible == true, bounds.insetBy(dx: -32, dy: -24).contains(convert(pointer, from: nil)),
              tracking.target != tracking.source else { return }
        move?(tracking.source, tracking.target)
    }

    override func layout() {
        super.layout()
        guard drag == nil, buttons.indices.contains(selection), bounds.width > 0 else { return }
        let h = bounds.height, w = tabWidth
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
    weak var bar: DraftTabBar?
    private var press: NSPoint?
    private var dragging = false

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        bar?.cancelDrag()
        press = event.locationInWindow
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, isEnabled else { return }
        guard dragging || abs(event.locationInWindow.x - press.x) >= 4 else { return }
        dragging = true
        bar?.track(self, start: press, pointer: event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil else { return }
        press = nil
        if dragging {
            bar?.drop(at: event.locationInWindow)
        } else if isEnabled && bounds.contains(convert(event.locationInWindow, from: nil)) {
            sendAction(action, to: target)
        }
        dragging = false
    }

    var active = false
    var filled = false
    var pending = false
    var divider = false
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        // NSButton has a flipped coordinate system. Only round the lower corners.
        let scale = bounds.height / 25
        if isHighlighted && !active {
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6 * scale, yRadius: 6 * scale).fill()
        }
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
