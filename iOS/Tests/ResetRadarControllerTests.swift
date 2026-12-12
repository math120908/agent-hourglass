import Foundation
import UserNotifications
import Testing
import UsageCore
@testable import AgentHourglass

@Test func resetRadarRefreshRequestUsesPlanIDAndOneHour() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let r = ResetRadarController.refreshRequest(now: now)
    #expect(r.identifier == "cc.kuoc.agent-hourglass.reset-radar")
    #expect(r.earliestBeginDate == now.addingTimeInterval(3600))
}

@Test func resetRadarTaskIDIsPermittedInInfoPlist() {
    let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
    #expect(ids?.contains(ResetRadarController.taskID) == true)
    let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
    #expect(modes?.contains("fetch") == true)
}

@MainActor @Test func resetRadarSettingsDefaultsAndRoundTrip() {
    let suite = "test.\(UUID().uuidString)"
    let c = ResetRadarController(defaults: UserDefaults(suiteName: suite)!)
    #expect(c.settings == ResetRadarSettings(show: true, notify: true, notifyCredits: false))
    c.settings = ResetRadarSettings(show: false, notify: false, notifyCredits: true)
    let d = UserDefaults(suiteName: suite)!
    #expect(d.bool(forKey: "resetRadar.show") == false)
    #expect(d.bool(forKey: "resetRadar.notify") == false)
    #expect(d.bool(forKey: "resetRadar.notifyCredits") == true)
    #expect(ResetRadarController(defaults: d).settings == c.settings)
}

@Test func resetRadarUserAgentMatchesPlan() {
    #expect(ResetRadarController.userAgent.hasPrefix("AgentHourglass/"))
    #expect(ResetRadarController.userAgent.hasSuffix(" (+https://github.com/math120908/agent-hourglass)"))
}

@MainActor @Test func resetRadarEntriesMarkConfirmed() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let at = Date(timeIntervalSince1970: 1_793_169_338) // 2026-10-28T06:35:38Z
    let c = ResetRadarController(events: [
        ResetEvent(id: "a", day: "2026-10-28", kind: .reset, summary: "s", url: nil, at: at, confirmed: true),
        ResetEvent(id: "b", day: "2026-10-26", kind: .credits, summary: "t", url: nil, at: nil, confirmed: false),
    ], defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
    let e = c.entries(calendar: cal)
    #expect(e.map(\.meta) == ["Oct 28 06:35 | confirmed", "Oct 26"])
    #expect(e[1].isCredits)
}

/// Permission is asked lazily: never at launch or in demo mode; on the first notification that
/// would post (foreground only) or when notify is turned on in Settings.
@MainActor
struct ResetRadarPermissionTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// A confirmed reset announced `hoursAgo` before `start`.
    private static func reset(_ id: String, day: String, hoursAgo: Double) -> String {
        let at = ISO8601DateFormatter().string(from: start.addingTimeInterval(-hoursAgo * 3600))
        return #"{"id":"\#(id)","date":"\#(day)","type":"reset","summary":"s","confirmed":true,"announced_at":"\#(at)"}"#
    }

    private static let fresh = reset("r1", day: "2027-01-15", hoursAgo: 1)
    private static let freshKey = "reset|2027-01-15"
    private static let stale = reset("r0", day: "2027-01-13", hoursAgo: 50)
    private static let staleKey = "reset|2027-01-13"

    private struct Harness {
        let c: ResetRadarController
        let log: AuthLog
        let storage: UserDefaultsResetRadarStorage
        let clock: TestClock
    }

    /// `seen: nil` is a first run; otherwise the given keys are already seen.
    private func make(
        status: UNAuthorizationStatus,
        afterRequest: UNAuthorizationStatus = .denied,
        events: [String] = [],
        seen: Set<String>? = [],
        demo: Bool = false
    ) -> Harness {
        let log = AuthLog(status)
        let auth = ResetRadarController.NotificationAuth(
            status: { await log.status },
            request: { await log.request(then: afterRequest) }
        )
        let defaults = UserDefaults(suiteName: "test.\(UUID().uuidString)")!
        let storage = UserDefaultsResetRadarStorage(defaults: defaults)
        if let seen { storage.setSeenKeys(seen) }
        let clock = TestClock(Self.start)
        let body = #"{"events":["# + events.joined(separator: ",") + "]}"
        let feed = ResetRadarFeed(
            http: HTTPClient(transport: StaticTransport(body)),
            storage: storage,
            userAgent: "test",
            now: { clock.now }
        )
        let c = ResetRadarController(feed: feed, defaults: defaults, auth: auth, isDemo: { demo }, now: { clock.now })
        return Harness(c: c, log: log, storage: storage, clock: clock)
    }

    @Test func launchDoesNotPrompt() async {
        let h = make(status: .notDetermined)
        #expect(h.c.settings.notify)
        await h.c.sceneBecameActive()
        #expect(await h.log.requests == 0)
    }

    /// App Review: a fresh install sees a non-empty timeline, seeds it all as seen and never asks.
    @Test func firstLaunchSeedsTimelineWithoutPrompt() async {
        let h = make(status: .notDetermined, events: [Self.fresh, Self.stale], seen: nil)
        await h.c.sceneBecameActive()
        #expect(await h.log.requests == 0)
        #expect(h.storage.seenKeys() == [Self.freshKey, Self.staleKey])
    }

    @Test func demoNeverPrompts() async {
        let h = make(status: .notDetermined, events: [Self.fresh], demo: true)
        await h.c.sceneBecameActive()
        h.c.settings.notify = false
        h.c.settings.notify = true
        await h.c.permissionTask?.value
        #expect(await h.log.requests == 0)
    }

    /// The first notification that would post asks; denied turns notify off and posts nothing,
    /// and the next check (notify off) records the event as seen.
    @Test func firstPostPromptsAndDenialTurnsNotifyOff() async {
        let h = make(status: .notDetermined, events: [Self.fresh])
        await h.c.sceneBecameActive()
        #expect(await h.log.requests == 1)
        #expect(!h.c.settings.notify)
        #expect(h.storage.seenKeys()?.contains(Self.freshKey) == false)
        h.clock.advance(61)
        await h.c.refreshNow()
        #expect(h.storage.seenKeys()?.contains(Self.freshKey) == true)
    }

    /// Control: a background refresh cannot show the prompt, so it never asks; the event stays
    /// unseen for the next foreground check.
    @Test func backgroundPostDoesNotPrompt() async {
        let h = make(status: .notDetermined, events: [Self.fresh])
        await h.c.refreshNow()
        #expect(await h.log.requests == 0)
        #expect(h.c.settings.notify)
        #expect(h.storage.seenKeys()?.contains(Self.freshKey) == false)
    }

    /// A backlog older than a day is marked seen without posting (or prompting); a fresh one is not.
    @Test func staleBacklogIsSeenWithoutPrompt() async {
        let h = make(status: .notDetermined, events: [Self.stale])
        await h.c.sceneBecameActive()
        #expect(await h.log.requests == 0)
        #expect(h.storage.seenKeys() == [Self.staleKey])
    }

    @Test func turningNotifyOnPrompts() async {
        let h = make(status: .notDetermined, afterRequest: .authorized)
        h.c.settings.notify = false
        h.c.settings.notify = true
        await h.c.permissionTask?.value
        #expect(await h.log.requests == 1)
        #expect(h.c.settings.notify)
        #expect(!h.c.notifyDenied)
    }

    /// Already denied in iOS Settings: the toggle snaps back off and Settings says why.
    @Test func turningNotifyOnWhileDeniedSnapsBack() async {
        let h = make(status: .denied)
        h.c.settings.notify = false
        h.c.settings.notify = true
        await h.c.permissionTask?.value
        #expect(!h.c.settings.notify)
        #expect(h.c.notifyDenied)
    }

    @Test func freshnessIsADay() {
        let e = { (at: Date?, day: String) in
            ResetEvent(id: "x", day: day, kind: .reset, summary: "", url: nil, at: at, confirmed: true)
        }
        let now = Self.start // 2027-01-15T08:00:00Z
        #expect(ResetRadarController.isFresh(e(now.addingTimeInterval(-23 * 3600), "2027-01-14"), now: now))
        #expect(!ResetRadarController.isFresh(e(now.addingTimeInterval(-25 * 3600), "2027-01-14"), now: now))
        #expect(ResetRadarController.isFresh(e(nil, "2027-01-14"), now: now))
        #expect(!ResetRadarController.isFresh(e(nil, "2027-01-13"), now: now))
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { current = start }
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private actor AuthLog {
    private(set) var status: UNAuthorizationStatus
    private(set) var requests = 0
    init(_ status: UNAuthorizationStatus) { self.status = status }
    func request(then next: UNAuthorizationStatus) {
        requests += 1
        if status == .notDetermined { status = next }
    }
}

private struct StaticTransport: HTTPTransport {
    let body: String
    init(_ body: String) { self.body = body }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
