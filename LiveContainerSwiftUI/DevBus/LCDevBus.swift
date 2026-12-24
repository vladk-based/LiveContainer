import Foundation
import Combine
import UIKit

/// Host-side (LC UI) part of devbus. The socket lives in LCDevBusAgent (LiveContainerShared), which runs in every
/// LC Dev process; this registers the ops only the LC UI can do and publishes the app list.
final class LCDevBus: NSObject {
    static let shared = LCDevBus()

    typealias Reply = @convention(block) (NSDictionary) -> Void
    typealias Handler = @convention(block) (NSDictionary, @escaping Reply) -> Void

    /// Set while a bus-initiated install is pending, so the replace prompt auto-picks "replace".
    private(set) var autoReplace = false

    private var started = false
    private var appsSink: AnyCancellable?
    private var replaceReset: DispatchWorkItem?

    func start() {
        guard !started else { return }
        started = true
        let handler: Handler = { [weak self] req, reply in
            guard let self else { return }
            reply(self.handle(req as? [String: Any] ?? [:]) as NSDictionary)
        }
        NotificationCenter.default.post(name: Notification.Name("LCDevBusRegister"), object: nil,
                                        userInfo: ["ops": ["apps", "install", "launch", "url", "window"], "handler": handler])
        refreshGuestIcons()  // the baseline to compare against
        emitApps()
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in self?.refreshGuestIcons() }
        appsSink = DataManager.shared.model.$apps
            .dropFirst()
            .debounce(for: .milliseconds(600), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.emitApps() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.installPending() }
    }

    private func emitApps() {
        writeShareCatalog()
        NotificationCenter.default.post(name: Notification.Name("LCDevBusEmit"), object: nil,
                                        userInfo: ["ev": "apps", "apps": appList()])
    }

    private var iconStamp: String?

    /// Guests may write their own icon (LC_GUEST_ICON_PATH); show a changed one in the list, dock and share menu.
    func refreshGuestIcons() {
        guard let dir = LCSharedUtils.appGroupPath()?.appendingPathComponent("LiveContainer/GuestIcons") else { return }
        let fm = FileManager.default
        let stamp = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted().map { name -> String in
            let date = (try? fm.attributesOfItem(atPath: dir.appendingPathComponent(name).path))?[.modificationDate] as? Date
            return "\(name):\(date?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: "|")
        let previous = iconStamp
        iconStamp = stamp
        guard previous != nil, previous != stamp else { return }
        let m = DataManager.shared.model
        (m.apps + m.hiddenApps).forEach { $0.objectWillChange.send() }
        if #available(iOS 16.0, *) {
            IconCacheManager.shared.clearCache()
            MultitaskDockManager.shared.iconRevision += 1
        }
        emitApps()
    }

    private func appList() -> [[String: String]] {
        let m = DataManager.shared.model
        return (m.apps + m.hiddenApps).map {
            ["name": $0.appInfo.displayName() ?? "", "bundle": $0.appInfo.bundleIdentifier() ?? "", "path": $0.appInfo.relativeBundlePath ?? ""]
        }
    }

    /// What the share extension offers. It cannot read LC Dev's private Documents (that needs a bookmark, which the
    /// two LiveContainer installs overwrite and clear for each other), so the list goes into the app group.
    private func writeShareCatalog() {
        guard let group = LCSharedUtils.appGroupPath() else { return }
        let m = DataManager.shared.model
        let fm = FileManager.default
        let dir = group.appendingPathComponent("LiveContainer/ShareCatalog", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var entries: [[String: Any]] = []
        for app in m.apps {
            let info = app.appInfo
            guard !info.isShared, let path = info.relativeBundlePath, let bundlePath = info.bundlePath() else { continue }
            let bundleURL = URL(fileURLWithPath: bundlePath)
            let plist = NSDictionary(contentsOf: bundleURL.appendingPathComponent("Info.plist"))
            let types = (plist?["CFBundleDocumentTypes"] as? [[String: Any]] ?? [])
                .flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
            let icon = dir.appendingPathComponent("\(path).png")
            for name in ["LCAppIconDark.png", "LCAppIconLight.png"] {
                let source = bundleURL.appendingPathComponent(name)
                guard fm.fileExists(atPath: source.path) else { continue }
                try? fm.removeItem(at: icon)
                try? fm.copyItem(at: source, to: icon)
            }
            if let custom = info.guestIconPath() {
                try? fm.removeItem(at: icon)
                try? fm.copyItem(atPath: custom, toPath: icon.path)
            }
            entries.append(["path": path, "name": info.displayName() ?? path, "bundle": info.bundleIdentifier() ?? "",
                            "locked": info.isLocked, "types": types,
                            "containers": info.containers.map { ["folderName": $0.folderName, "name": $0.name] }])
        }
        (entries as NSArray).write(to: dir.appendingPathComponent("apps.plist"), atomically: true)
    }

    // MARK: guest windows (multitask mode)

    @available(iOS 16.0, *)
    private func guestWindows() -> [DecoratedAppSceneViewController] {
        var found: [DecoratedAppSceneViewController] = []
        func walk(_ view: UIView) {
            if let vc = view._viewDelegate() as? DecoratedAppSceneViewController {
                found.append(vc)
                return
            }
            view.subviews.forEach(walk)
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            scene.windows.forEach(walk)
        }
        return found
    }

    private func window(_ d: [String: Any]) -> [String: Any] {
        guard #available(iOS 16.0, *) else { return ["ok": false, "error": "needs iOS 16"] }
        let all = guestWindows()
        func describe(_ vc: DecoratedAppSceneViewController) -> [String: Any] {
            let f = vc.view.frame
            return ["app": vc.appSceneVC.bundleId ?? "", "container": vc.appSceneVC.dataUUID ?? "",
                    "maximized": vc.isMaximized, "minimized": vc.view.isHidden,
                    "exitGesture": vc.exitGestureReady, "dockHidden": MultitaskDockManager.shared.overlayHidden,
                    "frame": [f.origin.x, f.origin.y, f.width, f.height]]
        }
        let action = d["action"] as? String ?? "list"
        if action == "list" { return ["ok": true, "windows": all.map(describe)] }
        guard ["fullscreen", "maximize", "restore", "minimize", "show", "close"].contains(action) else {
            return ["ok": false, "error": "action: list, fullscreen, maximize, restore, minimize, show or close"]
        }
        let want = d["app"] as? String
        let matches = all.filter { want == nil || $0.appSceneVC.bundleId == want }
        guard matches.count == 1, let vc = matches.first else {
            return ["ok": false, "error": "\(matches.count) windows match, need exactly one", "windows": all.map(describe)]
        }
        if action != "minimize", action != "close" {
            if vc.view.isHidden { vc.unminimizeWindowPiP() }
            vc.view.superview?.bringSubviewToFront(vc.view)
        }
        // a maximized window loses its title bar while the dock is collapsed: that is real full screen
        let dock = MultitaskDockManager.shared
        if ["fullscreen", "maximize", "restore"].contains(action), dock.isCollapsed != (action == "fullscreen") {
            dock.toggleDockCollapse()
        }
        switch action {
        case "fullscreen" where !vc.isMaximized, "maximize" where !vc.isMaximized, "restore" where vc.isMaximized:
            vc.perform(NSSelectorFromString("maximizeWindow"))   // LC's button: toggles
        case "minimize": vc.minimizeWindow()
        case "close": vc.perform(NSSelectorFromString("closeWindow"))
        default: break
        }
        return ["ok": true, "app": vc.appSceneVC.bundleId ?? "", "action": action]
    }

    /// Files a guest received with install=true while the LC UI was not running (see LCDevBusAgent finishPut).
    private func installPending() {
        let marker = LCPath.docPath.appendingPathComponent("Drop/.pending-install")
        guard let text = try? String(contentsOf: marker, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: marker)
        for line in text.split(separator: "\n") where FileManager.default.fileExists(atPath: String(line)) {
            if let u = lcURL("install", ["url": URL(fileURLWithPath: String(line)).absoluteString]) {
                armAutoReplace()
                route(u)
                break  // one install prompt at a time; the rest stay for the next start
            }
        }
    }

    private func route(_ url: URL) {
        if showsLauncher(url) { return }
        let m = DataManager.shared.model
        m.selectedTab = .apps
        DispatchQueue.main.async { m.deepLink = url }
    }

    private func lcURL(_ host: String, _ items: [String: String]) -> URL? {
        var c = URLComponents()
        c.scheme = LCUtils.appUrlScheme() ?? "lcdev"
        c.host = host
        c.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) }
        return c.url
    }

    private func handle(_ d: [String: Any]) -> [String: Any] {
        switch d["op"] as? String ?? "" {
        case "apps":
            return ["ok": true, "apps": appList()]
        case "install":
            let src: String
            if let p = d["path"] as? String { src = URL(fileURLWithPath: p).absoluteString }
            else if let u = d["url"] as? String { src = u }
            else { return ["ok": false, "error": "need url or path"] }
            guard let url = lcURL("install", ["url": src]) else { return ["ok": false, "error": "bad url"] }
            armAutoReplace()
            route(url)
            return ["ok": true]
        case "launch":
            guard let b = d["bundle"] as? String else { return ["ok": false, "error": "need bundle"] }
            var q = ["bundle-name": b]
            if let o = d["open"] as? String { q["open-url"] = Data(o.utf8).base64EncodedString() }
            if let c = d["container"] as? String { q["container-folder-name"] = c }
            guard let url = lcURL("livecontainer-launch", q) else { return ["ok": false, "error": "bad bundle"] }
            route(url)
            return ["ok": true, "multitask": UserDefaults.standard.bool(forKey: "LCLaunchInMultitaskMode")]
        case "window":
            return window(d)
        case "url":
            guard let u = d["url"] as? String, let url = URL(string: u) else { return ["ok": false, "error": "bad url"] }
            route(url)
            return ["ok": true]
        default:
            return ["ok": false, "error": "unknown op"]
        }
    }

    private func armAutoReplace() {
        autoReplace = true
        replaceReset?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.autoReplace = false }
        replaceReset = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 180, execute: w)
    }
}
