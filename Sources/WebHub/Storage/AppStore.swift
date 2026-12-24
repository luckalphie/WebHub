import Foundation
import AppKit

// MARK: - 数据模型

enum SiteIconMode: String, Codable {
    case website, name
}

struct WebApp: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var url: String
    var iconFile: String?
    var iconURL: String?
    var accent: String
    var iconMode: SiteIconMode?
    var isolatedLogin: Bool?
    var supportedDomains: [String]?
    var effectiveIconMode: SiteIconMode { iconMode ?? .website }
    var usesIsolatedLogin: Bool { isolatedLogin ?? false }

    static func make(name: String, url: String, iconURL: String? = nil, accent: String? = nil, iconMode: SiteIconMode = .website, isolatedLogin: Bool = false, supportedDomains: [String] = []) -> WebApp {
        WebApp(id: UUID().uuidString.lowercased(),
               name: name,
               url: url,
               iconFile: nil,
               iconURL: iconURL?.isEmpty == false ? iconURL : nil,
               accent: accent ?? AccentPalette.defaultColor,
               iconMode: iconMode,
               isolatedLogin: isolatedLogin,
               supportedDomains: supportedDomains.isEmpty ? nil : supportedDomains)
    }
}

enum AccentPalette {
    static let defaultColor = "#FFFFFF"
    static let colors = [
        defaultColor, "#F06030", "#3B82F6", "#8B5CF6", "#10B981",
        "#F59E0B", "#EC4899", "#06B6D4", "#6366F1"
    ]

    /// 注意：绝不能在这里访问 AppStore.shared，
    /// 否则会与 AppStore 的 init 形成递归（dispatch_once 死锁）。
    static func random() -> String {
        colors.randomElement() ?? colors[0]
    }

    static func next(count: Int) -> String {
        colors[count % colors.count]
    }
}

/// 标签页会话（用于下次打开时恢复）
struct Bookmark: Codable {
    var id: UUID
    var title: String
    var url: String
    var iconData: Data? = nil
}

struct TabSession: Codable {
    var urls: [String]
    var activeIndex: Int
    var titles: [String]? = nil
    var windowSize: SavedWindowSize? = nil
    var windowPosition: SavedWindowPosition? = nil

    init(urls: [String], activeIndex: Int, titles: [String]? = nil,
         windowSize: SavedWindowSize? = nil, windowPosition: SavedWindowPosition? = nil) {
        self.urls = urls
        self.activeIndex = activeIndex
        self.titles = titles
        self.windowSize = windowSize
        self.windowPosition = windowPosition
    }

    private enum CodingKeys: String, CodingKey {
        case urls, activeIndex, titles, windowSize, windowPosition
        case legacyWindowFrame = "windowFrame"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        urls = try container.decode([String].self, forKey: .urls)
        activeIndex = try container.decode(Int.self, forKey: .activeIndex)
        titles = try container.decodeIfPresent([String].self, forKey: .titles)
        if let current = try container.decodeIfPresent(SavedWindowSize.self, forKey: .windowSize) {
            windowSize = current
        } else {
            windowSize = try container.decodeIfPresent(SavedWindowSize.self, forKey: .legacyWindowFrame)
        }
        windowPosition = try container.decodeIfPresent(SavedWindowPosition.self, forKey: .windowPosition)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(urls, forKey: .urls)
        try container.encode(activeIndex, forKey: .activeIndex)
        try container.encodeIfPresent(titles, forKey: .titles)
        try container.encodeIfPresent(windowSize, forKey: .windowSize)
        try container.encodeIfPresent(windowPosition, forKey: .windowPosition)
    }
}

struct SavedWindowSize: Codable {
    var width: Double
    var height: Double

    init(_ size: NSSize) {
        width = Double(size.width)
        height = Double(size.height)
    }

    var size: NSSize? {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return NSSize(width: width, height: height)
    }
}

struct SavedWindowPosition: Codable {
    var x: Double
    var y: Double

    init(_ point: NSPoint) {
        x = Double(point.x)
        y = Double(point.y)
    }

    var point: NSPoint? {
        guard x.isFinite, y.isFinite else { return nil }
        return NSPoint(x: x, y: y)
    }
}

// MARK: - 存储

final class AppStore {
    static let shared = AppStore()

    private let fm = FileManager.default
    private(set) var apps: [WebApp] = []

    let rootDir: URL
    let iconsDir: URL
    let runnerDir: URL
    var legacyRunnerDir: URL { rootDir.appendingPathComponent("runners", isDirectory: true) }
    private var appsFile: URL { rootDir.appendingPathComponent("apps.json") }
    private var sessionsFile: URL { rootDir.appendingPathComponent("sessions.json") }
    private var launcherSessionFile: URL { rootDir.appendingPathComponent("launcher-session.json") }

    /// 每个站点独立的数据目录。目录名使用稳定的 app id，不使用可变的站点名称。
    func appDataDir(for id: String) -> URL {
        rootDir.appendingPathComponent("apps", isDirectory: true).appendingPathComponent(safeStorageName(id), isDirectory: true)
    }

    private func safeStorageName(_ id: String) -> String {
        if UUID(uuidString: id) != nil { return id.lowercased() }
        return "id-" + id.utf8.map { String(format: "%02x", $0) }.joined()
    }

    private init() {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        rootDir = base.appendingPathComponent("WebHub", isDirectory: true)
        iconsDir = rootDir.appendingPathComponent("icons", isDirectory: true)
        runnerDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/WebHub Apps", isDirectory: true)
        for dir in [rootDir, runnerDir, rootDir.appendingPathComponent("apps", isDirectory: true)] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        load()
        migrateLegacyStorage()
    }

    // MARK: 读写

    /// 备份目录：放在 WebKit 的 launcher 数据目录里。
    ///
    /// 为什么不放在 `Application Support/WebHub` 自己旁边？
    /// 2026-11-04 出现过整个 `~/Library/Application Support/WebHub`
    /// 被外部整个删掉的情况（apps.json / icons / runners 全没）。
    /// 备份必须放在不会被同一个动作顺手带走的地方 —— 登录态存在
    /// `~/Library/WebKit/cn.webhub.launcher`，这里和它同生共死。
    private var backupDir: URL {
        let base = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("WebKit/cn.webhub.launcher", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private var appsBackupFile: URL { backupDir.appendingPathComponent("apps-backup.json") }
    private var sessionsBackupFile: URL { backupDir.appendingPathComponent("sessions-backup.json") }

    func load() {
        if let data = try? Data(contentsOf: appsFile),
           let decoded = try? JSONDecoder().decode([WebApp].self, from: data) {
            apps = decoded
            try? data.write(to: appsBackupFile, options: .atomic)
            return
        }
        // apps.json 不见了 / 坏了：优先从备份恢复，别让用户白配一遍
        if let data = try? Data(contentsOf: appsBackupFile),
           let decoded = try? JSONDecoder().decode([WebApp].self, from: data) {
            apps = decoded
            save()
            return
        }
        apps = AppStore.defaults()
        save()
    }

    func save() {
        do {
            try writeApps(apps)
        } catch {
            StorageIssueReporter.report("Failed to save apps", error: error)
        }
    }

    private func writeApps(_ values: [WebApp]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(values)
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try data.write(to: appsFile, options: .atomic)
        do {
            try data.write(to: appsBackupFile, options: .atomic)
        } catch {
            StorageIssueReporter.report("Failed to back up apps", error: error)
        }
    }

    /// 将旧版分散文件按站点迁移到 apps/<app-id>/，成功后清理空目录和旧文件。
    private func migrateLegacyStorage() {
        var allMigrated = true
        for app in apps {
            if let icon = iconURL(for: app),
               icon.deletingLastPathComponent().standardizedFileURL == iconsDir.standardizedFileURL {
                allMigrated = false
            }
            let hadLegacyBookmarks = Self.hasLegacyEntry(for: app.id, files: [bookmarksFile, bookmarksBackupFile])
            _ = bookmarks(for: app.id)
            if hadLegacyBookmarks,
               ![bookmarksFile(for: app.id, backup: false), bookmarksFile(for: app.id, backup: true)]
                .allSatisfy({ fm.fileExists(atPath: $0.path) }) {
                allMigrated = false
            }
            let hadLegacySession = Self.hasLegacyEntry(for: app.id, files: [sessionsFile, sessionsBackupFile])
            _ = session(for: app.id)
            if hadLegacySession,
               ![sessionFile(for: app.id, backup: false), sessionFile(for: app.id, backup: true)]
                .allSatisfy({ fm.fileExists(atPath: $0.path) }) {
                allMigrated = false
            }
        }
        guard allMigrated else {
            NSLog("WebHub: Legacy data migration incomplete; preserving original files.")
            return
        }
        let legacyPaths = [
            bookmarksFile, sessionsFile,
            rootDir.appendingPathComponent("bookmarks", isDirectory: true),
            rootDir.appendingPathComponent("sessions", isDirectory: true),
            iconsDir,
            bookmarksBackupFile, sessionsBackupFile,
            backupDir.appendingPathComponent("bookmarks", isDirectory: true),
            backupDir.appendingPathComponent("sessions", isDirectory: true)
        ]
        for path in legacyPaths {
            if fm.fileExists(atPath: path.path) { try? fm.removeItem(at: path) }
        }
    }

    static func hasLegacyEntry(for id: String, files: [URL]) -> Bool {
        files.contains { file in
            guard let data = try? Data(contentsOf: file),
                  let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return values[id] != nil
        }
    }

    private static func defaults() -> [WebApp] {
        [
            WebApp.make(name: "Bing", url: "https://www.bing.com")
        ]
    }

    // MARK: 增删改

    func add(name: String, url: String, iconURL: String? = nil, accent: String? = nil, iconMode: SiteIconMode = .website, isolatedLogin: Bool = false, supportedDomains: String? = nil) -> WebApp? {
        let normalizedIconURL = iconURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let app = WebApp.make(name: name, url: normalizedURL(url), iconURL: normalizedIconURL.map(normalizedURL), accent: accent, iconMode: iconMode, isolatedLogin: isolatedLogin, supportedDomains: Self.normalizeSupportedDomains(supportedDomains))
        var updated = apps
        updated.append(app)
        do {
            try writeApps(updated)
            apps = updated
            return app
        } catch {
            StorageIssueReporter.report("Failed to add app", error: error)
            return nil
        }
    }

    @discardableResult
    func update(id: String, name: String?, url: String?, iconURL: String?, accent: String?, iconMode: SiteIconMode?, isolatedLogin: Bool?, supportedDomains: String?) -> WebApp? {
        guard let idx = apps.firstIndex(where: { $0.id == id }) else { return nil }
        var updated = apps
        if let name = name, !name.isEmpty { updated[idx].name = name }
        if let url = url, !url.isEmpty { updated[idx].url = normalizedURL(url) }
        if let iconURL = iconURL { updated[idx].iconURL = iconURL.isEmpty ? nil : normalizedURL(iconURL) }
        if let accent = accent { updated[idx].accent = accent }
        if let iconMode = iconMode { updated[idx].iconMode = iconMode }
        if let isolatedLogin = isolatedLogin { updated[idx].isolatedLogin = isolatedLogin }
        if let supportedDomains = supportedDomains {
            updated[idx].supportedDomains = Self.normalizeSupportedDomains(supportedDomains)
        }
        do {
            try writeApps(updated)
            apps = updated
            return updated[idx]
        } catch {
            StorageIssueReporter.report("Failed to update app", error: error)
            return nil
        }
    }

    private static func normalizeSupportedDomains(_ raw: String?) -> [String] {
        let domains = (raw ?? "").split(separator: ",").compactMap { item -> String? in
            var domain = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if domain.hasPrefix("*.") { domain.removeFirst(2) }
            while domain.hasSuffix(".") { domain.removeLast() }
            return domain.isEmpty ? nil : domain
        }
        var seen = Set<String>()
        return domains.filter { seen.insert($0).inserted }
    }

    func remove(id: String) throws {
        guard let idx = apps.firstIndex(where: { $0.id == id }) else { return }
        let app = apps[idx]
        var updated = apps
        updated.remove(at: idx)
        // 先确认站点列表落盘，保存失败时保留原配置和全部数据。
        try writeApps(updated)
        apps = updated
        do {
            try removeBookmarks(for: id)
        } catch {
            StorageIssueReporter.report("Failed to remove bookmarks for \(id)", error: error)
        }
        if app.usesIsolatedLogin {
            CredentialStore.shared.deleteAll(appID: app.id)
        }
        if app.usesIsolatedLogin { SharedStorage.deletePersistentStore(for: app) }
        try? fm.removeItem(at: appDataDir(for: id))
        try? fm.removeItem(at: backupDir.appendingPathComponent("apps", isDirectory: true).appendingPathComponent(safeStorageName(id), isDirectory: true))
        if let icon = app.iconFile { try? fm.removeItem(at: iconsDir.appendingPathComponent(icon)) }
        // 包目录名与 UUID 无关了，交给打包器按站点名定位并注销
        RunnerPackager.removeApp(app)
    }

    /// 拖拽排序
    @discardableResult
    func move(from: String, to: String) -> Bool {
        guard let fromIdx = apps.firstIndex(where: { $0.id == from }),
              let toIdx = apps.firstIndex(where: { $0.id == to }),
              fromIdx != toIdx else { return true }
        var updated = apps
        let item = updated.remove(at: fromIdx)
        updated.insert(item, at: toIdx)
        do {
            try writeApps(updated)
            apps = updated
            return true
        } catch {
            StorageIssueReporter.report("Failed to reorder apps", error: error)
            return false
        }
    }

    func setIcon(id: String, png: Data) -> String? {
        guard let idx = apps.firstIndex(where: { $0.id == id }) else { return nil }
        let filename = "icon.png"
        let target = appDataDir(for: id).appendingPathComponent(filename)
        let previousData = try? Data(contentsOf: target)
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: target, options: .atomic)
        } catch { return nil }
        var updated = apps
        updated[idx].iconFile = filename
        do {
            try writeApps(updated)
            apps = updated
            return filename
        } catch {
            if let previousData {
                try? previousData.write(to: target, options: .atomic)
            } else {
                try? fm.removeItem(at: target)
            }
            StorageIssueReporter.report("Failed to save app icon metadata", error: error)
            return nil
        }
    }

    @discardableResult
    func clearIcon(id: String) -> Bool {
        guard let idx = apps.firstIndex(where: { $0.id == id }) else { return false }
        let previousIcon = apps[idx].iconFile
        var updated = apps
        updated[idx].iconFile = nil
        do {
            try writeApps(updated)
            apps = updated
        } catch {
            StorageIssueReporter.report("Failed to clear app icon metadata", error: error)
            return false
        }
        if let icon = previousIcon {
            try? fm.removeItem(at: iconsDir.appendingPathComponent(icon))
            let currentName = icon == "\(id).png" ? "icon.png" : icon
            try? fm.removeItem(at: appDataDir(for: id).appendingPathComponent(currentName))
        }
        try? fm.removeItem(at: appDataDir(for: id).appendingPathComponent("icon.png"))
        return true
    }

    func iconURL(for app: WebApp) -> URL? {
        guard let name = app.iconFile else { return nil }
        let current = appDataDir(for: app.id).appendingPathComponent(name == "\(app.id).png" ? "icon.png" : name)
        if fm.fileExists(atPath: current.path) { return current }
        // 兼容旧版 icons/<id>.png，首次读取时迁移到站点目录。
        let legacy = iconsDir.appendingPathComponent(name)
        guard fm.fileExists(atPath: legacy.path) else { return nil }
        do {
            try fm.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: legacy, to: current)
            return current
        } catch { return legacy }
    }

    // MARK: 收藏

    private var bookmarksFile: URL { rootDir.appendingPathComponent("bookmarks.json") }
    private var bookmarksBackupFile: URL { backupDir.appendingPathComponent("bookmarks-backup.json") }

    private func bookmarksFile(for id: String, backup: Bool) -> URL {
        let base = backup ? backupDir.appendingPathComponent("apps", isDirectory: true) : rootDir.appendingPathComponent("apps", isDirectory: true)
        return base.appendingPathComponent(safeStorageName(id), isDirectory: true).appendingPathComponent("bookmarks.json")
    }

    private func removeBookmarks(for id: String) throws {
        // 旧版合并文件可能尚未迁移，逐条清理而不影响其他站点。
        for file in [bookmarksFile, bookmarksBackupFile] where fm.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            var all = try JSONDecoder().decode([String: [Bookmark]].self, from: data)
            if all.removeValue(forKey: id) != nil {
                try JSONEncoder().encode(all).write(to: file, options: .atomic)
            }
        }
        for backup in [false, true] {
            let file = bookmarksFile(for: id, backup: backup)
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        }
    }

    private func readBookmarks(at file: URL) -> [Bookmark]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode([Bookmark].self, from: data)
    }

    func bookmarks(for id: String) -> [Bookmark] {
        let primary = bookmarksFile(for: id, backup: false)
        let backup = bookmarksFile(for: id, backup: true)
        if let items = readBookmarks(at: primary) { return items }
        if let items = readBookmarks(at: backup) {
            do {
                try fm.createDirectory(at: primary.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(items).write(to: primary, options: .atomic)
            } catch { StorageIssueReporter.report("Failed to restore bookmarks", error: error) }
            return items
        }
        // 避免新版文件损坏时恢复过期的旧收藏。
        guard !fm.fileExists(atPath: primary.path), !fm.fileExists(atPath: backup.path) else { return [] }
        for file in [bookmarksFile, bookmarksBackupFile] {
            guard let data = try? Data(contentsOf: file),
                  let all = try? JSONDecoder().decode([String: [Bookmark]].self, from: data) else { continue }
            guard let items = all[id] else { return [] }
            do { _ = try saveBookmarks(items, for: id) }
            catch { StorageIssueReporter.report("Failed to migrate bookmarks", error: error) }
            return items
        }
        return []
    }

    /// 返回备份是否写入成功；主文件写入失败时抛错。
    @discardableResult
    func saveBookmarks(_ bookmarks: [Bookmark], for id: String) throws -> Bool {
        let data = try JSONEncoder().encode(bookmarks)
        let primary = bookmarksFile(for: id, backup: false)
        try fm.createDirectory(at: primary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: primary, options: .atomic)
        let backup = bookmarksFile(for: id, backup: true)
        do {
            try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: backup, options: .atomic)
            return true
        } catch {
            StorageIssueReporter.report("Failed to back up bookmarks", error: error)
            return false
        }
    }

    // MARK: 会话

    func launcherWindowSize() -> NSSize? {
        guard let data = try? Data(contentsOf: launcherSessionFile),
              let saved = try? JSONDecoder().decode(SavedWindowSize.self, from: data) else { return nil }
        return saved.size
    }

    func saveLauncherWindowSize(_ size: NSSize) {
        do {
            let data = try JSONEncoder().encode(SavedWindowSize(size))
            try data.write(to: launcherSessionFile, options: .atomic)
        } catch { StorageIssueReporter.report("Failed to save launcher window size", error: error) }
    }

    func saveSiteWindowGeometry(size: NSSize, position: NSPoint?, for id: String) {
        var current = session(for: id) ?? TabSession(urls: [], activeIndex: 0)
        current.windowSize = SavedWindowSize(size)
        current.windowPosition = position.map(SavedWindowPosition.init)
        saveSession(current, for: id)
    }

    func clearSiteWindowPositions() {
        for app in apps {
            guard var current = session(for: app.id), current.windowPosition != nil else { continue }
            current.windowPosition = nil
            saveSession(current, for: app.id)
        }
    }

    private func sessionFile(for id: String, backup: Bool) -> URL {
        let base = backup ? backupDir.appendingPathComponent("apps", isDirectory: true) : rootDir.appendingPathComponent("apps", isDirectory: true)
        return base.appendingPathComponent(safeStorageName(id), isDirectory: true).appendingPathComponent("session.json")
    }

    private func readSession(at url: URL) -> TabSession? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TabSession.self, from: data)
    }

    func session(for id: String) -> TabSession? {
        let primary = sessionFile(for: id, backup: false)
        let backup = sessionFile(for: id, backup: true)
        if let session = readSession(at: primary) { return session }
        if let session = readSession(at: backup) {
            // 修复缺失或损坏的主文件，不改变备份。
            do {
                try fm.createDirectory(at: primary.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(session).write(to: primary, options: .atomic)
            } catch { StorageIssueReporter.report("Failed to restore session", error: error) }
            return session
        }
        // 有新版文件时不能回退到旧数据，以免恢复过期标签。
        guard !fm.fileExists(atPath: primary.path), !fm.fileExists(atPath: backup.path) else { return nil }
        for file in [sessionsFile, sessionsBackupFile] {
            guard let data = try? Data(contentsOf: file),
                  let all = try? JSONDecoder().decode([String: TabSession].self, from: data) else { continue }
            guard let session = all[id] else { return nil }
            saveSession(session, for: id)
            return session
        }
        return nil
    }

    func saveSession(_ session: TabSession, for id: String) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        for backup in [false, true] {
            let file = sessionFile(for: id, backup: backup)
            do {
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            } catch {
                StorageIssueReporter.report("Failed to save \(backup ? "backup" : "primary") session", error: error)
                if !backup { return }
            }
        }
    }

    // MARK: 工具

    func normalizedURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return s }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "https://" + s
        }
        return s
    }

    func host(of app: WebApp) -> String {
        URL(string: app.url)?.host ?? app.url
    }
}
