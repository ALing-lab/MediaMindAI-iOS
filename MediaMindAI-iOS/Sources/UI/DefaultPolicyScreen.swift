import SwiftUI
import Observation
import UIKit

/// 全局默认策略分类（1:1 复刻 Android `DefaultPolicyScreen` 三大类：整理策略 / 刮削策略 / 剧集策略）。
public enum PolicyCategory: String, CaseIterable, Identifiable, Sendable {
    case organize = "organize"
    case scrape = "scrape"
    case episode = "episode"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .organize: return "整理策略"
        case .scrape: return "刮削策略"
        case .episode: return "剧集策略"
        }
    }
}

/// 1:1 复刻自 Android `DefaultPolicyScreen.kt`（原生 SwiftUI 实现）：
/// - 三大策略域（整理策略 / 刮削策略 / 剧集策略）全部实时写回 `AppSettings.shared.policies`
/// - 深色实时命名预览展示卡（海报位 + 灰色「优化前」与橙色「优化后」文件夹/文件对照）
/// - 完整文件/文件夹命名偏好、附加画质音轨开关、自定义归档目标库选择器（`LibraryDestinationSheet`）
/// - 完整刮削方式、图片清晰度、电影/剧集/季/集素材开关与 `NfoFieldsSheet` 实时字段配置
/// - 「恢复本页默认值」仅重置当前策略分类，不动其他分类
public struct DefaultPolicyScreen: View {
    @State private var settings = AppSettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var categoryMotion = PageMotion()
    @State private var category: PolicyCategory
    @State private var organizeIsTv: Bool = false
    @State private var namingPreferencesAreTV = false
    @State private var scrapeIsTv: Bool = true
    @State private var seriesExtrasHeight: CGFloat = 0
    @State private var basicFieldsHeight: CGFloat = 0
    @State private var archiveAccountId: String?
    @Environment(\.openCloudDirectory) private var openCloudDirectory
    @State private var destinationAccount: DriveAccount?
    @State private var nfoSheetTitle: String? = nil
    @State private var nfoSheetIsEpisode: Bool = false

    private let tmdbStyles: [(value: String, label: String)] = [
        ("{tmdb-id}", "{tmdb-842675}"),
        ("[tmdb-id]", "[tmdb-842675]"),
        ("[tmdbid=id]", "[tmdbid=842675]"),
        ("tmdb-id", "tmdb-842675"),
    ]
    private let separators: [(value: String, label: String)] = [
        (" ", "空格"),
        (".", "点 (.)"),
        ("_", "下划线 (_)"),
        ("-", "短横线 (-)"),
    ]
    private let yearStyles: [(value: String, label: String)] = [
        ("(year)", "(2023)"),
        ("[year]", "[2023]"),
        ("year", "2023"),
    ]
    private let langOptions: [(value: String, label: String)] = [
        ("chinese", "优先中文"),
        ("english", "优先英语"),
        ("bilingual", "双语（中英）"),
        ("none", "无（保持原语言）"),
    ]

    public init(initialCategory: PolicyCategory = .organize) {
        self._category = State(initialValue: initialCategory)
    }

    private var currentPolicies: DefaultPolicies { settings.policies }
    private var policiesBinding: Binding<DefaultPolicies> { $settings.policies }

    // Track only structural changes. Switching the preview between movie and TV
    // already has its own transaction, so the selected segment isn't part of this key.
    private var namingRowVisibility: [Bool] {
        let policies = currentPolicies
        var rows = [policies.renameFiles, policies.renameFolders]
        for prefs in [policies.movieNaming, policies.tvNaming] {
            if policies.renameFiles {
                rows += [prefs.fileTmdbEnabled, prefs.fileYearEnabled,
                         prefs.keepExtraInfo, prefs.keepExtraInfo && prefs.keepQuality]
            }
            if policies.renameFolders {
                rows += [prefs.folderTmdbEnabled, prefs.folderYearEnabled, !prefs.folderMatchFileName]
            }
        }
        return rows
    }

    public var body: some View {
        VStack(spacing: 0) {
            MotionSegments(pages: PolicyCategory.allCases, selection: $category, motion: categoryMotion, nativeLabel: "策略类别") { $0.title }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)

            GeometryReader { geometry in
                InlineSegmentedPager(pages: PolicyCategory.allCases, selection: $category,
                    initialHeight: geometry.size.height, motion: categoryMotion, fixedHeight: geometry.size.height) { page in
                    Form {
                        Section {
                            Text("新扫描使用当前默认规则。已有预览的整理和刮削选项沿用原计划规则。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets())
                        }
                        switch page {
                        case .organize: organizeSections
                        case .scrape: scrapeSections
                        case .episode: episodeSections
                        }
                        Section {
                            Button("恢复本页默认值", role: .destructive) {
                                resetCategory(page)
                            }
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                    // Form owns the row insertions and moves the footer and reset button with them.
                    .animation(reduceMotion ? nil : .smooth(duration: 0.28),
                               value: page == .organize ? namingRowVisibility : [])
                    .animation(reduceMotion ? nil : .smooth(duration: 0.28),
                               value: page == .episode && currentPolicies.mergeSeries)
                }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .softTopScrollEdge()
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $destinationAccount) { account in
            LibraryDestinationSheet(accountId: account.id) { folderId, displayPath in
                settings.setArchiveTarget(.init(folderId: folderId, displayPath: displayPath), for: account.id)
            }
        }
        .sheet(isPresented: Binding(
            get: { nfoSheetTitle != nil },
            set: { if !$0 { nfoSheetTitle = nil } }
        )) {
            NfoFieldsSheet(
                title: nfoSheetTitle ?? "NFO 基础信息设置",
                isEpisode: nfoSheetIsEpisode
            )
        }
    }

    // MARK: - 1. 整理策略（命名规范 + 实时展示卡 + 自定义归档目标库）

    @ViewBuilder
    private var organizeSections: some View {
        Section {
            Toggle("启用文件与目录整理", isOn: policiesBinding.organizeEnabled)
            Toggle("文件重命名", isOn: policiesBinding.renameFiles)
            Toggle("文件夹重命名", isOn: policiesBinding.renameFolders)
            Toggle("整理季目录", isOn: policiesBinding.seasonFolders)
        } header: {
            Text("整理开关")
        } footer: {
            Text("关闭季目录时，依赖该目录的移动和素材操作也会关闭。")
        }

        Section("实时命名预览") {
            PolicyMediaPager(isTV: $organizeIsTv, tvFirst: true, namingPreferences: $namingPreferencesAreTV) { isTv in
                let prefs = isTv ? currentPolicies.tvNaming : currentPolicies.movieNaming
                let posterAsset = isTv ? "NamingPreviewFirstFrost" : "NamingPreviewWanderingEarth"
                VStack(spacing: 12) {
                    NamingPreviewShowcaseCard(
                        categoryLabel: (isTv ? "剧集" : "电影") + "文件夹命名示例",
                        posterAsset: posterAsset,
                        before: prefs.previewFolder(isTv: isTv, renameFolders: false),
                        after: prefs.previewFolder(isTv: isTv, renameFolders: currentPolicies.renameFolders),
                        isFolder: true
                    )
                    NamingPreviewShowcaseCard(
                        categoryLabel: (isTv ? "剧集" : "电影") + "文件命名示例",
                        posterAsset: posterAsset,
                        before: prefs.previewFile(isTv: isTv, renameFiles: false),
                        after: prefs.previewFile(isTv: isTv, renameFiles: currentPolicies.renameFiles, fullFileSeparator: true),
                        isFolder: false
                    )
                }
            }
            .listRowInsets(EdgeInsets())
        }

        NamingPreferenceSections(isTV: $namingPreferencesAreTV) { isTV in
            namingPreferences(isTV: isTV)
        }

        let accountStore = AccountStore.shared
        if let account = archiveAccountId.flatMap({ accountStore.get(id: $0) }) ?? accountStore.activeAccount {
            Section {
                OptionSheetPickerRow(
                    "网盘账号",
                    selection: Binding(get: { account.id }, set: { archiveAccountId = $0 }),
                    options: accountStore.accounts.map { ($0.id, "\($0.provider.label) · \($0.label)") }
                )
                let target = settings.archiveTargets[account.id]
                Button {
                    if let openCloudDirectory {
                        let picker = ArchiveDirectorySelection(sourceId: nil) { target in
                            settings.setArchiveTarget(target, for: account.id)
                        }
                        openCloudDirectory(.init(account: account, favorite: nil, archiveSelection: picker, onFavoritesChanged: {}))
                    } else {
                        destinationAccount = account
                    }
                    AppHaptics.navigationRowOpened()
                } label: {
                    HStack {
                        Text("归档目录").foregroundStyle(.primary)
                        Spacer()
                        Text(target?.displayPath ?? "未设置")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                if target?.isInDuplicateRetentionZone == true {
                    Label("重复保留区不能用于归档，请重新选择归档目录。", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if target != nil {
                    Button("清除归档目录设置", role: .destructive) {
                        settings.setArchiveTarget(nil, for: account.id)
                    }
                }
            } header: {
                Text("目标媒体库归档（按账号）")
            } footer: {
                Text("每个账号使用自己的归档目录。可在云盘页勾选文件夹，再点顶部的「归档目录」设置。")
                if currentPolicies.adaptiveDirectory && !currentPolicies.adaptiveTargetDirId.isEmpty
                    && accountStore.accounts.contains(where: { settings.archiveTargets[$0.id] == nil }) {
                    Text("旧版保存的全局归档目录需要按账号重新选择。")
                }
            }
        }

        Section {
            Toggle("确定重复项自动移入保留区", isOn: policiesBinding.autoMoveConfirmedDuplicates)
        } header: {
            Text("重复文件处理（全局）")
        } footer: {
            Text("适用于所有账号的新计划。检测到大小和内容校验一致的重复副本后，若确认执行移入，App 会按需在该账号根目录创建「重复保留区」。开启开关或扫描时，云端目录保持原样。")
        }
    }

    @ViewBuilder
    private func namingPreferences(isTV: Bool) -> some View {
        let activeNamingBinding = isTV ? policiesBinding.tvNaming : policiesBinding.movieNaming
        if currentPolicies.renameFiles {
            Section(isTV ? "剧集文件名偏好" : "电影文件名偏好") {
                Toggle("TMDB 标签", isOn: activeNamingBinding.fileTmdbEnabled)
                if activeNamingBinding.wrappedValue.fileTmdbEnabled {
                    OptionSheetPickerRow("TMDB 标签样式", selection: activeNamingBinding.fileTmdbStyle, options: tmdbStyles)
                }
                OptionSheetPickerRow("文件名分隔符", selection: activeNamingBinding.fileSeparator, options: separators)
                Toggle("文件名年份", isOn: activeNamingBinding.fileYearEnabled)
                if activeNamingBinding.wrappedValue.fileYearEnabled {
                    OptionSheetPickerRow("年份样式", selection: activeNamingBinding.fileYearStyle, options: yearStyles)
                }
                OptionSheetPickerRow("文件名语言偏好", selection: activeNamingBinding.fileLanguage, options: langOptions)
                Toggle("保留附加信息", isOn: activeNamingBinding.keepExtraInfo)
                if activeNamingBinding.wrappedValue.keepExtraInfo {
                    Toggle("分辨率（如 2160p、1080p）", isOn: activeNamingBinding.keepResolution)
                    Toggle("帧率（如 60fps、120fps）", isOn: activeNamingBinding.keepFps)
                    Toggle("动态范围（HDR / DV / SDR）", isOn: activeNamingBinding.keepQuality)
                    if activeNamingBinding.wrappedValue.keepQuality {
                        Toggle("缺失动态范围时默认补 SDR", isOn: activeNamingBinding.defaultSdrWhenMissing)
                    }
                    Toggle("音轨（如 TrueHD 7.1、Atmos）", isOn: activeNamingBinding.keepAudio)
                }
            }
        }

        if currentPolicies.renameFolders {
            Section(isTV ? "剧集文件夹命名偏好" : "电影文件夹命名偏好") {
                Toggle("与文件名保持一致", isOn: activeNamingBinding.folderMatchFileName)
                Toggle("TMDB 标签", isOn: activeNamingBinding.folderTmdbEnabled)
                if activeNamingBinding.wrappedValue.folderTmdbEnabled {
                    OptionSheetPickerRow("TMDB 标签样式", selection: activeNamingBinding.folderTmdbStyle, options: tmdbStyles)
                }
                OptionSheetPickerRow("文件夹分隔符", selection: activeNamingBinding.folderSeparator, options: separators)
                Toggle("文件夹年份", isOn: activeNamingBinding.folderYearEnabled)
                if activeNamingBinding.wrappedValue.folderYearEnabled {
                    OptionSheetPickerRow("年份样式", selection: activeNamingBinding.folderYearStyle, options: yearStyles)
                }
                if !activeNamingBinding.wrappedValue.folderMatchFileName {
                    OptionSheetPickerRow("文件夹语言偏好", selection: activeNamingBinding.folderLanguage, options: langOptions)
                }
            }
        }
    }

    // MARK: - 2. 刮削策略（模式 + 清晰度 + 电影/剧集/季/集素材 + NFO 字段）

    @ViewBuilder
    private var scrapeSections: some View {
        Section {
            Toggle("启用海报与 NFO 刮削", isOn: policiesBinding.scrapeEnabled)
            if currentPolicies.scrapeEnabled {
                SettingSegments("刮削模式", selection: policiesBinding.fullScrape, values: [false, true], supportsNativeDrag: true) { $0 ? "完整刮削" : "只刮削缺失文件" }
            }
        } header: {
            Text("刮削文件策略")
        } footer: {
            Text(!currentPolicies.scrapeEnabled
                 ? "已关闭刮削，仅执行文件与目录整理。"
                 : (currentPolicies.fullScrape
                    ? "重新生成所选素材，同名旧文件先备份。"
                    : "只补缺失项：复用历史匹配并实时核查文件。"))
                .lineLimit(1)
                .minimumScaleFactor(0.88)
        }

        if currentPolicies.scrapeEnabled {
            Section {
                let fieldsDelta: CGFloat = (currentPolicies.tv.nfo ? 1 : 0) - (currentPolicies.movie.nfo ? 1 : 0)
                PolicyMediaPager(isTV: $scrapeIsTv, tvFirst: true,
                                 materialHeightDelta: seriesExtrasHeight + fieldsDelta * basicFieldsHeight) {
                    VStack(alignment: .leading, spacing: 2) {
                        OptionSheetPickerRow(
                            "图片清晰度",
                            selection: policiesBinding.imageQuality,
                            options: ImageQualityOption.allCases.map { ($0, $0.label) }
                        )
                        Text(qualityDescription(currentPolicies.imageQuality))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 20)
                    }
                } page: { isTV, reveal in
                    VStack(spacing: 0) {
                        if settings.hapticsEnabled {
                            // Rebind the existing native switches when the preview crosses the midpoint.
                            primaryMaterialCard(isTV, reveal: reveal)
                                .transaction(value: isTV) {
                                    $0.animation = nil
                                    $0.disablesAnimations = true
                                }
                        } else {
                            primaryMaterialCard(isTV, reveal: reveal)
                                .id(isTV)
                        }
                        revealedMaterialRows(progress: reveal, active: isTV) {
                            seriesMaterialCards.padding(.top, 16)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { seriesExtrasHeight = $0 }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: !settings.hapticsEnabled)
                .frame(maxHeight: settings.hapticsEnabled ? nil : .infinity, alignment: .top)
                // Include the gaps between material cards in the outer pager's swipe area.
                .contentShape(.interaction, Rectangle())
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } header: {
                Text("素材设置")
            } footer: {
                artworkPolicyNote
            }
        }
    }

    private func primaryMaterialCard(_ isTV: Bool, reveal: CGFloat) -> some View {
        materialCard(isTV ? "剧素材" : "电影素材") {
            artworkOptions(isTv: isTV, reveal: reveal)
        }
    }

    private func revealedMaterialRows<Rows: View>(progress: CGFloat, active: Bool,
                                                   @ViewBuilder rows: () -> Rows) -> some View {
        MaterialPageLayout(progress: progress) {
            Color.clear.frame(height: 0)
            rows()
        }
        .clipped()
        .contentShape(.interaction, Rectangle())
        .allowsHitTesting(active && progress > 0)
        .accessibilityHidden(!active || progress < 1)
    }

    private var seriesMaterialCards: some View {
        VStack(spacing: 16) {
            materialCard("分季素材") {
                materialToggle("分季海报", isOn: policiesBinding.seasonPoster)
            }
            materialCard("分集素材") {
                materialToggle("分集 NFO", isOn: policiesBinding.episodeNfo)
                if currentPolicies.episodeNfo {
                    Divider()
                    nfoFieldsButton(isEpisode: true, isTv: true)
                }
                Divider()
                materialToggle("分集缩略图", isOn: policiesBinding.episodeThumb)
            }
        }
    }

    private func materialCard<Rows: View>(_ title: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, 20)
            VStack(alignment: .leading, spacing: 0, content: rows)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 18))
        }
    }

    private var artworkPolicyNote: some View {
        Text(currentPolicies.fullScrape
             ? "重新生成所选素材，同名旧文件先备份。"
             : "已有同名文件会保留，只补充缺失素材。")
    }

    @ViewBuilder
    private func artworkOptions(isTv: Bool, reveal: CGFloat) -> some View {
        let media = isTv ? policiesBinding.tv : policiesBinding.movie
        materialToggle(isTv ? "剧 NFO" : "电影 NFO", isOn: media.nfo)
        // Only this row varies in height when movie and series have different NFO settings.
        let movieHeight: CGFloat = currentPolicies.movie.nfo ? 1 : 0
        let seriesHeight: CGFloat = currentPolicies.tv.nfo ? 1 : 0
        let fraction = movieHeight + (seriesHeight - movieHeight) * reveal
        revealedMaterialRows(progress: fraction, active: media.wrappedValue.nfo) {
            VStack(spacing: 0) {
                Divider()
                nfoFieldsButton(isEpisode: false, isTv: isTv)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { basicFieldsHeight = $0 }
        }
        Divider()
        materialToggle("海报 · poster.jpg", isOn: media.poster)
        Divider()
        materialToggle("背景图 · fanart.jpg", isOn: media.fanart)
        Divider()
        materialToggle("Logo 图片 · clearlogo.png", isOn: media.logo)
    }

    private func materialToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .padding(.vertical, 8)
            .frame(minHeight: 52)
    }

    private func nfoFieldsButton(isEpisode: Bool, isTv: Bool) -> some View {
        Button {
            AppHaptics.navigationRowOpened()
            nfoSheetIsEpisode = isEpisode
            nfoSheetTitle = (isEpisode ? "集" : (isTv ? "剧" : "电影")) + " NFO 基础信息设置"
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(isEpisode ? "分集信息字段" : "基础信息字段")
                    Text(isEpisode ? selectedEpisodeFieldSummary : selectedBasicFieldSummary)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. 剧集策略（编号策略 + 同系列归并）

    @ViewBuilder
    private var episodeSections: some View {
        Section("季集处理（默认策略）") {
            ForEach(EpisodeStrategy.allCases, id: \.self) { option in
                let isSelected = currentPolicies.episodeStrategy == option.rawValue
                Button {
                    guard !isSelected else { return }
                    policiesBinding.wrappedValue.episodeStrategy = option.rawValue
                    AppHaptics.selectionChanged()
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(option.label)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(option.detailDescription)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? MMTheme.accent : .secondary)
                    }
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }
        }

        Section {
            Toggle("多版本分组", isOn: $settings.episodeVersionGrouping)
        } header: {
            Text("版本预览")
        } footer: {
            Text("开启后可按版本查看整季。关闭后，同一集的所有版本一起显示。")
        }

        Section {
            Toggle("合并同系列", isOn: policiesBinding.mergeSeries)
            if currentPolicies.mergeSeries {
                Toggle("归并电影合集", isOn: policiesBinding.mergeMovieSeries)
                Toggle("归并同剧多季", isOn: policiesBinding.mergeTvSeries)
            }
        } header: {
            Text("同系列归并")
        } footer: {
            Text("同系列电影可归并到合集目录，分散在各目录的同剧多季可归并到主剧目录并保留季号。")
        }
    }

    // MARK: - 辅助方法

    private func qualityDescription(_ q: ImageQualityOption) -> String {
        switch q {
        case .original: return "最高清晰度，占用较多空间与流量"
        case .standard: return "兼顾画质与速度（推荐默认）"
        case .compact: return "较小体积，加载更快"
        }
    }

    private var selectedBasicFieldSummary: String {
        let f = settings.nfoFields
        var names: [String] = []
        if f.title { names.append("标题") }
        if f.originalTitle { names.append("原名") }
        if f.year { names.append("年份") }
        if f.rating { names.append("评分") }
        if f.plot { names.append("简介") }
        if f.aired { names.append("首映日期") }
        if f.tmdbId { names.append("TMDB ID") }
        return names.isEmpty ? "未勾选字段" : names.joined(separator: " / ")
    }

    private var selectedEpisodeFieldSummary: String {
        let f = settings.nfoFields
        var names: [String] = []
        if f.title { names.append("单集标题") }
        if f.season { names.append("季号") }
        if f.episode { names.append("集号") }
        if f.aired { names.append("播出日期") }
        if f.plot { names.append("单集简介") }
        if f.rating { names.append("评分") }
        return names.isEmpty ? "未勾选字段" : names.joined(separator: " / ")
    }

    private func resetCategory(_ category: PolicyCategory) {
        let initial = DefaultPolicies()
        switch category {
        case .episode:
            settings.episodeVersionGrouping = true
            settings.policies.episodeStrategy = initial.episodeStrategy
            settings.policies.mergeSeries = initial.mergeSeries
            settings.policies.mergeMovieSeries = initial.mergeMovieSeries
            settings.policies.mergeTvSeries = initial.mergeTvSeries
        case .organize:
            settings.policies.organizeEnabled = initial.organizeEnabled
            settings.policies.renameFiles = initial.renameFiles
            settings.policies.renameFolders = initial.renameFolders
            settings.policies.seasonFolders = initial.seasonFolders
            settings.policies.movieNaming = .movieDefault()
            settings.policies.tvNaming = .tvDefault()
            settings.policies.adaptiveDirectory = false
            settings.policies.adaptiveTargetDirId = ""
            settings.policies.adaptiveTargetDirPath = ""
            settings.policies.adaptiveTargetAccountId = nil
            settings.policies.autoMoveConfirmedDuplicates = false
        case .scrape:
            settings.policies.scrapeEnabled = initial.scrapeEnabled
            settings.policies.fullScrape = initial.fullScrape
            settings.policies.imageQuality = initial.imageQuality
            settings.policies.movie = initial.movie
            settings.policies.tv = initial.tv
            settings.policies.seasonPoster = initial.seasonPoster
            settings.policies.episodeNfo = initial.episodeNfo
            settings.policies.episodeThumb = initial.episodeThumb
            settings.nfoFields = NfoFieldSelection()
        }
    }
}

struct FilmPolicyScreen: View {
    @Environment(\.dismiss) private var dismiss
    @State private var overrides: FilmOverride
    @State private var showRestoreConfirmation = false
    @State private var saveError: String?

    private let title: String
    private let isTv: Bool
    private let baseline: DefaultPolicies
    private let hasArtworkInventory: Bool
    private let save: (PolicyOverride?, PolicyOverride?) throws -> Void

    init(group: PlanGroup, snapshot: PlanPolicySnapshot, hasArtworkInventory: Bool,
         save: @escaping (PolicyOverride?, PolicyOverride?) throws -> Void) {
        self.title = group.title.isEmpty ? group.folderName : group.title
        self.isTv = group.kind == "tv"
        self.save = save
        self._overrides = State(initialValue: FilmOverride(group.policyOverride))
        self.baseline = snapshot.defaults
        self.hasArtworkInventory = hasArtworkInventory
    }

    private var effective: DefaultPolicies { baseline.applying(overrides.policy) }

    private var policies: Binding<DefaultPolicies> {
        Binding(
            get: { effective },
            set: { updated in
                var edited = overrides
                edited.updateAssets(updated, baseline: baseline, isTv: isTv)
                apply(edited)
            }
        )
    }

    private var media: Binding<MediaDefaults> { isTv ? policies.tv : policies.movie }

    var body: some View {
        Form {
            Section {
                Toggle("仅重命名", isOn: Binding(
                    get: { overrides.renameOnly },
                    set: { enabled in
                        var edited = overrides
                        edited.renameOnly = enabled
                        apply(edited)
                    }
                ))
            } header: {
                if !title.isEmpty { Text(title) }
            } footer: {
                Text("只执行勾选的文件和目录改名。移动、建目录、素材写入和清理会停用。")
            }

            if !overrides.renameOnly {
                Section {
                    Toggle("刮削素材", isOn: policies.scrapeEnabled)
                } footer: {
                    Text("关闭后停止写入 NFO 和下载图片，仍可按计划整理和归档。")
                }
            }

            if !overrides.renameOnly && effective.scrapeEnabled {
                Section {
                    SettingSegments("素材写入", selection: policies.fullScrape, values: [false, true]) { $0 ? "完整刮削" : "只补缺失" }
                    .accessibilityLabel("作品素材写入模式")
                    Toggle("NFO", isOn: media.nfo)
                    Toggle("海报", isOn: media.poster)
                    Toggle("背景图", isOn: media.fanart)
                    Toggle("透明 Logo", isOn: media.logo)
                } header: {
                    Text("作品素材")
                } footer: {
                    Text(effective.fullScrape ? "执行时重新写入已勾选的素材，同名旧文件先备份。" : "跳过扫描时已发现的素材，执行时再次检查同名文件。")
                    if !hasArtworkInventory {
                        Text("当前清单仅包含原计划生成的素材项。重新扫描可更新素材清单。")
                    }
                }
                if isTv {
                    Section("季与分集素材") {
                        Toggle("季海报", isOn: policies.seasonPoster)
                        Toggle("单集 NFO", isOn: policies.episodeNfo)
                        Toggle("单集缩略图", isOn: policies.episodeThumb)
                    }
                }
            }

            if overrides.policy != nil {
                Section {
                    if overrides.legacyOverride != nil {
                        Label("含旧版自定义", systemImage: "slider.horizontal.3")
                            .foregroundStyle(.secondary)
                    }
                    Button("恢复本计划默认", role: .destructive) {
                        showRestoreConfirmation = true
                    }
                }
            }
        }
        .softTopScrollEdge()
        .navigationTitle("作品设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
        .confirmationDialog("恢复本计划默认", isPresented: $showRestoreConfirmation, titleVisibility: .visible) {
            Button("恢复默认", role: .destructive) {
                apply(FilmOverride())
            }
        } message: {
            Text("此作品将使用计划保存的命名和刮削规则。已确认的识别与剧集组会保留。")
        }
        .alert("作品设置未保存", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    private func apply(_ updated: FilmOverride) {
        guard updated != overrides else { return }
        do {
            try save(updated.policy, overrides.policy)
            overrides = updated
        } catch {
            saveError = error.localizedDescription
        }
    }
}

extension PlanGroup {
    var filmPolicyBadge: String? {
        let override = FilmOverride(policyOverride)
        if override.renameOnly { return "仅重命名" }
        if override.legacyOverride != nil { return "含旧版自定义" }
        return override.policy == nil ? nil : "已自定义"
    }
}

/// 本地海报旁显示原名称和按当前规则生成的名称。
private struct NamingPreviewShowcaseCard: View {
    let categoryLabel: String
    let posterAsset: String
    let before: String
    let after: String
    let isFolder: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Spacer()
                Text(categoryLabel)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color(red: 0.08, green: 0.09, blue: 0.11))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(red: 0.60, green: 0.63, blue: 0.69))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            HStack(alignment: .center, spacing: 12) {
                Image(posterAsset)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 8) {
                    nameRow(before, renamed: false)
                    nameRow(after, renamed: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .background(Color(red: 0.12, green: 0.14, blue: 0.18))
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    private func nameRow(_ name: String, renamed: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: isFolder ? "folder.fill" : "doc.fill")
            Text(verbatim: name)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption.weight(renamed ? .medium : .regular))
        .foregroundStyle(renamed ? Color(red: 1.0, green: 0.55, blue: 0.22)
                                 : Color(red: 0.79, green: 0.80, blue: 0.83))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(renamed ? Text("命名结果") : Text("原名称"))
        .accessibilityValue(Text(verbatim: name))
    }
}

/// Standalone entry point for callers presenting the shared cloud directory picker.
public struct LibraryDestinationSheet: View {
    public let accountId: String
    public let sourceId: String?
    public let onChoose: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    public init(accountId: String, sourceId: String? = nil, onChoose: @escaping (String, String) -> Void) {
        self.accountId = accountId
        self.sourceId = sourceId
        self.onChoose = onChoose
    }

    public var body: some View {
        if let account = AccountStore.shared.get(id: accountId) {
            let picker = ArchiveDirectorySelection(sourceId: sourceId) { onChoose($0.folderId, $0.displayPath) }
            CloudFolderNavigation(request: .init(account: account, favorite: nil, archiveSelection: picker,
                                                  onFavoritesChanged: {})) { dismiss() }
        } else {
            ContentUnavailableView {
                Label("找不到对应的云盘账号", systemImage: "folder")
            } description: {
                Text("请返回整理策略，重新选择网盘账号。")
            } actions: {
                Button("关闭") { dismiss() }
            }
        }
    }
}

/// 1:1 复刻自 Android `NfoFieldsSheet.kt`：NFO 基础信息字段两列实时勾选弹窗（即时写回 `AppSettings.shared.nfoFields`）。
public struct NfoFieldsSheet: View {
    public let title: String
    public let isEpisode: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var settings = AppSettings.shared

    public init(title: String, isEpisode: Bool = false) {
        self.title = title
        self.isEpisode = isEpisode
    }

    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    public var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    if isEpisode {
                        fieldCard("单集标题", isOn: $settings.nfoFields.title)
                        fieldCard("季号", isOn: $settings.nfoFields.season)
                        fieldCard("集号", isOn: $settings.nfoFields.episode)
                        fieldCard("播出日期", isOn: $settings.nfoFields.aired)
                        fieldCard("单集简介", isOn: $settings.nfoFields.plot)
                        fieldCard("评分", isOn: $settings.nfoFields.rating)
                    } else {
                        fieldCard("标题", isOn: $settings.nfoFields.title)
                        fieldCard("原名", isOn: $settings.nfoFields.originalTitle)
                        fieldCard("年份", isOn: $settings.nfoFields.year)
                        fieldCard("评分", isOn: $settings.nfoFields.rating)
                        fieldCard("简介", isOn: $settings.nfoFields.plot)
                        fieldCard("首映日期", isOn: $settings.nfoFields.aired)
                        fieldCard("TMDB ID", isOn: $settings.nfoFields.tmdbId)
                    }
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .softTopScrollEdge()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    @ViewBuilder
    private func fieldCard(_ label: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn.wrappedValue ? MMTheme.accent : .secondary)
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .background(Color(uiColor: .systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}

/// Observe the midpoint selection in the dependent form sections, outside the preview row.
private struct NamingPreferenceSections<Sections: View>: View {
    @Binding var isTV: Bool
    @ViewBuilder let sections: (Bool) -> Sections

    var body: some View { sections(isTV) }
}

/// Shares segment tracking and gesture routing between naming previews and material cards.
private struct PolicyMediaPager<Header: View, Page: View>: View {
    @Binding var isTV: Bool
    let tvFirst: Bool
    let materialHeightDelta: CGFloat
    let namingPreferences: Binding<Bool>?
    @ViewBuilder let header: () -> Header
    @ViewBuilder let page: (Bool, CGFloat) -> Page
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var card
    @State private var trackFrame = CGRect.zero
    @State private var movement = MediaPageMovement()
    @State private var materialReveal = MediaPageMovement()
    @State private var materialScroll = MaterialScrollAnchor()
    @State private var pressedIndex: Int?
    @State private var dragOrigin: Bool?
    @State private var heldThumb: CGFloat?

    init(isTV: Binding<Bool>, tvFirst: Bool, materialHeightDelta: CGFloat = 0, namingPreferences: Binding<Bool>? = nil, @ViewBuilder header: @escaping () -> Header,
         @ViewBuilder page: @escaping (Bool, CGFloat) -> Page) {
        _isTV = isTV
        self.tvFirst = tvFirst
        self.materialHeightDelta = materialHeightDelta
        self.namingPreferences = namingPreferences
        self.header = header
        self.page = page
    }

    init(isTV: Binding<Bool>, tvFirst: Bool, namingPreferences: Binding<Bool>, @ViewBuilder page: @escaping (Bool) -> Page) where Header == EmptyView {
        self.init(isTV: isTV, tvFirst: tvFirst, namingPreferences: namingPreferences, header: { EmptyView() }) { tv, _ in page(tv) }
    }

    private var hasMaterialCards: Bool { Header.self != EmptyView.self }

    private var pageOrder: [Bool] { [tvFirst, !tvFirst] }
    private func index(for tv: Bool) -> CGFloat { tv == tvFirst ? 0 : 1 }
    private func tv(at position: CGFloat) -> Bool { position < 0.5 ? tvFirst : !tvFirst }
    private var progress: CGFloat { movement.position ?? index(for: isTV) }

    var body: some View {
        VStack(spacing: hasMaterialCards ? 16 : 12) {
            if hasMaterialCards {
                VStack(alignment: .leading, spacing: 10) {
                    header()
                    Divider().padding(.horizontal, 20)
                    typeControl(at: progress).padding(.horizontal, 20)
                }
                .padding(.vertical, 12)
                .fixedSize(horizontal: false, vertical: !usesNativeControl)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 18))

                if usesNativeControl {
                    page(tv(at: progress), tvFirst ? 1 - progress : progress)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(movement.position == nil)
                        .accessibilityHidden(tv(at: progress) != isTV)
                } else {
                    page(isTV, materialReveal.position ?? (isTV ? 1 : 0))
                        .background { MaterialScrollMarker(anchor: materialScroll) }
                }
            } else {
                trackedControl(at: heldThumb ?? progress)
                Divider()
                previewPages(at: progress)
            }
        }
        .padding(.horizontal, hasMaterialCards ? 0 : 16)
        .padding(.vertical, hasMaterialCards ? 0 : 12)
        .coordinateSpace(name: card)
        .onChange(of: usesNativeControl) { _, _ in resetInteraction() }
        .onDisappear { resetInteraction() }
        .background {
            if !hasMaterialCards {
                PolicyMediaCardPan(trackFrame: trackFrame, rtl: direction == .rightToLeft, visiblePosition: { progress }) { position, state in
                    switch state {
                    case .began, .changed:
                        track(position, fromCard: true)
                    case .ended:
                        settle(onTV: tv(at: position), fromCard: true)
                    case .cancelled, .failed:
                        applySelection(dragOrigin ?? isTV)
                    default:
                        break
                    }
                }
            }
        }
    }

    private func resetInteraction() {
        pressedIndex = nil
        heldThumb = nil
        movement.reset()
        materialReveal.reset()
        materialScroll.cancel()
        dragOrigin = nil
        if let namingPreferences, namingPreferences.wrappedValue != isTV {
            namingPreferences.wrappedValue = isTV
        }
    }

    private func trackedControl(at position: CGFloat) -> some View {
        typeControl(at: position)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(card)) } action: { trackFrame = $0 }
    }

    private func previewPages(at position: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(pageOrder, id: \.self) { tv in
                let distance = (index(for: tv) - position) * (direction == .rightToLeft ? -1 : 1)
                VStack(spacing: 0) { page(tv, tv ? 1 : 0) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(PreviewPageOffset(distance: reduceMotion ? 0 : distance))
                    .opacity(reduceMotion ? Double(1 - abs(distance)) : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(tv != isTV)
            }
        }
        .clipped()
        .contentShape(Rectangle())
    }

    private var usesNativeControl: Bool { AppSettings.shared.hapticsEnabled }

    @ViewBuilder private func typeControl(at position: CGFloat) -> some View {
        if usesNativeControl {
            NativeSegments(label: "媒体类型", selection: Binding(get: { heldThumb.map { tv(at: $0) } ?? isTV }, set: { value in
                if dragOrigin != nil && heldThumb == nil {
                    // Keep the interactive preview until the native pan ends, whichever callback arrives first.
                    isTV = value
                    showNamingPreferences(for: value)
                } else {
                    applySelection(value)
                }
            }), values: pageOrder,
                           dragPreview: .init(position: progress, move: { track($0) },
                                              finish: { applySelection(isTV) })) { $0 ? "剧集" : "电影" }
        } else {
            HStack(spacing: 0) {
                ForEach(pageOrder, id: \.self) { tv in
                    Button {
                        tapSegment(tv)
                    } label: {
                        Text(tv ? "剧集" : "电影")
                            .modifier(SegmentLabelWeight(position: position, index: Int(index(for: tv)), pressedIndex: pressedIndex))
                            .lineLimit(1).minimumScaleFactor(0.75)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(tv == isTV ? .isSelected : [])
                }
            }
            .background {
                QuietSegmentIndicator(progress: position, count: 2, rtl: direction == .rightToLeft)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            .overlay {
                QuietTrackInput(count: 2, thumbPosition: { progress },
                                press: { pressedIndex = $0 }, tap: { tapSegment(pageOrder[$0]) }, move: { track($0) },
                                end: { settle(onTV: tv(at: $0)) }, cancel: { applySelection(dragOrigin ?? isTV) })
                    .accessibilityHidden(true)
                    .onDisappear { pressedIndex = nil }
            }
        }
    }

    private func track(_ position: CGFloat, fromCard: Bool = false) {
        let next = min(1, max(0, position))
        guard dragOrigin == nil || movement.position != next else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if fromCard && !hasMaterialCards && AppSettings.shared.hapticsEnabled && !reduceMotion {
                if heldThumb == nil { heldThumb = index(for: isTV) }
            } else {
                heldThumb = nil
            }
            if dragOrigin == nil { dragOrigin = isTV }
            movement.track(next)
        }
        // Give the Form its own insertion/removal transaction when the dominant page changes.
        showNamingPreferences(for: tv(at: next))
    }

    private func showNamingPreferences(for tv: Bool) {
        guard let namingPreferences, namingPreferences.wrappedValue != tv else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) {
            namingPreferences.wrappedValue = tv
        }
    }

    private func tapSegment(_ tv: Bool) {
        guard tv != isTV else { return }
        AppHaptics.segmentChanged()
        finishSelection(onTV: tv, timing: .segmentTap)
    }

    private func settle(onTV tv: Bool, fromCard: Bool = false) {
        if tv != (dragOrigin ?? isTV) { AppHaptics.segmentChanged() }
        guard fromCard, heldThumb != nil, !reduceMotion, AppSettings.shared.hapticsEnabled else {
            applySelection(tv)
            return
        }

        finishSelection(onTV: tv) {
            withAnimation(.smooth(duration: 0.20)) { heldThumb = nil }
        }
    }

    private func applySelection(_ tv: Bool) {
        heldThumb = nil
        finishSelection(onTV: tv)
    }

    private func finishSelection(onTV tv: Bool, timing: MediaPageMovement.Timing = .snap, completion: (() -> Void)? = nil) {
        let start = progress
        dragOrigin = nil
        if hasMaterialCards && !usesNativeControl && isTV != tv {
            let from = materialReveal.position ?? (isTV ? 1 : 0)
            let followCollapse = materialScroll.begin(removingHeight: tv ? 0 : from * materialHeightDelta)
            materialReveal.settle(from: from, to: tv ? 1 : 0, animated: !reduceMotion, timing: .materialCards,
                                  onFrame: followCollapse ? { remaining in
                                      materialScroll.advanceCollapse(1 - remaining / from)
                                  } : nil) {
                materialScroll.finish()
            }
        }
        isTV = tv
        movement.settle(from: start, to: index(for: tv), animated: !reduceMotion, timing: timing, completion: completion)
        showNamingPreferences(for: tv)
    }
}

/// The Form may replace the animation transaction when the preference rows change.
/// Keep a single displayed fraction for the thumb and both preview cards through release.
@MainActor
@Observable
final class MediaPageMovement {
    private(set) var position: CGFloat?
    @ObservationIgnored private var link: CADisplayLink?
    enum Timing {
        case segmentTap, snap, materialCards, tabPage

        var duration: CFTimeInterval {
            switch self {
            case .segmentTap: return QuietSegmentMotion.tapSpring.settlingDuration
            case .snap: return 0.28
            case .materialCards: return 0.44
            case .tabPage: return TabPageMotion.duration
            }
        }

        func fraction(after elapsed: CFTimeInterval) -> CGFloat {
            switch self {
            case .segmentTap:
                return QuietSegmentMotion.tapSpring.value(target: CGFloat(1), time: elapsed)
            case .snap:
                let remaining = 1 - CGFloat(elapsed / duration)
                return 1 - remaining * remaining * remaining
            case .materialCards:
                let t = CGFloat(elapsed / duration)
                return t * t * (3 - 2 * t)
            case .tabPage:
                return TabPageMotion.springFraction(after: elapsed)
            }
        }
    }

    @ObservationIgnored private var timing: Timing = .snap
    @ObservationIgnored private var startTime: CFTimeInterval?
    @ObservationIgnored private var start: CGFloat = 0
    @ObservationIgnored private var target: CGFloat = 0
    @ObservationIgnored private var onFrame: ((CGFloat) -> Void)?
    @ObservationIgnored private var completion: (() -> Void)?

    func track(_ value: CGFloat) {
        stop()
        position = value
    }

    func settle(from value: CGFloat, to target: CGFloat, animated: Bool, timing: Timing = .snap, onFrame: ((CGFloat) -> Void)? = nil, completion: (() -> Void)?) {
        stop()
        guard animated, abs(value - target) > 0.001 else {
            position = nil
            completion?()
            return
        }
        position = value
        start = value
        self.target = target
        self.onFrame = onFrame
        self.timing = timing
        self.completion = completion
        // Material layout can occupy the tap frame. Start the spring on its first displayed frame.
        startTime = timing == .segmentTap || onFrame != nil ? nil : CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(advance(_:)))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func advance(_ link: CADisplayLink) {
        if #available(iOS 18.0, *), timing == .materialCards, onFrame != nil {
            // The card height and the reading position already follow the same frame.
            var transaction = Transaction()
            transaction.scrollContentOffsetAdjustmentBehavior = .disabled
            withTransaction(transaction) { advanceFrame(link) }
        } else {
            advanceFrame(link)
        }
    }

    private func advanceFrame(_ link: CADisplayLink) {
        let origin = startTime ?? link.timestamp
        startTime = origin
        let elapsed = max(0, link.targetTimestamp - origin)
        if elapsed >= timing.duration {
            let finished = completion
            reset()
            finished?()
        } else {
            let next = start + (target - start) * timing.fraction(after: elapsed)
            position = next
            onFrame?(next)
        }
    }

    func reset() {
        stop()
        position = nil
    }

    private func stop() {
        link?.invalidate()
        link = nil
        onFrame = nil
        completion = nil
    }
}

/// Preserve the Form's reading position while its material row changes height.
/// UIKit may otherwise anchor the reset row below it during a self-sizing pass.
@MainActor
private final class MaterialScrollAnchor {
    weak var marker: UIView?
    private weak var scroll: UIScrollView?
    private var observation: NSKeyValueObservation?
    private var referenceY: CGFloat = 0
    private var collapseTravel: CGFloat = 0
    private var generation = 0

    /// Only the part of the current offset outside the movie page needs to move.
    func begin(removingHeight: CGFloat) -> Bool {
        cancel()
        var ancestor = marker?.superview
        while let view = ancestor {
            if let form = view as? UIScrollView, form is UICollectionView || form is UITableView {
                guard !form.isDragging, !form.isDecelerating else { return false }
                scroll = form
                referenceY = form.contentOffset.y
                let top = -form.adjustedContentInset.top
                let bottom = form.contentSize.height + form.adjustedContentInset.bottom - form.bounds.height
                if removingHeight > 0 {
                    collapseTravel = max(0, referenceY - max(top, bottom - removingHeight))
                    if collapseTravel > 0.5 { return true }
                }

                let current = generation
                observation = form.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                    DispatchQueue.main.async {
                        guard let self, self.generation == current else { return }
                        self.restoreOffset()
                    }
                }
                return false
            }
            ancestor = view.superview
        }
        return false
    }

    func advanceCollapse(_ fraction: CGFloat) {
        restoreOffset(travel: collapseTravel * min(1, max(0, fraction)))
    }

    func finish() {
        guard scroll != nil else { return }
        let current = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == current else { return }
            self.scroll?.layoutIfNeeded()
            self.restoreOffset(travel: self.collapseTravel)
            self.cancel()
        }
    }

    private func restoreOffset(travel: CGFloat = 0) {
        guard let scroll else { return }
        guard !scroll.isDragging, !scroll.isDecelerating else {
            cancel()
            return
        }
        let top = -scroll.adjustedContentInset.top
        let bottom = max(top, scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        let y = min(max(top, referenceY - travel), bottom)
        if abs(y - scroll.contentOffset.y) > 0.5 {
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
        }
    }

    func cancel() {
        generation += 1
        collapseTravel = 0
        observation?.invalidate()
        observation = nil
        scroll = nil
    }
}

private struct MaterialScrollMarker: UIViewRepresentable {
    let anchor: MaterialScrollAnchor

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        anchor.marker = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

/// Interpolate a page fraction using the preview's actual laid-out width.
private struct PreviewPageOffset: GeometryEffect {
    var distance: CGFloat
    var animatableData: CGFloat {
        get { distance }
        set { distance = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: distance * size.width, y: 0))
    }
}

/// Size the form row from both pages at the current width. Keep their top edges
/// aligned as the season and episode cards enter or leave the available space.
private struct MaterialPageLayout: Layout {
    let progress: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let first = subviews.first, let last = subviews.last else { return .zero }
        let pageProposal = ProposedViewSize(width: proposal.width, height: nil)
        let firstSize = first.sizeThatFits(pageProposal)
        let lastSize = last.sizeThatFits(pageProposal)
        let fraction = min(1, max(0, progress))
        return CGSize(width: proposal.width ?? max(firstSize.width, lastSize.width),
                      height: firstSize.height + (lastSize.height - firstSize.height) * fraction)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for page in subviews {
            page.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                       proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }
}

/// The form gets vertical pans. Its ancestor policy pager waits for a horizontal
/// pan that began inside this card, including an outward swipe on the end page.
private struct PolicyMediaCardPan: UIViewRepresentable {
    typealias Handler = (CGFloat, UIGestureRecognizer.State) -> Void
    let trackFrame: CGRect
    let rtl: Bool
    let visiblePosition: () -> CGFloat
    let update: Handler

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) { marker.input = self }
    static func dismantleUIView(_ marker: Marker, coordinator: ()) { marker.detach() }

    final class Marker: UIView, UIGestureRecognizerDelegate {
        var input: PolicyMediaCardPan?
        private var startX: CGFloat = 0
        private var startProgress: CGFloat = 0
        private var progressPerPoint: CGFloat = 0
        private lazy var pan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(moved(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            return pan
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    scroll.addGestureRecognizer(pan)
                    return
                }
                ancestor = view.superview
            }
        }

        func detach() { pan.view?.removeGestureRecognizer(pan) }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard pan.numberOfTouches == 0, let input, let window else { return false }
            let point = touch.location(in: self)
            let frame = input.trackFrame
            guard bounds.contains(point), frame.width > 0 else { return false }
            // The control owns both native and quiet track drags. This recognizer owns the card.
            guard !frame.contains(point) else { return false }
            var hit = touch.view
            while let view = hit {
                if view is UISegmentedControl { return false }
                hit = view.superview
            }
            startX = touch.location(in: window).x
            progressPerPoint = (input.rtl ? 1 : -1) / frame.width
            return true
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            let v = pan.velocity(in: self)
            guard abs(v.x) > abs(v.y), let input else { return false }
            startProgress = input.visiblePosition()
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer else { return false }
            return isDescendant(of: scroll)
        }

        @objc private func moved(_ sender: UIPanGestureRecognizer) {
            guard let window else { return }
            let travel = sender.location(in: window).x - startX
            var position = startProgress + travel * progressPerPoint
            if sender.state == .ended {
                let velocity = sender.velocity(in: window).x
                if abs(velocity) >= 350 {
                    position += min(0.25, max(-0.25, velocity * 0.12 * progressPerPoint))
                }
            }
            input?.update(position, sender.state)
        }
    }
}
