import Foundation
import UIKit
import UserNotifications
#if !targetEnvironment(macCatalyst)
import BackgroundTasks
#endif

extension Notification.Name {
    static let openAlertsTab = Notification.Name("blitterski.openAlertsTab")
}

struct LocalNotifSettings: Codable {
    var enabled: Bool
    var replies: Bool
    var mentions: Bool
    var quotes: Bool
    var likes: Bool
    var reposts: Bool
    var follows: Bool
}

private final class LocalNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .openAlertsTab, object: nil)
        }
        completionHandler()
    }
}

/// Polls Bluesky notifications via iOS Background App Refresh (`BGAppRefreshTask`)
/// and delivers native local notifications without requiring paid APNs entitlements.
@MainActor
final class LocalNotificationManager: ObservableObject {
    static let shared = LocalNotificationManager()
    static let taskIdentifier = "com.boxismynamee.twitterclient.bsky-notifs"

    private let delegate = LocalNotificationDelegate()
    private var registered = false

    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "notif.local.enabled") }
    }
    @Published var replies: Bool {
        didSet { UserDefaults.standard.set(replies, forKey: "notif.local.replies") }
    }
    @Published var mentions: Bool {
        didSet { UserDefaults.standard.set(mentions, forKey: "notif.local.mentions") }
    }
    @Published var quotes: Bool {
        didSet { UserDefaults.standard.set(quotes, forKey: "notif.local.quotes") }
    }
    @Published var likes: Bool {
        didSet { UserDefaults.standard.set(likes, forKey: "notif.local.likes") }
    }
    @Published var reposts: Bool {
        didSet { UserDefaults.standard.set(reposts, forKey: "notif.local.reposts") }
    }
    @Published var follows: Bool {
        didSet { UserDefaults.standard.set(follows, forKey: "notif.local.follows") }
    }

    @Published private(set) var permissionStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var lastChecked: Date?

    private init() {
        let d = UserDefaults.standard
        enabled = d.object(forKey: "notif.local.enabled") as? Bool ?? false
        replies = d.object(forKey: "notif.local.replies") as? Bool ?? true
        mentions = d.object(forKey: "notif.local.mentions") as? Bool ?? true
        quotes = d.object(forKey: "notif.local.quotes") as? Bool ?? true
        likes = d.object(forKey: "notif.local.likes") as? Bool ?? true
        reposts = d.object(forKey: "notif.local.reposts") as? Bool ?? true
        follows = d.object(forKey: "notif.local.follows") as? Bool ?? true
        let ts = d.double(forKey: "notif.local.lastChecked")
        lastChecked = ts > 0 ? Date(timeIntervalSince1970: ts) : nil

        UNUserNotificationCenter.current().delegate = delegate
    }

    func refreshPermissionStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        permissionStatus = settings.authorizationStatus
    }

    /// Registers the iOS background refresh handler. Call once during app launch.
    func registerBackgroundTask() {
        #if !targetEnvironment(macCatalyst)
        guard !registered else { return }
        registered = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await LocalNotificationManager.shared.handleBackgroundTask(refreshTask)
            }
        }
        #endif
    }

    func scheduleNextRefresh() {
        #if !targetEnvironment(macCatalyst)
        guard enabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
            return
        }
        let req = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(req)
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private func handleBackgroundTask(_ task: BGAppRefreshTask) async {
        scheduleNextRefresh()
        let job = Task<Bool, Never> { @MainActor in
            let client = BlueskyClient()
            let count = await self.checkNow(bsky: client, postLocal: true)
            return count >= 0
        }
        task.expirationHandler = {
            job.cancel()
        }
        let ok = await job.value
        task.setTaskCompleted(success: ok)
    }
    #endif

    /// Turns local notifications on or off, requesting iOS notification permission when enabling.
    func setEnabled(_ on: Bool, bsky: BlueskyClient) async {
        if !on {
            enabled = false
            scheduleNextRefresh()
            return
        }
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        await refreshPermissionStatus()
        guard granted else {
            enabled = false
            return
        }
        enabled = true
        // Seed last-seen marker so enabling never spams old notifications.
        if UserDefaults.standard.string(forKey: "notif.local.lastSeen") == nil,
           let items = try? await bsky.listNotificationItems(limit: 25) {
            markSeen(items: items)
        }
        scheduleNextRefresh()
    }

    /// Marks notifications as seen (called when the user opens the Alerts tab).
    func markSeen(items: [BskyNotif]) {
        guard !items.isEmpty else { return }
        let newest = items.map(\.indexedAt).max()
        let existingLast = UserDefaults.standard.string(forKey: "notif.local.lastSeen")
        if let newest, existingLast == nil || newest > (existingLast ?? "") {
            UserDefaults.standard.set(newest, forKey: "notif.local.lastSeen")
        }
        var seen = UserDefaults.standard.stringArray(forKey: "notif.local.seenIDs") ?? []
        var seenSet = Set(seen)
        for n in items {
            let id = Self.notifID(n)
            if seenSet.insert(id).inserted {
                seen.append(id)
            }
        }
        if seen.count > 120 {
            seen = Array(seen.suffix(100))
        }
        UserDefaults.standard.set(seen, forKey: "notif.local.seenIDs")
    }

    func clearBadge() {
        if #available(iOS 17.0, *) {
            UNUserNotificationCenter.current().setBadgeCount(0) { _ in }
        } else {
            UIApplication.shared.applicationIconBadgeNumber = 0
        }
    }

    /// Checks Bluesky for new notifications and posts local alerts.
    /// Returns the number of new alerts posted, or `-1` on failure.
    @discardableResult
    func checkNow(bsky: BlueskyClient, postLocal: Bool = true) async -> Int {
        guard await bsky.isLoggedIn else { return 0 }
        do {
            let items = try await bsky.listNotificationItems(limit: 25)
            let now = Date()
            lastChecked = now
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: "notif.local.lastChecked")

            let lastSeen = UserDefaults.standard.string(forKey: "notif.local.lastSeen")
            let seenSet = Set(UserDefaults.standard.stringArray(forKey: "notif.local.seenIDs") ?? [])

            // First check ever: seed state without spamming historical notifications.
            guard let lastSeen else {
                markSeen(items: items)
                return 0
            }

            let fresh = items.filter { n in
                if n.isRead == true { return false }
                let id = Self.notifID(n)
                guard !seenSet.contains(id) else { return false }
                guard n.indexedAt >= lastSeen else { return false }
                return shouldNotify(reason: n.reason)
            }

            markSeen(items: items)

            guard postLocal, !fresh.isEmpty else { return fresh.count }

            let maxIndividual = fresh.count > 5 ? 4 : fresh.count
            for n in fresh.prefix(maxIndividual) {
                await postNotification(for: n)
            }
            if fresh.count > 5 {
                let extra = fresh.count - maxIndividual
                await postSummaryNotification(extraCount: extra)
            }
            return fresh.count
        } catch {
            return -1
        }
    }

    func sendTestNotification() async {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        await refreshPermissionStatus()
        guard granted else { return }

        let content = UNMutableNotificationContent()
        content.title = "Blitterski"
        content.body = "Local notifications are working! Bluesky alerts will appear here."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false)
        let req = UNNotificationRequest(identifier: "blitterski.test.\(UUID().uuidString)", content: content, trigger: trigger)
        try? await center.add(req)
    }

    func exportSettings() -> LocalNotifSettings {
        LocalNotifSettings(
            enabled: enabled,
            replies: replies,
            mentions: mentions,
            quotes: quotes,
            likes: likes,
            reposts: reposts,
            follows: follows
        )
    }

    func restoreSettings(_ s: LocalNotifSettings, bsky: BlueskyClient) async {
        replies = s.replies
        mentions = s.mentions
        quotes = s.quotes
        likes = s.likes
        reposts = s.reposts
        follows = s.follows
        if s.enabled {
            await setEnabled(true, bsky: bsky)
        } else {
            enabled = false
            scheduleNextRefresh()
        }
    }

    // MARK: - Helpers

    private static func notifID(_ n: BskyNotif) -> String {
        n.uri + ":" + n.reason + ":" + n.indexedAt
    }

    private func shouldNotify(reason: String) -> Bool {
        switch reason {
        case "reply": return replies
        case "mention": return mentions
        case "quote": return quotes
        case "like": return likes
        case "repost": return reposts
        case "follow": return follows
        default: return false
        }
    }

    private func postNotification(for n: BskyNotif) async {
        let displayName = (n.author.displayName?.isEmpty == false)
            ? (n.author.displayName ?? n.author.handle)
            : "@\(n.author.handle)"
        let action: String
        switch n.reason {
        case "reply": action = "replied to you"
        case "mention": action = "mentioned you"
        case "quote": action = "quoted your post"
        case "like": action = "liked your post"
        case "like-via-repost": action = "liked your repost"
        case "repost": action = "reposted your post"
        case "repost-via-repost": action = "reposted your repost"
        case "follow": action = "followed you"
        case "subscribed-post": action = "posted"
        default: action = "interacted with you"
        }

        let content = UNMutableNotificationContent()
        content.title = "\(displayName) \(action)"
        let snippet = n.record?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        content.body = snippet.isEmpty ? "@\(n.author.handle)" : String(snippet.prefix(160))
        content.sound = .default
        content.userInfo = ["tab": 2]

        let req = UNNotificationRequest(
            identifier: "bsky.\(Self.notifID(n))",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(req)
    }

    private func postSummaryNotification(extraCount: Int) async {
        let content = UNMutableNotificationContent()
        content.title = "More Bluesky alerts"
        content.body = "And \(extraCount) more new notification\(extraCount == 1 ? "" : "s")."
        content.sound = .default
        content.userInfo = ["tab": 2]
        let req = UNNotificationRequest(
            identifier: "bsky.summary.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(req)
    }
}
