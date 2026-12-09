#if targetEnvironment(macCatalyst)
import Foundation
import UIKit

/// Loads `MacBridge.bundle` on macOS and routes 3-finger trackpad swipes to whichever
/// `SwipeRow` the pointer is currently hovering over.
@MainActor
final class MacSwipeBus {
    static let shared = MacSwipeBus()

    struct RowHandler {
        let onChange: (CGFloat) -> Void
        let onEnd: (Bool) -> Void
        let onDiscreteSwipe: () -> Void
    }

    private var plugin: MacBridgePlugin?
    private var started = false
    private var handlers: [UUID: RowHandler] = [:]
    private var hoveredID: UUID?
    private var gestureID: UUID?

    func start() {
        guard !started else { return }
        started = true
        configureSceneTitlebars()

        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("MacBridge.bundle"),
              let bundle = Bundle(url: url),
              bundle.load(),
              let cls = bundle.principalClass as? MacBridgePlugin.Type else {
            return
        }

        let instance = cls.init()
        plugin = instance
        instance.start(
            onChange: { [weak self] dx in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.handleChange(CGFloat(dx)) }
                } else {
                    DispatchQueue.main.async { self?.handleChange(CGFloat(dx)) }
                }
            },
            onEnd: { [weak self] cancelled in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.handleEnd(cancelled) }
                } else {
                    DispatchQueue.main.async { self?.handleEnd(cancelled) }
                }
            },
            onDiscreteSwipe: { [weak self] in
                guard let self else { return false }
                if Thread.isMainThread {
                    return MainActor.assumeIsolated { self.handleDiscreteSwipe() }
                }
                return false
            }
        )
        instance.configureWindows()
    }

    func performHaptic() {
        plugin?.performHaptic()
    }

    func register(id: UUID, handler: RowHandler) {
        handlers[id] = handler
    }

    func unregister(id: UUID) {
        handlers.removeValue(forKey: id)
        if hoveredID == id { hoveredID = nil }
        if gestureID == id { gestureID = nil }
    }

    func setHovered(id: UUID, hovering: Bool) {
        if hovering {
            hoveredID = id
        } else if hoveredID == id {
            hoveredID = nil
        }
    }

    private func configureSceneTitlebars() {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            ws.titlebar?.titleVisibility = .hidden
            ws.sizeRestrictions?.minimumSize = CGSize(width: 400, height: 600)
        }
    }

    private func handleChange(_ dx: CGFloat) {
        if gestureID == nil {
            gestureID = hoveredID
        }
        guard let id = gestureID, let h = handlers[id] else { return }
        h.onChange(dx)
    }

    private func handleEnd(_ cancelled: Bool) {
        guard let id = gestureID else { return }
        let h = handlers[id]
        gestureID = nil
        h?.onEnd(cancelled)
    }

    private func handleDiscreteSwipe() -> Bool {
        guard let id = hoveredID, let h = handlers[id] else { return false }
        h.onDiscreteSwipe()
        return true
    }
}
#endif
