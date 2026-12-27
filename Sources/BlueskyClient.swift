import Foundation

struct BskySession: Codable {
    var accessJwt: String
    var refreshJwt: String
    var did: String
    var handle: String
}

enum BskyError: Error, LocalizedError {
    case notLoggedIn, http(Int, String), badResponse

    var errorDescription: String? {
        switch self {
        case .notLoggedIn: return "Not signed in to Bluesky. Sign in from Settings (profile tab)."
        case .http(let c, let b): return "Bluesky error \(c): \(b.prefix(150))"
        case .badResponse: return "Unexpected response from Bluesky"
        }
    }
}

// MARK: - Wire types

struct BskyFeedResponse: Decodable {
    let feed: [BskyFeedItem]
    let cursor: String?
}

struct BskyFeedItem: Decodable {
    let post: BskyPost
    let reason: BskyReason?
    let feedContext: String?
}

struct BskyReason: Decodable {
    let by: BskyAuthor?
}

struct BskyAuthor: Decodable {
    let did: String?
    let handle: String
    let displayName: String?
    let avatar: String?
}

struct BskyRef: Decodable {
    let uri: String
    let cid: String
}

struct BskyReplyRef: Decodable {
    let root: BskyRef
    let parent: BskyRef
}

struct BskyByteSlice: Decodable {
    let byteStart: Int
    let byteEnd: Int
}

struct BskyFacetFeature: Decodable {
    let uri: String?
}

struct BskyFacet: Decodable {
    let index: BskyByteSlice?
    let features: [BskyFacetFeature]?
}

struct BskyRecord: Decodable {
    let text: String?
    let reply: BskyReplyRef?
    let facets: [BskyFacet]?
}

struct BskyImage: Decodable {
    let thumb: String?
    let fullsize: String?
    let aspectRatio: BskyRatio?
}

struct BskyRatio: Decodable {
    let width: Double
    let height: Double
}

struct BskyExternal: Decodable {
    let uri: String?
    let title: String?
    let description: String?
    let thumb: String?
}

final class BskyEmbed: Decodable {
    let images: [BskyImage]?
    let thumbnail: String?      // video poster
    let playlist: String?       // video HLS playlist
    let aspectRatio: BskyRatio? // video aspect ratio
    let external: BskyExternal? // link preview card
    let record: BskyRecordView? // quoted post (record / recordWithMedia)
    let media: BskyEmbed?       // recordWithMedia
}

final class BskyRecordView: Decodable {
    let uri: String?
    let cid: String?
    let indexedAt: String?
    let author: BskyAuthor?
    let text: String?
    let embeds: [BskyEmbed]?
    let record: BskyRecordView?
    enum K: String, CodingKey { case uri, cid, indexedAt, author, value, embeds, record }
    // Tolerant on purpose: quoted records can be posts, lists, feeds or blocked, and must never break a feed decode.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        uri = try? c.decode(String.self, forKey: .uri)
        cid = try? c.decode(String.self, forKey: .cid)
        indexedAt = try? c.decode(String.self, forKey: .indexedAt)
        author = try? c.decode(BskyAuthor.self, forKey: .author)
        if let rec = try? c.decode(BskyRecord.self, forKey: .value) {
            text = BlueskyClient.expandFacets(rec.text ?? "", facets: rec.facets)
        } else {
            text = nil
        }
        embeds = try? c.decode([BskyEmbed].self, forKey: .embeds)
        record = try? c.decode(BskyRecordView.self, forKey: .record)
    }
}

struct BskySearchResponse: Decodable {
    let posts: [BskyPost]
}

struct BskyActorViewer: Decodable {
    let following: String?
    let followedBy: String?
}

struct BskyActor: Decodable {
    let did: String
    let handle: String
    let displayName: String?
    let avatar: String?
    let description: String?
    let banner: String?
    let followersCount: Int?
    let followsCount: Int?
    let postsCount: Int?
    let viewer: BskyActorViewer?
}

struct BskyUploadImage {
    let jpegData: Data
    let alt: String
    let width: Int
    let height: Int
}

struct BskyConvo: Identifiable, Hashable {
    let id: String
    let peerDID: String
    let peerHandle: String
    let peerName: String
    let peerAvatar: URL?
    let lastText: String
    let lastDate: Date
    let unreadCount: Int
}

struct BskyChatMessage: Identifiable, Hashable {
    let id: String
    let senderDID: String
    let text: String
    let sentAt: Date
}

struct BskyActorsResponse: Decodable {
    let actors: [BskyActor]
}

struct BskyNotifResponse: Decodable {
    let notifications: [BskyNotif]
}

struct BskyNotifRecord: Decodable {
    let text: String?
}

struct BskyNotif: Decodable {
    let uri: String
    let author: BskyAuthor
    let reason: String
    let reasonSubject: String?
    let indexedAt: String
    let isRead: Bool?
    let record: BskyNotifRecord?
}

struct BskyViewer: Decodable {
    let like: String?
    let repost: String?
}

struct BskyPost: Decodable {
    let uri: String
    let cid: String
    let author: BskyAuthor
    let record: BskyRecord
    let embed: BskyEmbed?
    let replyCount: Int?
    let repostCount: Int?
    let likeCount: Int?
    let indexedAt: String
    let viewer: BskyViewer?
}

struct BskyThreadResponse: Decodable {
    let thread: BskyThreadNode
}

final class BskyThreadNode: Decodable {
    let post: BskyPost?
    let parent: BskyThreadNode?
    let replies: [BskyThreadNode]?
}

// MARK: - Client

actor BlueskyClient {
    private static let key = "bsky.session"
    private let base = "https://bsky.social/xrpc/"
    private var session: BskySession?

    init() {
        session = Secrets.load(BskySession.self, key: BlueskyClient.key)
    }

    var isLoggedIn: Bool { session != nil }
    var handle: String? { session?.handle }
    var did: String? { session?.did }

    func login(identifier: String, password: String) async throws {
        var id = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.hasPrefix("@") { id.removeFirst() }
        var req = URLRequest(url: URL(string: base + "com.atproto.server.createSession")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["identifier": id, "password": password])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw BskyError.http(code, String(decoding: data, as: UTF8.self)) }
        let s = try JSONDecoder().decode(BskySession.self, from: data)
        session = s
        Secrets.save(s, key: BlueskyClient.key)
    }

    func logout() {
        session = nil
        Secrets.clear(key: BlueskyClient.key)
    }

    func currentSession() -> BskySession? {
        session ?? Secrets.load(BskySession.self, key: BlueskyClient.key)
    }

    func restoreSession(_ s: BskySession?) {
        session = s
        if let s {
            Secrets.save(s, key: BlueskyClient.key)
        } else {
            Secrets.clear(key: BlueskyClient.key)
        }
    }

    // MARK: Reading

    func timeline(cursor: String?) async throws -> (posts: [Post], cursor: String?) {
        var q = [URLQueryItem(name: "limit", value: "40")]
        if let cursor { q.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try BlueskyClient.decodeFeed(try await get("app.bsky.feed.getTimeline", q))
    }

    func feed(uri: String, cursor: String?) async throws -> (posts: [Post], cursor: String?) {
        var q = [URLQueryItem(name: "feed", value: uri), URLQueryItem(name: "limit", value: "40")]
        if let cursor { q.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try BlueskyClient.decodeFeed(try await get("app.bsky.feed.getFeed", q), feedURI: uri)
    }

    func search(query: String, sort: String = "top") async throws -> [Post] {
        let data = try await get("app.bsky.feed.searchPosts", [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "sort", value: sort),
            URLQueryItem(name: "limit", value: "35"),
        ])
        let r = try JSONDecoder().decode(BskySearchResponse.self, from: data)
        return r.posts.map { BlueskyClient.map($0, repostedBy: nil) }
    }

    func searchActors(query: String) async throws -> [UserProfile] {
        var clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("@") { clean.removeFirst() }
        guard !clean.isEmpty else { return [] }
        let data = try await get("app.bsky.actor.searchActors", [
            URLQueryItem(name: "q", value: clean),
            URLQueryItem(name: "limit", value: "25"),
        ])
        let r = try JSONDecoder().decode(BskyActorsResponse.self, from: data)
        return r.actors.map(BlueskyClient.mapActor)
    }

    func searchActorsTypeahead(query: String) async throws -> [UserProfile] {
        var clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("@") { clean.removeFirst() }
        guard !clean.isEmpty else { return [] }
        let data = try await get("app.bsky.actor.searchActorsTypeahead", [
            URLQueryItem(name: "q", value: clean),
            URLQueryItem(name: "limit", value: "8"),
        ])
        let r = try JSONDecoder().decode(BskyActorsResponse.self, from: data)
        return r.actors.map(BlueskyClient.mapActor)
    }

    func profile(actor: String) async throws -> UserProfile {
        var clean = actor.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("@") { clean.removeFirst() }
        let data = try await get("app.bsky.actor.getProfile", [
            URLQueryItem(name: "actor", value: clean),
        ])
        let a = try JSONDecoder().decode(BskyActor.self, from: data)
        return BlueskyClient.mapActor(a)
    }

    func authorFeed(actor: String, cursor: String? = nil) async throws -> (posts: [Post], cursor: String?) {
        var clean = actor.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("@") { clean.removeFirst() }
        var q = [
            URLQueryItem(name: "actor", value: clean),
            URLQueryItem(name: "limit", value: "50"),
            URLQueryItem(name: "filter", value: "posts_no_replies"),
        ]
        if let cursor { q.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try BlueskyClient.decodeFeed(try await get("app.bsky.feed.getAuthorFeed", q))
    }

    func actorLikes(actor: String, cursor: String? = nil) async throws -> (posts: [Post], cursor: String?) {
        var clean = actor.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("@") { clean.removeFirst() }
        var q = [
            URLQueryItem(name: "actor", value: clean),
            URLQueryItem(name: "limit", value: "50"),
        ]
        if let cursor { q.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try BlueskyClient.decodeFeed(try await get("app.bsky.feed.getActorLikes", q))
    }

    func post(uri: String) async throws -> Post? {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let data = try await get("app.bsky.feed.getPosts", [
            URLQueryItem(name: "uris", value: trimmed),
        ])
        let r = try JSONDecoder().decode(BskySearchResponse.self, from: data)
        return r.posts.first.map { BlueskyClient.map($0, repostedBy: nil) }
    }

    func resolvePost(actor: String, rkey: String) async throws -> Post? {
        var cleanActor = actor.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanActor.hasPrefix("@") { cleanActor.removeFirst() }
        let cleanRkey = rkey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanActor.isEmpty, !cleanRkey.isEmpty else { return nil }
        let did: String
        if cleanActor.hasPrefix("did:") {
            did = cleanActor
        } else {
            let rdata = try await get("com.atproto.identity.resolveHandle", [
                URLQueryItem(name: "handle", value: cleanActor),
            ])
            guard let robj = try JSONSerialization.jsonObject(with: rdata) as? [String: Any],
                  let resolved = robj["did"] as? String, !resolved.isEmpty else { return nil }
            did = resolved
        }
        let uri = "at://\(did)/app.bsky.feed.post/\(cleanRkey)"
        return try await post(uri: uri)
    }

    func resolvePostURL(_ url: URL) async throws -> Post? {
        let raw = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("at://") {
            return try await post(uri: raw)
        }
        guard let host = url.host?.lowercased(), host.contains("bsky.app") else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4, parts[0] == "profile", parts[2] == "post" else { return nil }
        return try await resolvePost(actor: parts[1], rkey: parts[3])
    }

    private static let bookmarksCollection = "app.blitterski.bookmarks"
    private static let bookmarksRkey = "self"

    /// Saves an opaque bookmarks payload to the user's Bluesky ATProto repository.
    /// Uses a base64 string field with `validate: false` so floats/dates inside `Post` never fail DAG-CBOR validation.
    func saveBookmarksRecord(_ payload: Data, updatedAt: Date = Date()) async throws {
        guard let did = session?.did else { throw BskyError.notLoggedIn }
        let body: [String: Any] = [
            "repo": did,
            "collection": Self.bookmarksCollection,
            "rkey": Self.bookmarksRkey,
            "validate": false,
            "record": [
                "$type": Self.bookmarksCollection,
                "updatedAt": Self.formatDate(updatedAt),
                "payloadB64": payload.base64EncodedString(),
            ],
        ]
        _ = try await send("com.atproto.repo.putRecord", body)
    }

    /// Loads the user's synced bookmarks record from their Bluesky ATProto repository.
    /// Returns `nil` if no record exists yet (HTTP 400/404 / RecordNotFound).
    func loadBookmarksRecord() async throws -> (payload: Data, updatedAt: Date)? {
        guard let did = session?.did else { throw BskyError.notLoggedIn }
        do {
            let data = try await get("com.atproto.repo.getRecord", [
                URLQueryItem(name: "repo", value: did),
                URLQueryItem(name: "collection", value: Self.bookmarksCollection),
                URLQueryItem(name: "rkey", value: Self.bookmarksRkey),
            ])
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let value = obj["value"] as? [String: Any],
                  let b64 = value["payloadB64"] as? String,
                  let payload = Data(base64Encoded: b64) else { return nil }
            let updatedAt = (value["updatedAt"] as? String).map(Self.parseDate) ?? Date.distantPast
            return (payload, updatedAt)
        } catch let BskyError.http(code, body) where code == 400 || code == 404 || body.contains("RecordNotFound") || body.contains("Could not locate record") {
            return nil
        }
    }

    static func mapActor(_ a: BskyActor) -> UserProfile {
        let name = (a.displayName?.isEmpty == false) ? a.displayName! : a.handle
        return UserProfile(
            id: "bsky:\(a.did)",
            network: .bluesky,
            handle: a.handle,
            name: name,
            avatarURL: a.avatar.flatMap(URL.init(string:)),
            bio: a.description ?? "",
            followersCount: a.followersCount,
            followingCount: a.followsCount,
            postsCount: a.postsCount,
            bannerURL: a.banner.flatMap(URL.init(string:)),
            did: a.did,
            followingURI: a.viewer?.following,
            followedBy: a.viewer?.followedBy != nil
        )
    }

    /// Lightweight unread notification count for the Alerts tab badge.
    func unreadNotificationCount() async -> Int {
        guard isLoggedIn,
              let data = try? await get("app.bsky.notification.getUnreadCount", []),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let count = obj["count"] as? Int else { return 0 }
        return max(0, count)
    }

    /// Marks Bluesky notifications as seen on the server so `getUnreadCount` resets to 0 across sessions.
    func markNotificationsSeen(at date: Date = Date()) async {
        guard isLoggedIn else { return }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        _ = try? await send("app.bsky.notification.updateSeen", ["seenAt": iso.string(from: date)])
    }

    /// Lightweight notification list without hydrating referenced posts (ideal for background refresh).
    func listNotificationItems(limit: Int = 25) async throws -> [BskyNotif] {
        let data = try await get("app.bsky.notification.listNotifications", [
            URLQueryItem(name: "limit", value: String(limit)),
        ])
        return try JSONDecoder().decode(BskyNotifResponse.self, from: data).notifications
    }

    /// Recent notifications, plus the posts behind replies, mentions, quotes, subscribed posts, likes and reposts so they can be opened.
    func notifications() async throws -> (items: [BskyNotif], posts: [Post]) {
        let data = try await get("app.bsky.notification.listNotifications", [URLQueryItem(name: "limit", value: "40")])
        let items = try JSONDecoder().decode(BskyNotifResponse.self, from: data).notifications
        var seen = Set<String>()
        var uris: [String] = []
        for n in items {
            let target: String?
            if ["reply", "mention", "quote", "subscribed-post"].contains(n.reason) {
                target = n.uri
            } else if ["like", "repost", "like-via-repost", "repost-via-repost"].contains(n.reason) {
                target = n.reasonSubject
            } else if n.uri.contains("/app.bsky.feed.post/") {
                target = n.uri
            } else {
                target = nil
            }
            if let u = target, u.contains("/app.bsky.feed.post/"), seen.insert(u).inserted {
                uris.append(u)
            }
        }
        var posts: [Post] = []
        var offset = 0
        while offset < uris.count {
            let chunk = Array(uris[offset..<min(offset + 25, uris.count)])
            offset += 25
            let q = chunk.map { URLQueryItem(name: "uris", value: $0) }
            if let d = try? await get("app.bsky.feed.getPosts", q),
               let r = try? JSONDecoder().decode(BskySearchResponse.self, from: d) {
                posts += r.posts.map { BlueskyClient.map($0, repostedBy: nil) }
            }
        }
        return (items, posts)
    }

    /// Parents above a post (oldest first) and replies under it (flattened depth-first).
    func threadWithParents(uri: String) async throws -> (focal: Post?, parents: [Post], replies: [Post]) {
        let data = try await get("app.bsky.feed.getPostThread", [
            URLQueryItem(name: "uri", value: uri),
            URLQueryItem(name: "depth", value: "3"),
            URLQueryItem(name: "parentHeight", value: "10"),
        ])
        let r = try JSONDecoder().decode(BskyThreadResponse.self, from: data)
        let focal = r.thread.post.map { BlueskyClient.map($0, repostedBy: nil) }
        var parents: [Post] = []
        var cur = r.thread.parent
        var seenParents = Set<String>()
        while let node = cur {
            if let p = node.post, seenParents.insert(p.uri).inserted {
                parents.append(BlueskyClient.map(p, repostedBy: nil))
            }
            cur = node.parent
        }
        parents.reverse()

        var replies: [Post] = []
        func walk(_ nodes: [BskyThreadNode]?) {
            for n in nodes ?? [] {
                guard let p = n.post else { continue }
                replies.append(BlueskyClient.map(p, repostedBy: nil))
                walk(n.replies)
            }
        }
        walk(r.thread.replies)
        return (focal, parents, replies)
    }

    /// Replies under a post, flattened depth-first.
    func thread(uri: String) async throws -> [Post] {
        try await threadWithParents(uri: uri).replies
    }

    /// The user's saved/pinned custom feeds, so they can be added as tabs or Combined sources.
    /// Reads both v2 and v1 preferences, puts pinned feeds first, deduplicates URIs, and fetches
    /// all feeds in chunks of 25 so nothing gets silently cut off.
    func savedFeeds() async throws -> [FeedDef] {
        let prefs = try await get("app.bsky.actor.getPreferences", [])
        guard let root = try JSONSerialization.jsonObject(with: prefs) as? [String: Any],
              let arr = root["preferences"] as? [[String: Any]] else { return [] }

        var pinnedURIs: [String] = []
        var savedURIs: [String] = []

        for p in arr {
            let type = p["$type"] as? String
            if type == "app.bsky.actor.defs#savedFeedsPrefV2" {
                for it in (p["items"] as? [[String: Any]]) ?? [] where (it["type"] as? String) == "feed" {
                    guard let v = it["value"] as? String, !v.isEmpty else { continue }
                    if (it["pinned"] as? Bool) == true {
                        pinnedURIs.append(v)
                    } else {
                        savedURIs.append(v)
                    }
                }
            } else if type == "app.bsky.actor.defs#savedFeedsPref" {
                for v in (p["pinned"] as? [String]) ?? [] where v.contains("/app.bsky.feed.generator/") {
                    pinnedURIs.append(v)
                }
                for v in (p["saved"] as? [String]) ?? [] where v.contains("/app.bsky.feed.generator/") {
                    savedURIs.append(v)
                }
            }
        }

        var seen = Set<String>()
        var orderedURIs: [String] = []
        for u in pinnedURIs + savedURIs where seen.insert(u).inserted {
            orderedURIs.append(u)
        }
        guard !orderedURIs.isEmpty else { return [] }

        var byURI: [String: FeedDef] = [:]
        for start in stride(from: 0, to: orderedURIs.count, by: 25) {
            let chunk = Array(orderedURIs[start..<min(start + 25, orderedURIs.count)])
            let q = chunk.map { URLQueryItem(name: "feeds", value: $0) }
            if let data = try? await get("app.bsky.feed.getFeedGenerators", q),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let feeds = obj["feeds"] as? [[String: Any]] {
                for f in feeds {
                    if let def = Self.parseFeedGenerator(f) {
                        byURI[def.generatorURI ?? ""] = def
                    }
                }
            } else {
                // If a batch failed (e.g. one deleted feed), fetch individually so the rest still load.
                for u in chunk {
                    if let def = try? await fetchSingleFeedGenerator(uri: u) {
                        byURI[u] = def
                    }
                }
            }
        }
        return orderedURIs.compactMap { byURI[$0] }
    }

    /// Searches popular Bluesky custom feeds by name, or resolves a pasted `bsky.app` feed URL / `at://` URI.
    func searchFeedGenerators(query: String) async throws -> [FeedDef] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        // Direct at:// feed generator URI
        if trimmed.hasPrefix("at://") && trimmed.contains("/app.bsky.feed.generator/") {
            if let def = try? await fetchSingleFeedGenerator(uri: trimmed) {
                return [def]
            }
        }

        // Direct bsky.app feed URL: https://bsky.app/profile/<handleOrDid>/feed/<rkey>
        if let url = URL(string: trimmed),
           let host = url.host?.lowercased(), host.contains("bsky.app") {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 4, parts[0] == "profile", parts[2] == "feed" {
                let actor = parts[1]
                let rkey = parts[3]
                let did: String
                if actor.hasPrefix("did:") {
                    did = actor
                } else {
                    let rdata = try await get("com.atproto.identity.resolveHandle", [
                        URLQueryItem(name: "handle", value: actor)
                    ])
                    guard let robj = try JSONSerialization.jsonObject(with: rdata) as? [String: Any],
                          let resolved = robj["did"] as? String else { return [] }
                    did = resolved
                }
                let uri = "at://\(did)/app.bsky.feed.generator/\(rkey)"
                if let def = try? await fetchSingleFeedGenerator(uri: uri) {
                    return [def]
                }
            }
        }

        var params = [URLQueryItem(name: "limit", value: "25")]
        if !trimmed.isEmpty {
            params.append(URLQueryItem(name: "query", value: trimmed))
        }
        let data = try await get("app.bsky.unspecced.getPopularFeedGenerators", params)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feeds = obj["feeds"] as? [[String: Any]] else { return [] }
        return feeds.compactMap(Self.parseFeedGenerator)
    }

    private func fetchSingleFeedGenerator(uri: String) async throws -> FeedDef? {
        let data = try await get("app.bsky.feed.getFeedGenerator", [
            URLQueryItem(name: "feed", value: uri)
        ])
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let view = obj["view"] as? [String: Any] else { return nil }
        return Self.parseFeedGenerator(view)
    }

    private static func parseFeedGenerator(_ f: [String: Any]) -> FeedDef? {
        guard let uri = f["uri"] as? String, let name = f["displayName"] as? String else { return nil }
        let creator = (f["creator"] as? [String: Any])?["handle"] as? String
        return FeedDef(id: "bsky:\(uri)", title: "Bluesky: \(name)", kind: .bskyGenerator, generatorURI: uri, creatorHandle: creator)
    }

    // MARK: Writing

    func like(uri: String, cid: String) async throws -> String {
        try await createRecord("app.bsky.feed.like", [
            "$type": "app.bsky.feed.like",
            "subject": ["uri": uri, "cid": cid],
            "createdAt": Self.now(),
        ])
    }

    func unlike(recordURI: String) async throws {
        try await deleteRecord("app.bsky.feed.like", recordURI)
    }

    func repost(uri: String, cid: String) async throws -> String {
        try await createRecord("app.bsky.feed.repost", [
            "$type": "app.bsky.feed.repost",
            "subject": ["uri": uri, "cid": cid],
            "createdAt": Self.now(),
        ])
    }

    func unrepost(recordURI: String) async throws {
        try await deleteRecord("app.bsky.feed.repost", recordURI)
    }

    func follow(did: String) async throws -> String {
        try await createRecord("app.bsky.graph.follow", [
            "$type": "app.bsky.graph.follow",
            "subject": did,
            "createdAt": Self.now(),
        ])
    }

    func unfollow(recordURI: String) async throws {
        try await deleteRecord("app.bsky.graph.follow", recordURI)
    }

    func deletePost(uri: String) async throws {
        try await deleteRecord("app.bsky.feed.post", uri)
    }

    func uploadBlob(jpegData: Data) async throws -> [String: Any] {
        for attempt in 0..<2 {
            guard let s = session else { throw BskyError.notLoggedIn }
            var req = URLRequest(url: URL(string: base + "com.atproto.repo.uploadBlob")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 30
            req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(s.accessJwt)", forHTTPHeaderField: "Authorization")
            req.httpBody = jpegData
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let blob = obj["blob"] as? [String: Any] else { throw BskyError.badResponse }
                return blob
            }
            let body = String(decoding: data, as: UTF8.self)
            if attempt == 0, body.contains("ExpiredToken") {
                try await refresh()
                continue
            }
            throw BskyError.http(code, body)
        }
        throw BskyError.badResponse
    }

    private func buildEmbed(images: [BskyUploadImage], quote: (uri: String, cid: String)?) async throws -> [String: Any]? {
        var uploadedImages: [[String: Any]] = []
        for img in images.prefix(4) {
            let blob = try await uploadBlob(jpegData: img.jpegData)
            var entry: [String: Any] = [
                "alt": img.alt,
                "image": blob,
            ]
            if img.width > 0 && img.height > 0 {
                entry["aspectRatio"] = ["width": img.width, "height": img.height]
            }
            uploadedImages.append(entry)
        }
        let imagesEmbed: [String: Any]? = uploadedImages.isEmpty ? nil : [
            "$type": "app.bsky.embed.images",
            "images": uploadedImages,
        ]
        let recordEmbed: [String: Any]? = quote.map { q in
            [
                "$type": "app.bsky.embed.record",
                "record": ["uri": q.uri, "cid": q.cid],
            ]
        }
        if let imagesEmbed, let recordEmbed {
            return [
                "$type": "app.bsky.embed.recordWithMedia",
                "record": recordEmbed,
                "media": imagesEmbed,
            ]
        }
        return imagesEmbed ?? recordEmbed
    }

    func createPost(text: String, images: [BskyUploadImage] = [], quote: (uri: String, cid: String)? = nil) async throws {
        var rec: [String: Any] = [
            "$type": "app.bsky.feed.post",
            "text": text,
            "createdAt": Self.now(),
        ]
        let facets = Self.detectLinkFacets(in: text)
        if !facets.isEmpty { rec["facets"] = facets }
        if let embed = try await buildEmbed(images: images, quote: quote) {
            rec["embed"] = embed
        }
        _ = try await createRecord("app.bsky.feed.post", rec)
    }

    func reply(text: String, parent: (uri: String, cid: String), root: (uri: String, cid: String), images: [BskyUploadImage] = []) async throws {
        var rec: [String: Any] = [
            "$type": "app.bsky.feed.post",
            "text": text,
            "createdAt": Self.now(),
            "reply": [
                "root": ["uri": root.uri, "cid": root.cid],
                "parent": ["uri": parent.uri, "cid": parent.cid],
            ],
        ]
        let facets = Self.detectLinkFacets(in: text)
        if !facets.isEmpty { rec["facets"] = facets }
        if let embed = try await buildEmbed(images: images, quote: nil) {
            rec["embed"] = embed
        }
        _ = try await createRecord("app.bsky.feed.post", rec)
    }

    // MARK: Direct Messages (AT Protocol Chat Proxy)

    private static let chatProxy = "did:web:api.bsky.chat#bsky_chat"

    func listConvos() async throws -> [BskyConvo] {
        let myDID = session?.did ?? ""
        let data = try await get("chat.bsky.convo.listConvos", [URLQueryItem(name: "limit", value: "30")], proxy: Self.chatProxy)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let convos = obj["convos"] as? [[String: Any]] else { return [] }
        return convos.compactMap { c -> BskyConvo? in
            guard let id = c["id"] as? String else { return nil }
            let members = (c["members"] as? [[String: Any]]) ?? []
            let peer = members.first(where: { ($0["did"] as? String) != myDID }) ?? members.first
            let peerDID = peer?["did"] as? String ?? ""
            let peerHandle = peer?["handle"] as? String ?? "unknown"
            let rawName = peer?["displayName"] as? String
            let peerName = (rawName?.isEmpty == false) ? rawName! : peerHandle
            let peerAvatar = (peer?["avatar"] as? String).flatMap(URL.init(string:))
            let last = c["lastMessage"] as? [String: Any]
            let lastText = (last?["text"] as? String) ?? ""
            let lastDate = (last?["sentAt"] as? String).map(Self.parseDate) ?? Date.distantPast
            let unread = c["unreadCount"] as? Int ?? 0
            return BskyConvo(
                id: id, peerDID: peerDID, peerHandle: peerHandle, peerName: peerName,
                peerAvatar: peerAvatar, lastText: lastText, lastDate: lastDate, unreadCount: unread
            )
        }
    }

    func getMessages(convoId: String) async throws -> [BskyChatMessage] {
        let data = try await get("chat.bsky.convo.getMessages", [
            URLQueryItem(name: "convoId", value: convoId),
            URLQueryItem(name: "limit", value: "50"),
        ], proxy: Self.chatProxy)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msgs = obj["messages"] as? [[String: Any]] else { return [] }
        let mapped: [BskyChatMessage] = msgs.compactMap { m in
            guard let id = m["id"] as? String,
                  let text = m["text"] as? String else { return nil }
            let sender = (m["sender"] as? [String: Any])?["did"] as? String ?? ""
            let sentAt = (m["sentAt"] as? String).map(Self.parseDate) ?? Date()
            return BskyChatMessage(id: id, senderDID: sender, text: text, sentAt: sentAt)
        }
        return mapped.reversed()
    }

    func sendMessage(convoId: String, text: String) async throws -> BskyChatMessage {
        let data = try await send("chat.bsky.convo.sendMessage", [
            "convoId": convoId,
            "message": ["text": text],
        ], proxy: Self.chatProxy)
        if let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let id = m["id"] as? String {
            let sender = (m["sender"] as? [String: Any])?["did"] as? String ?? (session?.did ?? "")
            let sentAt = (m["sentAt"] as? String).map(Self.parseDate) ?? Date()
            return BskyChatMessage(id: id, senderDID: sender, text: text, sentAt: sentAt)
        }
        return BskyChatMessage(id: UUID().uuidString, senderDID: session?.did ?? "", text: text, sentAt: Date())
    }

    func markConvoRead(convoId: String) async {
        _ = try? await send("chat.bsky.convo.updateRead", ["convoId": convoId], proxy: Self.chatProxy)
    }

    private func createRecord(_ collection: String, _ record: [String: Any]) async throws -> String {
        guard let did = session?.did else { throw BskyError.notLoggedIn }
        let data = try await send("com.atproto.repo.createRecord",
                                  ["repo": did, "collection": collection, "record": record])
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uri = o["uri"] as? String else { throw BskyError.badResponse }
        return uri
    }

    private func deleteRecord(_ collection: String, _ recordURI: String) async throws {
        guard let did = session?.did else { throw BskyError.notLoggedIn }
        guard let rkey = recordURI.split(separator: "/").last.map(String.init) else { throw BskyError.badResponse }
        _ = try await send("com.atproto.repo.deleteRecord",
                           ["repo": did, "collection": collection, "rkey": rkey])
    }

    // MARK: Networking

    private func get(_ method: String, _ query: [URLQueryItem], proxy: String? = nil) async throws -> Data {
        for attempt in 0..<2 {
            guard let s = session else { throw BskyError.notLoggedIn }
            var comps = URLComponents(string: base + method)!
            if !query.isEmpty { comps.queryItems = query }
            var req = URLRequest(url: comps.url!)
            req.timeoutInterval = 20
            req.setValue("Bearer \(s.accessJwt)", forHTTPHeaderField: "Authorization")
            if let proxy {
                req.setValue(proxy, forHTTPHeaderField: "atproto-proxy")
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 { return data }
            let body = String(decoding: data, as: UTF8.self)
            if attempt == 0, body.contains("ExpiredToken") {
                try await refresh()
                continue
            }
            throw BskyError.http(code, body)
        }
        throw BskyError.badResponse
    }

    private var generatorServiceDIDs: [String: String] = [:]

    /// Sends "Show more like this" (`requestMore`) or "Show less like this" (`requestLess`)
    /// to Bluesky (routed via `atproto-proxy` to the feed generator when the post came from a custom feed).
    func sendInteraction(postURI: String, more: Bool, feedContext: String?, feedURI: String?) async throws {
        var item: [String: Any] = [
            "item": postURI,
            "event": more ? "app.bsky.feed.defs#requestMore" : "app.bsky.feed.defs#requestLess"
        ]
        if let feedContext, !feedContext.isEmpty {
            item["feedContext"] = feedContext
        }
        var proxyHeader: String? = nil
        if let feedURI, !feedURI.isEmpty {
            if let cached = generatorServiceDIDs[feedURI] {
                proxyHeader = "\(cached)#bsky_fg"
            } else if let data = try? await get("app.bsky.feed.getFeedGenerator", [URLQueryItem(name: "feed", value: feedURI)]),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let view = obj["view"] as? [String: Any],
                      let serviceDid = view["did"] as? String, !serviceDid.isEmpty {
                generatorServiceDIDs[feedURI] = serviceDid
                proxyHeader = "\(serviceDid)#bsky_fg"
            }
        }
        _ = try await send("app.bsky.feed.sendInteractions", ["interactions": [item]], proxy: proxyHeader)
    }

    private func send(_ method: String, _ body: [String: Any], proxy: String? = nil) async throws -> Data {
        for attempt in 0..<2 {
            guard let s = session else { throw BskyError.notLoggedIn }
            var req = URLRequest(url: URL(string: base + method)!)
            req.httpMethod = "POST"
            req.timeoutInterval = 20
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(s.accessJwt)", forHTTPHeaderField: "Authorization")
            if let proxy {
                req.setValue(proxy, forHTTPHeaderField: "atproto-proxy")
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 { return data }
            let text = String(decoding: data, as: UTF8.self)
            if attempt == 0, text.contains("ExpiredToken") {
                try await refresh()
                continue
            }
            throw BskyError.http(code, text)
        }
        throw BskyError.badResponse
    }

    private var refreshTask: Task<Void, Error>?

    private func refresh() async throws {
        if let existing = refreshTask {
            try await existing.value
            return
        }
        guard let s = session else { throw BskyError.notLoggedIn }
        let baseURL = base
        let task = Task<BskySession, Error> {
            var req = URLRequest(url: URL(string: baseURL + "com.atproto.server.refreshSession")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 20
            req.setValue("Bearer \(s.refreshJwt)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let fresh = try? JSONDecoder().decode(BskySession.self, from: data) else {
                throw BskyError.notLoggedIn
            }
            return fresh
        }
        let wrapped = Task<Void, Error> {
            let fresh = try await task.value
            self.setRefreshedSession(fresh)
        }
        refreshTask = wrapped
        defer { refreshTask = nil }
        do {
            try await wrapped.value
        } catch {
            logout()
            throw error
        }
    }

    private func setRefreshedSession(_ fresh: BskySession) {
        session = fresh
        Secrets.save(fresh, key: BlueskyClient.key)
    }

    // MARK: Mapping

    static func decodeFeed(_ data: Data, feedURI: String? = nil) throws -> (posts: [Post], cursor: String?) {
        let r = try JSONDecoder().decode(BskyFeedResponse.self, from: data)
        let posts = r.feed.map { item -> Post in
            let by = item.reason?.by
            return map(item.post,
                       repostedBy: by.map { $0.displayName ?? $0.handle },
                       feedContext: item.feedContext,
                       feedURI: feedURI)
        }
        return (posts, r.cursor)
    }

    static func map(_ p: BskyPost, repostedBy: String?, feedContext: String? = nil, feedURI: String? = nil) -> Post {
        let rkey = p.uri.split(separator: "/").last.map(String.init) ?? ""
        let name = (p.author.displayName?.isEmpty == false) ? p.author.displayName! : p.author.handle
        let fullText = expandFacets(p.record.text ?? "", facets: p.record.facets)
        let profileSlug = (p.author.handle.lowercased() == "handle.invalid") ? (p.author.did ?? p.author.handle) : p.author.handle
        return Post(id: p.uri, network: .bluesky,
                    authorHandle: p.author.handle, authorName: name,
                    avatarURL: p.author.avatar.flatMap(URL.init(string:)),
                    text: fullText, createdAt: parseDate(p.indexedAt),
                    replyCount: p.replyCount ?? 0, repostCount: p.repostCount ?? 0, likeCount: p.likeCount ?? 0,
                    images: imageURLs(p.embed), videos: videoList(p.embed), quote: quote(p.embed), imageRatio: ratio(p.embed),
                    repostedBy: repostedBy,
                    url: URL(string: "https://bsky.app/profile/\(profileSlug)/post/\(rkey)"),
                    liked: p.viewer?.like != nil,
                    reposted: p.viewer?.repost != nil,
                    cid: p.cid,
                    likeRecord: p.viewer?.like,
                    repostRecord: p.viewer?.repost,
                    rootURI: p.record.reply?.root.uri ?? p.uri,
                    rootCID: p.record.reply?.root.cid ?? p.cid,
                    isReply: p.record.reply != nil,
                    linkPreview: externalLink(p.embed),
                    bskyFeedContext: feedContext,
                    bskyFeedURI: feedURI,
                    authorDID: p.author.did,
                    replyParentID: p.record.reply?.parent.uri)
    }

    private static func externalLink(_ e: BskyEmbed?) -> LinkPreview? {
        guard let e else { return nil }
        if externalGif(e) != nil { return nil }
        if let ext = e.external, let uri = ext.uri, let url = URL(string: uri) {
            let title = (ext.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? (url.host ?? uri)
            return LinkPreview(url: url, title: title, description: ext.description ?? "",
                               thumb: ext.thumb.flatMap(URL.init(string:)))
        }
        return externalLink(e.media)
    }

    /// Parses Bluesky external GIF embeds (Tenor, Klipy, Giphy) into auto-playing, looping MP4 `PostVideo`s.
    private static func externalGif(_ e: BskyEmbed?) -> PostVideo? {
        guard let e else { return nil }
        if let ext = e.external, let uri = ext.uri, let url = URL(string: uri) {
            let poster = ext.thumb.flatMap(URL.init(string:))
            if let v = parseExternalGifURL(url, poster: poster) {
                return v
            }
        }
        return externalGif(e.media)
    }

    private static func parseExternalGifURL(_ url: URL, poster: URL?) -> PostVideo? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = comps.host?.lowercased() else { return nil }
        let query = Dictionary(
            (comps.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let v = item.value else { return nil }
                return (item.name, v)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let aspectRatio: CGFloat? = {
            guard let ws = query["ww"], let hs = query["hh"],
                  let w = Double(ws), let h = Double(hs), w > 0, h > 0 else { return nil }
            return CGFloat(w / h)
        }()

        // 1. Tenor (media.tenor.com / t.gifs.bsky.app)
        if host == "media.tenor.com" || host == "t.gifs.bsky.app" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 2 {
                let id = parts[0]
                let filename = parts[1]
                if id.contains("AAAAC") || id.contains("AAAAM") || id.contains("AAAP1") {
                    let mp4ID = id
                        .replacingOccurrences(of: "AAAAC", with: "AAAP1")
                        .replacingOccurrences(of: "AAAAM", with: "AAAP1")
                    let mp4File = filename
                        .replacingOccurrences(of: ".gif", with: ".mp4", options: .caseInsensitive)
                        .replacingOccurrences(of: ".webp", with: ".mp4", options: .caseInsensitive)
                    if let mp4URL = URL(string: "https://t.gifs.bsky.app/\(mp4ID)/\(mp4File)") {
                        return PostVideo(url: mp4URL, poster: poster, gif: true, aspectRatio: aspectRatio, downloadURL: mp4URL)
                    }
                }
            }
        }

        // 2. Klipy (static.klipy.com/ii/... / k.gifs.bsky.app/ii/...)
        if (host == "static.klipy.com" || host == "k.gifs.bsky.app"), url.path.hasPrefix("/ii/") {
            var parts = url.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if let mp4Slug = query["mp4"], !mp4Slug.isEmpty, !parts.isEmpty {
                parts[parts.count - 1] = "\(mp4Slug).mp4"
                let mp4Path = parts.joined(separator: "/")
                if let mp4URL = URL(string: "https://k.gifs.bsky.app\(mp4Path)") {
                    return PostVideo(url: mp4URL, poster: poster, gif: true, aspectRatio: aspectRatio, downloadURL: mp4URL)
                }
            } else if url.path.lowercased().hasSuffix(".mp4"),
                      let mp4URL = URL(string: "https://k.gifs.bsky.app\(url.path)") {
                return PostVideo(url: mp4URL, poster: poster, gif: true, aspectRatio: aspectRatio, downloadURL: mp4URL)
            }
        }

        // 3. Giphy (giphy.com/gifs/..., media*.giphy.com/media/..., i.giphy.com/...)
        if let gifId = extractGiphyID(host: host, pathComponents: url.pathComponents.filter { $0 != "/" }),
           let mp4URL = URL(string: "https://media.giphy.com/media/\(gifId)/giphy.mp4") {
            return PostVideo(url: mp4URL, poster: poster, gif: true, aspectRatio: aspectRatio, downloadURL: mp4URL)
        }

        return nil
    }

    private static func extractGiphyID(host: String, pathComponents parts: [String]) -> String? {
        if (host == "giphy.com" || host == "www.giphy.com"),
           parts.count >= 2, parts[0] == "gifs" {
            let id = parts[1].split(separator: "-").last.map(String.init) ?? ""
            return id.isEmpty ? nil : id
        }
        if host == "media.giphy.com" || (host.hasPrefix("media") && host.hasSuffix(".giphy.com")),
           parts.count >= 3, parts[0] == "media" {
            let last = parts.last?.lowercased() ?? ""
            if last.hasSuffix(".gif") || last.hasSuffix(".webp") || last.hasSuffix(".mp4") {
                let candidate = parts[parts.count - 2]
                return candidate.isEmpty ? nil : candidate
            }
        }
        if (host == "i.giphy.com" || host == "www.i.giphy.com"), !parts.isEmpty {
            let raw = (parts[0] == "media" && parts.count >= 2) ? parts[1] : parts[0]
            let id = raw.split(separator: ".").first.map(String.init) ?? ""
            return id.isEmpty ? nil : id
        }
        return nil
    }

    /// Replaces truncated link spans in Bluesky post text with their full facet URIs so links work when tapped.
    static func expandFacets(_ text: String, facets: [BskyFacet]?) -> String {
        guard let facets, !facets.isEmpty, !text.isEmpty else { return text }
        var utf8 = Array(text.utf8)
        let sorted = facets.sorted { ($0.index?.byteStart ?? 0) > ($1.index?.byteStart ?? 0) }
        for f in sorted {
            guard let idx = f.index,
                  let uri = f.features?.compactMap(\.uri).first,
                  !uri.isEmpty,
                  idx.byteStart >= 0, idx.byteEnd <= utf8.count, idx.byteStart < idx.byteEnd else { continue }
            utf8.replaceSubrange(idx.byteStart..<idx.byteEnd, with: uri.utf8)
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    /// Detects URLs in outgoing post text and encodes AT Protocol link facets with UTF-8 byte offsets.
    private static func detectLinkFacets(in text: String) -> [[String: Any]] {
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let matches = det.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        var out: [[String: Any]] = []
        for m in matches {
            guard let url = m.url,
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let range = Range(m.range, in: text) else { continue }
            let start = text[..<range.lowerBound].utf8.count
            let end = start + text[range].utf8.count
            out.append([
                "index": ["byteStart": start, "byteEnd": end],
                "features": [["$type": "app.bsky.richtext.facet#link", "uri": url.absoluteString]],
            ])
        }
        return out
    }

    private static func quote(_ e: BskyEmbed?) -> QuotedPost? {
        guard let r = e?.record else { return nil }
        let v = r.author == nil ? r.record : r
        guard let v, let a = v.author, let t = v.text else { return nil }
        let uri = v.uri ?? ""
        let rkey = uri.split(separator: "/").last.map(String.init) ?? ""
        let imgs = (v.embeds ?? []).flatMap { imageURLs($0) }
        let vids = (v.embeds ?? []).flatMap { videoList($0) }
        let profileSlug = (a.handle.lowercased() == "handle.invalid") ? (a.did ?? a.handle) : a.handle
        return QuotedPost(name: (a.displayName?.isEmpty == false) ? a.displayName! : a.handle,
                          handle: a.handle, avatar: a.avatar.flatMap(URL.init(string:)), text: t,
                          id: uri, network: .bluesky, date: v.indexedAt.map(parseDate) ?? Date(),
                          images: imgs, videos: vids,
                          url: URL(string: "https://bsky.app/profile/\(profileSlug)/post/\(rkey)"), cid: v.cid,
                          authorDID: a.did)
    }

    private static func ratio(_ e: BskyEmbed?) -> CGFloat? {
        guard let e else { return nil }
        if let r = e.images?.first?.aspectRatio, r.height > 0 { return CGFloat(r.width / r.height) }
        return ratio(e.media)
    }

    private static func videoList(_ e: BskyEmbed?) -> [PostVideo] {
        guard let e else { return [] }
        if let p = e.playlist, let u = URL(string: p) {
            let ar = e.aspectRatio.flatMap { $0.height > 0 ? CGFloat($0.width / $0.height) : nil }
            return [PostVideo(url: u, poster: e.thumbnail.flatMap(URL.init(string:)), aspectRatio: ar)]
        }
        if let gif = externalGif(e) {
            return [gif]
        }
        return videoList(e.media)
    }

    private static func imageURLs(_ e: BskyEmbed?) -> [URL] {
        guard let e else { return [] }
        var out = (e.images ?? []).compactMap { ($0.thumb ?? $0.fullsize).flatMap(URL.init(string:)) }
        if e.playlist == nil, let t = e.thumbnail, let u = URL(string: t) { out.append(u) }
        if out.isEmpty, let m = e.media { out = imageURLs(m) }
        return out
    }

    private static let isoLock = NSLock()
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseDate(_ s: String) -> Date {
        isoLock.lock()
        defer { isoLock.unlock() }
        if let d = isoFractional.date(from: s) { return d }
        return isoBasic.date(from: s) ?? Date()
    }

    private static func now() -> String {
        formatDate(Date())
    }

    private static func formatDate(_ date: Date) -> String {
        isoLock.lock()
        defer { isoLock.unlock() }
        return isoFractional.string(from: date)
    }
}
