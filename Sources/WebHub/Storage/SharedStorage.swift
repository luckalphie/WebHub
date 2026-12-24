import Foundation
import CryptoKit
import WebKit

// MARK: - 共享存储
//
// 默认站点共用一个 WKWebsiteDataStore；启用独立登录态时按 WebApp ID 使用持久化仓库。

enum SharedStorage {
    private static var appliedProxies: [UUID: NetworkProxyProfile] = [:]
    private static let pendingDeletionKey = "WebHub.pendingWebsiteStoreDeletions"

    static func applyProxy(_ profile: NetworkProxyProfile?, to store: WKWebsiteDataStore) {
        guard let id = store.identifier else { return }
        if let profile {
            if appliedProxies[id] == profile && !store.proxyConfigurations.isEmpty { return }
            store.proxyConfigurations = [profile.configuration]
            appliedProxies[id] = profile
        } else {
            if !store.proxyConfigurations.isEmpty { store.proxyConfigurations = [] }
            appliedProxies.removeValue(forKey: id)
        }
    }

    private static let identifierFile: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WebHub", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("store-id.txt")
    }()

    private static var identifierBackupFile: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WebKit/cn.webhub.launcher/store-id.txt")
    }

    private static func persistIdentifier(_ id: UUID) {
        for file in [identifierFile, identifierBackupFile] {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try id.uuidString.write(to: file, atomically: true, encoding: .utf8)
            } catch { NSLog("WebHub: Failed to persist store identifier: %@", error.localizedDescription) }
        }
    }

    /// 固定不变的存储标识，保证每次启动都落到同一个数据目录
    static let identifier: UUID = loadOrCreateIdentifier()

    private static func loadOrCreateIdentifier() -> UUID {
        if let text = try? String(contentsOf: identifierFile, encoding: .utf8),
           let uuid = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            persistIdentifier(uuid)
            return uuid
        }
        if let text = try? String(contentsOf: identifierBackupFile, encoding: .utf8),
           let uuid = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            persistIdentifier(uuid)
            return uuid
        }
        if let recovered = recoverSharedIdentifier() {
            persistIdentifier(recovered)
            return recovered
        }
        let uuid = UUID()
        persistIdentifier(uuid)
        return uuid
    }

    /// 仅在排除独立站点仓库后只剩唯一候选时恢复，避免误用其他 profile。
    private static func recoverSharedIdentifier() -> UUID? {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WebKit/cn.webhub.launcher/WebsiteDataStore", isDirectory: true)
        guard let directories = try? FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: nil
        ) else { return nil }
        let appSupport = identifierFile.deletingLastPathComponent()
        let apps = [appSupport.appendingPathComponent("apps.json"),
                    identifierBackupFile.deletingLastPathComponent().appendingPathComponent("apps-backup.json")]
            .lazy.compactMap { url -> [WebApp]? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode([WebApp].self, from: data)
            }.first
        let isolatedIDs = Set((apps ?? []).filter(\.usesIsolatedLogin).compactMap {
            websiteStoreIdentifier(for: $0.id)
        })
        let candidates = directories.compactMap { UUID(uuidString: $0.lastPathComponent) }
        return recoveredSharedIdentifier(from: candidates, excluding: isolatedIDs)
    }

    static func recoveredSharedIdentifier(from candidates: [UUID], excluding isolatedIDs: Set<UUID>) -> UUID? {
        let shared = Set(candidates).subtracting(isolatedIDs)
        return shared.count == 1 ? shared.first : nil
    }

    /// 预热：确保 store-id 文件存在（供启动器显示/调试用）
    static func warmUp() {
        _ = identifier
        for value in UserDefaults.standard.stringArray(forKey: pendingDeletionKey) ?? [] {
            if let id = UUID(uuidString: value) { removePersistentStore(id, attemptsRemaining: 3) }
        }
    }

    /// 根据站点配置获取共享或独立的持久化数据仓库。
    static func dataStore(for app: WebApp) -> WKWebsiteDataStore {
        guard app.usesIsolatedLogin else { return sharedDataStore() }
        if #available(macOS 14.0, *) {
            guard let storeID = websiteStoreIdentifier(for: app.id) else { return sharedDataStore() }
            return WKWebsiteDataStore(forIdentifier: storeID)
        }
        return sharedDataStore()
    }

    /// UUID 站点直接复用 ID；其他导入 ID 用稳定哈希生成 UUID，避免每次访问换仓库。
    static func websiteStoreIdentifier(for appID: String) -> UUID? {
        guard !appID.isEmpty else { return nil }
        if let id = UUID(uuidString: appID) { return id }
        var bytes = Array(SHA256.hash(data: Data(appID.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// 独立仓库整体清理，共享仓库只清理站点对应的记录。
    static func clear(for app: WebApp, completion: (() -> Void)? = nil) {
        let store = dataStore(for: app)
        if app.usesIsolatedLogin {
            clear(store: store, completion: completion)
            return
        }
        guard let host = URL(string: app.url)?.host?.lowercased(), !host.isEmpty else {
            completion?()
            return
        }
        clearSiteData(for: host, in: store, completion: completion)
    }

    static func clearSiteData(for host: String, in store: WKWebsiteDataStore, completion: (() -> Void)? = nil) {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let root = CredentialStore.registrableDomain(host)
        store.fetchDataRecords(ofTypes: types) { records in
            let matches = records.filter { record in
                let domain = record.displayName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return !domain.isEmpty && (
                    domain == host
                    || domain == root
                    || domain.hasSuffix("." + root)
                )
            }
            store.removeData(ofTypes: types, for: matches) {
                DispatchQueue.main.async { completion?() }
            }
        }
    }

    /// 清除共享登录态。
    static func clearAll(completion: (() -> Void)? = nil) {
        clear(store: sharedDataStore(), completion: completion)
    }

    /// 删除独立 WebApp 的网站数据仓库及其磁盘目录。
    static func deletePersistentStore(for app: WebApp) {
        guard app.usesIsolatedLogin, let storeID = websiteStoreIdentifier(for: app.id) else { return }
        var pending = Set(UserDefaults.standard.stringArray(forKey: pendingDeletionKey) ?? [])
        pending.insert(storeID.uuidString)
        UserDefaults.standard.set(Array(pending), forKey: pendingDeletionKey)
        removePersistentStore(storeID, attemptsRemaining: 3)
    }

    private static func removePersistentStore(_ id: UUID, attemptsRemaining: Int) {
        DispatchQueue.main.async {
            guard !AppStore.shared.apps.contains(where: { websiteStoreIdentifier(for: $0.id) == id }) else { return }
            WKWebsiteDataStore.remove(forIdentifier: id) { error in
                DispatchQueue.main.async {
                    if let error {
                        NSLog("WebHub: Failed to remove website data store: %@", error.localizedDescription)
                        if attemptsRemaining > 1 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                removePersistentStore(id, attemptsRemaining: attemptsRemaining - 1)
                            }
                        }
                        return
                    }
                    var pending = Set(UserDefaults.standard.stringArray(forKey: pendingDeletionKey) ?? [])
                    pending.remove(id.uuidString)
                    UserDefaults.standard.set(Array(pending), forKey: pendingDeletionKey)
                }
            }
        }
    }

    private static func sharedDataStore() -> WKWebsiteDataStore {
        if #available(macOS 14.0, *) {
            return WKWebsiteDataStore(forIdentifier: identifier)
        }
        return .default()
    }

    private static func clear(store: WKWebsiteDataStore, completion: (() -> Void)?) {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        if #available(macOS 14.0, *) {
            Task {
                await store.removeData(ofTypes: types, modifiedSince: .distantPast)
                await MainActor.run { completion?() }
            }
        } else {
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {
                DispatchQueue.main.async { completion?() }
            }
        }
    }
}

// MARK: - 自动填充注入脚本

enum AutofillScript {

    /// 在页面加载时注入：检测登录表单，向原生查询凭据，然后自动填充
    static func make(host: String) -> WKUserScript {
        let js = """
        (function () {
          if (window.__webhubAutofillInstalled) return;
          window.__webhubAutofillInstalled = true;

          const HOST = \(jsLiteral(host));
          let asked = false;
          const capturedPasswords = new WeakMap();

          function rememberPassword(field, value) {
            if (!(field instanceof HTMLInputElement) || field.type.toLowerCase() !== 'password') return;
            if (value) capturedPasswords.set(field, value);
            else capturedPasswords.delete(field);
          }

          // 只记录用户输入或粘贴；网页脚本提交前改写密码框时保留原始值。
          document.addEventListener('beforeinput', function (event) {
            const field = event.target;
            if (event.isTrusted) rememberPassword(field, field && field.value);
          }, true);
          document.addEventListener('input', function (event) {
            const field = event.target;
            if (event.isTrusted) rememberPassword(field, field && field.value);
          }, true);
          document.addEventListener('change', function (event) {
            const field = event.target;
            if (event.isTrusted) rememberPassword(field, field && field.value);
          }, true);

          function visible(el) {
            if (!el) return false;
            const r = el.getBoundingClientRect();
            if (r.width < 8 || r.height < 8) return false;
            const st = getComputedStyle(el);
            if (st.visibility === 'hidden' || st.display === 'none' || st.opacity === '0') return false;
            return true;
          }

          function scoreInput(el) {
            let s = 0;
            const t = (el.type || '').toLowerCase();
            const ac = (el.getAttribute('autocomplete') || '').toLowerCase();
            const name = ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.placeholder || '')).toLowerCase();
            if (t === 'password') s += 100;
            if (ac.indexOf('username') >= 0) s += 60;
            if (ac.indexOf('password') >= 0) s += 60;
            if (/user|account|login|email|phone|mobile|name/.test(name)) s += 30;
            if (t === 'email' || t === 'tel') s += 40;
            if (t === 'search' || t === 'hidden' || t === 'checkbox' || t === 'radio') s -= 80;
            return s;
          }

          function findFields() {
            const all = Array.from(document.querySelectorAll('input'))
              .filter(el => visible(el) && !el.disabled && !el.readOnly);
            const pwd = all.filter(el => (el.type || '').toLowerCase() === 'password')
                           .sort((a, b) => scoreInput(b) - scoreInput(a))[0] || null;
            if (!pwd) return null;
            // 密码框之前最近的文本框 = 用户名
            let user = null;
            const idx = all.indexOf(pwd);
            for (let i = idx - 1; i >= 0; i--) {
              const el = all[i];
              const t = (el.type || '').toLowerCase();
              if (t === 'password') continue;
              if (t === 'text' || t === 'email' || t === 'tel' || t === '') {
                user = el; break;
              }
            }
            if (!user) {
              user = all.filter(el => scoreInput(el) > 0 && el !== pwd)[0] || null;
            }
            return { user, pwd };
          }

          function setValue(el, value) {
            if (!el || value == null) return;
            el.focus();
            const proto = el instanceof HTMLTextAreaElement
              ? HTMLTextAreaElement.prototype
              : HTMLInputElement.prototype;
            const setter = Object.getOwnPropertyDescriptor(proto, 'value').set;
            setter.call(el, value);
            rememberPassword(el, value);
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            el.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true }));
            el.dispatchEvent(new KeyboardEvent('keyup', { bubbles: true }));
            // React/Vue 受控组件补充触发
            el.dispatchEvent(new Event('blur', { bubbles: false }));
          }

          function tryFill() {
            const fields = findFields();
            if (!fields) return false;

            // 已经在页面里登录成功（没有密码框）就不打扰
            if (!asked) {
              asked = true;
              try {
                window.webkit.messageHandlers.autofill.postMessage({
                  type: 'requestCredential',
                  host: location.hostname
                });
              } catch (e) {}
            }
            return true;
          }

          // 供原生回调
          window.__webhubFill = function (username, password) {
            const fields = findFields();
            if (!fields) return false;
            if (username) setValue(fields.user, username);
            if (password) setValue(fields.pwd, password);
            return true;
          };

          window.__webhubCaptureCredential = function () {
            const fields = findFields();
            if (!fields || !fields.pwd) return null;
            const u = fields.user ? fields.user.value : '';
            const p = capturedPasswords.has(fields.pwd)
              ? capturedPasswords.get(fields.pwd) : fields.pwd.value;
            if (!u || !p) return null;
            return { username: u, password: p, host: location.hostname };
          };

          // 页面变化/异步渲染时重试
          let tries = 0;
          const timer = setInterval(() => {
            if (tryFill() || ++tries > 20) clearInterval(timer);
          }, 500);

          document.addEventListener('DOMContentLoaded', tryFill);
          window.addEventListener('load', () => setTimeout(tryFill, 300));

          function requestPasswordSave(credential) {
            try {
              window.webkit.messageHandlers.autofill.postMessage({
                type: 'saveCredential', ...credential
              });
            } catch (err) {}
          }

          let clickSaveTimer;
          document.addEventListener('submit', function () {
            const credential = window.__webhubCaptureCredential();
            if (!credential) return;
            clearTimeout(clickSaveTimer);
            requestPasswordSave(credential);
          }, true);

          // 点击后先让表单触发 submit，只有未触发时才使用点击兜底。
          document.addEventListener('click', function (e) {
            const btn = e.target.closest && e.target.closest('button, [type=submit], .login-btn, .submit');
            if (!btn) return;
            const credential = window.__webhubCaptureCredential();
            if (!credential) return;
            clearTimeout(clickSaveTimer);
            clickSaveTimer = setTimeout(() => requestPasswordSave(credential), 0);
          }, true);
        })();
        """
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .world(name: "WebHub Autofill"))
    }

    static func jsLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              let json = String(data: data, encoding: .utf8) else { return "\"\"" }
        var inner = json
        if inner.hasPrefix("[") { inner.removeFirst() }
        if inner.hasSuffix("]") { inner.removeLast() }
        return inner
    }
}
