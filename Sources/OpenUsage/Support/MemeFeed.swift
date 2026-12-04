import AppKit
import ImageIO

/// Random post-ironic memes for the wasted-money card, pulled live from Reddit through meme-api.com (Reddit's own
/// JSON refuses unauthenticated clients). NSFW and spoiler posts are skipped.
///
/// meme-api only returns a subreddit's current hot posts (a couple of dozen), so the feed keeps a growing pool on
/// disk: every refresh (at most every 20 minutes) adds what is new, up to 600 memes, and memes not seen yet are
/// shown before any repeat. Images are cached in memory.
enum MemeFeed {
    /// Opt-in (off by default): these subreddits post edgy humour, slurs included.
    static let enabledKey = "memes.liveFeed"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    /// Extra subreddits, added to the defaults (`defaults write com.robinebers.openusage memes.extraSubreddits -array …`).
    static let extraKey = "memes.extraSubreddits"
    static var subreddits: [String] { ["okbuddyretard", "HoodIronyy"] + (UserDefaults.standard.stringArray(forKey: extraKey) ?? []) }

    private static let poolKey = "memes.pool.v1"
    private static let seenKey = "memes.seen.v1"
    private static let poolLimit = 600
    nonisolated(unsafe) private static var fetchedAt = Date.distantPast
    nonisolated(unsafe) private static var images: [URL: Data] = [:]
    private static let lock = NSLock()

    private static var pool: [String] { UserDefaults.standard.stringArray(forKey: poolKey) ?? [] }
    private static var seen: Set<String> { Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? []) }

    /// A random meme image (raw bytes: PNG, JPEG or GIF), or nil when nothing could be fetched. Unseen memes first;
    /// once every meme in the pool has been shown, the seen list starts over.
    static func random(seed: Int) async -> Data? {
        guard isEnabled else { return nil }
        await refreshIfStale()
        for _ in 0..<4 {   // a dead link (post deleted) just moves on to another meme
            guard let url = pick(seed: seed) else { return nil }
            if let hit = lock.withLock({ images[url] }) { return hit }
            if let (data, response) = try? await URLSession.shared.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200, CGImageSourceCreateWithData(data as CFData, nil) != nil {
                lock.withLock { images[url] = data }
                return data
            }
            forget(url.absoluteString)
        }
        return nil
    }

    private static func pick(seed: Int) -> URL? {
        lock.withLock {
            let all = pool
            guard !all.isEmpty else { return nil }
            var shown = seen
            var fresh = all.filter { !shown.contains($0) }
            if fresh.isEmpty { shown = []; fresh = all }          // everything shown: start a new round
            let choice = fresh[abs(seed) % fresh.count]
            shown.insert(choice)
            UserDefaults.standard.set(Array(shown), forKey: seenKey)
            return URL(string: choice)
        }
    }

    private static func forget(_ url: String) {
        lock.withLock { UserDefaults.standard.set(pool.filter { $0 != url }, forKey: poolKey) }
    }

    /// Fills the pool in the background at launch, so the first open already has the full variety.
    static func warmUp() {
        guard isEnabled else { return }
        Task.detached(priority: .utility) { await refreshIfStale() }
    }

    private static func refreshIfStale() async {
        // Also refresh at once when the subreddit list changed since the last fetch.
        let subsKey = subreddits.joined(separator: ",")
        guard lock.withLock({ pool.isEmpty || Date().timeIntervalSince(fetchedAt) > 20 * 60
                               || UserDefaults.standard.string(forKey: "memes.fetchedSubs") != subsKey }) else { return }
        lock.withLock { fetchedAt = Date() }
        UserDefaults.standard.set(subsKey, forKey: "memes.fetchedSubs")
        var found: [String] = []
        for sub in subreddits {
            guard let api = URL(string: "https://meme-api.com/gimme/\(sub)/50"),
                  let (data, _) = try? await URLSession.shared.data(from: api),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let memes = json["memes"] as? [[String: Any]] else { continue }
            for m in memes where (m["nsfw"] as? Bool) == false && (m["spoiler"] as? Bool) == false {
                if let s = m["url"] as? String, let u = URL(string: s),
                   ["png", "jpg", "jpeg", "gif"].contains(u.pathExtension.lowercased()) { found.append(s) }
            }
        }
        guard !found.isEmpty else { return }
        lock.withLock {
            var all = pool
            let known = Set(all)
            all.append(contentsOf: found.filter { !known.contains($0) })
            if all.count > poolLimit { all.removeFirst(all.count - poolLimit) }   // oldest out
            UserDefaults.standard.set(all, forKey: poolKey)
        }
    }
}
