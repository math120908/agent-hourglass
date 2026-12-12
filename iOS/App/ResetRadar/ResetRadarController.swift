import BackgroundTasks
import os
import SwiftUI
import UIKit
import UsageCore
@preconcurrency import UserNotifications

/// Drives the Codex reset radar: checks on foreground and in a BGAppRefreshTask, posts notifications,
/// and presents the timeline row.
@MainActor
@Observable
final class ResetRadarController: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let showKey = "resetRadar.show"
    nonisolated static let notifyKey = "resetRadar.notify"
    nonisolated static let notifyCreditsKey = "resetRadar.notifyCredits"
    nonisolated static let taskID = "cc.kuoc.agent-hourglass.reset-radar"
    nonisolated private static let log = Logger(subsystem: "cc.kuoc.agent-hourglass", category: "ResetRadar")

    private(set) var events: [ResetEvent]
    /// Demo mode: `events` are `SampleData`'s, and nothing is fetched, notified or scheduled.
    private(set) var isSample = false
    /// Read on every check (not cached), so a cold or background launch in demo mode never reaches the feed.
    @ObservationIgnored private let isDemo: @MainActor () -> Bool
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let feed: ResetRadarFeed?
    @ObservationIgnored private let defaults: UserDefaults
    /// Submitting an unregistered id throws an ObjC exception, so scheduling waits for registration.
    @ObservationIgnored private var isRegistered = false
    @ObservationIgnored private let auth: NotificationAuth
    /// The permission request started by turning `notify` on; tests await it.
    @ObservationIgnored private(set) var permissionTask: Task<Void, Never>?
    /// Set when a request found notifications denied (and turned `notify` off); Settings explains it.
    private(set) var notifyDenied = false
    /// Events older than this are not news: marked seen without posting, so a backlog never replays.
    nonisolated static let maxNotifyAge: TimeInterval = 24 * 3600

    /// Notification authorization seam; tests inject a fake.
    struct NotificationAuth: Sendable {
        var status: @Sendable () async -> UNAuthorizationStatus
        var request: @Sendable () async -> Void

        static let live = NotificationAuth(
            status: { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus },
            request: { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        )
    }

    init(
        events: [ResetEvent] = [],
        feed: ResetRadarFeed? = nil,
        defaults: UserDefaults = .standard,
        auth: NotificationAuth = .live,
        isDemo: @escaping @MainActor () -> Bool = { false },
        now: @escaping () -> Date = Date.init
    ) {
        self.events = events
        self.feed = feed
        self.isDemo = isDemo
        self.now = now
        self.defaults = defaults
        self.auth = auth
        Self.registerDefaults(defaults)
        settings = ResetRadarSettings(
            show: defaults.bool(forKey: Self.showKey),
            notify: defaults.bool(forKey: Self.notifyKey),
            notifyCredits: defaults.bool(forKey: Self.notifyCreditsKey)
        )
        super.init()
        // Set before launch completes so a cold-launch notification tap is delivered.
        if feed != nil { UNUserNotificationCenter.current().delegate = self }
    }

    nonisolated static var userAgent: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return "AgentHourglass/\(version) (+https://github.com/math120908/agent-hourglass)"
    }

    /// Live controller hitting codex-reset.com, except in demo mode (the App Group flag).
    static func live() -> ResetRadarController {
        let feed = ResetRadarFeed(http: HTTPClient(), storage: UserDefaultsResetRadarStorage(), userAgent: userAgent)
        return ResetRadarController(feed: feed, isDemo: { DemoMode.isOn(AppGroup.defaults) })
    }

    nonisolated static func registerDefaults(_ defaults: UserDefaults) {
        let d = ResetRadarSettings()
        defaults.register(defaults: [showKey: d.show, notifyKey: d.notify, notifyCreditsKey: d.notifyCredits])
    }

    /// UserDefaults-backed; observable so the settings toggles and the card row update live.
    var settings: ResetRadarSettings {
        didSet {
            guard settings != oldValue else { return }
            defaults.set(settings.show, forKey: Self.showKey)
            defaults.set(settings.notify, forKey: Self.notifyKey)
            defaults.set(settings.notifyCredits, forKey: Self.notifyCreditsKey)
            if settings.notify, !oldValue.notify {
                permissionTask = Task { await requestPermission() }
            }
        }
    }

    // MARK: Background refresh

    /// Must run before the app finishes launching.
    func registerBackgroundTask() {
        isRegistered = true
        // The handler inherits @MainActor isolation; `using: nil` ran it on a background queue and trapped.
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskID, using: .main) { [weak self] task in
            nonisolated(unsafe) let task = task
            Task { @MainActor in
                guard let self else { task.setTaskCompleted(success: false); return }
                let work = Task { await self.refreshNow() }
                // @Sendable keeps it nonisolated: the system may call it off the main queue.
                task.expirationHandler = { @Sendable in work.cancel() }
                await work.value
                self.scheduleBackgroundRefresh()
                task.setTaskCompleted(success: true)
            }
        }
    }

    nonisolated static func refreshRequest(now: Date) -> BGAppRefreshTaskRequest {
        let r = BGAppRefreshTaskRequest(identifier: taskID)
        r.earliestBeginDate = now.addingTimeInterval(3600)
        return r
    }

    func scheduleBackgroundRefresh(now: Date = Date()) {
        guard isRegistered, !isDemo() else { return }
        do { try BGTaskScheduler.shared.submit(Self.refreshRequest(now: now)) } catch {
            Self.log.info("bg refresh submit failed error=\(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// Foreground check (throttled to 60 s inside the feed), then re-arm the background task.
    /// Does not prompt by itself: the prompt waits for the first notification to post.
    func sceneBecameActive() async {
        await refreshNow(mayPrompt: true)
        scheduleBackgroundRefresh()
    }

    /// Asks for notification permission; the system shows the prompt only while undetermined.
    /// Never in demo mode. A denial turns `notify` off so the toggle matches what iOS allows.
    private func requestPermission() async {
        guard !isDemo() else { return }
        await auth.request()
        notifyDenied = await auth.status() == .denied
        if notifyDenied { settings.notify = false }
    }

    /// Re-reads the demo flag. On: sample events. Off after being on: a live check (or the feed's
    /// stored timeline when throttled) and the background task re-armed.
    func demoModeChanged() async {
        if showSampleIfDemo() { return }
        guard isSample else { return }
        await refreshNow()
        scheduleBackgroundRefresh()
    }

    /// In demo mode replaces `events` with `SampleData` at `now()` and returns true.
    private func showSampleIfDemo() -> Bool {
        guard isDemo() else { return false }
        isSample = true
        events = SampleData.resetEvents(now: now())
        return true
    }

    /// `mayPrompt` only from the foreground: a background task cannot show the permission prompt.
    func refreshNow(mayPrompt: Bool = false) async {
        if showSampleIfDemo() { return }
        if isSample { isSample = false; events = [] }
        guard let feed else { return }
        let settings = settings
        let toNotify = await feed.check(settings: settings)
        events = await feed.events
        let at = now()
        await feed.markNotified(toNotify.filter { !Self.isFresh($0, now: at) })
        let fresh = toNotify.filter { Self.isFresh($0, now: at) }
        guard settings.notify, !fresh.isEmpty else { return }
        let posted = await post(fresh, mayPrompt: mayPrompt)
        await feed.markNotified(posted)
    }

    /// Posts `events` and returns those whose request was accepted; [] when not authorized, which
    /// leaves them unseen so the next check retries. Prompts first only when `mayPrompt`.
    private func post(_ events: [ResetEvent], mayPrompt: Bool) async -> [ResetEvent] {
        let center = UNUserNotificationCenter.current()
        if mayPrompt, await auth.status() == .notDetermined { await requestPermission() }
        guard [.authorized, .provisional].contains(await auth.status()) else {
            Self.log.info("notification authorization not granted")
            return []
        }
        var posted: [ResetEvent] = []
        for e in events {
            let content = UNMutableNotificationContent()
            content.title = e.kind == .credits ? "Codex credits event" : "Codex usage reset 🎉"
            content.body = Self.truncated(e.summary, 140)
            if let url = e.url { content.userInfo = ["url": url.absoluteString] }
            do {
                try await center.add(UNNotificationRequest(identifier: "reset-radar.\(e.dedupeKey)", content: content, trigger: nil))
                posted.append(e)
            } catch {
                Self.log.error("notification post failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return posted
    }

    /// Within `maxNotifyAge` of `now`. A day-only event counts from the end of its (UTC) day.
    nonisolated static func isFresh(_ e: ResetEvent, now: Date) -> Bool {
        let dayIn = DateFormatter()
        dayIn.locale = Locale(identifier: "en_US_POSIX")
        dayIn.timeZone = TimeZone(identifier: "UTC")
        dayIn.dateFormat = "yyyy-MM-dd"
        guard let when = e.at ?? dayIn.date(from: e.day).map({ $0.addingTimeInterval(24 * 3600) }) else { return false }
        return now.timeIntervalSince(when) < maxNotifyAge
    }

    nonisolated static func truncated(_ s: String, _ n: Int) -> String {
        s.count <= n ? s : String(s.prefix(n - 1)) + "…"
    }

    // MARK: Presentation

    struct Entry: Identifiable {
        let id: String
        let isCredits: Bool
        let confirmed: Bool
        let meta: String
        let summary: String
        let url: URL?
    }

    func caption(now: Date) -> String? { ResetRadarLogic.lastResetCaption(events, now: now) }

    func entries(calendar: Calendar) -> [Entry] {
        let posix = Locale(identifier: "en_US_POSIX")
        let fmt = DateFormatter()
        fmt.calendar = calendar
        fmt.timeZone = calendar.timeZone
        fmt.locale = posix
        fmt.dateFormat = "MMM d HH:mm"
        let dayIn = DateFormatter()
        dayIn.locale = posix
        dayIn.timeZone = TimeZone(identifier: "UTC")
        dayIn.dateFormat = "yyyy-MM-dd"
        let dayOut = DateFormatter()
        dayOut.locale = posix
        dayOut.timeZone = dayIn.timeZone
        dayOut.dateFormat = "MMM d"
        return events.map { e in
            let when = e.at.map(fmt.string(from:)) ?? dayIn.date(from: e.day).map(dayOut.string(from:)) ?? e.day
            return Entry(
                id: e.id,
                isCredits: e.kind == .credits,
                confirmed: e.confirmed,
                meta: when + (e.confirmed ? " | confirmed" : ""),
                summary: e.summary,
                url: e.url
            )
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let s = response.notification.request.content.userInfo["url"] as? String, let url = URL(string: s) {
            DispatchQueue.main.async { UIApplication.shared.open(url) }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

extension EnvironmentValues {
    @Entry var resetRadar: ResetRadarController?
}
