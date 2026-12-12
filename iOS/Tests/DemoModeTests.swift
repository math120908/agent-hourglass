import Foundation
import Testing
import UsageCore
@testable import AgentHourglass

/// Counts requests that reach the network layer; answers 500 so nothing succeeds.
private final class CountingTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { n += 1 }
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
    }
}

/// A settable clock (and call counter) shared with the model under test.
private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

@MainActor
struct DemoModeTests {
    private let now = Date()

    private func make(
        defaults: UserDefaults = UserDefaults(suiteName: UUID().uuidString)!,
        clock: Box<Date>? = nil,
        reloads: Box<Int>? = nil
    ) throws -> (AppModel, UsageEnvironment, CountingTransport, UserDefaults) {
        let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let base = try UsageEnvironment.make(base: tmp, service: "cc.kuoc.agent-hourglass.ios-tests", accessGroup: AppGroup.keychainAccessGroup)
        let transport = CountingTransport()
        let env = UsageEnvironment(directory: base.directory, registry: base.registry, store: base.store, shared: base.shared, http: HTTPClient(transport: transport))
        let clock = clock ?? Box(now)
        let model = AppModel(
            env: env,
            displayStore: DisplaySettingsStore(defaults: defaults),
            now: { clock.value },
            reloadWidgets: { reloads?.value += 1 }
        )
        return (model, env, transport, defaults)
    }

    /// A registry entry plus a Keychain credential: a poll of it reaches the transport.
    private func storeRealAccount(_ env: UsageEnvironment) async throws -> AccountID {
        let id = AccountID(kind: .claude, remoteID: "demo-real-\(UUID().uuidString)")
        _ = try await env.registry.load()
        try await env.registry.upsert(realEntry(id))
        let cred = Credential(kind: .claude, access: Secret("not-a-token"), refresh: nil, expiresAt: .distantFuture, refreshExpiresAt: nil, scopes: [])
        try env.store.write(cred, for: id, label: "Agent Hourglass test")
        return id
    }

    private func realEntry(_ id: AccountID) -> AccountEntry {
        AccountEntry(id: id, kind: .claude, displayName: "Real", remoteLogin: nil, order: 0, addedAt: now, status: "ok")
    }

    /// Refresh in demo mode re-stamps the sample at the new time. (No provider call either, but that
    /// is the empty Poller's doing: in demo mode it holds no clients, so this guard is not what keeps
    /// `transport` at zero.)
    @Test func refreshInDemoRestampsTheSample() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        DemoMode.set(true, in: defaults)
        let clock = Box(now)
        let (model, env, transport, _) = try make(defaults: defaults, clock: clock)
        await model.load()
        let later = now.addingTimeInterval(600)
        clock.value = later
        await model.refresh()
        #expect(model.isDemo)
        #expect(model.entries.map(\.id) == SampleData.ids)
        #expect(model.entries.map(\.displayName) == ["Claude Max", "Claude Pro", "Codex"])
        for id in SampleData.ids {
            #expect(model.appState.snapshots[id] == SampleData.demo(now: later).snapshots[id])
            // A poll would have turned these into needsLogin (no credential) or an HTTP error.
            #expect(model.appState.statuses[id] == .fresh)
            #expect(env.shared.cache.read(id) == nil)
        }
        #expect(transport.count == 0)
        #expect(model.pendingStatusWrite == nil)
        #expect(try await env.registry.load().isEmpty)
    }

    /// App Review path: relaunch with the flag on, foreground, then add an account: it is polled.
    @Test func coldLaunchInDemoThenAddRunsThePoller() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        DemoMode.set(true, in: defaults)
        let (model, env, _, _) = try make(defaults: defaults)
        await model.load()
        await model.scenePhaseChanged(.active)
        let id = AccountID(kind: .claude, remoteID: "real-\(UUID().uuidString)")
        _ = try await model.add {
            _ = try await env.registry.load()
            try await env.registry.upsert(realEntry(id))
            return id
        }
        #expect(!model.isDemo)
        #expect(await model.pollerIsRunning())
        await model.scenePhaseChanged(.background)
    }

    /// Same launch, Exit first, then add.
    @Test func exitThenAddRunsThePoller() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        DemoMode.set(true, in: defaults)
        let (model, env, _, _) = try make(defaults: defaults)
        await model.load()
        await model.scenePhaseChanged(.active)
        await model.exitDemo()
        let id = AccountID(kind: .claude, remoteID: "real-\(UUID().uuidString)")
        _ = try await model.add {
            _ = try await env.registry.load()
            try await env.registry.upsert(realEntry(id))
            return id
        }
        #expect(await model.pollerIsRunning())
        await model.scenePhaseChanged(.background)
    }

    /// Foreground ran before load() finished (sample shown), then load() finds a real account: only
    /// the real account is left.
    @Test func autoOffDropsASampleShownDuringLoad() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        DemoMode.set(true, in: defaults)
        let (model, env, _, _) = try make(defaults: defaults)
        let real = try await storeRealAccount(env)
        defer { try? env.store.delete(real) }
        await model.scenePhaseChanged(.active)
        #expect(model.appState.accounts == SampleData.ids)
        await model.load()
        #expect(!model.isDemo)
        #expect(model.entries.map(\.id) == [real])
        #expect(model.appState.accounts == [real])
        for id in SampleData.ids {
            #expect(model.appState.snapshots[id] == nil)
            #expect(model.appState.names[id] == nil)
        }
        await model.scenePhaseChanged(.background)
    }

    /// Foregrounding in demo mode re-stamps the sample (ages and resets stay current) and polls nothing.
    @Test func sceneActiveInDemoRestampsWithoutPolling() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        DemoMode.set(true, in: defaults)
        let clock = Box(now)
        let (model, _, transport, _) = try make(defaults: defaults, clock: clock)
        await model.load()
        let later = now.addingTimeInterval(3600)
        clock.value = later
        await model.scenePhaseChanged(.active)
        for id in SampleData.ids {
            #expect(model.appState.snapshots[id] == SampleData.demo(now: later).snapshots[id])
            #expect(model.appState.lastSuccess[id] == later.addingTimeInterval(-40))
        }
        #expect(transport.count == 0)
    }

    /// load()'s auto-off tells the widget, which would otherwise keep showing the sample.
    @Test func autoOffAtLoadReloadsWidgets() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        DemoMode.set(true, in: defaults)
        let reloads = Box(0)
        let (model, env, _, _) = try make(defaults: defaults, reloads: reloads)
        let real = try await storeRealAccount(env)
        defer { try? env.store.delete(real) }
        #expect(model.isDemo)
        await model.load()
        #expect(!model.isDemo)
        #expect(reloads.value == 1)
    }

    /// Control for the test above: with the flag off a stored credential does reach the network.
    @Test func flagOffPollsTheRealAccount() async throws {
        let (model, env, transport, _) = try make()
        let id = AccountID(kind: .claude, remoteID: "demo-control-\(UUID().uuidString)")
        _ = try await env.registry.load()
        try await env.registry.upsert(realEntry(id))
        let cred = Credential(kind: .claude, access: Secret("not-a-token"), refresh: nil, expiresAt: .distantFuture, refreshExpiresAt: nil, scopes: [])
        try env.store.write(cred, for: id, label: "Agent Hourglass test")
        defer { try? env.store.delete(id) }
        await model.load()
        await model.refresh()
        #expect(!model.isDemo)
        #expect(transport.count > 0)
    }

    @Test func enterThenExitReturnsToEmpty() async throws {
        let (model, _, transport, defaults) = try make()
        await model.load()
        model.enterDemo()
        #expect(model.isDemo)
        #expect(DemoMode.isOn(defaults))
        #expect(model.entries.count == SampleData.ids.count)

        await model.exitDemo()
        #expect(!model.isDemo)
        #expect(!DemoMode.isOn(defaults))
        #expect(model.entries.isEmpty)
        #expect(model.appState.accounts.isEmpty)
        #expect(model.appState.snapshots.isEmpty)
        #expect(transport.count == 0)
    }

    @Test func flagPersistsAcrossLaunches() async throws {
        let (model, _, _, defaults) = try make()
        await model.load()
        model.enterDemo()
        let (relaunched, _, _, _) = try make(defaults: defaults)
        #expect(relaunched.isDemo)
        await relaunched.load()
        #expect(relaunched.entries.map(\.id) == SampleData.ids)
    }

    @Test func addingAnAccountTurnsDemoOff() async throws {
        let (model, env, _, defaults) = try make()
        await model.load()
        model.enterDemo()
        let id = AccountID(kind: .claude, remoteID: "real-\(UUID().uuidString)")
        let added = try await model.add {
            _ = try await env.registry.load()
            try await env.registry.upsert(realEntry(id))
            return id
        }
        #expect(added == id)
        #expect(!model.isDemo)
        #expect(!DemoMode.isOn(defaults))
        #expect(model.entries.map(\.id) == [id])
        #expect(model.appState.accounts == [id])
        for sample in SampleData.ids { #expect(model.appState.snapshots[sample] == nil) }
    }

    @Test func failedAddKeepsDemo() async throws {
        struct Boom: Error {}
        let (model, _, _, defaults) = try make()
        await model.load()
        model.enterDemo()
        await #expect(throws: Boom.self) { _ = try await model.add { throw Boom() } }
        #expect(model.isDemo)
        #expect(DemoMode.isOn(defaults))
        #expect(model.entries.map(\.id) == SampleData.ids)
    }

    /// A flag left on next to a real account (e.g. an add interrupted before the flag write) yields.
    @Test func realAccountOnDiskTurnsDemoOffAtLoad() async throws {
        let (_, env, _, defaults) = try make()
        DemoMode.set(true, in: defaults)
        let id = AccountID(kind: .claude, remoteID: "real-\(UUID().uuidString)")
        _ = try await env.registry.load()
        try await env.registry.upsert(realEntry(id))
        let model = AppModel(env: env, displayStore: DisplaySettingsStore(defaults: defaults), now: { [now] in now })
        await model.load()
        #expect(!model.isDemo)
        #expect(!DemoMode.isOn(defaults))
        #expect(model.entries.map(\.id) == [id])
    }

    /// Settings edits in demo mode stay in memory: no registry, no Keychain.
    @Test func demoEditsStayInMemory() async throws {
        let (model, env, _, _) = try make()
        await model.load()
        model.enterDemo()
        try await model.rename(SampleData.codex, to: "Renamed")
        #expect(model.appState.names[SampleData.codex] == "Renamed")
        try await model.reorder(SampleData.ids.reversed())
        #expect(model.entries.map(\.id) == SampleData.ids.reversed())
        for id in SampleData.ids { try await model.remove(id) }
        #expect(!model.isDemo)
        #expect(model.entries.isEmpty)
        #expect(try await env.registry.load().isEmpty)
    }
}

/// Reset radar in demo mode: the controller reads the flag itself, so a cold launch (scene active
/// before `load()` ends) or a background launch never reaches codex-reset.com or posts.
@MainActor
struct DemoModeRadarTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func make(demo: Box<Bool>) -> (ResetRadarController, CountingTransport) {
        let transport = CountingTransport()
        let defaults = UserDefaults(suiteName: "test.\(UUID().uuidString)")!
        let feed = ResetRadarFeed(
            http: HTTPClient(transport: transport),
            storage: UserDefaultsResetRadarStorage(defaults: defaults),
            userAgent: "test",
            now: { [now] in now }
        )
        // Authorized, so a check that found events would post: only the guard keeps it quiet.
        let auth = ResetRadarController.NotificationAuth(status: { .authorized }, request: {})
        let c = ResetRadarController(feed: feed, defaults: defaults, auth: auth, isDemo: { demo.value }, now: { [now] in now })
        return (c, transport)
    }

    @Test func coldLaunchInDemoNeverFetches() async {
        let (c, transport) = make(demo: Box(true))
        await c.sceneBecameActive()
        await c.refreshNow()
        #expect(transport.count == 0)
        #expect(c.isSample)
        #expect(c.events == SampleData.resetEvents(now: now))
    }

    /// Sample rows are made up: no links to anyone's posts.
    @Test func sampleEventsHaveNoLinks() {
        #expect(SampleData.resetEvents(now: now).allSatisfy { $0.url == nil })
    }

    /// Control: Exit goes back to the live feed.
    @Test func exitingDemoChecksTheFeedAgain() async {
        let demo = Box(true)
        let (c, transport) = make(demo: demo)
        await c.demoModeChanged()
        #expect(c.isSample)
        demo.value = false
        await c.demoModeChanged()
        #expect(!c.isSample)
        #expect(transport.count == 1)
        #expect(c.events.isEmpty)
    }
}
