import Foundation
import Combine
import Network
import UIKit

/// Dev bus: outbound WebSocket (Network.framework, so App Transport Security does not apply) to a PC hub.
/// Config: Documents/devbus.json {"host","port","token"}. Commands map onto LiveContainer's URL scheme.
final class LCDevBus: NSObject {
    static let shared = LCDevBus()

    struct Config: Decodable { let host: String; let port: Int; let token: String }

    /// Set while a bus-initiated install is pending, so the replace prompt auto-picks "replace".
    private(set) var autoReplace = false

    private let queue = DispatchQueue(label: "devbus")
    private var conn: NWConnection?
    private var attempt = 0
    private var started = false
    private var pingTimer: Timer?
    private var appsSink: AnyCancellable?
    private var replaceReset: DispatchWorkItem?

    private var incoming: FileHandle?
    private var incomingURL: URL?
    private var incomingLeft = 0
    private var incomingId: Any = NSNull()
    private var incomingInstall = false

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
        if conn == nil || conn?.state != .ready { attempt = 0; connect() }
    }

    private func loadConfig() -> Config? {
        guard let data = try? Data(contentsOf: LCPath.docPath.appendingPathComponent("devbus.json")) else { return nil }
        return try? JSONDecoder().decode(Config.self, from: data)
    }

    private func connect() {
        conn?.cancel()
        conn = nil
        guard let cfg = loadConfig(), let url = URL(string: "ws://\(cfg.host):\(cfg.port)/ws?token=\(cfg.token)") else { return }
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 4 << 20
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let c = NWConnection(to: .url(url), using: params)
        conn = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c, c === self.conn else { return }
            switch state {
            case .ready:
                self.attempt = 0
                DispatchQueue.main.async {
                    self.send(["ev": "hello", "device": UIDevice.current.name, "scheme": LCUtils.appUrlScheme() ?? "", "apps": self.appList()])
                    self.schedulePing()
                }
                self.receive(c)
            case .failed, .cancelled:
                self.retry(c)
            default:
                break
            }
        }
        c.start(queue: queue)
    }

    private func retry(_ c: NWConnection) {
        guard c === conn else { return }
        conn = nil
        attempt += 1
        let delay = min(30.0, pow(2.0, Double(min(attempt, 5))))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    private func schedulePing() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            guard let c = self?.conn else { return }
            let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
            meta.setPongHandler(DispatchQueue.main) { _ in }
            c.send(content: nil, contentContext: NWConnection.ContentContext(identifier: "ping", metadata: [meta]), isComplete: true, completion: .idempotent)
        }
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, ctx, _, error in
            guard let self, c === self.conn else { return }
            if error != nil { c.cancel(); return }
            if let data, let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                DispatchQueue.main.async {
                    if meta.opcode == .binary && self.incoming == nil { self.log("binary \(data.count)b with no open put") }
                    switch meta.opcode {
                    case .text: self.handle(String(decoding: data, as: UTF8.self))
                    case .binary: self.chunk(data)
                    default: break
                    }
                }
            }
            self.receive(c)
        }
    }

    private func log(_ msg: String) { send(["ev": "log", "msg": msg]) }

    private func send(_ obj: [String: Any]) {
        guard let c = conn, c.state == .ready, let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        c.send(content: data, contentContext: NWConnection.ContentContext(identifier: "msg", metadata: [meta]), isComplete: true, completion: .idempotent)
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
        case "put":
            guard let name = d["name"] as? String, let size = d["size"] as? Int else { reply["ok"] = false; break }
            beginPut(id: reply["id"]!, name: name, size: size, install: d["install"] as? Bool ?? false)
            return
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

    private func beginPut(id: Any, name: String, size: Int, install: Bool) {
        let inbox = LCPath.docPath.appendingPathComponent("Drop")
        do { try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true) } catch { log("mkdir: \(error)") }
        log("put \(name) \(size)b -> \(inbox.path)")
        let url = inbox.appendingPathComponent((name as NSString).lastPathComponent)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        do { incoming = try FileHandle(forWritingTo: url) } catch { log("open: \(error)"); send(["id": id, "ok": false, "error": "open failed"]); return }
        incomingURL = url
        incomingLeft = size
        incomingId = id
        incomingInstall = install
        if size == 0 { finishPut() }
    }

    private func chunk(_ data: Data) {
        guard let h = incoming else { return }
        h.write(data)
        incomingLeft -= data.count
        if incomingLeft <= 0 { finishPut() }
    }

    private func finishPut() {
        try? incoming?.close()
        incoming = nil
        guard let url = incomingURL else { return }
        log("put done \(url.path) install=\(incomingInstall)")
        send(["id": incomingId, "ok": true, "path": url.path])
        if incomingInstall, let u = lcURL("install", ["url": url.absoluteString]) {
            armAutoReplace()
            route(u)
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
