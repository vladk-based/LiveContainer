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
        // Several documents go into one batch folder; the guest gets the URL of the first and finds the rest next to it.
        if LCDevShare.isDev, let first = try await LCDevShare.copyDocuments(providers) {
            return .file(first)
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
        // LC Dev: plain text (a selection, a note) reaches the guest as a .txt file.
        if LCDevShare.isDev {
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier)
                if let text = (item as? String) ?? (item as? Data).flatMap({ String(data: $0, encoding: .utf8) }), !text.isEmpty {
                    return .file(try LCDevShare.write(text))
                }
            }
            if let text = items.compactMap({ $0.attributedContentText?.string }).first(where: { !$0.isEmpty }) {
                return .file(try LCDevShare.write(text))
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

    /// The type to ask a provider for when it holds a document. Text only counts when it is a file (it has a name or a
    /// file URL): a text selection is handled as text.
    static func documentType(of provider: NSItemProvider) -> String? {
        let isFile = provider.suggestedName != nil || provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        return provider.registeredTypeIdentifiers.first {
            guard let type = UTType($0) else { return false }
            return type.conforms(to: .data) && !type.conforms(to: .url) && (isFile || !type.conforms(to: .text))
        }
    }

    /// A new, empty folder for one share: `ShareInbox/batch-<id>/`. Older shares are removed; ones a guest may still be
    /// reading are not.
    private static func newBatch() throws -> URL {
        guard let group = LCSharedUtils.appGroupPath() else { throw ShareExtensionError("No app group.") }
        let fm = FileManager.default
        let inbox = group.appendingPathComponent("LiveContainer/ShareInbox", isDirectory: true)
        for old in (try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let date = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date.timeIntervalSinceNow < -600 { try? fm.removeItem(at: old) }
        }
        let batch = inbox.appendingPathComponent("batch-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: batch, withIntermediateDirectories: true)
        return batch
    }

    static func write(_ text: String) throws -> URL {
        let target = try newBatch().appendingPathComponent("Shared text.txt")
        try Data(text.utf8).write(to: target)
        return target
    }

    /// Copies every shared document and returns the first one, or nil when nothing shared is a document.
    static func copyDocuments(_ providers: [NSItemProvider]) async throws -> URL? {
        let documents = providers.compactMap { p in documentType(of: p).map { (p, $0) } }
        guard !documents.isEmpty else { return nil }
        let batch = try newBatch()
        var first: URL?
        var failure: Error?
        for (provider, type) in documents {
            do {
                let copy = try await copy(provider, type: type, into: batch)
                if first == nil { first = copy }
            } catch {
                failure = error
            }
        }
        // Never pass on part of a selection as if it were all of it.
        if let failure { throw failure }
        return first
    }

    /// The document's name. Without a suggested one, iOS would call every copy "JPEG image": the name is then in the file URL.
    private static func name(of provider: NSItemProvider) async -> String? {
        if let name = provider.suggestedName { return name }
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
              let item = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) else { return nil }
        let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
        return url?.lastPathComponent
    }

    private static func copy(_ provider: NSItemProvider, type: String, into folder: URL) async throws -> URL {
        let suggested = await name(of: provider)
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    guard let url else { throw error ?? ShareExtensionError("The app shared no file.") }
                    let fm = FileManager.default
                    var name = suggested.map { ($0 as NSString).lastPathComponent } ?? url.lastPathComponent
                    if (name as NSString).pathExtension.isEmpty { name += "." + url.pathExtension }
                    var target = folder.appendingPathComponent(name)
                    var n = 2
                    while fm.fileExists(atPath: target.path) {      // two photos can carry the same name
                        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                        target = folder.appendingPathComponent("\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
                        n += 1
                    }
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
