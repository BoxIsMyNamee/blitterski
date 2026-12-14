import AppKit
import Foundation
import UniformTypeIdentifiers

@objc(MacBridge)
public final class MacBridge: NSObject, MacBridgePlugin {
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var sizedWindows: Set<ObjectIdentifier> = []

    private var onChange: ((Double) -> Void)?
    private var onEnd: ((Bool) -> Void)?
    private var onDiscreteSwipe: (() -> Bool)?
    private var onCushionScroll: ((Double) -> Bool)?
    private var onNavigateBack: (() -> Bool)?
    private var onPullRefresh: (() -> Bool)?
    private var onMediaDismiss: (() -> Bool)?
    private var onMediaNavigate: ((Int) -> Bool)?
    private var mediaOpen = false

    // Continuous 3-finger trackpad touch tracking state.
    private var tracking = false
    private var active = false
    private var ignored = false
    private var mediaDismissedThisGesture = false
    private var startX: CGFloat = 0
    private var startY: CGFloat = 0
    private var lastContinuousEnd: CFTimeInterval = 0

    // 2-finger scroll gesture state (padding right-swipe back & top pull-down refresh).
    private var backScrollX: CGFloat = 0
    private var backTriggered = false
    private var pullDownY: CGFloat = 0
    private var pullTriggered = false

    public required override init() {
        super.init()
    }

    public func start(
        onChange: @escaping (Double) -> Void,
        onEnd: @escaping (Bool) -> Void,
        onDiscreteSwipe: @escaping () -> Bool,
        onCushionScroll: @escaping (Double) -> Bool,
        onNavigateBack: @escaping () -> Bool,
        onPullRefresh: @escaping () -> Bool,
        onMediaDismiss: @escaping () -> Bool,
        onMediaNavigate: @escaping (Int) -> Bool
    ) {
        self.onChange = onChange
        self.onEnd = onEnd
        self.onDiscreteSwipe = onDiscreteSwipe
        self.onCushionScroll = onCushionScroll
        self.onNavigateBack = onNavigateBack
        self.onPullRefresh = onPullRefresh
        self.onMediaDismiss = onMediaDismiss
        self.onMediaNavigate = onMediaNavigate

        enableTouchesOnAllWindows()

        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didResizeNotification,
        ]
        for name in names {
            observers.append(
                nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    guard let self, let win = note.object as? NSWindow else { return }
                    self.enableTouches(on: win)
                    self.configureWindow(win)
                }
            )
        }

        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.gesture, .beginGesture, .endGesture, .swipe, .scrollWheel, .keyDown]
            ) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }
    }

    public func setMediaOpen(_ open: Bool) {
        mediaOpen = open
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

    // MARK: - In-app .zip updater

    public func pickZipAndInstallUpdate(completion: @escaping (String?) -> Void) {
        DispatchQueue.main.async {
            let panel = NSOpenPanel()
            panel.title = "Choose Blitterski-macOS.zip"
            panel.prompt = "Install Update"
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [.zip]

            let response = panel.runModal()
            guard response == .OK, let url = panel.url else {
                completion(nil)
                return
            }
            self.installUpdateFromZip(atPath: url.path, completion: completion)
        }
    }

    public func installUpdateFromZip(atPath zipPath: String, completion: @escaping (String?) -> Void) {
        let targetAppPath = Bundle.main.bundlePath
        let targetURL = URL(fileURLWithPath: targetAppPath)
        let parentDir = targetURL.deletingLastPathComponent().path

        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            guard fm.fileExists(atPath: zipPath) else {
                DispatchQueue.main.async { completion("Selected .zip file could not be found.") }
                return
            }
            guard fm.isWritableFile(atPath: parentDir) else {
                DispatchQueue.main.async {
                    completion("Move Blitterski.app to Applications before updating in place.")
                }
                return
            }

            let tempDir = fm.temporaryDirectory.appendingPathComponent("blitterski-update-\(UUID().uuidString)")
            do {
                try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            } catch {
                DispatchQueue.main.async { completion("Could not prepare temp folder: \(error.localizedDescription)") }
                return
            }

            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", zipPath, tempDir.path]
            do {
                try unzip.run()
                unzip.waitUntilExit()
            } catch {
                try? fm.removeItem(at: tempDir)
                DispatchQueue.main.async { completion("Failed to unzip update: \(error.localizedDescription)") }
                return
            }

            guard unzip.terminationStatus == 0 else {
                try? fm.removeItem(at: tempDir)
                DispatchQueue.main.async { completion("That .zip archive could not be extracted.") }
                return
            }

            guard let newAppURL = self.findAppBundle(in: tempDir) else {
                try? fm.removeItem(at: tempDir)
                DispatchQueue.main.async { completion("No Blitterski.app bundle was found inside that .zip.") }
                return
            }

            let xattr = Process()
            xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattr.arguments = ["-cr", newAppURL.path]
            try? xattr.run()
            xattr.waitUntilExit()

            let script = """
            PID="$1"
            SRC="$2"
            DST="$3"
            TMP="$4"
            while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
            rm -rf "$DST" && mv "$SRC" "$DST"
            xattr -cr "$DST" 2>/dev/null || true
            rm -rf "$TMP"
            open "$DST"
            """
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = [
                "-c",
                script,
                "blitterski-updater",
                String(ProcessInfo.processInfo.processIdentifier),
                newAppURL.path,
                targetAppPath,
                tempDir.path,
            ]
            do {
                try helper.run()
            } catch {
                try? fm.removeItem(at: tempDir)
                DispatchQueue.main.async { completion("Could not start updater: \(error.localizedDescription)") }
                return
            }

            DispatchQueue.main.async {
                completion(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func findAppBundle(in dir: URL) -> URL? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        if let direct = items.first(where: { $0.pathExtension == "app" && fm.fileExists(atPath: $0.appendingPathComponent("Contents/MacOS").path) }) {
            return direct
        }
        for sub in items {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue else { continue }
            if let nested = try? fm.contentsOfDirectory(
                at: sub,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ).first(where: { $0.pathExtension == "app" && fm.fileExists(atPath: $0.appendingPathComponent("Contents/MacOS").path) }) {
                return nested
            }
        }
        return nil
    }

    // MARK: - Window & trackpad setup

    private func enableTouchesOnAllWindows() {
        for win in NSApp.windows {
            enableTouches(on: win)
        }
    }

    private func enableTouches(on window: NSWindow) {
        guard let cv = window.contentView else { return }
        enableTouchesRecursively(in: cv)
    }

    private func enableTouchesRecursively(in view: NSView) {
        if !view.allowedTouchTypes.contains(.indirect) {
            view.allowedTouchTypes.insert(.indirect)
        }
        view.wantsRestingTouches = false
        for sub in view.subviews {
            enableTouchesRecursively(in: sub)
        }
    }

    private func configureWindow(_ window: NSWindow) {
        guard window.styleMask.contains(.resizable) else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 520, height: 600)
        let id = ObjectIdentifier(window)
        guard !sizedWindows.contains(id) else { return }
        sizedWindows.insert(id)

        let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let maxW = (visible?.width ?? 1440) - 48
        let maxH = (visible?.height ?? 900) - 48
        let target = NSSize(width: min(1280, maxW), height: min(880, maxH))
        window.setContentSize(target)
        window.center()
    }

    // MARK: - Trackpad, scroll wheel, and media key handling

    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .keyDown:
            guard mediaOpen else { return event }
            switch event.keyCode {
            case 53: // Escape
                if onMediaDismiss?() == true { return nil }
            case 123: // Left arrow
                if onMediaNavigate?(-1) == true { return nil }
            case 124: // Right arrow
                if onMediaNavigate?(1) == true { return nil }
            default:
                break
            }
            return event

        case .scrollWheel:
            guard !mediaOpen else { return event }
            if event.phase == .began || event.phase == .mayBegin {
                backScrollX = 0
                backTriggered = false
                pullDownY = 0
                pullTriggered = false
            }
            let rawX = event.scrollingDeltaX
            let rawY = event.scrollingDeltaY
            if !backTriggered, event.phase == .changed, abs(rawX) > abs(rawY) * 1.25 {
                backScrollX += rawX
                if backScrollX > 44 {
                    backTriggered = true
                    if onNavigateBack?() == true {
                        return nil
                    }
                }
            }
            if !pullTriggered, event.phase == .changed, rawY > 0, abs(rawY) > abs(rawX) * 1.25 {
                pullDownY += rawY
                if pullDownY > 75 {
                    if onPullRefresh?() == true {
                        pullTriggered = true
                        performHaptic()
                    }
                }
            }
            if event.phase == .ended || event.phase == .cancelled {
                backScrollX = 0
                backTriggered = false
                pullDownY = 0
                pullTriggered = false
            }
            if abs(rawY) > 0.01 {
                let delta = event.hasPreciseScrollingDeltas ? Double(rawY) : Double(rawY) * 16.0
                if onCushionScroll?(delta) == true {
                    return nil
                }
            }
            return event

        case .gesture, .beginGesture, .endGesture:
            if let win = event.window {
                enableTouches(on: win)
            }
            handleGesture(event)
            return event

        case .swipe:
            if mediaOpen {
                if CACurrentMediaTime() - lastContinuousEnd > 0.35,
                   (event.deltaX != 0 || event.deltaY != 0),
                   onMediaDismiss?() == true {
                    lastContinuousEnd = CACurrentMediaTime()
                    return nil
                }
                return event
            }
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
            mediaDismissedThisGesture = false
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
            mediaDismissedThisGesture = false
            startX = avgX
            startY = avgY
            return
        }

        let dx = avgX - startX
        let dy = avgY - startY

        // When viewing a photo or video, a 3-finger swipe in any direction dismisses it.
        if mediaOpen {
            if !mediaDismissedThisGesture && hypot(dx, dy) > 0.055 {
                mediaDismissedThisGesture = true
                lastContinuousEnd = CACurrentMediaTime()
                _ = onMediaDismiss?()
            }
            return
        }

        if ignored { return }

        if !active {
            if dx < -0.015 && abs(dx) > abs(dy) * 1.25 {
                active = true
            } else if abs(dy) > 0.045 || dx > 0.045 {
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
