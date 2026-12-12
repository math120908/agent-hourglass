import Foundation
import UsageCore

/// The one fixed usage dataset: snapshot renders and tests read it at a fixed date (`Fixtures`), and
/// demo mode reads it relative to the current time, so App Review sees every card state with no account.
enum SampleData {
    static let claudeMax = AccountID(kind: .claude, remoteID: "happy-hippo")
    static let claudePro = AccountID(kind: .claude, remoteID: "eevee")
    static let codex = AccountID(kind: .codex, remoteID: "acct-synthetic")

    static var ids: [AccountID] { [claudeMax, claudePro, codex] }

    /// Display names shown in demo mode; renders keep their own (`Fixtures.entries`).
    static let demoNames: [AccountID: String] = [claudeMax: "Claude Max", claudePro: "Claude Pro", codex: "Codex"]

    /// The weekly reset demo mode uses: the 7-day window is 52% elapsed, as in the renders.
    static func weeklyReset(now: Date) -> Date { now.addingTimeInterval(0.48 * 7 * 86_400) }

    static func entries(names: [AccountID: String] = demoNames, addedAt: Date) -> [AccountEntry] {
        ids.enumerated().map { i, id in
            AccountEntry(id: id, kind: id.kind ?? .claude, displayName: names[id] ?? "", remoteLogin: nil, order: i, addedAt: addedAt, status: "active")
        }
    }

    /// Keyed by `AccountID` (AccountEntry is not Hashable in UsageCore).
    static func snapshots(now: Date, weeklyReset: Date) -> [AccountID: UsageSnapshot] {
        let fetched = now.addingTimeInterval(-40)
        let week = Duration.seconds(7 * 86_400)
        let session = Duration.seconds(5 * 3600)
        let sessionReset = now.addingTimeInterval(2 * 3600)
        return [
            claudeMax: UsageSnapshot(
                accountID: claudeMax,
                fetchedAt: fetched,
                plan: "max_20x",
                meters: [
                    Meter(kind: .session5h, label: "Session", percentUsed: 1, windowLength: session),
                    Meter(kind: .weeklyAll, label: "All models", percentUsed: 39, resetsAt: weeklyReset, windowLength: week),
                    Meter(kind: .weeklyModel, label: "Fable", percentUsed: 21, resetsAt: weeklyReset, windowLength: week),
                ]
            ),
            claudePro: UsageSnapshot(
                accountID: claudePro,
                fetchedAt: fetched,
                plan: "pro",
                meters: [
                    Meter(kind: .session5h, label: "Session", percentUsed: 82, resetsAt: sessionReset, windowLength: session, severity: .warning),
                    Meter(kind: .weeklyAll, label: "All models", percentUsed: 91, resetsAt: weeklyReset, windowLength: week, severity: .critical),
                ]
            ),
            codex: UsageSnapshot(
                accountID: codex,
                fetchedAt: fetched,
                plan: "go",
                meters: [
                    Meter(
                        kind: .window,
                        label: Meter.windowLabel(seconds: 2_592_000),
                        percentUsed: 12,
                        resetsAt: now.addingTimeInterval(1_296_000),
                        windowLength: .seconds(2_592_000)
                    ),
                ]
            ),
        ]
    }

    /// Reset radar timeline (merged, newest first), shaped like codex-reset.com events. Made up, so no
    /// links: a row with no URL is not tappable.
    static func resetEvents(now: Date) -> [ResetEvent] {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(identifier: "UTC")
        day.dateFormat = "yyyy-MM-dd"
        func ev(_ id: String, _ kind: ResetEvent.Kind, _ summary: String, hoursAgo: Double, confirmed: Bool = true) -> ResetEvent {
            let at = now.addingTimeInterval(-hoursAgo * 3600)
            return ResetEvent(
                id: id,
                day: day.string(from: at),
                kind: kind,
                summary: summary,
                url: nil,
                at: at,
                confirmed: confirmed
            )
        }
        return [
            ev("5", .reset, "Lands by midnight PST.", hoursAgo: 31),
            ev("4", .reset, "Day 21/ Much requested iCloud Mail & Calendar plugins. Just kidding, today is a reset.", hoursAgo: 75),
            ev("3", .reset, "By midnight PST", hoursAgo: 100),
            ev("2", .credits, "Credits top-up for Plus and Pro plans.", hoursAgo: 125),
            ev("1", .reset, "Rolling out over the next few hours.", hoursAgo: 170, confirmed: false),
        ]
    }

    /// Demo mode's dataset at `now`: entries, snapshots and radar events, all relative to `now`.
    static func demo(now: Date) -> (entries: [AccountEntry], snapshots: [AccountID: UsageSnapshot]) {
        (entries(addedAt: now), snapshots(now: now, weeklyReset: weeklyReset(now: now)))
    }
}

/// Demo mode flag, in App Group defaults so the widget reads what the app set. Off by default.
enum DemoMode {
    static let key = "demoMode.enabled"

    static func isOn(_ defaults: UserDefaults) -> Bool { defaults.bool(forKey: key) }

    static func set(_ on: Bool, in defaults: UserDefaults) {
        if on { defaults.set(true, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}
