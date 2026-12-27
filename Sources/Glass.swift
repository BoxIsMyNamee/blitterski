import SwiftUI
import UIKit

/// Real Liquid Glass on iOS 26 (needs the Xcode 26 SDK at build time), blurred material before that.
extension View {
    @ViewBuilder
    func glass<S: Shape>(in shape: S, interactive: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: shape)
            } else {
                self.glassEffect(.regular, in: shape)
            }
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
        #else
        self.background(.ultraThinMaterial, in: shape)
            .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        #endif
    }
}

/// Shared UI state: selected feed, compose sheet, and whether the floating bars are visible.
@MainActor
final class Nav: ObservableObject {
    @Published var tab = 0
    @Published var feed: String = UserDefaults.standard.string(forKey: "nav.lastFeed") ?? "" {
        didSet {
            if !feed.isEmpty {
                UserDefaults.standard.set(feed, forKey: "nav.lastFeed")
            }
        }
    }
    @Published var showCompose = false
    @Published var quotingPost: Post? = nil
    @Published var hideBars = false
    /// Extra scroll room needed under the custom floating bars (0 when the system tab bar is used).
    @Published var bottomInset: CGFloat = 150
    /// Incremented when the active tab or active feed pill is re-tapped to scroll to top / pop to root.
    @Published var scrollToTop = 0

    func triggerScrollToTop() { scrollToTop &+= 1 }

    func startQuote(_ post: Post) {
        quotingPost = post
        showCompose = true
    }
}

struct FloatingBars: View {
    @EnvironmentObject var nav: Nav
    @EnvironmentObject var config: FeedConfig
    @EnvironmentObject var theme: Theme
    @EnvironmentObject var store: FeedStore

    private let tabs: [(String, String)] = [
        ("house.fill", "Home"), ("magnifyingglass", "Search"),
        ("bell.fill", "Alerts"), ("person.crop.circle.fill", "Profile"),
    ]

    var body: some View {
        VStack(spacing: 10) {
            if nav.tab == 0 && !config.shown.isEmpty { FeedSwitcherRow() }
            tabBar
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        .offset(y: nav.hideBars ? 200 : 0)
        .opacity(nav.hideBars ? 0 : 1)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: nav.hideBars)
    }
}

/// Floating feed switcher pill (evenly spaced and swipeable when tabs fit, horizontally scrollable when they overflow)
/// paired with a separate round compose button.
struct FeedSwitcherRow: View {
    @EnvironmentObject var nav: Nav
    @EnvironmentObject var config: FeedConfig
    @EnvironmentObject var theme: Theme
    @State private var trackWidth: CGFloat = 0
    @State private var dragIndex: Int? = nil
    @State private var dragLocationX: CGFloat? = nil

    private var isDragging: Bool { dragLocationX != nil }

    var body: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                swipeablePill
                    .padding(4)

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            ForEach(config.shown) { f in
                                feedButton(f)
                                    .id(f.id)
                            }
                        }
                        .padding(4)
                    }
                    .onChange(of: nav.feed) { id in
                        withAnimation { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .glass(in: Capsule())
            .clipShape(Capsule())

            Button { nav.showCompose = true } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .frame(width: 46, height: 46)
                    .glass(in: Circle(), interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Post")
        }
    }

    private var swipeablePill: some View {
        let feeds = config.shown
        let activeIdx = feeds.firstIndex(where: { $0.id == nav.feed }) ?? 0
        let highlightedIdx = dragIndex ?? activeIdx

        return HStack(spacing: 2) {
            ForEach(Array(feeds.enumerated()), id: \.element.id) { idx, f in
                let on = idx == highlightedIdx
                Text(config.title(f))
                    .font(.subheadline.weight(on ? .semibold : .regular))
                    .foregroundStyle(on ? theme.accent : Color.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity)
                    .contentShape(Capsule())
            }
        }
        .background(alignment: .leading) {
            GeometryReader { geo in
                let w = geo.size.width
                let n = max(1, feeds.count)
                let spacing: CGFloat = 2
                let segW = max(1, (w - CGFloat(n - 1) * spacing) / CGFloat(n))
                let restingX = CGFloat(activeIdx) * (segW + spacing)
                let pillX: CGFloat = {
                    if let x = dragLocationX {
                        return min(max(0, x - segW / 2), max(0, w - segW))
                    }
                    return restingX
                }()
                Capsule()
                    .fill(theme.accent.opacity(isDragging ? 0.24 : 0.18))
                    .overlay(
                        Capsule()
                            .strokeBorder(theme.accent.opacity(isDragging ? 0.35 : 0.12), lineWidth: 0.5)
                    )
                    .frame(width: segW, height: geo.size.height)
                    .scaleEffect(isDragging ? 1.03 : 1.0)
                    .offset(x: pillX)
                    .animation(.interactiveSpring(response: 0.28, dampingFraction: 0.82), value: activeIdx)
                    .animation(.interactiveSpring(response: 0.2, dampingFraction: 0.85), value: isDragging)
                    .onAppear { trackWidth = w }
                    .onChange(of: w) { trackWidth = $0 }
            }
        }
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    guard !feeds.isEmpty, trackWidth > 0 else { return }
                    let idx = segmentIndex(for: value.location.x, width: trackWidth, count: feeds.count)
                    if abs(value.translation.width) > 4 || dragLocationX != nil {
                        dragLocationX = value.location.x
                        if dragIndex != idx {
                            if dragIndex != nil {
                                UISelectionFeedbackGenerator().selectionChanged()
                            }
                            dragIndex = idx
                        }
                    }
                }
                .onEnded { value in
                    guard !feeds.isEmpty, trackWidth > 0 else {
                        dragIndex = nil
                        dragLocationX = nil
                        return
                    }
                    let wasDrag = dragLocationX != nil
                    let idx = segmentIndex(for: value.location.x, width: trackWidth, count: feeds.count)
                    let target = feeds[idx]
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        dragIndex = nil
                        dragLocationX = nil
                        if !wasDrag && nav.feed == target.id {
                            nav.triggerScrollToTop()
                        } else if nav.feed != target.id {
                            nav.feed = target.id
                        }
                    }
                }
        )
    }

    private func segmentIndex(for x: CGFloat, width: CGFloat, count: Int) -> Int {
        guard count > 0, width > 0 else { return 0 }
        let raw = Int(floor((x / width) * CGFloat(count)))
        return min(max(0, raw), count - 1)
    }

    private func feedButton(_ f: FeedDef) -> some View {
        let on = nav.feed == f.id
        return Button {
            if on {
                nav.triggerScrollToTop()
            } else {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { nav.feed = f.id }
            }
        } label: {
            Text(config.title(f))
                .font(.subheadline.weight(on ? .semibold : .regular))
                .foregroundStyle(on ? theme.accent : Color.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(on ? theme.accent.opacity(0.18) : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

extension FloatingBars {

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(Array(tabs.enumerated()), id: \.offset) { i, t in
                let on = nav.tab == i
                Button {
                    if on {
                        nav.triggerScrollToTop()
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { nav.tab = i }
                    }
                } label: {
                    VStack(spacing: 2) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: t.0).font(.system(size: 19))
                            if i == 2 && store.unreadAlertsCount > 0 {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 7, height: 7)
                                    .offset(x: 4, y: -2)
                            }
                        }
                        Text(t.1).font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(on ? theme.accent : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(on ? theme.accent.opacity(0.16) : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .glass(in: Capsule())
    }
}

// MARK: - Swipe row

/// Light-touch swipe: on iOS a short pull to the left reveals Like and registers on release;
/// on macOS a 3-finger left swipe over the hovered row drives the same reveal and like action.
/// Right-swipes are ignored so iOS back-swipe / page-dismissal gestures always work freely.
struct SwipeRow<Content: View>: View {
    let liked: Bool
    let onLike: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var dx: CGFloat = 0
    @State private var armed = false
    #if targetEnvironment(macCatalyst)
    @State private var rowID = UUID()
    #endif

    private let trigger: CGFloat = 40

    var body: some View {
        let base = content()
            .background(Color(.systemBackground))
            .offset(x: dx)
            .background(alignment: .trailing) { if dx < 0 { reveal } }
            .onDisappear {
                dx = 0
                armed = false
                #if targetEnvironment(macCatalyst)
                MacSwipeBus.shared.unregister(id: rowID)
                #endif
            }

        #if targetEnvironment(macCatalyst)
        base
            .onHover { hovering in
                registerMacHandler()
                MacSwipeBus.shared.setHovered(id: rowID, hovering: hovering)
            }
            .onChange(of: liked) { _ in
                registerMacHandler()
            }
        #else
        base
            .background(SwipeCatcher(onChange: change, onEnd: end))
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private func registerMacHandler() {
        MacSwipeBus.shared.register(
            id: rowID,
            handler: .init(
                onChange: change,
                onEnd: end,
                onDiscreteSwipe: discreteSwipe
            )
        )
    }

    private func discreteSwipe() {
        withAnimation(.easeOut(duration: 0.12)) {
            dx = -(trigger + 8)
        }
        armed = true
        MacSwipeBus.shared.performHaptic()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 140_000_000)
            end(false)
        }
    }
    #endif

    private func change(_ t: CGFloat) {
        let clamped = min(t, 0)
        let a = abs(clamped)
        let eased = a <= trigger ? a : trigger + (a - trigger) * 0.35
        dx = -eased
        let now = a >= trigger
        if now != armed {
            armed = now
            if now {
                #if targetEnvironment(macCatalyst)
                MacSwipeBus.shared.performHaptic()
                #else
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                #endif
            }
        }
    }

    private func end(_ cancelled: Bool) {
        let fire = armed && !cancelled
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { dx = 0 }
        armed = false
        if fire { onLike() }
    }

    private var reveal: some View {
        let on = abs(dx) >= trigger
        return ZStack(alignment: .trailing) {
            Color.pink.opacity(on ? 1 : 0.7)
            Image(systemName: liked ? "heart.slash.fill" : "heart.fill")
                .foregroundStyle(.white)
                .font(.title3)
                .scaleEffect(on ? 1.15 : 0.8)
                .padding(.horizontal, 20)
        }
        .animation(.easeOut(duration: 0.12), value: on)
    }
}

/// Attaches a left-only horizontal pan recognizer to the enclosing scroll view, scoped to this row's frame.
struct SwipeCatcher: UIViewRepresentable {
    let onChange: (CGFloat) -> Void
    let onEnd: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Probe {
        let v = Probe()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.onWindow = { [weak c = context.coordinator, weak v] inWindow in
            guard let c, let v else { return }
            if inWindow { c.attach(to: v) } else { c.detach() }
        }
        return v
    }

    func updateUIView(_ uiView: Probe, context: Context) {
        context.coordinator.onChange = onChange
        context.coordinator.onEnd = onEnd
    }

    static func dismantleUIView(_ uiView: Probe, coordinator: Coordinator) { coordinator.detach() }

    final class Probe: UIView {
        var onWindow: ((Bool) -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); onWindow?(window != nil) }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onChange: (CGFloat) -> Void = { _ in }
        var onEnd: (Bool) -> Void = { _ in }
        private weak var probe: UIView?
        private weak var host: UIView?
        private var pan: UIPanGestureRecognizer?

        func attach(to v: UIView) {
            probe = v
            guard pan == nil else { return }
            var cur: UIView? = v.superview
            while let c = cur, !(c is UIScrollView) { cur = c.superview }
            guard let scroll = cur else { return }
            let g = UIPanGestureRecognizer(target: self, action: #selector(handle(_:)))
            g.delegate = self
            g.cancelsTouchesInView = true
            scroll.addGestureRecognizer(g)
            pan = g; host = scroll
        }

        func detach() {
            if let g = pan { host?.removeGestureRecognizer(g) }
            pan = nil
            host = nil
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer, let probe, probe.window != nil else { return false }
            let p = pan.location(in: probe)
            guard probe.bounds.contains(p) else { return false }
            // Don't hijack horizontal scrolling inside nested carousels (e.g. 3/5+ photo strips).
            if let host {
                let hp = pan.location(in: host)
                var hit = host.hitTest(hp, with: nil)
                while let v = hit, v !== host {
                    if let sv = v as? UIScrollView, sv.contentSize.width > sv.bounds.width + 1 {
                        return false
                    }
                    hit = v.superview
                }
            }
            let vel = pan.velocity(in: probe)
            // Only claim left-swipes; leave right-swipes free for NavigationStack interactive pop.
            return vel.x < 0 && abs(vel.x) > abs(vel.y) * 1.4
        }

        @objc func handle(_ g: UIPanGestureRecognizer) {
            guard let probe else { return }
            switch g.state {
            case .changed: onChange(g.translation(in: probe).x)
            case .ended: onEnd(false)
            case .cancelled, .failed: onEnd(true)
            default: break
            }
        }
    }
}
