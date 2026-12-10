import SwiftUI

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
    public var icon: String {
        switch self {
        case .cloud: return "cloud.fill"
        case .tasks: return "bolt.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

/// 预览从任务卡片以全屏方式打开，不再作为底栏入口。
public struct AppRootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var tabHighlight
    @State private var cloudDirectory: CloudDirectoryRequest?
    @State private var selectedTab: MainTab = .cloud
    @State private var scanManager = BackgroundScanManager.shared
    public init() {}

    public var body: some View {
        mainContent
            .modifier(CloudDirectoryCover(request: $cloudDirectory))
            .overlay(alignment: .bottom) {
                floatingScanBanner.padding(.bottom, cloudDirectory != nil ? 64 : (sizeClass == .regular ? 24 : 100))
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
                if summary != nil {
                    cloudDirectory = nil
                    selectedTab = .tasks
                }
            }
            .onChange(of: selectedTab) { _, tab in
                if tab != .cloud { cloudDirectory = nil }
                if tab == .tasks, scanManager.finishedSummary != nil { scanManager.dismissBanner() }
            }
    }

    private func selectMainTab(_ tab: MainTab) {
        guard selectedTab != tab else { return }
        AppHaptics.mainTabChanged()
        selectedTab = tab
    }

    @ViewBuilder
    private var mainContent: some View {
        if sizeClass == .regular {
            NavigationSplitView {
                List(selection: Binding<MainTab?>(get: { selectedTab }, set: { if let value = $0 { selectedTab = value } })) {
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
            } detail: { tabContent(selectedTab) }
        } else {
            TabView(selection: Binding(get: { selectedTab }, set: selectMainTab)) {
                ForEach(MainTab.allCases) { tab in
                    tabContent(tab)
                        .toolbar(AppSettings.shared.hapticsEnabled ? .automatic : .hidden, for: .tabBar)
                        .tabItem { Label(tab.label, systemImage: tab.icon) }
                        .tag(tab)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !AppSettings.shared.hapticsEnabled { quietTabBar }
            }
        }
    }

    private var quietTabBar: some View {
        HStack(spacing: 1) {
            ForEach(MainTab.primaryTabs) { tab in
                Button {
                    selectMainTab(tab)
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: tab.icon).font(.title3)
                        Text(tab.label).font(.caption2)
                    }
                    .foregroundStyle(tab == selectedTab ? MMTheme.accent : Color.primary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background {
                        if tab == selectedTab {
                            Capsule().fill(Color.primary.opacity(0.08))
                                .matchedGeometryEffect(id: "selected", in: tabHighlight)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(tab == selectedTab ? .isSelected : [])
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: selectedTab)
        .padding(4)
        .frame(maxWidth: 280)
        .background { quietTabSurface }
        .padding(.horizontal)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var quietTabSurface: some View {
        if reduceTransparency {
            Capsule().fill(Color(uiColor: .secondarySystemBackground))
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26, *) {
                Capsule().fill(.clear).glassEffect(.regular, in: Capsule())
            } else {
                Capsule().fill(.regularMaterial)
            }
            #else
            Capsule().fill(.regularMaterial)
            #endif
        }
    }

    @ViewBuilder
    private func tabContent(_ tab: MainTab) -> some View {
        switch tab {
        case .cloud: CloudTabView(onScanFinished: { selectedTab = .tasks }, openDirectory: { cloudDirectory = $0 })
        case .tasks: TasksTabView()
        case .settings: SettingsTabView()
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
                    selectedTab = .tasks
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
