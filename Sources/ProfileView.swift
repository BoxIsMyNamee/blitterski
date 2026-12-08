import SwiftUI

/// Profile screen for a Twitter or Bluesky account, styled with a banner header,
/// overlapping ringed avatar, bio, follower stats, and smooth skeleton loading.
struct ProfileView: View {
    let initialProfile: UserProfile
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @Environment(\.openPost) private var openPost
    @State private var isVisible = true

    var body: some View {
        let profile = store.resolvedProfile(initialProfile)
        let state = store.profileState(for: initialProfile)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header(profile)
                Divider()

                if state.loading && state.posts.isEmpty {
                    ProfileSkeletonList()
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
                } else if state.loadedOnce && state.posts.isEmpty {
                    VStack(spacing: 6) {
                        Text("No posts to show")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        Button("Refresh") { Task { await store.loadProfile(initialProfile) } }
                            .font(.footnote)
                            .foregroundStyle(theme.accent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .transition(.opacity)
                } else {
                    ForEach(state.posts) { p in
                        SwipeRow(liked: p.liked,
                                 onLike: { Task { await store.toggleLike(p) } }) {
                            PostRow(post: p,
                                    onOpen: { openPost(PostRoute(postID: p.id, focusReply: false)) },
                                    onReply: { openPost(PostRoute(postID: p.id, focusReply: true)) })
                                .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14))
                        }
                        Divider()
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: state.loading)
            .animation(.easeOut(duration: 0.2), value: state.posts.count)
        }
        .environment(\.mediaActive, isVisible)
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .navigationTitle(profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.loadProfile(initialProfile) }
        .task(id: initialProfile.id) { await store.loadProfile(initialProfile) }
        .task(id: state.posts.count) {
            let urls = [profile.avatarURL, profile.bannerURL].compactMap { $0 }
                + state.posts.prefix(40).flatMap { p in
                    [p.avatarURL].compactMap { $0 } + p.images + p.videos.compactMap(\.poster)
                }
            await ImageLoader.shared.prefetch(urls)
        }
    }

    private func header(_ p: UserProfile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Banner (or clean subtle gradient fallback)
            ZStack {
                if let banner = p.bannerURL {
                    Color.clear
                        .overlay(CachedImage(url: banner, fill: true))
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [theme.accent.opacity(0.32), theme.accent.opacity(0.08), Color(.secondarySystemBackground)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .frame(height: 120)
            .frame(maxWidth: .infinity)

            // Overlapping avatar + right-aligned network icon
            HStack(alignment: .bottom) {
                Avatar(url: p.avatarURL, size: 76)
                    .padding(3.5)
                    .background(Color(.systemBackground), in: Circle())
                    .offset(y: -36)
                    .padding(.bottom, -36)
                Spacer()
                HStack(spacing: 8) {
                    if let url = profileWebURL(p) {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 32)
                                .background(Color.secondary.opacity(0.14), in: Circle())
                        }
                    }
                    NetworkBadge(network: p.network)
                        .frame(width: 32, height: 32)
                        .background(Color.secondary.opacity(0.14), in: Circle())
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
                Text("@\(p.handle)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if !p.bio.isEmpty {
                    Text(linkified(p.bio))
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
            .padding(.top, 8)
            .padding(.bottom, 14)
        }
    }

    private func profileWebURL(_ p: UserProfile) -> URL? {
        switch p.network {
        case .x: return URL(string: "https://x.com/\(p.handle)")
        case .bluesky: return URL(string: "https://bsky.app/profile/\(p.handle)")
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
