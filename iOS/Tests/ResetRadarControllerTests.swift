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
    /// One confirmed reset that the seeded (empty, non-nil) seen set has not recorded.
    private static let timeline = #"{"events":[{"id":"r1","date":"2026-12-12","type":"reset","summary":"s","confirmed":true}]}"#

    private func make(
        status: UNAuthorizationStatus,
        afterRequest: UNAuthorizationStatus = .denied,
        newEvent: Bool = false,
        demo: Bool = false
    ) -> (ResetRadarController, AuthLog) {
        let log = AuthLog(status)
        let auth = ResetRadarController.NotificationAuth(
            status: { await log.status },
            request: { await log.request(then: afterRequest) }
        )
        let defaults = UserDefaults(suiteName: "test.\(UUID().uuidString)")!
        let storage = UserDefaultsResetRadarStorage(defaults: defaults)
        storage.setSeenKeys([])
        let body = newEvent ? Self.timeline : #"{"events":[]}"#
        let feed = ResetRadarFeed(http: HTTPClient(transport: StaticTransport(body)), storage: storage, userAgent: "test")
        let c = ResetRadarController(feed: feed, defaults: defaults, auth: auth, isDemo: { demo })
        return (c, log)
    }

    @Test func launchDoesNotPrompt() async {
        let (c, log) = make(status: .notDetermined)
        #expect(c.settings.notify)
        await c.sceneBecameActive()
        #expect(await log.requests == 0)
    }

    @Test func demoNeverPrompts() async {
        let (c, log) = make(status: .notDetermined, newEvent: true, demo: true)
        await c.sceneBecameActive()
        c.settings.notify = false
        c.settings.notify = true
        await settle()
        #expect(await log.requests == 0)
    }

    /// The first notification that would post asks; denied turns notify off and posts nothing.
    @Test func firstPostPromptsAndDenialTurnsNotifyOff() async {
        let (c, log) = make(status: .notDetermined, newEvent: true)
        await c.sceneBecameActive()
        #expect(await log.requests == 1)
        #expect(!c.settings.notify)
    }

    /// Control: a background refresh cannot show the prompt, so it never asks.
    @Test func backgroundPostDoesNotPrompt() async {
        let (c, log) = make(status: .notDetermined, newEvent: true)
        await c.refreshNow()
        #expect(await log.requests == 0)
        #expect(c.settings.notify)
    }

    @Test func turningNotifyOnPrompts() async {
        let (c, log) = make(status: .notDetermined, afterRequest: .authorized)
        c.settings.notify = false
        c.settings.notify = true
        await settle { await log.requests > 0 }
        #expect(await log.requests == 1)
        #expect(c.settings.notify)
    }

    /// Lets the settings `didSet` task run: until `done`, or a bounded number of yields.
    private func settle(until done: () async -> Bool = { false }) async {
        for _ in 0..<200 {
            if await done() { return }
            await Task.yield()
        }
    }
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
