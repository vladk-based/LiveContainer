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
                                        userInfo: ["ops": ["apps", "install", "launch", "url"], "handler": handler])
        emitApps()
        appsSink = DataManager.shared.model.$apps
            .dropFirst()
            .debounce(for: .milliseconds(600), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.emitApps() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.installPending() }
    }

    private func emitApps() {
        NotificationCenter.default.post(name: Notification.Name("LCDevBusEmit"), object: nil,
                                        userInfo: ["ev": "apps", "apps": appList()])
    }

    private func appList() -> [[String: String]] {
        let m = DataManager.shared.model
        return (m.apps + m.hiddenApps).map {
            ["name": $0.appInfo.displayName() ?? "", "bundle": $0.appInfo.bundleIdentifier() ?? "", "path": $0.appInfo.relativeBundlePath ?? ""]
        }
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
