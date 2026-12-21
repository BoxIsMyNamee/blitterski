import SwiftUI

private enum ProfileTab: String, CaseIterable, Identifiable {
    case posts = "Posts"
    case replies = "Replies"
    case media = "Media"
    var id: String { rawValue }
}

/// Dedicated Profile tab showing the user's personal Bluesky profile (never Twitter).
/// On iOS, includes a Settings gear button in the upper-right corner.
struct MyProfileView: View {
    var openSettings: (() -> Void)? = nil
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var nav: Nav
    @EnvironmentObject var theme: Theme
    @State private var path = NavigationPath()

    private struct SettingsRoute: Hashable {}

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let actor = store.bskyDID ?? store.bskyHandle, !actor.isEmpty {
                    let handle = store.bskyHandle ?? actor
                    let display = handle.lowercased() == "handle.invalid" ? "Profile" : "@\(handle)"
                    let me = UserProfile(
                        id: "bsky:\(actor.lowercased())",
                        network: .bluesky,
                        handle: handle,
                        name: display,
                        avatarURL: store.bskyAvatarURL,
                        did: store.bskyDID
                    )
                    ProfileView(initialProfile: me)
                        .safeAreaInset(edge: .bottom) {
                            #if !targetEnvironment(macCatalyst)
                            Color.clear.frame(height: nav.bottomInset > 0 ? 84 : 0)
                            #endif
                        }
                } else {
                    VStack(spacing: 12) {
                        Image("BlueskyLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 40, height: 40)
                        Text("Sign in to Bluesky to view your profile.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Open Settings") {
                            if let openSettings {
                                openSettings()
                            } else {
                                path.append(SettingsRoute())
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("Profile")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
            #if !targetEnvironment(macCatalyst)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        path.append(SettingsRoute())
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 17, weight: .medium))
                    }
                    .accessibilityLabel("Settings")
                }
            }
            #endif
            .navigationDestination(for: PostRoute.self) { PostDetailView(route: $0).toolbar(.hidden, for: .tabBar) }
            .navigationDestination(for: UserProfile.self) { ProfileView(initialProfile: $0).toolbar(.hidden, for: .tabBar) }
            .navigationDestination(for: SettingsRoute.self) { _ in SettingsView(embedded: true).toolbar(.hidden, for: .tabBar) }
        }
        .environment(\.openPost, { path.append($0) })
        .environment(\.openProfile, { path.append($0) })
        .onChange(of: path.count) { count in if nav.tab == 3 { nav.hideBars = count > 0 } }
        .onChange(of: nav.tab) { t in if t == 3 { nav.hideBars = !path.isEmpty } }
        .onChange(of: nav.scrollToTop) { _ in
            if nav.tab == 3 && !path.isEmpty { path = NavigationPath() }
        }
        #if targetEnvironment(macCatalyst)
        .onReceive(NotificationCenter.default.publisher(for: .macNavigateBack)) { _ in
            if nav.tab == 3 && !path.isEmpty { path.removeLast() }
        }
        #endif
    }
}

/// Full-featured profile screen for a Twitter or Bluesky account:
/// edge-to-edge tappable banner, overlapping ringed tappable PFP (both expand in-place to full-res),
/// bio with links, follower/following/post stats, and Posts / Replies / Media tabs.
struct ProfileView: View {
    let initialProfile: UserProfile
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @Environment(\.openPost) private var openPost
    @State private var isVisible = true
    @State private var selectedTab: ProfileTab = .posts

    var body: some View {
        let profile = store.resolvedProfile(initialProfile)
        let state = store.profileState(for: initialProfile)
        let filtered = filteredPosts(from: state.posts)

        ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 0) {
                header(profile)
                tabBar
                Divider()

                if state.loading && state.posts.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Loading posts…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                    .transition(.opacity)
                } else if let err = state.error, state.posts.isEmpty {
                    VStack(spacing: 10) {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                        Button("Try again") { Task { await store.loadProfile(initialProfile) } }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(28)
                    .transition(.opacity)
                } else if state.loadedOnce && filtered.isEmpty {
                    VStack(spacing: 6) {
                        Text(emptyMessage)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        Button("Refresh") { Task { await store.loadProfile(initialProfile) } }
                            .font(.footnote)
                            .foregroundStyle(theme.accent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .transition(.opacity)
                } else if selectedTab == .media {
                    mediaGrid(filtered)
                        .transition(.opacity)
                } else {
                    let lastID = filtered.last?.id
                    ForEach(filtered) { p in
                        SwipeRow(liked: p.liked,
                                 onLike: { Task { await store.toggleLike(p) } }) {
                            PostRow(post: p,
                                    onOpen: { openPost(PostRoute(postID: p.id, focusReply: false)) },
                                    onReply: { openPost(PostRoute(postID: p.id, focusReply: true)) })
                                .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14))
                        }
                        .onAppear {
                            if p.id == lastID {
                                Task { await store.loadMoreProfile(initialProfile) }
                            }
                        }
                        Divider()
                    }
                    .transition(.opacity)
                    if state.loading && !filtered.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                }
            }
            .animation(.easeOut(duration: 0.2), value: state.loading)
            .animation(.easeOut(duration: 0.2), value: selectedTab)
            .animation(.easeOut(duration: 0.2), value: filtered.count)
        }
        .environment(\.mediaActive, isVisible)
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .navigationTitle(profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.loadProfile(initialProfile) }
        .task(id: initialProfile.id) { await store.loadProfile(initialProfile) }
        .task(id: state.posts.count) {
            let urls = [profile.avatarURL, profile.fullResAvatarURL, profile.bannerURL, profile.fullResBannerURL].compactMap { $0 }
                + state.posts.prefix(40).flatMap { p in
                    [p.avatarURL].compactMap { $0 } + p.images + p.videos.compactMap(\.poster)
                }
            await ImageLoader.shared.prefetch(urls)
        }
    }

    private func filteredPosts(from posts: [Post]) -> [Post] {
        switch selectedTab {
        case .posts:
            let nonReplies = posts.filter { !$0.isReply }
            return nonReplies.isEmpty ? posts : nonReplies
        case .replies:
            return posts
        case .media:
            return posts.filter { !$0.images.isEmpty || !$0.videos.isEmpty }
        }
    }

    private var emptyMessage: String {
        switch selectedTab {
        case .posts: return "No posts to show"
        case .replies: return "No replies to show"
        case .media: return "No media posts yet"
        }
    }

    private func header(_ p: UserProfile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Tappable full-width banner -> expands in-place to full-res
            ZStack {
                if let banner = p.bannerURL {
                    Color.clear
                        .overlay(CachedImage(url: banner, fill: true))
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [Color.secondary.opacity(0.16), Color.secondary.opacity(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .frame(height: 144)
            .frame(maxWidth: .infinity)
            .overlay {
                GeometryReader { geo in
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let url = p.fullResBannerURL {
                                MediaPresenter.shared.openGallery(
                                    urls: [url],
                                    index: 0,
                                    sourceFrame: geo.frame(in: .global),
                                    cornerRadius: 0
                                )
                            }
                        }
                }
            }

            // Overlapping tappable avatar -> expands in-place to full-res
            HStack(alignment: .bottom) {
                Avatar(url: p.avatarURL, size: 82)
                    .padding(3.5)
                    .background(Color(.systemBackground), in: Circle())
                    .overlay {
                        GeometryReader { geo in
                            Color.clear
                                .contentShape(Circle())
                                .onTapGesture {
                                    if let url = p.fullResAvatarURL {
                                        MediaPresenter.shared.openGallery(
                                            urls: [url],
                                            index: 0,
                                            sourceFrame: geo.frame(in: .global),
                                            cornerRadius: 41
                                        )
                                    }
                                }
                        }
                    }
                    .offset(y: -40)
                    .padding(.bottom, -40)

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        UIPasteboard.general.string = "@\(p.handle)"
                        store.toast = "Copied @\(p.handle)"
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .background(Color.secondary.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)

                    if let url = profileWebURL(p) {
                        ShareLink(item: url) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 34, height: 34)
                                .background(Color.secondary.opacity(0.14), in: Circle())
                        }
                        .buttonStyle(.plain)
                        Link(destination: url) {
                            Image(systemName: "safari")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 34, height: 34)
                                .background(Color.secondary.opacity(0.14), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }

                    NetworkBadge(network: p.network)
                        .frame(width: 34, height: 34)
                        .background(Color.secondary.opacity(0.14), in: Circle())

                    let canFollowBsky = p.network == .bluesky && (p.did?.isEmpty == false)
                        && store.bskyDID != nil && p.did != store.bskyDID
                    let canFollowX = p.network == .x && store.xConnected && !p.handle.isEmpty
                    if canFollowBsky || canFollowX {
                        Button {
                            Task { await store.toggleFollow(p) }
                        } label: {
                            Text(p.isFollowing ? "Following" : "Follow")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(p.isFollowing ? Color.primary : Color.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(
                                    p.isFollowing ? Color.secondary.opacity(0.18) : theme.accent,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 10)
            }
            .padding(.horizontal, 14)

            // Name, handle, bio, and stats
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text(p.name)
                        .font(.title2.weight(.bold))
                        .lineLimit(1)
                    if p.verified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.subheadline)
                            .foregroundStyle(theme.accent)
                    }
                }
                HStack(spacing: 8) {
                    if p.isInvalidHandle {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.caption)
                            Text("Invalid Handle")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35), lineWidth: 1))
                    } else {
                        Text("@\(p.handle)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if p.followedBy {
                        Text("Follows you")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }

                if !p.bio.isEmpty {
                    RichText(text: p.bio, network: p.network)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }

                if p.followingCount != nil || p.followersCount != nil || p.postsCount != nil {
                    HStack(spacing: 16) {
                        if let fg = p.followingCount { stat(fg, "Following") }
                        if let fl = p.followersCount { stat(fl, "Followers") }
                        if let pc = p.postsCount { stat(pc, "Posts") }
                    }
                    .font(.subheadline)
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 12)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(ProfileTab.allCases) { tab in
                let active = selectedTab == tab
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { selectedTab = tab }
                } label: {
                    VStack(spacing: 8) {
                        Text(tab.rawValue)
                            .font(.subheadline.weight(active ? .semibold : .regular))
                            .foregroundStyle(active ? .primary : .secondary)
                        Capsule()
                            .fill(active ? theme.accent : Color.clear)
                            .frame(height: 2.5)
                            .padding(.horizontal, 18)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func mediaGrid(_ posts: [Post]) -> some View {
        let cols = [
            GridItem(.flexible(), spacing: 2),
            GridItem(.flexible(), spacing: 2),
            GridItem(.flexible(), spacing: 2),
        ]
        return LazyVGrid(columns: cols, spacing: 2) {
            ForEach(posts) { post in
                let thumbURL = post.images.first ?? post.videos.first?.poster
                let isVideo = !post.videos.isEmpty
                let extraCount = post.images.count > 1 ? post.images.count : 0
                Button {
                    openPost(PostRoute(postID: post.id, focusReply: false))
                } label: {
                    Color.secondary.opacity(0.15)
                        .aspectRatio(1, contentMode: .fit)
                        .overlay {
                            if let thumbURL {
                                CachedImage(url: thumbURL, fill: true)
                            } else {
                                Image(systemName: isVideo ? "video.fill" : "photo")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .clipped()
                        .overlay(alignment: .topTrailing) {
                            if isVideo {
                                Image(systemName: "play.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.white)
                                    .padding(5)
                                    .background(Color.black.opacity(0.6), in: Circle())
                                    .padding(6)
                            } else if extraCount > 1 {
                                Text("\(extraCount)")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.black.opacity(0.6), in: Capsule())
                                    .padding(6)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 2)
    }

    private func profileWebURL(_ p: UserProfile) -> URL? {
        switch p.network {
        case .x: return URL(string: "https://x.com/\(p.handle)")
        case .bluesky: return URL(string: "https://bsky.app/profile/\(p.bskyActor)")
        }
    }

    private func stat(_ n: Int, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(n == 0 ? "0" : compact(n)).fontWeight(.bold)
            Text(label).foregroundStyle(.secondary)
        }
    }
}

private struct ProfileSkeletonList: View {
    @State private var pulse = false
    private let rows: [(CGFloat, CGFloat, CGFloat?)] = [
        (115, 0.90, 0.62),
        (95, 0.80, 0.45),
        (125, 0.86, nil),
    ]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 10) {
                    Circle().fill(Color.secondary.opacity(0.18)).frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 8) {
                        Capsule().fill(Color.secondary.opacity(0.22)).frame(width: row.0, height: 12)
                        GeometryReader { geo in
                            VStack(alignment: .leading, spacing: 7) {
                                Capsule().fill(Color.secondary.opacity(0.16)).frame(width: geo.size.width * row.1, height: 12)
                                if let w2 = row.2 {
                                    Capsule().fill(Color.secondary.opacity(0.14)).frame(width: geo.size.width * w2, height: 12)
                                }
                            }
                        }
                        .frame(height: row.2 == nil ? 16 : 34)
                    }
                }
                .padding(EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14))
                Divider()
            }
        }
        .opacity(pulse ? 0.45 : 0.95)
        .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
        .onAppear { pulse = true }
    }
}
