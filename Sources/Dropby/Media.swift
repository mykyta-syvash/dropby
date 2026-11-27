import AppKit
import SwiftUI

/// Slack avatars, cached on disk so the menu bar has faces the moment Dropby starts.
@MainActor
final class MediaCache: ObservableObject {
    static let shared = MediaCache()

    @Published private(set) var images: [URL: NSImage] = [:]
    private var inflight: Set<URL> = []
    private let folder: URL
    /// Bumped by clear(), so a load that finishes after sign out doesn't bring an old face back.
    private var generation = 0

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        folder = caches.appendingPathComponent("dev.dropby.Dropby/avatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Avatars are public images; no cookies, and only the files we write ourselves on disk.
    private static let session = URLSession(configuration: .ephemeral)

    /// Sign out wipes the faces too.
    func clear() {
        generation += 1
        images = [:]
        inflight = []
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func image(_ url: URL?) -> NSImage? {
        guard let url else { return nil }
        return images[url]
    }

    func load(_ url: URL?) async {
        guard let url, images[url] == nil, !inflight.contains(url), url.scheme == "https" else { return }
        let generation = self.generation
        inflight.insert(url)
        defer { if generation == self.generation { inflight.remove(url) } }

        let file = folder.appendingPathComponent(Self.key(url))
        if let data = try? Data(contentsOf: file), let image = NSImage(data: data) {
            images[url] = image
            return
        }
        guard let data = try? await Self.session.data(from: url).0, let image = NSImage(data: data),
              generation == self.generation else { return }
        try? data.write(to: file)
        images[url] = image
    }

    private static func key(_ url: URL) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}

/// A Slack face: the real profile photo in Slack's rounded square.
struct Avatar: View {
    let url: URL?
    let name: String
    var size: CGFloat

    @ObservedObject private var cache = MediaCache.shared

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.avatarRadius(size), style: .continuous)
        ZStack {
            if let image = cache.image(url) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                shape.fill(Theme.card)
                Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(Theme.ink2)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .task(id: url) { await cache.load(url) }
        .accessibilityHidden(true)
    }
}
