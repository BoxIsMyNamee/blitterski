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

    /// A full post so the quoted one can be opened, liked and replied to like any other.
    var asPost: Post {
        Post(id: id, network: network, authorHandle: handle, authorName: name, avatarURL: avatar,
             text: text, createdAt: date, replyCount: replyCount, repostCount: repostCount, likeCount: likeCount,
             images: images, videos: videos, url: url, cid: cid, rootURI: id, rootCID: cid)
    }
}

struct PostVideo: Hashable, Identifiable, Codable {
    let url: URL
    let poster: URL?
    var gif = false
    var aspectRatio: CGFloat? = nil
    var downloadURL: URL? = nil
    var id: URL { url }
    /// Plain mp4 URL that can be saved to Photos (either `downloadURL` or `url` itself).
    var saveURL: URL? {
        if let d = downloadURL, d.pathExtension.lowercased() == "mp4" { return d }
        if url.pathExtension.lowercased() == "mp4" { return url }
        return nil
    }
    /// Plain files can be saved to Photos; HLS-only playlists can't.
    var savable: Bool { saveURL != nil }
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
