import SwiftUI
import AVFoundation
import AVKit
import Combine
import UIKit

/// Global mute, volume & subtitle preferences. All persist across videos and app launches.
final class VideoPrefs: ObservableObject {
    static let shared = VideoPrefs()

    @Published var muted: Bool {
        didSet {
            UserDefaults.standard.set(muted, forKey: "video.muted")
            applySession(forPiP: false, unmuted: !muted)
        }
    }

    @Published var volume: Float {
        didSet {
            UserDefaults.standard.set(volume, forKey: "video.volume")
            if volume > 0.01 {
                lastNonZeroVolume = volume
                UserDefaults.standard.set(volume, forKey: "video.lastVolume")
            }
        }
    }

    @Published var captionsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(captionsEnabled, forKey: "video.captions")
        }
    }

    private var lastNonZeroVolume: Float
    private var hasExclusiveAudio = false

    var speakerIcon: String {
        speakerIcon(forMuted: muted)
    }

    func speakerIcon(forMuted isMuted: Bool) -> String {
        if isMuted || volume <= 0.01 { return "speaker.slash.fill" }
        if volume < 0.35 { return "speaker.wave.1.fill" }
        if volume < 0.72 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    init() {
        let savedMuted = UserDefaults.standard.object(forKey: "video.muted") as? Bool ?? true
        let savedVol = UserDefaults.standard.object(forKey: "video.volume") as? Float ?? 1.0
        let savedLast = UserDefaults.standard.object(forKey: "video.lastVolume") as? Float ?? max(savedVol, 0.5)
        self.muted = savedMuted
        self.volume = min(max(savedVol, 0), 1)
        self.lastNonZeroVolume = min(max(savedLast, 0.1), 1)
        self.captionsEnabled = UserDefaults.standard.object(forKey: "video.captions") as? Bool ?? false
        // Always start in mix-with-others ambient mode so launching the app never pauses background music.
        applySession(forPiP: false, unmuted: false)
    }

    func setVolume(_ v: Float) {
        let clamped = min(max(v, 0), 1)
        volume = clamped
        if clamped <= 0.01 {
            if !muted { muted = true }
        } else {
            if muted { muted = false }
        }
    }

    func toggleMute() {
        if muted {
            if volume <= 0.01 {
                volume = max(lastNonZeroVolume, 0.25)
            }
            muted = false
        } else {
            muted = true
        }
    }

    func applySession(forPiP: Bool = false, unmuted: Bool = false) {
        let s = AVAudioSession.sharedInstance()
        if unmuted {
            try? s.setCategory(.playback, mode: .moviePlayback, options: [])
            try? s.setActive(true)
            hasExclusiveAudio = true
        } else if forPiP {
            if hasExclusiveAudio {
                try? s.setActive(false, options: [.notifyOthersOnDeactivation])
                hasExclusiveAudio = false
            }
            // .playback + .mixWithOthers allows PiP without pausing background music.
            try? s.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try? s.setActive(true)
        } else {
            if hasExclusiveAudio {
                try? s.setActive(false, options: [.notifyOthersOnDeactivation])
                hasExclusiveAudio = false
            }
            try? s.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
        }
    }
}

struct InAppPiPItem: Identifiable {
    let video: PostVideo
    let model: VideoPlayerModel
    var id: URL { video.url }
}

/// Coordinates active video playback across the app so at most one inline video plays at a time
/// (the one most visible / closest to the center of the screen, never an off-screen pre-mounted row),
/// inline playback pauses in background, and Picture-in-Picture players stay alive when dismissed.
@MainActor
final class VideoCoordinator: ObservableObject {
    static let shared = VideoCoordinator()

    @Published var fullScreenURL: URL?
    @Published var appActive = true
    @Published private(set) var activeInlineID: UUID?
    @Published var pipModel: VideoPlayerModel?
    @Published var inAppPiP: InAppPiPItem?

    private struct InlineEntry {
        let id: UUID
        weak var view: UIView?
    }

    private var visibleInlines: [InlineEntry] = []
    private var observers: [NSObjectProtocol] = []
    private var evalTimer: Timer?

    init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.appActive = false
                self?.syncEvalTimer()
            }
        })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.appActive = true
                if let pip = self.pipModel, pip.isPiPActive {
                    // Smoothly animate system PiP back into its original in-app player when returning to the app.
                    pip.stopPiP()
                }
                self.syncEvalTimer()
                self.evaluateActiveInline()
            }
        })
    }

    func registerInline(_ id: UUID, view: UIView?) {
        visibleInlines.removeAll { $0.id == id }
        visibleInlines.append(InlineEntry(id: id, view: view))
        syncEvalTimer()
        evaluateActiveInline()
    }

    func unregisterInline(_ id: UUID) {
        visibleInlines.removeAll { $0.id == id }
        syncEvalTimer()
        evaluateActiveInline()
    }

    func evaluateActiveInline() {
        visibleInlines.removeAll { $0.view == nil }
        guard !visibleInlines.isEmpty else {
            if activeInlineID != nil { activeInlineID = nil }
            syncEvalTimer()
            return
        }

        // Score every registered inline video by its actual on-screen rect in window coordinates.
        // Off-screen rows pre-mounted by LazyVStack below/above the fold are ignored.
        var bestID: UUID?
        var bestScore = Double.greatestFiniteMagnitude
        var fallbackID: UUID?
        var fallbackHeight: CGFloat = 0

        for entry in visibleInlines {
            guard let view = entry.view, let window = view.window, !view.isHidden else { continue }
            let bounds = view.bounds
            guard bounds.width > 1, bounds.height > 1 else { continue }
            let frame = view.convert(bounds, to: window)
            let screen = window.bounds
            let visible = frame.intersection(screen)
            guard !visible.isNull, visible.height > 1, visible.width > 1 else { continue }

            let ratio = visible.height / frame.height
            if ratio >= 0.25 {
                let targetY = screen.height * 0.45
                var dist = Double(abs(frame.midY - targetY))
                // Small hysteresis bonus for the currently playing video so nearby videos don't flicker.
                if entry.id == activeInlineID && ratio >= 0.45 {
                    dist -= 44.0
                }
                if dist < bestScore {
                    bestScore = dist
                    bestID = entry.id
                }
            } else if visible.height > fallbackHeight {
                fallbackHeight = visible.height
                fallbackID = entry.id
            }
        }

        let winner = bestID ?? fallbackID
        if activeInlineID != winner {
            activeInlineID = winner
        }
    }

    private func syncEvalTimer() {
        let needTimer = appActive && !visibleInlines.isEmpty
        if needTimer {
            guard evalTimer == nil else { return }
            let t = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.evaluateActiveInline() }
            }
            RunLoop.main.add(t, forMode: .common)
            evalTimer = t
        } else {
            evalTimer?.invalidate()
            evalTimer = nil
        }
    }
}

/// Small LRU pool of `VideoPlayerModel`s keyed by URL so tapping into an expanded viewer
/// and swiping back to the feed reuses the EXACT same `AVPlayer` with zero restart.
@MainActor
final class VideoPlayerPool {
    static let shared = VideoPlayerPool()

    private var models: [URL: VideoPlayerModel] = [:]
    private var order: [URL] = []
    private let maxCached = 4

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.evictAllIdle() }
        }
    }

    func existingModel(for url: URL) -> VideoPlayerModel? {
        models[url]
    }

    func model(for video: PostVideo) -> VideoPlayerModel {
        if let existing = models[video.url] {
            order.removeAll { $0 == video.url }
            order.append(video.url)
            return existing
        }
        let m = VideoPlayerModel(url: video.url, fallbackURL: video.downloadURL)
        models[video.url] = m
        order.append(video.url)
        evictIfNeeded()
        return m
    }

    private func isProtected(_ url: URL) -> Bool {
        url == VideoCoordinator.shared.fullScreenURL
            || url == VideoCoordinator.shared.pipModel?.primaryURL
            || url == VideoCoordinator.shared.inAppPiP?.video.url
    }

    private func evictAllIdle() {
        let idle = order.filter { !isProtected($0) }
        for url in idle {
            order.removeAll { $0 == url }
            if let m = models.removeValue(forKey: url) {
                m.teardown()
            }
        }
    }

    private func evictIfNeeded() {
        while order.count > maxCached {
            guard let oldest = order.first(where: { !isProtected($0) }) else { break }
            order.removeAll { $0 == oldest }
            if let m = models.removeValue(forKey: oldest) {
                m.teardown()
            }
        }
    }
}

/// Manages one `AVPlayer` instance with buffering/failure observation, smooth looping,
/// stall recovery, automatic fallback URL on failure/timeout, timeline tracking, and PiP support.
final class VideoPlayerModel: ObservableObject {
    let primaryURL: URL
    let fallbackURL: URL?
    let player = AVPlayer()

    @Published var isPlaying = false
    @Published var isBuffering = true
    @Published var isReady = false
    @Published var failed = false
    @Published var errorMessage: String?
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var naturalRatio: CGFloat?
    @Published var isPiPActive = false

    var isScrubbing = false
    @Published var locallyUnmuted = false
    var effectiveMuted: Bool { VideoPrefs.shared.muted && !locallyUnmuted }
    var isUserPaused: Bool { userPaused }
    private var activeURL: URL
    private var triedFallback = false
    private var userPaused = false
    private var pausedForBackground = false
    private var activeOwnerID: UUID?
    private var bag = Set<AnyCancellable>()
    private var itemBag = Set<AnyCancellable>()
    private var itemObservers: [NSObjectProtocol] = []
    private var sessionObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var loadWatchdog: DispatchWorkItem?
    private var pipController: AVPictureInPictureController?
    private var pipDelegate: PiPDelegate?

    init(url: URL, fallbackURL: URL? = nil) {
        self.primaryURL = url
        self.fallbackURL = (fallbackURL != url) ? fallbackURL : nil
        self.activeURL = url

        player.actionAtItemEnd = .none
        player.automaticallyWaitsToMinimizeStalling = true
        player.isMuted = VideoPrefs.shared.muted
        player.volume = VideoPrefs.shared.volume

        VideoPrefs.shared.$muted
            .receive(on: DispatchQueue.main)
            .sink { [weak self] m in
                guard let self else { return }
                self.locallyUnmuted = false
                self.player.isMuted = m
            }
            .store(in: &bag)

        VideoPrefs.shared.$volume
            .receive(on: DispatchQueue.main)
            .sink { [weak self] v in self?.player.volume = v }
            .store(in: &bag)

        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                switch status {
                case .playing:
                    self.loadWatchdog?.cancel()
                    self.isPlaying = true
                    self.isBuffering = false
                    self.isReady = true
                    self.failed = false
                case .waitingToPlayAtSpecifiedRate:
                    self.isPlaying = false
                    self.isBuffering = !self.failed
                case .paused:
                    self.isPlaying = false
                    self.isBuffering = false
                @unknown default:
                    break
                }
            }
            .store(in: &bag)

        sessionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
            if type == .ended, !self.userPaused, !self.pausedForBackground, self.activeOwnerID != nil {
                self.startPlayback()
            }
        }

        let interval = CMTime(seconds: 0.15, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self, !self.isScrubbing else { return }
            let secs = time.seconds
            if secs.isFinite && secs >= 0 && abs(self.currentTime - secs) >= 0.05 {
                self.currentTime = secs
            }
            if let dur = self.player.currentItem?.duration.seconds,
               dur.isFinite && dur > 0 && abs(self.duration - dur) >= 0.05 {
                self.duration = dur
            }
        }

        loadItem(url: url)
    }

    private func clearItemObservers() {
        loadWatchdog?.cancel()
        loadWatchdog = nil
        for o in itemObservers { NotificationCenter.default.removeObserver(o) }
        itemObservers.removeAll()
        itemBag.removeAll()
    }

    func unmuteLocally() {
        locallyUnmuted = true
        if VideoPrefs.shared.volume <= 0.01 {
            VideoPrefs.shared.volume = 0.5
        }
        VideoPrefs.shared.applySession(forPiP: isPiPActive, unmuted: true)
        player.isMuted = false
        player.volume = VideoPrefs.shared.volume
    }

    func clearLocalUnmute() {
        guard locallyUnmuted else { return }
        locallyUnmuted = false
        player.isMuted = VideoPrefs.shared.muted
        if VideoPrefs.shared.muted {
            VideoPrefs.shared.applySession(forPiP: isPiPActive, unmuted: false)
        }
    }

    private func startPlayback() {
        guard !userPaused, !pausedForBackground else { return }
        let muted = effectiveMuted
        // Only claim exclusive audio focus when actually unmuted; muted videos mix with background music.
        if !muted {
            VideoPrefs.shared.applySession(forPiP: isPiPActive, unmuted: true)
        }
        player.isMuted = muted
        player.volume = VideoPrefs.shared.volume
        player.play()
    }

    private func loadItem(url: URL) {
        clearItemObservers()
        activeURL = url
        failed = false
        errorMessage = nil
        isBuffering = true
        isReady = false

        player.automaticallyWaitsToMinimizeStalling = true
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 5.0

        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                switch status {
                case .readyToPlay:
                    self.loadWatchdog?.cancel()
                    self.failed = false
                    self.isReady = true
                    let d = item.duration.seconds
                    if d.isFinite && d > 0 { self.duration = d }
                    if self.activeOwnerID != nil {
                        self.startPlayback()
                    }
                case .failed:
                    self.handleLoadFailure(item.error?.localizedDescription)
                default:
                    break
                }
            }
            .store(in: &itemBag)

        item.publisher(for: \.presentationSize)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] size in
                if size.width > 0, size.height > 0 {
                    self?.naturalRatio = size.width / size.height
                }
            }
            .store(in: &itemBag)

        let nc = NotificationCenter.default
        itemObservers.append(nc.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                DispatchQueue.main.async { self?.startPlayback() }
            }
        })
        itemObservers.append(nc.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self?.handleLoadFailure(err?.localizedDescription)
        })
        itemObservers.append(nc.addObserver(forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main) { [weak self] _ in
            guard let self, !self.userPaused, !self.pausedForBackground else { return }
            self.isBuffering = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, !self.userPaused, !self.pausedForBackground, !self.failed else { return }
                self.startPlayback()
            }
        })

        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isReady, !self.isPlaying, !self.failed else { return }
            self.handleLoadFailure("Timed out loading video")
        }
        loadWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: watchdog)

        player.replaceCurrentItem(with: item)
    }

    private func handleLoadFailure(_ message: String?) {
        if !triedFallback, let fb = fallbackURL {
            triedFallback = true
            loadItem(url: fb)
            startPlayback()
            return
        }
        loadWatchdog?.cancel()
        failed = true
        errorMessage = message
        isBuffering = false
        isPlaying = false
    }

    /// Claims active playback ownership for a view (feed row, detail view, or fullscreen viewer).
    /// Prevents a departing view's delayed `onDisappear` from freezing a newly appeared view's playback.
    func claimPlayback(owner: UUID) {
        activeOwnerID = owner
        pausedForBackground = false
        play()
    }

    /// Releases playback only if `owner` is still the active owner (no-op if another view took over).
    func releasePlayback(owner: UUID) {
        guard activeOwnerID == owner, !isPiPActive else { return }
        activeOwnerID = nil
        player.pause()
    }

    func pauseForBackground() {
        guard !isPiPActive else { return }
        pausedForBackground = true
        player.pause()
    }

    func resumeFromBackground() {
        guard pausedForBackground else { return }
        pausedForBackground = false
        if activeOwnerID != nil && !userPaused {
            startPlayback()
        }
    }

    func play() {
        userPaused = false
        pausedForBackground = false
        if failed {
            triedFallback = false
            loadItem(url: primaryURL)
        }
        startPlayback()
    }

    func pause() {
        userPaused = true
        player.pause()
    }

    func togglePlayPause() {
        if isPlaying || (!userPaused && isBuffering) {
            pause()
        } else {
            play()
        }
    }

    func retry() {
        userPaused = false
        pausedForBackground = false
        triedFallback = false
        loadItem(url: primaryURL)
        startPlayback()
    }

    func seek(to seconds: Double, resumeIfPlaying: Bool = false) {
        let clamped = min(max(seconds, 0), max(duration, 0))
        currentTime = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            guard resumeIfPlaying else { return }
            DispatchQueue.main.async { self?.startPlayback() }
        }
    }

    func skip(by delta: Double) {
        seek(to: currentTime + delta, resumeIfPlaying: !userPaused)
    }

    // MARK: Picture-in-Picture

    var canPiP: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func attachPiP(to layer: AVPlayerLayer, autoStart: Bool = true) {
        guard canPiP else { return }
        if let existing = pipController, existing.playerLayer === layer {
            existing.canStartPictureInPictureAutomaticallyFromInline = autoStart
            return
        }
        let ctrl = AVPictureInPictureController(playerLayer: layer)
        ctrl?.canStartPictureInPictureAutomaticallyFromInline = autoStart
        let del = PiPDelegate(model: self)
        ctrl?.delegate = del
        pipDelegate = del
        pipController = ctrl
    }

    func setAutoPiP(_ enabled: Bool) {
        pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled
    }

    func stopPiP() {
        if let ctrl = pipController, ctrl.isPictureInPictureActive {
            ctrl.stopPictureInPicture()
        }
    }

    func togglePiP() {
        guard let ctrl = pipController else { return }
        if ctrl.isPictureInPictureActive {
            ctrl.stopPictureInPicture()
        } else {
            VideoPrefs.shared.applySession(forPiP: true, unmuted: !effectiveMuted)
            ctrl.startPictureInPicture()
        }
    }

    private final class PiPDelegate: NSObject, AVPictureInPictureControllerDelegate {
        weak var model: VideoPlayerModel?
        init(model: VideoPlayerModel) { self.model = model }

        func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
            Task { @MainActor [weak model] in
                guard let model else { return }
                model.isPiPActive = true
                VideoCoordinator.shared.pipModel = model
            }
        }

        func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
            Task { @MainActor [weak model] in
                guard let model, !model.isUserPaused else { return }
                model.play()
            }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            failedToStartPictureInPictureWithError error: Error
        ) {
            Task { @MainActor [weak model] in
                model?.isPiPActive = false
                if VideoCoordinator.shared.pipModel === model {
                    VideoCoordinator.shared.pipModel = nil
                }
            }
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
            Task { @MainActor [weak model] in
                model?.isPiPActive = false
                if VideoCoordinator.shared.pipModel === model {
                    VideoCoordinator.shared.pipModel = nil
                }
                if VideoCoordinator.shared.fullScreenURL == nil {
                    // Viewer was already dismissed while PiP was finishing; restore inline feed playback cleanly.
                    VideoPrefs.shared.applySession()
                    VideoCoordinator.shared.evaluateActiveInline()
                }
            }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
        ) {
            completionHandler(true)
        }
    }

    func teardown() {
        if let to = timeObserver {
            player.removeTimeObserver(to)
            timeObserver = nil
        }
        if let so = sessionObserver {
            NotificationCenter.default.removeObserver(so)
            sessionObserver = nil
        }
        clearItemObservers()
        bag.removeAll()
        activeOwnerID = nil
        isPlaying = false
        isBuffering = false
        pipController = nil
        pipDelegate = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    deinit {
        loadWatchdog?.cancel()
        if let to = timeObserver { player.removeTimeObserver(to) }
        if let so = sessionObserver { NotificationCenter.default.removeObserver(so) }
        for o in itemObservers { NotificationCenter.default.removeObserver(o) }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var fill = false
    var onLayer: ((AVPlayerLayer) -> Void)? = nil

    final class V: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> V {
        let v = V()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        v.backgroundColor = .clear
        onLayer?(v.playerLayer)
        return v
    }

    func updateUIView(_ v: V, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        let gravity: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
        if v.playerLayer.videoGravity != gravity { v.playerLayer.videoGravity = gravity }
        onLayer?(v.playerLayer)
    }
}

struct MuteButton: View {
    @ObservedObject private var prefs = VideoPrefs.shared
    var size: CGFloat = 32
    var sliderDown: Bool = false
    var locallyUnmuted: Bool = false
    var onClearLocalUnmute: (() -> Void)? = nil
    var onInteract: (() -> Void)? = nil

    @State private var showSlider = false
    @State private var dragging = false
    @State private var hideTask: Task<Void, Never>?

    private var effectiveMuted: Bool {
        prefs.muted && !locallyUnmuted
    }

    var body: some View {
        Button {
            if prefs.muted && locallyUnmuted {
                onClearLocalUnmute?()
                onInteract?()
                closeSlider()
            } else {
                let wasMuted = prefs.muted
                prefs.toggleMute()
                onInteract?()
                if wasMuted {
                    openSlider()
                } else {
                    closeSlider()
                }
            }
        } label: {
            Image(systemName: prefs.speakerIcon(forMuted: effectiveMuted))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color.black.opacity(0.6), in: Circle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.35).onEnded { _ in
                if prefs.muted { prefs.toggleMute() }
                onInteract?()
                openSlider()
            }
        )
        .overlay(alignment: sliderDown ? .top : .bottom) {
            if showSlider {
                VerticalVolumeSlider(
                    volume: effectiveMuted ? 0 : prefs.volume,
                    onEditingChanged: { editing in
                        dragging = editing
                        onInteract?()
                        if editing {
                            hideTask?.cancel()
                        } else {
                            scheduleHide()
                        }
                    },
                    onChange: { v in
                        prefs.setVolume(v)
                        onInteract?()
                    }
                )
                .offset(y: sliderDown ? (size + 8) : -(size + 8))
                .transition(.scale(scale: 0.85, anchor: sliderDown ? .top : .bottom).combined(with: .opacity))
            }
        }
        .onDisappear {
            hideTask?.cancel()
            showSlider = false
        }
        .accessibilityLabel(effectiveMuted ? "Unmute" : "Mute")
    }

    private func openSlider() {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
            showSlider = true
        }
        scheduleHide()
    }

    private func closeSlider() {
        hideTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            showSlider = false
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            guard !Task.isCancelled, !dragging else { return }
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.2)) { showSlider = false }
            }
        }
    }
}

private struct VerticalVolumeSlider: View {
    let volume: Float
    let onEditingChanged: (Bool) -> Void
    let onChange: (Float) -> Void

    @State private var isDragging = false

    private let trackHeight: CGFloat = 92

    var body: some View {
        VStack(spacing: 5) {
            Text("\(Int((volume * 100).rounded()))%")
                .font(.system(size: 9, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.9))

            GeometryReader { geo in
                let h = max(geo.size.height, 1)
                let fillH = h * CGFloat(min(max(volume, 0), 1))

                ZStack(alignment: .bottom) {
                    Capsule()
                        .fill(Color.white.opacity(0.28))
                        .frame(width: 6)
                    Capsule()
                        .fill(Color.white)
                        .frame(width: 6, height: fillH)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            if !isDragging {
                                isDragging = true
                                onEditingChanged(true)
                            }
                            let frac = 1.0 - Float(v.location.y / h)
                            onChange(min(max(frac, 0), 1))
                        }
                        .onEnded { v in
                            let frac = 1.0 - Float(v.location.y / h)
                            onChange(min(max(frac, 0), 1))
                            isDragging = false
                            onEditingChanged(false)
                        }
                )
            }
            .frame(width: 26, height: trackHeight)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(Color.black.opacity(0.75), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.15), lineWidth: 0.5))
    }
}

struct CaptionsButton: View {
    let video: PostVideo
    @ObservedObject private var prefs = VideoPrefs.shared
    @ObservedObject private var subs = VideoSubtitleService.shared
    @EnvironmentObject var store: FeedStore
    var size: CGFloat = 32

    private var hasSubtitles: Bool {
        !(subs.cuesByURL[video.url] ?? []).isEmpty
    }

    var body: some View {
        if hasSubtitles {
            Button {
                if !prefs.captionsEnabled && !Translator.shared.hasGeminiKey {
                    store.toast = "Add your Gemini API key in Settings → Translation for subtitles"
                    return
                }
                prefs.captionsEnabled.toggle()
                if prefs.captionsEnabled {
                    subs.ensureSubtitles(for: video)
                }
            } label: {
                Image(systemName: prefs.captionsEnabled ? "captions.bubble.fill" : "captions.bubble")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(prefs.captionsEnabled ? Color.yellow : Color.white)
                    .frame(width: size, height: size)
                    .background(Color.black.opacity(0.6), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(prefs.captionsEnabled ? "Hide subtitles" : "Show subtitles")
        }
    }
}

private struct SubtitleOverlay: View {
    let video: PostVideo
    let currentTime: Double
    var compact: Bool = true
    @ObservedObject private var prefs = VideoPrefs.shared
    @ObservedObject private var subs = VideoSubtitleService.shared

    var body: some View {
        if prefs.captionsEnabled, !video.gif,
           let line = subs.activeText(for: video.url, at: currentTime) {
            Text(line)
                .font(compact ? .subheadline.weight(.semibold) : .headline.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: .black.opacity(0.95), radius: 2.5, x: 0, y: 1)
                .shadow(color: .black.opacity(0.85), radius: 7, x: 0, y: 2)
                .padding(.horizontal, 14)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}

private struct MediaActiveKey: EnvironmentKey { static let defaultValue = true }
private struct AutoplayVideoKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// False for feed pages that are hidden (other tab, other feed, a post pushed on top).
    var mediaActive: Bool {
        get { self[MediaActiveKey.self] }
        set { self[MediaActiveKey.self] = newValue }
    }
    /// False inside reply lists so reply videos never autoplay over the main post's video.
    var autoplayVideo: Bool {
        get { self[AutoplayVideoKey.self] }
        set { self[AutoplayVideoKey.self] = newValue }
    }
}

/// Autoplays (when `autoplayVideo` is true) and loops while on screen; tapping a muted video
/// unmutes just that video inline, and a second tap expands seamlessly into theater mode.
struct InlineVideo: View {
    let video: PostVideo
    var fixedHeight: CGFloat? = nil
    @State private var token = UUID()
    @State private var onScreen = false
    @State private var tappedLocalPlay = false
    @State private var discoveredRatio: CGFloat?
    @ObservedObject private var coordinator = VideoCoordinator.shared
    @Environment(\.mediaActive) private var mediaActive
    @Environment(\.autoplayVideo) private var autoplayVideo

    private var isExpanded: Bool { coordinator.fullScreenURL == video.url }
    private var isInAppPiP: Bool { coordinator.inAppPiP?.video.url == video.url }

    /// Keeps the inline `AVPlayerLayer` mounted across Control Center (`appActive`) and
    /// `VideoViewer` transitions so it never flashes the first-frame poster underneath.
    private var shouldMountInline: Bool {
        onScreen
            && mediaActive
            && coordinator.inAppPiP == nil
            && (tappedLocalPlay || (autoplayVideo && coordinator.activeInlineID == token))
    }

    private var displayRatio: CGFloat {
        let raw = video.aspectRatio ?? discoveredRatio ?? (16.0 / 9.0)
        return min(max(raw, 0.42), 2.2)
    }

    @ViewBuilder
    private var sizedSurface: some View {
        if let fixedHeight {
            Color.black
                .frame(maxWidth: .infinity)
                .frame(height: fixedHeight)
        } else {
            Color.black
                .frame(maxWidth: .infinity)
                .aspectRatio(displayRatio, contentMode: .fit)
                #if targetEnvironment(macCatalyst)
                .frame(maxHeight: 540)
                #endif
        }
    }

    var body: some View {
        sizedSurface
            .background(
                InlineVisibilityProbe(
                    token: token,
                    eligible: onScreen && mediaActive && autoplayVideo
                )
            )
            .overlay {
                ZStack {
                    if let p = video.poster {
                        CachedImage(url: p, fill: true)
                    } else {
                        Color.gray.opacity(0.2)
                    }
                    if shouldMountInline {
                        InlinePlayerLayer(
                            video: video,
                            ownerID: token,
                            model: VideoPlayerPool.shared.model(for: video)
                        ) { r in
                            if discoveredRatio == nil { discoveredRatio = r }
                        }
                    } else if !isExpanded && !video.gif {
                        Image(systemName: "play.fill")
                            .font(.title3)
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.black.opacity(0.55), in: Circle())
                            .allowsHitTesting(false)
                    }
                }
            }
            .clipped()
            .overlay {
                GeometryReader { geo in
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            let model = VideoPlayerPool.shared.model(for: video)
                            if !video.gif && model.effectiveMuted {
                                tappedLocalPlay = true
                                model.unmuteLocally()
                                return
                            }
                            MediaPresenter.shared.openVideo(
                                video,
                                model: model,
                                keepPlayingOnDismiss: autoplayVideo || tappedLocalPlay,
                                sourceFrame: geo.frame(in: .global),
                                cornerRadius: 12
                            )
                        }
                }
            }
            .overlay(alignment: .bottomLeading) {
                if video.gif {
                    Text("GIF")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.black.opacity(0.65), in: Capsule())
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if !video.gif {
                    HStack(spacing: 6) {
                        CaptionsButton(video: video)
                        if shouldMountInline {
                            InlineVideoMuteButton(model: VideoPlayerPool.shared.model(for: video))
                        } else {
                            MuteButton(sliderDown: true)
                        }
                    }
                    .padding(8)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .onAppear {
                onScreen = true
            }
            .onDisappear {
                onScreen = false
                tappedLocalPlay = false
                coordinator.unregisterInline(token)
                if !isExpanded && !isInAppPiP {
                    VideoPlayerPool.shared.existingModel(for: video.url)?.clearLocalUnmute()
                }
            }
            .onChange(of: shouldMountInline) { mounted in
                if !mounted && !isExpanded && !isInAppPiP {
                    VideoPlayerPool.shared.existingModel(for: video.url)?.clearLocalUnmute()
                }
            }
            .onChange(of: coordinator.activeInlineID) { newID in
                if tappedLocalPlay, let newID, newID != token {
                    tappedLocalPlay = false
                }
            }
    }
}

private struct InlineVideoMuteButton: View {
    @ObservedObject var model: VideoPlayerModel

    var body: some View {
        MuteButton(
            sliderDown: true,
            locallyUnmuted: model.locallyUnmuted,
            onClearLocalUnmute: { model.clearLocalUnmute() }
        )
    }
}

/// Zero-overhead non-interactive UIView probe that reports an InlineVideo's window frame
/// to `VideoCoordinator` so the most centered on-screen video plays.
private struct InlineVisibilityProbe: UIViewRepresentable {
    let token: UUID
    let eligible: Bool

    final class ProbeView: UIView {
        var token: UUID = UUID()
        var eligible: Bool = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            sync()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if eligible && window != nil {
                Task { @MainActor in VideoCoordinator.shared.evaluateActiveInline() }
            }
        }

        func sync() {
            let id = token
            let ok = eligible && window != nil
            Task { @MainActor [weak self] in
                if ok, let self {
                    VideoCoordinator.shared.registerInline(id, view: self)
                } else {
                    VideoCoordinator.shared.unregisterInline(id)
                }
            }
        }
    }

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.token = token
        v.eligible = eligible
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        let changed = uiView.token != token || uiView.eligible != eligible
        if uiView.token != token {
            let old = uiView.token
            Task { @MainActor in VideoCoordinator.shared.unregisterInline(old) }
        }
        uiView.token = token
        uiView.eligible = eligible
        if changed {
            uiView.sync()
        }
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: ()) {
        let id = uiView.token
        Task { @MainActor in VideoCoordinator.shared.unregisterInline(id) }
    }
}

struct ClearFullScreenBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationBackground(.clear)
        } else {
            content
        }
    }
}

/// Attaches the shared pooled `VideoPlayerModel` inline without tearing it down on Control Center or expand.
private struct InlinePlayerLayer: View {
    let video: PostVideo
    let ownerID: UUID
    @ObservedObject var model: VideoPlayerModel
    let onRatio: (CGFloat) -> Void
    @ObservedObject private var prefs = VideoPrefs.shared
    @ObservedObject private var coordinator = VideoCoordinator.shared

    var body: some View {
        ZStack {
            PlayerLayerView(player: model.player, fill: true)

            if model.failed {
                Button { model.retry() } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.headline)
                        Text("Retry")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color.black.opacity(0.65), in: Capsule())
                }
                .buttonStyle(.plain)
            } else if model.isBuffering && !model.isPlaying && coordinator.fullScreenURL == nil {
                ProgressView()
                    .tint(.white)
                    .padding(10)
                    .background(Color.black.opacity(0.5), in: Circle())
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if coordinator.fullScreenURL == nil {
                SubtitleOverlay(video: video, currentTime: model.currentTime, compact: true)
                    .padding(.bottom, 10)
            }
        }
        .onAppear {
            if coordinator.appActive && coordinator.fullScreenURL == nil {
                model.claimPlayback(owner: ownerID)
            }
            if prefs.captionsEnabled && !video.gif && Translator.shared.hasGeminiKey {
                VideoSubtitleService.shared.ensureSubtitles(for: video)
            }
        }
        .onDisappear {
            // Only pauses if no newer view (detail page, fullscreen viewer, or feed return) took ownership.
            model.releasePlayback(owner: ownerID)
        }
        .onChange(of: coordinator.appActive) { active in
            guard coordinator.fullScreenURL == nil else { return }
            if active {
                model.resumeFromBackground()
                if !model.isPlaying { model.claimPlayback(owner: ownerID) }
            } else {
                model.pauseForBackground()
            }
        }
        .onChange(of: coordinator.fullScreenURL) { url in
            // When the expanded viewer dismisses, reclaim inline playback seamlessly without restarting.
            if url == nil && coordinator.appActive && !model.isPiPActive {
                model.claimPlayback(owner: ownerID)
            }
        }
        .onChange(of: model.naturalRatio) { r in
            if let r { onRatio(r) }
        }
        .onChange(of: prefs.captionsEnabled) { on in
            if on && !video.gif && Translator.shared.hasGeminiKey {
                VideoSubtitleService.shared.ensureSubtitles(for: video)
            }
        }
    }
}

/// Integrated, swipe-to-dismiss video viewer sharing the inline `AVPlayer` seamlessly,
/// with Picture-in-Picture, remembering CC subtitles, scrubber, transport controls, and Save.
struct VideoViewer: View {
    let video: PostVideo
    @ObservedObject var model: VideoPlayerModel
    var keepPlayingOnDismiss: Bool = true
    var sourceFrame: CGRect = .zero
    var cornerRadius: CGFloat = 12
    var onDismiss: (() -> Void)? = nil

    @ObservedObject private var prefs = VideoPrefs.shared
    @ObservedObject private var coordinator = VideoCoordinator.shared
    @State private var viewerOwnerID = UUID()
    @State private var expanded = false
    @State private var closing = false
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var dragY: CGFloat = 0
    @State private var note: String?
    @State private var saving = false
    @Environment(\.dismiss) private var envDismiss

    private var chromeVisible: Bool { expanded && showControls && dragY == 0 }

    private var hasSource: Bool {
        sourceFrame.width > 10 && sourceFrame.height > 10
    }

    private var dismissProgress: Double {
        min(Double(abs(dragY)) / 320.0, 1.0)
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(expanded ? max(0.0, 0.94 * (1.0 - dismissProgress)) : 0.0)
                .ignoresSafeArea()

            // Video surface + poster underneath: starts at its inline frame and expands to fill the screen.
            GeometryReader { fullGeo in
                let fullW = fullGeo.size.width
                let fullH = fullGeo.size.height
                let globalOrigin = fullGeo.frame(in: .global).origin
                let w = (expanded || !hasSource) ? fullW : sourceFrame.width
                let h = (expanded || !hasSource) ? fullH : sourceFrame.height
                let cx = (expanded || !hasSource) ? fullW / 2 : (sourceFrame.midX - globalOrigin.x)
                let cy = (expanded || !hasSource) ? fullH / 2 : (sourceFrame.midY - globalOrigin.y)

                ZStack {
                    if !model.isReady, let p = video.poster {
                        CachedImage(url: p, fill: !expanded)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    PlayerLayerView(player: model.player, fill: !expanded) { layer in
                        model.attachPiP(to: layer, autoStart: !video.gif)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: expanded ? 0 : cornerRadius, style: .continuous))
                .scaleEffect(expanded ? (1.0 - CGFloat(dismissProgress) * 0.12) : 1.0)
                .position(x: cx, y: cy)
                .offset(y: expanded ? dragY : 0)
                .contentShape(Rectangle())
                .onTapGesture {
                    toggleControls()
                }
                .gesture(dismissDrag)
            }
            .ignoresSafeArea()

            // Center status / transport controls
            if expanded && dragY == 0 {
                centerOverlay
            }

            // Safe-area-aware top and bottom chrome + subtitles
            VStack(spacing: 0) {
                topBar
                    .opacity(chromeVisible ? 1 : 0)
                    .allowsHitTesting(chromeVisible)
                Spacer()
                if expanded && dragY == 0 {
                    SubtitleOverlay(video: video, currentTime: model.currentTime, compact: false)
                        .padding(.bottom, chromeVisible ? 8 : 28)
                }
                bottomBar
                    .opacity(chromeVisible ? 1 : 0)
                    .allowsHitTesting(chromeVisible)
            }
            .animation(.easeInOut(duration: 0.2), value: chromeVisible)
        }
        .overlay(alignment: .bottom) {
            if let note {
                Text(note)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.black.opacity(0.75), in: Capsule())
                    .padding(.bottom, 104)
                    .transition(.opacity)
            }
        }
        .statusBarHidden(expanded && !showControls)
        .onAppear {
            VideoCoordinator.shared.fullScreenURL = video.url
            if VideoCoordinator.shared.inAppPiP?.video.url == video.url {
                VideoCoordinator.shared.inAppPiP = nil
            }
            if !video.gif && model.effectiveMuted && !AVAudioSession.sharedInstance().isOtherAudioPlaying {
                model.unmuteLocally()
            }
            model.player.preventsDisplaySleepDuringVideoPlayback = true
            // iOS requires the .playback audio session for auto-PiP; mix with others while muted so music stays playing.
            if !video.gif && model.canPiP {
                VideoPrefs.shared.applySession(forPiP: true, unmuted: !model.effectiveMuted)
            }
            model.claimPlayback(owner: viewerOwnerID)
            if prefs.captionsEnabled && !video.gif && Translator.shared.hasGeminiKey {
                VideoSubtitleService.shared.ensureSubtitles(for: video)
            }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                expanded = true
            }
            scheduleHide()
            #if targetEnvironment(macCatalyst)
            MacSwipeBus.shared.setMediaOverlay(dismiss: { close() })
            #endif
        }
        .onDisappear {
            #if targetEnvironment(macCatalyst)
            MacSwipeBus.shared.clearMediaOverlay()
            #endif
            hideTask?.cancel()
            model.player.preventsDisplaySleepDuringVideoPlayback = false
            if VideoCoordinator.shared.fullScreenURL == video.url {
                VideoCoordinator.shared.fullScreenURL = nil
            }
            let handedOffToInAppPiP = VideoCoordinator.shared.inAppPiP?.video.url == video.url
            if !handedOffToInAppPiP {
                if model.isPiPActive {
                    model.stopPiP()
                }
                if prefs.muted {
                    model.clearLocalUnmute()
                }
                model.setAutoPiP(false)
                VideoPrefs.shared.applySession()
                if !keepPlayingOnDismiss {
                    model.releasePlayback(owner: viewerOwnerID)
                }
                VideoCoordinator.shared.evaluateActiveInline()
            }
        }
        .onChange(of: coordinator.appActive) { active in
            if active {
                model.resumeFromBackground()
            } else if video.gif || !model.canPiP {
                // Do NOT pause PiP-capable videos on resign-active, otherwise iOS won't auto-start PiP
                // when the user swipes home.
                model.pauseForBackground()
            }
        }
    }

    private func close(immediate: Bool = false) {
        guard !closing else { return }
        closing = true
        if model.isPiPActive {
            model.stopPiP()
        }
        model.setAutoPiP(false)
        if immediate {
            if let onDismiss { onDismiss() } else { envDismiss() }
            return
        }
        if prefs.muted {
            model.clearLocalUnmute()
        }
        withAnimation(.spring(response: 0.26, dampingFraction: 0.9)) {
            expanded = false
            dragY = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            if let onDismiss { onDismiss() } else { envDismiss() }
        }
    }

    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { v in
                if dragY != 0 || abs(v.translation.height) > abs(v.translation.width) * 1.2 {
                    dragY = v.translation.height
                }
            }
            .onEnded { v in
                guard dragY != 0 else { return }
                if abs(v.translation.height) > 95 || abs(v.predictedEndTranslation.height) > 380 {
                    close()
                } else {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { dragY = 0 }
                }
            }
    }

    @ViewBuilder
    private var centerOverlay: some View {
        if model.failed {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
                Text("Couldn't load video")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                if let msg = model.errorMessage, !msg.isEmpty {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .frame(maxWidth: 260)
                }
                Button("Retry") {
                    model.retry()
                    scheduleHide()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(20)
            .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 16))
        } else if model.isBuffering && !model.isPlaying {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
                .padding(18)
                .background(Color.black.opacity(0.5), in: Circle())
        } else if showControls && !video.gif {
            HStack(spacing: 36) {
                Button {
                    model.skip(by: -10)
                    scheduleHide()
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .background(Color.black.opacity(0.5), in: Circle())
                }
                .buttonStyle(.plain)

                Button {
                    model.togglePlayPause()
                    scheduleHide()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 64, height: 64)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)

                Button {
                    model.skip(by: 10)
                    scheduleHide()
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .background(Color.black.opacity(0.5), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .transition(.opacity)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Spacer()
            Button { close() } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.black.opacity(0.55), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 16)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.55), Color.clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    private var saveButton: some View {
        Button { Task { await save() } } label: {
            Group {
                if saving {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: "square.and.arrow.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 34, height: 34)
            .background(Color.black.opacity(0.55), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(saving)
        .accessibilityLabel("Save to Photos")
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if video.gif {
                HStack {
                    Text("GIF")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Color.black.opacity(0.6), in: Capsule())
                    Spacer()
                    if video.savable { saveButton }
                }
            } else {
                if model.duration > 0 {
                    VideoScrubber(
                        currentTime: model.currentTime,
                        duration: model.duration,
                        onEditingChanged: { editing in
                            model.isScrubbing = editing
                            if editing {
                                hideTask?.cancel()
                            } else {
                                scheduleHide()
                            }
                        },
                        onSeek: { secs in
                            model.seek(to: secs, resumeIfPlaying: !model.isScrubbing)
                        }
                    )
                }

                HStack(spacing: 10) {
                    Button {
                        model.togglePlayPause()
                        scheduleHide()
                    } label: {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)

                    if model.duration > 0 {
                        Text("\(formatVideoTime(model.currentTime)) / \(formatVideoTime(model.duration))")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.white.opacity(0.9))
                    }

                    Spacer()

                    Button {
                        // Tapping the PiP button pops into the floating in-app corner mini-player
                        // so you can keep scrolling the app while watching.
                        VideoCoordinator.shared.inAppPiP = InAppPiPItem(video: video, model: model)
                        close(immediate: true)
                    } label: {
                        Image(systemName: "pip.enter")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mini player")

                    if video.savable { saveButton }

                    CaptionsButton(video: video, size: 34)
                    MuteButton(
                        size: 34,
                        locallyUnmuted: model.locallyUnmuted,
                        onClearLocalUnmute: { model.clearLocalUnmute() }
                    ) { scheduleHide() }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 14)
        .background(
            LinearGradient(colors: [Color.clear, Color.black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() }
        if showControls { scheduleHide() } else { hideTask?.cancel() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, !model.isScrubbing, model.isPlaying else { return }
            withAnimation(.easeInOut(duration: 0.2)) { showControls = false }
        }
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        flash("Saving…")
        defer { saving = false }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: dest) }
        do {
            if let saveURL = video.saveURL {
                let (tmp, _) = try await URLSession.shared.download(from: saveURL)
                try FileManager.default.moveItem(at: tmp, to: dest)
            } else {
                // Bluesky HLS (.m3u8) stream: export on-device to MP4 via AVAssetExportSession.
                let asset = AVURLAsset(url: video.url)
                let preset = AVAssetExportSession.exportPresets(compatibleWith: asset)
                    .first { $0 == AVAssetExportPresetHighestQuality || $0 == AVAssetExportPreset1280x720 || $0 == AVAssetExportPresetMediumQuality }
                    ?? AVAssetExportPresetHighestQuality
                guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
                    flash("Couldn't export this video")
                    return
                }
                session.outputURL = dest
                session.outputFileType = .mp4
                session.shouldOptimizeForNetworkUse = true
                await session.export()
                guard session.status == .completed else {
                    flash(session.error?.localizedDescription ?? "Couldn't export video")
                    return
                }
            }
            if let err = await MediaSaver.saveVideo(at: dest) {
                flash(err)
            } else {
                flash("Saved to Photos")
            }
        } catch {
            flash("Couldn't download the video")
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

private struct VideoScrubber: View {
    let currentTime: Double
    let duration: Double
    let onEditingChanged: (Bool) -> Void
    let onSeek: (Double) -> Void

    @State private var dragging = false
    @State private var dragFraction: Double = 0

    private var fraction: Double {
        if dragging { return dragFraction }
        guard duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let fillW = w * fraction
            let trackH: CGFloat = dragging ? 6 : 4
            let knob: CGFloat = dragging ? 16 : 12

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.3))
                    .frame(height: trackH)
                Capsule()
                    .fill(Color.white)
                    .frame(width: fillW, height: trackH)
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                    .frame(width: knob, height: knob)
                    .offset(x: min(max(fillW - knob / 2, 0), max(w - knob, 0)))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if !dragging {
                            dragging = true
                            onEditingChanged(true)
                        }
                        let f = min(max(Double(v.location.x / w), 0), 1)
                        dragFraction = f
                        onSeek(f * duration)
                    }
                    .onEnded { v in
                        let f = min(max(Double(v.location.x / w), 0), 1)
                        dragFraction = f
                        dragging = false
                        onEditingChanged(false)
                        onSeek(f * duration)
                    }
            )
        }
        .frame(height: 30)
    }
}

private func formatVideoTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let mins = total / 60
    let secs = total % 60
    return String(format: "%d:%02d", mins, secs)
}

/// Draggable, corner-snapping in-app Picture-in-Picture mini-player triggered by the PiP button
/// inside `VideoViewer` so the user can keep scrolling the app while watching.
struct InAppPiPOverlay: View {
    @ObservedObject private var coordinator = VideoCoordinator.shared

    var body: some View {
        GeometryReader { geo in
            if let item = coordinator.inAppPiP {
                InAppPiPCard(
                    item: item,
                    bounds: geo.size,
                    safeInsets: geo.safeAreaInsets,
                    onExpand: { frame in
                        MediaPresenter.shared.openVideo(
                            item.video,
                            model: item.model,
                            keepPlayingOnDismiss: false,
                            sourceFrame: frame,
                            cornerRadius: 14
                        )
                    },
                    onClose: {
                        item.model.pause()
                        item.model.clearLocalUnmute()
                        item.model.setAutoPiP(false)
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            coordinator.inAppPiP = nil
                        }
                    }
                )
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .allowsHitTesting(coordinator.inAppPiP != nil)
    }
}

private struct InAppPiPCard: View {
    let item: InAppPiPItem
    let bounds: CGSize
    let safeInsets: EdgeInsets
    let onExpand: (CGRect) -> Void
    let onClose: () -> Void

    @ObservedObject private var model: VideoPlayerModel
    @ObservedObject private var prefs = VideoPrefs.shared
    @State private var pipOwnerID = UUID()
    @State private var cornerRight = true
    @State private var cornerBottom = true
    @State private var dragOffset: CGSize = .zero

    init(item: InAppPiPItem, bounds: CGSize, safeInsets: EdgeInsets, onExpand: @escaping (CGRect) -> Void, onClose: @escaping () -> Void) {
        self.item = item
        self.bounds = bounds
        self.safeInsets = safeInsets
        self.onExpand = onExpand
        self.onClose = onClose
        self.model = item.model
    }

    private var ratio: CGFloat {
        let raw = item.video.aspectRatio ?? model.naturalRatio ?? (16.0 / 9.0)
        return min(max(raw, 0.75), 1.85)
    }

    private var cardSize: CGSize {
        let w: CGFloat = ratio < 1.0 ? 128 : 176
        let h = w / ratio
        return CGSize(width: w, height: min(h, 210))
    }

    private var restingCenter: CGPoint {
        let pad: CGFloat = 12
        let topMargin = safeInsets.top + 54
        let bottomMargin = safeInsets.bottom + 116
        let minX = pad + cardSize.width / 2
        let maxX = max(minX, bounds.width - pad - cardSize.width / 2)
        let minY = topMargin + cardSize.height / 2
        let maxY = max(minY, bounds.height - bottomMargin - cardSize.height / 2)
        return CGPoint(x: cornerRight ? maxX : minX, y: cornerBottom ? maxY : minY)
    }

    var body: some View {
        ZStack {
            Color.black
            PlayerLayerView(player: model.player, fill: true) { layer in
                model.attachPiP(to: layer, autoStart: true)
            }
            SubtitleOverlay(video: item.video, currentTime: model.currentTime, compact: true)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 30)
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.22), lineWidth: 1)
        )
        .overlay(alignment: .topTrailing) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Color.black.opacity(0.65), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(6)
        }
        .overlay(alignment: .bottomLeading) {
            Button { model.togglePlayPause() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Color.black.opacity(0.65), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(6)
        }
        .overlay(alignment: .bottomTrailing) {
            Button {
                if prefs.muted && model.locallyUnmuted {
                    model.clearLocalUnmute()
                } else {
                    prefs.toggleMute()
                }
            } label: {
                Image(systemName: prefs.speakerIcon(forMuted: model.effectiveMuted))
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Color.black.opacity(0.65), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(6)
        }
        .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
        .position(
            x: restingCenter.x + dragOffset.width,
            y: restingCenter.y + dragOffset.height
        )
        .onTapGesture {
            let cx = restingCenter.x + dragOffset.width
            let cy = restingCenter.y + dragOffset.height
            let frame = CGRect(
                x: cx - cardSize.width / 2,
                y: cy - cardSize.height / 2,
                width: cardSize.width,
                height: cardSize.height
            )
            onExpand(frame)
        }
        .gesture(
            DragGesture()
                .onChanged { v in dragOffset = v.translation }
                .onEnded { v in
                    let finalX = restingCenter.x + v.predictedEndTranslation.width
                    let finalY = restingCenter.y + v.predictedEndTranslation.height
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        cornerRight = finalX >= bounds.width / 2
                        cornerBottom = finalY >= bounds.height / 2
                        dragOffset = .zero
                    }
                }
        )
        .onAppear {
            if model.canPiP { VideoPrefs.shared.applySession(forPiP: true, unmuted: !model.effectiveMuted) }
            model.claimPlayback(owner: pipOwnerID)
        }
        .onDisappear {
            if VideoCoordinator.shared.fullScreenURL != item.video.url && !model.isPiPActive {
                model.releasePlayback(owner: pipOwnerID)
            }
        }
    }
}
