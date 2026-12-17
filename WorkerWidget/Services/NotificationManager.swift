import AppKit
import Foundation
import UserNotifications

final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()
    
    private let userDefaults = UserDefaults.standard
    private let lastKnownBuildsKey = "last_known_builds"
    private let staleSuccessAge: TimeInterval = 60 * 60
    private let buildStatusCategoryIdentifier = "build_status_category"
    private let openBuildActionIdentifier = "open_build"
    
    private override init() {
        super.init()
    }
    
    // MARK: - Permission Management
    
    func requestNotificationPermission() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerNotificationActions()

        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if granted {
                DiagnosticsManager.shared.log(.info, category: "notifications", message: "Notification permission granted")
            } else {
                if let error {
                    DiagnosticsManager.shared.recordError(error, category: "notifications", message: "Notification permission request failed")
                } else {
                    DiagnosticsManager.shared.log(.warning, category: "notifications", message: "Notification permission denied")
                }
            }
        }
    }
    
    // MARK: - Build Status Tracking
    
    struct KnownBuild: Codable {
        let id: String
        let status: BuildStatus.BuildStatusType
        let createdAt: Date
        /// Whether the last finished build failed, kept while a new one runs.
        let wasFailing: Bool
    }

    enum Event {
        case failed, recovered, deployed
    }

    /// Compares checked builds with the last known ones. Pass only builds that
    /// were actually fetched; projects left out keep their baseline.
    func checkForBuildStatusChanges(_ builds: [BuildStatus], accountId: String) {
        var known = getKnownBuilds()
        // First load — save baseline without notifying
        let isFirstLoad = known.isEmpty

        for build in builds {
            let previous = known[build.projectKey]
            if !isFirstLoad, let event = event(for: build, previous: previous) {
                send(event, for: build, accountId: accountId)
            }

            let wasFailing: Bool
            switch build.status {
            case .failure: wasFailing = true
            case .success: wasFailing = false
            default: wasFailing = previous?.wasFailing ?? false
            }
            known[build.projectKey] = KnownBuild(
                id: build.id,
                status: build.status,
                createdAt: build.createdAt,
                wasFailing: wasFailing
            )
        }

        if let data = try? JSONEncoder().encode(known) {
            userDefaults.set(data, forKey: lastKnownBuildsKey)
        }
    }

    func event(for build: BuildStatus, previous: KnownBuild?) -> Event? {
        let isRecent = Date().timeIntervalSince(build.completedAt ?? build.createdAt) < staleSuccessAge
        guard let previous else {
            // Newly listed project: only a fresh failure is news.
            return build.status == .failure && isRecent ? .failed : nil
        }

        // Same result as before, or an older build resurfacing.
        if build.id == previous.id && build.status == previous.status { return nil }
        if build.createdAt < previous.createdAt { return nil }

        switch build.status {
        case .failure: return .failed
        case .success where previous.wasFailing: return .recovered
        // Skip the backlog after the Mac has been asleep or the app closed.
        case .success: return isRecent ? .deployed : nil
        default: return nil
        }
    }

    private func getKnownBuilds() -> [String: KnownBuild] {
        guard let data = userDefaults.data(forKey: lastKnownBuildsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: KnownBuild].self, from: data)) ?? [:]
    }

    // MARK: - Notification Sending

    private func send(_ event: Event, for build: BuildStatus, accountId: String) {
        let content = UNMutableNotificationContent()
        switch event {
        case .failed:
            content.title = "Build Failed"
            content.body = notificationBody(for: build, suffix: "failed")
            content.sound = .default
        case .recovered:
            content.title = "Build Recovered"
            content.body = notificationBody(for: build, suffix: "is back to green")
            content.sound = .default
        case .deployed:
            content.title = "Deployed"
            content.body = notificationBody(for: build, suffix: "is live")
        }
        content.categoryIdentifier = buildStatusCategoryIdentifier
        content.userInfo = buildUserInfo(for: build, accountId: accountId)

        let request = UNNotificationRequest(
            identifier: "build_\(build.projectKey)_\(build.id)_\(build.status.rawValue)",
            content: content,
            trigger: nil // Send immediately
        )

        let title = content.title
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                DiagnosticsManager.shared.recordError(error, category: "notifications", message: "Failed to send notification: \(title)")
            } else {
                DiagnosticsManager.shared.log(
                    .info,
                    category: "notifications",
                    message: "Sent notification: \(title)",
                    metadata: ["project": build.projectName]
                )
            }
        }
    }
    
    // MARK: - Settings
    
    func clearStoredStatuses() {
        userDefaults.removeObject(forKey: lastKnownBuildsKey)
        DiagnosticsManager.shared.log(.info, category: "notifications", message: "Cleared stored build statuses")
    }

    // MARK: - Notification Actions

    // Without this macOS drops notifications while the list is open.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }

        guard response.actionIdentifier == openBuildActionIdentifier || response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
            return
        }

        guard let urlString = response.notification.request.content.userInfo["build_url"] as? String,
              let url = URL(string: urlString) else {
            DiagnosticsManager.shared.log(.warning, category: "notifications", message: "Notification action missing build URL")
            return
        }

        NSWorkspace.shared.open(url)
    }

    private func registerNotificationActions() {
        let openBuildAction = UNNotificationAction(
            identifier: openBuildActionIdentifier,
            title: "Open Build"
        )

        let category = UNNotificationCategory(
            identifier: buildStatusCategoryIdentifier,
            actions: [openBuildAction],
            intentIdentifiers: []
        )

        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    private func buildUserInfo(for build: BuildStatus, accountId: String) -> [String: String] {
        guard let url = BuildDestination.dashboardURL(for: build, accountId: accountId) else {
            return [:]
        }

        return ["build_url": url.absoluteString]
    }

    private func notificationBody(for build: BuildStatus, suffix: String) -> String {
        var body = "\(build.projectName) (\(build.projectType.rawValue)) \(suffix)"

        if let branch = build.branch {
            body += " on \(branch)"
        }

        return body
    }
}
