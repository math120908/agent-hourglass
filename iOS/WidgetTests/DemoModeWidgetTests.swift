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

    /// `isDemo` follows the app's flag in its defaults suite (a throwaway suite here, the App Group's live).
    func testDemoFlagReadsTheSuite() throws {
        let suite = "test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let isDemo = UsageTimelineProvider.demoFlag(suite: suite)
        XCTAssertFalse(isDemo())
        DemoMode.set(true, in: defaults)
        XCTAssertTrue(isDemo())
        DemoMode.set(false, in: defaults)
        XCTAssertFalse(isDemo())
    }

    /// Every demo entry carries the "Sample" tag; live entries never do.
    func testDemoEntriesAreTaggedSample() async {
        let demo = await provider(demo: true, calls: Calls()).makeTimeline(intent: SelectAccountMetersIntent(), family: .small)
        XCTAssertFalse(demo.entries.isEmpty)
        XCTAssertTrue(demo.entries.allSatisfy(\.isSample))
        let account = AccountEntry(id: AccountID(rawValue: "claude:real")!, kind: .claude, displayName: "Real", remoteLogin: nil, order: 0, addedAt: now, status: "ok")
        let snapshot = SampleData.demo(now: now).snapshots[SampleData.claudeMax].map {
            UsageSnapshot(accountID: account.id, fetchedAt: $0.fetchedAt, plan: $0.plan, meters: $0.meters)
        }
        let live = UsageTimelineProvider(
            fetch: { _ in (snapshot, .fresh) },
            cacheRead: { _ in nil },
            loadEntries: { [account] },
            loadSettings: { (.default, .glass) },
            now: { [now] in now },
            timeout: 20,
            isDemo: { false }
        )
        let t = await live.makeTimeline(intent: SelectAccountMetersIntent(), family: .small)
        XCTAssertFalse(t.entries.isEmpty)
        XCTAssertFalse(t.entries.contains(where: \.isSample))
    }

    /// A widget set to a sample account during review falls back to the first real account after Exit.
    func testSampleAccountIdFallsBackAfterDemo() {
        let real = AccountEntry(id: AccountID(rawValue: "claude:real")!, kind: .claude, displayName: "Real", remoteLogin: nil, order: 0, addedAt: now, status: "ok")
        XCTAssertEqual(AccountCatalog.resolve(SampleData.codex.rawValue, in: [real])?.id, real.id)
        XCTAssertNil(AccountCatalog.resolve(SampleData.codex.rawValue, in: []))
    }
}
