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
    @ReduceDecorativeMotion private var reduceMotion
    @State private var categoryMotion = PageMotion()
    @State private var category: PolicyCategory
    @State private var organizeIsTv: Bool = false
    @State private var namingPreferencesAreTV = false
    @State private var fileNamingExpanded = true
    @State private var folderNamingExpanded = true
    @State private var scrapeIsTv: Bool = true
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
            NativeSegments(label: "策略类别", selection: $category, values: PolicyCategory.allCases) { $0.title }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)

            GeometryReader { geometry in
                InlineSegmentedPager(pages: PolicyCategory.allCases, selection: $category,
                    initialHeight: geometry.size.height, motion: categoryMotion, fixedHeight: geometry.size.height) { page in
                    Form {
                        switch page {
                        case .organize: organizeSections
                        case .scrape: scrapeSections
                        case .episode: episodeSections
                        }
                        Section {
                            ConfirmedButton("恢复本页默认值", message: "仅重置「\(page.title)」，保留其他策略。") {
                                resetCategory(page)
                            }
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                    .scrollContentBackground(.hidden)
                    // Form owns the row insertions and moves the footer and reset button with them.
                    .animation(reduceMotion ? nil : .smooth(duration: 0.28),
                               value: page == .organize ? namingRowVisibility : [])
                }
            }
        }
        .background(ScanInk.background.ignoresSafeArea())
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
            Text("动画电影使用电影命名规则，综艺和动画剧集使用剧集命名规则。")
            Text("关闭季目录时，依赖该目录的移动和素材操作也会关闭。")
        }

        Section("实时命名预览") {
            PolicyMediaPager(isTV: $organizeIsTv, tvFirst: true, namingPreferences: $namingPreferencesAreTV) { isTv in
                NamingExamples(isTv: isTv, prefs: isTv ? currentPolicies.tvNaming : currentPolicies.movieNaming,
                               renameFolders: currentPolicies.renameFolders, renameFiles: currentPolicies.renameFiles)
                    .equatable()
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
                        openCloudDirectory(.init(account: account, favorite: nil, archiveSelection: picker))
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
                    ConfirmedButton("清除归档目录设置", message: "只清除当前账号的归档设置，云端文件保留。") {
                        settings.setArchiveTarget(nil, for: account.id)
                    }
                }
            } header: {
                Text("目标媒体库归档（按账号）")
            } footer: {
                Text("每个账号使用自己的归档目录。新作品按电影、剧集、综艺或动漫归档，动画电影归入电影目录。可在云盘页勾选文件夹，再点顶部的「归档目录」设置。")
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
            NamingPreferenceCard(title: isTV ? "剧集文件名偏好" : "电影文件名偏好",
                                 isExpanded: $fileNamingExpanded) {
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
            NamingPreferenceCard(title: isTV ? "剧集文件夹命名偏好" : "电影文件夹命名偏好",
                                 isExpanded: $folderNamingExpanded) {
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
                SettingSegments("刮削模式", selection: policiesBinding.fullScrape, values: [false, true]) { $0 ? "完整刮削" : "只刮削缺失文件" }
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
                PolicyMediaPager(isTV: $scrapeIsTv, tvFirst: true) {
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
                        Divider().padding(.horizontal, 20).padding(.vertical, 8)
                        Toggle("预加载海报", isOn: $settings.preloadArtwork)
                            .padding(.horizontal, 20)
                        Text("扫描后按所选清晰度缓存海报等已启用的图片，打开详情更快。会占用流量和存储空间，扫描或执行任务时暂停。")
                            .padding(.top, 6)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 20)
                    }
                } page: { isTV, reveal in
                    VStack(spacing: 0) {
                        // Rebind the existing native switches when the preview crosses the midpoint.
                        primaryMaterialCard(isTV, reveal: reveal)
                            .transaction(value: isTV) {
                                $0.animation = nil
                                $0.disablesAnimations = true
                            }
                        revealedMaterialRows(progress: reveal, active: isTV) {
                            seriesMaterialCards.padding(.top, 16)
                        }
                    }
                }
                // Include the gaps between material cards in the outer pager's swipe area.
                .contentShape(.interaction, Rectangle())
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } header: {
                Text("素材设置")
            } footer: {
                Text("动画电影使用电影素材设置，综艺和动画剧集使用剧、季、集素材设置。")
                artworkPolicyNote
            }
        }
    }

    private func primaryMaterialCard(_ isTV: Bool, reveal: PolicyPosition) -> some View {
        materialCard(isTV ? "剧素材" : "电影素材") {
            artworkOptions(isTv: isTV, reveal: reveal)
        }
    }

    private func revealedMaterialRows<Rows: View>(progress: PolicyPosition, active: Bool,
                                                   movie: CGFloat = 0, tv: CGFloat = 1,
                                                   @ViewBuilder rows: () -> Rows) -> some View {
        rows().modifier(MaterialReveal(position: progress, active: active, movie: movie, tv: tv))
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
    private func artworkOptions(isTv: Bool, reveal: PolicyPosition) -> some View {
        let media = isTv ? policiesBinding.tv : policiesBinding.movie
        materialToggle(isTv ? "剧 NFO" : "电影 NFO", isOn: media.nfo)
        // Only this row varies in height when movie and series have different NFO settings.
        let movieHeight: CGFloat = currentPolicies.movie.nfo ? 1 : 0
        let seriesHeight: CGFloat = currentPolicies.tv.nfo ? 1 : 0
        revealedMaterialRows(progress: reveal, active: media.wrappedValue.nfo, movie: movieHeight, tv: seriesHeight) {
            VStack(spacing: 0) {
                Divider()
                nfoFieldsButton(isEpisode: false, isTv: isTv)
            }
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
        Section {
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
                        SelectionCircleMark(selected: isSelected)
                    }
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("季集处理（默认策略）")
        } footer: {
            Text("适用于剧集和动画剧集。综艺默认保留核对后的季集号，可在作品详情中单独切换策略。")
        }

        Section {
            Toggle("文件互补", isOn: policiesBinding.episodeFileComplement)
            Toggle("多余文件移入保留区", isOn: .constant(true))
                .disabled(true)
        } header: {
            Text("版本管理")
        } footer: {
            Text("散集能补齐一季时合为一版。完整版本和其他文件夹中未参与互补的版本独立保留。供片文件夹中多出的重叠集和归并后腾空的目录经核验后移入保留区，可恢复。")
        }

        Section {
            Toggle("归并电影合集", isOn: mergeBinding(\.mergeMovieSeries))
            Toggle("归并同剧目录", isOn: mergeBinding(\.mergeTvSeries))
        } header: {
            Text("同系列归并")
        } footer: {
            Text("开启电影归并后，同系列电影合为一张卡，各部先在原处整理，再归入首部所在目录下的合集文件夹。设置归档目录后，整套合集一起归档。关闭后，各部独立显示、整理和归档。\n开启剧集归并后，同一剧集的各季合为一张卡，统一整理到归档目录。未设置归档目录时，优先归并到第一季所在的作品目录。关闭后，各季独立显示和整理。同一目录按季集策略或 TMDB 剧集组的目标季分卡。更改后请重新扫描。")
        }
    }

    private func mergeBinding(_ key: WritableKeyPath<DefaultPolicies, Bool>) -> Binding<Bool> {
        Binding(get: { currentPolicies.mergeSeries && currentPolicies[keyPath: key] }, set: { value in
            var policies = currentPolicies
            if !policies.mergeSeries { policies.seriesMergeMode = .off }
            policies[keyPath: key] = value
            policies.mergeSeries = policies.mergeMovieSeries || policies.mergeTvSeries
            settings.policies = policies
        })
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
            var policies = settings.policies
            policies.episodeFileComplement = initial.episodeFileComplement
            policies.episodeStrategy = initial.episodeStrategy
            policies.seriesMergeMode = initial.seriesMergeMode
            settings.policies = policies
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
            settings.preloadArtwork = false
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
                    ConfirmedButton("恢复本计划默认", message: "此作品将使用计划保存的命名和刮削规则。已确认的识别与剧集组会保留。") {
                        apply(FilmOverride())
                    }
                }
            }
        }
        .softTopScrollEdge()
        .secondaryPageBackground()
        .navigationTitle("作品设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            PageToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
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

/// 文件名解析只依赖对应媒体的命名选项，与横滑位置和其他设置无关。
private struct NamingExamples: View, Equatable {
    let isTv: Bool
    let prefs: MediaNamingPrefs
    let renameFolders: Bool
    let renameFiles: Bool

    var body: some View {
        let posterAsset = isTv ? "NamingPreviewFirstFrost" : "NamingPreviewWanderingEarth"
        VStack(spacing: 12) {
            NamingPreviewShowcaseCard(
                categoryLabel: (isTv ? "剧集" : "电影") + "文件夹命名示例",
                posterAsset: posterAsset,
                before: prefs.previewFolder(isTv: isTv, renameFolders: false),
                after: prefs.previewFolder(isTv: isTv, renameFolders: renameFolders),
                isFolder: true
            )
            NamingPreviewShowcaseCard(
                categoryLabel: (isTv ? "剧集" : "电影") + "文件命名示例",
                posterAsset: posterAsset,
                before: prefs.previewFile(isTv: isTv, renameFiles: false),
                after: prefs.previewFile(isTv: isTv, renameFiles: renameFiles, fullFileSeparator: true),
                isFolder: false
            )
        }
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
            CloudFolderNavigation(request: .init(account: account, favorite: nil, archiveSelection: picker)) { dismiss() }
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
            AppHaptics.selectionChanged()
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 8) {
                SelectionCircleMark(selected: isOn.wrappedValue)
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
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }
}

/// Observe the midpoint selection in the dependent form sections, outside the preview row.
private struct NamingPreferenceSections<Sections: View>: View {
    @Binding var isTV: Bool
    @ViewBuilder let sections: (Bool) -> Sections

    var body: some View { sections(isTV) }
}

private struct NamingPreferenceCard<Content: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content
    @ReduceDecorativeMotion private var reduceMotion

    var body: some View {
        Section {
            Button {
                AppHaptics.selectionChanged()
                if reduceMotion {
                    withoutViewAnimation { isExpanded.toggle() }
                } else {
                    withAnimation(.smooth(duration: 0.28)) { isExpanded.toggle() }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(title).foregroundStyle(.primary)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(isExpanded ? "已展开" : "已收起")

            if isExpanded { content() }
        }
    }
}

/// Shares segment tracking and gesture routing between naming previews and material cards.
private struct PolicyMediaPager<Header: View, Page: View>: View {
    @Binding var isTV: Bool
    let tvFirst: Bool
    let namingPreferences: Binding<Bool>?
    @ViewBuilder let header: () -> Header
    @ViewBuilder let page: (Bool, PolicyPosition) -> Page
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var movement = MediaPageMovement()
    @State private var dragOrigin: Bool?
    @State private var heldThumb: CGFloat?
    @State private var movingTV: Bool?

    init(isTV: Binding<Bool>, tvFirst: Bool, namingPreferences: Binding<Bool>? = nil, @ViewBuilder header: @escaping () -> Header,
         @ViewBuilder page: @escaping (Bool, PolicyPosition) -> Page) {
        _isTV = isTV
        self.tvFirst = tvFirst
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
                    typeControl.padding(.horizontal, 20)
                }
                .padding(.vertical, 12)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 18))

                page(movingTV ?? isTV, position)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .allowsHitTesting(movingTV == nil)
                    .accessibilityHidden((movingTV ?? isTV) != isTV)
            } else {
                typeControl
                Divider()
                previewPages
                    .background {
                        // Only the examples own card paging. A drag starting on the
                        // segmented control stays there even if it crosses the divider.
                        TwoPagePan(area: .card, position: { progress }, move: trackPreview) { target in
                            if let target { settlePreview(onTV: tv(at: CGFloat(target))) }
                            else { applySelection(dragOrigin ?? isTV) }
                        }
                    }
            }
        }
        .padding(.horizontal, hasMaterialCards ? 0 : 16)
        .padding(.vertical, hasMaterialCards ? 0 : 12)
        .onDisappear { resetInteraction() }
    }

    private func resetInteraction() {
        heldThumb = nil
        movement.reset()
        movingTV = nil
        dragOrigin = nil
        if let namingPreferences, namingPreferences.wrappedValue != isTV {
            namingPreferences.wrappedValue = isTV
        }
    }

    private var position: PolicyPosition {
        PolicyPosition(movement: movement, resting: index(for: isTV), tvFirst: tvFirst)
    }

    private var previewPages: some View {
        ZStack(alignment: .topLeading) {
            ForEach(pageOrder, id: \.self) { tv in
                VStack(spacing: 0) { page(tv, position) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(NamingPagePosition(position: position, index: index(for: tv)))
                    .allowsHitTesting(false)
                    .accessibilityHidden(tv != isTV)
            }
        }
        .clipped()
        .contentShape(Rectangle())
    }

    private var typeControl: some View {
        NativeSegments(label: "媒体类型",
                       selection: Binding(get: { heldThumb.map { tv(at: $0) } ?? isTV },
                                          set: { applySelection($0) }),
                       values: pageOrder) { $0 ? "剧集" : "电影" }
    }

    private func trackPreview(_ position: CGFloat) {
        let next = min(1, max(0, position))
        guard dragOrigin == nil || movement.position != next else { return }
        withoutViewAnimation {
            if !reduceMotion {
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

    private func settlePreview(onTV tv: Bool) {
        if tv != (dragOrigin ?? isTV) { AppHaptics.segmentChanged() }
        guard heldThumb != nil, !reduceMotion else {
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
        isTV = tv
        if hasMaterialCards {
            // 开关只在越过中点时改绑。高度由两个局部裁剪区跟手变化。
            movingTV = self.tv(at: start)
            movement.settle(from: start, to: index(for: tv), animated: !reduceMotion, timing: timing, onFrame: { value in
                let next = self.tv(at: value)
                if movingTV != next { movingTV = next }
            }) {
                movingTV = nil
                completion?()
            }
        } else {
            movement.settle(from: start, to: index(for: tv), animated: !reduceMotion, timing: timing, completion: completion)
        }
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
        case resultTap, snap, materialCards

        var duration: CFTimeInterval {
            switch self {
            case .resultTap: return 0.32
            case .snap: return 0.28
            case .materialCards: return 0.44
            }
        }

        func fraction(after elapsed: CFTimeInterval) -> CGFloat {
            switch self {
            case .snap:
                let remaining = 1 - CGFloat(elapsed / duration)
                return 1 - remaining * remaining * remaining
            case .resultTap, .materialCards:
                let t = CGFloat(elapsed / duration)
                return t * t * (3 - 2 * t)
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
        startTime = timing == .snap || onFrame != nil ? nil : CACurrentMediaTime()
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

/// Match the 12 pt gap between examples without shrinking either page at rest.
private struct PreviewPageOffset: GeometryEffect {
    var distance: CGFloat
    var animatableData: CGFloat {
        get { distance }
        set { distance = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: distance * (size.width + 12), y: 0))
    }
}

// 将逐帧观察限定在位移和裁剪层，避免重建示例、表单及原生开关。
private struct PolicyPosition {
    let movement: MediaPageMovement
    let resting: CGFloat
    let tvFirst: Bool
    @MainActor var value: CGFloat { movement.position ?? resting }
}

private struct NamingPagePosition: ViewModifier {
    let position: PolicyPosition
    let index: CGFloat
    @Environment(\.layoutDirection) private var direction
    @ReduceDecorativeMotion private var reduceMotion

    func body(content: Content) -> some View {
        let distance = (index - position.value) * (direction == .rightToLeft ? -1 : 1)
        content
            .modifier(PreviewPageOffset(distance: reduceMotion ? 0 : distance))
            .opacity(reduceMotion ? Double(1 - abs(distance)) : 1)
    }
}

private struct MaterialReveal: ViewModifier {
    let position: PolicyPosition
    let active: Bool
    let movie: CGFloat
    let tv: CGFloat

    func body(content: Content) -> some View {
        let fraction = position.tvFirst ? 1 - position.value : position.value
        let progress = movie == tv ? movie : movie + (tv - movie) * fraction
        EpisodeDetailReveal(progress: progress) { content }
            .clipped()
            .contentShape(.interaction, Rectangle())
            .allowsHitTesting(active && progress > 0)
            .accessibilityHidden(!active || progress < 1)
    }
}
