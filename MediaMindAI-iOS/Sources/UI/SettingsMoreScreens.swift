import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 1:1 复刻自 Android `TmdbNetScreen.kt`：完整 TMDB API Key (v3/v4)、双官方地址预设、明文 HTTP 安全提示、图片备用镜像、代理配置与 API/图片双连通测试。
public struct TmdbSettingsView: View {
    @State private var settings = AppSettings.shared
    @State private var apiKey = KeychainStore.tmdbApiKey
    @State private var savedHint = false
    @State private var testingApi = false
    @State private var apiTestMsg: String?
    @State private var apiTestOk = false
    @State private var testingImg = false
    @State private var imgTestMsg: String?
    @State private var imgTestOk = false

    public init() {}

    public var body: some View {
        Form {
            Section {
                SecureField("粘贴 TMDB API Key（v3 密钥或 v4 Bearer 令牌）", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("保存密钥") {
                    KeychainStore.tmdbApiKey = apiKey
                    savedHint = true
                }
                if savedHint {
                    Text("已安全保存至系统 Keychain（支持自动识别 v3 api_key 与 v4 Bearer JWT）")
                        .font(.caption)
                        .foregroundStyle(MMTheme.greenOk)
                }
            } header: {
                Text("TMDB 密钥")
            } footer: {
                Text("密钥仅存于 iOS Keychain（ThisDeviceOnly），绝不写入日志或 UserDefaults。")
            }

            Section {
                TextField("API Base", text: $settings.tmdbApiBase)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                HStack(spacing: 8) {
                    Button("api.tmdb.org（推荐）") {
                        settings.tmdbApiBase = TmdbNetConfig.altApi
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)

                    Button("api.themoviedb.org") {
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
                    .textInputAutocapitalization(.never)
            } header: {
                Text("API 接口地址")
            } footer: {
                Text("首选官方地址不通时，客户端会自动尝试另一个官方域名并记住本次可用线路。")
            }

            Section {
                TextField("图片主地址（默认 image.tmdb.org）", text: $settings.tmdbImageBase)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("图片备用镜像（可选，如 https://wsrv.nl/?url=）", text: $settings.tmdbImageFallback)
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
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("代理端口（如 7890）", value: $settings.tmdbProxyPort, format: .number)
                        .keyboardType(.numberPad)
                        .onChange(of: settings.tmdbProxyPort) { _, newVal in
                            if newVal < 0 { settings.tmdbProxyPort = 0 }
                            else if newVal > 65535 { settings.tmdbProxyPort = 65535 }
                        }
                }
            }

            Section("连通性测试") {
                Button {
                    Task { await runApiTest() }
                } label: {
                    HStack {
                        if testingApi { ProgressView().padding(.trailing, 6) }
                        Label(testingApi ? "正在测试 API…" : "测试 TMDB API 连通性", systemImage: "antenna.radiowaves.left.and.right")
                    }
                }
                .disabled(testingApi)

                if let apiTestMsg {
                    Text(apiTestMsg)
                        .font(.footnote)
                        .foregroundStyle(apiTestOk ? MMTheme.greenOk : MMTheme.redErr)
                }

                Button {
                    Task { await runImageTest() }
                } label: {
                    HStack {
                        if testingImg { ProgressView().padding(.trailing, 6) }
                        Label(testingImg ? "正在测试图片下载…" : "测试海报图片与镜像回退", systemImage: "photo")
                    }
                }
                .disabled(testingImg)

                if let imgTestMsg {
                    Text(imgTestMsg)
                        .font(.footnote)
                        .foregroundStyle(imgTestOk ? MMTheme.greenOk : MMTheme.redErr)
                }
            }
        }
        .navigationTitle("TMDB 网络")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func runApiTest() async {
        testingApi = true
        apiTestMsg = nil
        defer { testingApi = false }
        await TmdbNet.shared.apply(settings.tmdbNetConfig)
        let res = await TmdbClient.shared.test()
        switch res {
        case .success(let msg):
            apiTestOk = true
            apiTestMsg = msg
        case .failure(let err):
            apiTestOk = false
            apiTestMsg = err.localizedDescription
        }
    }

    private func runImageTest() async {
        testingImg = true
        imgTestMsg = nil
        defer { testingImg = false }
        await TmdbNet.shared.apply(settings.tmdbNetConfig)
        let res = await TmdbClient.shared.testImage()
        switch res {
        case .success(let msg):
            imgTestOk = true
            imgTestMsg = msg
        case .failure(let err):
            imgTestOk = false
            imgTestMsg = err.localizedDescription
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
    @State private var showSearch = false
    @State private var exportHint: String?

    public init() {}

    private var filteredEntries: [NetLog.Entry] {
        let base = onlyErrors ? entries.filter { $0.level == "ERR" } : entries
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base.reversed() }
        return base.filter {
            $0.tag.lowercased().contains(q) || $0.message.lowercased().contains(q)
        }.reversed()
    }

    public var body: some View {
        VStack(spacing: 0) {
            List {
            Section {
                Toggle("开启 2 MB 滚动落盘日志（net.log）", isOn: $settings.netLogFileEnabled)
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
                    Text(exportHint)
                        .font(.caption)
                        .foregroundStyle(MMTheme.greenOk)
                }
            } header: {
                Text("调试日志设置（共 \(entries.count) 条）")
            }

            Section {
                Picker("筛选", selection: $onlyErrors) {
                    Text("全部").tag(false)
                    Text("仅错误").tag(true)
                }
                .pickerStyle(.segmented)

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
        .navigationTitle("诊断日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("导出并复制") {
                    Task { await exportAndCopy() }
                }
                Button("清空", role: .destructive) {
                    Task {
                        await NetLog.shared.clear()
                        entries = []
                        exportHint = "日志已清空"
                    }
                }
            }
        }
        .task {
            entries = await NetLog.shared.snapshot()
            activity = await NetLog.shared.currentActivity()
        }
    }

    private func exportAndCopy() async {
        let header = "MediaMind AI iOS \(UpdateChecker.currentVersion) · Exported \(Date())"
        let outUrl = FileManager.default.temporaryDirectory.appendingPathComponent("mediamind-diagnostic.log")
        do {
            let file = try await NetLog.shared.exportTo(fileUrl: outUrl, header: header)
            let text: String
            if let loaded = try? String(contentsOf: file, encoding: .utf8) {
                text = loaded
            } else {
                text = await NetLog.shared.exportText()
            }
            #if canImport(UIKit)
            UIPasteboard.general.string = text
            #endif
            exportHint = "已合并崩溃报告并脱敏复制到剪贴板（\(AppDirs.formatSize(Int64(text.utf8.count)))）"
        } catch {
            exportHint = "导出失败：\(error.localizedDescription)"
        }
    }
}

/// 1:1 复刻自 Android `AppDirs.usage()` 缓存与存储占用管理页。
public struct StorageCacheView: View {
    @State private var usage = AppDirs.usage()
    @State private var statusHint: String?

    public init() {}

    public var body: some View {
        List {
            Section("本机磁盘占用（总计 \(AppDirs.formatSize(usage.total))）") {
                LabeledContent("TMDB 元数据缓存", value: AppDirs.formatSize(usage.tmdbCache))
                LabeledContent("海报与图片缓存", value: AppDirs.formatSize(usage.imgCache))
                LabeledContent("扫描计划文件", value: AppDirs.formatSize(usage.plans))
                LabeledContent("滚动诊断日志", value: AppDirs.formatSize(usage.logs))
                LabeledContent("历史记忆数据", value: AppDirs.formatSize(usage.history))
            }

            if let statusHint {
                Section {
                    Text(statusHint).font(.footnote).foregroundStyle(MMTheme.greenOk)
                }
            }

            Section("分项清理") {
                Button("清除 TMDB 与图片缓存") {
                    Task {
                        await TmdbClient.shared.clearCache()
                        await ArtworkFetcher.shared.clearMemoryCache()
                        await TmdbImageLoader.shared.clearCache()
                        try? FileManager.default.removeItem(at: AppDirs.imgCacheDir)
                        usage = AppDirs.usage()
                        statusHint = "已清理 TMDB 与图片缓存"
                    }
                }
                Button("清除本地扫描计划与排队") {
                    PlanAndTaskStore.shared.clearAllCache()
                    PlanStore.shared.reset()
                    TaskQueue.shared.clear()
                    usage = AppDirs.usage()
                    statusHint = "已清理本地计划与任务队列"
                }
                Button("清空全部诊断日志", role: .destructive) {
                    Task {
                        await NetLog.shared.clear()
                        CrashReporter.clear()
                        usage = AppDirs.usage()
                        statusHint = "已清空诊断日志与崩溃报告"
                    }
                }
            }
        }
        .onAppear { usage = AppDirs.usage() }
        .navigationTitle("存储与缓存")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 1:1 复刻自 Android `HistoryScreen`：已整理历史记忆管理（开关、展开明细、单条删除与清空）。
public struct HistoryManageView: View {
    @State private var store = HistoryStore.shared
    @State private var settings = AppSettings.shared
    @State private var showClearConfirm = false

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
                    }
                    .onDelete { idxs in
                        let ids = idxs.compactMap { store.runs.indices.contains($0) ? store.runs[$0].id : nil }
                        for id in ids { store.deleteRun(id: id) }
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
                    }
                    .onDelete { idxs in
                        let ids = idxs.compactMap { store.records.indices.contains($0) ? store.records[$0].id : nil }
                        for id in ids { store.remove(id: id) }
                    }
                }
            }
        }
        .navigationTitle("历史记忆")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.runs.isEmpty || !store.records.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空", role: .destructive) { showClearConfirm = true }
                }
            }
        }
        .confirmationDialog("清空全部历史记忆？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("确认清空", role: .destructive) {
                store.clear()
                PlanAndTaskStore.shared.clearOrganizedFolders()
            }
            Button("取消", role: .cancel) {}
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
                            NavigationLink("开源许可与组件声明") { LicensesView().toolbarBackground(.automatic, for: .navigationBar) }
                            NavigationLink("开源协议") { AboutLicenseView().toolbarBackground(.automatic, for: .navigationBar) }
                            NavigationLink("隐私政策") { AboutPrivacyView().toolbarBackground(.automatic, for: .navigationBar) }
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
        .task(id: checking) {
            guard checking else { return }
            release = nil
            defer { checking = false }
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
                Button(release == nil ? "打开发布页" : "前往更新") { openURL(url) }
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

/// 按原应用图标逐段描摹可见轮廓，保留圆角、斜率与遮挡关系；不绘制方框背景。
private struct AboutMonogram: View {
    @Environment(\.colorScheme) private var colorScheme

    // 几何直接取自原 AppIcon 位图：按颜色分割后提取轮廓（前景 M 一条闭合
    // 轮廓；橙色为可见碎片并向前景内侧留 3 单位垫边），两形状出自同一像素
    // 源、交界天然吻合，不再有手描两线不合的透底缝（浅色白边/深色黑边）。
    private var orangePath: Path {
        Path { path in
            path.move(to: CGPoint(x: 248, y: 368))
            path.addLine(to: CGPoint(x: 245, y: 365))
            path.addLine(to: CGPoint(x: 220, y: 305))
            path.addLine(to: CGPoint(x: 146, y: 121))
            path.addLine(to: CGPoint(x: 142, y: 118))
            path.addLine(to: CGPoint(x: 115, y: 113))
            path.addLine(to: CGPoint(x: 118, y: 110))
            path.addLine(to: CGPoint(x: 132, y: 6))
            path.addLine(to: CGPoint(x: 139, y: 0))
            path.addLine(to: CGPoint(x: 215, y: 12))
            path.addLine(to: CGPoint(x: 223, y: 19))
            path.addLine(to: CGPoint(x: 313, y: 244))
            path.addLine(to: CGPoint(x: 315, y: 244))
            path.addLine(to: CGPoint(x: 318, y: 238))
            path.addLine(to: CGPoint(x: 320, y: 241))
            path.addLine(to: CGPoint(x: 255, y: 362))
            path.closeSubpath()
            path.move(to: CGPoint(x: 594, y: 662))
            path.addLine(to: CGPoint(x: 579, y: 660))
            path.addLine(to: CGPoint(x: 511, y: 642))
            path.addLine(to: CGPoint(x: 504, y: 642))
            path.addLine(to: CGPoint(x: 502, y: 644))
            path.addLine(to: CGPoint(x: 499, y: 640))
            path.addLine(to: CGPoint(x: 496, y: 610))
            path.addLine(to: CGPoint(x: 497, y: 601))
            path.addLine(to: CGPoint(x: 495, y: 597))
            path.addLine(to: CGPoint(x: 490, y: 545))
            path.addLine(to: CGPoint(x: 491, y: 540))
            path.addLine(to: CGPoint(x: 488, y: 527))
            path.addLine(to: CGPoint(x: 488, y: 510))
            path.addLine(to: CGPoint(x: 474, y: 377))
            path.addLine(to: CGPoint(x: 475, y: 369))
            path.addLine(to: CGPoint(x: 473, y: 363))
            path.addLine(to: CGPoint(x: 469, y: 306))
            path.addLine(to: CGPoint(x: 466, y: 289))
            path.addLine(to: CGPoint(x: 467, y: 281))
            path.addLine(to: CGPoint(x: 462, y: 245))
            path.addLine(to: CGPoint(x: 457, y: 175))
            path.addLine(to: CGPoint(x: 398, y: 164))
            path.addLine(to: CGPoint(x: 394, y: 161))
            path.addLine(to: CGPoint(x: 397, y: 160))
            path.addLine(to: CGPoint(x: 449, y: 62))
            path.addLine(to: CGPoint(x: 456, y: 56))
            path.addLine(to: CGPoint(x: 465, y: 56))
            path.addLine(to: CGPoint(x: 496, y: 62))
            path.addLine(to: CGPoint(x: 537, y: 68))
            path.addLine(to: CGPoint(x: 543, y: 70))
            path.addLine(to: CGPoint(x: 549, y: 78))
            path.addLine(to: CGPoint(x: 601, y: 650))
            path.addLine(to: CGPoint(x: 600, y: 656))
            path.closeSubpath()
            path.move(to: CGPoint(x: 174, y: 562))
            path.addLine(to: CGPoint(x: 167, y: 562))
            path.addLine(to: CGPoint(x: 113, y: 548))
            path.addLine(to: CGPoint(x: 110, y: 554))
            path.addLine(to: CGPoint(x: 108, y: 551))
            path.addLine(to: CGPoint(x: 122, y: 439))
            path.addLine(to: CGPoint(x: 124, y: 436))
            path.addLine(to: CGPoint(x: 123, y: 429))
            path.addLine(to: CGPoint(x: 126, y: 407))
            path.addLine(to: CGPoint(x: 128, y: 404))
            path.addLine(to: CGPoint(x: 127, y: 397))
            path.addLine(to: CGPoint(x: 129, y: 392))
            path.addLine(to: CGPoint(x: 131, y: 364))
            path.addLine(to: CGPoint(x: 134, y: 360))
            path.addLine(to: CGPoint(x: 139, y: 364))
            path.addLine(to: CGPoint(x: 144, y: 380))
            path.addLine(to: CGPoint(x: 191, y: 494))
            path.addLine(to: CGPoint(x: 189, y: 498))
            path.addLine(to: CGPoint(x: 188, y: 496))
            path.addLine(to: CGPoint(x: 187, y: 496))
            path.addLine(to: CGPoint(x: 186, y: 501))
            path.addLine(to: CGPoint(x: 180, y: 555))
            path.closeSubpath()
            path.move(to: CGPoint(x: 330, y: 582))
            path.addLine(to: CGPoint(x: 323, y: 582))
            path.addLine(to: CGPoint(x: 317, y: 578))
            path.addLine(to: CGPoint(x: 300, y: 539))
            path.addLine(to: CGPoint(x: 298, y: 538))
            path.addLine(to: CGPoint(x: 295, y: 540))
            path.addLine(to: CGPoint(x: 294, y: 538))
            path.addLine(to: CGPoint(x: 334, y: 468))
            path.addLine(to: CGPoint(x: 363, y: 411))
            path.addLine(to: CGPoint(x: 367, y: 410))
            path.addLine(to: CGPoint(x: 366, y: 412))
            path.addLine(to: CGPoint(x: 369, y: 410))
            path.addLine(to: CGPoint(x: 371, y: 415))
            path.addLine(to: CGPoint(x: 371, y: 434))
            path.addLine(to: CGPoint(x: 374, y: 446))
            path.addLine(to: CGPoint(x: 375, y: 477))
            path.addLine(to: CGPoint(x: 377, y: 481))
            path.addLine(to: CGPoint(x: 379, y: 503))
            path.addLine(to: CGPoint(x: 377, y: 508))
            path.addLine(to: CGPoint(x: 375, y: 504))
            path.addLine(to: CGPoint(x: 334, y: 579))
            path.closeSubpath()
        }
    }

    private var foregroundPath: Path {
        Path { path in
            path.move(to: CGPoint(x: 510, y: 712))
            path.addLine(to: CGPoint(x: 396, y: 686))
            path.addLine(to: CGPoint(x: 393, y: 683))
            path.addLine(to: CGPoint(x: 367, y: 410))
            path.addLine(to: CGPoint(x: 324, y: 492))
            path.addLine(to: CGPoint(x: 245, y: 632))
            path.addLine(to: CGPoint(x: 190, y: 501))
            path.addLine(to: CGPoint(x: 135, y: 364))
            path.addLine(to: CGPoint(x: 134, y: 364))
            path.addLine(to: CGPoint(x: 131, y: 400))
            path.addLine(to: CGPoint(x: 104, y: 612))
            path.addLine(to: CGPoint(x: 101, y: 614))
            path.addLine(to: CGPoint(x: 11, y: 592))
            path.addLine(to: CGPoint(x: -1, y: 587))
            path.addLine(to: CGPoint(x: 60, y: 102))
            path.addLine(to: CGPoint(x: 147, y: 117))
            path.addLine(to: CGPoint(x: 248, y: 366))
            path.addLine(to: CGPoint(x: 253, y: 360))
            path.addLine(to: CGPoint(x: 364, y: 154))
            path.addLine(to: CGPoint(x: 458, y: 172))
            path.addLine(to: CGPoint(x: 460, y: 174))
            path.addLine(to: CGPoint(x: 459, y: 178))
            path.addLine(to: CGPoint(x: 468, y: 261))
            path.addLine(to: CGPoint(x: 469, y: 289))
            path.addLine(to: CGPoint(x: 476, y: 349))
            path.addLine(to: CGPoint(x: 477, y: 377))
            path.addLine(to: CGPoint(x: 484, y: 435))
            path.addLine(to: CGPoint(x: 483, y: 439))
            path.addLine(to: CGPoint(x: 492, y: 522))
            path.addLine(to: CGPoint(x: 491, y: 527))
            path.addLine(to: CGPoint(x: 496, y: 563))
            path.addLine(to: CGPoint(x: 495, y: 567))
            path.addLine(to: CGPoint(x: 502, y: 627))
            path.addLine(to: CGPoint(x: 504, y: 667))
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
            Text(license).font(.caption.monospaced()).textSelection(.enabled).padding()
        }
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
        .navigationTitle("隐私政策").navigationBarTitleDisplayMode(.inline)
    }
}
