import SwiftUI
import UIKit

public enum MainTab: String, CaseIterable, Identifiable {
    case cloud, preview, tasks, settings
    public static var primaryTabs: [MainTab] { allCases }
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .cloud: return "云盘"
        case .preview: return "预览"
        case .tasks: return "任务"
        case .settings: return "设置"
        }
    }
    var homeTitle: String {
        switch self {
        case .cloud: return "文件来源"
        case .preview: return "预览"
        case .tasks: return "任务中心"
        case .settings: return "设置"
        }
    }

    public var icon: String {
        switch self {
        case .cloud: return "cloud.fill"
        case .preview: return "rectangle.stack.fill"
        case .tasks: return "bolt.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

/// 紧凑布局的首项是覆盖主页的二级页，后续各项交给二级页自己的导航栈。
enum MainRoute: Hashable {
    case settings(SettingsRoute)
    indirect case task(TaskDetailRoute)
    case preview(String, workID: String? = nil)
}

public struct AppRootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var path: [MainRoute] = []
    @State private var taskFilter: TasksTabView.TaskFilterTab = .active
    @State private var runningDisplay = RunningDisplayState()
    // Only the requesting scene presents the sheet and pushes scan progress.
    @State private var windowToken = NSObject()
    @MainActor private static weak var helpWindow: NSObject?
    @State private var showCloudHelp = false
    @State private var directories: [CloudFolderRoute] = []
    @State private var selectedTab: MainTab = .cloud
    @State private var scanManager = BackgroundScanManager.shared
    @Environment(\.scenePhase) private var scenePhase
    private let splashFinished: Bool

    public init(splashFinished: Bool = false) {
        self.splashFinished = splashFinished
    }

    public var body: some View {
        let request = scanManager.policyRequest(in: windowToken)
        mainContent
        .onChange(of: splashFinished && scenePhase == .active, initial: true) { _, ready in
            if ready, Self.helpWindow == nil, FirstLaunchHelp.isPending(in: .standard) {
                Self.helpWindow = windowToken
                showCloudHelp = true
            }
        }
        .sheet(isPresented: $showCloudHelp) {
            CloudHelpSheet().onAppear { FirstLaunchHelp.didAppear(in: .standard) }
        }
        .overlay(alignment: .bottom) {
            if path.isEmpty && !scanManager.showsProgress(in: windowToken) {
                scanResultBanner.padding(.bottom, bannerInset)
            }
        }
        .sheet(item: Binding(
            get: { request },
            set: { next in if next == nil, let request { scanManager.dismissPolicy(request) } }
        )) { request in
            NavigationStack {
                List {
                    Section {
                        ForEach(request.options) { option in
                            Button(option.title) { scanManager.choosePolicy(option.id, for: request) }
                        }
                    } header: {
                        Text("\(request.account.label) · 待执行计划的默认规则不同")
                    } footer: {
                        Text("仅影响待执行计划，历史任务和云盘文件不会修改。作品自定义将继续保留。")
                    }
                }
                .navigationTitle("选择合并规则")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消更新") { scanManager.dismissPolicy(request) }
                    }
                }
            }
        }
        .onChange(of: selectedTab) { old, tab in
            if old == .tasks && tab != .tasks { runningDisplay.leftTasksTab() }
            if tab == .preview, scanManager.notice(in: windowToken)?.success == true {
                scanManager.dismissBanner(in: windowToken)
            }
        }
    }

    private var showingPreview: Bool {
        if case .preview = path.first { return true }
        return false
    }

    private var bannerInset: CGFloat {
        if !directories.isEmpty { return 64 }
        return sizeClass == .regular || !path.isEmpty ? 24 : 100
    }

    private func showTaskCenter() {
        directories.removeAll()
        path.removeAll()
        selectedTab = .tasks
        taskFilter = .active
    }

    private func showPreview() {
        scanManager.dismissBanner(in: windowToken)
        directories.removeAll()
        path.removeAll()
        selectMainTab(.preview)
    }

    private func selectMainTab(_ tab: MainTab) {
        guard selectedTab != tab else { return }
        AppHaptics.mainTabChanged()
        selectedTab = tab
    }

    // 主页、策略页和目录使用同级宿主，外层不接管任何页面的导航栏。
    private var mainContent: some View {
        let wide = sizeClass == .regular
        let showsScan = scanManager.showsProgress(in: windowToken)
        return TabPageContainer(home: wide ? AnyView(wideHome) : AnyView(tabs),
                                first: wide ? nil : path.first, atFirst: path.count == 1,
                                onBack: showsScan ? { scanManager.hideProgress(in: windowToken) } : returnHome,
                                makePage: pageStack, showsScan: showsScan, scanWindow: windowToken,
                                directories: directories, navigate: navigate)
            .ignoresSafeArea()
    }

    private func navigate(from route: CloudFolderRoute, to next: [CloudFolderRoute]) {
        guard directories.last == route else { return }
        directories = next
    }

    private var wideHome: some View {
        NavigationSplitView {
            List(selection: Binding<MainTab?>(get: { selectedTab }, set: { value in
                guard let value, value != selectedTab else { return }
                path.removeAll()
                selectMainTab(value)
            })) {
                ForEach(MainTab.allCases) { tab in
                    Label(tab.label, systemImage: tab.icon).tag(tab)
                }
            }
            .softTopScrollEdge()
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    (Text("Media").foregroundColor(.primary)
                     + Text("M").foregroundColor(MMTheme.accent)
                     + Text("ind AI").foregroundColor(.primary))
                        .font(.system(size: 25, weight: .heavy, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .accessibilityLabel("MediaMind AI")
                }
            }
        } detail: {
            NavigationStack(path: $path) {
                homeScreen(selectedTab)
                    .navigationDestination(for: MainRoute.self, destination: destination)
            }
        }
        .environment(\.openCloudDirectory, openDirectory)
        .tint(MMTheme.accent)
        .toggleStyle(AppSwitchStyle())
    }

    // 每个标签只管理自己的标题和工具栏。推入子页不会改变主页导航状态。
    private var tabs: some View {
        TabView(selection: Binding(get: { selectedTab }, set: selectMainTab)) {
            ForEach(MainTab.allCases) { tab in
                NavigationStack { homeScreen(tab) }
                    .tabItem { Label(tab.label, systemImage: tab.icon) }
                    .tag(tab)
            }
        }
        .tint(MMTheme.accent)
        .toggleStyle(AppSwitchStyle())
    }

    private func homeScreen(_ tab: MainTab) -> some View {
        tabContent(tab)
            .navigationTitle(tab.homeTitle)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if tab == .cloud || (tab == .preview && scanManager.isScanning) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            scanManager.showProgress(in: windowToken)
                        } label: {
                            if tab == .cloud {
                                Image(systemName: "viewfinder")
                                    .font(.system(size: 22, weight: .medium))
                                    .overlay {
                                        Image(systemName: scanManager.isScanning ? "folder.fill" : "folder")
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                            } else {
                                Text("扫描进度")
                            }
                        }
                        .foregroundStyle(MMTheme.accent)
                        .accessibilityLabel("扫描进度")
                        .accessibilityValue(scanManager.isScanning ? "扫描中" : "暂无扫描任务")
                        .accessibilityIdentifier("scanProgressEntry")
                    }
                }
            }
    }

    private func returnHome() {
        guard path.count == 1 else { return }
        path.removeAll()
    }

    private func pageStack(_ first: MainRoute, visibility: @escaping (Bool) -> Void) -> AnyView {
        let deeper = Binding<[MainRoute]>(
            get: { path.first == first ? Array(path.dropFirst()) : [] },
            set: { next in
                guard path.first == first else { return }
                path = [first] + next
            }
        )
        return AnyView(
            NavigationStack(path: deeper) {
                destination(first)
                    .toolbar {
                        if !showingPreview {
                            ToolbarItem(placement: .topBarLeading) {
                                Button(action: returnHome) {
                                    Image(systemName: "chevron.backward")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(Color(uiColor: .label))
                                }
                                .accessibilityLabel("返回" + selectedTab.homeTitle)
                            }
                        }
                    }
                    .accessibilityAction(.escape, returnHome)
                    // NavigationLink(destination:) 不写入值路径，必须同时跟踪根页是否在前台。
                    .onAppear { visibility(true) }
                    .onDisappear { visibility(false) }
                    .navigationDestination(for: MainRoute.self, destination: destination)
            }
            .environment(\.openCloudDirectory, openDirectory)
            .tint(MMTheme.accent)
            .toggleStyle(AppSwitchStyle())
        )
    }

    @ViewBuilder
    private func tabContent(_ tab: MainTab) -> some View {
        switch tab {
        case .cloud: CloudTabView(openDirectory: openDirectory)
        case .preview: PreviewWorkspaceView(open: openFromHome,
            onSubmission: { taskFilter = .active }, showTaskCenter: showTaskCenter)
        case .tasks: TasksTabView(selectedTab: $taskFilter, display: runningDisplay, open: openFromHome)
        case .settings: SettingsTabView { openFromHome(.settings($0)) }
        }
    }

    private func openFromHome(_ route: MainRoute) {
        guard path.isEmpty, directories.isEmpty else { return }
        path.append(route)
    }

    private func openDirectory(_ request: CloudDirectoryRequest) {
        guard directories.isEmpty, path.isEmpty || request.archiveSelection != nil else { return }
        var request = request
        request.window = windowToken
        directories = CloudFolderRoute.initial(request)
    }

    @ViewBuilder
    private func destination(_ route: MainRoute) -> some View {
        switch route {
        case .settings(let page):
            SettingsTabView.destination(page) {
                guard path.last == route else { return }
                path.append(.settings(.ruleLibrary))
            }
        case .task(let detail):
            CompletedTaskDetailScreen(run: detail.run)
        case .preview(let planID, let workID):
            PreviewTabView(planId: planID, initialWorkID: workID, onReturn: returnHome) {
                taskFilter = .active
            }
        }
    }

    private var dismissScanBanner: some View {
        Button { scanManager.dismissBanner(in: windowToken) } label: {
            Image(systemName: "xmark")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭扫描提示")
    }

    @ViewBuilder
    private var scanResultBanner: some View {
        if let notice = scanManager.notice(in: windowToken), notice.success {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(MMTheme.greenOk)
                Text(notice.text)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                Spacer(minLength: 6)
                if selectedTab != .preview {
                    Button("查看预览", action: showPreview)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(MMTheme.accent)
                        .buttonStyle(.plain)
                }
                dismissScanBanner
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(MMTheme.greenOk.opacity(0.32), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let notice = scanManager.notice(in: windowToken) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(MMTheme.redErr)
                Text(notice.text)
                    .font(.caption)
                    .foregroundStyle(MMTheme.redErr)
                    .lineLimit(2)
                Spacer(minLength: 6)
                dismissScanBanner
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
