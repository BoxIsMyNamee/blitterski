import Foundation

/// Objective-C bridged interface implemented by the native AppKit `MacBridge.bundle`
/// and loaded at runtime by the Mac Catalyst app.
@objc(MacBridgePlugin)
public protocol MacBridgePlugin: NSObjectProtocol {
    init()
    func start(
        onChange: @escaping (Double) -> Void,
        onEnd: @escaping (Bool) -> Void,
        onDiscreteSwipe: @escaping () -> Bool,
        onCushionScroll: @escaping (Double) -> Bool,
        onNavigateBack: @escaping () -> Bool,
        onPullRefresh: @escaping () -> Bool,
        onMediaDismiss: @escaping () -> Bool,
        onMediaNavigate: @escaping (Int) -> Bool
    )
    func setMediaOpen(_ open: Bool)
    func performHaptic()
    func configureWindows()
    func pickZipAndInstallUpdate(completion: @escaping (String?) -> Void)
    func installUpdateFromZip(atPath zipPath: String, completion: @escaping (String?) -> Void)
}
