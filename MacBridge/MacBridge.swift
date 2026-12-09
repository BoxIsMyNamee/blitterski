import AppKit
import Foundation

@objc(MacBridge)
public final class MacBridge: NSObject, MacBridgePlugin {
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var sizedWindows: Set<ObjectIdentifier> = []

    private var onChange: ((Double) -> Void)?
    private var onEnd: ((Bool) -> Void)?
    private var onDiscreteSwipe: (() -> Bool)?

    // Continuous 3-finger trackpad touch tracking state.
    private var tracking = false
    private var active = false
    private var ignored = false
    private var startX: CGFloat = 0
    private var startY: CGFloat = 0
    private var lastContinuousEnd: CFTimeInterval = 0

    public required override init() {
        super.init()
    }

    public func start(
        onChange: @escaping (Double) -> Void,
        onEnd: @escaping (Bool) -> Void,
        onDiscreteSwipe: @escaping () -> Bool
    ) {
        self.onChange = onChange
        self.onEnd = onEnd
        self.onDiscreteSwipe = onDiscreteSwipe

        enableTouchesOnAllWindows()

        let nc = NotificationCenter.default
        observers.append(
            nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let win = note.object as? NSWindow else { return }
                self.enableTouches(on: win)
                self.configureWindow(win)
            }
        )
        observers.append(
            nc.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let win = note.object as? NSWindow else { return }
                self.enableTouches(on: win)
                self.configureWindow(win)
            }
        )

        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.gesture, .swipe]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }
    }

    public func performHaptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    public func configureWindows() {
        for win in NSApp.windows {
            enableTouches(on: win)
            configureWindow(win)
        }
    }

    private func enableTouchesOnAllWindows() {
        for win in NSApp.windows {
            enableTouches(on: win)
        }
    }

    private func enableTouches(on window: NSWindow) {
        guard let cv = window.contentView else { return }
        if !cv.allowedTouchTypes.contains(.indirect) {
            cv.allowedTouchTypes.insert(.indirect)
        }
        cv.wantsRestingTouches = false
    }

    private func configureWindow(_ window: NSWindow) {
        guard window.styleMask.contains(.resizable) else { return }
        window.minSize = NSSize(width: 400, height: 600)
        let id = ObjectIdentifier(window)
        guard !sizedWindows.contains(id) else { return }
        sizedWindows.insert(id)
        let target = NSSize(width: 560, height: 860)
        if window.frame.width > 720 || window.frame.height < 640 {
            window.setContentSize(target)
            window.center()
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .gesture:
            handleGesture(event)
            return event
        case .swipe:
            // Fallback when macOS System Settings turns a 3-finger horizontal swipe into a discrete .swipe event.
            // In AppKit, deltaX > 0 is a leftward swipe.
            if CACurrentMediaTime() - lastContinuousEnd > 0.4, event.deltaX > 0 {
                if onDiscreteSwipe?() == true {
                    return nil
                }
            }
            return event
        default:
            return event
        }
    }

    private func handleGesture(_ event: NSEvent) {
        let touches = event.touches(matching: .touching, in: nil).filter { $0.type == .indirect }
        guard touches.count == 3 else {
            if active {
                onEnd?(false)
                lastContinuousEnd = CACurrentMediaTime()
            }
            tracking = false
            active = false
            ignored = false
            return
        }

        var sumX: CGFloat = 0
        var sumY: CGFloat = 0
        for t in touches {
            sumX += t.normalizedPosition.x
            sumY += t.normalizedPosition.y
        }
        let avgX = sumX / 3.0
        let avgY = sumY / 3.0

        if !tracking {
            tracking = true
            active = false
            ignored = false
            startX = avgX
            startY = avgY
            return
        }

        if ignored { return }

        let dx = avgX - startX
        let dy = avgY - startY

        if !active {
            if dx < -0.015 && abs(dx) > abs(dy) * 1.25 {
                active = true
            } else if abs(dy) > 0.04 || dx > 0.04 {
                ignored = true
                return
            }
        }

        if active {
            // ~8% of trackpad width maps to ~42pt, matching iOS's light-touch 40pt trigger.
            onChange?(Double(dx) * 520.0)
        }
    }
}
