import Foundation

/// Objective-C bridged interface implemented by the native AppKit `MacBridge.bundle`
/// and loaded at runtime by the Mac Catalyst app.
@objc(MacBridgePlugin)
public protocol MacBridgePlugin: NSObjectProtocol {
    init()
    func start(
        onChange: @escaping (Double) -> Void,
        onEnd: @escaping (Bool) -> Void,
        onDiscreteSwipe: @escaping () -> Bool
    )
    func performHaptic()
    func configureWindows()
}
