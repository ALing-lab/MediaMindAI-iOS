import SwiftUI
import UIKit

public enum MainTab: String, CaseIterable, Identifiable {
    case cloud, tasks, settings
    public static var primaryTabs: [MainTab] { allCases }
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .cloud: return "云盘"
        case .tasks: return "任务"
        case .settings: return "设置"
        }
    }
    var homeTitle: String {
        switch self {
        case .cloud: return "文件来源"
        case .tasks: return "任务中心"
        case .settings: return "设置"
        }
    }

    public var icon: String {
        switch self {
        case .cloud: return "cloud.fill"
        case .tasks: return "bolt.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

/// 紧凑布局的首项是覆盖主页的二级页，后续各项交给二级页自己的导航栈。
enum MainRoute: Hashable {
    case settings(SettingsRoute)
    indirect case task(TaskDetailRoute)
    case preview(String)
}

public struct AppRootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var path: [MainRoute] = []
    @State private var taskFilter: TasksTabView.TaskFilterTab = .active
    @State private var showCloudHelp = false
    @State private var directories: [CloudFolderRoute] = []
    @State private var selectedTab: MainTab = .cloud
    @State private var scanManager = BackgroundScanManager.shared
    public init() {}

    public var body: some View {
        // 文件来源是栈底，账号根目录和子目录都是同一种系统目的地。
        NavigationStack(path: $directories) {
            mainContent
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: CloudFolderRoute.self) { folder in
                    folder.page(close: {
                        if directories.last == folder { directories.removeAll() }
                    }) { next in
                        guard directories.last == folder else { return }
                        directories = next
                    }
                    .toolbar(.visible, for: .navigationBar)
                    .tint(Color(uiColor: .label))
                }
        }
        .overlay(alignment: .bottom) {
            if !showingPreview {
                floatingScanBanner.padding(.bottom, bannerInset)
            }
        }
        .confirmationDialog("待执行计划的默认规则不同，请选择合并后的规则", isPresented: Binding(
            get: { !scanManager.policyOptions.isEmpty },
            set: { if !$0 { scanManager.dismissPolicyOptions() } }
        ), titleVisibility: .visible) {
            ForEach(scanManager.policyOptions) { option in
                Button(option.title) { scanManager.choosePolicy(option.id) }
            }
            Button("取消更新", role: .cancel) { scanManager.cancelPolicyChoice() }
        } message: { Text("仅影响待执行计划，历史任务和云盘文件不会修改。作品自定义将继续保留。") }
        .animation(.easeInOut(duration: 0.22), value: scanManager.isScanning)
        .onChange(of: scanManager.finishedSummary) { _, summary in
            if summary != nil, !showingPreview {
                showTaskCenter()
            }
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .tasks, scanManager.finishedSummary != nil { scanManager.dismissBanner() }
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

    private func selectMainTab(_ tab: MainTab) {
        guard selectedTab != tab else { return }
        AppHaptics.mainTabChanged()
        selectedTab = tab
    }

    @ViewBuilder
    private var mainContent: some View {
        if sizeClass == .regular {
            // 分栏有自己的导航栈，隔离导航环境，目录仍覆盖整个窗口。
            SplitHome(content: wideHome)
                .ignoresSafeArea()
        } else {
            TabPageContainer(home: AnyView(tabs), first: path.first, atFirst: path.count == 1,
                             onBack: returnHome, makePage: pageStack)
                .ignoresSafeArea()
        }
    }

    private var wideHome: some View {
        NavigationSplitView {
            List(selection: Binding<MainTab?>(get: { selectedTab }, set: { value in
                guard let value, value != selectedTab else { return }
                path.removeAll()
                selectedTab = value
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
            .sheet(isPresented: $showCloudHelp) { CloudHelpSheet() }
        }
        .environment(\.openCloudDirectory, openDirectory)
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
        .sheet(isPresented: $showCloudHelp) { CloudHelpSheet() }
        .tint(MMTheme.accent)
        .toggleStyle(AppSwitchStyle())
    }

    private func homeScreen(_ tab: MainTab) -> some View {
        tabContent(tab)
            .navigationTitle(tab.homeTitle)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if tab == .cloud {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("帮助") { showCloudHelp = true }
                            .foregroundStyle(MMTheme.accent)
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
        case .tasks: TasksTabView(selectedTab: $taskFilter, open: openFromHome)
        case .settings: SettingsTabView { openFromHome(.settings($0)) }
        }
    }

    private func openFromHome(_ route: MainRoute) {
        guard path.isEmpty, directories.isEmpty else { return }
        path.append(route)
    }

    private func openDirectory(_ request: CloudDirectoryRequest) {
        guard directories.isEmpty, path.isEmpty || request.archiveSelection != nil else { return }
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
        case .preview(let planID):
            PreviewTabView(planId: planID, onReturn: returnHome) { taskFilter = .active }
        }
    }

    @ViewBuilder
    private var floatingScanBanner: some View {
        if scanManager.isScanning {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .tint(MMTheme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("后台正在扫描识别…")
                        .font(.caption.weight(.semibold))
                    if !scanManager.progressText.isEmpty {
                        Text(scanManager.progressText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                Button("取消") {
                    scanManager.cancel()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(MMTheme.redErr)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(MMTheme.accent.opacity(0.28), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let summary = scanManager.finishedSummary {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(MMTheme.greenOk)
                Text(summary)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                Spacer(minLength: 6)
                Button("查看任务") {
                    scanManager.dismissBanner()
                    showTaskCenter()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(MMTheme.accent)
                .buttonStyle(.plain)
                Button {
                    scanManager.dismissBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(MMTheme.greenOk.opacity(0.32), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let err = scanManager.errorMessage {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(MMTheme.redErr)
                Text(err)
                    .font(.caption)
                    .foregroundStyle(MMTheme.redErr)
                    .lineLimit(2)
                Spacer(minLength: 6)
                Button {
                    scanManager.dismissBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}


// 保持分栏和手机标签页一样拥有独立的导航环境。
private struct SplitHome<Content: View>: UIViewControllerRepresentable {
    let content: Content

    func makeUIViewController(context: Context) -> UIHostingController<Content> {
        UIHostingController(rootView: content)
    }

    func updateUIViewController(_ host: UIHostingController<Content>, context: Context) {
        host.rootView = content
    }
}
