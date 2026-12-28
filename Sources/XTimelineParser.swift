import Foundation

enum XError: Error, LocalizedError {
    case badResponse, timeout, notLoggedIn, actionFailed(String), detail(String)

    var errorDescription: String? {
        switch self {
        case .actionFailed(let why): return "Twitter action failed (\(why))"
        case .badResponse: return "Unexpected response from Twitter"
        case .timeout: return "Timed out waiting for Twitter. Try again."
        case .notLoggedIn: return "Not signed in to Twitter. Connect it in Settings (profile tab)."
        case .detail(let msg): return msg
        }
    }
}

/// Turns X's private GraphQL timeline JSON into `Post`s.
enum XTimelineParser {
    static func parse(_ data: Data) throws -> [Post] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw XError.badResponse
        }
        let instructions = (dig(root, ["data", "home", "home_timeline_urt", "instructions"]) as? [[String: Any]])
            ?? findInstructions(in: root)
        var posts: [Post] = []
        var seen = Set<String>()

        func collect(_ container: [String: Any], entryId: String?) {
            if isPromoted(container, entryId: entryId) { return }
            guard var r = dig(container, ["itemContent", "tweet_results", "result"]) as? [String: Any],
                  !hasPromotedMetadata(r) else { return }
            if let inner = r["tweet"] as? [String: Any] { r = inner } // TweetWithVisibilityResults
            guard !hasPromotedMetadata(r), let p = post(from: r), seen.insert(p.id).inserted else { return }
            posts.append(p)
        }

        for ins in instructions {
            if let entry = ins["entry"] as? [String: Any],
               let entryId = entry["entryId"] as? String,
               entryId.hasPrefix("tweet-"),
               let content = entry["content"] as? [String: Any] {
                collect(content, entryId: entryId)
            }
            for e in (ins["entries"] as? [[String: Any]]) ?? [] {
                // Only plain tweets: skips cursors, promoted items, who-to-follow, and home-conversation reply modules.
                let entryId = e["entryId"] as? String ?? ""
                guard entryId.hasPrefix("tweet-"),
                      let content = e["content"] as? [String: Any] else { continue }
                collect(content, entryId: entryId)
            }
        }

        // Fallback: only if X ever stops using tweet-* entryIds altogether.
        if posts.isEmpty {
            collectTweetsRecursively(in: root, into: &posts, seen: &seen)
        }

        if posts.isEmpty, let errors = root["errors"] as? [[String: Any]], !errors.isEmpty {
            let authCodes: Set<Int> = [32, 64, 239, 326]
            let isAuth = errors.contains { err in
                if let code = intVal(err["code"]), authCodes.contains(code) { return true }
                let msg = (err["message"] as? String ?? "").lowercased()
                return msg.contains("authenticate") || msg.contains("unauthorized") || msg.contains("login")
            }
            if isAuth { throw XError.notLoggedIn }
        }

        return posts
    }

    private static func collectTweetsRecursively(in obj: Any, into posts: inout [Post], seen: inout Set<String>) {
        if let arr = obj as? [Any] {
            for item in arr { collectTweetsRecursively(in: item, into: &posts, seen: &seen) }
            return
        }
        guard let dict = obj as? [String: Any] else { return }
        if isPromoted(dict, entryId: dict["entryId"] as? String) { return }
        if let tr = dict["tweet_results"] as? [String: Any],
           var r = tr["result"] as? [String: Any],
           !hasPromotedMetadata(r) {
            if let inner = r["tweet"] as? [String: Any] { r = inner }
            if !hasPromotedMetadata(r), let p = post(from: r), seen.insert(p.id).inserted {
                posts.append(p)
            }
            return
        }
        for (k, v) in dict {
            if k == "quoted_status_result" || k == "quoted_status_results"
                || k == "retweeted_status_result" || k == "retweeted_status_results" { continue }
            collectTweetsRecursively(in: v, into: &posts, seen: &seen)
        }
    }

    /// Compact summary of a timeline JSON payload for diagnostics when 0 posts parse.
    static func diagnose(_ data: Data) -> String {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return "non-json(\(data.count)B)"
        }
        func firstTweetResult(in obj: Any) -> [String: Any]? {
            if let arr = obj as? [Any] {
                for item in arr { if let f = firstTweetResult(in: item) { return f } }
                return nil
            }
            guard let dict = obj as? [String: Any] else { return nil }
            if isPromoted(dict, entryId: dict["entryId"] as? String) { return nil }
            if let tr = dict["tweet_results"] as? [String: Any],
               var r = tr["result"] as? [String: Any],
               !hasPromotedMetadata(r) {
                if let inner = r["tweet"] as? [String: Any] { r = inner }
                return r
            }
            for (_, v) in dict {
                if let f = firstTweetResult(in: v) { return f }
            }
            return nil
        }
        if let sample = firstTweetResult(in: root) {
            let rKeys = sample.keys.sorted().joined(separator: ",")
            var subLines: [String] = ["r=[\(rKeys)]"]
            for k in sample.keys.sorted() {
                if let sub = sample[k] as? [String: Any], !sub.isEmpty {
                    let sk = sub.keys.sorted().prefix(16).joined(separator: ",")
                    subLines.append("r.\(k)=[\(sk)]")
                }
            }
            return subLines.prefix(8).joined(separator: "\n")
        }
        let topKeys = root.keys.sorted().prefix(4).joined(separator: ",")
        let ins = (dig(root, ["data", "home", "home_timeline_urt", "instructions"]) as? [[String: Any]])
            ?? findInstructions(in: root)
        let firstEntries = ins.first?["entries"] as? [[String: Any]] ?? []
        let firstID = (firstEntries.first?["entryId"] as? String) ?? "none"
        return "keys=[\(topKeys)] ins=\(ins.count) entries=\(firstEntries.count) first=\(firstID)"
    }

    /// Replies from a TweetDetail response (everything except the focal tweet itself).
    static func parseDetail(_ data: Data, excluding focalID: String) -> [Post] {
        parseThread(data, focalID: focalID).replies
    }

    /// Parents (above the focal tweet) and replies (below the focal tweet) from a TweetDetail response.
    static func parseThread(_ data: Data, focalID: String) -> (parents: [Post], replies: [Post]) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ([], []) }
        let instructions = (dig(root, ["data", "threaded_conversation_with_injections_v2", "instructions"]) as? [[String: Any]])
            ?? findInstructions(in: root)
        var parents: [Post] = []
        var replies: [Post] = []
        var seen = Set<String>([focalID])
        var sawFocal = false

        func extract(_ container: [String: Any], entryId: String?) -> Post? {
            if isPromoted(container, entryId: entryId) { return nil }
            guard var r = dig(container, ["itemContent", "tweet_results", "result"]) as? [String: Any] else { return nil }
            if hasPromotedMetadata(r) { return nil }
            if let inner = r["tweet"] as? [String: Any] { r = inner }
            if hasPromotedMetadata(r) { return nil }
            return post(from: r)
        }

        for ins in instructions {
            for e in (ins["entries"] as? [[String: Any]]) ?? [] {
                let id = e["entryId"] as? String ?? ""
                if id == "tweet-\(focalID)" {
                    sawFocal = true
                    continue
                }
                if id.lowercased().contains("promoted") { continue }
                if id.hasPrefix("tweet-"), let content = e["content"] as? [String: Any], let p = extract(content, entryId: id) {
                    if seen.insert(p.id).inserted {
                        if sawFocal { replies.append(p) } else { parents.append(p) }
                    }
                    continue
                }
                guard id.hasPrefix("conversationthread-") else { continue }
                sawFocal = true
                var prevInThreadID: String? = nil
                for it in (dig(e, ["content", "items"]) as? [[String: Any]]) ?? [] {
                    let itemID = it["entryId"] as? String
                    if isPromoted(it, entryId: itemID) { continue }
                    if let item = it["item"] as? [String: Any],
                       var p = extract(item, entryId: itemID),
                       seen.insert(p.id).inserted {
                        if p.replyParentID == nil, let prev = prevInThreadID {
                            p.replyParentID = prev
                        }
                        prevInThreadID = p.id
                        replies.append(p)
                    }
                }
            }
        }
        if parents.isEmpty && replies.isEmpty {
            collectTweetsRecursively(in: root, into: &replies, seen: &seen)
        }
        return (parents, replies)
    }

    /// Extracts the focal tweet matching `focalID` from a TweetDetail or TweetResultByRestId GraphQL response.
    static func parseFocalTweet(_ data: Data, focalID: String) -> Post? {
        guard !focalID.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }

        // 1. Direct TweetResultByRestId shape
        for path in [
            ["data", "tweetResult", "result"],
            ["data", "tweet_result", "result"],
            ["data", "tweet_results", "result"]
        ] {
            if var r = dig(root, path) as? [String: Any] {
                if let inner = r["tweet"] as? [String: Any] { r = inner }
                if let p = post(from: r), p.id == focalID { return p }
            }
        }

        // 2. TweetDetail instructions shape (`entryId == "tweet-\(focalID)"`)
        let instructions = (dig(root, ["data", "threaded_conversation_with_injections_v2", "instructions"]) as? [[String: Any]])
            ?? findInstructions(in: root)
        for ins in instructions {
            for e in (ins["entries"] as? [[String: Any]]) ?? [] {
                let id = e["entryId"] as? String ?? ""
                guard id == "tweet-\(focalID)",
                      let content = e["content"] as? [String: Any],
                      var r = dig(content, ["itemContent", "tweet_results", "result"]) as? [String: Any] else { continue }
                if let inner = r["tweet"] as? [String: Any] { r = inner }
                if let p = post(from: r) { return p }
            }
        }

        // 3. Fallback recursive scan for the matching tweet id
        var found: [Post] = []
        var seen = Set<String>()
        collectTweetsRecursively(in: root, into: &found, seen: &seen)
        return found.first { $0.id == focalID }
    }

    private static func hasPromotedMetadata(_ dict: [String: Any]) -> Bool {
        guard let val = dict["promotedMetadata"], !(val is NSNull) else { return false }
        if let d = val as? [String: Any], d.isEmpty { return false }
        return true
    }

    private static func isPromoted(_ container: [String: Any], entryId: String?) -> Bool {
        if let eid = entryId?.lowercased(), eid.contains("promoted") { return true }
        if hasPromotedMetadata(container) { return true }
        if let ic = container["itemContent"] as? [String: Any] {
            if hasPromotedMetadata(ic) { return true }
            if let dt = ic["tweetDisplayType"] as? String, dt.lowercased().contains("promoted") { return true }
            if let it = ic["itemType"] as? String, it.lowercased().contains("promoted") { return true }
        }
        if let cei = container["clientEventInfo"] as? [String: Any] {
            if let comp = cei["component"] as? String, comp.lowercased().contains("promoted") { return true }
            if let elem = cei["element"] as? String, elem.lowercased().contains("promoted") { return true }
            if let inj = dig(cei, ["details", "timelinesDetails", "injectionType"]) as? String,
               inj.lowercased().contains("promoted") { return true }
        }
        return false
    }

    /// Parses a SearchTimeline GraphQL response into matching posts and people (skipping promoted entries).
    static func parseSearch(_ data: Data) -> (posts: [Post], users: [UserProfile]) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ([], []) }
        let instructions = (dig(root, ["data", "search_by_raw_query", "search_timeline", "timeline", "instructions"]) as? [[String: Any]])
            ?? findInstructions(in: root)
        var posts: [Post] = []
        var users: [UserProfile] = []
        var seenPosts = Set<String>()
        var seenUsers = Set<String>()

        func collectFromContainer(_ container: [String: Any], entryId: String?) {
            if isPromoted(container, entryId: entryId) { return }
            if var r = dig(container, ["itemContent", "tweet_results", "result"]) as? [String: Any],
               !hasPromotedMetadata(r) {
                if let inner = r["tweet"] as? [String: Any] { r = inner }
                if !hasPromotedMetadata(r), let p = post(from: r), seenPosts.insert(p.id).inserted {
                    posts.append(p)
                }
            }
            if let ur = dig(container, ["itemContent", "user_results", "result"]) as? [String: Any],
               let u = user(from: ur), seenUsers.insert(u.id).inserted {
                users.append(u)
            }
        }

        for ins in instructions {
            if let entry = ins["entry"] as? [String: Any] {
                let eid = entry["entryId"] as? String
                if let content = entry["content"] as? [String: Any] {
                    collectFromContainer(content, entryId: eid)
                }
            }
            for e in (ins["entries"] as? [[String: Any]]) ?? [] {
                let eid = e["entryId"] as? String ?? ""
                if eid.lowercased().contains("promoted") { continue }
                if let content = e["content"] as? [String: Any] {
                    collectFromContainer(content, entryId: eid)
                    for it in (content["items"] as? [[String: Any]]) ?? [] {
                        let itemID = it["entryId"] as? String
                        if isPromoted(it, entryId: itemID) { continue }
                        if let item = it["item"] as? [String: Any] {
                            collectFromContainer(item, entryId: itemID)
                        }
                    }
                }
            }
        }
        if posts.isEmpty {
            collectTweetsRecursively(in: root, into: &posts, seen: &seenPosts)
        }
        return (posts, users)
    }

    /// Parses a UserTweets GraphQL response into posts (skipping promoted entries).
    static func parseUserTweets(_ data: Data) -> [Post] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let instructions =
            (dig(root, ["data", "user", "result", "timeline_v2", "timeline", "instructions"]) as? [[String: Any]])
            ?? (dig(root, ["data", "user", "result", "timeline", "timeline", "instructions"]) as? [[String: Any]])
            ?? (dig(root, ["data", "user", "result", "timeline", "instructions"]) as? [[String: Any]])
            ?? findInstructions(in: root)
        var posts: [Post] = []
        var seen = Set<String>()

        func collect(_ container: [String: Any], entryId: String?) {
            if isPromoted(container, entryId: entryId) { return }
            guard var r = dig(container, ["itemContent", "tweet_results", "result"]) as? [String: Any],
                  !hasPromotedMetadata(r) else { return }
            if let inner = r["tweet"] as? [String: Any] { r = inner }
            guard !hasPromotedMetadata(r), let p = post(from: r), seen.insert(p.id).inserted else { return }
            posts.append(p)
        }

        for ins in instructions {
            if let entry = ins["entry"] as? [String: Any],
               let content = entry["content"] as? [String: Any] {
                collect(content, entryId: entry["entryId"] as? String)
            }
            for e in (ins["entries"] as? [[String: Any]]) ?? [] {
                let eid = e["entryId"] as? String ?? ""
                if eid.lowercased().contains("promoted") { continue }
                if let content = e["content"] as? [String: Any] {
                    collect(content, entryId: eid)
                    for it in (content["items"] as? [[String: Any]]) ?? [] {
                        let itemID = it["entryId"] as? String
                        if isPromoted(it, entryId: itemID) { continue }
                        if let item = it["item"] as? [String: Any] {
                            collect(item, entryId: itemID)
                        }
                    }
                }
            }
        }
        if posts.isEmpty {
            collectTweetsRecursively(in: root, into: &posts, seen: &seen)
        }
        return posts
    }

    private static func findInstructions(in obj: Any) -> [[String: Any]] {
        guard let dict = obj as? [String: Any] else { return [] }
        if let ins = dict["instructions"] as? [[String: Any]], !ins.isEmpty { return ins }
        for v in dict.values {
            let found = findInstructions(in: v)
            if !found.isEmpty { return found }
        }
        return []
    }

    /// Parses a UserByScreenName (or any Relay profile) GraphQL response into a `UserProfile`.
    static func parseUserByScreenName(_ data: Data) -> UserProfile? {
        parseUserProfile(data, matchingHandle: nil)
    }

    static func parseUserProfile(_ data: Data, matchingHandle: String?) -> UserProfile? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let target = matchingHandle?.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "@", with: "").lowercased()
        if let res = (dig(root, ["data", "user", "result"]) as? [String: Any])
            ?? (dig(root, ["data", "user_result_by_screen_name", "result"]) as? [String: Any])
            ?? (dig(root, ["data", "user_by_screen_name", "result"]) as? [String: Any]),
           let u = user(from: res) {
            if target == nil || target!.isEmpty || u.handle.lowercased() == target {
                return u
            }
        }
        guard let target, !target.isEmpty else { return nil }
        var best: UserProfile?
        var bestScore = -1
        func score(_ u: UserProfile) -> Int {
            var s = 0
            if u.avatarURL != nil { s += 2 }
            if u.bannerURL != nil { s += 2 }
            if !u.bio.isEmpty { s += 2 }
            if u.followersCount != nil { s += 3 }
            if u.followingCount != nil { s += 1 }
            if u.postsCount != nil { s += 1 }
            return s
        }
        func scan(_ obj: Any, depth: Int) {
            guard depth < 14 else { return }
            if let arr = obj as? [Any] {
                for item in arr { scan(item, depth: depth + 1) }
                return
            }
            guard let dict = obj as? [String: Any] else { return }
            if let u = user(from: dict), u.handle.lowercased() == target {
                let sc = score(u)
                if sc > bestScore {
                    bestScore = sc
                    best = u
                }
            }
            for (k, v) in dict {
                let lk = k.lowercased()
                if lk == "viewer" || lk == "viewer_v2" || lk == "viewer_user" { continue }
                scan(v, depth: depth + 1)
            }
        }
        if let d = root["data"] { scan(d, depth: 0) }
        return best
    }

    private static let nonAvatarSubtreeKeys: Set<String> = [
        "timeline", "timeline_v2", "tweets", "tweet_results", "viewer", "viewer_v2",
        "viewer_user", "affiliates_highlighted_label", "highlighted_label",
        "user_results", "items", "entries", "instructions", "followers", "friends"
    ]

    private static func findURLString(
        in obj: Any,
        containing needle: String,
        excluding: String? = nil,
        ignoringKeys: Set<String> = [],
        maxDepth: Int = 6,
        depth: Int = 0
    ) -> String? {
        guard depth < maxDepth else { return nil }
        if let s = obj as? String {
            if s.hasPrefix("http"), s.contains(needle),
               excluding.map({ !s.contains($0) }) ?? true {
                return s
            }
            return nil
        }
        if let dict = obj as? [String: Any] {
            for (k, v) in dict {
                if ignoringKeys.contains(k.lowercased()) { continue }
                if let found = findURLString(in: v, containing: needle, excluding: excluding, ignoringKeys: ignoringKeys, maxDepth: maxDepth, depth: depth + 1) {
                    return found
                }
            }
        } else if let arr = obj as? [Any] {
            for item in arr {
                if let found = findURLString(in: item, containing: needle, excluding: excluding, ignoringKeys: ignoringKeys, maxDepth: maxDepth, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }

    private static func extractAvatarURL(from rawUser: [String: Any], size: String) -> String? {
        let u = (rawUser["user"] as? [String: Any]) ?? rawUser
        let legacy = u["legacy"] as? [String: Any] ?? [:]
        let raw = (dig(u, ["avatar", "image_url"]) as? String)
            ?? (dig(u, ["avatar", "url"]) as? String)
            ?? (legacy["profile_image_url_https"] as? String)
            ?? (u["profile_image_url_https"] as? String)
            ?? (dig(u, ["core", "profile_image_url_https"]) as? String)
            ?? (dig(u, ["profile_image", "image_url"]) as? String)
            ?? (dig(u, ["profile_image", "url"]) as? String)
            ?? findURLString(
                in: u,
                containing: "profile_images/",
                excluding: "profile_banners/",
                ignoringKeys: nonAvatarSubtreeKeys,
                maxDepth: 3
            )
        return raw?.replacingOccurrences(of: "_normal.", with: "_\(size).")
    }

    private static func intVal(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    static func user(from raw: [String: Any]) -> UserProfile? {
        let u = (raw["user"] as? [String: Any]) ?? raw
        let legacy = u["legacy"] as? [String: Any] ?? [:]
        let counts = (u["relationship_counts"] as? [String: Any])
            ?? (u["counts"] as? [String: Any])
            ?? (u["profile_counts"] as? [String: Any]) ?? [:]
        let handle = (dig(u, ["core", "screen_name"]) as? String)
            ?? (legacy["screen_name"] as? String)
            ?? (u["screen_name"] as? String) ?? ""
        guard !handle.isEmpty else { return nil }
        let name = (dig(u, ["core", "name"]) as? String)
            ?? (legacy["name"] as? String)
            ?? (u["name"] as? String) ?? handle
        let avatar = extractAvatarURL(from: u, size: "400x400")
        let rawBio = (dig(u, ["profile_bio", "description"]) as? String)
            ?? (legacy["description"] as? String)
            ?? (dig(u, ["details", "description"]) as? String)
            ?? (u["description"] as? String) ?? ""
        let bio = decodeEntities(rawBio)
        let id = (u["rest_id"] as? String) ?? handle.lowercased()
        let bannerStr = (legacy["profile_banner_url"] as? String)
            ?? (dig(u, ["banner", "image_url"]) as? String)
            ?? (dig(u, ["profile_banner", "url"]) as? String)
            ?? (u["profile_banner_url"] as? String)
            ?? findURLString(in: u, containing: "profile_banners/")
        let banner = bannerStr.flatMap(URL.init(string:))
        let followers = intVal(legacy["followers_count"])
            ?? intVal(legacy["normal_followers_count"])
            ?? intVal(counts["followers"])
            ?? intVal(counts["followers_count"])
            ?? intVal(u["followers_count"])
        let following = intVal(legacy["friends_count"])
            ?? intVal(legacy["following_count"])
            ?? intVal(counts["following"])
            ?? intVal(counts["friends_count"])
            ?? intVal(u["friends_count"])
        let posts = intVal(legacy["statuses_count"])
            ?? intVal(legacy["tweet_count"])
            ?? intVal(counts["statuses_count"])
            ?? intVal(counts["tweets"])
            ?? intVal(u["statuses_count"])
        let rel = u["relationship_perspectives"] as? [String: Any] ?? [:]
        let isFollowing = (rel["following"] as? Bool) ?? (legacy["following"] as? Bool) ?? (u["following"] as? Bool) ?? false
        let isFollowedBy = (rel["followed_by"] as? Bool) ?? (legacy["followed_by"] as? Bool) ?? (u["followed_by"] as? Bool) ?? false
        return UserProfile(
            id: "x:\(id)",
            network: .x,
            handle: handle,
            name: name,
            avatarURL: avatar.flatMap(URL.init(string:)),
            bio: bio,
            followersCount: followers,
            followingCount: following,
            postsCount: posts,
            bannerURL: banner,
            verified: (u["is_blue_verified"] as? Bool) ?? (legacy["verified"] as? Bool) ?? false,
            followingURI: isFollowing ? "x:following" : nil,
            followedBy: isFollowedBy
        )
    }

    static func post(from raw: [String: Any]) -> Post? {
        var r = (raw["tweet"] as? [String: Any]) ?? raw
        var repostedBy: String?
        // Retweets: show the original, remember who reposted (supports both legacy singular & Relay plural).
        if let rt = (dig(r, ["legacy", "retweeted_status_result", "result"]) as? [String: Any])
            ?? (dig(r, ["legacy", "retweeted_status_results", "result"]) as? [String: Any])
            ?? (dig(r, ["retweeted_status_result", "result"]) as? [String: Any])
            ?? (dig(r, ["retweeted_status_results", "result"]) as? [String: Any]) {
            repostedBy = displayName(of: r)
            r = (rt["tweet"] as? [String: Any]) ?? rt
        }
        let legacy = (r["legacy"] as? [String: Any]) ?? [:]
        let details = (r["details"] as? [String: Any]) ?? [:]
        let counts = (r["counts"] as? [String: Any]) ?? [:]
        let perspective = (r["perspective"] as? [String: Any]) ?? [:]

        guard let id = (r["rest_id"] as? String) ?? (legacy["id_str"] as? String) ?? (r["id_str"] as? String),
              !id.isEmpty else { return nil }

        let rawUser = (dig(r, ["core", "user_results", "result"]) as? [String: Any])
            ?? (dig(r, ["user_results", "result"]) as? [String: Any]) ?? [:]
        let user = (rawUser["user"] as? [String: Any]) ?? rawUser
        let ulegacy = user["legacy"] as? [String: Any] ?? [:]
        let handle = (dig(user, ["core", "screen_name"]) as? String)
            ?? (ulegacy["screen_name"] as? String)
            ?? (user["screen_name"] as? String) ?? "unknown"
        let name = (dig(user, ["core", "name"]) as? String)
            ?? (ulegacy["name"] as? String)
            ?? (user["name"] as? String) ?? handle
        let avatar = extractAvatarURL(from: user, size: "bigger")

        // Text: long-form note if present, then Relay details.full_text or legacy.full_text.
        let note = dig(r, ["note_tweet", "note_tweet_results", "result"]) as? [String: Any]
        var text = (note?["text"] as? String)
            ?? (details["full_text"] as? String)
            ?? (legacy["full_text"] as? String)
            ?? (legacy["text"] as? String)
            ?? (r["full_text"] as? String)
            ?? (r["text"] as? String)
            ?? (dig(r, ["article", "article_results", "result", "title"]) as? String)
            ?? ""
        // Strip X's hidden leading "@handle " reply prefix when display_text_range starts past 0.
        var strippedReplyPrefix = false
        if note == nil,
           let dtr = (details["display_text_range"] as? [Any]) ?? (legacy["display_text_range"] as? [Any]),
           dtr.count >= 2,
           let start = intVal(dtr[0]), start > 0, start <= text.unicodeScalars.count {
            let scalars = text.unicodeScalars
            let cutIdx = scalars.index(scalars.startIndex, offsetBy: start)
            let prefix = String(scalars[..<cutIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tokens = prefix.split(whereSeparator: { $0.isWhitespace })
            if !tokens.isEmpty && tokens.allSatisfy({ $0.hasPrefix("@") }) {
                text = String(scalars[cutIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                strippedReplyPrefix = true
            }
        }
        var urlEntities = (r["url_entities"] as? [[String: Any]])
            ?? (dig(legacy, ["entities", "urls"]) as? [[String: Any]])
            ?? (dig(r, ["entities", "urls"]) as? [[String: Any]]) ?? []
        if let n = note, let more = dig(n, ["entity_set", "urls"]) as? [[String: Any]] { urlEntities += more }

        // Quoted tweet, shown as a card instead of a trailing link.
        var quote: QuotedPost?
        var quoteID: String?
        if var q = (dig(r, ["quoted_status_result", "result"]) as? [String: Any])
            ?? (dig(r, ["quoted_status_results", "result"]) as? [String: Any])
            ?? (dig(r, ["quoted_tweet_results", "result"]) as? [String: Any])
            ?? (dig(r, ["legacy", "quoted_status_result", "result"]) as? [String: Any])
            ?? (dig(r, ["legacy", "quoted_status_results", "result"]) as? [String: Any]) {
            if let inner = q["tweet"] as? [String: Any] { q = inner }
            if let qp = post(from: q) {
                quote = QuotedPost(name: qp.authorName, handle: qp.authorHandle, avatar: qp.avatarURL, text: qp.text,
                                   id: qp.id, network: .x, date: qp.createdAt, images: qp.images, videos: qp.videos,
                                   replyCount: qp.replyCount, repostCount: qp.repostCount, likeCount: qp.likeCount,
                                   url: qp.url)
                quoteID = qp.id
            }
        }
        for u in urlEntities {
            let short = (u["url"] as? String) ?? (u["short_url"] as? String)
            let full = (u["expanded_url"] as? String) ?? (u["expandedUrl"] as? String)
            if let short, let full {
                if let qid = quoteID, full.contains("/status/\(qid)") {
                    text = text.replacingOccurrences(of: short, with: "")
                } else {
                    text = text.replacingOccurrences(of: short, with: full)
                }
            }
        }

        // Media: supports Relay media_entities2 (array or wrapped) and classic extended_entities/entities.media.
        var media: [[String: Any]] = []
        if let m2 = r["media_entities2"] as? [[String: Any]], !m2.isEmpty {
            media = m2
        } else if let m2Dict = r["media_entities2"] as? [String: Any],
                  let items = (m2Dict["media"] as? [[String: Any]])
                    ?? (m2Dict["items"] as? [[String: Any]])
                    ?? (m2Dict["entities"] as? [[String: Any]])
                    ?? (m2Dict["results"] as? [[String: Any]]) {
            media = items
        } else {
            media = (dig(legacy, ["extended_entities", "media"]) as? [[String: Any]])
                ?? (dig(legacy, ["entities", "media"]) as? [[String: Any]])
                ?? (dig(r, ["extended_entities", "media"]) as? [[String: Any]])
                ?? (dig(r, ["entities", "media"]) as? [[String: Any]]) ?? []
        }

        var images: [URL] = []
        var videos: [PostVideo] = []
        var imageRatio: CGFloat?
        for m in media {
            if let short = (m["url"] as? String) ?? (m["short_url"] as? String) {
                text = text.replacingOccurrences(of: short, with: "")
            }
            let info = (m["media_info"] as? [String: Any])
                ?? (dig(m, ["media_results", "result"]) as? [String: Any])
                ?? (m["media"] as? [String: Any])
                ?? m
            let rawType = (m["type"] as? String) ?? (info["__typename"] as? String) ?? ""
            let lowerType = rawType.lowercased()
            let isVideoType = lowerType == "video" || lowerType == "animated_gif"
                || lowerType.contains("video") || lowerType.contains("gif")
            if isVideoType {
                let variants = (dig(m, ["video_info", "variants"]) as? [[String: Any]])
                    ?? (dig(info, ["video_info", "variants"]) as? [[String: Any]])
                    ?? (info["variants"] as? [[String: Any]]) ?? []
                let mp4Variants = variants.filter { ($0["content_type"] as? String) == "video/mp4" }
                let bestMP4 = mp4Variants
                    .max { (intVal($0["bitrate"]) ?? 0) < (intVal($1["bitrate"]) ?? 0) }
                let mp4URL = (bestMP4?["url"] as? String).flatMap(URL.init(string:))
                let hlsURL = (variants.first { ($0["content_type"] as? String) == "application/x-mpegURL" }?["url"] as? String)
                    .flatMap(URL.init(string:))
                let isGif = lowerType.contains("gif")
                // Prefer adaptive HLS for videos (fast startup on cellular/Wi-Fi); keep MP4 for saving & fallback.
                let playURL = isGif ? (mp4URL ?? hlsURL) : (hlsURL ?? mp4URL)
                if let u = playURL {
                    var ratio: CGFloat? = nil
                    let ar = (dig(m, ["video_info", "aspect_ratio"]) as? [NSNumber])
                        ?? (dig(info, ["video_info", "aspect_ratio"]) as? [NSNumber])
                        ?? (info["aspect_ratio"] as? [NSNumber])
                    if let ar, ar.count == 2, ar[1].doubleValue > 0 {
                        ratio = CGFloat(ar[0].doubleValue / ar[1].doubleValue)
                    } else if let arDict = info["aspect_ratio"] as? [String: Any],
                              let num = intVal(arDict["numerator"]), let den = intVal(arDict["denominator"]), den > 0 {
                        ratio = CGFloat(Double(num) / Double(den))
                    } else if let w = dig(m, ["original_info", "width"]) as? Double,
                              let h = dig(m, ["original_info", "height"]) as? Double, h > 0 {
                        ratio = CGFloat(w / h)
                    }
                    let posterStr = (m["media_url_https"] as? String)
                        ?? (info["preview_image_url"] as? String)
                        ?? (dig(info, ["preview_image", "original_img_url"]) as? String)
                        ?? (info["original_img_url"] as? String)
                    videos.append(PostVideo(url: u,
                                            poster: posterStr.flatMap(URL.init(string:)),
                                            gif: isGif,
                                            aspectRatio: ratio,
                                            downloadURL: mp4URL))
                    continue
                }
            }
            let imgStr = (m["media_url_https"] as? String)
                ?? (info["original_img_url"] as? String)
                ?? (info["media_url_https"] as? String)
                ?? (m["original_img_url"] as? String)
                ?? (info["image_url"] as? String)
                ?? findURLString(in: m, containing: "pbs.twimg.com/media/")
            if let s = imgStr, let u = URL(string: s), !images.contains(u) {
                if images.isEmpty {
                    if let w = (dig(m, ["original_info", "width"]) as? Double) ?? (info["original_img_width"] as? Double),
                       let h = (dig(m, ["original_info", "height"]) as? Double) ?? (info["original_img_height"] as? Double),
                       h > 0 {
                        imageRatio = CGFloat(w / h)
                    }
                }
                images.append(u)
            }
        }
        // Fallback: if Relay media_entities2 used an unexpected nested shape, scan it directly for image & video URLs.
        if images.isEmpty && videos.isEmpty, let m2Any = r["media_entities2"] {
            var foundImgs: [String] = []
            var foundHLS: String?
            var foundMP4: String?
            var foundPoster: String?
            var looksGif = false
            func scanMedia(_ obj: Any, depth: Int) {
                guard depth < 8 else { return }
                if let s = obj as? String, s.hasPrefix("http") {
                    if s.contains("pbs.twimg.com/media/") {
                        if !foundImgs.contains(s) { foundImgs.append(s) }
                    } else if s.contains("video.twimg.com/") {
                        if s.contains("tweet_video/") { looksGif = true }
                        if s.contains(".m3u8") {
                            if foundHLS == nil { foundHLS = s }
                        } else if s.contains(".mp4") {
                            foundMP4 = s
                        }
                    } else if s.contains("video_thumb/") {
                        if foundPoster == nil { foundPoster = s }
                    }
                } else if let dict = obj as? [String: Any] {
                    for (_, v) in dict { scanMedia(v, depth: depth + 1) }
                } else if let arr = obj as? [Any] {
                    for item in arr { scanMedia(item, depth: depth + 1) }
                }
            }
            scanMedia(m2Any, depth: 0)
            let playURL = (looksGif ? (foundMP4 ?? foundHLS) : (foundHLS ?? foundMP4)).flatMap(URL.init(string:))
            if let playURL {
                videos.append(PostVideo(url: playURL,
                                        poster: foundPoster.flatMap(URL.init(string:)),
                                        gif: looksGif,
                                        aspectRatio: nil,
                                        downloadURL: foundMP4.flatMap(URL.init(string:))))
            } else {
                images = foundImgs.compactMap(URL.init(string:))
            }
        }
        text = decodeEntities(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if !images.isEmpty || !videos.isEmpty || quote != nil {
            text = text.replacingOccurrences(
                of: #"\s*https?://t\.co/[A-Za-z0-9]+$"#,
                with: "",
                options: .regularExpression
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Timestamp: Relay details.created_at_ms (epoch ms) or classic legacy.created_at (RFC2822).
        let date: Date = {
            if let ms = doubleVal(details["created_at_ms"]) ?? doubleVal(r["created_at_ms"]), ms > 1_000_000_000 {
                return Date(timeIntervalSince1970: ms > 10_000_000_000 ? ms / 1000.0 : ms)
            }
            let rawDate = (legacy["created_at"] as? String) ?? (r["created_at"] as? String)
            return rawDate.flatMap(parseTwitterDate) ?? Date()
        }()

        let replyTo = (legacy["in_reply_to_status_id_str"] as? String)
            ?? (details["in_reply_to_status_id_str"] as? String)
            ?? (dig(r, ["reply", "in_reply_to_status_id_str"]) as? String)
            ?? (r["in_reply_to_status_id_str"] as? String)
        let isReply = (replyTo?.isEmpty == false) || strippedReplyPrefix
        let poll = parsePoll(r)
        let cardPreview = (images.isEmpty && videos.isEmpty && poll == nil) ? parseCard(r) : nil

        // Reject empty ghost stubs or bare unexpanded t.co links with no media/quote/poll/card.
        let isBareTco = text.range(of: #"^https?://t\.co/[A-Za-z0-9]+$"#, options: .regularExpression) != nil
        if (text.isEmpty || isBareTco) && images.isEmpty && videos.isEmpty && quote == nil && poll == nil && cardPreview == nil {
            return nil
        }

        return Post(id: id, network: .x, authorHandle: handle, authorName: name,
                    avatarURL: avatar.flatMap(URL.init(string:)), text: text, createdAt: date,
                    replyCount: intVal(counts["reply_count"]) ?? intVal(legacy["reply_count"]) ?? intVal(r["reply_count"]) ?? 0,
                    repostCount: intVal(counts["retweet_count"]) ?? intVal(legacy["retweet_count"]) ?? intVal(r["retweet_count"]) ?? 0,
                    likeCount: intVal(counts["favorite_count"]) ?? intVal(legacy["favorite_count"]) ?? intVal(r["favorite_count"]) ?? 0,
                    images: images, videos: videos, quote: quote, imageRatio: imageRatio, repostedBy: repostedBy,
                    url: URL(string: "https://x.com/\(handle)/status/\(id)"),
                    liked: (perspective["favorited"] as? Bool) ?? (legacy["favorited"] as? Bool) ?? (r["favorited"] as? Bool) ?? false,
                    reposted: (perspective["retweeted"] as? Bool) ?? (legacy["retweeted"] as? Bool) ?? (r["retweeted"] as? Bool) ?? false,
                    isReply: isReply,
                    linkPreview: cardPreview,
                    replyParentID: isReply ? replyTo : nil,
                    poll: poll)
    }

    private static func doubleVal(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private static func parsePoll(_ r: [String: Any]) -> PostPoll? {
        guard let legacy = dig(r, ["card", "legacy"]) as? [String: Any],
              let name = legacy["name"] as? String,
              name.lowercased().contains("poll"),
              let values = legacy["binding_values"] as? [[String: Any]] else { return nil }
        var strings: [String: String] = [:]
        var bools: [String: Bool] = [:]
        for item in values {
            guard let k = item["key"] as? String, let v = item["value"] as? [String: Any] else { continue }
            if let s = v["string_value"] as? String { strings[k] = s }
            if let b = v["boolean_value"] as? Bool { bools[k] = b }
        }
        var choices: [PostPoll.Choice] = []
        for idx in 1...4 {
            guard let label = strings["choice\(idx)_label"], !label.isEmpty else { continue }
            let count = Int(strings["choice\(idx)_count"] ?? "0") ?? 0
            choices.append(PostPoll.Choice(id: idx, label: decodeEntities(label), count: count))
        }
        guard choices.count >= 2 else { return nil }
        let total = choices.reduce(0) { $0 + $1.count }
        let isFinal = bools["counts_are_final"] ?? false
        let endsAt = strings["end_datetime_utc"].flatMap { ISO8601DateFormatter().date(from: $0) }
        return PostPoll(choices: choices, totalVotes: total, endsAt: endsAt, isFinal: isFinal)
    }

    private static func parseCard(_ r: [String: Any]) -> LinkPreview? {
        guard let legacy = dig(r, ["card", "legacy"]) as? [String: Any],
              let values = legacy["binding_values"] as? [[String: Any]] else { return nil }
        var strings: [String: String] = [:]
        var imageURLs: [String: String] = [:]
        for item in values {
            guard let k = item["key"] as? String, let v = item["value"] as? [String: Any] else { continue }
            if let s = v["string_value"] as? String { strings[k] = s }
            if let u = dig(v, ["image_value", "url"]) as? String { imageURLs[k] = u }
        }
        guard let rawURL = strings["card_url"] ?? strings["website_dest_url"] ?? (legacy["url"] as? String),
              let url = URL(string: rawURL),
              let title = strings["title"], !title.isEmpty else { return nil }
        let desc = strings["description"] ?? ""
        let thumbStr = imageURLs["summary_photo_image_large"]
            ?? imageURLs["thumbnail_image_large"]
            ?? imageURLs["player_image_large"]
            ?? imageURLs["photo_image_full_size_large"]
            ?? imageURLs["summary_photo_image"]
            ?? imageURLs["thumbnail_image"]
            ?? imageURLs["player_image"]
        return LinkPreview(url: url, title: decodeEntities(title), description: decodeEntities(desc),
                           thumb: thumbStr.flatMap(URL.init(string:)))
    }

    private static func displayName(of r: [String: Any]) -> String? {
        let user = dig(r, ["core", "user_results", "result"]) as? [String: Any] ?? [:]
        return (dig(user, ["core", "name"]) as? String) ?? (dig(user, ["legacy", "name"]) as? String)
    }

    private static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static let twitterDateLock = NSLock()
    private static let twitterDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
        return f
    }()

    private static func parseTwitterDate(_ s: String) -> Date? {
        twitterDateLock.lock()
        defer { twitterDateLock.unlock() }
        return twitterDateFormatter.date(from: s)
    }

    private static func dig(_ obj: Any, _ path: [String]) -> Any? {
        var cur: Any = obj
        for k in path {
            guard let d = cur as? [String: Any], let n = d[k] else { return nil }
            cur = n
        }
        return cur
    }
}
