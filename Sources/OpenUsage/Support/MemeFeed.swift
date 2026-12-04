import AppKit
import ImageIO

/// Random post-ironic hood memes for the wasted-money card, pulled live from Reddit through meme-api.com
/// (Reddit's own JSON refuses unauthenticated clients). NSFW and spoiler posts are skipped. The list is
/// refreshed at most hourly; images are cached in memory. Offline, the card falls back to its bundled GIFs.
enum MemeFeed {
    /// Opt-in (off by default): these subreddits post edgy humour, slurs included.
    static let enabledKey = "memes.liveFeed"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static let subreddits = ["okbuddyretard", "HoodIronyy"]
    nonisolated(unsafe) private static var urls: [URL] = []
    nonisolated(unsafe) private static var fetchedAt = Date.distantPast
    nonisolated(unsafe) private static var images: [URL: Data] = [:]
    nonisolated(unsafe) private static var lastShown: URL?
    private static let lock = NSLock()

    /// A random meme image (raw bytes: PNG, JPEG or GIF), or nil when nothing could be fetched.
    static func random(seed: Int) async -> Data? {
        guard isEnabled else { return nil }
        await refreshIfStale()
        let list = lock.withLock { urls }
        guard !list.isEmpty else { return nil }
        var url = list[abs(seed) % list.count]
        // Never the same meme twice in a row.
        if list.count > 1, url == lock.withLock({ lastShown }) { url = list[(abs(seed) + 1) % list.count] }
        lock.withLock { lastShown = url }
        if let hit = lock.withLock({ images[url] }) { return hit }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, CGImageSourceCreateWithData(data as CFData, nil) != nil else { return nil }
        lock.withLock { images[url] = data }
        return data
    }

    private static func refreshIfStale() async {
        guard lock.withLock({ urls.isEmpty || Date().timeIntervalSince(fetchedAt) > 3600 }) else { return }
        var found: [URL] = []
        for sub in subreddits {
            guard let api = URL(string: "https://meme-api.com/gimme/\(sub)/50"),
                  let (data, _) = try? await URLSession.shared.data(from: api),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let memes = json["memes"] as? [[String: Any]] else { continue }
            for m in memes where (m["nsfw"] as? Bool) == false && (m["spoiler"] as? Bool) == false {
                if let s = m["url"] as? String, let u = URL(string: s),
                   ["png", "jpg", "jpeg", "gif"].contains(u.pathExtension.lowercased()) { found.append(u) }
            }
        }
        lock.withLock {
            if !found.isEmpty { urls = found.shuffled() }
            fetchedAt = Date()
        }
    }
}
