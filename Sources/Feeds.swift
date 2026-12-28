import Foundation
import UIKit
import WebKit

struct AppError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Feed definitions

struct FeedDef: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case combined, xForYou, xFollowing, bskyTimeline, bskyGenerator }

    var id: String
    var title: String
    var kind: Kind
    var generatorURI: String? = nil
    var creatorHandle: String? = nil

    static let combined = FeedDef(id: "combined", title: "Combined", kind: .combined)
    static let xForYou = FeedDef(id: "x.foryou", title: "Twitter: For You", kind: .xForYou)
    static let xFollowing = FeedDef(id: "x.following", title: "Twitter: Following", kind: .xFollowing)
    static let bskyFollowing = FeedDef(id: "bsky.following", title: "Bluesky: Following", kind: .bskyTimeline)
    static let builtins: [FeedDef] = [.combined, .xForYou, .xFollowing, .bskyFollowing]
}

/// Which feeds show up as tabs, and in what order. Persisted.
@MainActor
final class FeedConfig: ObservableObject {
    @Published var shown: [FeedDef] { didSet { Self.save(shown, "feeds.shown") } }
    /// Bluesky custom feeds fetched from the user's account (offered as "available").
    @Published var extra: [FeedDef] { didSet { Self.save(extra, "feeds.extra") } }

    /// In-app-only display names, keyed by feed id.
    @Published var names: [String: String] { didSet { Self.save(names, "feeds.names") } }

    func title(_ f: FeedDef) -> String {
        let n = names[f.id]?.trimmingCharacters(in: .whitespaces) ?? ""
        return n.isEmpty ? f.title : n
    }

    /// Feed ids that make up the Combined feed. Default: Twitter Following + Bluesky Following.
    @Published var combined: Set<String> {
        didSet { Self.save(Array(combined), "feeds.combined") }
    }

    /// Everything that can feed Combined (any single-source feed).
    var combinedCandidates: [FeedDef] {
        (FeedDef.builtins + extra).filter { $0.kind != .combined }
    }

    /// Merges newly fetched or manually added Bluesky feeds into `extra`, deduplicating by `id`
    /// while preserving pinned/fresh order first and keeping any previously added custom feeds.
    func mergeExtra(_ incoming: [FeedDef]) {
        var seen = Set<String>()
        var merged: [FeedDef] = []
        for f in incoming where seen.insert(f.id).inserted {
            merged.append(f)
        }
        for f in extra where seen.insert(f.id).inserted {
            merged.append(f)
        }
        extra = merged
    }

    /// Same data read straight from disk, so the store doesn't need a reference to the config.
    static func loadCombined() -> [FeedDef] {
        let ids: [String] = load("feeds.combined") ?? [FeedDef.xFollowing.id, FeedDef.bskyFollowing.id]
        let extra: [FeedDef] = load("feeds.extra") ?? []
        return (FeedDef.builtins + extra).filter { $0.kind != .combined && ids.contains($0.id) }
    }

    init() {
        let saved: [String]? = Self.load("feeds.combined")
        combined = Set(saved ?? [FeedDef.xFollowing.id, FeedDef.bskyFollowing.id])
        names = Self.load("feeds.names") ?? [:]
        shown = Self.load("feeds.shown") ?? FeedDef.builtins
        extra = Self.load("feeds.extra") ?? []
    }

    var available: [FeedDef] {
        (FeedDef.builtins + extra).filter { f in !shown.contains { $0.id == f.id } }
    }

    private static func save<T: Encodable>(_ v: T, _ key: String) {
        if let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: key) }
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        guard let d = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
}

struct NotifItem: Identifiable {
    let id: String
    let reason: String
    let name: String
    let handle: String
    let did: String?
    let avatar: URL?
    let date: Date
    let postID: String?
    let snippet: String?
    let isRead: Bool
}

// MARK: - Feed loading

@MainActor
final class FeedStore: ObservableObject {
    struct State {
        var posts: [Post] = []
        var loading = false
        var error: String?
        var bskyCursor: String?
        var canLoadMore = true
        var loadedOnce = false
        var retryAfter = Date.distantPast
        var lastRefresh = Date.distantPast
    }

    @Published private(set) var states: [String: State] = [:]
    @Published private(set) var bootstrapped = false
    @Published var xConnected: Bool
    @Published var bskyHandle: String? = nil
    @Published var bskyDID: String? = nil
    @Published var bskyAvatarURL: URL? = nil
    @Published var toast: String? = nil
    @Published var notifs: [NotifItem] = []
    @Published var unreadAlertsCount: Int = 0
    @Published var notifLoading = false
    @Published var notifError: String?
    @Published var searchError: String?
    @Published var searching = false
    @Published var searchUsers: [UserProfile] = []
    @Published var searchSuggestions: [UserProfile] = []
    @Published var searchQuery = ""
    @Published var searchTab: SearchTab = .top
    @Published var searchScope: SearchScope = .all
    @Published var searchLoadedOnce = false
    @Published var recentSearches: [String] = [] {
        didSet { UserDefaults.standard.set(recentSearches, forKey: "search.recent") }
    }
    @Published private(set) var profiles: [String: UserProfile] = [:]
    @Published private(set) var bookmarks: [Post] = []
    @Published private(set) var bookmarksSyncing: Bool = false
    @Published private(set) var bookmarksLastSynced: Date? = nil
    @Published private(set) var bookmarksSyncError: String? = nil
    private var bookmarkedIDs: Set<String> = []
    private var bookmarkSavedAt: [String: Int64] = [:]
    private var bookmarkDeletedAt: [String: Int64] = [:]
    private var bookmarksSyncTask: Task<Void, Never>?
    private var bookmarksSyncNeedsFollowUp = false
    private var combinedBufferB: [Post] = []
    private var combinedBufferX: [Post] = []
    private var pendingLikeIDs: Set<String> = []
    private var pendingRepostIDs: Set<String> = []
    private var recentThreadIDs: [String] = []
    private var recentProfileKeys: [String] = []

    private var searchTask: Task<Void, Never>?
    private var suggestTask: Task<Void, Never>?

    let x = XWebSource()
    let xActions = XActionRunner()
    let bsky = BlueskyClient()

    init() {
        xConnected = XSession.load() != nil
        bskyAvatarURL = UserDefaults.standard.string(forKey: "bsky.avatarURL").flatMap(URL.init(string:))
        recentSearches = UserDefaults.standard.stringArray(forKey: "search.recent") ?? []
        let savedBookmarks = Self.readBookmarks()
        bookmarks = savedBookmarks
        bookmarkedIDs = Set(savedBookmarks.map(\.id))
        bookmarkSavedAt = Self.readBookmarkTimestamps("bookmarks.savedAt")
        bookmarkDeletedAt = Self.readBookmarkTimestamps("bookmarks.deletedAt")
        let lastSyncTs = UserDefaults.standard.double(forKey: "bookmarks.lastSynced")
        if lastSyncTs > 0 {
            bookmarksLastSynced = Date(timeIntervalSince1970: lastSyncTs)
        }
    }

    func bootstrap() async {
        bskyHandle = await bsky.handle
        bskyDID = await bsky.did
        bootstrapped = true
        await refreshMyBlueskyAvatar()
        await refreshUnreadAlerts()
        if bskyDID != nil || bskyHandle != nil {
            Task { [weak self] in
                await self?.syncBookmarks(silent: true)
            }
        }
    }

    func refreshUnreadAlerts() async {
        guard bskyDID != nil || bskyHandle != nil else { unreadAlertsCount = 0; return }
        unreadAlertsCount = await bsky.unreadNotificationCount()
    }

    private func refreshMyBlueskyAvatar() async {
        guard let actor = bskyDID ?? bskyHandle, !actor.isEmpty else {
            bskyAvatarURL = nil
            UserDefaults.standard.removeObject(forKey: "bsky.avatarURL")
            return
        }
        if let profile = try? await bsky.profile(actor: actor), let url = profile.avatarURL {
            bskyAvatarURL = url
            UserDefaults.standard.set(url.absoluteString, forKey: "bsky.avatarURL")
            await ImageLoader.shared.prefetch([url])
        }
    }

    func state(for feed: FeedDef) -> State { states[feed.id] ?? State() }

    private func update(_ feed: FeedDef, _ body: (inout State) -> Void) {
        var s = state(for: feed)
        body(&s)
        states[feed.id] = s
    }

    // MARK: Load

    func refresh(_ feed: FeedDef) async {
        guard !state(for: feed).loading else { return }
        // Run inside an unstructured Task so SwiftUI cancelling .refreshable or .task(id:)
        // mid-fetch (e.g. switching tabs or releasing pull-to-refresh) never aborts an in-flight load.
        let job = Task { @MainActor in
            // Show the last session's posts immediately while the network catches up.
            if state(for: feed).posts.isEmpty, let cached = Self.readCache(feed) {
                update(feed) { $0.posts = cached.posts }
                registerQuotes(cached.posts)
            }
            update(feed) { $0.loading = true; $0.error = nil }
            var attempt = 0
            while true {
                do {
                    let r = try await fetchPage(feed, more: false, cursor: nil)
                    let posts = Self.order(Self.unique(r.posts), feed)
                    update(feed) {
                        $0.posts = posts
                        $0.bskyCursor = r.cursor
                        $0.canLoadMore = true
                        $0.retryAfter = .distantPast
                        $0.loadedOnce = true
                        $0.lastRefresh = Date()
                        $0.loading = false
                    }
                    saveScrollPosition(feedID: feed.id, postID: nil)
                    Self.writeCache(feed, posts: posts, cursor: r.cursor)
                    registerQuotes(posts)
                    break
                } catch is CancellationError {
                    update(feed) { $0.loading = false }
                    break
                } catch {
                    attempt += 1
                    // X occasionally needs a second go (page was still loading, response missed).
                    if attempt < 2, case XError.timeout = error { continue }
                    update(feed) { $0.error = error.localizedDescription; $0.loadedOnce = true; $0.loading = false }
                    break
                }
            }
        }
        await job.value
    }

    /// Restores the last cached feed (posts + pagination cursor) on cold launch so the user
    /// resumes right where they left off without wiping their scroll position.
    @discardableResult
    func restoreCachedFeed(_ feed: FeedDef) -> Bool {
        let cur = state(for: feed)
        if cur.loadedOnce && !cur.posts.isEmpty { return true }
        guard let cached = Self.readCache(feed), !cached.posts.isEmpty else { return false }
        let posts = Self.order(Self.unique(cached.posts), feed)
        guard !posts.isEmpty else { return false }
        update(feed) {
            $0.posts = posts
            $0.bskyCursor = cached.bskyCursor
            $0.canLoadMore = true
            $0.retryAfter = .distantPast
            $0.loadedOnce = true
            $0.lastRefresh = cached.savedAt
            $0.loading = false
            $0.error = nil
        }
        registerQuotes(posts)
        return true
    }

    func savedScrollPosition(for feedID: String) -> String? {
        UserDefaults.standard.string(forKey: "feed.scrollPos.\(feedID)")
    }

    func saveScrollPosition(feedID: String, postID: String?) {
        let key = "feed.scrollPos.\(feedID)"
        if let postID, !postID.isEmpty {
            UserDefaults.standard.set(postID, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Quoted posts become real, openable posts (kept in their own hidden list so likes and replies work on them).
    private func registerQuotes(_ posts: [Post]) {
        var st = states["quoted"] ?? State()
        var known = Set(st.posts.map(\.id))
        var added = false
        for p in posts {
            if let q = p.quote, !q.id.isEmpty, known.insert(q.id).inserted {
                st.posts.append(q.asPost)
                added = true
            }
        }
        guard added else { return }
        if st.posts.count > 250 {
            st.posts = Array(st.posts.suffix(250))
        }
        states["quoted"] = st
    }

    // MARK: Disk cache (last session per feed)

    private struct FeedCache: Codable {
        let posts: [Post]
        let bskyCursor: String?
        let savedAt: Date
    }

    private static func cacheURL(_ feed: FeedDef) -> URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let safe = feed.id.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        return dir.appendingPathComponent("feed-\(safe).json")
    }

    private static func readCache(_ feed: FeedDef) -> FeedCache? {
        guard let u = cacheURL(feed), let d = try? Data(contentsOf: u) else { return nil }
        if let cache = try? JSONDecoder().decode(FeedCache.self, from: d), !cache.posts.isEmpty {
            return cache
        }
        // Backward compatibility with older [Post]-only cache files.
        if let posts = try? JSONDecoder().decode([Post].self, from: d), !posts.isEmpty {
            return FeedCache(posts: posts, bskyCursor: nil, savedAt: Date())
        }
        return nil
    }

    private static func writeCache(_ feed: FeedDef, posts: [Post], cursor: String?) {
        guard let u = cacheURL(feed) else { return }
        let snapshot = FeedCache(posts: Array(posts.prefix(200)), bskyCursor: cursor, savedAt: Date())
        Task.detached(priority: .utility) {
            guard let d = try? JSONEncoder().encode(snapshot) else { return }
            try? d.write(to: u, options: .atomic)
        }
    }

    func loadMore(_ feed: FeedDef) async {
        let s = state(for: feed)
        guard !s.loading, s.canLoadMore, s.loadedOnce, !s.posts.isEmpty, Date() > s.retryAfter else { return }
        update(feed) { $0.loading = true }
        do {
            let r = try await fetchPage(feed, more: true, cursor: s.bskyCursor)
            var updatedPosts: [Post] = []
            var updatedCursor: String? = r.cursor
            update(feed) { st in
                let known = Set(st.posts.map(\.id))
                let fresh = r.posts.filter { !known.contains($0.id) }
                st.posts = Self.order(Self.unique(st.posts + fresh), feed)
                st.bskyCursor = r.cursor
                updatedPosts = st.posts
                updatedCursor = st.bskyCursor
                if fresh.isEmpty {
                    if feed.kind == .combined {
                        // Avoid tight-looping if one side of Combined temporarily returned 0 new posts.
                        st.retryAfter = Date().addingTimeInterval(5)
                        if r.cursor == nil && !xConnected && combinedBufferB.isEmpty && combinedBufferX.isEmpty {
                            st.canLoadMore = false
                        }
                    } else if r.cursor == nil {
                        st.canLoadMore = false
                    }
                }
                st.loading = false
            }
            if !updatedPosts.isEmpty {
                Self.writeCache(feed, posts: updatedPosts, cursor: updatedCursor)
            }
            registerQuotes(r.posts)
        } catch {
            // Transient failure (e.g. X timeout): try again later instead of giving up for good.
            update(feed) { $0.retryAfter = Date().addingTimeInterval(8); $0.loading = false }
        }
    }

    private static var hiddenPostIDs: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "feed.hiddenPostIDs") ?? [])

    private static func hidePostID(_ id: String) {
        hiddenPostIDs.insert(id)
        if hiddenPostIDs.count > 500 {
            let trimmed = Array(hiddenPostIDs.prefix(400))
            hiddenPostIDs = Set(trimmed)
        }
        UserDefaults.standard.set(Array(hiddenPostIDs), forKey: "feed.hiddenPostIDs")
    }

    static func exportHiddenPostIDs() -> [String] {
        Array(hiddenPostIDs)
    }

    static func restoreHiddenPostIDs(_ ids: [String]) {
        hiddenPostIDs = Set(ids)
        UserDefaults.standard.set(Array(hiddenPostIDs), forKey: "feed.hiddenPostIDs")
    }

    private static var seenXPostOrder: [String] = UserDefaults.standard.stringArray(forKey: "feed.seenXPostIDs") ?? []
    private static var seenXPostIDs: Set<String> = Set(seenXPostOrder)

    private static func recordSeenXPosts(_ posts: [Post]) {
        var changed = false
        for p in posts where p.network == .x {
            if seenXPostIDs.insert(p.id).inserted {
                seenXPostOrder.append(p.id)
                changed = true
            }
        }
        guard changed else { return }
        if seenXPostOrder.count > 600 {
            let overflow = seenXPostOrder.count - 500
            let evicted = seenXPostOrder.prefix(overflow)
            seenXPostOrder.removeFirst(overflow)
            for id in evicted { seenXPostIDs.remove(id) }
        }
        UserDefaults.standard.set(seenXPostOrder, forKey: "feed.seenXPostIDs")
    }

    /// Duplicate ids (a post reposted twice, overlapping pages) make SwiftUI lists misbehave.
    /// Also filters out posts the user hid via "Show less like this" or matching cross-network muted words.
    private static func unique(_ posts: [Post]) -> [Post] {
        var seen = Set<String>()
        return posts.filter {
            !hiddenPostIDs.contains($0.id)
                && !AppPrefs.shared.isMuted($0)
                && seen.insert($0.id).inserted
        }
    }

    func pruneMutedPosts() {
        var next = states
        var changed = false
        for (k, var st) in next where k != "quoted" {
            let before = st.posts.count
            st.posts.removeAll { AppPrefs.shared.isMuted($0) }
            if st.posts.count != before {
                next[k] = st
                changed = true
            }
        }
        if changed { states = next }
        combinedBufferB.removeAll { AppPrefs.shared.isMuted($0) }
        combinedBufferX.removeAll { AppPrefs.shared.isMuted($0) }
    }

    /// Alternates posts 1:1 (used by Search Top results where all matches should be kept).
    private static func mix(_ x: [Post], _ b: [Post]) -> [Post] {
        if x.isEmpty || b.isEmpty { return x + b }
        var out: [Post] = []
        out.reserveCapacity(x.count + b.count)
        let n = max(x.count, b.count)
        for i in 0..<n {
            if i < x.count { out.append(x[i]) }
            if i < b.count { out.append(b[i]) }
        }
        return out
    }

    /// Strictly alternates Bluesky, Twitter, Bluesky, Twitter (`B, X, B, X...`)
    /// and returns any surplus posts from either network so they can be buffered for the next page.
    private static func mixStrict(bsky: [Post], x: [Post]) -> (paired: [Post], remB: [Post], remX: [Post]) {
        let pairCount = min(bsky.count, x.count)
        var out: [Post] = []
        out.reserveCapacity(pairCount * 2)
        for i in 0..<pairCount {
            out.append(bsky[i])
            out.append(x[i])
        }
        return (out, Array(bsky.dropFirst(pairCount)), Array(x.dropFirst(pairCount)))
    }

    private static func order(_ posts: [Post], _ feed: FeedDef) -> [Post] {
        posts // combined pages are already interleaved; appended pages keep their place
    }

    private func fetchBskySources(
        _ bsrc: [FeedDef],
        cursors: [String: String]
    ) async -> (posts: [Post], cursors: [String: String], errors: [Error]) {
        guard bskyHandle != nil, !bsrc.isEmpty else { return ([], [:], []) }
        let bskyClient = bsky
        var posts: [Post] = []
        var nextCursors: [String: String] = [:]
        var errs: [Error] = []
        await withTaskGroup(of: (String, [Post], String?, Error?).self) { group in
            for f in bsrc {
                let c = cursors[f.id]
                group.addTask {
                    do {
                        let r = f.kind == .bskyTimeline
                            ? try await bskyClient.timeline(cursor: c)
                            : try await bskyClient.feed(uri: f.generatorURI ?? "", cursor: c)
                        return (f.id, r.posts, r.cursor, nil)
                    } catch {
                        return (f.id, [], c, error)
                    }
                }
            }
            for await (fid, p, c, e) in group {
                posts += p
                if let c { nextCursors[fid] = c }
                if let e { errs.append(e) }
            }
        }
        return (posts, nextCursors, errs)
    }

    private func fetchPage(_ feed: FeedDef, more: Bool, cursor: String?) async throws -> (posts: [Post], cursor: String?) {
        switch feed.kind {
        case .xForYou:
            guard xConnected else { throw XError.notLoggedIn }
            let raw = try await x.fetch(.forYou, loadMore: more)
            let posts: [Post]
            if !more {
                let unseen = raw.filter { !Self.seenXPostIDs.contains($0.id) }
                let seen = raw.filter { Self.seenXPostIDs.contains($0.id) }
                posts = unseen + seen
            } else {
                posts = raw
            }
            Self.recordSeenXPosts(posts)
            return (posts, nil)
        case .xFollowing:
            guard xConnected else { throw XError.notLoggedIn }
            return (try await x.fetch(.following, loadMore: more), nil)
        case .bskyTimeline:
            return try await bsky.timeline(cursor: cursor)
        case .bskyGenerator:
            return try await bsky.feed(uri: feed.generatorURI ?? "", cursor: cursor)
        case .combined:
            let sources = FeedConfig.loadCombined()
            if sources.isEmpty {
                throw AppError(message: "No sources chosen for Combined. Pick them in Settings > Choose feeds.")
            }
            if !more {
                combinedBufferB = []
                combinedBufferX = []
            }
            let xOps: [XOp] = sources.compactMap {
                $0.kind == .xForYou ? .forYou : ($0.kind == .xFollowing ? .following : nil)
            }
            let bsrc = sources.filter { $0.kind == .bskyTimeline || $0.kind == .bskyGenerator }
            let wantX = !xOps.isEmpty && xConnected
            let wantB = !bsrc.isEmpty && bskyHandle != nil

            var old: [String: String] = [:]
            if more, let c = cursor, let d = c.data(using: .utf8),
               let m = try? JSONDecoder().decode([String: String].self, from: d) { old = m }

            let minLikes = AppPrefs.shared.combinedMinLikes
            let knownIDs: Set<String> = more ? Set((states[feed.id]?.posts ?? []).map(\.id)) : []

            let bufferedB = Self.unique(combinedBufferB).filter {
                !knownIDs.contains($0.id) && !$0.isReply && $0.likeCount >= minLikes
            }
            let bufferedX = Self.unique(combinedBufferX).filter {
                !knownIDs.contains($0.id) && !$0.isReply && $0.likeCount >= minLikes
            }

            let needBskyFetch = wantB && (!more || bufferedB.count < 10)
            let needXFetch = wantX && (!more || bufferedX.count < 10)

            // Fetch Bluesky sources concurrently with Twitter sources so Combined loads faster.
            let bskyTask: Task<(posts: [Post], cursors: [String: String], errors: [Error]), Never>? = needBskyFetch
                ? Task { await self.fetchBskySources(bsrc, cursors: more ? old : [:]) }
                : nil

            var errors: [Error] = []
            var xErrors: [Error] = []
            var xlists: [[Post]] = []
            if needXFetch {
                for op in xOps {
                    let (p, e) = await fetchOptionalX(op, more: more)
                    xlists.append(p)
                    if let e {
                        errors.append(e)
                        xErrors.append(e)
                    }
                }
            }

            let blist: [Post]
            var newCursors: [String: String]
            if let bskyTask {
                let res = await bskyTask.value
                blist = res.posts
                newCursors = res.cursors
                errors += res.errors
            } else {
                blist = []
                newCursors = old
            }

            // Several Twitter sources take turns; Bluesky is shuffled so refresh feels fresh.
            // Deduplicate against already-displayed posts BEFORE pairing so `loadMore` never breaks B, X, B, X order.
            var xs: [Post] = []
            let longest = xlists.map(\.count).max() ?? 0
            for i in 0..<longest { for l in xlists where i < l.count { xs.append(l[i]) } }

            let rawFreshX = Self.unique(xs).filter { !knownIDs.contains($0.id) && !$0.isReply && $0.likeCount >= minLikes }
            // On refresh, prioritize unseen tweets since X's hidden webview doesn't send scroll/seen telemetry.
            let freshX: [Post]
            if !more {
                let unseen = rawFreshX.filter { !Self.seenXPostIDs.contains($0.id) }
                let seen = rawFreshX.filter { Self.seenXPostIDs.contains($0.id) }
                freshX = unseen.count >= 4 ? unseen : (unseen + seen)
            } else {
                freshX = rawFreshX
            }
            Self.recordSeenXPosts(freshX)
            var freshB = Self.unique(blist).filter { !knownIDs.contains($0.id) && !$0.isReply && $0.likeCount >= minLikes }
            freshB.shuffle()

            var cleanX = Self.unique(bufferedX + freshX)
            var cleanB = Self.unique(bufferedB + freshB)

            // When both networks are connected and one side came up empty after filtering,
            // fetch one extra page for the short side so we keep pairs strictly balanced.
            if wantX && wantB {
                if cleanB.isEmpty && !newCursors.isEmpty {
                    let extraB = await fetchBskySources(bsrc, cursors: newCursors)
                    newCursors = extraB.cursors
                    errors += extraB.errors
                    var moreB = Self.unique(extraB.posts).filter {
                        !knownIDs.contains($0.id) && !$0.isReply && $0.likeCount >= minLikes
                    }
                    moreB.shuffle()
                    cleanB = Self.unique(cleanB + moreB)
                }
                if cleanX.isEmpty {
                    var retryX: [Post] = []
                    for op in xOps {
                        let (p, e) = await fetchOptionalX(op, more: true)
                        retryX += p
                        if let e { errors.append(e); xErrors.append(e) }
                    }
                    let moreX = Self.unique(retryX).filter {
                        !knownIDs.contains($0.id) && !$0.isReply && $0.likeCount >= minLikes
                    }
                    cleanX = Self.unique(cleanX + moreX)
                }
            }

            let merged: [Post]
            if wantX && wantB {
                if !cleanB.isEmpty && !cleanX.isEmpty {
                    let (paired, remB, remX) = Self.mixStrict(bsky: cleanB, x: cleanX)
                    combinedBufferB = Array(remB.prefix(120))
                    combinedBufferX = Array(remX.prefix(120))
                    merged = paired
                } else if !more {
                    // Initial refresh fallback if one network is temporarily unreachable:
                    // show up to 10 posts from the working network and buffer the rest.
                    if !cleanB.isEmpty {
                        merged = Array(cleanB.prefix(10))
                        combinedBufferB = Array(cleanB.dropFirst(10).prefix(120))
                        combinedBufferX = []
                    } else {
                        merged = Array(cleanX.prefix(10))
                        combinedBufferX = Array(cleanX.dropFirst(10).prefix(120))
                        combinedBufferB = []
                    }
                } else {
                    // Never dump an all-Bluesky or all-Twitter tail on loadMore; buffer and retry next scroll.
                    combinedBufferB = Array(cleanB.prefix(120))
                    combinedBufferX = Array(cleanX.prefix(120))
                    merged = []
                }
            } else {
                combinedBufferB = []
                combinedBufferX = []
                merged = wantB ? cleanB : cleanX
            }

            if merged.isEmpty && combinedBufferB.isEmpty && combinedBufferX.isEmpty, let e = errors.first {
                throw e
            }
            if !more, cleanX.isEmpty, wantX, let xErr = xErrors.first {
                toast = xErr.localizedDescription
            }
            let enc = (try? JSONEncoder().encode(newCursors)).flatMap { String(data: $0, encoding: .utf8) }
            return (merged, newCursors.isEmpty ? nil : enc)
        }
    }

    private func fetchOptionalX(_ op: XOp, more: Bool) async -> ([Post], Error?) {
        guard xConnected else { return ([], nil) }
        do { return (try await x.fetch(op, loadMore: more), nil) }
        catch { return ([], error) }
    }

    // MARK: Search (Twitter + Bluesky) and Profiles

    func addRecentSearch(_ q: String) {
        let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = recentSearches.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        list.insert(trimmed, at: 0)
        recentSearches = Array(list.prefix(10))
    }

    func removeRecentSearch(_ q: String) {
        recentSearches.removeAll { $0 == q }
    }

    func clearRecentSearches() {
        recentSearches = []
    }

    func clearSearchResults() {
        searchTask?.cancel()
        searchTask = nil
        suggestTask?.cancel()
        suggestTask = nil
        searching = false
        searchError = nil
        searchLoadedOnce = false
        searchUsers = []
        searchSuggestions = []
        states["search"] = State()
    }

    /// Live autocomplete suggestions as the user types: instant matches from loaded feeds/profiles,
    /// enriched ~200ms later by Bluesky's fast typeahead API.
    func suggest(_ raw: String) {
        suggestTask?.cancel()
        var q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.hasPrefix("@") { q.removeFirst() }
        guard q.count >= 2 else {
            searchSuggestions = []
            return
        }
        let lower = q.lowercased()

        // 1. Instant local matches from cached profiles and authors across loaded feeds.
        var local: [UserProfile] = []
        var seen = Set<String>()
        for u in profiles.values {
            if u.handle.lowercased().contains(lower) || u.name.lowercased().contains(lower) {
                if seen.insert("\(u.network.rawValue):\(u.handle.lowercased())").inserted {
                    local.append(u)
                }
            }
        }
        for s in states.values {
            for p in s.posts {
                let h = p.authorHandle.lowercased()
                let n = p.authorName.lowercased()
                guard h.contains(lower) || n.contains(lower) else { continue }
                let key = "\(p.network.rawValue):\(h)"
                if seen.insert(key).inserted {
                    local.append(UserProfile(
                        id: "\(p.network.rawValue):\(h)",
                        network: p.network,
                        handle: p.authorHandle,
                        name: p.authorName,
                        avatarURL: p.avatarURL
                    ))
                }
            }
        }
        let rankedLocal = Array(Self.rankUsers(local, query: q).prefix(8))
        searchSuggestions = rankedLocal

        // 2. Debounced live Bluesky typeahead.
        guard bskyHandle != nil else { return }
        suggestTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, !Task.isCancelled else { return }
            guard let remote = try? await self.bsky.searchActorsTypeahead(query: q), !Task.isCancelled else { return }
            for u in remote { self.profiles[Self.profileKey(for: u)] = u }
            let merged = Self.rankUsers(Self.uniqueUsers(remote + rankedLocal), query: q)
            self.searchSuggestions = Array(merged.prefix(8))
        }
    }

    func search(_ q: String, tab: SearchTab? = nil, scope: SearchScope? = nil) {
        let query = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        let activeTab = tab ?? searchTab
        let activeScope = scope ?? searchScope
        searchQuery = query
        searchTab = activeTab
        searchScope = activeScope
        addRecentSearch(query)

        searchTask?.cancel()
        searchTask = Task { [weak self] in
            await self?.runSearch(query: query, tab: activeTab, scope: activeScope)
        }
    }

    private func runSearch(query: String, tab: SearchTab, scope: SearchScope) async {
        let wantX = (scope == .all || scope == .x) && xConnected
        let wantBsky = (scope == .all || scope == .bluesky) && bskyHandle != nil

        guard wantX || wantBsky else {
            searching = false
            searchLoadedOnce = true
            searchUsers = []
            states["search"] = State()
            switch scope {
            case .x: searchError = "Sign in to Twitter in Settings to search Twitter."
            case .bluesky: searchError = "Sign in to Bluesky in Settings to search Bluesky."
            case .all: searchError = "Sign in to Twitter or Bluesky in Settings to search."
            }
            return
        }

        searching = true
        searchError = nil
        searchLoadedOnce = false
        searchUsers = []
        states["search"] = State()

        var bPosts: [Post] = []
        var bUsers: [UserProfile] = []
        var xPosts: [Post] = []
        var xUsers: [UserProfile] = []
        var errors: [String] = []

        func publish() {
            let posts: [Post]
            switch tab {
            case .top:
                posts = Self.unique(Self.mix(xPosts, bPosts))
            case .latest:
                posts = Self.unique(xPosts + bPosts).sorted { $0.createdAt > $1.createdAt }
            case .people:
                posts = []
            }
            var st = State()
            st.posts = posts
            st.loadedOnce = true
            states["search"] = st
            registerQuotes(posts)

            let combinedUsers = Self.rankUsers(Self.uniqueUsers(xUsers + bUsers), query: query)
            searchUsers = combinedUsers
            for u in combinedUsers { profiles[Self.profileKey(for: u)] = u }
        }

        // Start Twitter search in the background so Bluesky results can appear immediately.
        let xTask: Task<([Post], [UserProfile], String?), Never>? = wantX ? Task { [xActions] in
            do {
                let res = try await xActions.search(query: query, tab: tab)
                return (res.posts, res.users, nil)
            } catch is CancellationError {
                return ([], [], nil)
            } catch {
                return ([], [], "Twitter: \(error.localizedDescription)")
            }
        } : nil

        if wantBsky {
            do {
                switch tab {
                case .top:
                    async let p = bsky.search(query: query, sort: "top")
                    async let u = bsky.searchActors(query: query)
                    var firstErr: Error?
                    do { bPosts = try await p } catch { firstErr = error }
                    do { bUsers = try await u } catch { if firstErr == nil { firstErr = error } }
                    if bPosts.isEmpty && bUsers.isEmpty, let firstErr { throw firstErr }
                case .latest:
                    bPosts = try await bsky.search(query: query, sort: "latest")
                case .people:
                    bUsers = try await bsky.searchActors(query: query)
                }
            } catch is CancellationError {
                xTask?.cancel()
                return
            } catch {
                errors.append("Bluesky: \(error.localizedDescription)")
            }
            if Task.isCancelled {
                xTask?.cancel()
                return
            }
            // Show Bluesky results right away while Twitter finishes.
            publish()
        }

        if let xTask {
            let (xp, xu, xErr) = await xTask.value
            if Task.isCancelled { return }
            xPosts = xp
            xUsers = xu
            if let xErr { errors.append(xErr) }
            publish()
        }

        let empty = (states["search"]?.posts.isEmpty ?? true) && searchUsers.isEmpty
        if empty, !errors.isEmpty {
            searchError = errors.joined(separator: "\n")
        }
        searching = false
        searchLoadedOnce = true
    }

    private static func uniqueUsers(_ users: [UserProfile]) -> [UserProfile] {
        var seen = Set<String>()
        return users.filter { seen.insert("\($0.network.rawValue):\($0.handle.lowercased())").inserted }
    }

    /// Ranks exact and prefix handle/name matches first so searching `@handle` puts the account at #1.
    private static func rankUsers(_ users: [UserProfile], query: String) -> [UserProfile] {
        var q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.hasPrefix("@") { q.removeFirst() }
        guard !q.isEmpty else { return users }
        func score(_ u: UserProfile) -> Int {
            let h = u.handle.lowercased()
            let shortH = h.split(separator: ".").first.map(String.init) ?? h
            let n = u.name.lowercased()
            if h == q || shortH == q { return 0 }
            if h.hasPrefix(q) || shortH.hasPrefix(q) { return 1 }
            if n == q { return 2 }
            if n.hasPrefix(q) { return 3 }
            if h.contains(q) || n.contains(q) { return 4 }
            return 5
        }
        return users.enumerated().sorted { a, b in
            let sa = score(a.element), sb = score(b.element)
            if sa != sb { return sa < sb }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Normalizes profile keys by network + actor (DID for Bluesky when known, otherwise lowercase handle)
    /// so profiles opened from Search, Posts, Notifications, or MyProfileView share the same cache and work even with an invalid handle.
    private static func profileKey(for profile: UserProfile) -> String {
        let key = profile.network == .bluesky ? profile.bskyActor.lowercased() : profile.handle.lowercased()
        return "\(profile.network.rawValue):\(key)"
    }

    func profileState(for profile: UserProfile) -> State {
        states["profile:\(Self.profileKey(for: profile))"] ?? State()
    }

    func resolvedProfile(_ profile: UserProfile) -> UserProfile {
        if let p = profiles[Self.profileKey(for: profile)] { return p }
        let handleKey = "\(profile.network.rawValue):\(profile.handle.lowercased())"
        return profiles[handleKey] ?? profile
    }

    func loadProfile(_ profile: UserProfile) async {
        let pKey = Self.profileKey(for: profile)
        let key = "profile:\(pKey)"
        recordProfileAccess(pKey)
        var st = states[key] ?? State()
        st.loading = true
        st.error = nil
        states[key] = st
        do {
            switch profile.network {
            case .bluesky:
                let actor = profile.bskyActor
                async let prof = bsky.profile(actor: actor)
                async let feed = bsky.authorFeed(actor: actor)
                if let p = try? await prof {
                    profiles[pKey] = p
                    profiles[Self.profileKey(for: p)] = p
                    profiles["bluesky:\(p.handle.lowercased())"] = p
                }
                let res = try await feed
                let posts = Self.unique(res.posts)
                st.posts = posts
                st.bskyCursor = res.cursor
                st.canLoadMore = res.cursor != nil
                st.error = nil
                registerQuotes(posts)
            case .x:
                let existing = profiles[pKey] ?? profile
                let res = try await xActions.userProfileAndTweets(handle: profile.handle) { [weak self] p in
                    guard let self else { return }
                    let merged = Self.mergeProfile(p, fallback: self.profiles[pKey] ?? existing)
                    self.profiles[pKey] = merged
                    self.profiles[Self.profileKey(for: merged)] = merged
                }
                if let p = res.profile {
                    let merged = Self.mergeProfile(p, fallback: profiles[pKey] ?? existing)
                    profiles[pKey] = merged
                    profiles[Self.profileKey(for: merged)] = merged
                }
                let resolvedAvatar = (profiles[pKey] ?? existing).avatarURL
                let targetHandle = profile.handle.lowercased()
                let posts = Self.unique(res.posts).map { post -> Post in
                    guard post.avatarURL == nil,
                          let av = resolvedAvatar,
                          post.authorHandle.lowercased() == targetHandle else { return post }
                    var copy = post
                    copy.avatarURL = av
                    return copy
                }
                st.posts = posts
                st.canLoadMore = !posts.isEmpty
                st.error = nil
                registerQuotes(posts)
            }
        } catch is CancellationError {
            st.loading = false
            states[key] = st
            return
        } catch {
            st.error = error.localizedDescription
        }
        st.loading = false
        st.loadedOnce = true
        states[key] = st
    }

    func loadMoreProfile(_ profile: UserProfile) async {
        let pKey = Self.profileKey(for: profile)
        let key = "profile:\(pKey)"
        var st = states[key] ?? State()
        guard !st.loading, st.canLoadMore, st.loadedOnce, Date() > st.retryAfter else { return }

        switch profile.network {
        case .bluesky:
            guard let cursor = st.bskyCursor else { return }
            st.loading = true
            states[key] = st
            do {
                let res = try await bsky.authorFeed(actor: profile.bskyActor, cursor: cursor)
                let known = Set(st.posts.map(\.id))
                let fresh = Self.unique(res.posts).filter { !known.contains($0.id) }
                st.posts += fresh
                st.bskyCursor = res.cursor
                if fresh.isEmpty || res.cursor == nil { st.canLoadMore = false }
                registerQuotes(fresh)
            } catch {
                st.retryAfter = Date().addingTimeInterval(5)
            }
            st.loading = false
            states[key] = st

        case .x:
            guard xConnected else { return }
            st.loading = true
            states[key] = st
            do {
                let existingIDs = Set(st.posts.map(\.id))
                let incoming = try await xActions.loadMoreUserTweets(handle: profile.handle, existingIDs: existingIDs)
                let resolvedAvatar = (profiles[pKey] ?? profile).avatarURL
                let targetHandle = profile.handle.lowercased()
                let fresh = Self.unique(incoming)
                    .filter { !existingIDs.contains($0.id) }
                    .map { post -> Post in
                        guard post.avatarURL == nil,
                              let av = resolvedAvatar,
                              post.authorHandle.lowercased() == targetHandle else { return post }
                        var copy = post
                        copy.avatarURL = av
                        return copy
                    }
                st.posts += fresh
                if fresh.isEmpty {
                    st.canLoadMore = false
                }
                registerQuotes(fresh)
            } catch {
                st.retryAfter = Date().addingTimeInterval(6)
            }
            st.loading = false
            states[key] = st
        }
    }

    func profileLikesState(for profile: UserProfile) -> State {
        states["profileLikes:\(Self.profileKey(for: profile))"] ?? State()
    }

    func loadProfileLikes(_ profile: UserProfile) async {
        guard profile.network == .bluesky else { return }
        let pKey = Self.profileKey(for: profile)
        let key = "profileLikes:\(pKey)"
        recordProfileAccess(pKey)
        var st = states[key] ?? State()
        guard !st.loading else { return }
        st.loading = true
        st.error = nil
        states[key] = st
        do {
            let res = try await bsky.actorLikes(actor: profile.bskyActor)
            let posts = Self.unique(res.posts)
            st.posts = posts
            st.bskyCursor = res.cursor
            st.canLoadMore = res.cursor != nil && !posts.isEmpty
            st.error = nil
            registerQuotes(posts)
        } catch is CancellationError {
            st.loading = false
            states[key] = st
            return
        } catch {
            st.error = error.localizedDescription
        }
        st.loading = false
        st.loadedOnce = true
        states[key] = st
    }

    func loadMoreProfileLikes(_ profile: UserProfile) async {
        guard profile.network == .bluesky else { return }
        let pKey = Self.profileKey(for: profile)
        let key = "profileLikes:\(pKey)"
        var st = states[key] ?? State()
        guard !st.loading, st.canLoadMore, st.loadedOnce, let cursor = st.bskyCursor else { return }
        st.loading = true
        states[key] = st
        do {
            let res = try await bsky.actorLikes(actor: profile.bskyActor, cursor: cursor)
            let known = Set(st.posts.map(\.id))
            let fresh = Self.unique(res.posts).filter { !known.contains($0.id) }
            st.posts += fresh
            st.bskyCursor = res.cursor
            if fresh.isEmpty || res.cursor == nil { st.canLoadMore = false }
            registerQuotes(fresh)
        } catch {
            st.retryAfter = Date().addingTimeInterval(5)
        }
        st.loading = false
        states[key] = st
    }

    private func recordProfileAccess(_ pKey: String) {
        recentProfileKeys.removeAll { $0 == pKey }
        recentProfileKeys.append(pKey)
        if recentProfileKeys.count > 25 {
            let evicted = recentProfileKeys.removeFirst()
            states.removeValue(forKey: "profile:\(evicted)")
            states.removeValue(forKey: "profileLikes:\(evicted)")
        }
        if profiles.count > 200 {
            let keep = Set(recentProfileKeys)
            for k in profiles.keys where !keep.contains(k) {
                profiles.removeValue(forKey: k)
                if profiles.count <= 150 { break }
            }
        }
    }

    private func recordThreadAccess(_ postID: String) {
        recentThreadIDs.removeAll { $0 == postID }
        recentThreadIDs.append(postID)
        if recentThreadIDs.count > 25 {
            let evicted = recentThreadIDs.removeFirst()
            states.removeValue(forKey: "thread:\(evicted)")
            states.removeValue(forKey: "parents:\(evicted)")
        }
    }

    func loadNotifications(markSeen: Bool = true) async {
        guard bskyHandle != nil || bskyDID != nil else {
            notifError = "Sign in to Bluesky in Settings to see notifications."
            return
        }
        notifLoading = true; notifError = nil
        do {
            let r = try await bsky.notifications()
            let posts = Self.unique(r.posts)
            var st = State(); st.posts = posts; st.loadedOnce = true
            states["notif"] = st
            registerQuotes(posts)
            var seenNotif = Set<String>()
            var newestDate = Date.distantPast
            notifs = r.items.compactMap { n in
                let id = n.uri + ":" + n.reason + ":" + n.indexedAt
                guard seenNotif.insert(id).inserted else { return nil }
                let targetPostID: String?
                if ["reply", "mention", "quote", "subscribed-post"].contains(n.reason) {
                    targetPostID = n.uri
                } else if ["like", "repost", "like-via-repost", "repost-via-repost"].contains(n.reason) {
                    targetPostID = n.reasonSubject
                } else if n.uri.contains("/app.bsky.feed.post/") {
                    targetPostID = n.uri
                } else {
                    targetPostID = nil
                }
                let displayName = (n.author.displayName?.isEmpty == false) ? (n.author.displayName ?? n.author.handle) : n.author.handle
                let date = BlueskyClient.parseDate(n.indexedAt)
                if date > newestDate { newestDate = date }
                let snippet = n.record?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                return NotifItem(
                    id: id, reason: n.reason,
                    name: displayName,
                    handle: n.author.handle,
                    did: n.author.did,
                    avatar: n.author.avatar.flatMap(URL.init(string:)),
                    date: date,
                    postID: targetPostID,
                    snippet: (snippet?.isEmpty == false) ? snippet : nil,
                    isRead: n.isRead ?? true
                )
            }
            if markSeen {
                LocalNotificationManager.shared.markSeen(items: r.items)
                LocalNotificationManager.shared.clearBadge()
                unreadAlertsCount = 0
                let seenAt = max(Date(), newestDate.addingTimeInterval(1))
                await bsky.markNotificationsSeen(at: seenAt)
            }
        } catch {
            notifError = error.localizedDescription
        }
        notifLoading = false
    }

    // MARK: Lookup

    /// Current copy of a post, preferring full feed/thread copies over stripped quoted-post stubs.
    func post(id: String) -> Post? {
        for (k, s) in states where k != "quoted" {
            if let p = s.posts.first(where: { $0.id == id }) { return p }
        }
        if let b = bookmarks.first(where: { $0.id == id }) { return b }
        return states["quoted"]?.posts.first(where: { $0.id == id })
    }

    func parents(for post: Post) -> [Post] { states["parents:\(post.id)"]?.posts ?? [] }
    func replies(for post: Post) -> State { states["thread:\(post.id)"] ?? State() }

    /// Apply a change to every copy of a post (it can sit in several feeds at once) in a single state update.
    private func mutate(_ id: String, _ body: (inout Post) -> Void) {
        var next = states
        var changed = false
        for (k, var s) in next {
            if let i = s.posts.firstIndex(where: { $0.id == id }) {
                body(&s.posts[i])
                next[k] = s
                changed = true
            }
        }
        if changed {
            states = next
        }
        if let bi = bookmarks.firstIndex(where: { $0.id == id }) {
            body(&bookmarks[bi])
            Self.writeBookmarks(bookmarks)
        }
    }

    private func registerDeepLinkPost(_ post: Post) {
        var st = states["deeplink"] ?? State()
        if let idx = st.posts.firstIndex(where: { $0.id == post.id }) {
            st.posts[idx] = post
        } else {
            st.posts.append(post)
            if st.posts.count > 50 {
                st.posts = Array(st.posts.suffix(50))
            }
        }
        states["deeplink"] = st
        registerQuotes([post])
    }

    func loadPost(from target: DeepLinkTarget) async -> Post? {
        switch target {
        case .xPost(_, let id, let url):
            if let existing = post(id: id) { return existing }
            guard xConnected else { return nil }
            guard let fetched = try? await xActions.fetchTweet(statusURL: url) else { return nil }
            registerDeepLinkPost(fetched)
            return fetched

        case .bskyPost(let actor, let rkey, _):
            let suffix = "/app.bsky.feed.post/\(rkey)"
            let actorLower = actor.lowercased()
            for (k, s) in states where k != "quoted" {
                if let existing = s.posts.first(where: {
                    $0.network == .bluesky
                        && $0.id.hasSuffix(suffix)
                        && ($0.authorDID?.lowercased() == actorLower || $0.authorHandle.lowercased() == actorLower)
                }) {
                    return existing
                }
            }
            if let bookmarked = bookmarks.first(where: {
                $0.network == .bluesky
                    && $0.id.hasSuffix(suffix)
                    && ($0.authorDID?.lowercased() == actorLower || $0.authorHandle.lowercased() == actorLower)
            }) {
                return bookmarked
            }
            guard let fetched = try? await bsky.resolvePost(actor: actor, rkey: rkey) else { return nil }
            registerDeepLinkPost(fetched)
            return fetched

        case .xProfile, .bskyProfile:
            return nil
        }
    }

    // MARK: Bookmarks (local + Bluesky ATProto cross-device sync)

    private struct BookmarksSyncPayload: Codable {
        struct Entry: Codable {
            var post: Post
            var savedAt: Int64
        }
        var version: Int = 1
        var updatedAt: Int64
        var entries: [Entry]
        var deleted: [String: Int64]
    }

    private static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    func isBookmarked(_ p: Post) -> Bool {
        bookmarkedIDs.contains(p.id)
    }

    func toggleBookmark(_ p: Post) {
        let cur = post(id: p.id) ?? p
        let now = Self.nowMillis()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let idx = bookmarks.firstIndex(where: { $0.id == cur.id }) {
            bookmarks.remove(at: idx)
            bookmarkedIDs.remove(cur.id)
            bookmarkSavedAt.removeValue(forKey: cur.id)
            bookmarkDeletedAt[cur.id] = now
            toast = "Removed from Bookmarks"
        } else {
            bookmarks.insert(cur, at: 0)
            bookmarkedIDs.insert(cur.id)
            bookmarkSavedAt[cur.id] = now
            bookmarkDeletedAt.removeValue(forKey: cur.id)
            toast = "Saved to Bookmarks"
        }
        Self.writeBookmarks(bookmarks)
        Self.writeBookmarkTimestamps(bookmarkSavedAt, key: "bookmarks.savedAt")
        Self.writeBookmarkTimestamps(bookmarkDeletedAt, key: "bookmarks.deletedAt")
        scheduleBookmarksSync()
    }

    func restoreBookmarks(_ posts: [Post]) {
        var seen = Set<String>()
        let deduped = posts.filter { seen.insert($0.id).inserted }
        let now = Self.nowMillis()
        bookmarks = deduped
        bookmarkedIDs = seen
        var nextSaved: [String: Int64] = [:]
        for (idx, p) in deduped.enumerated() {
            nextSaved[p.id] = bookmarkSavedAt[p.id] ?? (now - Int64(idx))
            bookmarkDeletedAt.removeValue(forKey: p.id)
        }
        bookmarkSavedAt = nextSaved
        Self.writeBookmarks(deduped)
        Self.writeBookmarkTimestamps(bookmarkSavedAt, key: "bookmarks.savedAt")
        Self.writeBookmarkTimestamps(bookmarkDeletedAt, key: "bookmarks.deletedAt")
        scheduleBookmarksSync()
    }

    func syncBookmarksNow() async {
        await syncBookmarks(silent: false)
    }

    private func scheduleBookmarksSync() {
        guard bskyDID != nil || bskyHandle != nil else { return }
        bookmarksSyncTask?.cancel()
        bookmarksSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.syncBookmarks(silent: true)
        }
    }

    private func syncBookmarks(silent: Bool) async {
        guard bskyDID != nil || bskyHandle != nil else {
            if !silent {
                bookmarksSyncError = "Sign in to Bluesky in Settings to sync bookmarks."
            }
            return
        }
        if bookmarksSyncing {
            bookmarksSyncNeedsFollowUp = true
            return
        }
        bookmarksSyncing = true
        if !silent {
            bookmarksSyncError = nil
        }
        defer { bookmarksSyncing = false }

        while true {
            bookmarksSyncNeedsFollowUp = false
            do {
                let remoteRecord = try await bsky.loadBookmarksRecord()
                let remotePayload: BookmarksSyncPayload? = remoteRecord.flatMap {
                    try? JSONDecoder().decode(BookmarksSyncPayload.self, from: $0.payload)
                }

                let now = Self.nowMillis()
                var mergedDeleted = bookmarkDeletedAt
                if let remoteDeleted = remotePayload?.deleted {
                    for (id, ts) in remoteDeleted {
                        mergedDeleted[id] = max(mergedDeleted[id] ?? 0, ts)
                    }
                }

                var entryMap: [String: BookmarksSyncPayload.Entry] = [:]
                for (idx, p) in bookmarks.enumerated() {
                    let ts = bookmarkSavedAt[p.id] ?? (now - Int64(idx))
                    entryMap[p.id] = BookmarksSyncPayload.Entry(post: p, savedAt: ts)
                }
                if let remoteEntries = remotePayload?.entries {
                    for e in remoteEntries {
                        if let existing = entryMap[e.post.id] {
                            if e.savedAt > existing.savedAt {
                                entryMap[e.post.id] = e
                            }
                        } else {
                            entryMap[e.post.id] = e
                        }
                    }
                }

                // Apply tombstones: newer delete wins; newer re-bookmark clears tombstone.
                for (id, delTs) in Array(mergedDeleted) {
                    if let entry = entryMap[id] {
                        if delTs >= entry.savedAt {
                            entryMap.removeValue(forKey: id)
                        } else {
                            mergedDeleted.removeValue(forKey: id)
                        }
                    }
                }

                // Prune tombstones older than 90 days and cap at 500 entries.
                let cutoff = now - (90 * 86_400_000)
                mergedDeleted = mergedDeleted.filter { $0.value >= cutoff }
                if mergedDeleted.count > 500 {
                    let newest = mergedDeleted.sorted { $0.value > $1.value }.prefix(500)
                    mergedDeleted = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
                }

                let sortedEntries = entryMap.values.sorted { a, b in
                    if a.savedAt != b.savedAt { return a.savedAt > b.savedAt }
                    return a.post.createdAt > b.post.createdAt
                }
                let mergedPosts = sortedEntries.map(\.post)
                let mergedSavedAt = Dictionary(uniqueKeysWithValues: sortedEntries.map { ($0.post.id, $0.savedAt) })

                let localIDs = bookmarks.map(\.id)
                let mergedIDs = mergedPosts.map(\.id)
                if localIDs != mergedIDs || bookmarkSavedAt != mergedSavedAt || bookmarkDeletedAt != mergedDeleted {
                    bookmarks = mergedPosts
                    bookmarkedIDs = Set(mergedIDs)
                    bookmarkSavedAt = mergedSavedAt
                    bookmarkDeletedAt = mergedDeleted
                    Self.writeBookmarks(mergedPosts)
                    Self.writeBookmarkTimestamps(mergedSavedAt, key: "bookmarks.savedAt")
                    Self.writeBookmarkTimestamps(mergedDeleted, key: "bookmarks.deletedAt")
                }

                let remoteIDs = remotePayload?.entries.map(\.post.id) ?? []
                let remoteSavedAt = Dictionary(
                    (remotePayload?.entries ?? []).map { ($0.post.id, $0.savedAt) },
                    uniquingKeysWith: { max($0, $1) }
                )
                let remoteDeleted = remotePayload?.deleted ?? [:]
                let needsUpload: Bool
                if remotePayload == nil {
                    needsUpload = !sortedEntries.isEmpty || !mergedDeleted.isEmpty
                } else {
                    needsUpload = remoteIDs != mergedIDs || remoteSavedAt != mergedSavedAt || remoteDeleted != mergedDeleted
                }

                if needsUpload, let data = Self.encodeBookmarksSyncPayload(
                    entries: sortedEntries,
                    deleted: mergedDeleted,
                    updatedAt: now
                ) {
                    try await bsky.saveBookmarksRecord(data, updatedAt: Date())
                }

                let syncedAt = Date()
                bookmarksLastSynced = syncedAt
                bookmarksSyncError = nil
                UserDefaults.standard.set(syncedAt.timeIntervalSince1970, forKey: "bookmarks.lastSynced")
            } catch {
                if !silent {
                    bookmarksSyncError = error.localizedDescription
                }
            }
            if !bookmarksSyncNeedsFollowUp { break }
        }
    }

    private static func encodeBookmarksSyncPayload(
        entries: [BookmarksSyncPayload.Entry],
        deleted: [String: Int64],
        updatedAt: Int64
    ) -> Data? {
        let encoder = JSONEncoder()
        var slice = Array(entries.prefix(250))
        while true {
            let payload = BookmarksSyncPayload(version: 1, updatedAt: updatedAt, entries: slice, deleted: deleted)
            guard let data = try? encoder.encode(payload) else { return nil }
            if data.count <= 450_000 || slice.count <= 10 {
                return data
            }
            slice = Array(slice.prefix(max(10, (slice.count * 3) / 4)))
        }
    }

    private static func readBookmarkTimestamps(_ key: String) -> [String: Int64] {
        guard let d = UserDefaults.standard.data(forKey: key),
              let map = try? JSONDecoder().decode([String: Int64].self, from: d) else { return [:] }
        return map
    }

    private static func writeBookmarkTimestamps(_ map: [String: Int64], key: String) {
        if let d = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(d, forKey: key)
        }
    }

    private static func bookmarksURL() -> URL? {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        return dir.appendingPathComponent("bookmarks.json")
    }

    private static func readBookmarks() -> [Post] {
        guard let u = bookmarksURL(), let d = try? Data(contentsOf: u),
              let posts = try? JSONDecoder().decode([Post].self, from: d) else { return [] }
        return posts
    }

    private static func writeBookmarks(_ posts: [Post]) {
        guard let u = bookmarksURL() else { return }
        let snapshot = posts
        Task.detached(priority: .utility) {
            guard let d = try? JSONEncoder().encode(snapshot) else { return }
            try? d.write(to: u, options: .atomic)
        }
    }

    func loadThread(_ post: Post) async {
        recordThreadAccess(post.id)
        let key = "thread:\(post.id)"
        let pKey = "parents:\(post.id)"
        var s = states[key] ?? State()
        if post.network == .x && post.replyCount == 0 && !post.isReply {
            var ps = State()
            ps.loadedOnce = true
            states[pKey] = ps
            s.posts = []
            s.error = nil
            s.loadedOnce = true
            s.loading = false
            states[key] = s
            return
        }
        s.loading = true
        states[key] = s
        do {
            let parents: [Post]
            let replies: [Post]
            if post.network == .bluesky {
                let res = try await bsky.threadWithParents(uri: post.id)
                if let focal = res.focal {
                    mutate(post.id) { p in
                        p.replyCount = focal.replyCount
                        p.repostCount = focal.repostCount
                        p.likeCount = focal.likeCount
                        p.liked = focal.liked
                        p.reposted = focal.reposted
                        p.likeRecord = focal.likeRecord
                        p.repostRecord = focal.repostRecord
                        if p.images.isEmpty { p.images = focal.images }
                        if p.videos.isEmpty { p.videos = focal.videos }
                        if p.linkPreview == nil { p.linkPreview = focal.linkPreview }
                    }
                }
                parents = Self.unique(res.parents)
                replies = Self.unique(res.replies)
            } else {
                guard let url = post.url else { throw XError.badResponse }
                let res = try await xActions.thread(statusURL: url)
                parents = Self.unique(res.parents)
                replies = Self.unique(res.replies)
            }
            var ps = State()
            ps.posts = parents
            ps.loadedOnce = true
            states[pKey] = ps

            s.posts = replies
            s.error = nil
            registerQuotes(parents + replies)
        } catch is CancellationError {
            s.loading = false
            states[key] = s
            return
        } catch {
            s.error = error.localizedDescription
        }
        s.loading = false
        s.loadedOnce = true
        states[key] = s
    }

    // MARK: Actions

    private func haptic() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }

    func toggleLike(_ p: Post) async {
        guard pendingLikeIDs.insert(p.id).inserted else { return }
        defer { pendingLikeIDs.remove(p.id) }
        let cur = post(id: p.id) ?? p
        let on = !cur.liked
        haptic()
        mutate(p.id) { $0.liked = on; $0.likeCount = max(0, $0.likeCount + (on ? 1 : -1)) }
        do {
            switch cur.network {
            case .bluesky:
                if on {
                    guard let cid = cur.cid else { throw BskyError.badResponse }
                    let rec = try await bsky.like(uri: cur.id, cid: cid)
                    mutate(p.id) { $0.likeRecord = rec }
                } else if let rec = post(id: p.id)?.likeRecord ?? cur.likeRecord {
                    try await bsky.unlike(recordURI: rec)
                    mutate(p.id) { $0.likeRecord = nil }
                }
            case .x:
                try await xActions.run(.like(on), statusURL: cur.url)
            }
        } catch {
            mutate(p.id) { $0.liked = !on; $0.likeCount = max(0, $0.likeCount + (on ? -1 : 1)) }
            toast = "Couldn't \(on ? "like" : "unlike"): \(error.localizedDescription)"
        }
    }

    func toggleRepost(_ p: Post) async {
        guard pendingRepostIDs.insert(p.id).inserted else { return }
        defer { pendingRepostIDs.remove(p.id) }
        let cur = post(id: p.id) ?? p
        let on = !cur.reposted
        haptic()
        mutate(p.id) { $0.reposted = on; $0.repostCount = max(0, $0.repostCount + (on ? 1 : -1)) }
        do {
            switch cur.network {
            case .bluesky:
                if on {
                    guard let cid = cur.cid else { throw BskyError.badResponse }
                    let rec = try await bsky.repost(uri: cur.id, cid: cid)
                    mutate(p.id) { $0.repostRecord = rec }
                } else if let rec = post(id: p.id)?.repostRecord ?? cur.repostRecord {
                    try await bsky.unrepost(recordURI: rec)
                    mutate(p.id) { $0.repostRecord = nil }
                }
            case .x:
                try await xActions.run(.repost(on), statusURL: cur.url)
            }
        } catch {
            mutate(p.id) { $0.reposted = !on; $0.repostCount = max(0, $0.repostCount + (on ? -1 : 1)) }
            toast = "Couldn't \(on ? "repost" : "undo repost"): \(error.localizedDescription)"
        }
    }

    func reply(to p: Post, text: String, images: [BskyUploadImage] = []) async throws {
        let cur = post(id: p.id) ?? p
        switch cur.network {
        case .bluesky:
            guard let cid = cur.cid else { throw BskyError.badResponse }
            try await bsky.reply(text: text,
                                 parent: (cur.id, cid),
                                 root: (cur.rootURI ?? cur.id, cur.rootCID ?? cid),
                                 images: images)
        case .x:
            try await xActions.run(.reply(text), statusURL: cur.url)
        }
        mutate(p.id) { $0.replyCount += 1 }
        await loadThread(cur)
    }

    func createPost(text: String, toX: Bool, toBluesky: Bool, images: [BskyUploadImage] = [], quote: Post? = nil) async throws {
        var failures: [String] = []
        if toBluesky {
            let quoteRef: (uri: String, cid: String)? = {
                guard let q = quote, q.network == .bluesky, let cid = q.cid else { return nil }
                return (q.id, cid)
            }()
            do { try await bsky.createPost(text: text, images: images, quote: quoteRef) }
            catch { failures.append("Bluesky: \(error.localizedDescription)") }
        }
        if toX {
            do { try await xActions.run(.post(text), statusURL: nil) }
            catch { failures.append("Twitter: \(error.localizedDescription)") }
        }
        if !failures.isEmpty { throw AppError(message: failures.joined(separator: "\n")) }
    }

    private static func mergeProfile(_ incoming: UserProfile, fallback: UserProfile) -> UserProfile {
        UserProfile(
            id: incoming.id.isEmpty ? fallback.id : incoming.id,
            network: incoming.network,
            handle: incoming.handle.isEmpty ? fallback.handle : incoming.handle,
            name: (incoming.name.isEmpty || incoming.name.lowercased() == incoming.handle.lowercased())
                && !fallback.name.isEmpty ? fallback.name : incoming.name,
            avatarURL: incoming.avatarURL ?? fallback.avatarURL,
            bio: incoming.bio.isEmpty ? fallback.bio : incoming.bio,
            followersCount: incoming.followersCount ?? fallback.followersCount,
            followingCount: incoming.followingCount ?? fallback.followingCount,
            postsCount: incoming.postsCount ?? fallback.postsCount,
            bannerURL: incoming.bannerURL ?? fallback.bannerURL,
            verified: incoming.verified || fallback.verified,
            did: incoming.did ?? fallback.did,
            followingURI: incoming.followingURI ?? fallback.followingURI,
            followedBy: incoming.followedBy || fallback.followedBy
        )
    }

    func toggleFollow(_ profile: UserProfile) async {
        let pKey = Self.profileKey(for: profile)
        let cur = resolvedProfile(profile)
        let wasFollowing = cur.followingURI
        haptic()

        if profile.network == .x {
            guard xConnected else {
                toast = "Connect Twitter in Settings first"
                return
            }
            let wantFollow = (wasFollowing == nil)
            var optimistic = cur
            if wantFollow {
                optimistic.followingURI = "x:following"
                if let f = optimistic.followersCount { optimistic.followersCount = f + 1 }
            } else {
                optimistic.followingURI = nil
                if let f = optimistic.followersCount { optimistic.followersCount = max(0, f - 1) }
            }
            profiles[pKey] = optimistic
            profiles["x:\(cur.handle.lowercased())"] = optimistic

            let clean = cur.handle.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "@", with: "")
            guard let url = URL(string: "https://x.com/\(clean)") else { return }
            do {
                try await xActions.run(.follow(wantFollow), statusURL: url)
                toast = wantFollow ? "Following @\(cur.handle)" : "Unfollowed @\(cur.handle)"
            } catch {
                profiles[pKey] = cur
                profiles["x:\(cur.handle.lowercased())"] = cur
                toast = "Couldn't update follow: \(error.localizedDescription)"
            }
            return
        }

        guard profile.network == .bluesky, let did = profile.did, !did.isEmpty else { return }

        var optimistic = cur
        if wasFollowing != nil {
            optimistic.followingURI = nil
            if let f = optimistic.followersCount { optimistic.followersCount = max(0, f - 1) }
        } else {
            optimistic.followingURI = "pending"
            if let f = optimistic.followersCount { optimistic.followersCount = f + 1 }
        }
        profiles[pKey] = optimistic
        profiles["bluesky:\(cur.handle.lowercased())"] = optimistic

        do {
            if let recURI = wasFollowing {
                try await bsky.unfollow(recordURI: recURI)
                toast = "Unfollowed @\(cur.handle)"
            } else {
                let newURI = try await bsky.follow(did: did)
                var confirmed = optimistic
                confirmed.followingURI = newURI
                profiles[pKey] = confirmed
                profiles["bluesky:\(cur.handle.lowercased())"] = confirmed
                toast = "Following @\(cur.handle)"
            }
        } catch {
            profiles[pKey] = cur
            profiles["bluesky:\(cur.handle.lowercased())"] = cur
            toast = "Couldn't update follow: \(error.localizedDescription)"
        }
    }

    func isOwnBlueskyPost(_ post: Post) -> Bool {
        guard post.network == .bluesky else { return false }
        if let myDID = bskyDID, let aDID = post.authorDID, !myDID.isEmpty, myDID == aDID {
            return true
        }
        if let myHandle = bskyHandle, !myHandle.isEmpty, myHandle.lowercased() != "handle.invalid",
           post.authorHandle.lowercased() == myHandle.lowercased() {
            return true
        }
        return false
    }

    func deletePost(_ post: Post) async {
        guard post.network == .bluesky else { return }
        do {
            try await bsky.deletePost(uri: post.id)
            var next = states
            for (k, var st) in next {
                st.posts.removeAll { $0.id == post.id }
                next[k] = st
            }
            states = next
            combinedBufferB.removeAll { $0.id == post.id }
            combinedBufferX.removeAll { $0.id == post.id }
            if let idx = bookmarks.firstIndex(where: { $0.id == post.id }) {
                bookmarks.remove(at: idx)
                bookmarkedIDs.remove(post.id)
                bookmarkSavedAt.removeValue(forKey: post.id)
                bookmarkDeletedAt[post.id] = Self.nowMillis()
                Self.writeBookmarks(bookmarks)
                Self.writeBookmarkTimestamps(bookmarkSavedAt, key: "bookmarks.savedAt")
                Self.writeBookmarkTimestamps(bookmarkDeletedAt, key: "bookmarks.deletedAt")
                scheduleBookmarksSync()
            }
            Self.clearFeedDiskCaches()
            toast = "Post deleted"
        } catch {
            toast = "Couldn't delete post: \(error.localizedDescription)"
        }
    }

    // MARK: Accounts

    private static func clearFeedDiskCaches() {
        Task.detached(priority: .utility) {
            guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
                  let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for f in files where f.lastPathComponent.hasPrefix("feed-") && f.pathExtension == "json" {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    func connectX(_ creds: XCredentials) {
        Secrets.save(creds, key: XSession.key)
        xConnected = true
        states = [:]
        combinedBufferB = []
        combinedBufferX = []
    }

    func disconnectX() async {
        Secrets.clear(key: XSession.key)
        xConnected = false
        states = [:]
        combinedBufferB = []
        combinedBufferX = []
        recentThreadIDs = []
        recentProfileKeys = []
        Self.clearFeedDiskCaches()
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let mine = records.filter { $0.displayName.contains("x.com") || $0.displayName.contains("twitter.com") }
        await store.removeData(ofTypes: types, for: mine)
    }

    func loginBluesky(handle: String, password: String, config: FeedConfig) async throws {
        try await bsky.login(identifier: handle, password: password)
        bskyHandle = await bsky.handle
        bskyDID = await bsky.did
        states = [:]
        combinedBufferB = []
        combinedBufferX = []
        await refreshMyBlueskyAvatar()
        await fetchSavedFeeds(config)
        Task { [weak self] in
            await self?.syncBookmarks(silent: true)
        }
    }

    func logoutBluesky() async {
        bookmarksSyncTask?.cancel()
        bookmarksSyncTask = nil
        bookmarksSyncError = nil
        await bsky.logout()
        bskyHandle = nil
        bskyDID = nil
        bskyAvatarURL = nil
        UserDefaults.standard.removeObject(forKey: "bsky.avatarURL")
        states = [:]
        combinedBufferB = []
        combinedBufferX = []
        notifs = []
        notifError = nil
        searchSuggestions = []
        recentThreadIDs = []
        recentProfileKeys = []
        Self.clearFeedDiskCaches()
    }

    func applyRestoredAccounts(xCreds: XCredentials?, bskySession: BskySession?, bskyAvatarURL savedAvatar: String?) async {
        x.reset()
        if let xCreds {
            Secrets.save(xCreds, key: XSession.key)
            xConnected = true
            await XSession.ensureCookies(force: true)
        } else {
            Secrets.clear(key: XSession.key)
            xConnected = false
        }

        await bsky.restoreSession(bskySession)
        bskyHandle = bskySession?.handle
        bskyDID = bskySession?.did
        if let savedAvatar, let url = URL(string: savedAvatar) {
            bskyAvatarURL = url
            UserDefaults.standard.set(savedAvatar, forKey: "bsky.avatarURL")
        } else {
            bskyAvatarURL = nil
            UserDefaults.standard.removeObject(forKey: "bsky.avatarURL")
        }

        states = [:]
        combinedBufferB = []
        combinedBufferX = []
        notifs = []
        notifError = nil
        searchSuggestions = []
        recentThreadIDs = []
        recentProfileKeys = []
        Self.clearFeedDiskCaches()

        if bskyDID != nil || bskyHandle != nil {
            await refreshMyBlueskyAvatar()
            Task { [weak self] in
                await self?.syncBookmarks(silent: true)
            }
        }
    }

    @discardableResult
    func fetchSavedFeeds(_ config: FeedConfig) async -> Result<Int, Error> {
        do {
            let feeds = try await bsky.savedFeeds()
            config.mergeExtra(feeds)
            return .success(feeds.count)
        } catch {
            return .failure(error)
        }
    }

    func sendFeedFeedback(_ post: Post, more: Bool) async {
        if !more {
            // Persistently hide the post across refreshes and remove it from visible feeds immediately.
            Self.hidePostID(post.id)
            var next = states
            var changed = false
            for (key, var st) in next where key != "quoted" {
                let before = st.posts.count
                st.posts.removeAll { $0.id == post.id }
                if st.posts.count != before {
                    next[key] = st
                    changed = true
                }
            }
            if changed { states = next }
            combinedBufferB.removeAll { $0.id == post.id }
            combinedBufferX.removeAll { $0.id == post.id }
        }
        switch post.network {
        case .bluesky:
            do {
                try await bsky.sendInteraction(
                    postURI: post.id,
                    more: more,
                    feedContext: post.bskyFeedContext,
                    feedURI: post.bskyFeedURI
                )
                toast = more ? "Got it — showing more like this" : "Got it — showing less like this"
            } catch {
                toast = more ? "Feedback sent" : "Hidden from feed"
            }
        case .x:
            toast = more ? "Got it — showing more like this" : "Got it — showing less like this"
            if !more, let url = post.url {
                // Best-effort: click X's "Not interested in this post" menu item if X offers it.
                Task { [weak self] in
                    try? await self?.xActions.run(.notInterested, statusURL: url)
                }
            }
        }
    }
}
