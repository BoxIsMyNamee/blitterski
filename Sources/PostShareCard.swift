import SwiftUI
import UIKit

enum PostShareStyle: String, CaseIterable, Identifiable {
    case backdrop = "Backdrop"
    case dark = "Dark"
    case light = "Light"
    var id: String { rawValue }
}

struct PostShareAssets {
    var avatar: UIImage?
    var images: [UIImage] = []
    var videoPoster: UIImage?
    var quoteAvatar: UIImage?
    var quoteImage: UIImage?
    var linkThumb: UIImage?

    var backdropImage: UIImage? {
        images.first ?? videoPoster ?? quoteImage ?? linkThumb ?? avatar
    }
}

/// Renders a post as a clean, shareable photo card (blurred backdrop + full text + media + quote + timestamp).
/// All images are passed in preloaded so `ImageRenderer` captures everything synchronously.
struct PostShareCardView: View {
    let post: Post
    let assets: PostShareAssets
    let style: PostShareStyle
    let showCounts: Bool

    private var isLight: Bool { style == .light }
    private var primaryText: Color { isLight ? Color(white: 0.08) : .white }
    private var secondaryText: Color { isLight ? Color(white: 0.42) : .white.opacity(0.65) }
    private var subtleFill: Color { isLight ? Color.black.opacity(0.05) : Color.white.opacity(0.09) }
    private var subtleBorder: Color { isLight ? Color.black.opacity(0.09) : Color.white.opacity(0.12) }

    private var bodyFont: Font {
        switch post.text.count {
        case ..<160: return .system(size: 19, weight: .regular)
        case ..<400: return .system(size: 16.5, weight: .regular)
        case ..<850: return .system(size: 14.5, weight: .regular)
        default: return .system(size: 13, weight: .regular)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerView

            if !post.text.isEmpty {
                Text(post.text)
                    .font(bodyFont)
                    .foregroundStyle(primaryText)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !assets.images.isEmpty {
                imagesGridView
            } else if let poster = assets.videoPoster {
                videoPosterView(poster)
            }

            if let quote = post.quote {
                quoteView(quote)
            }

            if assets.images.isEmpty, assets.videoPoster == nil, post.quote == nil, let lp = post.linkPreview {
                linkPreviewView(lp)
            }

            footerView
        }
        .padding(22)
        .frame(width: 390, alignment: .leading)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(subtleBorder, lineWidth: 1)
        )
    }

    private var headerView: some View {
        HStack(spacing: 12) {
            Group {
                if let avatar = assets.avatar {
                    Image(uiImage: avatar)
                        .resizable()
                        .scaledToFill()
                } else {
                    Circle().fill(subtleFill)
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(post.authorName)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
                Text("@\(post.authorHandle)")
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle(secondaryText)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            NetworkBadge(network: post.network)
                .scaleEffect(1.2)
        }
    }

    @ViewBuilder
    private var imagesGridView: some View {
        let imgs = Array(assets.images.prefix(4))
        if imgs.count == 1, let first = imgs.first {
            let ratio = max(0.65, min(1.9, first.size.width / max(first.size.height, 1)))
            Image(uiImage: first)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity)
                .aspectRatio(ratio, contentMode: .fit)
                .frame(maxHeight: 380)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else if imgs.count == 2 {
            HStack(spacing: 6) {
                ForEach(0..<2, id: \.self) { i in
                    Image(uiImage: imgs[i])
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity)
                        .frame(height: 185)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        } else {
            let top = Array(imgs.prefix(2))
            let bottom = Array(imgs.dropFirst(2))
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(0..<top.count, id: \.self) { i in
                        Image(uiImage: top[i])
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity)
                            .frame(height: 145)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                HStack(spacing: 6) {
                    ForEach(0..<bottom.count, id: \.self) { i in
                        Image(uiImage: bottom[i])
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity)
                            .frame(height: 145)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
            }
        }
    }

    private func videoPosterView(_ poster: UIImage) -> some View {
        let ratio = max(0.75, min(1.85, poster.size.width / max(poster.size.height, 1)))
        return ZStack {
            Image(uiImage: poster)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity)
                .aspectRatio(ratio, contentMode: .fit)
                .frame(maxHeight: 320)
                .clipped()
            Circle()
                .fill(.black.opacity(0.55))
                .frame(width: 52, height: 52)
                .overlay(
                    Image(systemName: "play.fill")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: 2)
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func quoteView(_ q: QuotedPost) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Group {
                    if let qa = assets.quoteAvatar {
                        Image(uiImage: qa).resizable().scaledToFill()
                    } else {
                        Circle().fill(subtleFill)
                    }
                }
                .frame(width: 20, height: 20)
                .clipShape(Circle())

                Text(q.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
                Text("@\(q.handle)")
                    .font(.system(size: 12.5))
                    .foregroundStyle(secondaryText)
                    .lineLimit(1)
            }
            if !q.text.isEmpty {
                Text(q.text)
                    .font(.system(size: 14))
                    .foregroundStyle(primaryText.opacity(0.92))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let qImg = assets.quoteImage {
                let ratio = max(0.65, min(1.9, qImg.size.width / max(qImg.size.height, 1)))
                Image(uiImage: qImg)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity)
                    .aspectRatio(ratio, contentMode: .fit)
                    .frame(maxHeight: 280)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(subtleFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(subtleBorder, lineWidth: 1)
        )
    }

    private func linkPreviewView(_ lp: LinkPreview) -> some View {
        HStack(spacing: 10) {
            if let thumb = assets.linkThumb {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 64, height: 64)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(lp.host)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(secondaryText)
                    .lineLimit(1)
                Text(lp.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(primaryText)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(subtleFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(subtleBorder, lineWidth: 1)
        )
    }

    private var footerView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(subtleBorder)

            HStack(spacing: 8) {
                Text(Self.dateFormatter.string(from: post.createdAt))
                    .font(.system(size: 12.5))
                    .foregroundStyle(secondaryText)
                Spacer(minLength: 8)
                Text(post.network == .x ? "Twitter" : "Bluesky")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(secondaryText)
            }

            if showCounts && (post.replyCount > 0 || post.repostCount > 0 || post.likeCount > 0) {
                HStack(spacing: 16) {
                    if post.replyCount > 0 {
                        statItem(icon: "bubble.right", count: post.replyCount)
                    }
                    if post.repostCount > 0 {
                        statItem(icon: "arrow.2.squarepath", count: post.repostCount)
                    }
                    if post.likeCount > 0 {
                        statItem(icon: "heart", count: post.likeCount)
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private func statItem(icon: String, count: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
            Text(Self.formatCount(count))
                .font(.system(size: 12.5, weight: .medium))
                .monospacedDigit()
        }
        .foregroundStyle(secondaryText)
    }

    @ViewBuilder
    private var cardBackground: some View {
        switch style {
        case .backdrop:
            ZStack {
                Color(white: 0.08)
                if let bg = assets.backdropImage {
                    Image(uiImage: bg)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: 44)
                        .opacity(0.45)
                }
                LinearGradient(
                    colors: [.black.opacity(0.22), .black.opacity(0.68)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        case .dark:
            Color(white: 0.09)
        case .light:
            Color(white: 0.98)
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a · MMM d, yyyy"
        return f
    }()

    private static func formatCount(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }
}

/// Preview sheet for "Save post as photo": renders the card, lets the user pick style / stats,
/// save directly to Photos, or open the native iOS share sheet with just the image.
struct PostShareSheet: View {
    let post: Post
    @EnvironmentObject var store: FeedStore
    @EnvironmentObject var theme: Theme
    @Environment(\.dismiss) private var dismiss

    @State private var assets = PostShareAssets()
    @State private var assetsLoaded = false
    @State private var renderedImage: UIImage?
    @State private var style: PostShareStyle = .backdrop
    @State private var showCounts = true
    @State private var saving = false
    @State private var savedOK = false
    @State private var saveError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 16) {
                        if let img = renderedImage {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
                        } else {
                            ProgressView("Rendering post…")
                                .frame(height: 280)
                        }
                    }
                    .padding(20)
                }

                Divider()

                VStack(spacing: 12) {
                    Picker("Style", selection: $style) {
                        ForEach(PostShareStyle.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)

                    Toggle("Show engagement counts", isOn: $showCounts)
                        .font(.subheadline)

                    if let saveError {
                        Text(saveError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }

                    HStack(spacing: 12) {
                        Button {
                            Task { await saveToPhotos() }
                        } label: {
                            HStack(spacing: 6) {
                                if saving {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: savedOK ? "checkmark.circle.fill" : "square.and.arrow.down")
                                }
                                Text(savedOK ? "Saved to Photos" : "Save to Photos")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(savedOK ? .green : theme.accent)
                        .disabled(renderedImage == nil || saving)

                        Button {
                            if let img = renderedImage { shareImage(img) }
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.headline)
                                .padding(.vertical, 12)
                                .padding(.horizontal, 16)
                        }
                        .buttonStyle(.bordered)
                        .disabled(renderedImage == nil)
                    }
                }
                .padding(16)
            }
            .navigationTitle("Save Post as Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task { await loadAndRender() }
        .onChange(of: style) { _ in
            savedOK = false
            if assetsLoaded { renderImage() }
        }
        .onChange(of: showCounts) { _ in
            savedOK = false
            if assetsLoaded { renderImage() }
        }
    }

    private func loadAndRender() async {
        var loaded = PostShareAssets()
        if let avatarURL = post.avatarURL {
            loaded.avatar = await ImageLoader.shared.load(avatarURL)
        }
        if !post.images.isEmpty {
            var imgs: [UIImage] = []
            for url in post.images.prefix(4) {
                if let img = await ImageLoader.shared.load(url) {
                    imgs.append(img)
                }
            }
            loaded.images = imgs
        } else if let posterURL = post.videos.first?.poster {
            loaded.videoPoster = await ImageLoader.shared.load(posterURL)
        }
        if let q = post.quote {
            if let qa = q.avatar {
                loaded.quoteAvatar = await ImageLoader.shared.load(qa)
            }
            if let qImgURL = q.images.first ?? q.videos.first?.poster {
                loaded.quoteImage = await ImageLoader.shared.load(qImgURL)
            }
        }
        if let thumbURL = post.linkPreview?.thumb {
            loaded.linkThumb = await ImageLoader.shared.load(thumbURL)
        }
        assets = loaded
        assetsLoaded = true
        renderImage()
    }

    private func renderImage() {
        let card = PostShareCardView(
            post: post,
            assets: assets,
            style: style,
            showCounts: showCounts
        )
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        renderer.isOpaque = false
        renderedImage = renderer.uiImage
    }

    private func saveToPhotos() async {
        guard let img = renderedImage, !saving else { return }
        saving = true
        saveError = nil
        let err = await MediaSaver.saveUIImage(img)
        saving = false
        if let err {
            saveError = err
        } else {
            savedOK = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            store.toast = "Saved post to Photos"
        }
    }

    private func shareImage(_ img: UIImage) {
        let vc = UIActivityViewController(activityItems: [img], applicationActivities: nil)
        guard let top = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController else { return }
        var presenter = top
        while let p = presenter.presentedViewController { presenter = p }
        vc.popoverPresentationController?.sourceView = presenter.view
        presenter.present(vc, animated: true)
    }
}
