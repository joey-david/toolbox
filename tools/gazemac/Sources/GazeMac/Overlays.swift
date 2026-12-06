import AppKit
import GazeCore

/// Click-through, capture-excluded overlay covering the main display. Shows
/// the gaze point with its uncertainty, click feedback, and a debug HUD.
final class GazeOverlay {
    let window: NSPanel
    let view = GazeOverlayView()

    init() {
        let frame = NSScreen.screens.first?.frame ?? .zero
        window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.sharingType = .none            // keep it out of screenshots
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        view.frame = NSRect(origin: .zero, size: frame.size)
        window.contentView = view
        window.orderFrontRegardless()
    }

    func refit() {
        guard let frame = NSScreen.screens.first?.frame else { return }
        window.setFrame(frame, display: true)
        view.frame = NSRect(origin: .zero, size: frame.size)
    }
}

final class GazeOverlayView: NSView {
    struct Flash {
        var rect: CGRect?        // CG global
        var point: CGPoint       // CG global
        var color: NSColor
        var until: Date
    }

    var gaze: CGPoint?           // CG global
    var sigma: Double = 40
    var showDot = true
    /// Small faint ring: unobtrusive, but findable when you look for it.
    var subtle = true
    var debugLines: [String] = []
    var blink: (left: Float, right: Float) = (0, 0)
    var blinkThresholds: (closed: Float, otherMax: Float) = (0.55, 0.45)
    var showDebug = false
    var banner: String?
    var flash: Flash?
    /// Brief ✓ confirming a recorded gaze label.
    var check: (point: CGPoint, until: Date)?

    override var isFlipped: Bool { true }   // match CG top-left coordinates

    private var lastDotRect: NSRect = .zero
    private var hadHUD = false

    /// Invalidates only what changed (dot, HUD, banner, flash) instead of
    /// the whole Retina-sized overlay every frame.
    func refresh() {
        var dirty: [NSRect] = [lastDotRect]
        if showDot, let g = gaze {
            let c = local(g), r = subtle ? 10 : max(6, min(sigma, 200)) + 4
            lastDotRect = NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
            dirty.append(lastDotRect)
        } else {
            lastDotRect = .zero
        }
        if showDebug || hadHUD { dirty.append(NSRect(x: 0, y: 0, width: 340, height: 400)) }
        hadHUD = showDebug
        if banner != nil { dirty.append(NSRect(x: bounds.midX - 170, y: 30, width: 340, height: 50)) }
        if let f = flash {
            let r = (f.rect ?? CGRect(origin: f.point, size: .zero)).union(CGRect(origin: f.point, size: .zero))
            let o = local(r.origin)
            dirty.append(NSRect(x: o.x - 12, y: o.y - 12, width: r.width + 24, height: r.height + 24))
            if f.until < Date() { flash = nil }
        }
        if let ck = check {
            let c = local(ck.point)
            dirty.append(NSRect(x: c.x - 16, y: c.y - 16, width: 32, height: 32))
            if ck.until < Date() { check = nil }
        }
        for d in dirty where !d.isEmpty { setNeedsDisplay(d) }
    }

    private func local(_ p: CGPoint) -> CGPoint {
        let b = ScreenGeometry.mainBounds
        return CGPoint(x: p.x - b.minX, y: p.y - b.minY)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.set()
        dirtyRect.fill()

        if showDot, subtle, let g = gaze {
            let c = local(g)
            let rect = NSRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)
            let outer = NSBezierPath(ovalIn: rect.insetBy(dx: -1, dy: -1))
            NSColor.black.withAlphaComponent(0.18).setStroke(); outer.lineWidth = 1; outer.stroke()
            let ring = NSBezierPath(ovalIn: rect)
            NSColor.white.withAlphaComponent(0.4).setStroke(); ring.lineWidth = 1.2; ring.stroke()
        } else if showDot, let g = gaze {
            let c = local(g)
            let r = max(6, min(sigma, 200))
            let ring = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            NSColor.systemTeal.withAlphaComponent(0.10).setFill(); ring.fill()
            NSColor.systemTeal.withAlphaComponent(0.55).setStroke(); ring.lineWidth = 1.5; ring.stroke()
            NSColor.systemTeal.withAlphaComponent(0.9).setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6)).fill()
        }

        if let f = flash, f.until > Date() {
            f.color.setStroke()
            if let r = f.rect {
                let o = local(r.origin)
                let path = NSBezierPath(roundedRect: NSRect(x: o.x - 2, y: o.y - 2, width: r.width + 4, height: r.height + 4),
                                        xRadius: 4, yRadius: 4)
                path.lineWidth = 3; path.stroke()
            }
            let c = local(f.point)
            let cross = NSBezierPath()
            cross.move(to: NSPoint(x: c.x - 8, y: c.y)); cross.line(to: NSPoint(x: c.x + 8, y: c.y))
            cross.move(to: NSPoint(x: c.x, y: c.y - 8)); cross.line(to: NSPoint(x: c.x, y: c.y + 8))
            cross.lineWidth = 2; cross.stroke()
        }

        if let ck = check, ck.until > Date() {
            let c = local(ck.point)
            let disc = NSBezierPath(ovalIn: NSRect(x: c.x - 13, y: c.y - 13, width: 26, height: 26))
            NSColor.systemGreen.withAlphaComponent(0.9).setFill(); disc.fill()
            let tick = NSBezierPath()
            tick.move(to: NSPoint(x: c.x - 6, y: c.y + 0.5))
            tick.line(to: NSPoint(x: c.x - 1.5, y: c.y + 5))
            tick.line(to: NSPoint(x: c.x + 6.5, y: c.y - 5))
            tick.lineWidth = 2.6; tick.lineCapStyle = .round; tick.lineJoinStyle = .round
            NSColor.white.setStroke(); tick.stroke()
        }

        if let banner {
            drawPanel(lines: [banner], at: NSPoint(x: bounds.midX - 160, y: 40), width: 320, center: true)
        }
        if showDebug {
            drawPanel(lines: debugLines, at: NSPoint(x: 16, y: 40), width: 300, center: false)
            drawBar(label: "L", value: blink.left, at: NSPoint(x: 24, y: 40 + CGFloat(debugLines.count) * 16 + 16))
            drawBar(label: "R", value: blink.right, at: NSPoint(x: 24, y: 40 + CGFloat(debugLines.count) * 16 + 32))
        }
    }

    private func drawPanel(lines: [String], at p: NSPoint, width: CGFloat, center: Bool) {
        let h = CGFloat(lines.count) * 16 + 16 + (showDebug && !center ? 40 : 0)
        let rect = NSRect(x: p.x, y: p.y, width: width, height: h)
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
        let style = NSMutableParagraphStyle()
        style.alignment = center ? .center : .left
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.white, .paragraphStyle: style,
        ]
        for (i, l) in lines.enumerated() {
            (l as NSString).draw(in: NSRect(x: p.x + 8, y: p.y + 8 + CGFloat(i) * 16, width: width - 16, height: 16),
                                 withAttributes: attrs)
        }
    }

    private func drawBar(label: String, value: Float, at p: NSPoint) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold),
                                                    .foregroundColor: NSColor.white]
        (label as NSString).draw(at: p, withAttributes: attrs)
        let track = NSRect(x: p.x + 16, y: p.y + 3, width: 240, height: 10)
        NSColor.darkGray.setFill(); track.fill()
        (value >= blinkThresholds.closed ? NSColor.systemOrange : NSColor.systemGreen).setFill()
        NSRect(x: track.minX, y: track.minY, width: track.width * CGFloat(min(1, max(0, value))), height: 10).fill()
        for (v, c) in [(blinkThresholds.closed, NSColor.systemRed), (blinkThresholds.otherMax, NSColor.systemYellow)] {
            c.setFill(); NSRect(x: track.minX + track.width * CGFloat(v) - 1, y: track.minY - 2, width: 2, height: 14).fill()
        }
    }
}

// MARK: - Retrospective correction overlay

/// Shows the frozen pre-click screen; the user clicks the element they meant
/// with the physical mouse. Esc cancels; A marks the wink as accidental.
final class CorrectionOverlay: NSWindow {
    enum Outcome { case corrected(CGPoint), accidental, cancelled }

    private var completion: ((Outcome) -> Void)?

    init(screenshot: CGImage?, event: ClickEvent, instruction: String? = nil, completion: @escaping (Outcome) -> Void) {
        let frame = NSScreen.screens.first?.frame ?? .zero
        super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        self.completion = completion
        level = .screenSaver + 1
        isOpaque = false
        backgroundColor = .clear
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = CorrectionView(frame: NSRect(origin: .zero, size: frame.size), screenshot: screenshot, event: event)
        if let instruction { view.text = instruction }
        view.onPick = { [weak self] p in self?.finish(.corrected(p)) }
        contentView = view
    }

    override var canBecomeKey: Bool { true }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        NSCursor.crosshair.push()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: finish(.cancelled)                       // Esc
        case 0: finish(.accidental)                       // A
        default: super.keyDown(with: event)
        }
    }

    private func finish(_ o: Outcome) {
        guard let c = completion else { return }
        completion = nil
        NSCursor.pop()
        orderOut(nil)
        c(o)
    }
}

private final class CorrectionView: NSView {
    let screenshot: CGImage?
    let event: ClickEvent
    var onPick: ((CGPoint) -> Void)?
    var text = "Click what you meant  ·  A = wink was accidental  ·  Esc = cancel"

    init(frame: NSRect, screenshot: CGImage?, event: ClickEvent) {
        self.screenshot = screenshot; self.event = event
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func local(_ r: CGRect) -> NSRect {
        let b = ScreenGeometry.mainBounds
        return NSRect(x: r.minX - b.minX, y: r.minY - b.minY, width: r.width, height: r.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        if let img = screenshot, let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: bounds.height); ctx.scaleBy(x: 1, y: -1)
            ctx.draw(img, in: CGRect(origin: .zero, size: bounds.size))
            ctx.restoreGState()
            NSColor.black.withAlphaComponent(0.15).setFill(); bounds.fill(using: .sourceAtop)
        } else {
            NSColor.black.withAlphaComponent(0.35).setFill(); bounds.fill()
        }
        for c in event.candidates {
            NSColor.systemYellow.withAlphaComponent(0.6).setStroke()
            let p = NSBezierPath(rect: local(c.rect)); p.lineWidth = 1; p.stroke()
        }
        if let t = event.resolution.target {
            NSColor.systemRed.setStroke()
            let p = NSBezierPath(rect: local(t.rect).insetBy(dx: -2, dy: -2)); p.lineWidth = 3; p.stroke()
        }
        let c = event.resolution.clickPoint
        let b = ScreenGeometry.mainBounds
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - b.minX - 5, y: c.y - b.minY - 5, width: 10, height: 10)).fill()

        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                                                    .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attrs)
        let box = NSRect(x: bounds.midX - size.width / 2 - 14, y: 30, width: size.width + 28, height: size.height + 16)
        NSColor.black.withAlphaComponent(0.8).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        (text as NSString).draw(at: NSPoint(x: box.minX + 14, y: box.minY + 8), withAttributes: attrs)
    }

    override func mouseDown(with e: NSEvent) {
        let local = convert(e.locationInWindow, from: nil)
        let b = ScreenGeometry.mainBounds
        onPick?(CGPoint(x: local.x + b.minX, y: local.y + b.minY))
    }
}

// MARK: - Calibration

/// Full-screen dot sequence. Collects gaze features while each dot is shown.
final class CalibrationWindow: NSWindow {
    let dotView = CalibrationDotView()
    var onCancel: (() -> Void)?

    init() {
        let frame = NSScreen.screens.first?.frame ?? .zero
        super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        level = .screenSaver + 1
        backgroundColor = NSColor(white: 0.12, alpha: 1)
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        dotView.frame = NSRect(origin: .zero, size: frame.size)
        contentView = dotView
    }

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() } else { super.keyDown(with: event) }
    }
}

final class CalibrationDotView: NSView {
    var dot: CGPoint?            // normalized
    var progress: Double = 0     // 0...1 shrink animation
    var message: String?
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.12, alpha: 1).setFill(); bounds.fill()
        if let d = dot {
            let c = CGPoint(x: d.x * bounds.width, y: d.y * bounds.height)
            let r = 6 + 18 * (1 - progress)
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)).fill()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - 2, y: c.y - 2, width: 4, height: 4)).fill()
        }
        if let message {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 18, weight: .medium),
                                                        .foregroundColor: NSColor.white]
            let s = (message as NSString).size(withAttributes: attrs)
            (message as NSString).draw(at: NSPoint(x: bounds.midX - s.width / 2, y: bounds.midY - 60), withAttributes: attrs)
        }
    }
}

// MARK: - Gaze correction mode

/// Full-screen, non-activating click catcher: "look at a spot, point at it,
/// click". The click goes to GazeMac, not to the app underneath, and the
/// frontmost app keeps keyboard focus.
final class GazeCorrectionPanel: NSPanel {
    var onClick: ((CGPoint, TimeInterval) -> Void)?

    init() {
        let frame = NSScreen.screens.first?.frame ?? .zero
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .screenSaver + 1
        sharingType = .none
        ignoresMouseEvents = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let v = GazeCorrectionView(frame: NSRect(origin: .zero, size: frame.size))
        v.onClick = { [weak self] p, t in self?.onClick?(p, t) }
        contentView = v
    }

    override var canBecomeKey: Bool { false }

    func present() {
        orderFrontRegardless()
        invalidateCursorRects(for: contentView!)
    }
}

private final class GazeCorrectionView: NSView {
    var onClick: ((CGPoint, TimeInterval) -> Void)?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func draw(_ dirtyRect: NSRect) {
        // Near-transparent fill: fully transparent pixels would let clicks through.
        NSColor.black.withAlphaComponent(0.06).setFill(); bounds.fill()
        let text = "Gaze correction · look at a spot, point at it and click · Esc / right ⌥ cancels"
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                    .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attrs)
        let box = NSRect(x: bounds.midX - size.width / 2 - 12, y: 36, width: size.width + 24, height: size.height + 12)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        (text as NSString).draw(at: NSPoint(x: box.minX + 12, y: box.minY + 6), withAttributes: attrs)
    }

    override func mouseDown(with e: NSEvent) {
        let local = convert(e.locationInWindow, from: nil)
        let b = ScreenGeometry.mainBounds
        onClick?(CGPoint(x: local.x + b.minX, y: local.y + b.minY), e.timestamp)
    }

    override func rightMouseDown(with e: NSEvent) { mouseDown(with: e) }
}

// MARK: - Correction center

struct CenterItem {
    var key: String              // shown key, e.g. "L"
    var keyCodes: [UInt16]       // physical keys that trigger it
    var title: String
    var detail: String
    var enabled: Bool
    var action: () -> Void
}

/// Small HUD listing corrections. Non-activating: the app you're in stays
/// active, but the panel takes keystrokes while open.
final class CorrectionCenterPanel: NSPanel {
    private let items: [CenterItem]
    var onClose: (() -> Void)?

    init(title: String, subtitle: String, items: [CenterItem]) {
        self.items = items
        let rowH: CGFloat = 40, width: CGFloat = 470
        let height = 70 + CGFloat(items.count) * rowH + 30
        let screen = NSScreen.screens.first?.frame ?? .zero
        let frame = NSRect(x: screen.midX - width / 2, y: screen.midY - height / 2, width: width, height: height)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .screenSaver + 1
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let v = CenterView(frame: NSRect(origin: .zero, size: frame.size), title: title, subtitle: subtitle,
                           items: items, rowH: rowH)
        v.onPick = { [weak self] i in self?.pick(i) }
        contentView = v
    }

    override var canBecomeKey: Bool { true }

    func present() { makeKeyAndOrderFront(nil) }

    func close(then: (() -> Void)? = nil) {
        orderOut(nil)
        onClose?()
        onClose = nil
        then?()
    }

    private func pick(_ i: Int) {
        guard items.indices.contains(i), items[i].enabled else { NSSound.beep(); return }
        let a = items[i].action
        close(then: a)
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { close(); return }                                  // Esc
        if let i = items.firstIndex(where: { $0.keyCodes.contains(e.keyCode) }) { pick(i) } else { NSSound.beep() }
    }
}

private final class CenterView: NSView {
    let title: String, subtitle: String, items: [CenterItem], rowH: CGFloat
    var onPick: ((Int) -> Void)?
    private var hover: Int?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame: NSRect, title: String, subtitle: String, items: [CenterItem], rowH: CGFloat) {
        self.title = title; self.subtitle = subtitle; self.items = items; self.rowH = rowH
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    private func row(at p: NSPoint) -> Int? {
        let i = Int((p.y - 70) / rowH)
        return p.y >= 70 && items.indices.contains(i) ? i : nil
    }

    override func mouseMoved(with e: NSEvent) {
        let h = row(at: convert(e.locationInWindow, from: nil))
        if h != hover { hover = h; needsDisplay = true }
    }

    override func mouseDown(with e: NSEvent) {
        if let i = row(at: convert(e.locationInWindow, from: nil)) { onPick?(i) }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.1, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14).fill()
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white]
        let subAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 0.65, alpha: 1)]
        (title as NSString).draw(at: NSPoint(x: 18, y: 16), withAttributes: titleAttrs)
        (subtitle as NSString).draw(in: NSRect(x: 18, y: 38, width: bounds.width - 36, height: 28), withAttributes: subAttrs)
        for (i, it) in items.enumerated() {
            let y = 70 + CGFloat(i) * rowH
            let r = NSRect(x: 8, y: y, width: bounds.width - 16, height: rowH - 4)
            if hover == i && it.enabled {
                NSColor(white: 1, alpha: 0.08).setFill(); NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
            }
            let alpha: CGFloat = it.enabled ? 1 : 0.32
            let keyBox = NSRect(x: 16, y: y + 7, width: 46, height: 22)
            NSColor(white: 1, alpha: 0.14 * alpha).setFill()
            NSBezierPath(roundedRect: keyBox, xRadius: 5, yRadius: 5).fill()
            let keyAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
                                                           .foregroundColor: NSColor(white: 1, alpha: alpha)]
            let ks = (it.key as NSString).size(withAttributes: keyAttrs)
            (it.key as NSString).draw(at: NSPoint(x: keyBox.midX - ks.width / 2, y: keyBox.midY - ks.height / 2), withAttributes: keyAttrs)
            (it.title as NSString).draw(at: NSPoint(x: 74, y: y + 3),
                                        withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                         .foregroundColor: NSColor(white: 1, alpha: alpha)])
            (it.detail as NSString).draw(at: NSPoint(x: 74, y: y + 20),
                                         withAttributes: [.font: NSFont.systemFont(ofSize: 11),
                                                          .foregroundColor: NSColor(white: 0.7, alpha: alpha)])
        }
        ("Esc closes · right ⌥ toggles" as NSString).draw(at: NSPoint(x: 18, y: bounds.height - 22), withAttributes: subAttrs)
    }
}
