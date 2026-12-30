import AppKit
import QuartzCore

final class TabToolTipOwner: NSObject, NSViewToolTipOwner {
    weak var controller: SiteWindowController?
    weak var tab: TabItem?

    init(controller: SiteWindowController, tab: TabItem) {
        self.controller = controller
        self.tab = tab
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        guard let controller, let tab else { return "" }
        return controller.tooltipText(for: tab)
    }
}

private final class TabDragPreview: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private func drawTabCornerExtensions(frame: NSRect, color: NSColor) {
    let radius: CGFloat = 10
    color.setFill()
    let left = NSBezierPath()
    left.move(to: NSPoint(x: frame.minX - radius, y: frame.minY))
    left.curve(to: NSPoint(x: frame.minX, y: frame.minY + radius),
               controlPoint1: NSPoint(x: frame.minX - radius * 0.45, y: frame.minY),
               controlPoint2: NSPoint(x: frame.minX - radius * 0.45, y: frame.minY))
    left.line(to: NSPoint(x: frame.minX + 1, y: frame.minY + radius))
    left.line(to: NSPoint(x: frame.minX + 1, y: frame.minY))
    left.close()
    left.fill()
    let right = NSBezierPath()
    right.move(to: NSPoint(x: frame.maxX, y: frame.minY + radius))
    right.curve(to: NSPoint(x: frame.maxX + radius, y: frame.minY),
                controlPoint1: NSPoint(x: frame.maxX + radius * 0.45, y: frame.minY),
                controlPoint2: NSPoint(x: frame.maxX + radius * 0.45, y: frame.minY))
    right.line(to: NSPoint(x: frame.maxX - 1, y: frame.minY))
    right.line(to: NSPoint(x: frame.maxX - 1, y: frame.minY + radius))
    right.close()
    right.fill()
}

final class DraggableTabView: AppearanceBackgroundView {
    let tabID: UUID
    var onActivate: ((UUID) -> Void)?
    var onDrop: ((UUID, Int) -> Void)?
    var equalWidthConstraint: NSLayoutConstraint?
    private var dragPreview: TabDragPreview?
    private var dragStartX: CGFloat = 0
    private var originalFrame: NSRect = .zero
    private var dropIndex: Int?
    private var shiftedTabs: [DraggableTabView] = []

    init(tabID: UUID, backgroundColor: NSColor) {
        self.tabID = tabID
        super.init(backgroundColor: backgroundColor)
    }

    required init?(coder: NSCoder) { return nil }

    func enableDragging(on view: NSView) {
        let pan = NSPanGestureRecognizer(target: self, action: #selector(dragTab(_:)))
        pan.delaysPrimaryMouseButtonEvents = true
        view.addGestureRecognizer(pan)
    }

    @objc private func dragTab(_ gesture: NSPanGestureRecognizer) {
        guard let stack = superview as? NSStackView, let parent = stack.superview else { return }
        let location = gesture.location(in: parent)
        switch gesture.state {
        case .began:
            onActivate?(tabID)
            parent.layoutSubtreeIfNeeded()
            guard let representation = bitmapImageRepForCachingDisplay(in: bounds) else { return }
            cacheDisplay(in: bounds, to: representation)
            let snapshot = NSImage(size: bounds.size)
            snapshot.addRepresentation(representation)
            let cornerWidth: CGFloat = 10
            let image = NSImage(size: NSSize(width: bounds.width + cornerWidth * 2, height: bounds.height), flipped: false) { rect in
                let tabRect = rect.insetBy(dx: cornerWidth, dy: 0)
                drawTabCornerExtensions(frame: tabRect, color: SiteChromeColors.selectedTab)
                NSGraphicsContext.saveGraphicsState()
                let tabShape = NSBezierPath(roundedRect: tabRect, xRadius: 7, yRadius: 7)
                tabShape.appendRect(NSRect(x: tabRect.minX, y: tabRect.minY, width: tabRect.width, height: 7))
                tabShape.addClip()
                SiteChromeColors.selectedTab.setFill()
                tabRect.fill()
                snapshot.draw(in: tabRect, from: .zero, operation: .sourceOver, fraction: 1)
                NSGraphicsContext.restoreGraphicsState()
                return true
            }
            originalFrame = convert(bounds, to: parent)
            dragStartX = location.x
            let preview = TabDragPreview(frame: originalFrame.insetBy(dx: -cornerWidth, dy: 0))
            preview.image = image
            preview.imageScaling = .scaleAxesIndependently
            parent.addSubview(preview, positioned: .above, relativeTo: stack)
            dragPreview = preview
            alphaValue = 0.4
            parent.needsDisplay = true
        case .changed:
            guard let preview = dragPreview else { return }
            let stackFrame = stack.convert(stack.bounds, to: parent)
            let x = min(max(originalFrame.minX + location.x - dragStartX, stackFrame.minX),
                        stackFrame.maxX - originalFrame.width)
            preview.frame = NSRect(x: x, y: originalFrame.minY,
                                   width: originalFrame.width, height: originalFrame.height).insetBy(dx: -10, dy: 0)
            let center = parent.convert(NSPoint(x: preview.frame.midX, y: originalFrame.midY), to: stack).x
            let others = stack.arrangedSubviews.compactMap { $0 as? DraggableTabView }.filter { $0 !== self }
            let targetIndex = others.filter { $0.frame.midX < center }.count
            if dropIndex != targetIndex {
                dropIndex = targetIndex
                updateTabAvoidance(in: stack, targetIndex: targetIndex)
            }
        case .ended, .cancelled, .failed:
            dragPreview?.removeFromSuperview()
            dragPreview = nil
            alphaValue = 1
            parent.needsDisplay = true
            let index = dropIndex
            dropIndex = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for tab in shiftedTabs {
                tab.layer?.removeAnimation(forKey: "tabAvoidance")
                tab.layer?.setAffineTransform(.identity)
            }
            CATransaction.commit()
            shiftedTabs.removeAll()
            if gesture.state == .ended, let index { onDrop?(tabID, index) }
        default:
            break
        }
    }

    private func updateTabAvoidance(in stack: NSStackView, targetIndex: Int) {
        let tabs = stack.arrangedSubviews.compactMap { $0 as? DraggableTabView }
        guard let sourceIndex = tabs.firstIndex(where: { $0 === self }) else { return }
        let distance = frame.width + stack.spacing
        for (index, tab) in tabs.enumerated() where tab !== self {
            let offset: CGFloat
            if targetIndex > sourceIndex && index > sourceIndex && index <= targetIndex {
                offset = -distance
            } else if targetIndex < sourceIndex && index >= targetIndex && index < sourceIndex {
                offset = distance
            } else {
                offset = 0
            }
            guard let layer = tab.layer else { continue }
            let transform = CGAffineTransform(translationX: offset, y: 0)
            guard layer.affineTransform() != transform else { continue }
            let animation = CABasicAnimation(keyPath: "transform")
            animation.fromValue = NSValue(caTransform3D: layer.presentation()?.transform ?? layer.transform)
            animation.toValue = NSValue(caTransform3D: CATransform3DMakeTranslation(offset, 0, 0))
            animation.duration = 0.16
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.setAffineTransform(transform)
            CATransaction.commit()
            layer.add(animation, forKey: "tabAvoidance")
            if offset != 0 && !shiftedTabs.contains(where: { $0 === tab }) { shiftedTabs.append(tab) }
        }
    }
}

final class TitlebarBackgroundView: AppearanceBackgroundView {
    weak var selectedTab: NSView?
    weak var tabStack: NSStackView?

    override init(backgroundColor: NSColor) {
        super.init(backgroundColor: backgroundColor)
    }

    required init?(coder: NSCoder) { return nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let tabStack {
            SiteChromeColors.tabSeparator.setFill()
            for (left, right) in zip(tabStack.arrangedSubviews, tabStack.arrangedSubviews.dropFirst()) {
                guard left !== selectedTab, right !== selectedTab else { continue }
                let leftFrame = convert(left.bounds, from: left)
                let rightFrame = convert(right.bounds, from: right)
                let separator = NSRect(x: (leftFrame.maxX + rightFrame.minX) / 2 - 0.5,
                                       y: leftFrame.midY - 10, width: 1, height: 20)
                NSBezierPath(roundedRect: separator, xRadius: 0.5, yRadius: 0.5).fill()
            }
        }
        guard let selectedTab, selectedTab.superview != nil else { return }
        let frame = convert(selectedTab.bounds, from: selectedTab)
        let color = SiteChromeColors.selectedTab.withAlphaComponent(selectedTab.alphaValue)
        drawTabCornerExtensions(frame: frame, color: color)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
            switch action.lowercased() {
            case "maximize": window.performZoom(nil)
            case "minimize": window.performMiniaturize(nil)
            default: break
            }
        } else {
            window.performDrag(with: event)
        }
    }
}
