import AppKit

extension NSScreen {
    /// 当前工作所在的显示器：优先跟随键盘焦点窗口，其次跟随鼠标位置。
    static var active: NSScreen? {
        if let screen = (NSApp.keyWindow ?? NSApp.mainWindow)?.screen {
            return screen
        }
        let mouse = NSEvent.mouseLocation
        if let screen = screens.first(where: { $0.frame.contains(mouse) }) {
            return screen
        }
        return main ?? screens.first
    }
}
