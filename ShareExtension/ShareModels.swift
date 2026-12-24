import Combine
import Foundation
import UniformTypeIdentifiers

final class SharePayload: ObservableObject {
    enum Kind {
        case loading
        case url(URL)
        case file(URL)
        case empty
        case failed(String)
    }

    @Published var kind: Kind = .loading

    var sharedURL: URL? {
        if case .url(let url) = kind {
            return url
        }
        return nil
    }
    
    static func load(from context: NSExtensionContext?) async throws -> SharePayload.Kind {
        guard let items = context?.inputItems as? [NSExtensionItem] else {
            return .empty
        }

        let providers = items.flatMap { $0.attachments ?? [] }
        // LC Dev: take a copy of a shared document. Works for apps that hand over data instead of a file URL, and the
        // guest can read it from the app group without a security-scoped bookmark.
        if LCDevShare.isDev, let provider = providers.first(where: { LCDevShare.documentType(of: $0) != nil }),
           let type = LCDevShare.documentType(of: provider) {
            return .file(try await LCDevShare.copy(provider, type: type))
        }
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
                if let url = item as? URL {
                    return url.isFileURL ? .file(url) : .url(url)
                }
                if let data = item as? Data, let string = String(data: data, encoding: .utf8), let url = URL(string: string) {
                    return url.isFileURL ? .file(url) : .url(url)
                }
                if let string = item as? String, let url = URL(string: string) {
                    return url.isFileURL ? .file(url) : .url(url)
                }
            }
        }
        return .empty
    }
}

struct ShareContainer: Identifiable, Hashable {
    let id: String
    let folderName: String
    let name: String
    let isShared: Bool
}

struct ShareApp: Identifiable, Hashable {
    let id: String
    let relativeBundlePath: String
    let displayName: String
    let bundleIdentifier: String
    let isShared: Bool
    let isHidden: Bool
    let isLocked: Bool
    let isJITNeeded: Bool
    let containers: [ShareContainer]
    let iconURL: URL?
    let lastLaunched: Date?
    let installationDate: Date?
    let isBuiltInSideStore: Bool
    var documentTypes: [String] = []

    var primaryContainer: ShareContainer? {
        containers.first
    }
}

/// LC Dev's own share path (see LCDevBus.writeShareCatalog).
enum LCDevShare {
    static let isDev = Bundle.main.bundleIdentifier?.contains("livecontainerdev") ?? false
    static let scheme = isDev ? "lcdev" : "livecontainer"

    static func documentType(of provider: NSItemProvider) -> String? {
        provider.registeredTypeIdentifiers.first {
            guard let type = UTType($0) else { return false }
            return type.conforms(to: .data) && !type.conforms(to: .url) && !type.conforms(to: .text)
        }
    }

    static func copy(_ provider: NSItemProvider, type: String) async throws -> URL {
        guard let group = LCSharedUtils.appGroupPath() else { throw ShareExtensionError("No app group.") }
        let inbox = group.appendingPathComponent("LiveContainer/ShareInbox", isDirectory: true)
        let suggested = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    guard let url else { throw error ?? ShareExtensionError("The app shared no file.") }
                    let fm = FileManager.default
                    try? fm.removeItem(at: inbox)       // only the last shared file is kept
                    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
                    var name = suggested.map { ($0 as NSString).lastPathComponent } ?? url.lastPathComponent
                    if (name as NSString).pathExtension.isEmpty { name += "." + url.pathExtension }
                    let target = inbox.appendingPathComponent(name)
                    try fm.copyItem(at: url, to: target)
                    continuation.resume(returning: target)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func apps(root: URL) -> [ShareApp] {
        let dir = root.appendingPathComponent("ShareCatalog", isDirectory: true)
        let entries = NSArray(contentsOf: dir.appendingPathComponent("apps.plist")) as? [[String: Any]] ?? []
        return entries.compactMap { entry in
            guard let path = entry["path"] as? String else { return nil }
            let containers = (entry["containers"] as? [[String: String]] ?? []).compactMap { c -> ShareContainer? in
                guard let folder = c["folderName"] else { return nil }
                return ShareContainer(id: "private|\(folder)", folderName: folder, name: c["name"] ?? folder, isShared: false)
            }
            guard !containers.isEmpty else { return nil }
            let icon = dir.appendingPathComponent("\(path).png")
            return ShareApp(id: "private|\(path)", relativeBundlePath: path, displayName: entry["name"] as? String ?? path,
                            bundleIdentifier: entry["bundle"] as? String ?? "", isShared: false, isHidden: false,
                            isLocked: entry["locked"] as? Bool ?? false, isJITNeeded: false, containers: containers,
                            iconURL: FileManager.default.fileExists(atPath: icon.path) ? icon : nil,
                            lastLaunched: nil, installationDate: nil, isBuiltInSideStore: false,
                            documentTypes: entry["types"] as? [String] ?? [])
        }
    }
}

struct ShareLaunchItem: Identifiable, Hashable {
    let app: ShareApp
    let container: ShareContainer

    var id: String {
        "\(app.id)|\(container.id)"
    }
}

struct ShareExtensionError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}
