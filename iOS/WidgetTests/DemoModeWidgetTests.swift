import XCTest
import WidgetKit
import UsageCore

/// Demo mode in the widget: sample accounts and usage, no registry read, no fetch.
final class DemoModeWidgetTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Counts calls into the live data paths; demo mode must leave both at zero.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        func hit() { lock.lock(); n += 1; lock.unlock() }
    }

    private func provider(demo: Bool, calls: Calls) -> UsageTimelineProvider {
        UsageTimelineProvider(
            fetch: { _ in calls.hit(); return (nil, .offline) },
            cacheRead: { _ in nil },
            loadEntries: { calls.hit(); return [] },
            loadSettings: { (.default, .glass) },
            now: { [now] in now },
            timeout: 20,
            isDemo: { demo }
        )
    }

    func testDemoShowsSampleWithoutFetching() async throws {
        let calls = Calls()
        let t = await provider(demo: true, calls: calls).makeTimeline(intent: SelectAccountMetersIntent(), family: .small)
        XCTAssertEqual(calls.count, 0)
        let first = try XCTUnwrap(t.entries.first)
        XCTAssertEqual(first.account?.id, SampleData.claudeMax)
        XCTAssertEqual(first.snapshot, SampleData.demo(now: now).snapshots[SampleData.claudeMax])
        XCTAssertEqual(first.status, .fresh)
    }

    func testDemoResolvesAConfiguredSampleAccount() async throws {
        let intent = SelectAccountMetersIntent()
        intent.account = AccountEntity(id: SampleData.codex.rawValue, name: "Codex", kind: .codex)
        let t = await provider(demo: true, calls: Calls()).makeTimeline(intent: intent, family: .small)
        XCTAssertEqual(t.entries.first?.account?.id, SampleData.codex)
        XCTAssertEqual(t.entries.first?.snapshot?.accountID, SampleData.codex)
    }

    func testDemoOffUsesTheLivePath() async {
        let calls = Calls()
        _ = await provider(demo: false, calls: calls).makeTimeline(intent: SelectAccountMetersIntent(), family: .small)
        XCTAssertEqual(calls.count, 1) // loadEntries; no account, so no fetch
    }

    /// The default `isDemo` reads the app's flag from App Group defaults.
    func testDefaultReadsTheAppGroupFlag() {
        let defaults = AppGroup.defaults
        let was = DemoMode.isOn(defaults)
        defer { DemoMode.set(was, in: defaults) }
        DemoMode.set(true, in: defaults)
        XCTAssertTrue(UsageTimelineProvider().isDemo())
        DemoMode.set(false, in: defaults)
        XCTAssertFalse(UsageTimelineProvider().isDemo())
    }
}
