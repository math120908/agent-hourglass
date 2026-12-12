import SwiftUI
import UsageCore

@main
struct AgentHourglassApp: App {
    @State private var themeStore = ThemeStore.appGroup()
    @State private var model = AppModel(env: UsageEnvironment.live(), displayStore: DisplaySettingsStore(defaults: AppGroup.defaults))
    @State private var showSettings = false
    @State private var addFlow: AddFlow?
    @State private var radar: ResetRadarController
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let radar = ResetRadarController.live()
        #if DEBUG
        let headless = CommandLine.arguments.contains("--render")
        #else
        let headless = false
        #endif
        if !headless { radar.registerBackgroundTask() }
        _radar = State(initialValue: radar)
    }

    var body: some Scene {
        WindowGroup {
            HomeView(
                model: model,
                addMenu: AnyView(AddAccountMenu(app: model, present: $addFlow)),
                onSignIn: { addFlow = AddFlow.signIn(for: $0) },
                openSettings: { showSettings = true },
                sample: SampleControls(
                    isOn: model.isDemo,
                    enter: { model.enterDemo() },
                    exit: { Task { await model.exitDemo() } }
                )
            )
                .sheet(item: $addFlow) { flow in
                    AddFlowSheet(flow: flow, app: model) { id in
                        addFlow = nil
                        model.focusedAccount = id
                    }
                }
                .sheet(isPresented: $showSettings) {
                    NavigationStack {
                        SettingsView(model: model, display: model.displayStore, themes: themeStore, radar: radar)
                    }
                }
                .appTheme(themeStore.theme)
                .environment(\.displaySettings, model.displayStore.settings)
                .environment(\.resetRadar, radar)
                .environment(\.cardAccessory, .resetRadar)
                .task { await start() }
                .onOpenURL { model.handle(url: $0) }
                // Covers enter, Exit, and an add that ends demo mode.
                .onChange(of: model.isDemo) { Task { await syncRadarSample() } }
                .onChange(of: scenePhase) { _, phase in
                    guard !fixturesMode else { return }
                    Task { await model.scenePhaseChanged(phase) }
                    if phase == .active { Task { await radar.sceneBecameActive() } }
                }
        }
    }

    private var fixturesMode: Bool {
        #if DEBUG
        CommandLine.arguments.contains("--fixtures")
        #else
        false
        #endif
    }

    #if DEBUG
    /// `--open settings|claude|elevenlabs` (with `--fixtures`) presents that sheet, for headless layout checks.
    @MainActor private func openRequestedSheet(_ args: [String]) {
        guard let i = args.firstIndex(of: "--open"), i + 1 < args.count else { return }
        switch args[i + 1] {
        case "settings": showSettings = true
        case "claude": addFlow = .claude(loginHint: nil)
        case "elevenlabs": addFlow = .elevenlabs
        default: break
        }
    }
    #endif

    /// Demo mode swaps the reset radar to `SampleData` events too, so the radar row has content offline.
    @MainActor private func syncRadarSample() async {
        await radar.showSample(model.isDemo ? SampleData.resetEvents(now: Date()) : nil)
    }

    @MainActor private func start() async {
        #if DEBUG
        if await RenderHook.runIfRequested() { return }
        let args = CommandLine.arguments
        if args.contains("--seed-demo") { try? await DemoSeed.seed(UsageEnvironment.live()) }
        if args.contains("--clear-demo") { try? await DemoSeed.clear(UsageEnvironment.live()) }
        if fixturesMode {
            model.loadFixtures()
            openRequestedSheet(args)
            return
        }
        #endif
        await model.load()
        await syncRadarSample()
        if scenePhase == .active {
            await model.scenePhaseChanged(.active)
            await radar.sceneBecameActive()
        }
    }
}
