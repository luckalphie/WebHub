import AppKit

let tabPasteboardType = NSPasteboard.PasteboardType("cn.webhub.tab")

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

final class DraggableTabView: AppearanceBackgroundView, NSDraggingSource {
    let tabID: UUID
    var onDrop: ((UUID, Int) -> Void)?
    var pendingIndex: Int?
    var equalWidthConstraint: NSLayoutConstraint?

    init(tabID: UUID, backgroundColor: NSColor) {
        self.tabID = tabID
        super.init(backgroundColor: backgroundColor)
    }

    required init?(coder: NSCoder) { return nil }

    func enableDragging(on view: NSView) {
        let pan = NSPanGestureRecognizer(target: self, action: #selector(beginTabDrag(_:)))
        pan.delaysPrimaryMouseButtonEvents = true
        view.addGestureRecognizer(pan)
    }

    @objc private func beginTabDrag(_ gesture: NSPanGestureRecognizer) {
        guard gesture.state == .began, let event = NSApp.currentEvent, event.type == .leftMouseDragged,
              let representation = bitmapImageRepForCachingDisplay(in: bounds) else { return }
        cacheDisplay(in: bounds, to: representation)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(representation)
        let item = NSPasteboardItem()
        item.setString(tabID.uuidString, forType: tabPasteboardType)
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        draggingItem.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) { alphaValue = 0.4 }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        alphaValue = 1
        if operation.contains(.move), let index = pendingIndex { onDrop?(tabID, index) }
        pendingIndex = nil
    }
}

final class TitlebarBackgroundView: AppearanceBackgroundView {
    weak var selectedTab: NSView?
    weak var tabStack: NSStackView?
    private let insertionMarker = CALayer()

    override init(backgroundColor: NSColor) {
        super.init(backgroundColor: backgroundColor)
        registerForDraggedTypes([tabPasteboardType])
        insertionMarker.backgroundColor = NSColor.controlAccentColor.cgColor
        insertionMarker.zPosition = 1000
        insertionMarker.isHidden = true
        layer?.addSublayer(insertionMarker)
    }

    required init?(coder: NSCoder) { return nil }

    private func dropTarget(_ sender: NSDraggingInfo) -> (DraggableTabView, Int, CGFloat)? {
        guard let source = sender.draggingSource as? DraggableTabView,
              let stack = tabStack, source.superview === stack else { return nil }
        let point = stack.convert(sender.draggingLocation, from: nil)
        let others = stack.arrangedSubviews.compactMap { $0 as? DraggableTabView }.filter { $0 !== source }
        let index = others.filter { $0.frame.midX < point.x }.count
        let x = index < others.count ? others[index].frame.minX - stack.spacing / 2 : (others.last?.frame.maxX ?? source.frame.minX) + stack.spacing / 2
        return (source, index, convert(NSPoint(x: x, y: 0), from: stack).x)
    }

    private func updateDropMarker(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let (_, _, x) = dropTarget(sender) else { insertionMarker.isHidden = true; return [] }
        insertionMarker.frame = CGRect(x: x - 1, y: 5, width: 2, height: 30)
        insertionMarker.isHidden = false
        return .move
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { updateDropMarker(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { updateDropMarker(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { insertionMarker.isHidden = true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        insertionMarker.isHidden = true
        guard let (source, index, _) = dropTarget(sender) else { return false }
        source.pendingIndex = index
        return true
    }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) { insertionMarker.isHidden = true }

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
        let radius: CGFloat = 10
        SiteChromeColors.selectedTab.setFill()
        let left = NSBezierPath()
        left.move(to: NSPoint(x: frame.minX - radius, y: frame.minY))
        left.curve(to: NSPoint(x: frame.minX, y: frame.minY + radius), controlPoint1: NSPoint(x: frame.minX - radius * 0.45, y: frame.minY), controlPoint2: NSPoint(x: frame.minX - radius * 0.45, y: frame.minY))
        left.line(to: NSPoint(x: frame.minX, y: frame.minY))
        left.close()
        left.fill()
        let right = NSBezierPath()
        right.move(to: NSPoint(x: frame.maxX, y: frame.minY + radius))
        right.curve(to: NSPoint(x: frame.maxX + radius, y: frame.minY), controlPoint1: NSPoint(x: frame.maxX + radius * 0.45, y: frame.minY), controlPoint2: NSPoint(x: frame.maxX + radius * 0.45, y: frame.minY))
        right.line(to: NSPoint(x: frame.maxX, y: frame.minY))
        right.close()
        right.fill()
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
