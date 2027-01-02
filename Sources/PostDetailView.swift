import SwiftUI
import PhotosUI
import UIKit

struct PostDetailView: View {
    let route: PostRoute
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @Environment(\.openPost) private var openPost
    @Environment(\.openProfile) private var openProfile
    @State private var text = ""
    @State private var replyPickerItems: [PhotosPickerItem] = []
    @State private var replyPhotos: [PickedPhoto] = []
    @State private var sending = false
    @State private var error: String?
    @State private var isVisible = true
    @State private var didAutoFocus = false
    @FocusState private var focused: Bool
    @ObservedObject private var prefs = AppPrefs.shared

    var body: some View {
        Group {
            if let post = store.post(id: route.postID) {
                content(post)
            } else {
                Text("Post unavailable").foregroundStyle(.secondary)
            }
        }
        .environment(\.mediaActive, isVisible)
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .navigationTitle("Post")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func content(_ post: Post) -> some View {
        let parents = store.parents(for: post)
        let replies = store.replies(for: post)
        return ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !parents.isEmpty {
                    ForEach(Array(parents.enumerated()), id: \.element.id) { idx, p in
                        SwipeRow(liked: p.liked,
                                 onLike: { Task { await store.toggleLike(p) } }) {
                            PostRow(post: p,
                                    onOpen: { openPost(PostRoute(postID: p.id, focusReply: false)) },
                                    onReply: { openPost(PostRoute(postID: p.id, focusReply: true)) },
                                    threadLineAbove: idx > 0,
                                    threadLineBelow: true)
                                .padding(EdgeInsets(top: idx > 0 ? 0 : 12, leading: 14, bottom: 0, trailing: 14))
                        }
                    }
                    .environment(\.autoplayVideo, false)
                }

                SwipeRow(liked: post.liked,
                         onLike: { Task { await store.toggleLike(post) } }) {
                    VStack(alignment: .leading, spacing: 12) {
                        authorRow(post)
                        if !post.text.isEmpty {
                            RichText(text: post.text, network: post.network)
                                .font(.system(size: prefs.detailFontSize))
                                .fixedSize(horizontal: false, vertical: true)
                            PostTranslationView(post: post, showWhenForeignOnly: true)
                        }
                        if let poll = post.poll { PollCard(poll: poll) }
                        if !post.images.isEmpty || !post.videos.isEmpty {
                            PostMediaSection(images: post.images, videos: post.videos, imageRatio: post.imageRatio)
                        }
                        if let q = post.quote { QuoteCard(quote: q) }
                        if post.images.isEmpty && post.videos.isEmpty && post.quote == nil && post.poll == nil {
                            PostLinkPreview(post: post)
                        }
                        Text(post.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.footnote).foregroundStyle(.secondary)

                        Divider()
                        counts(post)
                        Divider()
                        PostActions(post: post, onReply: { focused = true })
                        Divider()

                        composer(post)
                        if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                    }
                    .padding(14)
                }

                Divider()

                if replies.loading && replies.posts.isEmpty {
                    ReplySkeletonList()
                        .transition(.opacity)
                } else if let e = replies.error, replies.posts.isEmpty {
                    VStack(spacing: 8) {
                        Text(e).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                        Button("Try again") { Task { await store.loadThread(post) } }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .padding(.horizontal, 16)
                    .transition(.opacity)
                } else if replies.loadedOnce && replies.posts.isEmpty {
                    Text("No replies yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                        .transition(.opacity)
                } else {
                    let list = replies.posts
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, r in
                        let prev = i > 0 ? list[i - 1] : nil
                        let next = i + 1 < list.count ? list[i + 1] : nil
                        let connectsAbove = (prev != nil) && (r.replyParentID == prev?.id)
                        let connectsBelow = (next != nil) && (next?.replyParentID == r.id)
                        SwipeRow(liked: r.liked,
                                 onLike: { Task { await store.toggleLike(r) } }) {
                            PostRow(post: r,
                                    onOpen: { openPost(PostRoute(postID: r.id, focusReply: false)) },
                                    onReply: { openPost(PostRoute(postID: r.id, focusReply: true)) },
                                    threadLineAbove: connectsAbove,
                                    threadLineBelow: connectsBelow)
                                .padding(EdgeInsets(
                                    top: connectsAbove ? 0 : 10,
                                    leading: 14,
                                    bottom: connectsBelow ? 0 : 10,
                                    trailing: 14
                                ))
                        }
                        if !connectsBelow {
                            Divider()
                        }
                    }
                    .environment(\.autoplayVideo, false)
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.22), value: replies.loading)
            .animation(.easeOut(duration: 0.22), value: replies.posts.count)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await store.loadThread(post) }
        .task(id: post.id) { await store.loadThread(post) }
        .task(id: parents.count + replies.posts.count) {
            let all = parents + replies.posts
            let urls = all.prefix(40).flatMap { p in
                [p.avatarURL].compactMap { $0 } + p.images + p.videos.compactMap(\.poster)
            }
            await ImageLoader.shared.prefetch(urls)
        }
        .onAppear {
            if route.focusReply && !didAutoFocus {
                didAutoFocus = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { focused = true }
            }
        }
    }

    private func authorRow(_ post: Post) -> some View {
        HStack(spacing: 10) {
            Button { openProfile(post.authorProfile) } label: {
                HStack(spacing: 10) {
                    Avatar(url: post.avatarURL, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(post.authorName).font(.headline).lineLimit(1)
                        Text("@\(post.authorHandle)").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
            NetworkBadge(network: post.network)
        }
    }

    private func counts(_ post: Post) -> some View {
        HStack(spacing: 16) {
            countLabel(post.replyCount, "replies")
            countLabel(post.repostCount, "reposts")
            countLabel(post.likeCount, "likes")
        }
        .font(.subheadline)
    }

    private func countLabel(_ n: Int, _ word: String) -> some View {
        HStack(spacing: 4) {
            Text("\(n)").fontWeight(.bold)
            Text(word).foregroundStyle(.secondary)
        }
    }

    private func composer(_ post: Post) -> some View {
        let limit = post.network == .x ? 280 : 300
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasContent = !trimmed.isEmpty || (post.network == .bluesky && !replyPhotos.isEmpty)
        return VStack(alignment: .trailing, spacing: 6) {
            if post.network == .bluesky && !replyPhotos.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(replyPhotos) { p in
                            ZStack(alignment: .topTrailing) {
                                Image(uiImage: p.image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 72, height: 72)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                Button {
                                    replyPhotos.removeAll { $0.id == p.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(.white, .black.opacity(0.75))
                                }
                                .padding(3)
                            }
                        }
                    }
                }
            }
            HStack(alignment: .top, spacing: 8) {
                if post.network == .bluesky {
                    PhotosPicker(
                        selection: $replyPickerItems,
                        maxSelectionCount: max(1, 4 - replyPhotos.count),
                        matching: .images
                    ) {
                        Image(systemName: "photo")
                            .font(.headline)
                            .foregroundStyle(replyPhotos.count >= 4 ? Color.secondary : theme.accent)
                            .frame(width: 34, height: 38)
                    }
                    .disabled(replyPhotos.count >= 4)
                    .onChange(of: replyPickerItems) { items in
                        guard !items.isEmpty else { return }
                        Task {
                            for item in items {
                                guard replyPhotos.count < 4 else { break }
                                if let data = try? await item.loadTransferable(type: Data.self),
                                   let img = UIImage(data: data) {
                                    replyPhotos.append(PickedPhoto(image: img))
                                }
                            }
                            replyPickerItems = []
                        }
                    }
                }
                TextField("Reply to @\(post.authorHandle)", text: $text, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($focused)
                    .padding(10)
                    .background(Color.gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                Button {
                    send(post)
                } label: {
                    if sending { ProgressView() } else { Text("Reply").fontWeight(.semibold) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(sending || !hasContent || text.count > limit)
            }
            if !text.isEmpty {
                Text("\(text.count)/\(limit)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(text.count > limit ? Color.red : Color.secondary)
            }
        }
    }

    private func send(_ post: Post) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let uploads = post.network == .bluesky ? replyPhotos.compactMap { $0.toUploadImage() } : []
        Task {
            sending = true
            error = nil
            do {
                try await store.reply(to: post, text: body, images: uploads)
                text = ""
                replyPhotos = []
                focused = false
            } catch {
                self.error = error.localizedDescription
            }
            sending = false
        }
    }
}

/// Subtle pulsing reply placeholders shown while replies load.
private struct ReplySkeletonList: View {
    @State private var pulse = false

    private let rows: [(nameW: CGFloat, line1W: CGFloat, line2W: CGFloat?)] = [
        (110, 0.92, 0.65),
        (85, 0.78, nil),
        (130, 0.88, 0.48),
    ]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(Color.secondary.opacity(0.18))
                        .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Capsule()
                                .fill(Color.secondary.opacity(0.22))
                                .frame(width: row.nameW, height: 12)
                            Capsule()
                                .fill(Color.secondary.opacity(0.14))
                                .frame(width: 68, height: 11)
                        }
                        GeometryReader { geo in
                            VStack(alignment: .leading, spacing: 7) {
                                Capsule()
                                    .fill(Color.secondary.opacity(0.16))
                                    .frame(width: geo.size.width * row.line1W, height: 12)
                                if let w2 = row.line2W {
                                    Capsule()
                                        .fill(Color.secondary.opacity(0.14))
                                        .frame(width: geo.size.width * w2, height: 12)
                                }
                            }
                        }
                        .frame(height: row.line2W == nil ? 16 : 34)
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
