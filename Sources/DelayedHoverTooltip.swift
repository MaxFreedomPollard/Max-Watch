import AppKit
import Foundation

// MARK: - Deterministic 1-Second Delayed Hover Tooltip State Machine

final class DelayedTooltipStateMachine {
    let delaySeconds: TimeInterval

    private(set) var hoveredId: String? = nil
    private(set) var hoveredText: String? = nil
    private(set) var hoverStartedAt: Date? = nil
    private(set) var isVisible: Bool = false

    init(delaySeconds: TimeInterval = 1.0) {
        self.delaySeconds = max(0.1, delaySeconds)
    }

    func hoverEntered(id: String, text: String, at now: Date = Date()) {
        if hoveredId == id {
            hoveredText = text
            return
        }
        hoveredId = id
        hoveredText = text
        hoverStartedAt = now
        isVisible = false
    }

    func hoverExited(id: String? = nil) {
        if let target = id, hoveredId != target {
            return
        }
        hoveredId = nil
        hoveredText = nil
        hoverStartedAt = nil
        isVisible = false
    }

    func cancelOnInteraction() {
        hoveredId = nil
        hoveredText = nil
        hoverStartedAt = nil
        isVisible = false
    }

    @discardableResult
    func evaluate(at now: Date = Date()) -> (visible: Bool, id: String?, text: String?) {
        guard let id = hoveredId, let text = hoveredText, let started = hoverStartedAt else {
            isVisible = false
            return (false, nil, nil)
        }
        if now.timeIntervalSince(started) >= delaySeconds {
            isVisible = true
            return (true, id, text)
        }
        isVisible = false
        return (false, id, text)
    }
}

// MARK: - Silent, Minimal, Mouse-Transparent Floating Tooltip Pill

final class SilentFloatingTooltipView: NSView {
    private var tooltipText: String = ""
    private var anchorRectInParent: NSRect = .zero

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Strictly non-interactive: never intercepts clicks or interferes with any control!
        return nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(text: String, anchorRectInSuperview: NSRect) {
        guard let superview = self.superview else { return }
        self.tooltipText = text
        self.anchorRectInParent = anchorRectInSuperview

        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byWordWrapping
        para.lineSpacing = 1.5
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(calibratedWhite: 0.95, alpha: 1.0),
            .paragraphStyle: para
        ]

        let maxTextW: CGFloat = 292.0
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let measured = attrStr.boundingRect(
            with: NSSize(width: maxTextW, height: 140.0),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        let padX: CGFloat = 11.0
        let padY: CGFloat = 7.0
        let w = ceil(measured.width) + padX * 2.0
        let h = ceil(measured.height) + padY * 2.0

        let boundsW = superview.bounds.width
        let boundsH = superview.bounds.height

        var x = anchorRectInSuperview.midX - w * 0.5
        x = max(10.0, min(boundsW - w - 10.0, x))

        // Prefer placing cleanly just above the hovered control; flip below if near the top edge
        var y = anchorRectInSuperview.maxY + 8.0
        if y + h > boundsH - 10.0 {
            y = max(10.0, anchorRectInSuperview.minY - h - 8.0)
        }

        frame = NSRect(x: round(x), y: round(y), width: w, height: h)
        if isHidden {
            alphaValue = 0.0
            isHidden = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                self.animator().alphaValue = 1.0
            }
        } else {
            alphaValue = 1.0
        }
        needsDisplay = true
    }

    func hideImmediately() {
        guard !isHidden else { return }
        alphaValue = 0.0
        isHidden = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext, !tooltipText.isEmpty else { return }

        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = CGPath(roundedRect: rect, cornerWidth: 7.0, cornerHeight: 7.0, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2.0), blur: 8.0, color: NSColor(calibratedWhite: 0, alpha: 0.55).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.13, alpha: 0.96).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.addPath(path)
        ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.18).cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byWordWrapping
        para.lineSpacing = 1.5
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 0.95, alpha: 1.0),
            .paragraphStyle: para
        ]
        let textRect = bounds.insetBy(dx: 11.0, dy: 7.0)
        NSAttributedString(string: tooltipText, attributes: attrs).draw(
            with: textRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
    }
}

// MARK: - Window-Scoped Setting-Toggle Hover Coordinator (~1.0s Delay)

final class HoverTooltipController: NSObject {
    private struct Entry {
        let id: String
        weak var view: NSView?
        let descriptionProvider: () -> String
        let tracker: NSTrackingArea
    }

    private weak var hostRootView: NSView?
    private let tooltipView = SilentFloatingTooltipView()
    private let stateMachine: DelayedTooltipStateMachine
    private var entries: [String: Entry] = [:]
    private var hoverTimer: Timer?
    private var localEventMonitor: Any?

    init(hostRootView: NSView, delaySeconds: TimeInterval = 1.0) {
        self.hostRootView = hostRootView
        self.stateMachine = DelayedTooltipStateMachine(delaySeconds: delaySeconds)
        super.init()
        hostRootView.addSubview(tooltipView)
        installInteractionCancellationMonitor()
    }

    deinit {
        teardown()
    }

    func teardown() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        if let mon = localEventMonitor {
            NSEvent.removeMonitor(mon)
            localEventMonitor = nil
        }
        for (_, entry) in entries {
            entry.view?.removeTrackingArea(entry.tracker)
        }
        entries.removeAll()
        tooltipView.hideImmediately()
    }

    func register(view: NSView, id: String, description: @escaping () -> String) {
        if let existing = entries[id] {
            existing.view?.removeTrackingArea(existing.tracker)
        }
        // Clear native .toolTip so macOS never stacks a duplicate yellow system tooltip on top
        view.toolTip = nil
        view.setAccessibilityHelp(description())

        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: ["id": id]
        )
        view.addTrackingArea(area)
        entries[id] = Entry(id: id, view: view, descriptionProvider: description, tracker: area)
    }

    func hideAndCancel() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        stateMachine.cancelOnInteraction()
        tooltipView.hideImmediately()
    }

    private func installInteractionCancellationMonitor() {
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            self?.hideAndCancel()
            return event
        }
    }

    @objc func mouseEntered(_ event: NSEvent) {
        guard let id = event.trackingArea?.userInfo?["id"] as? String,
              let entry = entries[id],
              let targetView = entry.view,
              !targetView.isHiddenOrHasHiddenAncestor else {
            return
        }
        let text = entry.descriptionProvider()
        targetView.setAccessibilityHelp(text)
        stateMachine.hoverEntered(id: id, text: text, at: Date())
        tooltipView.hideImmediately()

        hoverTimer?.invalidate()
        let timer = Timer(timeInterval: stateMachine.delaySeconds, repeats: false) { [weak self] _ in
            self?.presentTooltipIfStillHovering(expectedId: id)
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverTimer = timer
    }

    @objc func mouseExited(_ event: NSEvent) {
        let id = event.trackingArea?.userInfo?["id"] as? String
        hoverTimer?.invalidate()
        hoverTimer = nil
        stateMachine.hoverExited(id: id)
        tooltipView.hideImmediately()
    }

    private func presentTooltipIfStillHovering(expectedId: String) {
        let eval = stateMachine.evaluate(at: Date())
        guard eval.visible,
              eval.id == expectedId,
              let text = eval.text,
              let root = hostRootView,
              let entry = entries[expectedId],
              let targetView = entry.view,
              !targetView.isHiddenOrHasHiddenAncestor,
              let win = root.window,
              win.isKeyWindow else {
            tooltipView.hideImmediately()
            return
        }

        // Verify pointer is still inside targetView bounds
        let mouseScreen = NSEvent.mouseLocation
        let mouseWin = win.convertPoint(fromScreen: mouseScreen)
        let mouseInTarget = targetView.convert(mouseWin, from: nil)
        guard targetView.bounds.contains(mouseInTarget) else {
            hideAndCancel()
            return
        }

        // Ensure tooltip stays topmost inside hostRootView
        if tooltipView.superview === root {
            tooltipView.removeFromSuperview()
            root.addSubview(tooltipView, positioned: .above, relativeTo: nil)
        }
        let anchorInRoot = root.convert(targetView.bounds, from: targetView)
        tooltipView.show(text: text, anchorRectInSuperview: anchorInRoot)
    }
}
