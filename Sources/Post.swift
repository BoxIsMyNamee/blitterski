import Foundation

enum Network: String, Codable { case x, bluesky }

/// Network-agnostic post. Both X and Bluesky map into this so merged feeds are trivial.
struct Post: Identifiable, Hashable, Codable {
    let id: String
    let network: Network
    let authorHandle: String
    let authorName: String
    let avatarURL: URL?
    let text: String
    let createdAt: Date
    var replyCount: Int = 0
    var repostCount: Int = 0
    var likeCount: Int = 0
    var images: [URL] = []
    var videos: [PostVideo] = []
    var quote: QuotedPost? = nil
    var imageRatio: CGFloat? = nil   // width/height of the first image, to reserve space before it loads
    var repostedBy: String? = nil
    var url: URL? = nil

    // Interaction state
    var liked: Bool = false
    var reposted: Bool = false

    // Bluesky-only bookkeeping
    var cid: String? = nil
    var likeRecord: String? = nil
    var repostRecord: String? = nil
    var rootURI: String? = nil
    var rootCID: String? = nil
    var isReply: Bool = false
    var linkPreview: LinkPreview? = nil
    var bskyFeedContext: String? = nil
    var bskyFeedURI: String? = nil
    var authorDID: String? = nil
    var replyParentID: String? = nil
    var poll: PostPoll? = nil

    var authorProfile: UserProfile {
        let prefix = network == .x ? "x" : "bsky"
        let key = (network == .bluesky ? (authorDID ?? authorHandle) : authorHandle).lowercased()
        return UserProfile(
            id: "\(prefix):\(key)",
            network: network,
            handle: authorHandle,
            name: authorName,
            avatarURL: avatarURL,
            did: authorDID
        )
    }
}

struct PostPoll: Hashable, Codable {
    struct Choice: Hashable, Codable, Identifiable {
        let id: Int
        let label: String
        let count: Int
    }
    let choices: [Choice]
    let totalVotes: Int
    let endsAt: Date?
    let isFinal: Bool
}

struct LinkPreview: Hashable, Codable {
    let url: URL
    let title: String
    let description: String
    let thumb: URL?

    var host: String {
        let h = url.host?.lowercased() ?? ""
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    var isYouTube: Bool {
        host == "youtube.com" || host == "m.youtube.com" || host == "youtu.be"
    }
}

struct QuotedPost: Hashable, Codable {
    let name: String
    let handle: String
    let avatar: URL?
    let text: String
    var id: String = ""
    var network: Network = .x
    var date: Date = Date()
    var images: [URL] = []
    var videos: [PostVideo] = []
    var replyCount: Int = 0
    var repostCount: Int = 0
    var likeCount: Int = 0
    var url: URL? = nil
    var cid: String? = nil
    var authorDID: String? = nil

    /// A full post so the quoted one can be opened, liked and replied to like any other.
    var asPost: Post {
        Post(id: id, network: network, authorHandle: handle, authorName: name, avatarURL: avatar,
             text: text, createdAt: date, replyCount: replyCount, repostCount: repostCount, likeCount: likeCount,
             images: images, videos: videos, url: url, cid: cid, rootURI: id, rootCID: cid, authorDID: authorDID)
    }

    var authorProfile: UserProfile {
        let prefix = network == .x ? "x" : "bsky"
        let key = (network == .bluesky ? (authorDID ?? handle) : handle).lowercased()
        return UserProfile(
            id: "\(prefix):\(key)",
            network: network,
            handle: handle,
            name: name,
            avatarURL: avatar,
            did: authorDID
        )
    }
}

struct PostVideo: Hashable, Identifiable, Codable {
    let url: URL
    let poster: URL?
    var gif = false
    var aspectRatio: CGFloat? = nil
    var downloadURL: URL? = nil
    var id: URL { url }
    /// Plain mp4 URL that can be downloaded directly (either `downloadURL` or `url` itself).
    var saveURL: URL? {
        if let d = downloadURL, d.pathExtension.lowercased() == "mp4" { return d }
        if url.pathExtension.lowercased() == "mp4" { return url }
        return nil
    }
    /// Both direct MP4s and HLS streams (exported via AVAssetExportSession) can be saved to Photos.
    var savable: Bool { true }
}

/// Network-agnostic user profile for search results and profile screens.
struct UserProfile: Identifiable, Hashable, Codable {
    let id: String
    let network: Network
    let handle: String
    let name: String
    let avatarURL: URL?
    var bio: String = ""
    var followersCount: Int? = nil
    var followingCount: Int? = nil
    var postsCount: Int? = nil
    var bannerURL: URL? = nil
    var verified: Bool = false
    var did: String? = nil
    var followingURI: String? = nil
    var followedBy: Bool = false

    var isFollowing: Bool { followingURI != nil }

    /// Identifier to pass to Bluesky's `actor` API parameter (prefers immutable DID so invalid handles still load).
    var bskyActor: String {
        if let did, !did.isEmpty { return did }
        return handle
    }

    var isInvalidHandle: Bool {
        handle.lowercased() == "handle.invalid"
    }

    /// Upgrades thumbnail avatar URLs (e.g. Twitter `_normal` / `_400x400`) to original full resolution.
    var fullResAvatarURL: URL? {
        guard let url = avatarURL else { return nil }
        let s = url.absoluteString
        if s.contains("pbs.twimg.com/profile_images/") {
            for suffix in ["_normal.", "_bigger.", "_mini.", "_200x200.", "_400x400."] {
                if s.contains(suffix), let upgraded = URL(string: s.replacingOccurrences(of: suffix, with: ".")) {
                    return upgraded
                }
            }
        }
        return url
    }

    /// Ensures Twitter profile banners load at highest resolution (`1500x500`) in the showcase viewer.
    var fullResBannerURL: URL? {
        guard let url = bannerURL else { return nil }
        let s = url.absoluteString
        if s.contains("pbs.twimg.com/profile_banners/") && !s.hasSuffix("/1500x500") {
            let parts = s.split(separator: "/")
            if parts.count == 5, let upgraded = URL(string: s + "/1500x500") {
                return upgraded
            }
        }
        return url
    }
}

enum SearchTab: String, CaseIterable, Identifiable {
    case top = "Top"
    case latest = "Latest"
    case people = "People"
    var id: String { rawValue }
}

enum SearchScope: String, CaseIterable, Identifiable {
    case all = "All"
    case x = "Twitter"
    case bluesky = "Bluesky"
    var id: String { rawValue }
}
