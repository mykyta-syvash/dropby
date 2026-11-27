import AppKit
import UniformTypeIdentifiers

/// Files that arrive as a promise rather than a file on disk: a screenshot from the floating
/// thumbnail that isn't saved yet, an attachment still inside Mail, a photo from Photos.
/// They're written to a private temporary folder, uploaded, then deleted.
enum Inbox {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("Dropby-Inbox", isDirectory: true)

    static func isFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    /// A fresh folder per drop, so two screenshots with the same name never collide.
    static func newFolder() -> URL {
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Deletes our own copies once they've been sent. Files from elsewhere are never touched.
    static func discard(_ urls: [URL]) {
        let base = root.standardizedFileURL.path
        for url in urls where url.standardizedFileURL.path.hasPrefix(base) {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    /// Copies a file handed over for the length of a callback, keeping a sensible name.
    static func keep(_ url: URL, named suggested: String?) -> URL? {
        let ext = url.pathExtension
        var name = suggested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty { name = url.deletingPathExtension().lastPathComponent }
        if !ext.isEmpty, !name.lowercased().hasSuffix("." + ext.lowercased()) { name += "." + ext }
        name = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let copy = newFolder().appendingPathComponent(name)
        do { try FileManager.default.copyItem(at: url, to: copy); return copy } catch { return nil }
    }

    // MARK: AppKit drags (the faces in the menu bar)

    /// Whether a drag carries files, on disk or promised, rather than text or a link.
    static func carriesFiles(_ pasteboard: NSPasteboard) -> Bool {
        guard let types = pasteboard.types else { return false }
        let promised = Set(NSFilePromiseReceiver.readableDraggedTypes)
        return types.contains(.fileURL) || types.contains { promised.contains($0.rawValue) }
    }

    static var draggedTypes: [NSPasteboard.PasteboardType] {
        [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    }

    /// Reads a drag right away, while it's still valid. Promises come first: some apps also put a
    /// placeholder URL on the pasteboard that isn't the file yet.
    @MainActor
    static func read(_ sender: NSDraggingInfo) -> (urls: [URL], promises: [NSFilePromiseReceiver]) {
        var urls: [URL] = []
        var promises: [NSFilePromiseReceiver] = []
        sender.enumerateDraggingItems(options: [], for: nil, classes: [NSFilePromiseReceiver.self, NSURL.self],
                                      searchOptions: [.urlReadingFileURLsOnly: true]) { item, _, _ in
            switch item.item {
            case let promise as NSFilePromiseReceiver: promises.append(promise)
            case let url as URL: urls.append(url)
            default: break
            }
        }
        return (urls, promises)
    }

    /// Asks the source app to write its promised files, and waits until it has.
    static func receive(_ promise: NSFilePromiseReceiver) async -> [URL] {
        let expected = max(1, promise.fileNames.count)
        let dir = newFolder()
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        let box = Collected()
        return await withCheckedContinuation { continuation in
            promise.receivePromisedFiles(atDestination: dir, options: [:], operationQueue: queue) { url, error in
                if let done = box.add(error == nil ? url : nil, expected: expected) { continuation.resume(returning: done) }
            }
        }
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        private var calls = 0
        /// Returns the files once every promised one has reported back.
        func add(_ url: URL?, expected: Int) -> [URL]? {
            lock.lock(); defer { lock.unlock() }
            calls += 1
            if let url { urls.append(url) }
            return calls == expected ? urls : nil
        }
    }
}

// MARK: SwiftUI drags (the glass area)

extension NSItemProvider {
    /// A file on disk if there is one, otherwise the promised file, written to the inbox.
    func droppedFile() async -> URL? {
        let url = hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ? await fileURL() : nil
        if let url, Inbox.isFile(url) { return url }
        let promised = registeredTypeIdentifiers.first { id in
            guard let type = UTType(id) else { return false }
            return type.conforms(to: .data) && !type.conforms(to: .url) && !type.conforms(to: .text)
        }
        guard let promised else { return url }   // a folder, say: the upload explains why it can't go
        let name = suggestedName
        return await withCheckedContinuation { continuation in
            _ = loadFileRepresentation(forTypeIdentifier: promised) { file, _ in
                // the file only exists until this returns, so keep a copy
                continuation.resume(returning: file.flatMap { Inbox.keep($0, named: name) })
            }
        }
    }
}
