import SwiftUI
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// 1:1 复刻自 Android `TmdbNetScreen.kt`：完整 TMDB API Key (v3/v4)、双官方地址预设、明文 HTTP 安全提示、图片备用镜像、代理配置与 API/图片双连通测试。
public struct TmdbSettingsView: View {
    private enum Input: Hashable {
        case apiKey, apiBase, language, imageBase, imageFallback, proxyHost, proxyPort
    }

    @FocusState private var activeInput: Input?
    @State private var settings = AppSettings.shared
    @State private var apiKey = ""
    @State private var saved: Bool?
    private struct ConnectionTest {
        var busy = false
        var result: Result<String, Error>?
    }
    @State private var apiTest = ConnectionTest()
    @State private var imageTest = ConnectionTest()

    public init() {}

    public var body: some View {
        Form {
            Section {
                SecureField("粘贴 TMDB API Key（v3 密钥或 v4 Bearer 令牌）", text: $apiKey)
                    .focused($activeInput, equals: .apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: apiKey) { _, _ in saved = nil }
                Button("保存密钥") {
                    let ok = KeychainStore.APIKey.tmdb.store(apiKey)
                    saved = ok
                    if ok {
                        AppHaptics.selectionChanged()
                        apiTest = ConnectionTest()
                        SettingsSummary.shared.hasTmdbKey = !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                }
                if let saved {
                    let success = SettingsSummary.shared.hasTmdbKey ? "已保存至系统钥匙串" : "已清除本机 TMDB 密钥"
                    Text(saved ? success : "保存失败，请解锁设备后重试。")
                        .font(.caption).foregroundStyle(saved ? MMTheme.greenOk : MMTheme.redErr)
                }
            } header: {
                Text("TMDB 密钥")
            } footer: {
                Text("密钥仅存于 iOS Keychain（ThisDeviceOnly），绝不写入日志或 UserDefaults。")
            }

            Section {
                TextField("API Base", text: $settings.tmdbApiBase)
                    .focused($activeInput, equals: .apiBase)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                HStack(spacing: 8) {
                    Button("api.tmdb.org（推荐）") {
                        AppHaptics.selectionChanged()
                        settings.tmdbApiBase = TmdbNetConfig.altApi
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)

                    Button("api.themoviedb.org") {
                        AppHaptics.selectionChanged()
                        settings.tmdbApiBase = TmdbNetConfig.defaultApi
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }

                if let httpProblem = TmdbNetConfig(apiBase: settings.tmdbApiBase).apiHttpProblem() {
                    Text(httpProblem)
                        .font(.caption)
                        .foregroundStyle(MMTheme.redErr)
                }

                TextField("语言（如 zh-CN）", text: $settings.tmdbLanguage)
                    .focused($activeInput, equals: .language)
                    .textInputAutocapitalization(.never)
            } header: {
                Text("API 接口地址")
            } footer: {
                Text("首选官方地址不通时，客户端会自动尝试另一个官方域名并记住本次可用线路。")
            }

            Section {
                TextField("图片主地址（默认 image.tmdb.org）", text: $settings.tmdbImageBase)
                    .focused($activeInput, equals: .imageBase)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("图片备用镜像（可选，如 https://wsrv.nl/?url=）", text: $settings.tmdbImageFallback)
                    .focused($activeInput, equals: .imageFallback)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("官方图片不通时自动试公共镜像", isOn: $settings.tmdbPublicMirrors)
            } header: {
                Text("图片地址与镜像回退")
            } footer: {
                Text("支持前缀式镜像与以 `=` / `{url}` 结尾的转发镜像；自动校验图片魔数防劫持。")
            }

            Section("TMDB 专用代理（可选）") {
                OptionSheetPickerRow(
                    "代理类型",
                    selection: $settings.tmdbProxyType,
                    options: [
                        ("none", "不使用代理"),
                        ("http", "HTTP 代理"),
                        ("socks", "SOCKS 代理")
                    ]
                )
                if settings.tmdbProxyType != "none" {
                    TextField("代理主机（如 127.0.0.1）", text: $settings.tmdbProxyHost)
                        .focused($activeInput, equals: .proxyHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("代理端口（如 7890）", value: $settings.tmdbProxyPort, format: .number)
                        .focused($activeInput, equals: .proxyPort)
                        .keyboardType(.numberPad)
                        .onChange(of: settings.tmdbProxyPort) { _, newVal in
                            if newVal < 0 { settings.tmdbProxyPort = 0 }
                            else if newVal > 65535 { settings.tmdbProxyPort = 65535 }
                        }
                }
            }

            Section("连通性测试") {
                connectionButton(image: false)
                connectionButton(image: true)
            }
        }
        // Form 会回收滑出屏幕的行，连接测试跟随页面生命周期。
        .viewRequest($apiTest.busy) { await testConnection(image: false) }
        .viewRequest($imageTest.busy) { await testConnection(image: true) }
        .onChange(of: settings.tmdbNetConfig) {
            apiTest = ConnectionTest()
            imageTest = ConnectionTest()
        }
        .onAppear { apiKey = KeychainStore.tmdbApiKey }
        .onChange(of: activeInput) { _, field in
            if field != nil { AppHaptics.navigationRowOpened() }
        }
        .softTopScrollEdge()
        .navigationTitle("TMDB 网络")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func testConnection(image: Bool) async {
        let config = settings.tmdbNetConfig
        await TmdbNet.shared.apply(config)
        guard !Task.isCancelled else { return }
        let response = image ? await TmdbClient.shared.testImage() : await TmdbClient.shared.test()
        guard !Task.isCancelled, config == settings.tmdbNetConfig else { return }
        if image { imageTest.result = response } else { apiTest.result = response }
    }

    @ViewBuilder
    private func connectionButton(image: Bool) -> some View {
        let state = image ? $imageTest : $apiTest
        let busy = state.wrappedValue.busy
        let title = image ? "测试海报图片与镜像回退" : "测试 TMDB API 连通性"
        let progress = image ? "正在测试图片下载…" : "正在测试 API…"
        Button {
            AppHaptics.selectionChanged()
            state.wrappedValue = ConnectionTest(busy: true)
        } label: {
            HStack {
                if busy { ProgressView().padding(.trailing, 6) }
                Label(busy ? progress : title, systemImage: image ? "photo" : "antenna.radiowaves.left.and.right")
            }
        }
        .disabled(busy)
        if let result = state.wrappedValue.result {
            switch result {
            case .success(let message): Text(message).font(.footnote).foregroundStyle(MMTheme.greenOk)
            case .failure(let error): Text(error.localizedDescription).font(.footnote).foregroundStyle(MMTheme.redErr)
            }
        }
    }
}

/// 1:1 复刻自 Android `SettingsMoreScreens.kt`：脱敏诊断日志（2 MB 滚动落盘开关 + 错误筛选 + 合并崩溃导出）。
public struct DiagnosticLogView: View {
    @State private var settings = AppSettings.shared
    @State private var entries: [NetLog.Entry] = []
    @State private var activity = NetLog.Activity()
    @State private var onlyErrors = false
    @State private var searchQuery = ""
    @State private var exportHint: String?
    @State private var exporting = false

    public init() {}

    private var filteredEntries: [NetLog.Entry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.reversed().filter {
            (!onlyErrors || $0.level == "ERR") && (q.isEmpty || $0.tag.lowercased().contains(q) || $0.message.lowercased().contains(q))
        }
    }

    public var body: some View {
        let filteredEntries = self.filteredEntries
        VStack(spacing: 0) {
            List {
            Section {
                HStack {
                    Toggle("开启 2 MB 滚动落盘日志（net.log）", isOn: $settings.netLogFileEnabled)
                        .toggleStyle(AppSwitchStyle())
                }
                if let last = activity.last, !last.isEmpty {
                    LabeledContent("最近活动", value: last)
                        .font(.caption)
                }
                if let lastErr = activity.lastError, !lastErr.isEmpty {
                    Text("最近错误：\(lastErr)")
                        .font(.caption)
                        .foregroundStyle(MMTheme.redErr)
                }
                if let exportHint {
                    Text(exportHint).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("调试日志设置（共 \(entries.count) 条）")
            }

            Section {
                SettingSegments("筛选", selection: $onlyErrors, values: [false, true]) { $0 ? "仅错误" : "全部" }

                if filteredEntries.isEmpty {
                    ContentUnavailableView("暂无匹配日志", systemImage: "doc.text", description: Text("网络请求与错误会自动记录并脱敏。"))
                } else {
                    ForEach(filteredEntries) { e in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("[\(e.level)] [\(e.tag)]")
                                .font(.caption2.bold())
                                .foregroundStyle(e.level == "ERR" ? MMTheme.redErr : .secondary)
                            Text(e.message)
                                .font(.caption.monospaced())
                        }
                    }
                }
            }
            }
        }
        .bottomFloatingSearch(text: $searchQuery, prompt: "按标签或关键字搜索日志")
        .softTopScrollEdge()
        .navigationTitle("诊断日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(exporting ? "正在导出…" : "导出并复制") { exporting = true }.disabled(exporting)
                ConfirmedButton("清空", message: "删除本机诊断日志，保留崩溃报告。") {
                    Task {
                        let ok = await NetLog.shared.clear()
                        entries = []
                        activity = await NetLog.shared.currentActivity()
                        exportHint = ok ? "日志已清空" : "内存日志已清空，磁盘日志未完全清除。"
                    }
                }
                .disabled(exporting)
            }
        }
        .viewRequest($exporting, perform: exportAndCopy)
        .task {
            entries = await NetLog.shared.snapshot()
            activity = await NetLog.shared.currentActivity()
        }
    }

    private func exportAndCopy() async {
        let header = "MediaMind AI iOS \(UpdateChecker.currentVersion) · Exported \(Date())"
        let text = await NetLog.shared.diagnosticText(header: header)
        guard !Task.isCancelled else { return }
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
        exportHint = "已合并崩溃报告并脱敏复制到剪贴板（\(AppDirs.formatSize(Int64(text.utf8.count)))）"
    }
}

/// 两个设置入口共用清理范围，保留任务历史、重试依赖与目录记忆。
struct PlanCleanupButton: View {
    let includingCaches: Bool
    var didFinish: () -> Void = {}
    @State private var busy = false
    @State private var result: String?

    var body: some View {
        let extra = includingCaches ? "同时清除 TMDB、图片和 AI 缓存。" : ""
        ConfirmedButton(includingCaches ? "清除本地计划与缓存" : "清除本地扫描计划与排队",
                        message: "移除所有账号的待执行计划和排队项。\(extra)保留任务历史、暂停任务、恢复资料和目录记忆。不会修改云端文件。") {
            guard !busy else { return }
            let scan = BackgroundScanManager.shared
            guard !scan.isScanning, scan.policyOptions.isEmpty, !ScanPlanUpdater.hasExclusiveActivity,
                  !ExecutionEngine.shared.isRunning, !ExecutionEngine.shared.isRollingBack else {
                result = "请等待扫描、执行或撤销结束后重试。"
                return
            }
            do {
                try PlanAndTaskStore.shared.clearPendingWork(queue: .shared)
                PlanStore.shared.reset()
            } catch {
                result = "清理未完成，请检查本地存档和存储空间。\(error.localizedDescription)"
                return
            }
            busy = true
            Task {
                var message = "待执行计划与排队项已清除。任务历史和暂停任务已保留。"
                if includingCaches {
                    let media = await Self.clearMediaCache()
                    let ai = await AiRecognizerClient.shared.clearCache()
                    message += media && ai ? "指定缓存已清除。" : "部分缓存未能清除。"
                }
                didFinish()
                busy = false
                result = message
            }
        }
        .disabled(busy)
        if busy {
            ProgressView("正在清理本机数据…")
        } else if let result {
            Text(result).font(.footnote).foregroundStyle(.secondary)
        }
    }

    static func clearMediaCache() async -> Bool {
        let metadata = await TmdbClient.shared.clearCache()
        await ArtworkFetcher.shared.clearMemoryCache()
        let images = await TmdbImageLoader.shared.clearCache(includingArtwork: true)
        return metadata && images
    }
}

/// 设置主页在二级页下方保持挂载，两个页面只共享统计结果，不缓存密钥。
@MainActor @Observable
final class SettingsSummary {
    static let shared = SettingsSummary()
    var usage: AppDirs.Usage?
    var hasTmdbKey = !KeychainStore.tmdbApiKey.isEmpty
}

extension View {
    func measureStorage(revision: Int) -> some View {
        task(id: revision, priority: .utility) { @MainActor in
            let measured = await AppDirs.measuredUsage()
            if !Task.isCancelled { SettingsSummary.shared.usage = measured }
        }
    }
}

public struct StorageCacheView: View {
    @State private var revision = 0
    @State private var statusHint: String?

    public init() {}

    public var body: some View {
        List {
            if let usage = SettingsSummary.shared.usage {
                Section("本机主要数据（合计 \(AppDirs.formatSize(usage.total))）") {
                    LabeledContent("TMDB 元数据缓存", value: AppDirs.formatSize(usage.tmdbCache))
                    LabeledContent("海报与图片缓存", value: AppDirs.formatSize(usage.imgCache))
                    LabeledContent("AI 识别缓存", value: AppDirs.formatSize(usage.aiCache))
                    LabeledContent("扫描计划与排队", value: AppDirs.formatSize(usage.plans))
                    LabeledContent("诊断与崩溃日志", value: AppDirs.formatSize(usage.logs))
                    LabeledContent("任务历史与目录记忆", value: AppDirs.formatSize(usage.history))
                }
            } else {
                ProgressView("统计存储用量…")
            }

            if let statusHint {
                Section {
                    Text(statusHint).font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section("分项清理") {
                ConfirmedButton("清除 TMDB 与图片缓存", message: "仅删除本机元数据和图片缓存。下次查看时可能需要重新下载。") {
                    Task {
                        let ok = await PlanCleanupButton.clearMediaCache()
                        revision += 1
                        statusHint = ok ? "已清理 TMDB 与图片缓存" : "部分缓存未能清除。"
                    }
                }
                PlanCleanupButton(includingCaches: false) {
                    revision += 1
                    statusHint = nil
                }
                ConfirmedButton("清空全部诊断日志", message: "删除本机诊断日志与崩溃报告，无法撤销。") {
                    Task {
                        let logs = await NetLog.shared.clear()
                        let crash = CrashReporter.clear()
                        revision += 1
                        statusHint = logs && crash ? "已清空诊断日志与崩溃报告" : "部分日志或报告未能清除。"
                    }
                }
            }
        }
        .measureStorage(revision: revision)
        .softTopScrollEdge()
        .navigationTitle("存储与缓存")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 1:1 复刻自 Android `HistoryScreen`：已整理历史记忆管理（开关、展开明细、单条删除与清空）。
public struct HistoryManageView: View {
    @State private var store = HistoryStore.shared
    @State private var settings = AppSettings.shared

    public init() {}

    public var body: some View {
        List {
            Section {
                Toggle("记住已整理的项目", isOn: Binding(
                    get: { settings.rememberHistory && store.enabled },
                    set: { on in
                        settings.rememberHistory = on
                        store.setEnabled(on)
                    }
                ))
            } footer: {
                Text("开启后，执行成功的作品目录会记住 TMDB 匹配身份，下次扫描直接复用并跳过已整理视频。")
            }

            Section("整理任务历史（\(store.runs.count)）") {
                if store.runs.isEmpty {
                    ContentUnavailableView("暂无任务历史记忆", systemImage: "clock.arrow.circlepath")
                } else {
                    ForEach(store.runs) { run in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(run.title.isEmpty ? "整理记录" : run.title).font(.headline)
                                Spacer()
                                Text(run.provider).font(.caption2).foregroundStyle(.secondary)
                            }
                            if !run.dir.isEmpty {
                                Text("目录：\(run.dir)").font(.caption).foregroundStyle(.secondary)
                            }
                            Text("已记作品 \(run.groups.count) 部 · 动作 \(run.items.count) 项")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        .removalSwipe { store.deleteRun(id: run.id) }
                    }
                }
            }

            if !store.records.isEmpty {
                Section("目录索引（\(store.records.count)）") {
                    ForEach(store.records.prefix(50)) { rec in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rec.matchedTitle).font(.subheadline.weight(.medium))
                            Text("\(rec.folderName) · \(rec.actionCount) 项").font(.caption).foregroundStyle(.secondary)
                        }
                        .removalSwipe { store.remove(id: rec.id) }
                    }
                }
            }
        }
        .softTopScrollEdge()
        .navigationTitle("历史记忆")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.runs.isEmpty || !store.records.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    ConfirmedButton("清空", question: "清空全部历史记忆？",
                                    message: "删除本机的整理记忆与目录索引，保留任务记录和云端文件。") {
                        store.clear()
                        PlanAndTaskStore.shared.clearOrganizedFolders()
                    }
                }
            }
        }
    }
}

/// 1:1 复刻自 Android `UpdateChecker` 检查更新页（结构化 `UpdateResult` + 手动更新兜底链接）。
/// 设置页的关于入口；更新结果就地展示，不再维护独立检查更新页面。
public struct AboutView: View {
    @Environment(\.openURL) private var openURL
    @State private var checking = false
    @State private var updateMessage = ""
    @State private var showUpdate = false
    @State private var release: ReleaseInfo?
    @State private var aboutAtTop = true
    @State private var aboutPortrait = true

    public init() {}

    public var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    VStack(spacing: 14) {
                        AboutMonogram()
                            .frame(width: 140, height: 166)
                            .accessibilityHidden(true)
                        (Text("Media").foregroundColor(.primary)
                         + Text("M").foregroundColor(MMTheme.accent)
                         + Text("ind AI").foregroundColor(.primary))
                            .font(.system(size: 34, weight: .heavy, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text("版本号 \(UpdateChecker.currentVersion)")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.top, 36).padding(.bottom, 38)

                    VStack(spacing: 0) {
                        Link(destination: URL(string: "mailto:65646589@qq.com")!) {
                            HStack {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("联系开发者").font(.headline).foregroundStyle(.primary)
                                    Text("65646589@qq.com").foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "envelope").foregroundStyle(.secondary)
                            }.padding(.vertical, 18)
                        }
                        Divider()
                        Link(destination: URL(string: "https://github.com/ALing-lab/MediaMindAI-iOS")!) {
                            HStack {
                                Text("GitHub 仓库").font(.headline).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }.padding(.vertical, 22)
                        }
                        Divider()
                    }
                    Spacer(minLength: 64)
                    VStack(spacing: 24) {
                        HStack(spacing: 14) {
                            Image("TMDBAttribution")
                                .resizable().scaledToFit()
                                .frame(width: 48, height: 48)
                                .accessibilityLabel("TMDB")
                            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                                .font(.footnote).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(16)
                        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
                        VStack(spacing: 12) {
                            NavigationLink("开源许可与组件声明") {
                                LicensesView()
                                    .toolbarBackground(.automatic, for: .navigationBar)
                            }

                            NavigationLink("开源协议") {
                                AboutLicenseView()
                                    .toolbarBackground(.automatic, for: .navigationBar)
                            }

                            NavigationLink("隐私政策") {
                                AboutPrivacyView()
                                    .toolbarBackground(.automatic, for: .navigationBar)
                            }

                        }
                        .font(.footnote).foregroundStyle(.blue)
                    }
                    .padding(.bottom, 30)
                }
                .frame(maxWidth: 520)
                .padding(.horizontal, 28)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .top)
                .background {
                    GeometryReader { content in
                        Color.clear.preference(key: AboutScrollTopKey.self,
                            value: content.frame(in: .named("aboutScrollViewport")).minY)
                    }
                }
            }
            .coordinateSpace(name: "aboutScrollViewport")
            .scrollBounceBehavior(aboutPortrait ? .always : .basedOnSize, axes: .vertical)
            .onPreferenceChange(AboutScrollTopKey.self) { y in
                guard let y else { return }
                // 容许像素舍入误差；回弹结束不沿用系统残留的滚动态材质。
                let atTop = y >= -1
                if aboutAtTop != atTop { aboutAtTop = atTop }
            }
            .onAppear { aboutPortrait = geometry.size.height > geometry.size.width }
            .onChange(of: geometry.size) { _, size in
                aboutPortrait = size.height > size.width
            }
        }
        .background {
            ZStack(alignment: .top) {
                Color(.systemGroupedBackground).ignoresSafeArea()
                TopAmbientGlow()
            }
        }
        .softTopScrollEdge()
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(aboutPortrait && aboutAtTop ? Visibility.hidden : Visibility.automatic,
            for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { checking = true } label: {
                    if checking { ProgressView() }
                    else { Image(systemName: "arrow.triangle.2.circlepath") }
                }
                .disabled(checking)
                .accessibilityLabel("检查更新")
            }
        }
        .viewRequest($checking) {
            release = nil
            let result = await UpdateChecker.check()
            guard !Task.isCancelled else { return }
            switch result {
            case .available(let info):
                release = info
                updateMessage = "发现新版本：\(info.tagName)\n\(info.releaseNotes)"
            case .upToDate: updateMessage = "当前已是最新版本。"
            case .error(let message): updateMessage = message
            }
            showUpdate = true
        }
        .alert("检查更新", isPresented: $showUpdate) {
            if let url = URL(string: release?.htmlUrl ?? UpdateChecker.releasesPageUrl) {
                Button(release == nil ? "打开发布页" : "前往更新") {
                    openURL(url)
                }
            }
            Button("关闭", role: .cancel) {}
        } message: { Text(updateMessage) }
    }
}

private struct AboutScrollTopKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let next = nextValue() { value = next }
    }
}

/// 按原应用图标绘制双 M 轮廓：橙色底层为完整连续实心 M（外圆角平滑），前景 M 仅保留 12 个几何顶点以确保每条边笔直无折痕。
private struct AboutMonogram: View {
    @Environment(\.colorScheme) private var colorScheme

    private var orangePath: Path {
        Path { path in
            path.move(to: CGPoint(x: 133.8, y: 9.93))
            path.addQuadCurve(to: CGPoint(x: 144.86, y: 1.64), control: CGPoint(x: 135.0, y: 0.0))
            path.addLine(to: CGPoint(x: 209.14, y: 12.36))
            path.addQuadCurve(to: CGPoint(x: 222.81, y: 23.24), control: CGPoint(x: 219.0, y: 14.0))
            path.addLine(to: CGPoint(x: 332.0, y: 288.0))
            path.addLine(to: CGPoint(x: 449.36, y: 63.86))
            path.addQuadCurve(to: CGPoint(x: 463.86, y: 56.68), control: CGPoint(x: 454.0, y: 55.0))
            path.addLine(to: CGPoint(x: 536.17, y: 68.99))
            path.addQuadCurve(to: CGPoint(x: 549.07, y: 82.95), control: CGPoint(x: 548.0, y: 71.0))
            path.addLine(to: CGPoint(x: 599.93, y: 652.05))
            path.addQuadCurve(to: CGPoint(x: 589.34, y: 661.15), control: CGPoint(x: 601.0, y: 664.0))
            path.addLine(to: CGPoint(x: 470.0, y: 632.0))
            path.addLine(to: CGPoint(x: 430.0, y: 395.0))
            path.addLine(to: CGPoint(x: 332.56, y: 578.63))
            path.addQuadCurve(to: CGPoint(x: 320.1, y: 578.3), control: CGPoint(x: 326.0, y: 591.0))
            path.addLine(to: CGPoint(x: 208.0, y: 337.0))
            path.addLine(to: CGPoint(x: 179.32, y: 553.09))
            path.addQuadCurve(to: CGPoint(x: 168.3, y: 560.57), control: CGPoint(x: 178.0, y: 563.0))
            path.addLine(to: CGPoint(x: 70.0, y: 536.0))
            path.closeSubpath()
        }
    }

    private var foregroundPath: Path {
        Path { path in
            path.move(to: CGPoint(x: 62, y: 102))
            path.addLine(to: CGPoint(x: 1, y: 587))
            path.addLine(to: CGPoint(x: 103, y: 613))
            path.addLine(to: CGPoint(x: 135, y: 362))
            path.addLine(to: CGPoint(x: 247, y: 630))
            path.addLine(to: CGPoint(x: 367, y: 410))
            path.addLine(to: CGPoint(x: 397, y: 685))
            path.addLine(to: CGPoint(x: 509, y: 712))
            path.addLine(to: CGPoint(x: 459, y: 173))
            path.addLine(to: CGPoint(x: 363, y: 156))
            path.addLine(to: CGPoint(x: 249, y: 367))
            path.addLine(to: CGPoint(x: 147, y: 118))
            path.closeSubpath()
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let scale = min(proxy.size.width / 602, proxy.size.height / 714)
            let transform = CGAffineTransform(scaleX: scale, y: scale)
                .concatenating(CGAffineTransform(
                    translationX: (proxy.size.width - 602 * scale) / 2,
                    y: (proxy.size.height - 714 * scale) / 2))
            ZStack {
                orangePath.applying(transform)
                    .fill(Color(red: 251.0 / 255, green: 102.0 / 255, blue: 19.0 / 255))
                foregroundPath.applying(transform)
                    .fill(colorScheme == .dark ? Color.white : Color(white: 34.0 / 255))
            }
        }
    }
}

private struct AboutLicenseView: View {
    var body: some View {
        ScrollView {
            Text(license).font(.caption.monospaced()).appCopyable(license).padding()
        }
        .softTopScrollEdge()
        .navigationTitle("开源协议").navigationBarTitleDisplayMode(.inline)
    }
    private var license: String {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("licenses/gpl-3.0-app.txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "MediaMind AI 基于 GNU GPL v3.0 或更新版本发布。完整协议请查看仓库中的许可证。"
        }
        return text
    }
}

private struct AboutPrivacyView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("隐私政策").font(.title2.bold())
                Text("账号配置、扫描计划、任务记录与缓存保存在设备中。使用云盘、TMDB 或 AI 识别时，应用会向你配置的相应服务发送完成该功能所需的请求；文件名、搜索词及相关元数据可能包含在请求中。")
                Text("云盘服务、TMDB、AI 服务及 GitHub 分别按各自的隐私政策处理请求。请勿在文件名或识别输入中包含不必要的个人敏感信息。")
                Text("你可以在设置中清除本地计划与缓存，并管理或移除账号配置。清除缓存不会撤销已在云盘执行的操作。")
                Text("如有隐私相关问题，请联系 65646589@qq.com。")
            }.font(.body).padding(24)
        }
        .softTopScrollEdge()
        .navigationTitle("隐私政策").navigationBarTitleDisplayMode(.inline)
    }
}
