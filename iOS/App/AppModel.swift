import Foundation
import Observation
import os
import SwiftUI
import UIKit
import UsageCore

/// App-wide state: registry entries, cache-first snapshots, the foreground Poller, and account ops.
@MainActor @Observable
final class AppModel {
    let appState: AppState
    fileprivate(set) var entries: [AccountEntry] = []
    let service: AccountService
    var focusedAccount: AccountID?
    /// Demo mode: sample accounts from `SampleData`, no registry, Keychain or network; the Poller runs with no clients.
    /// Persisted in `displayStore.defaults` (App Group) so the widget shows the same data.
    private(set) var isDemo: Bool

    private let env: UsageEnvironment
    var http: HTTPClient { env.http }
    let displayStore: DisplaySettingsStore
    private let now: @Sendable () -> Date
    private let poller: Poller
    /// `WidgetReloader.reloadAll`; tests count calls.
    private let reloadWidgets: @MainActor () -> Void
    private static let log = Logger(subsystem: "cc.kuoc.agent-hourglass", category: "AppModel")
    static let pollFloor: Duration = .seconds(60)

    init(
        env: UsageEnvironment,
        displayStore: DisplaySettingsStore,
        now: @escaping @Sendable () -> Date = { Date() },
        reloadWidgets: @escaping @MainActor () -> Void = { WidgetReloader.reloadAll() }
    ) {
        self.env = env
        self.displayStore = displayStore
        self.now = now
        self.reloadWidgets = reloadWidgets
        appState = AppState(now: now)
        isDemo = DemoMode.isOn(displayStore.defaults)
        let box = WeakBox()
        poller = Poller(clients: [], clock: ContinuousClock(), now: now, floor: Self.pollFloor) { id, outcome in
            await MainActor.run { box.model?.deliver(id, outcome) }
        }
        service = AccountService(
            registry: env.registry,
            store: env.store,
            poller: poller,
            history: NoHistory(),
            claudeLogin: { _, _ in throw AccountServiceError.unknownAccount },
            makeClient: { env.makeClient($0) },
            now: now,
            http: env.http,
            shared: env.shared
        )
        box.model = self
    }

    private final class WeakBox: @unchecked Sendable {
        weak var model: AppModel?
    }

    private static func seconds(_ d: Duration) -> TimeInterval {
        let c = d.components
        return TimeInterval(c.seconds) + TimeInterval(c.attoseconds) / 1e18
    }

    /// Fresh iff the cached snapshot is younger than 2 x the interval.
    static func cachedStatus(fetchedAt: Date, now: Date, interval: Duration) -> AccountStatus {
        now.timeIntervalSince(fetchedAt) < 2 * Self.seconds(interval) ? .fresh : .stale
    }

    /// Reads the registry, seeds snapshots from the shared cache, and registers one client per account.
    func load() async {
        do { entries = try await env.registry.load() } catch {
            Self.log.error("registry load failed error=\(String(describing: type(of: error)), privacy: .public)")
            entries = []
        }
        entries = supported(entries)
        // A real account always wins over a flag left on. A foreground during the registry read may
        // already have shown the sample, so its cards go too; the widget still shows it until told.
        if isDemo, !entries.isEmpty {
            clearSample()
            reloadWidgets()
        }
        if isDemo { return showSample() }
        let interval = await poller.interval
        appState.effectiveInterval = interval
        let t = now()
        for e in entries {
            seed(e, interval: interval, at: t)
            if let client = env.makeClient(e.id) { await poller.add(client: client) }
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) async {
        // Re-stamping keeps the sample's ages and resets current. The Poller still starts (it has no
        // clients in demo mode), so an account added after Exit or straight from the sample is polled.
        if isDemo, phase == .active { showSample() }
        switch phase {
        case .active:
            await withBackgroundTask("foreground-poll") { [self] in
                await poller.setForeground(true)
                await poller.setUserInterval(.seconds(displayStore.settings.refreshMinutes * 60))
                appState.effectiveInterval = await poller.interval
                await poller.start()
                await poller.refreshAll(force: false)
            }
        case .background:
            await poller.stop()
            await poller.setForeground(false)
            reloadWidgets()
        default:
            break
        }
    }

    /// Manual refresh. The Poller floor, client backoff and shared cache still gate each provider.
    func refresh() async {
        if isDemo { return showSample() }
        await withBackgroundTask("manual-poll") { [self] in await poller.refreshAll(force: true) }
    }

    /// Runs `commit` (`service.addClaude/addCodex`) and shows the new account. The service polls the
    /// account before `entries` knows it, so results for unknown ids are held until the add ends.
    func add(_ commit: () async throws -> AccountID) async throws -> AccountID {
        addsInFlight += 1
        let id: AccountID
        do { id = try await commit() } catch {
            finishAdd()
            throw error
        }
        if isDemo { clearSample() }
        await reloadEntries()
        if let e = entries.first(where: { $0.id == id }) {
            seed(e, interval: appState.effectiveInterval, at: now())
        }
        finishAdd()
        reloadWidgets()
        return id
    }

    @ObservationIgnored private var addsInFlight = 0
    @ObservationIgnored private var heldResults: [AccountID: FetchOutcome] = [:]

    /// Replays held results once no add is running; any still unknown are dropped like a removed account's.
    private func finishAdd() {
        addsInFlight -= 1
        guard addsInFlight == 0 else { return }
        let held = heldResults
        heldResults = [:]
        for (id, outcome) in held { deliver(id, outcome) }
    }

    func rename(_ id: AccountID, to name: String) async throws {
        if isDemo {
            guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
            entries[i].displayName = name
            appState.names[id] = name
            return
        }
        try await env.registry.rename(id, to: name)
        await reloadEntries()
        reloadWidgets()
    }

    func reorder(_ ids: [AccountID]) async throws {
        if isDemo {
            entries = ids.compactMap { id in entries.first { $0.id == id } }
            appState.accounts = entries.map(\.id)
            return
        }
        try await env.registry.reorder(ids)
        await reloadEntries()
        reloadWidgets()
    }

    /// Deletes the Keychain item, snapshot, backoff and registry entry, then drops the card.
    func remove(_ id: AccountID) async throws {
        entries.removeAll { $0.id == id }
        dropState(id)
        if focusedAccount == id { focusedAccount = nil }
        if isDemo {
            if entries.isEmpty { await exitDemo() }
            return
        }
        do {
            try await service.remove(id)
        } catch {
            // The registry is the truth: a failed delete must not leave the card hidden.
            await reloadEntries()
            let t = now()
            for e in entries { seed(e, interval: appState.effectiveInterval, at: t) }
            throw error
        }
        await poller.remove(client: id)
        reloadWidgets()
    }

    func setRefreshMinutes(_ m: Int) async {
        displayStore.settings.refreshMinutes = m
        await poller.setUserInterval(.seconds(displayStore.settings.refreshMinutes * 60))
        appState.effectiveInterval = await poller.interval
    }

    func handle(url: URL) {
        guard let id = DeepLink.accountID(from: url), entries.contains(where: { $0.id == id }) else { return }
        focusedAccount = id
    }

    func diagnosticsReport() -> String {
        let accounts = entries.map { e in
            Diagnostics.Account(
                id: e.id,
                kind: e.kind,
                status: appState.statuses[e.id] ?? .noData,
                snapshot: appState.snapshots[e.id]
            )
        }
        return Diagnostics.report(
            app: "\(BuildInfo.version) (\(BuildInfo.build), \(BuildInfo.commit))",
            accounts: accounts,
            isOffline: appState.isOffline,
            interval: appState.effectiveInterval,
            now: now()
        )
    }

    /// Poller result sink. A result for an account no longer in `entries` (removed while its fetch
    /// was in flight) is dropped, and the snapshot the client just wrote is deleted again. During an
    /// add it is held instead: the new account is not in `entries` yet.
    func deliver(_ id: AccountID, _ outcome: FetchOutcome) {
        guard entries.contains(where: { $0.id == id }) else {
            if addsInFlight > 0 { heldResults[id] = outcome; return }
            try? env.shared.cache.remove(id)
            return
        }
        heldResults[id] = nil // older than this one; a later replay must not overwrite it
        appState.apply(id, outcome)
        persistStatus(id, outcome)
        if case .success = outcome { reloadWidgetsThrottled() }
    }

    /// The last registry status write; tests await it.
    @ObservationIgnored private(set) var pendingStatusWrite: Task<Void, Never>?

    /// Persists needsLogin so the widget can show its sign-in state without a live fetch; success clears it.
    private func persistStatus(_ id: AccountID, _ outcome: FetchOutcome) {
        let raw: String
        switch outcome {
        case .success: raw = "ok"
        case .failure(.needsLogin): raw = Diagnostics.statusName(.needsLogin)
        case .failure: return
        }
        let registry = env.registry, previous = pendingStatusWrite
        pendingStatusWrite = Task {
            await previous?.value
            do {
                try await registry.setStatus(id, raw)
                if raw != "ok" { reloadWidgets() }
            } catch {
                Self.log.error("status persist failed error=\(String(describing: type(of: error)), privacy: .public)")
            }
        }
    }

    @ObservationIgnored private var lastPollReload: Date?

    /// Poll results reload widgets at most once per `WidgetReloader.minInterval`.
    private func reloadWidgetsThrottled() {
        let t = now()
        guard WidgetReloader.shouldReload(lastReload: lastPollReload, now: t) else { return }
        lastPollReload = t
        reloadWidgets()
    }

    // MARK: - Demo mode

    /// "Try with sample data": shows `SampleData` and tells the widget to do the same.
    func enterDemo() {
        guard !isDemo, entries.isEmpty else { return }
        setDemoFlag(true)
        showSample()
        reloadWidgets()
    }

    /// "Exit": drops the sample accounts and reloads the real (registry) state.
    func exitDemo() async {
        guard isDemo else { return }
        clearSample()
        await load()
        reloadWidgets()
    }

    private func setDemoFlag(_ on: Bool) {
        isDemo = on
        DemoMode.set(on, in: displayStore.defaults)
    }

    /// Tests: whether the foreground Poller loop is running.
    func pollerIsRunning() async -> Bool { await poller.isRunning }

    /// Replaces all account state with `SampleData` at `now()`; fresh, fetched 40 s ago.
    private func showSample() {
        let t = now()
        let sample = SampleData.demo(now: t)
        entries = sample.entries
        appState.accounts = sample.entries.map(\.id)
        for e in sample.entries {
            appState.names[e.id] = e.displayName
            appState.snapshots[e.id] = sample.snapshots[e.id]
            appState.statuses[e.id] = .fresh
            appState.lastSuccess[e.id] = t.addingTimeInterval(-40)
        }
    }

    /// Turns the flag off and removes every sample card (an add keeps going with the real account).
    private func clearSample() {
        setDemoFlag(false)
        for id in SampleData.ids { dropState(id) }
        entries.removeAll { SampleData.ids.contains($0.id) }
    }

    // MARK: - private

    private func seed(_ e: AccountEntry, interval: Duration, at t: Date) {
        if !appState.accounts.contains(e.id) { appState.accounts.append(e.id) }
        appState.names[e.id] = e.displayName
        if let login = e.remoteLogin { appState.logins[e.id] = login }
        guard appState.snapshots[e.id] == nil, let snap = env.shared.cache.read(e.id) else { return }
        appState.snapshots[e.id] = snap
        appState.statuses[e.id] = Self.cachedStatus(fetchedAt: snap.fetchedAt, now: t, interval: interval)
    }

    /// Drops entries this platform cannot poll (iOS v1: Copilot), so they never show or crash.
    private func supported(_ list: [AccountEntry]) -> [AccountEntry] {
        list.filter { env.makeClient($0.id) != nil }
    }

    private func reloadEntries() async {
        entries = supported(await env.registry.accounts())
        let ids = entries.map(\.id)
        appState.accounts = ids
        for e in entries { appState.names[e.id] = e.displayName }
    }

    private func dropState(_ id: AccountID) {
        appState.accounts.removeAll { $0 == id }
        appState.snapshots[id] = nil
        appState.statuses[id] = nil
        appState.lastSuccess[id] = nil
        appState.names[id] = nil
        appState.logins[id] = nil
        appState.setSaveFailed(id, false)
    }

    /// Keeps the app alive until the pass ends; expiration cancels the pass before ending (S1).
    private func withBackgroundTask(_ name: String, _ body: @escaping @MainActor () async -> Void) async {
        await BackgroundAssertion.live.run(name, body)
    }
}

#if DEBUG
extension AppModel {
    /// Snapshot/preview model: fixture entries and state, backed by a throwaway temp environment.
    static func preview() -> AppModel {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "preview-\(UUID().uuidString)")
        let env = try! UsageEnvironment.make(base: tmp, service: "cc.kuoc.agent-hourglass.preview", accessGroup: AppGroup.keychainAccessGroup)
        let defaults = UserDefaults(suiteName: "preview-\(UUID().uuidString)")!
        let model = AppModel(env: env, displayStore: DisplaySettingsStore(defaults: defaults), now: { [fixed = Fixtures.now] in fixed })
        model.entries = Fixtures.entries
        for (id, s) in Fixtures.appState().statuses { model.appState.statuses[id] = s }
        return model
    }

    /// `--fixtures`: seeds state from `Fixtures` with no Poller, for manual UI checks.
    func loadFixtures() {
        let src = Fixtures.appState()
        entries = Fixtures.entries
        appState.accounts = src.accounts
        appState.snapshots = src.snapshots
        appState.statuses = src.statuses
        appState.names = src.names
        appState.lastSuccess = src.lastSuccess
    }
}
#endif
