#if targetEnvironment(macCatalyst)
import Foundation
import SwiftUI
import UIKit

/// Loads `MacBridge.bundle` on macOS and routes 3-finger trackpad swipes to whichever
/// `SwipeRow` the pointer is currently hovering over, plus bridges window setup & self-updates.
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

    func pickZipAndInstallUpdate(completion: @escaping (String?) -> Void) {
        start()
        guard let plugin else {
            completion("MacBridge plugin is not loaded.")
            return
        }
        plugin.pickZipAndInstallUpdate(completion: completion)
    }

    func installUpdateFromZip(atPath path: String, completion: @escaping (String?) -> Void) {
        start()
        guard let plugin else {
            completion("MacBridge plugin is not loaded.")
            return
        }
        plugin.installUpdateFromZip(atPath: path, completion: completion)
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
            ws.sizeRestrictions?.minimumSize = CGSize(width: 520, height: 600)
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

/// Checks GitHub Releases for newer `Blitterski-macOS.zip` builds and installs either
/// the latest release or a user-selected `.zip` in place without re-running a DMG installer.
@MainActor
final class MacUpdater: ObservableObject {
    static let shared = MacUpdater()

    @Published var isBusy = false
    @Published var status: String?
    @Published var error: String?
    @Published var availableVersion: String?
    @Published var downloadURL: URL?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    private struct ReleaseInfo: Decodable {
        let tag_name: String
        let assets: [Asset]
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
        }
    }

    func checkForUpdate(silent: Bool = false) async {
        guard !isBusy else { return }
        if !silent {
            isBusy = true
            status = "Checking for updates…"
            error = nil
        }
        defer { if !silent { isBusy = false } }

        guard let url = URL(string: "https://api.github.com/repos/BoxIsMyNamee/blitterski/releases/latest") else { return }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Blitterski-macOS", forHTTPHeaderField: "User-Agent")

        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            let rel = try JSONDecoder().decode(ReleaseInfo.self, from: data)
            let remoteBuild = Int(rel.tag_name.replacingOccurrences(of: "build-", with: "")) ?? 0
            let zipAsset = rel.assets.first { $0.name.lowercased().hasSuffix(".zip") }
            if remoteBuild > currentBuild, let asset = zipAsset, let dl = URL(string: asset.browser_download_url) {
                availableVersion = "v1.0.\(remoteBuild)"
                downloadURL = dl
                if !silent { status = "Update available: v1.0.\(remoteBuild)" }
            } else {
                availableVersion = nil
                downloadURL = nil
                if !silent { status = "You're up to date (v\(currentVersion))." }
            }
        } catch {
            if !silent {
                self.error = "Couldn't check for updates: \(error.localizedDescription)"
                self.status = nil
            }
        }
    }

    func downloadAndInstallLatest() async {
        guard !isBusy else { return }
        if downloadURL == nil {
            await checkForUpdate(silent: false)
        }
        guard let dl = downloadURL else { return }

        isBusy = true
        error = nil
        status = "Downloading \(availableVersion ?? "update")…"

        do {
            let (tmpFile, _) = try await URLSession.shared.download(from: dl)
            let zipURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("Blitterski-macOS-\(UUID().uuidString).zip")
            try? FileManager.default.removeItem(at: zipURL)
            try FileManager.default.moveItem(at: tmpFile, to: zipURL)
            status = "Installing update & relaunching…"
            MacSwipeBus.shared.installUpdateFromZip(atPath: zipURL.path) { [weak self] err in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isBusy = false
                    if let err {
                        self.error = err
                        self.status = nil
                    }
                }
            }
        } catch {
            isBusy = false
            self.error = "Download failed: \(error.localizedDescription)"
            self.status = nil
        }
    }

    func installFromLocalZip() {
        guard !isBusy else { return }
        error = nil
        status = "Choose Blitterski-macOS.zip…"
        MacSwipeBus.shared.pickZipAndInstallUpdate { [weak self] err in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let err {
                    self.error = err
                    self.status = nil
                } else {
                    self.status = nil
                }
            }
        }
    }
}
#endif
