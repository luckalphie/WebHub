import AppKit

// 单实例保护：同一个 bundle 标识只允许一个宿主进程。
//
// 两个实例并存时它们会互相抢 `CFMessagePort`（后启动的那个建不出端口，
// 于是它点任何站点图标都打不开窗口），而且共用同一份 WebKit 数据仓库。
// 发现已有实例就把它叫到前台，自己安静退出。
if let bundleID = Bundle.main.bundleIdentifier {
    let myPID = ProcessInfo.processInfo.processIdentifier
    let others = NSRunningApplication
        .runningApplications(withBundleIdentifier: bundleID)
        .filter { $0.processIdentifier != myPID }
    // 两个实例同时启动时可能互相看见对方；最低 PID 留下，避免两边都退出。
    if let existing = others.min(by: { $0.processIdentifier < $1.processIdentifier }),
       existing.processIdentifier < myPID {
        _ = existing.activate()
        exit(0)
    }
}

let launcherApp = NSApplication.shared
let launcherDelegate = LauncherAppDelegate()
launcherApp.delegate = launcherDelegate
launcherApp.setActivationPolicy(.regular)
launcherApp.run()
