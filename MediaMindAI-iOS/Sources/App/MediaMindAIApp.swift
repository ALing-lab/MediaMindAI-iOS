import SwiftUI

@main
struct MediaMindAIApp: App {
    @State private var showSplash = true
    @State private var settings: AppSettings

    private var preferredScheme: ColorScheme? {
        switch settings.themeMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    init() {
        FirstLaunchHelp.prepare(in: .standard, supportRoot: AppDirs.supportRoot)
        _settings = State(initialValue: AppSettings.shared)
        CrashReporter.install()
        let initialTmdbCfg = AppSettings.shared.tmdbNetConfig
        let initialFileLog = AppSettings.shared.netLogFileEnabled
        Task {
            await TmdbNet.shared.apply(initialTmdbCfg)
            await NetLog.shared.setFileEnabled(initialFileLog)
        }
        ExecutionEngine.shared.driveResolver = { accountId in
            guard let acct = AccountStore.shared.accounts.first(where: { $0.id == accountId }) else { return nil }
            return try? AccountStore.shared.buildDrive(for: acct)
        }
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                AppRootView(splashFinished: !showSplash)
                    .tint(MMTheme.accent)
                    .allowsHitTesting(!showSplash)
                    .accessibilityHidden(showSplash)
                if showSplash {
                    SplashView { showSplash = false }
                        .transition(.identity)
                        .zIndex(10)
                }
            }
            .toggleStyle(AppSwitchStyle())
            .preferredColorScheme(preferredScheme)
        }
    }
}
