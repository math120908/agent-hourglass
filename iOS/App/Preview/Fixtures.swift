import Foundation
import UsageCore

/// `SampleData` at a fixed date, for previews, snapshot renders, and tests. iOS v1: Claude and Codex only.
@MainActor
enum Fixtures {
    static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Dublin")!
        return c
    }

    /// Fri 23 Oct 2026 23:00 Dublin.
    static var weeklyReset: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 23, hour: 23))!
    }

    /// The 7-day weekly window is 52% elapsed.
    static var now: Date { weeklyReset.addingTimeInterval(-0.48 * 7 * 86_400) }

    static let snorlax = SampleData.claudeMax
    static let eevee = SampleData.claudePro
    static let mewtwo = SampleData.codex

    /// Snapshot-only extras shared by both card catalogs.
    static let jigglypuff = AccountID(kind: .claude, remoteID: "jigglypuff")
    static let ditto = AccountID(kind: .claude, remoteID: "ditto")

    static func claudeExtra(_ id: AccountID, _ name: String, order: Int) -> AccountEntry {
        AccountEntry(id: id, kind: .claude, displayName: name, remoteLogin: nil, order: order, addedAt: now, status: "active")
    }

    /// Jigglypuff reuses Snorlax's usage (and Max plan) under its own id.
    static var jigglypuffSnapshot: UsageSnapshot {
        var s = snapshots()[snorlax]!
        s.accountID = jigglypuff
        return s
    }

    static var entries: [AccountEntry] {
        SampleData.entries(names: [snorlax: "Snorlax", eevee: "Eevee", mewtwo: "Mewtwo"], addedAt: now)
    }

    /// Keyed by `AccountID` (AccountEntry is not Hashable in UsageCore).
    static func snapshots() -> [AccountID: UsageSnapshot] {
        SampleData.snapshots(now: now, weeklyReset: weeklyReset)
    }

    /// App state with every fixture account loaded; `statuses` overrides the default `.fresh`.
    static func appState(statuses: [AccountID: AccountStatus] = [:]) -> AppState {
        let fixedNow = now
        let state = AppState(now: { fixedNow })
        for (id, snap) in snapshots() { state.snapshots[id] = snap }
        for e in entries {
            state.accounts.append(e.id)
            state.names[e.id] = e.displayName
            state.statuses[e.id] = statuses[e.id] ?? .fresh
            state.lastSuccess[e.id] = fixedNow.addingTimeInterval(-40)
        }
        return state
    }

    /// Reset radar timeline (merged, newest first), shaped like codex-reset.com events.
    static var resetEvents: [ResetEvent] { SampleData.resetEvents(now: now) }
}
