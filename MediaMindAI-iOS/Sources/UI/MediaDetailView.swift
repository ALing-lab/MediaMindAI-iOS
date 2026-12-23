import SwiftUI
import UIKit

/// 作品完整详情页：
/// - 顶部作品头卡 + 快捷调整
/// - 基础素材真实预览卡（海报 / 背景图 / Logo / 主 NFO，关闭项自动隐藏，无勾选项）
/// - 下方可左滑切换的季卡（剧集）或单部电影卡（系列合集）：完整展示对应季/电影海报、文件夹、季 NFO、每集 TMDB 标题、拟整理文件名/原文件名，以及按开关显隐的集 NFO 与集缩略图。
public struct MediaDetailView: View {
    public let planId: String
    public let groupId: String
    public let onEditPolicy: () -> Void
    public let onEditEpisodeStrategy: (() -> Void)?

    var seriesTitle: String?
    var additionalWorks: [PreviewWorkspaceScope.Work.ID] = []

    @State private var planStore = PlanAndTaskStore.shared
    @State private var settings = AppSettings.shared
    @ReduceDecorativeMotion private var reduceMotion
    @State private var detailAppeared = false
    @State private var reviewingNames = false
    @State private var versionError: String?
    @State private var currentPageID: String?
    @State private var pageSlideForward: Bool = true
    @State private var seasonMetas: [Int: SeasonMeta] = [:]
    @State private var episodeMetas: [String: EpisodeMeta] = [:]
    @State private var movieMetas: [Int: MatchInfo] = [:]
    @State private var fetchedClearlogoPath: String? = nil
    @State private var fetchedBackdropPath: String? = nil
    @State private var resolvedMainPoster: (key: String, url: String)?
    @State private var productionRegions: (source: DetailProductionSource, names: [String])?

    public init(
        planId: String,
        groupId: String,
        onEditPolicy: @escaping () -> Void,
        onEditEpisodeStrategy: (() -> Void)? = nil
    ) {
        self.planId = planId
        self.groupId = groupId
        self.onEditPolicy = onEditPolicy
        self.onEditEpisodeStrategy = onEditEpisodeStrategy
    }

    private var plan: ScrapePlan? { planStore.plans.first(where: { $0.id == planId }) }
    private var group: PlanGroup? {
        guard var current = plan?.groups.first(where: { $0.id == groupId }) else { return nil }
        if let seriesTitle, current.kind == "movie", !additionalWorks.isEmpty {
            current.kind = "collection"
            current.title = seriesTitle
        }
        return current
    }
    private var allGroupActions: [PlanAction] {
        guard let plan else { return [] }
        return actions(for: .init(plan: plan.id, group: groupId), in: plan)
    }

    private func actions(for work: PreviewWorkspaceScope.Work.ID, in plan: ScrapePlan) -> [PlanAction] {
        let submitted = Set(plan.submittedActionIds ?? [])
        return plan.actions.filter { $0.groupId == work.group && !$0.isSurplusEpisode && !submitted.contains($0.id) }
    }

    private var relatedDrafts: [(PreviewWorkspaceScope.Work.ID, ScrapePlan)] {
        additionalWorks.compactMap { work in planStore.pendingPlan(id: work.plan).map { (work, $0) } }
    }

    private func effectivePolicy(for g: PlanGroup) -> EffectivePolicy {
        PolicyResolver.resolve(
            isTv: g.kind == "tv",
            global: plan?.policySnapshot?.defaults ?? settings.policies,
            task: plan?.taskPolicy,
            film: g.policyOverride
        )
    }

    public var body: some View {
        Group {
            if let g = group {
                let eff = effectivePolicy(for: g)
                let actions = allGroupActions
                // The header and policy cards belong to the primary work. The season
                // pages keep each underlying plan's operations and directory ownership.
                let pagesFromOtherSources = relatedDrafts.flatMap { work, draft in self.actions(for: work, in: draft) }
                let displayActions = actions + pagesFromOtherSources.map { row in
                    var copy = row
                    if g.kind == "collection" { copy.groupId = g.id }
                    return copy
                }
                let pageList = buildPages(for: g, actions: displayActions)
                let pageIDs = pageList.map(\.id)
                let showManagedArchive = plan.map { !$0.archiveTargetWasCleared(settings.archiveTargets[$0.accountId]) } ?? false
                let collectionArchive = g.kind == "collection" && pageList.count > 1
                    ? LibraryDestination.collectionArchivePreview(for: g, actions: displayActions, accountId: plan?.accountId,
                        showManagedArchive: showManagedArchive, movieIDs: Set(pageList.compactMap(\.movieTmdbId)))
                    : nil
                let safeIndex = CollectionDetailSequence.index(in: pageIDs, selectedID: currentPageID)
                let page = pageList.indices.contains(safeIndex) ? pageList[safeIndex] : nil
                let versions = versionOptions()
                let mainPoster = mainArtworkPoster(in: actions)
                let mainPosterKey = artworkPreviewKey(mainPoster, quality: eff.imageQuality)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headerCard(for: g, actions: actions + pagesFromOtherSources)
                        if let page {
                            let pageVersions = versions.filter { $0.pageID == page.id }
                            if pageVersions.count > 1 {
                                DetailVersionCard(rows: pageVersions) { row in
                                    chooseVersion(row, options: versions)
                                }
                                .id(page.id)
                                .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -6)))
                            }
                        }
                        quickActionsCard(for: g)
                        baseAssetsCard(for: g, eff: eff, actions: g.kind == "collection" ? displayActions : actions, pageList: pageList,
                                       showManagedArchive: showManagedArchive, collectionArchive: collectionArchive)

                        if !pageList.isEmpty {
                            pagedContentSection(
                                group: g,
                                eff: eff,
                                pageList: pageList,
                                safeIndex: safeIndex,
                                collectionArchive: collectionArchive
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .background(Color(.systemGroupedBackground))
                .softTopScrollEdge()
                .onChange(of: "\(g.id)|\(g.tmdbId ?? 0)") { _, _ in
                    seasonMetas.removeAll()
                    episodeMetas.removeAll()
                    movieMetas.removeAll()
                    fetchedClearlogoPath = nil
                    fetchedBackdropPath = nil
                    currentPageID = nil
                }
                // 推进期间先显示本地计划，避免缓存命中后连续刷新整页。
                .task(id: detailAppeared ? "\(planId)-\(g.id)-\(g.kind)-\(g.tmdbId ?? 0)-\(pageIDs.joined(separator: ","))-\(eff.scrapeEnabled)-\(eff.downloadFanart)-\(eff.downloadClearlogo)-\(eff.downloadEpisodeThumb)-\(eff.episodeNfo)" : nil) {
                    guard detailAppeared else { return }
                    await loadMetadata(for: g, pageList: pageList, eff: eff)
                }
                .task(id: detailAppeared ? mainPosterKey : nil) {
                    guard detailAppeared, g.kind != "collection", let plan, let mainPoster else { return }
                    let snapshot = plan.policySnapshot ?? .capture(accountId: plan.accountId)
                    let config = plan.artworkConfig(for: mainPoster, group: g, snapshot: snapshot)
                    guard let url = await ArtworkFetcher.shared.previewImageUrl(action: mainPoster, config: config),
                          !Task.isCancelled else { return }
                    resolvedMainPoster = (mainPosterKey, url)
                }
            } else {
                ContentUnavailableView("未找到作品记录", systemImage: "film")
            }
        }
        .alert("无法调整版本", isPresented: Binding(
            get: { versionError != nil }, set: { if !$0 { versionError = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(versionError ?? "")
        }
        .background {
            DetailAppearanceObserver(appeared: $detailAppeared)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func versionOptions() -> [PreviewWorkspaceScope.VersionOption] {
        guard let plan else { return [] }
        let pairs: [(PreviewWorkspaceScope.Work.ID, ScrapePlan)] = [(.init(plan: plan.id, group: groupId), plan)] + relatedDrafts
        return pairs.flatMap { id, draft -> [PreviewWorkspaceScope.VersionOption] in
            guard let group = draft.groups.first(where: { $0.id == id.group }), !group.needsManualMatchReview else { return [] }
            let work = PreviewWorkspaceScope.Work(id: id, group: group, root: draft.roots.first?.name)
            return PreviewWorkspaceScope.VersionOption.options(for: work, in: draft,
                local: actions(for: id, in: draft).filter { !$0.done })
        }
    }

    private func chooseVersion(_ row: PreviewWorkspaceScope.VersionOption,
                               options: [PreviewWorkspaceScope.VersionOption]) {
        guard let original = planStore.pendingPlan(id: row.work.plan),
              let current = versionOptions().first(where: { $0.id == row.id }),
              current.selected == row.selected, current.canSelect else { return }
        do {
            try planStore.saveEditedPlan(current.toggled(in: original, options: options), original: original)
        } catch {
            versionError = error.localizedDescription
        }
    }

    private struct DetailAppearanceObserver: UIViewControllerRepresentable {
        @Binding var appeared: Bool

        func makeUIViewController(context: Context) -> Controller {
            let controller = Controller()
            controller.didAppear = { appeared = true }
            return controller
        }

        func updateUIViewController(_ controller: Controller, context: Context) {}

        final class Controller: UIViewController {
            var didAppear: (() -> Void)?
            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                let complete = didAppear
                didAppear = nil
                // Let the navigation controller finish committing the visible layout.
                DispatchQueue.main.async { [weak self] in
                    guard self?.viewIfLoaded?.window != nil else { return }
                    complete?()
                }
            }
        }
    }

    // MARK: - 1. 顶部作品头卡

    private func headerCard(for g: PlanGroup, actions: [PlanAction]) -> some View {
        let fileCount = Set(actions.filter { $0.kind == "file" }.map { $0.fileId ?? $0.id }).count
        let source = DetailProductionSource(planID: planId, group: g)
        let countries = productionRegions.flatMap { $0.source == source ? $0.names : nil } ?? []
        let metadata = WorkDetailIdentification(year: g.year, countries: countries, tmdbID: g.tmdbId)
        return HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.15))
                TmdbImageView(
                    url: g.posterPath.flatMap { settings.imageUrl(path: $0, size: "w342") },
                    placeholderSystemName: g.kind == "tv" ? "tv" : "film"
                )
            }
            .frame(width: 82, height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text(g.title.isEmpty ? g.folderName : g.title)
                    .font(.title3.bold())
                    .lineLimit(2)

                WorkDetailIdentificationRow(metadata: metadata, spacing: 8)

                if fileCount > 0 {
                    Text("\(fileCount) 个视频文件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let conf = g.confidence {
                    Text("识别置信度：\(conf)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let badge = g.filmPolicyBadge {
                    Label(badge, systemImage: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundStyle(MMTheme.accent)
                }

                if let warn = g.warn, !warn.isEmpty {
                    Label(warn, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 2. 快捷调整

    private func quickActionsCard(for g: PlanGroup) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("快捷调整")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

            VStack(spacing: 0) {
                let count = allGroupActions.filter { $0.op == "unmatched" && $0.blocked?.hasPrefix("命名冲突：") == true }.count
                if count > 0, let draft = planStore.pendingPlan(id: planId) {
                    quickActionRow(icon: "exclamationmark.triangle.fill", title: "解决命名冲突（\(count) 项）") {
                        reviewingNames = true
                    }
                    .sheet(isPresented: $reviewingNames) {
                        EpisodeConflictSheet(draft: draft, group: g)
                            .presentationDetents([.medium, .large])
                            .presentationDragIndicator(.visible)
                    }
                    Divider().padding(.leading, 44)
                }
                quickActionRow(icon: "slider.horizontal.3", title: "作品设置", action: onEditPolicy)

                if g.kind == "tv", let onEditEpisodeStrategy {
                    Divider().padding(.leading, 44)
                    quickActionRow(icon: "list.number", title: "切换剧集策略 / TMDB 剧集组", action: onEditEpisodeStrategy)
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func quickActionRow(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundStyle(MMTheme.accent)
                    .frame(width: 22)
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(MMTheme.accent)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. 基础信息与主素材真实预览卡（无勾选项，关闭项自动隐藏）

    private func baseAssetsCard(for g: PlanGroup, eff: EffectivePolicy, actions: [PlanAction], pageList: [DetailPage],
                                showManagedArchive: Bool,
                                collectionArchive: LibraryDestination.CollectionArchivePreview?) -> some View {
        let showImages = buildBaseArtworkItems(for: g, eff: eff, actions: actions, pageList: pageList)
        let mainNfo = actions.first {
            $0.op == "artwork" && ($0.kind == "tvshow_nfo" || $0.kind == "movie_nfo") && $0.enabled
        }
        let incremental = actions.contains { $0.archiveVideoId != nil }
        let showMainNfo = g.kind != "unmatched" && eff.scrapeEnabled && eff.writeNfo && (mainNfo != nil || (g.tmdbId != nil && g.standaloneSeason == nil && !incremental))
        let collectionName = actions.first { $0.op == "mkdir" && $0.mediaKind == "collection" && $0.selected && $0.enabled }?.newName
        let folderRename = g.kind == "collection" ? (collectionName ?? "各部独立整理")
            : g.standaloneSeason == nil ? (g.folderNewName ?? g.folderName)
            : (LibraryDestination.selectedFolderRename(for: g, actions: actions)?.newName ?? g.folderName)

        return VStack(alignment: .leading, spacing: 10) {
            Text("基础信息与素材")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)

            VStack(alignment: .leading, spacing: 12) {
                // 文件夹信息
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(MMTheme.accent)
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folderRename)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                        if g.kind != "collection", folderRename != g.folderName {
                            Text("原目录：\(g.folderName)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }

                PlannedArchivePathsView(group: g, actions: actions,
                    hasArchiveTarget: plan?.hasConfiguredArchiveTarget ?? false, accountId: plan?.accountId,
                    showManagedArchive: showManagedArchive,
                    existingArchivePath: plan.flatMap { LibraryDestination.existingArchivePath(for: g, actions: actions, plan: $0) },
                    collectionArchive: collectionArchive)

                // 真实海报 / 背景图 / Logo 横向展示
                if !showImages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(showImages) { item in
                                VStack(spacing: 5) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.black.opacity(0.25))
                                        TmdbImageView(
                                            url: item.url,
                                            placeholderSystemName: item.placeholder
                                        )
                                    }
                                    .frame(width: item.isWide ? 128 : 78, height: 108)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                    if let title = item.title {
                                        Text(title)
                                            .font(.caption2.weight(.medium))
                                            .lineLimit(1)
                                            .frame(width: item.isWide ? 128 : 78)
                                    }
                                    Text(item.fileName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }

                // 主 NFO 行
                if showMainNfo {
                    let nfoName = mainNfo?.newName ?? (g.kind == "tv" ? "tvshow.nfo" : "movie.nfo")
                    let statusText = mainNfo?.done == true ? "已生成" : "执行任务时生成"
                    HStack(spacing: 10) {
                        Image(systemName: "doc.text.fill")
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(MMTheme.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(nfoName)
                                .font(.subheadline.weight(.medium))
                            Text(statusText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    // MARK: - 4. 下方可左滑切换的季卡 / 系列电影卡（完整海报 + 季目录/季NFO + 每集详情）

    private func pagedContentSection(
        group g: PlanGroup,
        eff: EffectivePolicy,
        pageList: [DetailPage],
        safeIndex: Int,
        collectionArchive: LibraryDestination.CollectionArchivePreview?
    ) -> some View {
        let page = pageList[safeIndex]
        func select(_ index: Int) {
            guard pageList.indices.contains(index), index != safeIndex else { return }
            AppHaptics.segmentChanged()
            pageSlideForward = index > safeIndex
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { currentPageID = pageList[index].id }
        }
        return VStack(alignment: .leading, spacing: 10) {
            // 顶部页码选择条 + 左滑提示
            HStack {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(pageList.enumerated()), id: \.element.id) { idx, item in
                            Button { select(idx) } label: {
                                Text(item.tabTitle)
                                    .font(.caption.weight(idx == safeIndex ? .semibold : .regular))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        idx == safeIndex ? MMTheme.accent : Color(.secondarySystemGroupedBackground),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(idx == safeIndex ? .white : .primary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(idx == safeIndex ? .isSelected : [])
                        }
                    }
                }
                .scrollDisabled(pageList.count == 1)
                if pageList.count > 1 {
                    Text("\(safeIndex + 1)/\(pageList.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            // 当前季 / 当前部电影完整卡片（支持左右滑动切换，带定向滑动过渡动画）
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 14) {
                    pageHeaderBlock(group: g, page: page, eff: eff)

                    if let collectionArchive, let movieID = page.movieTmdbId, let archive = collectionArchive.byMovie[movieID] {
                        ArchivePreviewDetails(destinations: archive.destinations, issues: archive.issues, allowsCopy: true,
                                              requiresConfirmation: collectionArchive.requiresGroupConfirmation)
                    }

                    if !page.episodes.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text(g.kind == "tv" ? "分集明细" : "文件明细")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                let uniqEpCount = Set(page.episodes.compactMap(\.episode)).count
                                Text(
                                    g.kind == "tv" && uniqEpCount > 0 && uniqEpCount < page.episodes.count
                                        ? "\(uniqEpCount) 集 · \(page.episodes.count) 文件（多版本）"
                                        : (g.kind == "tv" ? "\(page.episodes.count) 集" : "\(page.episodes.count) 项")
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }

                            if g.kind == "tv", eff.scrapeEnabled, eff.downloadEpisodeThumb {
                                let loadedMetas = page.episodes.compactMap { $0.metaLookupKey.flatMap { episodeMetas[$0] } }
                                let anyThumb = page.episodes.contains { ep in
                                    if let raw = ep.thumbUrl, !raw.isEmpty { return true }
                                    if let sp = ep.metaLookupKey.flatMap({ episodeMetas[$0]?.stillPath }), !sp.isEmpty { return true }
                                    return false
                                }
                                if !loadedMetas.isEmpty && !anyThumb {
                                    Label("当前剧集在 TMDB 暂无单集缩略图", systemImage: "info.circle")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }

                            ForEach(Array(page.episodes.enumerated()), id: \.element.id) { idx, ep in
                                episodeDetailRow(group: g, page: page, ep: ep, eff: eff)
                                if idx + 1 < page.episodes.count {
                                    Divider()
                                }
                            }
                        }
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                // 海报可能在翻页途中载入，让整张卡片共用同一段位移。
                .geometryGroup()
                .id(page.id)
                .transition(.asymmetric(
                    insertion: .move(edge: pageSlideForward ? .trailing : .leading).combined(with: .opacity),
                    removal: .move(edge: pageSlideForward ? .leading : .trailing).combined(with: .opacity)
                ))
            }
            .clipped()
            .contentShape(Rectangle())
            .background {
                // 单页不安装横滑；多页在起手时把纵滑交还整页 ScrollView。
                if pageList.count > 1 {
                    TwoPagePan(area: .detailCard(count: pageList.count),
                               position: { CGFloat(safeIndex) }, move: { _ in }) { target in
                        if let target { select(target) }
                    }
                }
            }

            if pageList.count > 1 {
                Text(g.kind == "tv"
                     ? "左滑卡片可切换下一季，对应季海报、季文件夹与分集信息会同步更新。"
                     : "左滑卡片可切换系列电影的下一部，对应海报与文件信息会同步更新。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
        }
    }

    @ViewBuilder
    private func pageHeaderBlock(group g: PlanGroup, page: DetailPage, eff: EffectivePolicy) -> some View {
        let posterURL = resolvedPagePosterURL(group: g, page: page)
        let showSeasonPoster = g.kind == "tv"
            ? (eff.scrapeEnabled && eff.seasonPoster)
            : (g.kind != "unmatched" && eff.scrapeEnabled && eff.downloadPoster)
        let showSeasonNfo = g.kind != "tv" && eff.scrapeEnabled && eff.writeNfo

        HStack(alignment: .top, spacing: 12) {
            if showSeasonPoster {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.secondary.opacity(0.16))
                    TmdbImageView(
                        url: posterURL,
                        placeholderSystemName: g.kind == "tv" ? "tv" : "film"
                    )
                    .transaction { $0.animation = nil }
                }
                .frame(width: 72, height: 106)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(page.headerTitle)
                    .font(.headline)

                if let folderName = page.folderName, !folderName.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                            .font(.caption)
                            .foregroundStyle(MMTheme.accent)
                        Text(folderName)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }
                }

                if showSeasonPoster, let posterFile = page.posterFileName {
                    HStack(spacing: 6) {
                        Image(systemName: "photo")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(posterFile)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                if showSeasonNfo, let nfoFile = page.nfoFileName {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .font(.caption)
                            .foregroundStyle(MMTheme.accent)
                        Text(nfoFile)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func episodeDetailRow(
        group g: PlanGroup,
        page: DetailPage,
        ep: DetailEpisodeItem,
        eff: EffectivePolicy
    ) -> some View {
        let metaKey = ep.metaLookupKey
        let meta = metaKey.flatMap { episodeMetas[$0] }
        let showEpNfo = g.kind == "tv" && eff.scrapeEnabled && eff.episodeNfo
        let showEpThumb = g.kind == "tv" && eff.scrapeEnabled && eff.downloadEpisodeThumb
        let thumbURL: URL? = {
            if let raw = ep.thumbUrl, let u = URL(string: raw) { return u }
            if let sp = meta?.stillPath {
                return settings.imageUrl(path: sp,
                    size: ArtworkFetcher.imageSize(slot: "thumb", quality: eff.imageQuality.rawValue))
            }
            return nil
        }()

        VStack(alignment: .leading, spacing: 6) {
            if g.kind == "tv", let epNum = ep.episode {
                VStack(alignment: .leading, spacing: 2) {
                    if let title = meta?.name, !title.isEmpty {
                        Text("第\(epNum)集：\(title)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Text("第\(epNum)集")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    EpisodeNumberLabel(preview: EpisodeNumberPreview(sourceName: ep.oldFileName,
                        targetName: ep.newFileName, season: ep.season ?? page.seasonNumber, episode: epNum))
                        .equatable()
                        .font(.caption2.monospaced())
                        .foregroundStyle(MMTheme.accent)
                }
            }

            HStack(alignment: .top, spacing: 10) {
                if showEpThumb {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.secondary.opacity(0.16))
                        if thumbURL != nil {
                            TmdbImageView(
                                url: thumbURL,
                                placeholderSystemName: "photo.tv"
                            )
                        } else {
                            VStack(spacing: 3) {
                                Image(systemName: "photo.slash")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("暂无缩略图")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(width: 96, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: ep.newFileName)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(g.kind == "tv" ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)

                    if !ep.oldFileName.isEmpty && ep.oldFileName != ep.newFileName {
                        Text("原：\(ep.oldFileName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let reason = ep.archiveSkipReason {
                        Label("保留源文件 · \(reason)", systemImage: "info.circle")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else if g.kind == "tv" {
                        Label(showEpNfo ? "集NFO已启用" : "集NFO已关闭", systemImage: "doc.text")
                            .font(.caption2)
                            .foregroundStyle(showEpNfo ? MMTheme.greenOk : .secondary)
                            .lineLimit(1)

                        let thumbStatusText: String = {
                            guard showEpThumb else { return "集缩略图已关闭" }
                            return thumbURL == nil ? "集缩略图已开启（TMDB 暂无）" : "集缩略图已开启"
                        }()
                        let thumbStatusColor: Color = {
                            guard showEpThumb else { return .secondary }
                            return thumbURL == nil ? .orange : MMTheme.greenOk
                        }()
                        Label(thumbStatusText, systemImage: "photo")
                            .font(.caption2)
                            .foregroundStyle(thumbStatusColor)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - 5. 数据组装与 TMDB 元数据按需加载

    private func artworkPreviewKey(_ action: PlanAction?, quality: ImageQualityOption) -> String {
        "\(action?.id ?? "")|\(action?.tmdbId ?? 0)|\(action?.artworkUrl ?? "")|\(quality.rawValue)"
    }

    private func mainArtworkPoster(in actions: [PlanAction]) -> PlanAction? {
        actions.first {
            $0.op == "artwork" && $0.kind == "image" && $0.season == nil && $0.episode == nil
                && $0.newName.lowercased().contains("poster") && $0.enabled
        }
    }

    private func buildBaseArtworkItems(for g: PlanGroup, eff: EffectivePolicy, actions: [PlanAction], pageList: [DetailPage]) -> [BaseArtworkItem] {
        guard g.kind != "unmatched", eff.scrapeEnabled else { return [] }
        if (g.standaloneSeason != nil || actions.contains(where: { $0.archiveVideoId != nil }))
            && !actions.contains(where: { $0.op == "artwork" && $0.season == nil }) { return [] }
        var items: [BaseArtworkItem] = []

        if eff.downloadPoster && g.kind == "collection" {
            // 合集动作中每部电影都有 poster.jpg，不能只取第一条。
            for page in pageList {
                items.append(BaseArtworkItem(
                    id: "poster-\(page.id)",
                    fileName: page.posterFileName ?? "poster.jpg",
                    url: resolvedPagePosterURL(group: g, page: page),
                    placeholder: "film",
                    isWide: false,
                    title: page.headerTitle
                ))
            }
        } else if eff.downloadPoster {
            let act = mainArtworkPoster(in: actions)
            let key = artworkPreviewKey(act, quality: eff.imageQuality)
            let resolved = resolvedMainPoster?.key == key ? resolvedMainPoster?.url : nil
            let url = (resolved ?? act?.pendingArtworkURL(quality: eff.imageQuality)).flatMap(URL.init(string:))
                ?? g.posterPath.flatMap { settings.imageUrl(path: $0, size: eff.imageQuality.posterSize) }
            items.append(BaseArtworkItem(
                id: "poster",
                fileName: act?.newName ?? "poster.jpg",
                url: url,
                placeholder: g.kind == "tv" ? "tv" : "film",
                isWide: false
            ))
        }

        if eff.downloadFanart {
            let fanartActs = actions.filter {
                $0.op == "artwork" && $0.kind == "image" && $0.season == nil && $0.episode == nil
                && ($0.newName.lowercased().hasPrefix("fanart") || $0.newName.lowercased().hasPrefix("backdrop"))
                && $0.enabled
            }
            if !fanartActs.isEmpty {
                for a in fanartActs {
                    let backdropPath = g.kind == "collection"
                        ? a.tmdbId.flatMap { movieMetas[$0]?.backdropPath }
                        : fetchedBackdropPath
                    let url = a.pendingArtworkURL(quality: eff.imageQuality).flatMap(URL.init(string:))
                        ?? backdropPath.flatMap { settings.imageUrl(path: $0, size: eff.imageQuality.backdropSize) }
                    items.append(BaseArtworkItem(
                        id: "fanart-\(a.id)",
                        fileName: a.newName,
                        url: url,
                        placeholder: "photo",
                        isWide: true,
                        title: g.kind == "collection" ? a.tmdbId.flatMap { movieMetas[$0]?.title } : nil
                    ))
                }
            } else if let bp = fetchedBackdropPath {
                items.append(BaseArtworkItem(
                    id: "fanart-default",
                    fileName: "fanart.jpg",
                    url: settings.imageUrl(path: bp, size: eff.imageQuality.backdropSize),
                    placeholder: "photo",
                    isWide: true
                ))
            }
        }

        if eff.downloadClearlogo {
            let act = actions.first { $0.op == "artwork" && $0.kind == "clearlogo" && $0.enabled }
            let url = act?.pendingArtworkURL(quality: eff.imageQuality).flatMap(URL.init(string:))
                ?? fetchedClearlogoPath.flatMap {
                    settings.imageUrl(path: $0, size: ArtworkFetcher.imageSize(slot: "logo", quality: eff.imageQuality.rawValue))
                }
            if act != nil || url != nil {
                items.append(BaseArtworkItem(
                    id: "clearlogo",
                    fileName: act?.newName ?? "clearlogo.png",
                    url: url,
                    placeholder: "sparkles.rectangle.stack",
                    isWide: true
                ))
            }
        }

        return items
    }

    private func buildPages(for g: PlanGroup, actions: [PlanAction]) -> [DetailPage] {
        if g.kind == "unmatched" {
            let files = actions.filter { $0.kind == "file" && $0.op == "unmatched" }
            return [DetailPage(id: "unmatched", tabTitle: "待识别文件", headerTitle: g.title,
                seasonNumber: nil, movieTmdbId: nil, folderName: nil, posterFileName: nil, posterUrl: nil,
                nfoFileName: nil, episodes: files.map { makeEpisodeItem(from: $0, actions: actions) })]
        }
        let imageQuality = effectivePolicy(for: g).imageQuality
        let fileActions = actions.filter { $0.kind == "file" && ($0.op == "rename" || $0.op == "move" || $0.op == "skip") }
        // 按 fileId 去重合并 rename + move，优先保留 rename 的新旧文件名
        var mergedFiles: [String: PlanAction] = [:]
        var fileOrder: [String] = []
        for a in fileActions {
            let key = a.fileId ?? a.id
            if let existing = mergedFiles[key] {
                if (existing.op != "rename" && a.op == "rename") || (existing.op == "move" && a.op == "skip") {
                    mergedFiles[key] = a
                }
            } else {
                mergedFiles[key] = a
                fileOrder.append(key)
            }
        }
        let uniqueFiles = fileOrder.compactMap { mergedFiles[$0] }

        if g.kind == "tv" {
            var seasonSet = Set<Int>()
            for a in actions {
                if let s = a.season { seasonSet.insert(s) }
            }
            let sortedSeasons = seasonSet.sorted()
            if sortedSeasons.isEmpty {
                let eps = uniqueFiles.map { makeEpisodeItem(from: $0, actions: actions) }
                return [DetailPage(
                    id: "tv-all",
                    tabTitle: "全部文件",
                    headerTitle: g.title.isEmpty ? g.folderName : g.title,
                    seasonNumber: nil,
                    movieTmdbId: nil,
                    folderName: g.folderNewName ?? g.folderName,
                    posterFileName: "poster.jpg",
                    posterUrl: g.posterPath.flatMap { settings.imageUrl(path: $0, size: "w342")?.absoluteString },
                    nfoFileName: "tvshow.nfo",
                    episodes: eps
                )]
            }

            return sortedSeasons.map { s in
                let tabTitle = s == 0 ? "特别篇" : "第 \(s) 季"
                let incrementalPath = actions.first { $0.archiveVideoId != nil && $0.kind == "file" && $0.op == "move" && $0.season == s }?.destLabel
                let folderName = incrementalPath.map { DrivePaths.nameOf($0) } ?? (g.standaloneSeason == s
                    ? (LibraryDestination.selectedFolderRename(for: g, actions: actions)?.newName ?? g.folderName)
                    : StandardNaming.seasonDirName(s))
                let seasonPosterAct = actions.first {
                    $0.op == "artwork" && $0.kind == "image" && $0.season == s && $0.episode == nil
                    && $0.newName.lowercased().contains("poster")
                }
                let seasonFiles = uniqueFiles
                    .filter { ($0.season ?? 1) == s }
                    .sorted { ($0.episode ?? 0) < ($1.episode ?? 0) }
                let eps = seasonFiles.map { makeEpisodeItem(from: $0, actions: actions) }
                let posterFile = seasonPosterAct?.newName ?? (s == 0 ? "season-specials-poster.jpg" : String(format: "season%02d-poster.jpg", s))
                return DetailPage(
                    id: "season-\(s)",
                    tabTitle: tabTitle,
                    headerTitle: s == 0 ? "特别篇（\(folderName)）" : "第 \(s) 季（\(folderName)）",
                    seasonNumber: s,
                    movieTmdbId: nil,
                    folderName: folderName,
                    posterFileName: g.standaloneSeason == nil && !actions.contains(where: { $0.archiveVideoId != nil }) ? posterFile : seasonPosterAct?.newName,
                    posterUrl: seasonPosterAct?.pendingArtworkURL(quality: imageQuality),
                    nfoFileName: nil,
                    episodes: eps
                )
            }
        }

        // 同一组显示用影片身份同时喂给海报、选择条和左右滑动；不影响计划动作顺序。
        if g.kind == "collection" {
            let films = CollectionDetailSequence.films(in: g, files: uniqueFiles)
            if !films.isEmpty {
                return films.enumerated().map { idx, film in
                    let first = film.files.first
                    let mid = film.tmdbId
                    let posterAct = mid.flatMap { id in
                        actions.first {
                            $0.op == "artwork" && $0.kind == "image" && $0.tmdbId == id
                                && $0.newName.lowercased().contains("poster")
                        }
                    }
                    let nfoAct = mid.flatMap { id in
                        actions.first { $0.op == "artwork" && $0.kind == "movie_nfo" && $0.tmdbId == id }
                    }
                    let tabTitle = film.tabTitle(at: idx)
                    let title = mid.flatMap { movieMetas[$0]?.title } ?? film.title ?? first?.destLabel ?? tabTitle
                    return DetailPage(
                        id: film.id,
                        tabTitle: tabTitle,
                        headerTitle: title,
                        seasonNumber: nil,
                        movieTmdbId: mid,
                        folderName: actions.first { $0.kind == "folder" && $0.mediaKind == "movie" && $0.tmdbId == mid
                            && ["mkdir", "rename", "skip"].contains($0.op) && $0.enabled }?.newName
                            ?? first?.destLabel ?? g.folderNewName ?? g.folderName,
                        posterFileName: posterAct?.newName ?? "poster.jpg",
                        posterUrl: posterAct?.pendingArtworkURL(quality: imageQuality),
                        nfoFileName: nfoAct?.newName ?? "movie.nfo",
                        episodes: film.files.map { makeEpisodeItem(from: $0, actions: actions) }
                    )
                }
            }
        }

        // 单部电影
        let eps = uniqueFiles.map { makeEpisodeItem(from: $0, actions: actions) }
        return [DetailPage(
            id: g.collectionId != nil ? (g.tmdbId.map { "movie-tmdb-\($0)" } ?? "movie-single") : "movie-single",
            tabTitle: "电影详情",
            headerTitle: g.title.isEmpty ? g.folderName : g.title,
            seasonNumber: nil,
            movieTmdbId: g.tmdbId,
            folderName: g.folderNewName ?? g.folderName,
            posterFileName: "poster.jpg",
            posterUrl: g.posterPath.flatMap { settings.imageUrl(path: $0, size: "w342")?.absoluteString },
            nfoFileName: "movie.nfo",
            episodes: eps
        )]
    }

    private func makeEpisodeItem(from fileAct: PlanAction, actions: [PlanAction]) -> DetailEpisodeItem {
        var sourceName = fileAct.oldName
        if fileAct.op == "move", fileAct.episode != nil {
            // 移动动作的 oldName 可能已是改名后的名称。
            sourceName = fileAct.parentId.flatMap { parent in
                plan?.scanListings?[parent]?.first(where: { $0.fileId == fileAct.fileId })?.fileName
            } ?? ""
        }
        let keepsOriginal = fileAct.episode != nil && fileAct.op == "rename" && !fileAct.done
            && (!fileAct.selected || !PlanSelection.executable(fileAct))
        let newName = fileAct.newName.isEmpty || keepsOriginal ? fileAct.oldName : fileAct.newName
        let stem = MediaParser.splitNameExt(newName).0
        let epNfoAct = actions.first {
            $0.op == "artwork" && $0.kind == "episode_nfo"
            && $0.season == fileAct.season && $0.episode == fileAct.episode
        }
        let epThumbAct = actions.first {
            $0.op == "artwork" && $0.kind == "image"
            && $0.season == fileAct.season && $0.episode == fileAct.episode
        }
        return DetailEpisodeItem(
            id: fileAct.id,
            archiveSkipReason: fileAct.archiveVideoId != nil ? fileAct.blocked : nil,
            season: fileAct.season,
            episode: fileAct.episode,
            metadataSeason: fileAct.metadataSeason ?? fileAct.season,
            metadataEpisode: fileAct.metadataEpisode ?? fileAct.episode,
            newFileName: newName,
            oldFileName: sourceName,
            episodeNfoFileName: epNfoAct?.newName ?? "\(stem).nfo",
            episodeThumbFileName: epThumbAct?.newName ?? "\(stem)-thumb.jpg",
            thumbUrl: epThumbAct?.artworkUrl
        )
    }

    private func resolvedPagePosterURL(group g: PlanGroup, page: DetailPage) -> URL? {
        let posterSize = effectivePolicy(for: g).imageQuality.posterSize
        if let raw = page.posterUrl, !raw.isEmpty, let u = URL(string: raw) { return u }
        if let s = page.seasonNumber, let sp = seasonMetas[s]?.posterPath, !sp.isEmpty {
            return settings.imageUrl(path: sp, size: posterSize)
        }
        if let mid = page.movieTmdbId, let mp = movieMetas[mid]?.posterPath, !mp.isEmpty {
            return settings.imageUrl(path: mp, size: posterSize)
        }
        // 单部海报尚未返回时显示占位，避免把合集海报误当成每部电影的海报。
        if g.kind == "collection" { return nil }
        return g.posterPath.flatMap { settings.imageUrl(path: $0, size: posterSize) }
    }

    private func loadProductionRegions(for source: DetailProductionSource?) async {
        guard let source, productionRegions?.source != source, !Task.isCancelled else { return }
        let names = await TmdbClient.shared.cachedProductionRegions(kind: source.kind, id: source.tmdbID, presentation: .expanded)
        guard !names.isEmpty, !Task.isCancelled,
              let group, source == DetailProductionSource(planID: planId, group: group) else { return }
        productionRegions = (source, names)
    }

    private func loadMetadata(for g: PlanGroup, pageList: [DetailPage], eff: EffectivePolicy) async {
        if g.kind == "collection" {
            for page in pageList {
                guard !Task.isCancelled else { return }
                guard let mid = page.movieTmdbId, mid > 0, movieMetas[mid] == nil else { continue }
                if let info = await TmdbClient.shared.movieDetails(id: mid) {
                    guard !Task.isCancelled else { return }
                    movieMetas[mid] = info
                }
            }
            return
        }
        guard let tid = g.tmdbId, tid > 0 else { return }
        let productionSource = DetailProductionSource(planID: planId, group: g)
        await loadProductionRegions(for: productionSource)
        guard !Task.isCancelled else { return }

        if g.kind != "collection" {
            if eff.scrapeEnabled && eff.downloadClearlogo && fetchedClearlogoPath == nil {
                let kind = g.kind == "tv" ? "tv" : "movie"
                let logo = await TmdbClient.shared.clearlogoPath(kind: kind, id: tid)
                guard !Task.isCancelled else { return }
                fetchedClearlogoPath = logo
            }

            if eff.scrapeEnabled && eff.downloadFanart && fetchedBackdropPath == nil {
                let detail = g.kind == "tv"
                    ? await TmdbClient.shared.tvDetails(id: tid)
                    : await TmdbClient.shared.movieDetails(id: tid)
                guard !Task.isCancelled else { return }
                fetchedBackdropPath = detail?.backdropPath
                if detail != nil {
                    // 已有素材加载填了原详情缓存，不重复请求。
                    await loadProductionRegions(for: productionSource)
                    guard !Task.isCancelled else { return }
                }
            }
        }

        if g.kind == "tv" {
            // 先批量拉取所有季的专属元数据与季海报，避免第 2/3 季海报被第 1 季分集请求阻塞
            for page in pageList {
                guard !Task.isCancelled else { return }
                guard let s = page.seasonNumber else { continue }
                if seasonMetas[s] == nil {
                    if let sm = await TmdbClient.shared.seasonMeta(tvId: tid, season: s) {
                        guard !Task.isCancelled else { return }
                        seasonMetas[s] = sm
                    }
                }
            }
            for page in pageList {
                for ep in page.episodes {
                    guard !Task.isCancelled else { return }
                    guard let ms = ep.metadataSeason, let me = ep.metadataEpisode, let key = ep.metaLookupKey else { continue }
                    if episodeMetas[key] == nil {
                        if let em = await TmdbClient.shared.episodeFromSeasonBatch(tvId: tid, season: ms, episode: me) {
                            guard !Task.isCancelled else { return }
                            episodeMetas[key] = em
                        }
                    }
                }
            }
        }
    }


}

// MARK: - 内部视图模型

struct DetailProductionSource: Equatable {
    let planID: String
    let groupID: String
    let kind: String
    let tmdbID: Int

    init?(planID: String, group: PlanGroup) {
        guard let id = group.tmdbId, id > 0, group.kind == "movie" || group.kind == "tv" else { return nil }
        self.planID = planID
        groupID = group.id
        kind = group.kind
        tmdbID = id
    }
}

struct WorkDetailIdentification {
    let year: String?
    let countries: String?
    let tmdb: String?
    let identification: String?
    let accessibilityLabel: String?

    init(year: String, countries: [String], tmdbID: Int?) {
        self.year = year.isEmpty ? nil : year
        let id = tmdbID.flatMap { $0 > 0 ? String($0) : nil }
        self.countries = countries.isEmpty ? nil : countries.joined(separator: "／")
        tmdb = id.map { "TMDB \($0)" }
        let visual = [self.countries, tmdb].compactMap { $0 }
        identification = visual.isEmpty ? nil : visual.joined(separator: " · ")
        let regionLabel = countries.isEmpty ? nil : "制片国家或地区：\(countries.joined(separator: "、"))"
        let spoken = [self.year, regionLabel, id.map { "TMDB 编号 \($0)" }].compactMap { $0 }
        accessibilityLabel = spoken.isEmpty ? nil : spoken.joined(separator: "，")
    }
}

/// 两个识别页面共用排版。中点只出现在完整同一行，空间不足时逐项换行而不缩字。
struct WorkDetailIdentificationRow: View {
    let metadata: WorkDetailIdentification
    let spacing: CGFloat

    var body: some View {
        if let label = metadata.accessibilityLabel {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: spacing) {
                    if let year = metadata.year { Text(verbatim: year) }
                    if let identification = metadata.identification { Text(verbatim: identification) }
                }
                .fixedSize()

                VStack(alignment: .leading, spacing: 2) {
                    if let year = metadata.year { Text(verbatim: year) }
                    if let countries = metadata.countries { Text(verbatim: countries) }
                    if let tmdb = metadata.tmdb { Text(verbatim: tmdb) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
        }
    }
}

private struct BaseArtworkItem: Identifiable {
    let id: String
    let fileName: String
    let url: URL?
    let placeholder: String
    let isWide: Bool
    var title: String? = nil
}

private struct DetailVersionCard: View {
    typealias Option = PreviewWorkspaceScope.VersionOption
    private enum Disclosure { case selected, preview, all }

    let rows: [Option]
    let toggle: (Option) -> Void
    @ReduceDecorativeMotion private var reduceMotion
    @State private var disclosure: Disclosure = .preview

    private var recommended: Option? { Option.recommended(in: rows) }
    private var labels: VersionDisplayLabels { VersionDisplayLabels(rows.map(\.label)) }
    private var selected: [Option] { rows.filter(\.selected) }
    private var ordered: [Option] {
        guard let recommended else { return rows }
        return [recommended] + rows.filter { $0.id != recommended.id }
    }
    private var folded: Bool { disclosure == .selected || selected.isEmpty && disclosure == .preview }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) {
                    if folded {
                        disclosure = .preview
                        if selected.isEmpty, let recommended { toggle(recommended) }
                        if recommended == nil { disclosure = .all }
                    } else {
                        disclosure = .selected
                    }
                }
            } label: {
                HStack {
                    Text("整理哪些版本").font(.subheadline.weight(.semibold))
                    Spacer()
                    if folded { Image(systemName: "chevron.down").font(.caption.weight(.semibold)) }
                    else { Text("内容不同，可以都要").font(.caption).foregroundStyle(.purple) }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(folded ? "已收起" : "已展开")

            let current: [Option] = folded ? ordered.filter(\.selected) :
                (disclosure == .preview ? ordered.filter(\.selected) + ordered.filter { !$0.selected } : ordered)
            let visible = disclosure == .all ? current : Array(current.prefix(3))
            if !folded && !labels.shared.isEmpty {
                Text("各版本共有 · " + labels.shared.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.bottom, 5)
            }
            if !visible.isEmpty {
                VStack(spacing: 6) {
                    ForEach(visible) { option in versionRow(option) }
                }
                .transition(reduceMotion ? .identity : .opacity)
            }

            let hidden = current.count - visible.count
            if hidden > 0 {
                Button {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { disclosure = .all }
                } label: {
                    Label(folded ? "其余 \(hidden) 个要整理的版本" : "其余 \(hidden) 个版本",
                          systemImage: "chevron.down")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.plain).foregroundStyle(MMTheme.accent)
            }
            if !folded {
                Button {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { disclosure = .selected }
                } label: {
                    Image(systemName: "chevron.up").font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(MMTheme.accent)
                .accessibilityLabel("收起版本")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, folded && selected.isEmpty ? 0 : 5)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func versionRow(_ row: Option) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) {
                if folded { disclosure = .preview }
                toggle(row)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: row.selected ? "checkmark.square.fill" : "square")
                    .font(.title3).foregroundStyle(row.selected ? MMTheme.accent : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(labels.differences(row.label)).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text("\(row.fileCount) 个文件").foregroundStyle(.secondary)
                        if row.id == recommended?.id {
                            Text("推荐").fontWeight(.medium).foregroundStyle(.green)
                        }
                    }
                    .font(.caption)
                    Text(row.path).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if let size = row.sizeLabel {
                    Text(size).font(.caption.weight(.semibold)).monospacedDigit()
                }
            }
            .frame(minHeight: 44)
            .padding(10)
            .background(row.selected ? MMTheme.accent.opacity(0.10) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!row.canSelect)
        .accessibilityAddTraits(row.selected ? .isSelected : [])
    }
}

private struct DetailPage: Identifiable {
    let id: String
    let tabTitle: String
    let headerTitle: String
    let seasonNumber: Int?
    let movieTmdbId: Int?
    let folderName: String?
    let posterFileName: String?
    let posterUrl: String?
    let nfoFileName: String?
    let episodes: [DetailEpisodeItem]
}

private struct EpisodeNumberLabel: View, Equatable {
    let preview: EpisodeNumberPreview

    var body: some View { Text(verbatim: preview.label) }
}

private struct DetailEpisodeItem: Identifiable {
    let id: String
    let archiveSkipReason: String?
    let season: Int?
    let episode: Int?
    let metadataSeason: Int?
    let metadataEpisode: Int?
    let newFileName: String
    let oldFileName: String
    let episodeNfoFileName: String?
    let episodeThumbFileName: String?
    let thumbUrl: String?

    var metaLookupKey: String? {
        guard let s = metadataSeason, let e = metadataEpisode else { return nil }
        return "\(s)-\(e)"
    }
}

private struct EpisodeConflictSheet: View {
    let draft: ScrapePlan
    let group: PlanGroup
    @Environment(\.dismiss) private var dismiss
    @State private var names: [Int: String] = [:]
    @State private var proposed: ScrapePlan?
    @State private var checking = false
    @State private var problem: String?
    @State private var onlySlot = 0
    @State private var keepAll = false
    @State private var original: ScrapePlan?

    private var policy: DefaultPolicies {
        var value = AppSettings.shared.policies(for: draft.accountId).applying(draft.taskPolicy).applying(group.policyOverride)
        if !value.organizeEnabled || group.policyOverride?.renameOnly == true { value.autoMoveConfirmedDuplicates = false }
        return value
    }

    var body: some View {
        let batch = EpisodeConflictReview.Batch(draft.actions.filter { $0.groupId == group.id })
        let automatic = policy.autoMoveConfirmedDuplicates
        let copies = Set((proposed?.actions ?? []).filter { $0.groupId == group.id }.compactMap { $0.duplicateEvidence?.candidate.fileId })
        NavigationStack {
            Form {
                Section("重命名 · \(batch.count) 项冲突") {
                    Text("同一集的文件将使用相同目标名。版本名会应用到下方所有冲突集。")
                    Text("同目录内按原文件名排序编号，请核对各集对应关系。应用只更新计划。")
                        .font(.footnote).foregroundStyle(.secondary)
                    ForEach(batch.slots, id: \.self) { slot in
                        LabeledContent("来源 \(slot)") {
                        TextField("版本\(slot)", text: Binding(
                            get: { names[slot] ?? "版本\(slot)" },
                            set: { names[slot] = $0; proposed = nil }
                        )).multilineTextAlignment(.trailing)
                        }
                    }
                    if batch.slots.count > 1 {
                        Picker("处理范围", selection: $onlySlot) {
                            Text("全部来源（按作品设置归档）").tag(0)
                            ForEach(batch.slots, id: \.self) { slot in
                                Text("仅重命名来源 \(slot)").tag(slot)
                            }
                        }.onChange(of: onlySlot) { _, _ in proposed = nil }
                    }
                    if automatic && onlySlot == 0 {
                        Toggle("本次全部保留", isOn: $keepAll)
                            .onChange(of: keepAll) { _, _ in proposed = nil }
                    }
                    if onlySlot != 0 {
                        Text("只重命名所选来源的冲突视频。其他文件保持原状，本次不归档、不移入保留区。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text(automatic && !keepAll
                             ? "自动移入保留区已开启。仅处理大小和完整哈希一致的副本，执行时复核。"
                             : "本次不自动移入保留区。所有版本均保留，分别命名。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button(checking ? "正在核对…" : "重新校验并预览") { check() }
                    if let problem { Text(problem).foregroundStyle(.red) }
                    if let proposed, let work = proposed.groups.first(where: { $0.id == group.id }) {
                        Text("保留 \(batch.rows.count - copies.count) 个文件 · 移入保留区 \(copies.count) 个")
                        if onlySlot == 0 {
                            let actions = proposed.actions.filter { $0.groupId == work.id }
                            PlannedArchivePathsView(group: work, actions: actions,
                                hasArchiveTarget: proposed.hasConfiguredArchiveTarget, accountId: proposed.accountId,
                                showManagedArchive: !proposed.archiveTargetWasCleared(AppSettings.shared.archiveTargets[proposed.accountId]),
                                existingArchivePath: LibraryDestination.existingArchivePath(for: work, actions: actions, plan: proposed),
                                collectionArchive: nil)
                        }
                    }
                }
                ForEach(batch.rows) { row in
                    Section(String(format: "S%02dE%02d · 来源 %d", row.file.season ?? 0, row.file.episode ?? 0, row.slot)) {
                        Text(row.file.oldName)
                        if let path = row.file.folderPath { Text(path).font(.caption).foregroundStyle(.secondary) }
                        Text("原目标名  " + row.target).font(.caption).foregroundStyle(.orange)
                        if onlySlot != 0 && onlySlot != row.slot {
                            Text("保留原名和位置").foregroundStyle(.secondary)
                        } else if copies.contains(row.id) {
                            Label("确认重复 · 执行时移入保留区", systemImage: "doc.on.doc")
                        } else {
                            let parts = MediaParser.splitNameExt(row.target)
                            let label = names[row.slot] ?? "版本\(row.slot)"
                            let actual = proposed?.actions.first { $0.fileId == row.id && $0.kind == "file" && $0.op != "move" }
                            Text("新名称  " + (actual?.newName ?? (parts.stem + " - " + label + parts.ext)))
                        }
                    }
                }
            }
            .disabled(checking)
            .navigationTitle("解决命名冲突")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        guard let original, let proposed else { return }
                        do {
                            try PlanAndTaskStore.shared.saveEdits([(original, proposed)])
                            dismiss()
                        } catch { problem = error.localizedDescription }
                    }.disabled(proposed == nil || checking)
                }
            }
            .onChange(of: automatic) { _, _ in proposed = nil }
        }
    }

    private func check() {
        let input = draft
        var settings = policy
        if keepAll { settings.autoMoveConfirmedDuplicates = false }
        checking = true
        problem = nil
        proposed = nil
        Task {
            defer { checking = false }
            do {
                guard let account = AccountStore.shared.accounts.first(where: { $0.id == input.accountId })
                else { throw DriveError.invalidInput("请先连接原网盘账号") }
                let drive = try AccountStore.shared.buildDrive(for: account)
                let result = try await EpisodeConflictReview.preview(plan: input, group: group,
                    drive: drive, names: names, policies: settings, onlySlot: onlySlot == 0 ? nil : onlySlot)
                guard policy.autoMoveConfirmedDuplicates == settings.autoMoveConfirmedDuplicates || keepAll else {
                    throw DriveError.invalidInput("重复保留区设置已变化，请重新校验")
                }
                original = input
                proposed = result
            } catch { problem = error.localizedDescription }
        }
    }
}
