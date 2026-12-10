import SwiftUI
import UIKit
import Photos

/// Small shared image cache so thumbnails and the full-screen viewer don't re-download.
final class ImageLoader {
    static let shared = ImageLoader()
    private let cache: NSCache<NSURL, UIImage> = {
        let c = NSCache<NSURL, UIImage>()
        c.totalCostLimit = 120 * 1024 * 1024
        c.countLimit = 400
        return c
    }()
    private let lock = NSLock()
    private var inflight: [URL: Task<UIImage?, Never>] = [:]

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.cache.removeAllObjects()
        }
    }

    func cached(_ url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }

    /// Downloads once even if many views ask, and decodes off the main thread so scrolling doesn't hitch.
    func load(_ url: URL) async -> UIImage? {
        if let c = cached(url) { return c }
        lock.lock()
        let task: Task<UIImage?, Never>
        if let t = inflight[url] {
            task = t
        } else {
            task = Task.detached(priority: .userInitiated) { [weak self, cache] in
                defer {
                    if let self {
                        self.lock.lock()
                        self.inflight[url] = nil
                        self.lock.unlock()
                    }
                }
                guard let (data, resp) = try? await URLSession.shared.data(from: url) else { return nil }
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
                guard let raw = UIImage(data: data) else { return nil }
                let img = await raw.byPreparingForDisplay() ?? raw
                let cost = Int(img.size.width * img.scale * img.size.height * img.scale * 4)
                cache.setObject(img, forKey: url as NSURL, cost: cost)
                return img
            }
            inflight[url] = task
        }
        lock.unlock()
        return await task.value
    }

    /// Fetch a batch ahead of time, a few at a time.
    func prefetch(_ urls: [URL]) async {
        let todo = urls.filter { cached($0) == nil }
        await withTaskGroup(of: Void.self) { g in
            var it = todo.makeIterator()
            for _ in 0..<4 { if let u = it.next() { g.addTask { _ = await self.load(u) } } }
            while await g.next() != nil {
                if Task.isCancelled { g.cancelAll(); return }
                if let u = it.next() { g.addTask { _ = await self.load(u) } }
            }
        }
    }

    /// Full-size variant for X media (pbs.twimg.com serves ?name=large) and Bluesky CDN thumbnails.
    static func fullSize(_ url: URL) -> URL {
        let s = url.absoluteString
        if s.contains("/img/feed_thumbnail/") {
            let full = s.replacingOccurrences(of: "/img/feed_thumbnail/", with: "/img/feed_fullsize/")
            if let u = URL(string: full) { return u }
        }
        guard url.host == "pbs.twimg.com", url.path.hasPrefix("/media/"), url.query == nil,
              var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.queryItems = [URLQueryItem(name: "name", value: "large")]
        return c.url ?? url
    }
}

struct CachedImage: View {
    let url: URL
    var fill = false
    var onLoad: ((CGSize) -> Void)? = nil
    @State private var image: UIImage?

    init(url: URL, fill: Bool = false, onLoad: ((CGSize) -> Void)? = nil) {
        self.url = url
        self.fill = fill
        self.onLoad = onLoad
        _image = State(initialValue: ImageLoader.shared.cached(url)) // no gray flash for cached images
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
                    .transition(.opacity)
            } else {
                Color.gray.opacity(0.2)
            }
        }
        .task(id: url) {
            let cached = ImageLoader.shared.cached(url)
            if image !== cached { image = cached }
            if let cached {
                onLoad?(cached.size)
            } else if image == nil {
                let img = await ImageLoader.shared.load(url)
                guard !Task.isCancelled else { return }
                if let img { onLoad?(img.size) }
                withAnimation(.easeIn(duration: 0.15)) { image = img }
            }
        }
    }
}

enum MediaPresentation: Identifiable {
    case gallery(id: UUID = UUID(), urls: [URL], index: Int, sourceFrame: CGRect, cornerRadius: CGFloat)
    case video(id: UUID = UUID(), video: PostVideo, model: VideoPlayerModel, keepPlayingOnDismiss: Bool, sourceFrame: CGRect, cornerRadius: CGFloat)

    var id: UUID {
        switch self {
        case .gallery(let id, _, _, _, _): return id
        case .video(let id, _, _, _, _, _): return id
        }
    }
}

/// Presents photos and videos as an in-app root overlay that expands directly from the tapped frame
/// instead of sliding up from the bottom like a modal sheet.
@MainActor
final class MediaPresenter: ObservableObject {
    static let shared = MediaPresenter()
    @Published var active: MediaPresentation?

    func openGallery(urls: [URL], index: Int, sourceFrame: CGRect, cornerRadius: CGFloat = 12) {
        active = .gallery(urls: urls, index: index, sourceFrame: sourceFrame, cornerRadius: cornerRadius)
    }

    func openVideo(_ video: PostVideo, model: VideoPlayerModel, keepPlayingOnDismiss: Bool, sourceFrame: CGRect, cornerRadius: CGFloat = 12) {
        VideoCoordinator.shared.fullScreenURL = video.url
        active = .video(video: video, model: model, keepPlayingOnDismiss: keepPlayingOnDismiss, sourceFrame: sourceFrame, cornerRadius: cornerRadius)
    }

    func dismiss(id: UUID) {
        if active?.id == id {
            active = nil
        }
    }
}

struct MediaOverlayHost: View {
    @ObservedObject private var presenter = MediaPresenter.shared

    var body: some View {
        ZStack {
            if let item = presenter.active {
                switch item {
                case .gallery(let id, let urls, let index, let sourceFrame, let cornerRadius):
                    GalleryView(
                        urls: urls,
                        index: index,
                        sourceFrame: sourceFrame,
                        cornerRadius: cornerRadius,
                        onDismiss: { presenter.dismiss(id: id) }
                    )
                    .id(id)
                case .video(let id, let video, let model, let keepPlayingOnDismiss, let sourceFrame, let cornerRadius):
                    VideoViewer(
                        video: video,
                        model: model,
                        keepPlayingOnDismiss: keepPlayingOnDismiss,
                        sourceFrame: sourceFrame,
                        cornerRadius: cornerRadius,
                        onDismiss: { presenter.dismiss(id: id) }
                    )
                    .id(id)
                }
            }
        }
        .allowsHitTesting(presenter.active != nil)
    }
}

struct GalleryView: View {
    let urls: [URL]
    let initialIndex: Int
    var sourceFrame: CGRect = .zero
    var cornerRadius: CGFloat = 12
    var onDismiss: (() -> Void)? = nil

    @State var index: Int
    @State private var expanded = false
    @State private var closing = false
    @State private var dragY: CGFloat = 0
    @State private var note: String?
    @Environment(\.dismiss) private var envDismiss

    init(urls: [URL], index: Int, sourceFrame: CGRect = .zero, cornerRadius: CGFloat = 12, onDismiss: (() -> Void)? = nil) {
        self.urls = urls
        self.initialIndex = index
        self.sourceFrame = sourceFrame
        self.cornerRadius = cornerRadius
        self.onDismiss = onDismiss
        _index = State(initialValue: index)
    }

    private var dismissProgress: Double {
        min(Double(abs(dragY)) / 320.0, 1.0)
    }

    private var hasSource: Bool {
        sourceFrame.width > 10 && sourceFrame.height > 10
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
                .opacity(expanded ? max(0.0, 0.92 * (1.0 - dismissProgress)) : 0.0)
                .ignoresSafeArea()

            GeometryReader { fullGeo in
                let fullW = fullGeo.size.width
                let fullH = fullGeo.size.height
                let globalOrigin = fullGeo.frame(in: .global).origin
                let canZoomBack = hasSource && index == initialIndex
                let w = (expanded || !canZoomBack) ? fullW : sourceFrame.width
                let h = (expanded || !canZoomBack) ? fullH : sourceFrame.height
                let cx = (expanded || !canZoomBack) ? fullW / 2 : (sourceFrame.midX - globalOrigin.x)
                let cy = (expanded || !canZoomBack) ? fullH / 2 : (sourceFrame.midY - globalOrigin.y)

                TabView(selection: $index) {
                    ForEach(Array(urls.enumerated()), id: \.offset) { i, u in
                        ZoomableImage(
                            url: u,
                            onDrag: { dragY = $0 },
                            onDragEnd: { dy, vy in
                                if abs(dy) > 85 || abs(vy) > 550 {
                                    close()
                                } else {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { dragY = 0 }
                                }
                            },
                            onSave: { Task { await save() } },
                            onTapBackground: { close() })
                        .tag(i)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: urls.count > 1 ? .automatic : .never))
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: expanded ? 0 : cornerRadius, style: .continuous))
                .scaleEffect(expanded ? (1.0 - CGFloat(dismissProgress) * 0.12) : (canZoomBack ? 1.0 : 0.88))
                .opacity(expanded || canZoomBack ? 1.0 : 0.0)
                .position(x: cx, y: cy)
                .offset(y: expanded ? dragY : 0)
            }
            .ignoresSafeArea()

            HStack(spacing: 10) {
                Button { Task { await save() } } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.headline).foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
                Button { close() } label: {
                    Image(systemName: "xmark")
                        .font(.headline).foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
            }
            .padding(16)
            .opacity(expanded && dragY == 0 ? 1 : 0)
        }
        .overlay(alignment: .bottom) {
            if let note {
                Text(note).font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.black.opacity(0.7), in: Capsule())
                    .padding(.bottom, 40)
                    .transition(.opacity)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                expanded = true
            }
            #if targetEnvironment(macCatalyst)
            MacSwipeBus.shared.setMediaOverlay(
                dismiss: { close() },
                navigate: { step in
                    guard urls.count > 1 else { return }
                    let next = min(max(index + step, 0), urls.count - 1)
                    if next != index {
                        withAnimation(.easeInOut(duration: 0.18)) { index = next }
                    }
                }
            )
            #endif
        }
        .onDisappear {
            #if targetEnvironment(macCatalyst)
            MacSwipeBus.shared.clearMediaOverlay()
            #endif
        }
    }

    private func close() {
        guard !closing else { return }
        closing = true
        withAnimation(.spring(response: 0.26, dampingFraction: 0.9)) {
            expanded = false
            dragY = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            if let onDismiss { onDismiss() } else { envDismiss() }
        }
    }

    private func save() async {
        guard urls.indices.contains(index) else { return }
        let u = urls[index]
        let full = ImageLoader.fullSize(u)
        let fallback = ImageLoader.shared.cached(full) ?? ImageLoader.shared.cached(u)
        if let err = await MediaSaver.saveImage(url: full, fallbackURL: full != u ? u : nil, fallbackImage: fallback) {
            flash(err)
        } else {
            flash("Saved to Photos")
        }
    }

    private func flash(_ s: String) {
        withAnimation { note = s }
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if note == s { withAnimation { note = nil } }
        }
    }
}

enum MediaSaver {
    static func saveImage(url: URL, fallbackURL: URL? = nil, fallbackImage: UIImage? = nil) async -> String? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return "Couldn't save (allow Photos access)"
        }

        var payload = await fetchEncodedImageData(from: url)
        if payload == nil, let fallbackURL {
            payload = await fetchEncodedImageData(from: fallbackURL)
        }
        if payload == nil, let img = fallbackImage {
            payload = img.jpegData(compressionQuality: 0.95) ?? img.pngData()
        }
        guard let data = payload else { return "Couldn't load the image" }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: data, options: nil)
            }
            return nil
        } catch {
            return "Couldn't save: \(error.localizedDescription)"
        }
    }

    static func saveUIImage(_ image: UIImage) async -> String? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return "Couldn't save (allow Photos access)"
        }
        guard let data = image.pngData() ?? image.jpegData(compressionQuality: 0.95) else {
            return "Couldn't encode image"
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: data, options: nil)
            }
            return nil
        } catch {
            return "Couldn't save: \(error.localizedDescription)"
        }
    }

    static func saveVideo(at fileURL: URL) async -> String? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return "Couldn't save (allow Photos access)"
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }
            return nil
        } catch {
            return "Couldn't save: \(error.localizedDescription)"
        }
    }

    private static func fetchEncodedImageData(from url: URL) async -> Data? {
        guard let (raw, resp) = try? await URLSession.shared.data(from: url),
              !raw.isEmpty else { return nil }
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        let mime = (resp as? HTTPURLResponse)?.mimeType?.lowercased() ?? ""
        if mime == "image/jpeg" || mime == "image/png" || mime == "image/heic" || mime == "image/gif" {
            return raw
        }
        if let ui = UIImage(data: raw) {
            return ui.jpegData(compressionQuality: 0.95) ?? ui.pngData()
        }
        return nil
    }
}

/// Pinch and double-tap zoom, pan when zoomed. Shows the already-loaded thumbnail instantly,
/// then swaps in the full-size image.
struct ZoomableImage: UIViewRepresentable {
    let url: URL
    var onDrag: (CGFloat) -> Void = { _ in }
    var onDragEnd: (CGFloat, CGFloat) -> Void = { _, _ in }
    var onSave: () -> Void = {}
    var onTapBackground: () -> Void = {}

    final class ZoomScrollView: UIScrollView {
        var onLayout: (() -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            onLayout?()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ZoomScrollView {
        let sv = ZoomScrollView()
        sv.delegate = context.coordinator
        sv.backgroundColor = .clear
        context.coordinator.parent = self
        sv.minimumZoomScale = 1
        sv.maximumZoomScale = 5
        sv.showsHorizontalScrollIndicator = false
        sv.showsVerticalScrollIndicator = false
        sv.bouncesZoom = true
        let iv = UIImageView()
        iv.backgroundColor = .clear
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = true
        sv.addSubview(iv)
        context.coordinator.imageView = iv
        context.coordinator.scroll = sv
        sv.onLayout = { [weak coord = context.coordinator] in coord?.layout() }
        let dbl = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        dbl.numberOfTapsRequired = 2
        sv.addGestureRecognizer(dbl)

        let single = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTap(_:)))
        single.numberOfTapsRequired = 1
        single.require(toFail: dbl)
        sv.addGestureRecognizer(single)

        // Vertical pan to dismiss (only when not zoomed).
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.delegate = context.coordinator
        sv.addGestureRecognizer(pan)
        // Native long-press menu: appears at the finger, like Photos.
        iv.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))

        let thumb = ImageLoader.shared.cached(url)
        iv.image = thumb
        let full = ImageLoader.fullSize(url)
        let targetURL = url
        context.coordinator.loadTask = Task { @MainActor [weak iv, weak coord = context.coordinator] in
            var img = await ImageLoader.shared.load(full)
            if img == nil, full != targetURL, !Task.isCancelled {
                img = await ImageLoader.shared.load(targetURL)
            }
            guard !Task.isCancelled, let img, let iv else { return }
            iv.image = img
            coord?.layout()
        }
        return sv
    }

    func updateUIView(_ sv: ZoomScrollView, context: Context) { context.coordinator.parent = self; context.coordinator.layout() }

    static func dismantleUIView(_ sv: ZoomScrollView, coordinator: Coordinator) {
        coordinator.loadTask?.cancel()
        coordinator.loadTask = nil
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
        var parent: ZoomableImage?
        weak var imageView: UIImageView?
        weak var scroll: UIScrollView?
        var loadTask: Task<Void, Never>?

        deinit { loadTask?.cancel() }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func layout() {
            guard let sv = scroll, let iv = imageView, sv.bounds.width > 0, sv.bounds.height > 0, sv.zoomScale == 1 else { return }
            if iv.frame != sv.bounds {
                iv.frame = sv.bounds
                sv.contentSize = sv.bounds.size
            }
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer, let sv = scroll else { return true }
            let v = pan.velocity(in: sv)
            return sv.zoomScale <= 1.01 && abs(v.y) > abs(v.x) * 1.1
        }

        func contextMenuInteraction(_ i: UIContextMenuInteraction, configurationForMenuAtLocation l: CGPoint) -> UIContextMenuConfiguration? {
            UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                UIMenu(children: [UIAction(title: "Save to Photos", image: UIImage(systemName: "square.and.arrow.down")) { _ in
                    self?.parent?.onSave()
                }])
            }
        }

        @objc func singleTap(_ g: UITapGestureRecognizer) {
            guard let sv = scroll, let iv = imageView, sv.zoomScale <= 1.01 else { return }
            let pt = g.location(in: iv)
            guard let img = iv.image, img.size.width > 0, img.size.height > 0 else {
                parent?.onTapBackground()
                return
            }
            let b = iv.bounds
            let scale = min(b.width / img.size.width, b.height / img.size.height)
            let fw = img.size.width * scale
            let fh = img.size.height * scale
            let fitted = CGRect(x: (b.width - fw) / 2, y: (b.height - fh) / 2, width: fw, height: fh)
            if !fitted.contains(pt) {
                parent?.onTapBackground()
            }
        }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            guard let sv = scroll else { return }
            switch g.state {
            case .changed: parent?.onDrag(g.translation(in: sv).y)
            case .ended, .cancelled, .failed:
                parent?.onDragEnd(g.translation(in: sv).y, g.velocity(in: sv).y)
            default: break
            }
        }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let sv = scroll else { return }
            if sv.zoomScale > 1 {
                sv.setZoomScale(1, animated: true)
            } else {
                let p = g.location(in: imageView)
                let w = sv.bounds.width / 2.5, h = sv.bounds.height / 2.5
                sv.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
            }
        }
    }
}
