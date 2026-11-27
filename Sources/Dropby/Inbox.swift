import AppKit
import UniformTypeIdentifiers

/// Files that arrive as a promise rather than a file on disk: a screenshot from the floating
/// thumbnail that isn't saved yet, an attachment still inside Mail, a photo from Photos.
/// They're written to a private temporary folder and deleted once sent. Ours is the only copy,
/// so when one can't be sent it goes to Downloads instead.
enum Inbox {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("Dropby-Inbox", isDirectory: true)

    /// Leftovers from an earlier run (one that quit mid-send, say) go at launch.
    static func reset() {
        try? FileManager.default.removeItem(at: root)
    }

    static func isFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    /// A fresh folder, so two files with the same name never collide.
    static func newFolder() -> URL {
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Whether a file is one of our copies. Symlinks are resolved on both sides: the temporary
    /// folder is reachable as /var/folders and as /private/var/folders.
    static func owns(_ url: URL) -> Bool {
        let base = root.resolvingSymlinksInPath().path + "/"
        return url.deletingLastPathComponent().resolvingSymlinksInPath().path.hasPrefix(base)
    }

    /// Deletes our own copies, folder and all. Files from elsewhere are never touched.
    static func discard(_ urls: [URL]) {
        for url in urls where owns(url) {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    /// Moves our copies to Downloads when they couldn't be sent. Files from elsewhere stay where
    /// they are. True only when every copy got there; one that didn't stays in the inbox.
    static func rescue(_ urls: [URL]) -> Bool {
        let ours = urls.filter(owns)
        guard !ours.isEmpty,
              let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return false }
        var all = true
        for url in ours {
            do {
                try FileManager.default.moveItem(at: url, to: unique(downloads.appendingPathComponent(url.lastPathComponent)))
            } catch {
                all = false
            }
        }
        if all { discard(ours) }
        return all
    }

    /// "Name.png", or "Name 2.png" when that's taken, the way Finder does it.
    private static func unique(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var n = 2
        while true {
            let candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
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

    /// Asks the source apps to write a drop's promised files, and waits until they have. All of a
    /// drag's receivers share one folder, as AppKit asks. File names aren't known until the files
    /// are written, so the count comes from their types, one per file. After 30 s whatever has
    /// arrived is what gets sent, so a source that never delivers can't hang the drop.
    @MainActor
    static func receive(_ promises: [NSFilePromiseReceiver]) async -> [URL] {
        guard !promises.isEmpty else { return [] }
        let dir = newFolder()
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        let expected = promises.reduce(0) { $0 + max(1, $1.fileTypes.count) }
        return await withCheckedContinuation { continuation in
            let box = Collected(expected: expected, continuation)
            for promise in promises {
                promise.receivePromisedFiles(atDestination: dir, options: [:], operationQueue: queue) { url, error in
                    box.add(error == nil ? url : nil)
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(30))
                box.finish()
            }
        }
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        private var remaining: Int
        private var continuation: CheckedContinuation<[URL], Never>?

        init(expected: Int, _ continuation: CheckedContinuation<[URL], Never>) {
            remaining = expected
            self.continuation = continuation
        }

        /// One promised file reported back, written or not.
        func add(_ url: URL?) {
            lock.lock()
            if let url { urls.append(url) }
            remaining -= 1
            let done = remaining <= 0 ? take() : nil
            lock.unlock()
            done?()
        }

        /// Time's up: go with what's there.
        func finish() {
            lock.lock()
            let done = take()
            lock.unlock()
            done?()
        }

        /// Hands the files over exactly once.
        private func take() -> (() -> Void)? {
            guard let continuation else { return nil }
            self.continuation = nil
            let urls = self.urls
            return { continuation.resume(returning: urls) }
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
