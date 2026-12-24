import CoreBluetooth
import SwiftData
import SwiftUI

@main
struct FreebandApp: App {
    @StateObject private var session = AppSession.shared

    init() {
        FBAppearance.configureNavigationBars()
        // Created now, not with the first window: when iOS relaunches the app in the background for
        // the held session there is no window, and the Bluetooth manager must exist at launch
        // (docs/STAY-CONNECTED.md section 3).
        _ = AppSession.shared
        AppModel.registerBackgroundRefresh()
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if DesignGallery.isRequested { DesignGallery() } else { app }
            #else
            app
            #endif
        }
    }

    private var app: some View {
        RootView()
            .environmentObject(session)
            .environmentObject(session.model)
            .environmentObject(session.model.link)
            .modelContainer(session.container)
            .id(session.generation)
    }
}

struct RootView: View {
    private enum RootTab: Hashable {
        case app(AppTab)
        case nav
    }

    @AppStorage("onboarded") private var onboarded = false
    @AppStorage(AppearanceSetting.storageKey) private var appearance = AppearanceSetting.system.rawValue
    @AppStorage("selectedBand") private var selectedBand = ""
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var link: BandLink
    @EnvironmentObject private var session: AppSession
    @StateObject private var router = AppRouter()
    @State private var rootTab: RootTab = .app(.today)
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \Band.addedAt) private var bands: [Band]
    @State private var showsOnboarding = DebugScreen.current == .onboarding
    @AppStorage("gnav.installPromptShown") private var gnavPromptShown = false
    @State private var showGNavPrompt = false
    @State private var showGNavSheet = false

    private var band: Band? {
        bands.first { $0.id.uuidString == selectedBand } ?? bands.first
    }

    private var shouldRefreshNearby: Bool {
        scenePhase == .active && !model.checkingApps && !session.isDemo && !bands.isEmpty
    }

    private var nearbyTaskID: [UUID] {
        shouldRefreshNearby ? bands.map(\.id) : []
    }

    private var phoneRingingBinding: Binding<Bool> {
        Binding(
            get: { model.phoneRinging },
            set: { if !$0 { model.stopFindPhone() } }
        )
    }

    var body: some View {
        mainContent
            .environmentObject(router)
            .tint(.textPrimary)
            .preferredColorScheme(AppearanceSetting(rawValue: appearance)?.colorScheme)
            .onChange(of: scenePhase) { _, phase in
                // Live mode keeps the band measuring; never leave it running in the background.
                if phase == .background { model.enterBackground() }
                if phase == .active && !model.checkingApps {
                    model.refreshSharedLocation()
                    autoSync()
                    // A held session waiting out a retry opens now (after the sync, if one started).
                    model.updateHold()
                }
            }
            .onChange(of: link.bluetooth) { _, state in
                if state == .poweredOn, scenePhase == .active { autoSync() }
            }
            .onChange(of: selectedBand) { model.updateHold() }
            .onChange(of: bands.count) { model.updateHold() }
            .onChange(of: rootTab) { _, new in
                if case .app(let tab) = new, router.tab != tab {
                    router.tab = tab
                }
            }
            .onChange(of: router.tab) { _, new in
                if rootTab != .app(new) {
                    rootTab = .app(new)
                }
            }
            .fullScreenCover(isPresented: phoneRingingBinding) {
                FindPhoneView()
            }
            .onChange(of: link.phase) { old, new in
                if new == .live, old != .live { router.liveEndsAt = Date().addingTimeInterval(BandLink.liveLimit) }
                if new != .live, old == .live { router.liveEndsAt = nil }
            }
            .onChange(of: onboarded) { _, done in
                if !done { showsOnboarding = false }
            }
            .task(id: nearbyTaskID) {
                await runNearbyRefreshTask()
            }
            .onAppear {
                applyDebugScreen()
                rootTab = .app(router.tab)
            }
    }

    @ViewBuilder
    private var mainContent: some View {
        if model.checkingApps {
            AppSupportView()
        } else if (onboarded || session.isDemo) && !showsOnboarding {
            mainAppView
        } else {
            OnboardingView()
        }
    }

    private var mainAppView: some View {
        VStack(spacing: 0) {
            if session.isDemo { DemoBanner() }
            mainTabView
        }
        .sheet(isPresented: $router.showsLive) {
            if let band { LiveSheet(band: band) }
        }
        .sheet(isPresented: $router.addingBand) {
            KeyImportSheet { _ in router.addingBand = false }
        }
        .task(id: scenePhase) {
            await runGNavPromptTask()
        }
        .alert("Cài đặt GNav lên Mi Band?", isPresented: $showGNavPrompt) {
            Button("Mở trình cài") {
                gnavPromptShown = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    showGNavSheet = true
                }
            }
            Button("Để sau", role: .cancel) {
                gnavPromptShown = true
            }
        } message: {
            Text("Hãy tắt hẳn Mi Fitness chạy nền trước khi thao tác. Trong màn hình GNav, bấm Probe Band (20/0) trước rồi mới bấm Install gnav.rpk.")
        }
        .sheet(isPresented: $showGNavSheet) {
            gnavSheetView
        }
    }

    private var mainTabView: some View {
        TabView(selection: $rootTab) {
            TodayView()
                .tabItem { Label("Today", systemImage: "circle.dashed") }
                .tag(RootTab.app(.today))
            SleepView()
                .tabItem { Label("Sleep", systemImage: "moon") }
                .tag(RootTab.app(.sleep))
            TrendsView()
                .tabItem { Label("Trends", systemImage: "chart.xyaxis.line") }
                .tag(RootTab.app(.trends))
            NavView()
                .tabItem { Label("Dẫn đường", systemImage: "map") }
                .tag(RootTab.nav)
            BandView()
                .tabItem { Label("Band", systemImage: "rectangle.portrait") }
                .tag(RootTab.app(.band))
        }
    }

    private var gnavSheetView: some View {
        NavigationStack {
            Group {
                if let band {
                    // Kiểm tra lại hàm khởi tạo BandTarget thực tế trong repo trước khi commit
                   Group {
    if let target = model.target(for: band) {
        GNavView(link: link, target: target)
    } else {
        Text("No auth key found for this band.")
            .padding()
    }
}
                } else {
                    ContentUnavailableView(
                        "Chưa có Mi Band",
                        systemImage: "applewatch.slash",
                        description: Text("Hãy ghép nối hoặc chọn Mi Band trong app trước khi cài GNav.")
                    )
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { showGNavSheet = false }
                }
            }
        }
    }

    private func runGNavPromptTask() async {
        guard scenePhase == .active,
              !gnavPromptShown,
              !session.isDemo,
              onboarded,
              !showsOnboarding else { return }
        do {
            try await Task.sleep(for: .milliseconds(600))
        } catch {
            return
        }
        guard scenePhase == .active,
              !gnavPromptShown,
              !showGNavSheet,
              !router.showsLive,
              !router.addingBand,
              !model.phoneRinging else { return }
        showGNavPrompt = true
    }

    private func runNearbyRefreshTask() async {
        guard shouldRefreshNearby else { return }
        while !Task.isCancelled {
            link.refreshNearby(bands.map { ($0.id, $0.macSuffix) })
            try? await Task.sleep(for: .seconds(15), tolerance: .seconds(2))
        }
    }

    /// Plan section 4: sync on open when the last sync is over 15 minutes old.
    private func autoSync() {
        #if DEBUG
        if DemoData.variant(ProcessInfo.processInfo.arguments) != nil { return }
        #endif
        guard !model.checkingApps, !session.isDemo else { return }
        model.autoSyncIfNeeded(band, onboarded: onboarded)
    }

    private func applyDebugScreen() {
        // A developer launch can show the experiment, but cannot initiate any transfer.
        if ProcessInfo.processInfo.arguments.contains("-show-freeband-live")
            || ProcessInfo.processInfo.arguments.contains("-show-freeband-scores") { router.tab = .band; return }
        #if DEBUG
        guard let screen = DebugScreen.current else { return }
        let today = DayKey.current(model.today).index + DebugScreen.dayOffset
        switch screen {
        case .today: router.tab = .today
        case .sleep: router.tab = .sleep
        case .trends: router.tab = .trends
        case .band: router.tab = .band
        case .hrv: router.tab = .trends; router.trendsPath = [.trend(.hrv, day: today)]
        case .scoreRecovery: router.tab = .today; router.todayPath = [.score(.recovery, day: today)]
        case .scoreSleep: router.tab = .today; router.todayPath = [.score(.sleep, day: today)]
        case .scoreStrain: router.tab = .today; router.todayPath = [.score(.strain, day: today)]
        case .connection:
            router.tab = .band
            if let band { router.bandPath = [.bandOptions(band.id)] }
        case .settings: router.tab = .band; router.bandPath = [.settings]
        case .onboarding: showsOnboarding = true
        case .live: router.tab = .today; router.showsLive = true
        }
        #endif
    }
}

/// DEBUG `-freeband-screen <name>` jumps to a screen for screenshots.
enum DebugScreen: String {
    case today, sleep, trends, band, settings, onboarding, live, connection
    case hrv
    case scoreRecovery = "score-recovery"
    case scoreSleep = "score-sleep"
    case scoreStrain = "score-strain"

    /// DEBUG `-freeband-day <offset>`: the day Today and the score screens open on (-1 = yesterday).
    static var dayOffset: Int {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-freeband-day"), i + 1 < args.count else { return 0 }
        return min(0, Int(args[i + 1]) ?? 0)
        #else
        return 0
        #endif
    }

    /// DEBUG `-freeband-scroll <id>`: the section a screen scrolls to, to screenshot what is below the fold.
    static var scrollTarget: String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-freeband-scroll"), i + 1 < args.count else { return nil }
        return args[i + 1]
        #else
        return nil
        #endif
    }

    static var current: DebugScreen? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-freeband-screen"), i + 1 < args.count else { return nil }
        return DebugScreen(rawValue: args[i + 1])
        #else
        return nil
        #endif
    }
}
