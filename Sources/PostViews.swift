import SwiftUI

// MARK: - Post row

struct PostRow: View {
    let post: Post
    var onOpen: () -> Void = {}
    var onReply: () -> Void = {}
    var threadLineAbove: Bool = false
    var threadLineBelow: Bool = false
    @Environment(\.openProfile) private var openProfile
    @EnvironmentObject private var theme: Theme
    @ObservedObject private var prefs = AppPrefs.shared
    @State private var expandedText = false

    private var isLongText: Bool {
        post.text.count > 300 || post.text.components(separatedBy: "\n").count > 7
    }

    var body: some View {
        let avSize = prefs.avatarSize
        VStack(alignment: .leading, spacing: prefs.compactMode ? 4 : 6) {
            if let by = post.repostedBy {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.2.squarepath").frame(width: avSize, alignment: .trailing)
                    Text("\(post.network == .x ? "Retweeted" : "Reposted") by \(by)").lineLimit(1)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: prefs.compactMode ? 8 : 10) {
                VStack(spacing: 0) {
                    if threadLineAbove {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.35))
                            .frame(width: 2, height: 10)
                            .padding(.bottom, 4)
                    }
                    Button { openProfile(post.authorProfile) } label: {
                        Avatar(url: post.avatarURL, size: avSize)
                    }
                    .buttonStyle(.plain)
                    if threadLineBelow {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.35))
                            .frame(width: 2)
                            .frame(maxHeight: .infinity)
                            .padding(.top, 4)
                    }
                }
                .frame(width: avSize)

                VStack(alignment: .leading, spacing: prefs.compactMode ? 3 : 4) {
                    header
                    if !post.text.isEmpty {
                        RichText(text: post.text, network: post.network)
                            .font(.system(size: prefs.bodyFontSize))
                            .lineLimit(isLongText && !expandedText ? 8 : nil)
                            .fixedSize(horizontal: false, vertical: true)
                        if isLongText {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) { expandedText.toggle() }
                            } label: {
                                Text(expandedText ? "Show less" : "Show more")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(theme.accent)
                                    .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }
                        PostTranslationView(post: post, showWhenForeignOnly: true)
                    }
                    if let poll = post.poll {
                        PollCard(poll: poll).padding(.top, 2)
                    }
                    if !post.images.isEmpty || !post.videos.isEmpty {
                        PostMediaSection(images: post.images, videos: post.videos, imageRatio: post.imageRatio)
                            .padding(.top, 2)
                    }
                    if let q = post.quote { QuoteCard(quote: q).padding(.top, 2) }
                    if post.images.isEmpty && post.videos.isEmpty && post.quote == nil && post.poll == nil {
                        PostLinkPreview(post: post).padding(.top, 2)
                    }
                    PostActions(post: post, onReply: onReply).padding(.top, prefs.compactMode ? 2 : 4)
                }
                .padding(.top, threadLineAbove ? 10 : 0)
                .padding(.bottom, threadLineBelow ? 10 : 0)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
    }

    private var header: some View {
        HStack(spacing: 4) {
            Button { openProfile(post.authorProfile) } label: {
                HStack(spacing: 4) {
                    Text(post.authorName).fontWeight(.bold).lineLimit(1).layoutPriority(1)
                    Text("@\(post.authorHandle)").foregroundStyle(.secondary).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text("· \(shortAge(post.createdAt))").foregroundStyle(.secondary).lineLimit(1).fixedSize()
            Spacer(minLength: 4)
            NetworkBadge(network: post.network)
        }
        .font(.subheadline)
    }
}

struct Avatar: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        Group {
            if let url { CachedImage(url: url, fill: true) } else { Color.gray.opacity(0.25) }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct NetworkBadge: View {
    let network: Network

    var body: some View {
        Image(network == .x ? "TwitterLogo" : "BlueskyLogo")
            .resizable()
            .scaledToFit()
            .frame(width: 15, height: 15)
            .accessibilityLabel(network == .x ? "Twitter" : "Bluesky")
    }
}

// MARK: - Actions

/// Reply / repost / like / share / more. Equal-width columns so rows line up,
/// with Menus scoped strictly to their icon/label so stray touches never pop them open.
struct PostActions: View {
    let post: Post
    var onReply: () -> Void = {}
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @EnvironmentObject var nav: Nav
    @State private var showAppleTranslate = false
    @State private var showSharePhoto = false
    @State private var confirmDelete = false

    var body: some View {
        let bookmarked = store.isBookmarked(post)
        HStack(spacing: 0) {
            Button(action: onReply) {
                ActionLabel(icon: "bubble.left", count: post.replyCount, active: false, color: theme.accent)
            }
            .tint(Color.secondary)

            Spacer(minLength: 8)

            Menu {
                Button {
                    Task { await store.toggleRepost(post) }
                } label: {
                    Label(post.reposted ? "Undo repost" : "Repost", systemImage: "arrow.2.squarepath")
                }
                if post.network == .bluesky, post.cid != nil, (store.bskyDID != nil || store.bskyHandle != nil) {
                    Button {
                        nav.startQuote(post)
                    } label: {
                        Label("Quote post", systemImage: "quote.bubble")
                    }
                }
            } label: {
                ActionLabel(icon: "arrow.2.squarepath", count: post.repostCount, active: post.reposted, color: .green)
            }
            .tint(post.reposted ? Color.green : Color.secondary)

            Spacer(minLength: 8)

            Button {
                Task { await store.toggleLike(post) }
            } label: {
                ActionLabel(icon: post.liked ? "heart.fill" : "heart", count: post.likeCount,
                            active: post.liked, color: .pink)
            }
            .tint(post.liked ? Color.pink : Color.secondary)

            Spacer(minLength: 8)

            Button {
                store.toggleBookmark(post)
            } label: {
                Image(systemName: bookmarked ? "bookmark.fill" : "bookmark")
                    .foregroundStyle(bookmarked ? theme.accent : Color.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .tint(bookmarked ? theme.accent : Color.secondary)
            .accessibilityLabel(bookmarked ? "Remove bookmark" : "Bookmark")

            Spacer(minLength: 8)

            if let url = post.url {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .tint(Color.secondary)
            } else {
                Color.clear.frame(width: 24, height: 1)
            }

            Spacer(minLength: 8)

            Menu {
                if !post.text.isEmpty {
                    Button {
                        if Translator.shared.hasGeminiKey {
                            Task { await Translator.shared.translateGemini(postID: post.id, text: post.text) }
                        } else {
                            showAppleTranslate = true
                        }
                    } label: {
                        Label("Translate", systemImage: "translate")
                    }
                    Button {
                        UIPasteboard.general.string = post.text
                        store.toast = "Copied text"
                    } label: {
                        Label("Copy text", systemImage: "doc.on.doc")
                    }
                }
                if let url = post.url {
                    Button {
                        UIPasteboard.general.url = url
                        store.toast = "Copied link"
                    } label: {
                        Label("Copy link", systemImage: "link")
                    }
                    Link(destination: url) { Label("Open original", systemImage: "safari") }
                }
                Button {
                    showSharePhoto = true
                } label: {
                    Label("Save post as photo", systemImage: "photo.on.rectangle")
                }
                if store.isOwnBlueskyPost(post) {
                    Divider()
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("Delete post", systemImage: "trash")
                    }
                }
                Divider()
                Button {
                    Task { await store.sendFeedFeedback(post, more: true) }
                } label: {
                    Label("Show more like this", systemImage: "hand.thumbsup")
                }
                Button {
                    Task { await store.sendFeedFeedback(post, more: false) }
                } label: {
                    Label("Show less like this", systemImage: "hand.thumbsdown")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 28, height: 26)
                    .contentShape(Rectangle())
            }
            .tint(Color.secondary)
        }
        .font(.system(size: 16, weight: .semibold))
        .buttonStyle(.borderless)
        .modifier(AppleTranslationSheetModifier(isPresented: $showAppleTranslate, text: post.text))
        .sheet(isPresented: $showSharePhoto) {
            PostShareSheet(post: post)
        }
        .alert("Delete post?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                Task { await store.deletePost(post) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes your Bluesky post.")
        }
    }
}

private struct ActionLabel: View {
    let icon: String
    let count: Int
    let active: Bool
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 20)
            let label = compact(count)
            if !label.isEmpty {
                Text(label)
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .foregroundStyle(active ? color : Color.secondary)
        .frame(minHeight: 26)
        .contentShape(Rectangle())
    }
}

// MARK: - Images

struct ImageGrid: View {
    let urls: [URL]
    var ratio: CGFloat? = nil

    var body: some View {
        Group {
            if urls.count == 1 {
                SingleFeedImage(url: urls[0], knownRatio: ratio, allURLs: urls)
            } else {
                #if targetEnvironment(macCatalyst)
                macGrid
                #else
                iosGrid
                #endif
            }
        }
    }

    @ViewBuilder
    private func tile(url: URL, index: Int, height: CGFloat, extraCount: Int = 0) -> some View {
        Color.clear
            .frame(height: height)
            .overlay(CachedImage(url: url, fill: true))
            .clipped()
            .overlay {
                if extraCount > 0 {
                    ZStack {
                        Color.black.opacity(0.45)
                        Text("+\(extraCount)")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                    }
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                GeometryReader { geo in
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            MediaPresenter.shared.openGallery(
                                urls: urls,
                                index: index,
                                sourceFrame: geo.frame(in: .global),
                                cornerRadius: 12
                            )
                        }
                }
            }
    }

    #if targetEnvironment(macCatalyst)
    @ViewBuilder
    private var macGrid: some View {
        if urls.count == 2 {
            HStack(spacing: 2) {
                tile(url: urls[0], index: 0, height: 260)
                tile(url: urls[1], index: 1, height: 260)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
        } else if urls.count == 3 {
            HStack(spacing: 2) {
                tile(url: urls[0], index: 0, height: 282)
                VStack(spacing: 2) {
                    tile(url: urls[1], index: 1, height: 140)
                    tile(url: urls[2], index: 2, height: 140)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
        } else if urls.count == 4 {
            let cols = [
                GridItem(.flexible(), spacing: 2),
                GridItem(.flexible(), spacing: 2),
            ]
            LazyVGrid(columns: cols, spacing: 2) {
                ForEach(Array(urls.enumerated()), id: \.offset) { i, u in
                    tile(url: u, index: i, height: 170)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            // 5+ photos: 3x2 grid (up to 6 visible) with +N badge on the 6th tile, matching desktop Twitter.
            let visible = Array(urls.prefix(6))
            let overflow = max(0, urls.count - 6)
            let cols = [
                GridItem(.flexible(), spacing: 2),
                GridItem(.flexible(), spacing: 2),
                GridItem(.flexible(), spacing: 2),
            ]
            LazyVGrid(columns: cols, spacing: 2) {
                ForEach(Array(visible.enumerated()), id: \.offset) { i, u in
                    tile(url: u, index: i, height: 185, extraCount: (i == 5 ? overflow : 0))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }
    #endif

    #if !targetEnvironment(macCatalyst)
    @ViewBuilder
    private var iosGrid: some View {
        if urls.count == 3 || urls.count >= 5 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(urls.enumerated()), id: \.offset) { i, u in
                        tile(url: u, index: i, height: 220)
                            .frame(width: 215)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
        } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                ForEach(Array(urls.enumerated()), id: \.offset) { i, u in
                    tile(url: u, index: i, height: urls.count == 2 ? 220 : 130)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }
    #endif
}

/// Renders a single feed photo at its full natural aspect ratio without cropping tall images.
private struct SingleFeedImage: View {
    let url: URL
    let knownRatio: CGFloat?
    let allURLs: [URL]
    @State private var measuredRatio: CGFloat?

    init(url: URL, knownRatio: CGFloat?, allURLs: [URL]) {
        self.url = url
        self.knownRatio = knownRatio
        self.allURLs = allURLs
        if knownRatio == nil, let cached = ImageLoader.shared.cached(url), cached.size.height > 0 {
            _measuredRatio = State(initialValue: cached.size.width / cached.size.height)
        }
    }

    private var displayRatio: CGFloat {
        let raw = knownRatio ?? measuredRatio ?? (4.0 / 3.0)
        return min(max(raw, 0.35), 2.5)
    }

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .aspectRatio(displayRatio, contentMode: .fit)
            #if targetEnvironment(macCatalyst)
            .frame(maxHeight: 540)
            #endif
            .overlay(
                CachedImage(url: url, fill: true) { size in
                    if knownRatio == nil, size.height > 0 {
                        let r = size.width / size.height
                        if measuredRatio == nil || abs((measuredRatio ?? 0) - r) > 0.02 {
                            measuredRatio = r
                        }
                    }
                }
            )
            .clipped()
            .overlay {
                GeometryReader { geo in
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            MediaPresenter.shared.openGallery(
                                urls: allURLs,
                                index: 0,
                                sourceFrame: geo.frame(in: .global),
                                cornerRadius: 12
                            )
                        }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Formatting helpers

func shortAge(_ d: Date) -> String {
    let s = Int(Date().timeIntervalSince(d))
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86_400 { return "\(s / 3600)h" }
    if s < 86_400 * 7 { return "\(s / 86_400)d" }
    return d.formatted(.dateTime.month(.abbreviated).day())
}

func compact(_ n: Int) -> String {
    if n <= 0 { return "" }
    if n >= 1_000_000 {
        let v = Double(n) / 1_000_000
        return v >= 100 ? "\(Int(v))M" : String(format: "%.1fM", v).replacingOccurrences(of: ".0M", with: "M")
    }
    if n >= 100_000 {
        return "\(n / 1_000)K"
    }
    if n >= 1_000 {
        return String(format: "%.1fK", Double(n) / 1_000).replacingOccurrences(of: ".0K", with: "K")
    }
    return "\(n)"
}

private final class LinkifiedBox: NSObject {
    let value: AttributedString
    init(_ v: AttributedString) { value = v }
}

private enum RichTextParsers {
    static let detectorLock = NSLock()
    static let linkDetector: NSDataDetector? = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    static let handleRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9._%+-])@([A-Za-z0-9_](?:[A-Za-z0-9_.-]*[A-Za-z0-9_])?)"#
    )
    static let cache: NSCache<NSString, LinkifiedBox> = {
        let c = NSCache<NSString, LinkifiedBox>()
        c.countLimit = 400
        return c
    }()
}

func linkified(_ s: String, network: Network = .x) -> AttributedString {
    if !s.contains("@") && !s.contains(".") && !s.contains("://") {
        return AttributedString(s)
    }
    let cacheKey = "\(network.rawValue)|\(s)" as NSString
    if let hit = RichTextParsers.cache.object(forKey: cacheKey) {
        return hit.value
    }

    let ms = NSMutableAttributedString(string: s)
    let fullRange = NSRange(location: 0, length: (s as NSString).length)
    var linkedRanges: [NSRange] = []

    if (s.contains(".") || s.contains("://")), let det = RichTextParsers.linkDetector {
        RichTextParsers.detectorLock.lock()
        let matches = det.matches(in: s, range: fullRange)
        RichTextParsers.detectorLock.unlock()
        for m in matches {
            if let url = m.url {
                ms.addAttribute(.link, value: url, range: m.range)
                linkedRanges.append(m.range)
            }
        }
    }

    // Detect @handles (both Twitter @user and Bluesky @user.bsky.social / custom domains),
    // skipping email addresses and ranges already matched as URLs.
    if s.contains("@"), let rx = RichTextParsers.handleRegex {
        let ns = s as NSString
        for m in rx.matches(in: s, range: fullRange) {
            let overlapsURL = linkedRanges.contains { NSIntersectionRange($0, m.range).length > 0 }
            if overlapsURL { continue }
            let handle = ns.substring(with: m.range(at: 1))
            guard !handle.isEmpty else { continue }
            let targetNet: Network = handle.contains(".") ? .bluesky : network
            let netSlug = targetNet == .bluesky ? "bsky" : "x"
            if let encoded = handle.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
               let url = URL(string: "blitterski://profile/\(netSlug)/\(encoded)") {
                ms.addAttribute(.link, value: url, range: m.range)
            }
        }
    }
    let result = (try? AttributedString(ms)) ?? AttributedString(s)
    RichTextParsers.cache.setObject(LinkifiedBox(result), forKey: cacheKey)
    return result
}

/// Renders text with tappable URLs and `@handle` mentions that navigate directly to `ProfileView`.
struct RichText: View {
    let text: String
    let network: Network
    @Environment(\.openProfile) private var openProfile

    var body: some View {
        Text(linkified(text, network: network))
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "blitterski", url.host == "profile" {
                    let parts = url.pathComponents.filter { $0 != "/" }
                    if parts.count >= 2 {
                        let net: Network = parts[0] == "bsky" ? .bluesky : .x
                        let handle = parts[1].removingPercentEncoding ?? parts[1]
                        let prefix = net == .x ? "x" : "bsky"
                        openProfile(UserProfile(
                            id: "\(prefix):\(handle.lowercased())",
                            network: net,
                            handle: handle,
                            name: "@\(handle)",
                            avatarURL: nil
                        ))
                        return .handled
                    }
                }
                return .systemAction
            })
    }
}

/// Unified media renderer for posts and quote cards:
/// - Images only -> `ImageGrid`
/// - Single video only -> `InlineVideo`
/// - Multiple videos or mixed images + videos -> swipeable horizontal `MediaCarousel` (iOS & Mac).
struct PostMediaSection: View {
    let images: [URL]
    let videos: [PostVideo]
    var imageRatio: CGFloat? = nil
    var compact: Bool = false

    var body: some View {
        if videos.isEmpty && !images.isEmpty {
            ImageGrid(urls: images, ratio: imageRatio)
        } else if images.isEmpty && videos.count == 1 {
            InlineVideo(video: videos[0])
        } else if !images.isEmpty || !videos.isEmpty {
            MediaCarousel(images: images, videos: videos, compact: compact)
        }
    }
}

private enum MediaCarouselItem: Identifiable {
    case image(url: URL, imageIndex: Int)
    case video(PostVideo)

    var id: String {
        switch self {
        case .image(let url, let idx): return "img:\(idx):\(url.absoluteString)"
        case .video(let v): return "vid:\(v.url.absoluteString)"
        }
    }
}

/// Horizontal swipeable media row for posts with multiple videos or mixed photos + videos.
private struct MediaCarousel: View {
    let images: [URL]
    let videos: [PostVideo]
    let compact: Bool
    @State private var currentIndex: Int = 0
    @State private var visibleIndices: Set<Int> = []

    private var items: [MediaCarouselItem] {
        var out: [MediaCarouselItem] = []
        for (i, u) in images.enumerated() {
            out.append(.image(url: u, imageIndex: i))
        }
        for v in videos {
            out.append(.video(v))
        }
        return out
    }

    private var cardWidth: CGFloat {
        #if targetEnvironment(macCatalyst)
        return compact ? 300 : 360
        #else
        return compact ? 245 : 275
        #endif
    }

    private var cardHeight: CGFloat {
        #if targetEnvironment(macCatalyst)
        return compact ? 210 : 280
        #else
        return compact ? 205 : 240
        #endif
    }

    var body: some View {
        let list = items
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { idx, item in
                        card(for: item, index: idx, total: list.count)
                            .id(idx)
                            .onAppear {
                                visibleIndices.insert(idx)
                                currentIndex = visibleIndices.min() ?? idx
                            }
                            .onDisappear {
                                visibleIndices.remove(idx)
                                if let first = visibleIndices.min() { currentIndex = first }
                            }
                    }
                }
            }
            #if targetEnvironment(macCatalyst)
            .overlay(alignment: .leading) {
                if list.count > 1 && currentIndex > 0 {
                    navArrow(systemName: "chevron.left") {
                        let target = max(0, currentIndex - 1)
                        currentIndex = target
                        withAnimation(.easeInOut(duration: 0.22)) {
                            proxy.scrollTo(target, anchor: .leading)
                        }
                    }
                    .padding(.leading, 6)
                }
            }
            .overlay(alignment: .trailing) {
                if list.count > 1 && currentIndex < list.count - 1 {
                    navArrow(systemName: "chevron.right") {
                        let target = min(list.count - 1, currentIndex + 1)
                        currentIndex = target
                        withAnimation(.easeInOut(duration: 0.22)) {
                            proxy.scrollTo(target, anchor: .leading)
                        }
                    }
                    .padding(.trailing, 6)
                }
            }
            #endif
        }
    }

    @ViewBuilder
    private func card(for item: MediaCarouselItem, index: Int, total: Int) -> some View {
        Group {
            switch item {
            case .image(let url, let imageIndex):
                Color.clear
                    .frame(width: cardWidth, height: cardHeight)
                    .overlay(CachedImage(url: url, fill: true))
                    .clipped()
                    .overlay {
                        GeometryReader { geo in
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    MediaPresenter.shared.openGallery(
                                        urls: images,
                                        index: imageIndex,
                                        sourceFrame: geo.frame(in: .global),
                                        cornerRadius: 12
                                    )
                                }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            case .video(let video):
                InlineVideo(video: video, fixedHeight: cardHeight)
                    .frame(width: cardWidth, height: cardHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
        .overlay(alignment: .topLeading) {
            if total > 1 {
                Text("\(index + 1) / \(total)")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.62), in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
    }

    #if targetEnvironment(macCatalyst)
    private func navArrow(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Color.black.opacity(0.65), in: Circle())
        }
        .buttonStyle(.plain)
    }
    #endif
}

struct QuoteCard: View {
    let quote: QuotedPost
    @Environment(\.openPost) private var openPost

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if quote.id.isEmpty {
                headerAndText
            } else {
                Button {
                    openPost(PostRoute(postID: quote.id, focusReply: false))
                } label: {
                    headerAndText
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if !quote.images.isEmpty || !quote.videos.isEmpty {
                PostMediaSection(images: quote.images, videos: quote.videos, compact: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            if !quote.id.isEmpty {
                openPost(PostRoute(postID: quote.id, focusReply: false))
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.35), lineWidth: 1))
    }

    @ViewBuilder
    private var headerAndText: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let a = quote.avatar { Avatar(url: a, size: 18) }
                Text(quote.name).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
                Text("@\(quote.handle)").foregroundStyle(.secondary).lineLimit(1)
                Text("· \(shortAge(quote.date))").foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
            .font(.footnote)
            if !quote.text.isEmpty {
                Text(quote.text).font(.subheadline).lineLimit(6).multilineTextAlignment(.leading)
            }
        }
    }
}

// MARK: - Link preview cards

/// Fetches and caches OpenGraph / YouTube oEmbed metadata for raw links in posts.
final class LinkPreviewLoader {
    static let shared = LinkPreviewLoader()

    private final class Box: NSObject {
        let preview: LinkPreview?
        init(_ p: LinkPreview?) { preview = p }
    }

    private let cache: NSCache<NSURL, Box> = {
        let c = NSCache<NSURL, Box>()
        c.countLimit = 200
        return c
    }()
    private let lock = NSLock()
    private var inflight: [URL: Task<LinkPreview?, Never>] = [:]

    func cached(_ url: URL) -> LinkPreview? {
        cache.object(forKey: url as NSURL)?.preview
    }

    func hasAttempted(_ url: URL) -> Bool {
        cache.object(forKey: url as NSURL) != nil
    }

    func load(_ url: URL) async -> LinkPreview? {
        if let box = cache.object(forKey: url as NSURL) { return box.preview }
        lock.lock()
        let task: Task<LinkPreview?, Never>
        if let existing = inflight[url] {
            task = existing
        } else {
            task = Task.detached(priority: .utility) { [weak self, cache] in
                defer {
                    if let self {
                        self.lock.lock()
                        self.inflight[url] = nil
                        self.lock.unlock()
                    }
                }
                let result = await Self.fetch(url)
                cache.setObject(Box(result), forKey: url as NSURL)
                return result
            }
            inflight[url] = task
        }
        lock.unlock()
        return await task.value
    }

    static func firstPreviewableURL(in text: String) -> URL? {
        guard text.contains("://") || text.contains(".") else { return nil }
        guard let det = RichTextParsers.linkDetector else { return nil }
        RichTextParsers.detectorLock.lock()
        let matches = det.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        RichTextParsers.detectorLock.unlock()
        for m in matches {
            guard let url = m.url,
                  let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
                  let host = url.host?.lowercased() else { continue }
            // Skip internal post/status links (already handled by QuoteCard or native navigation).
            if (host.hasSuffix("x.com") || host.hasSuffix("twitter.com") || host == "bsky.app") &&
                (url.path.contains("/status/") || url.path.contains("/post/")) {
                continue
            }
            return url
        }
        return nil
    }

    static func youtubeVideoID(_ url: URL) -> String? {
        let host = (url.host ?? "").lowercased()
        if host == "youtu.be" {
            let id = url.pathComponents.dropFirst().first ?? ""
            return id.isEmpty ? nil : id
        }
        if host.hasSuffix("youtube.com") {
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let v = comps.queryItems?.first(where: { $0.name == "v" })?.value, !v.isEmpty {
                return v
            }
            let parts = url.pathComponents
            if parts.count >= 3, (parts[1] == "shorts" || parts[1] == "embed" || parts[1] == "live") {
                return parts[2]
            }
        }
        return nil
    }

    private static let metaTagRegex = try? NSRegularExpression(pattern: "<meta\\s+[^>]*>", options: [.caseInsensitive])
    private static let contentAttrRegex = try? NSRegularExpression(pattern: "content\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')", options: [.caseInsensitive])
    private static let titleTagRegex = try? NSRegularExpression(pattern: "<title[^>]*>([\\s\\S]*?)</title>", options: [.caseInsensitive])

    private static func fetch(_ url: URL) async -> LinkPreview? {
        // Fast path for YouTube: oEmbed returns title + author in ~100ms, thumbnail is deterministic.
        if let ytID = youtubeVideoID(url) {
            let fallbackThumb = URL(string: "https://i.ytimg.com/vi/\(ytID)/hqdefault.jpg")
            var comps = URLComponents(string: "https://www.youtube.com/oembed")
            comps?.queryItems = [
                URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=\(ytID)"),
                URLQueryItem(name: "format", value: "json"),
            ]
            if let oembedURL = comps?.url {
                var req = URLRequest(url: oembedURL)
                req.timeoutInterval = 5
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let title = obj["title"] as? String, !title.isEmpty {
                    let author = obj["author_name"] as? String ?? ""
                    let thumb = (obj["thumbnail_url"] as? String).flatMap(URL.init(string:)) ?? fallbackThumb
                    return LinkPreview(url: url, title: title, description: author, thumb: thumb)
                }
            }
            return LinkPreview(url: url, title: "YouTube Video", description: "", thumb: fallbackThumb)
        }

        // General web page: fetch HTML and extract OpenGraph / Twitter Card tags.
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<400).contains(http.statusCode),
              let mime = http.mimeType?.lowercased(), mime.contains("html") else { return nil }
        let headData = data.prefix(65_536)
        let html = String(decoding: headData, as: UTF8.self)
        let title = metaContent(in: html, keys: ["og:title", "twitter:title"]) ?? titleTagContent(in: html)
        guard let title, !title.isEmpty else { return nil }
        let desc = metaContent(in: html, keys: ["og:description", "twitter:description", "description"]) ?? ""
        let imgStr = metaContent(in: html, keys: ["og:image", "twitter:image", "twitter:image:src"])
        let thumb = imgStr.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
        return LinkPreview(url: url, title: decodeHTML(title), description: decodeHTML(desc), thumb: thumb)
    }

    private static func metaContent(in html: String, keys: [String]) -> String? {
        guard let regex = metaTagRegex else { return nil }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        for key in keys {
            let lowerKey = key.lowercased()
            for m in matches {
                let tag = ns.substring(with: m.range)
                let low = tag.lowercased()
                guard low.contains("\"\(lowerKey)\"") || low.contains("'\(lowerKey)'") else { continue }
                if let val = contentAttr(in: tag), !val.isEmpty { return val }
            }
        }
        return nil
    }

    private static func contentAttr(in tag: String) -> String? {
        guard let regex = contentAttrRegex else { return nil }
        let ns = tag as NSString
        guard let m = regex.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)) else { return nil }
        if m.range(at: 1).location != NSNotFound { return ns.substring(with: m.range(at: 1)) }
        if m.range(at: 2).location != NSNotFound { return ns.substring(with: m.range(at: 2)) }
        return nil
    }

    private static func titleTagContent(in html: String) -> String? {
        guard let regex = titleTagRegex else { return nil }
        let ns = html as NSString
        guard let m = regex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)),
              m.range(at: 1).location != NSNotFound else { return nil }
        return ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct PostLinkPreview: View {
    let post: Post
    @State private var fetched: LinkPreview?

    private static func needsEnrichment(_ p: LinkPreview) -> Bool {
        if p.thumb == nil { return true }
        let t = p.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.isEmpty || t == p.host.lowercased() || t == "www.\(p.host.lowercased())" || t == "youtube" || t == "youtube video" {
            return true
        }
        return false
    }

    private static func merge(base: LinkPreview?, enriched: LinkPreview?) -> LinkPreview? {
        guard let base else { return enriched }
        guard let enriched else { return base }
        let baseTitleLow = base.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let baseIsGeneric = baseTitleLow.isEmpty
            || baseTitleLow == base.host.lowercased()
            || baseTitleLow == "www.\(base.host.lowercased())"
            || baseTitleLow == "youtube"
            || baseTitleLow == "youtube video"
        let title = (baseIsGeneric && !enriched.title.isEmpty) ? enriched.title : base.title
        let desc = (base.description.isEmpty || base.description.lowercased() == "youtube video")
            ? (enriched.description.isEmpty ? base.description : enriched.description)
            : base.description
        let thumb = base.thumb ?? enriched.thumb
        return LinkPreview(url: base.url, title: title, description: desc, thumb: thumb)
    }

    var body: some View {
        let base = post.linkPreview
        let targetURL: URL? = {
            if let base {
                return Self.needsEnrichment(base) ? base.url : nil
            }
            return LinkPreviewLoader.firstPreviewableURL(in: post.text)
        }()
        let validFetched = (fetched?.url == targetURL) ? fetched : nil
        let enriched = validFetched ?? targetURL.flatMap { LinkPreviewLoader.shared.cached($0) }
        let preview = Self.merge(base: base, enriched: enriched)

        Group {
            if let preview {
                LinkPreviewCard(preview: preview)
            }
        }
        .task(id: post.id) {
            guard let url = targetURL else {
                if fetched != nil { fetched = nil }
                return
            }
            if let cached = LinkPreviewLoader.shared.cached(url) {
                fetched = cached
                return
            }
            if fetched?.url != url { fetched = nil }
            guard !LinkPreviewLoader.shared.hasAttempted(url) else { return }
            let loaded = await LinkPreviewLoader.shared.load(url)
            guard !Task.isCancelled else { return }
            fetched = loaded
        }
    }
}

struct LinkPreviewCard: View {
    let preview: LinkPreview

    var body: some View {
        Link(destination: preview.url) {
            VStack(alignment: .leading, spacing: 0) {
                if let thumb = preview.thumb {
                    Color.clear
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 200)
                        .overlay(CachedImage(url: thumb, fill: true))
                        .clipped()
                        .overlay {
                            if preview.isYouTube {
                                Image(systemName: "play.fill")
                                    .font(.title2)
                                    .foregroundStyle(.white)
                                    .frame(width: 52, height: 52)
                                    .background(Color.black.opacity(0.65), in: Circle())
                            }
                        }
                }
                VStack(alignment: .leading, spacing: 3) {
                    if !preview.host.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: preview.isYouTube ? "play.rectangle.fill" : "link")
                                .font(.caption2)
                                .foregroundStyle(preview.isYouTube ? Color.red : Color.secondary)
                            Text(preview.host)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Text(preview.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !preview.description.isEmpty {
                        Text(preview.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground).opacity(0.6))
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.3), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

/// Read-only poll card displaying choices, horizontal percentage bars, and vote total.
struct PollCard: View {
    let poll: PostPoll
    @EnvironmentObject var theme: Theme

    private var maxCount: Int {
        poll.choices.map(\.count).max() ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(poll.choices) { c in
                let pct = poll.totalVotes > 0 ? Double(c.count) / Double(poll.totalVotes) : 0
                let isWinner = poll.totalVotes > 0 && c.count == maxCount
                ZStack(alignment: .leading) {
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: 8)
                            .fill(isWinner ? theme.accent.opacity(0.28) : Color.secondary.opacity(0.16))
                            .frame(width: max(4, geo.size.width * pct))
                    }
                    HStack {
                        Text(c.label)
                            .font(.subheadline.weight(isWinner ? .semibold : .regular))
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        Text("\(Int(round(pct * 100)))%")
                            .font(.subheadline.weight(isWinner ? .semibold : .regular))
                            .monospacedDigit()
                            .foregroundStyle(isWinner ? .primary : .secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .frame(minHeight: 34)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 6) {
                Text("\(poll.totalVotes.formatted()) vote\(poll.totalVotes == 1 ? "" : "s")")
                if poll.isFinal {
                    Text("· Final results")
                } else if let ends = poll.endsAt {
                    if ends <= Date() {
                        Text("· Final results")
                    } else {
                        Text("· Ends \(ends, style: .relative)")
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.top, 2)
        }
        .padding(10)
        .background(Color(.secondarySystemBackground).opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.28), lineWidth: 1))
    }
}

