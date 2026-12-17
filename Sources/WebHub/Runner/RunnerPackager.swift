import Foundation
import AppKit
import CryptoKit
import Security
import WebHubIPC

/// 把站点打包成独立的 .app，从而在 Dock 里拥有自己的图标
enum RunnerPackager {
    private struct PackageInput {
        let app: WebApp
        let iconData: Data?
        let runnerData: Data
        let stamp: String
        let destination: URL
        let installDirectory: URL
        let stagingRoot: URL
        let runtime: Bool
        let hostBundlePath: String
    }

    private struct PackageOutput {
        let finalURL: URL
        let stagingRoot: URL?
    }

    private static let packagingQueue = DispatchQueue(label: "cn.webhub.runner-packaging", qos: .utility)
    private static let standaloneKey = "WebHub.createStandaloneApps"
    static var createsStandaloneApps: Bool {
        get { UserDefaults.standard.bool(forKey: standaloneKey) }
        set { UserDefaults.standard.set(newValue, forKey: standaloneKey) }
    }
    static var hasStandalonePreference: Bool { UserDefaults.standard.object(forKey: standaloneKey) != nil }
    static var isChangingStandaloneApps = false
    private static var pendingLaunches: Set<String> = []

    /// 给 ~/Applications/WebHub Apps 设置 Edge Apps 风格的文件夹图标。
    /// 文件夹不存在时静默跳过。
    static func refreshRunnerDirectoryIcon() {
        let directory = AppStore.shared.runnerDir
        guard FileManager.default.fileExists(atPath: directory.path),
              let folderIcon = IconBuilder.folderIcon() else { return }
        NSWorkspace.shared.setIcon(folderIcon, forFile: directory.path, options: [])
    }

    private static var runtimeDir: URL {
        AppStore.shared.rootDir.appendingPathComponent("runtime-shims", isDirectory: true)
    }
    static var runtimeHelperURL: URL {
        runtimeDir.appendingPathComponent("WebHubHelper.app", isDirectory: true)
    }
    private static var buildStagingDir: URL {
        AppStore.shared.rootDir.appendingPathComponent("build-staging", isDirectory: true)
    }

    /// 微信式内嵌 Helper：固定使用主 App 资源中的 Helper，不复制到用户目录。
    static var embeddedHelperURL: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("WebHubRunner.app"),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/MacOS/WebHubRunner").path)
        else { return nil }
        return url
    }

    static func runnerBinaryPath() -> String? {
        // 正式形态：打包脚本把 WebHubRunner.app 内嵌在宿主 Resources 里
        if let res = Bundle.main.resourceURL?
            .appendingPathComponent("WebHubRunner.app")
            .appendingPathComponent("Contents/MacOS/WebHubRunner").path,
           FileManager.default.fileExists(atPath: res) {
            return res
        }
        // 开发态：`swift build` 产出的两个可执行文件在同目录
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
        let dev = exeDir.appendingPathComponent("WebHubRunner").path
        if FileManager.default.fileExists(atPath: dev) { return dev }
        return nil
    }

    /// 站点名 → 可用的包文件名（去掉文件系统非法字符，限制长度）
    static func bundleName(for app: WebApp) -> String {
        var name = app.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        name = name.components(separatedBy: bad).joined(separator: "-")
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if name.isEmpty { name = "WebApp" }
        if name.count > 40 { name = String(name.prefix(40)) }
        return name
    }

    /// 站点 .app 的路径。
    /// ⚠️ 包目录名必须用站点名而不是 UUID：Dock 在某些情况下（新建包、LS 缓存未及时刷新）
    /// 会回退用「包文件名」当悬停标签，UUID 目录名就会显示成一串乱码。
    static func bundleURL(for app: WebApp, runtime: Bool = false) -> URL {
        let dir = runtime ? AppStore.shared.appDataDir(for: app.id) : AppStore.shared.runnerDir
        let base = bundleName(for: app)
        // 保留已分配的同名冲突路径，避免其他应用删除后生成第二份站点包。
        if let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
           let existing = entries.first(where: {
               let name = $0.deletingPathExtension().lastPathComponent
               return $0.pathExtension == "app" && (name == base || name.hasPrefix("\(base)-\(app.id)")) && appID(in: $0) == app.id
           }) {
            return existing
        }
        var index = 0
        while true {
            let suffix = index == 0 ? "" : (index == 1 ? "-\(app.id)" : "-\(app.id)-\(index)")
            let candidate = dir.appendingPathComponent("\(base)\(suffix).app")
            if !FileManager.default.fileExists(atPath: candidate.path) || appID(in: candidate) == app.id {
                return candidate
            }
            index += 1
        }
    }

    static func appID(in bundle: URL) -> String? {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any] else { return nil }
        guard let id = dict["WebHubAppID"] as? String, UUID(uuidString: id) != nil,
              dict["CFBundleIdentifier"] as? String == "cn.webhub.runner.\(id)" else { return nil }
        return id
    }

    static func standaloneBundles() throws -> [URL] {
        let dir = AppStore.shared.runnerDir
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey])
            .filter { url in
                url.pathExtension == "app" && (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true && appID(in: url) != nil
            }
    }

    static func deleteStandaloneBundles(_ bundles: [URL]) throws {
        for url in bundles {
            guard appID(in: url) != nil else { continue }
            try FileManager.default.removeItem(at: url)
        }
    }

    /// 清理上次进程中断留下的临时包；正式包只有完整签名后才会从暂存目录移入。
    static func removeStaleBuildArtifacts() {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: buildStagingDir, includingPropertiesForKeys: nil
        ) else { return }
        for entry in entries { try? FileManager.default.removeItem(at: entry) }
    }

    private static func makeStagingRoot() -> URL {
        buildStagingDir.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
    }

    private static func makeRuntimeIcon(
        for app: WebApp,
        iconPNG: Data?,
        destination: URL
    ) -> Bool {
        let glyph = iconPNG.flatMap { NSImage(data: $0) }
        guard let png = (app.effectiveIconMode == .website
                ? glyph.flatMap { IconBuilder.composeIcon(glyph: $0, accent: app.accent) }
                : nil)
                ?? IconBuilder.nameIcon(name: app.name, accent: app.accent) else { return false }
        return (try? png.write(to: destination, options: .atomic)) != nil
    }

    /// 未开启独立 App 时只在后台生成站点图标，运行器始终复用宿主内嵌 Helper。
    private static func ensureRuntimeIconAsync(
        for app: WebApp,
        iconPNG: Data?,
        completion: @escaping (URL?) -> Void
    ) {
        let stagingRoot = makeStagingRoot()
        let stagedIcon = stagingRoot.appendingPathComponent("runtime-icon.png")
        packagingQueue.async {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            } catch {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let generated = autoreleasepool {
                makeRuntimeIcon(for: app, iconPNG: iconPNG, destination: stagedIcon)
            }
            DispatchQueue.main.async {
                defer { try? fm.removeItem(at: stagingRoot) }
                guard generated,
                      AppStore.shared.apps.first(where: { $0.id == app.id }) == app else {
                    completion(nil)
                    return
                }
                let destination = AppStore.shared.appDataDir(for: app.id).appendingPathComponent("runtime-icon.png")
                completion(installFile(stagedIcon, at: destination) ? destination : nil)
            }
        }
    }

    /// 清理旧版本生成在 Application Support 中的 runtime shim。
    static func removeLegacyRuntimeShims() {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: runtimeDir, includingPropertiesForKeys: nil) else { return }
        let running = NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.bundleIdentifier == "cn.webhub.runtime-helper"
        }
        for entry in entries where entry.pathExtension == "app" {
            let path = entry.resolvingSymlinksInPath().path
            if let process = running.first(where: {
                $0.bundleURL?.resolvingSymlinksInPath().path == path
            }) {
                // 旧版 Helper 没有宿主存活监控；先正常退出，确认结束后再删除包。
                process.terminate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    if process.isTerminated { try? FileManager.default.removeItem(at: entry) }
                }
            } else {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    /// 只迁移能确认属于现有站点的旧应用，不覆盖目标目录中的其他文件。
    static func migrateLegacyBundles() {
        let fm = FileManager.default
        let store = AppStore.shared
        let dirs = [store.legacyRunnerDir, store.runnerDir]
        for dir in dirs {
            guard let bundles = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for legacy in bundles where legacy.pathExtension == "app" {
                guard let id = appID(in: legacy),
                      let app = store.apps.first(where: { $0.id == id }) else { continue }
                let target = bundleURL(for: app)
                guard legacy.standardizedFileURL != target.standardizedFileURL,
                      !fm.fileExists(atPath: target.path) else { continue }
                do {
                    try fm.moveItem(at: legacy, to: target)
                } catch {
                    NSLog("[WebHub] 迁移站点应用失败：%@", error.localizedDescription)
                }
            }
        }
    }

    /// 包内容指纹：站点信息 + 源运行器哈希 + 图标标识。
    /// 用来判断「现有包是否已经是最新的」，避免每次点图标都重写二进制并重签。
    private static func makeStampText(
        for app: WebApp,
        runnerData: Data,
        iconData: Data?,
        hostBundlePath: String
    ) -> String {
        let runnerHash = SHA256.hash(data: runnerData).map { String(format: "%02x", $0) }.joined()
        let iconKey = iconData.map {
            SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined()
        } ?? ""
        // 图标绘制规则变化时更新版本，使已有站点包重新生成图标。
        return "icon-v14|\(app.id)|\(app.name)|\(app.url)|\(app.iconURL ?? "")|\(app.accent)|\(app.effectiveIconMode.rawValue)|\(runnerHash)|\(iconKey)|\(hostBundlePath)"
    }

    private static func stampURL(_ bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("Contents/Resources/webhub-stamp.txt")
    }

    private static func hasValidSignature(_ bundleURL: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), nil) == errSecSuccess
    }

    /// 包已是最新且二进制完整时返回 true —— 此时完全跳过覆盖与重签。
    private static func isUpToDate(_ input: PackageInput) -> Bool {
        guard let have = try? String(contentsOf: stampURL(input.destination), encoding: .utf8),
              have.trimmingCharacters(in: .whitespacesAndNewlines) == input.stamp
        else { return false }
        return hasValidSignature(input.destination)
    }

    /// 只在暂存目录构建并签名；主线程确认配置仍匹配后才安装正式包。
    private static func buildPackage(_ input: PackageInput) -> PackageOutput? {
        let fm = FileManager.default
        if fm.fileExists(atPath: input.destination.path), isUpToDate(input) {
            return PackageOutput(finalURL: input.destination, stagingRoot: nil)
        }

        let root = input.stagingRoot
        let bundleURL = root.appendingPathComponent("WebHubRunner.app", isDirectory: true)
        var keepStaging = false
        defer {
            if !keepStaging { try? fm.removeItem(at: root) }
        }
        let macosDir = bundleURL.appendingPathComponent("Contents/MacOS")
        let resDir = bundleURL.appendingPathComponent("Contents/Resources")
        do {
            try fm.createDirectory(at: macosDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: resDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let executable = macosDir.appendingPathComponent("WebHubRunner")
        do {
            try input.runnerData.write(to: executable, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        } catch {
            return nil
        }

        var iconName = ""
        let glyph = input.iconData.flatMap { NSImage(data: $0) }
        let themedIcon = (input.app.effectiveIconMode == .website
            ? glyph.flatMap { IconBuilder.composeIcon(glyph: $0, accent: input.app.accent) }
            : nil)
            ?? IconBuilder.nameIcon(name: input.app.name, accent: input.app.accent)
        if let png = themedIcon {
            let iconHash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            iconName = "AppIcon-\(iconHash.prefix(12))"
            let icnsURL = resDir.appendingPathComponent("\(iconName).icns")
            if !IconBuilder.icns(fromPNG: png, to: icnsURL) {
                iconName = ""
            }
        }

        var info: [String: Any] = [
            "CFBundleDisplayName": input.app.name,
            "CFBundleName": input.app.name,
            "CFBundleExecutable": "WebHubRunner",
            "CFBundleIdentifier": "cn.webhub.runner.\(input.app.id)",
            "CFBundleIconFile": iconName.isEmpty ? "AppIcon" : iconName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "12.0",
            "NSHighResolutionCapable": true,
            "LSUIElement": false,
            "NSAppTransportSecurity": [
                "NSAllowsArbitraryLoads": true,
                "NSAllowsArbitraryLoadsInWebContent": true,
                "NSAllowsLocalNetworking": true
            ],
            "WebHubAppID": input.app.id,
            "WebHubAppName": input.app.name,
            "WebHubAppURL": input.app.url
        ]
        // 宿主没运行时，独立站点包用当前宿主路径拉起 WebHub。
        let hostPath = input.hostBundlePath
        if hostPath.hasSuffix(".app") { info[WebHubIPC.hostPathKey] = hostPath }
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard (info as NSDictionary).write(to: plistURL, atomically: true) else { return nil }
        do {
            try input.stamp.write(to: stampURL(bundleURL), atomically: true, encoding: .utf8)
        } catch {
            NSLog("[WebHub] 写入站点应用指纹失败（%@）：%@", input.app.id, error.localizedDescription)
            return nil
        }

        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", bundleURL.path]
        sign.standardError = FileHandle.nullDevice
        sign.standardOutput = FileHandle.nullDevice
        do {
            try sign.run()
        } catch {
            NSLog("[WebHub] 启动站点应用签名失败（%@）：%@", input.app.id, error.localizedDescription)
            return nil
        }
        sign.waitUntilExit()
        guard sign.terminationReason == .exit, sign.terminationStatus == 0 else {
            NSLog("[WebHub] 站点应用签名失败（%@），退出状态：%d", input.app.id, sign.terminationStatus)
            return nil
        }
        guard hasValidSignature(bundleURL) else {
            NSLog("[WebHub] 站点应用签名校验失败（%@）", input.app.id)
            return nil
        }
        keepStaging = true
        return PackageOutput(finalURL: input.destination, stagingRoot: root)
    }

    private static func makePackageInput(
        for app: WebApp,
        iconPNG: Data?,
        runtime: Bool
    ) -> PackageInput? {
        guard let sourcePath = runnerBinaryPath(),
              let runnerData = try? Data(contentsOf: URL(fileURLWithPath: sourcePath)),
              runnerData.count >= 50_000 else { return nil }
        let iconData = iconPNG ?? AppStore.shared.iconURL(for: app)
            .flatMap { try? Data(contentsOf: $0) }
        let installDirectory = runtime ? AppStore.shared.appDataDir(for: app.id) : AppStore.shared.runnerDir
        let destination = bundleURL(for: app, runtime: runtime)
        return PackageInput(
            app: app,
            iconData: iconData,
            runnerData: runnerData,
            stamp: makeStampText(
                for: app,
                runnerData: runnerData,
                iconData: iconData,
                hostBundlePath: Bundle.main.bundlePath
            ),
            destination: destination,
            installDirectory: installDirectory,
            stagingRoot: makeStagingRoot(),
            runtime: runtime,
            hostBundlePath: Bundle.main.bundlePath
        )
    }

    static func ensureAppAsync(
        for app: WebApp,
        iconPNG: Data?,
        runtime: Bool = false,
        completion: @escaping (URL?) -> Void
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                ensureAppAsync(for: app, iconPNG: iconPNG, runtime: runtime, completion: completion)
            }
            return
        }
        guard !isChangingStandaloneApps, runtime || createsStandaloneApps else {
            completion(nil)
            return
        }
        guard let input = makePackageInput(for: app, iconPNG: iconPNG, runtime: runtime) else {
            completion(nil)
            return
        }

        packagingQueue.async {
            let output = autoreleasepool { buildPackage(input) }
            DispatchQueue.main.async {
                guard let output else {
                    completion(nil)
                    return
                }
                guard AppStore.shared.apps.first(where: { $0.id == app.id }) == app,
                      runtime || (createsStandaloneApps && !isChangingStandaloneApps) else {
                    if let root = output.stagingRoot { try? FileManager.default.removeItem(at: root) }
                    completion(nil)
                    return
                }
                guard let stagedRoot = output.stagingRoot else {
                    completion(output.finalURL)
                    return
                }
                defer { try? FileManager.default.removeItem(at: stagedRoot) }
                let stagedBundle = stagedRoot.appendingPathComponent("WebHubRunner.app", isDirectory: true)
                guard installBundle(stagedBundle, at: output.finalURL, for: input) else {
                    completion(nil)
                    return
                }
                completion(output.finalURL)
            }
        }
    }

    private static func installBundle(_ staged: URL, at destination: URL, for input: PackageInput) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return false
        }

        let backup = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).previous-\(UUID().uuidString)")
        let hadExisting = fm.fileExists(atPath: destination.path)
        do {
            if hadExisting { try fm.moveItem(at: destination, to: backup) }
            try fm.moveItem(at: staged, to: destination)
        } catch {
            if hadExisting, !fm.fileExists(atPath: destination.path) {
                try? fm.moveItem(at: backup, to: destination)
            }
            return false
        }
        if hadExisting { try? fm.removeItem(at: backup) }

        // 站点改名后旧包要清掉，否则 Dock 里会多留一个旧名字的图标。
        if let siblings = try? fm.contentsOfDirectory(
            at: input.installDirectory, includingPropertiesForKeys: nil
        ) {
            for sibling in siblings where sibling.pathExtension == "app"
                && sibling.standardizedFileURL != destination.standardizedFileURL
                && appID(in: sibling) == input.app.id {
                try? fm.removeItem(at: sibling)
            }
        }
        return true
    }

    private static func installFile(_ staged: URL, at destination: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let backup = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(destination.lastPathComponent).previous-\(UUID().uuidString)")
            let hadExisting = fm.fileExists(atPath: destination.path)
            if hadExisting { try fm.moveItem(at: destination, to: backup) }
            do {
                try fm.moveItem(at: staged, to: destination)
            } catch {
                if hadExisting { try? fm.moveItem(at: backup, to: destination) }
                throw error
            }
            if hadExisting { try? fm.removeItem(at: backup) }
            return true
        } catch {
            return false
        }
    }

    static func removeApp(_ app: WebApp) {
        let fm = FileManager.default
        let directories = [AppStore.shared.runnerDir, AppStore.shared.appDataDir(for: app.id)]
        for directory in directories {
            guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { continue }
            for url in entries where url.pathExtension == "app" && appID(in: url) == app.id {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// 参数位置固定，图标生成失败时也传空字符串，避免把应用名错当成图标路径。
    static func helperArguments(for app: WebApp, runtimeIconPath: String?) -> [String] {
        [app.id, runtimeIconPath ?? "", app.name]
    }

    /// 打开站点窗口
    static func launch(app: WebApp) {
        guard !isChangingStandaloneApps else { return }
        if SiteWindowManager.shared.hasRunningShim(for: app.id) {
            SiteWindowManager.shared.activate(app.id)
            return
        }
        guard pendingLaunches.insert(app.id).inserted else { return }
        let iconData = AppStore.shared.iconURL(for: app).flatMap { try? Data(contentsOf: $0) }
        if createsStandaloneApps {
            ensureAppAsync(for: app, iconPNG: iconData) { url in
                pendingLaunches.remove(app.id)
                guard let current = AppStore.shared.apps.first(where: { $0.id == app.id }),
                      current == app else { return }
                guard let url else {
                    if !isChangingStandaloneApps {
                        if createsStandaloneApps {
                            showOpenFailure(current, detail: WebHubLanguage.text("Unable to create the site app."))
                        } else {
                            launch(app: current)
                        }
                    }
                    return
                }
                open(bundle: url, app: current, runtimeIconPath: nil, standalone: true)
            }
        } else {
            guard let helper = embeddedHelperURL else {
                pendingLaunches.remove(app.id)
                showOpenFailure(app, detail: WebHubLanguage.text("The embedded Helper is missing."))
                return
            }
            ensureRuntimeIconAsync(for: app, iconPNG: iconData) { iconURL in
                pendingLaunches.remove(app.id)
                guard let current = AppStore.shared.apps.first(where: { $0.id == app.id }),
                      current == app else { return }
                if createsStandaloneApps, !isChangingStandaloneApps {
                    launch(app: current)
                    return
                }
                open(bundle: helper, app: current, runtimeIconPath: iconURL?.path, standalone: false)
            }
        }
    }

    private static func showOpenFailure(_ app: WebApp, detail: String) {
        let present = {
            let alert = NSAlert()
            alert.messageText = WebHubLanguage.format("Unable to open %@", app.name)
            alert.informativeText = detail
            alert.runModal()
        }
        if Thread.isMainThread { present() } else { DispatchQueue.main.async(execute: present) }
    }

    private static func open(bundle: URL, app: WebApp, runtimeIconPath: String?, standalone: Bool) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        // 共用内嵌 Helper 不在 Info.plist 固定站点身份，必须通过参数传入。
        if !standalone {
            cfg.createsNewApplicationInstance = true
            cfg.arguments = helperArguments(for: app, runtimeIconPath: runtimeIconPath)
        }
        NSWorkspace.shared.openApplication(at: bundle, configuration: cfg) { _, error in
            if let error = error {
                showOpenFailure(app, detail: error.localizedDescription)
            }
        }
    }
}
