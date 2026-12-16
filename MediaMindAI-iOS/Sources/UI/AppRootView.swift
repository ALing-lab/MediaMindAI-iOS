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
        case .cloud: return "媒体库"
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
    case previewAccount(provider: String, accountID: String)
    case previewAccountWork(PreviewAccountWork)
}

public struct AppRootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var path: [MainRoute] = []
    @State private var previewFilter: PreviewAccountFilter = .all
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
        let failure = scanManager.failure(in: windowToken)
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
        .alert("扫描失败", isPresented: Binding(
            get: { failure != nil },
            set: { if !$0, let failure { scanManager.dismissFailure(failure) } }
        ), presenting: failure) { _ in
            Button("好", role: .cancel) {}
        } message: { Text($0.text) }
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
        }
    }

    private var showingPreview: Bool {
        if case .preview = path.first { return true }
        return false
    }

    private func showPreview() {
        scanManager.hideProgress(in: windowToken)
        previewFilter = .all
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
                                makePage: pageStack, showsScan: showsScan, scanWindow: windowToken, showPreview: showPreview,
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
                            Image(systemName: "viewfinder")
                                .font(.system(size: 22, weight: .medium))
                                .overlay {
                                    Image(systemName: scanManager.isScanning ? "folder.fill" : "folder")
                                        .font(.system(size: 11, weight: .semibold))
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
        case .preview: PreviewWorkspaceView(open: openFromHome, accountFilter: $previewFilter)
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
        case .previewAccount(let provider, let accountID):
            PreviewAccountResults(provider: provider, accountID: accountID) { work in
                guard path.last == route else { return }
                path.append(.previewAccountWork(work))
            }
        case .previewAccountWork(let work):
            let back: () -> Void = {
                guard path.last == route else { return }
                path.removeLast()
            }
            PreviewTabView(work: work, onReturn: back) { taskFilter = .active }
                .accessibilityAction(.escape, back)
        case .preview(let planID, let workID):
            PreviewTabView(planId: planID, initialWorkID: workID, onReturn: returnHome) {
                taskFilter = .active
            }
        }
    }
}

/// 仅合并浏览范围，执行仍使用原计划的选择、规则和账号绑定。
struct PreviewAccountWork: Hashable {
    let provider: String
    let accountID: String
    let id: PreviewWorkspaceScope.Work.ID
    let manual: Bool

    func matches(_ plan: ScrapePlan) -> Bool {
        plan.provider == provider && plan.accountId == accountID && plan.id == id.plan
            && plan.groups.contains { $0.id == id.group }
    }
}

private struct PreviewAccountResults: View {
    let provider: String
    let accountID: String
    let open: (PreviewAccountWork) -> Void
    @State private var store = PlanAndTaskStore.shared
    @State private var changed = false

    var body: some View {
        let plans = store.pendingPlans(accountId: accountID).filter { $0.provider == provider }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let works = PreviewWorkspaceScope.works(in: plans)
        List {
            if works.isEmpty {
                ContentUnavailableView("暂无待执行内容", systemImage: "film")
            } else {
                Section {
                    ForEach(works) { work in
                        resultRow(work)
                    }
                } header: {
                    Text("点作品打开对应的整理计划。勾选、批量调整和执行仅限该计划。")
                }
            }
        }
        .softTopScrollEdge()
        .navigationTitle("识别结果")
        .alert("预览已变化，请核对后再试", isPresented: $changed) {
            Button("好", role: .cancel) {}
        }
    }

    private func resultRow(_ work: PreviewWorkspaceScope.Work) -> some View {
        let group = work.group
        let title = group.title.isEmpty ? group.folderName : group.title
        return Button {
            let target = PreviewAccountWork(provider: provider, accountID: accountID, id: work.id,
                                            manual: group.needsManualMatchReview)
            guard let plan = store.pendingPlan(id: work.id.plan), target.matches(plan),
                  plan.groups.contains(group) else { changed = true; return }
            AppHaptics.navigationRowOpened()
            open(target)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.year.isEmpty ? title : "\(title) (\(group.year))").font(.headline)
                    if !work.path.isEmpty {
                        Text(work.path).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if group.needsManualMatchReview {
                        Text("待手动识别").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开对应的整理计划，核对并勾选作品")
    }
}
