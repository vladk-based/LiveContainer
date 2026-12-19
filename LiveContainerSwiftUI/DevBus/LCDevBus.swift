import Foundation
import Combine
import UIKit

/// Dev bus: outbound WebSocket to a PC hub. Commands map onto LiveContainer's own URL scheme.
/// Config is read from Documents/devbus.json {"host","port","token"}.
final class LCDevBus: NSObject {
    static let shared = LCDevBus()

    struct Config: Decodable { let host: String; let port: Int; let token: String }

    /// Set while a bus-initiated install is pending, so the replace prompt auto-picks "replace".
    private(set) var autoReplace = false

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var config: Config?
    private var attempt = 0
    private var started = false
    private var pingTimer: Timer?
    private var appsSink: AnyCancellable?
    private var replaceReset: DispatchWorkItem?

    func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(self, selector: #selector(wake), name: UIApplication.didBecomeActiveNotification, object: nil)
        appsSink = DataManager.shared.model.$apps
            .dropFirst()
            .debounce(for: .milliseconds(600), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.send(["ev": "apps", "apps": self?.appList() ?? []]) }
        connect()
    }

    @objc private func wake() {
        if task == nil || task?.state != .running { attempt = 0; connect() }
    }

    private func loadConfig() -> Config? {
        let url = LCPath.docPath.appendingPathComponent("devbus.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Config.self, from: data)
    }

    private func connect() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        guard let cfg = loadConfig() else { return }
        config = cfg
        guard let url = URL(string: "ws://\(cfg.host):\(cfg.port)/ws?token=\(cfg.token)") else { return }
        let s = URLSession(configuration: .ephemeral)
        session = s
        let t = s.webSocketTask(with: url)
        task = t
        t.resume()
        send(["ev": "hello", "device": UIDevice.current.name, "scheme": LCUtils.appUrlScheme() ?? "", "apps": appList()])
        listen(t)
        schedulePing()
    }

    private func listen(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, t === self.task else { return }
            switch result {
            case .failure:
                self.retry()
            case .success(let msg):
                if case .string(let text) = msg { DispatchQueue.main.async { self.handle(text) } }
                self.attempt = 0
                self.listen(t)
            }
        }
    }

    private func retry() {
        task = nil
        attempt += 1
        let delay = min(30.0, pow(2.0, Double(min(attempt, 5))))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    private func schedulePing() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.task?.sendPing { err in if err != nil { self?.retry() } }
        }
    }

    private func send(_ obj: [String: Any]) {
        guard let t = task, let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        t.send(.string(text)) { _ in }
    }

    private func appList() -> [[String: String]] {
        let m = DataManager.shared.model
        return (m.apps + m.hiddenApps).map {
            ["name": $0.appInfo.displayName() ?? "", "bundle": $0.appInfo.bundleIdentifier() ?? "", "path": $0.appInfo.relativeBundlePath ?? ""]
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

    private func handle(_ text: String) {
        guard let d = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let op = d["op"] as? String else { return }
        var reply: [String: Any] = ["id": d["id"] ?? NSNull(), "ok": true]
        switch op {
        case "ping":
            reply["pong"] = true
        case "apps":
            reply["apps"] = appList()
        case "install":
            guard let u = d["url"] as? String, let url = lcURL("install", ["url": u]) else { reply["ok"] = false; break }
            armAutoReplace()
            route(url)
        case "launch":
            guard let b = d["bundle"] as? String else { reply["ok"] = false; break }
            var q = ["bundle-name": b]
            if let o = d["open"] as? String { q["open-url"] = Data(o.utf8).base64EncodedString() }
            if let url = lcURL("livecontainer-launch", q) { route(url) }
        case "url":
            guard let u = d["url"] as? String, let url = URL(string: u) else { reply["ok"] = false; break }
            route(url)
        default:
            reply["ok"] = false
            reply["error"] = "unknown op"
        }
        send(reply)
    }

    private func armAutoReplace() {
        autoReplace = true
        replaceReset?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.autoReplace = false }
        replaceReset = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 180, execute: w)
    }
}
