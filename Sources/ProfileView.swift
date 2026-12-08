import SwiftUI

/// Profile screen for a Twitter or Bluesky account, showing bio, stats, and recent posts.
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
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                } else if let err = state.error, state.posts.isEmpty {
                    VStack(spacing: 8) {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                        Button("Try again") { Task { await store.loadProfile(initialProfile) } }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                } else if state.loadedOnce && state.posts.isEmpty {
                    Text("No posts found.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                }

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
            }
        }
        .environment(\.mediaActive, isVisible)
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .navigationTitle("@\(profile.handle)")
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
        VStack(alignment: .leading, spacing: 10) {
            if let banner = p.bannerURL {
                Color.clear
                    .frame(height: 110)
                    .overlay(CachedImage(url: banner, fill: true))
                    .clipped()
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 12) {
                    Avatar(url: p.avatarURL, size: 64)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(p.name)
                                .font(.title3.weight(.bold))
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
                    }
                    Spacer()
                    NetworkBadge(network: p.network)
                }

                if !p.bio.isEmpty {
                    Text(linkified(p.bio))
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if p.followingCount != nil || p.followersCount != nil || p.postsCount != nil {
                    HStack(spacing: 14) {
                        if let fg = p.followingCount {
                            stat(fg, "following")
                        }
                        if let fl = p.followersCount {
                            stat(fl, "followers")
                        }
                        if let pc = p.postsCount {
                            stat(pc, "posts")
                        }
                    }
                    .font(.footnote)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, p.bannerURL == nil ? 14 : 6)
            .padding(.bottom, 12)
        }
    }

    private func stat(_ n: Int, _ label: String) -> some View {
        HStack(spacing: 3) {
            Text(n == 0 ? "0" : compact(n)).fontWeight(.semibold)
            Text(label).foregroundStyle(.secondary)
        }
    }
}
