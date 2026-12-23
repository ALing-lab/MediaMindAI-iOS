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
    @State private var prepared: WorkDetailInput.Snapshot?
    @State private var seasons: [Int: TmdbClient.SeasonPreview] = [:]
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
    private func input(for g: PlanGroup, plan: ScrapePlan, quality: ImageQualityOption) -> WorkDetailInput {
        let primary = WorkDetailInput.Source(id: .init(plan: plan.id, group: groupId), plan: plan)
        let related = additionalWorks.compactMap { id in
            planStore.pendingPlan(id: id.plan).map { WorkDetailInput.Source(id: id, plan: $0) }
        }
        return WorkDetailInput(primary: primary, related: related, group: g, imageQuality: quality,
                               posterURL: g.posterPath.flatMap { settings.imageUrl(path: $0, size: "w342")?.absoluteString })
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
            if let g = group, let plan {
                let eff = effectivePolicy(for: g)
                let input = self.input(for: g, plan: plan, quality: eff.imageQuality)
                // 同一作品改勾选时保留滚动位置，旧按钮在新快照就绪前不能提交。
                let snapshot = prepared.flatMap { previous in
                    let old = previous.input
                    return old.primary.id == input.primary.id && old.group.kind == g.kind
                        && old.group.tmdbId == g.tmdbId && old.related.map(\.id) == input.related.map(\.id)
                        ? previous : nil
                }
                let actions = snapshot?.actions ?? []
                let pageList = snapshot?.pages ?? []
                let pageIDs = pageList.map(\.id)
                let showManagedArchive = !plan.archiveTargetWasCleared(settings.archiveTargets[plan.accountId])
                let collectionArchive = g.kind == "collection" && pageList.count > 1
                    ? LibraryDestination.collectionArchivePreview(for: g, actions: actions, accountId: plan.accountId,
                        showManagedArchive: showManagedArchive, movieIDs: Set(pageList.compactMap(\.movieTmdbId)))
                    : nil
                let safeIndex = CollectionDetailSequence.index(in: pageIDs, selectedID: currentPageID)
                let page = pageList.indices.contains(safeIndex) ? pageList[safeIndex] : nil
                let mainPoster = mainArtworkPoster(in: actions)
                let mainPosterKey = artworkPreviewKey(mainPoster, quality: eff.imageQuality)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headerCard(for: g, snapshot: snapshot)
                        if let page, let snapshot, let review = snapshot.reviews[page.id] {
                            DetailVersionCard(review: review, confirmed: g.confirmedVersionPages?[page.id] == review.stamp,
                                toggle: { chooseVersion($0, snapshot: snapshot) },
                                setConfirmed: { setConfirmation($0, pageID: page.id, snapshot: snapshot) })
                                .disabled(snapshot.input != input)
                                .id(page.id)
                                .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -6)))
                        }
                        if snapshot != nil {
                            quickActionsCard(for: g, actions: actions)
                            baseAssetsCard(for: g, eff: eff, actions: actions, pageList: pageList,
                                           showManagedArchive: showManagedArchive, collectionArchive: collectionArchive)
                        } else {
                            ProgressView().frame(maxWidth: .infinity).padding()
                        }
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
                .onChange(of: "\(planId)|\(g.id)|\(g.kind)|\(g.tmdbId ?? 0)") { _, _ in
                    seasons.removeAll()
                    movieMetas.removeAll()
                    resolvedMainPoster = nil
                    fetchedClearlogoPath = nil
                    fetchedBackdropPath = nil
                    currentPageID = nil
                }
                .task(id: input) {
                    guard prepared?.input != input, let result = await input.prepare(), !Task.isCancelled else { return }
                    prepared = result
                }
                .task(id: detailAppeared && g.kind == "tv" ? SeasonRequest(tvID: g.tmdbId, page: page) : nil) {
                    guard detailAppeared, g.kind == "tv", let tid = g.tmdbId, tid > 0, let page else { return }
                    await loadSeason(tvID: tid, page: page)
                }
                .task(id: detailAppeared ? "\(planId)-\(g.id)-\(g.kind)-\(g.tmdbId ?? 0)-\(pageIDs.joined(separator: ","))-\(eff.scrapeEnabled)-\(eff.downloadFanart)-\(eff.downloadClearlogo)-\(eff.downloadEpisodeThumb)-\(eff.episodeNfo)" : nil) {
                    guard detailAppeared, snapshot != nil else { return }
                    await loadMetadata(for: g, pageList: pageList, eff: eff)
                }
                .task(id: detailAppeared ? mainPosterKey : nil) {
                    guard detailAppeared, g.kind != "collection", let mainPoster else { return }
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

    private func chooseVersion(_ row: PreviewWorkspaceScope.VersionOption, snapshot: WorkDetailInput.Snapshot) {
        guard row.canSelect, let plan, let group,
              input(for: group, plan: plan, quality: effectivePolicy(for: group).imageQuality) == snapshot.input,
              let original = planStore.pendingPlan(id: row.work.plan) else { return }
        do {
            try planStore.saveEditedPlan(row.toggled(in: original, options: snapshot.versions), original: original)
        } catch {
            versionError = error.localizedDescription
        }
    }

    private func setConfirmation(_ confirmed: Bool, pageID: String, snapshot: WorkDetailInput.Snapshot) -> Bool {
        guard let plan, let group, let review = snapshot.reviews[pageID], review.canConfirm,
              input(for: group, plan: plan, quality: effectivePolicy(for: group).imageQuality) == snapshot.input,
              let original = planStore.pendingPlan(id: planId),
              let index = original.groups.firstIndex(where: { $0.id == groupId }) else {
            versionError = "整理计划已变化，请重新核对版本。"
            return false
        }
        var updated = original
        var stamps = original.groups[index].confirmedVersionPages ?? [:]
        stamps[pageID] = confirmed ? review.stamp : nil
        updated.groups[index].confirmedVersionPages = stamps.isEmpty ? nil : stamps
        do {
            try planStore.saveEditedPlan(updated, original: original)
            return true
        } catch {
            versionError = error.localizedDescription
            return false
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

    private func headerCard(for g: PlanGroup, snapshot: WorkDetailInput.Snapshot?) -> some View {
        let source = DetailProductionSource(planID: planId, group: g)
        let countries = productionRegions.flatMap { $0.source == source ? $0.names : nil } ?? []
        let metadata = WorkDetailIdentification(year: g.year, countries: countries, tmdbID: g.tmdbId)
        return HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.15))
                TmdbImageView(
                    url: g.posterPath.flatMap { settings.imageUrl(path: $0, size: "w342") },
                    placeholderSystemName: g.kind == "tv" ? "tv" : "film", cardThumbnail: true,
                    thumbnailSize: CGSize(width: 82, height: 120)
                )
            }
            .frame(width: 82, height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text(g.title.isEmpty ? g.folderName : g.title)
                    .font(.title3.bold())
                    .lineLimit(2)

                WorkDetailIdentificationRow(metadata: metadata, spacing: 8)

                if let snapshot, snapshot.fileCount > 0 {
                    Text("已选 \(snapshot.selectedFileCount) / \(snapshot.fileCount) 个视频文件")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    WorkRecognitionBadges(confidence: g.confidence, multipleVersions: snapshot?.reviews.isEmpty == false)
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

    private func quickActionsCard(for g: PlanGroup, actions: [PlanAction]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("快捷调整")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

            VStack(spacing: 0) {
                let count = actions.filter { $0.op == "unmatched" && $0.blocked?.hasPrefix("命名冲突：") == true }.count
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
                        LazyHStack(spacing: 10) {
                            ForEach(showImages) { item in
                                VStack(spacing: 5) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.black.opacity(0.25))
                                        TmdbImageView(
                                            url: item.url,
                                            placeholderSystemName: item.placeholder,
                                            thumbnailSize: CGSize(width: item.isWide ? 128 : 78, height: 108)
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
                                let hasMetadata = page.episodes.contains { episodeMeta($0) != nil }
                                let anyThumb = page.episodes.contains { ep in
                                    if let raw = ep.thumbUrl, !raw.isEmpty { return true }
                                    if let sp = episodeMeta(ep)?.stillPath, !sp.isEmpty { return true }
                                    return false
                                }
                                if hasMetadata && !anyThumb {
                                    Label("当前剧集在 TMDB 暂无单集缩略图", systemImage: "info.circle")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }

                            LazyVStack(alignment: .leading, spacing: 12) {
                                ForEach(page.episodes) { ep in
                                    VStack(alignment: .leading, spacing: 12) {
                                        episodeDetailRow(group: g, page: page, ep: ep, eff: eff)
                                        if ep.id != page.episodes.last?.id { Divider() }
                                    }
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
                        placeholderSystemName: g.kind == "tv" ? "tv" : "film", cardThumbnail: true,
                        thumbnailSize: CGSize(width: 72, height: 106)
                    )
                    .transaction { $0.animation = nil }
                }
                .frame(width: 72, height: 106)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(pageTitle(page, group: g))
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
        let meta = episodeMeta(ep)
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
                                placeholderSystemName: "photo.tv",
                                thumbnailSize: CGSize(width: 96, height: 54)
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
                    title: pageTitle(page, group: g)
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

    private func pageTitle(_ page: DetailPage, group: PlanGroup) -> String {
        guard group.kind == "collection", let id = page.movieTmdbId else { return page.headerTitle }
        return movieMetas[id]?.title ?? page.headerTitle
    }

    private func resolvedPagePosterURL(group g: PlanGroup, page: DetailPage) -> URL? {
        let posterSize = effectivePolicy(for: g).imageQuality.posterSize
        if let raw = page.posterUrl, !raw.isEmpty, let u = URL(string: raw) { return u }
        if let s = page.seasonNumber, let sp = seasons[s]?.info?.posterPath, !sp.isEmpty {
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
    }

    private struct SeasonRequest: Equatable {
        let tvID: Int?
        let episodes: [Int: Set<Int>]

        init(tvID: Int?, page: DetailPage?) {
            self.tvID = tvID
            episodes = page?.metadataRequests ?? [:]
        }
    }

    private func episodeMeta(_ row: DetailEpisodeItem) -> EpisodeMeta? {
        guard let key = row.metaLookupKey else { return nil }
        return seasons[key.season]?.episodes[key.episode]
    }

    private func loadSeason(tvID: Int, page: DetailPage) async {
        let requests = page.metadataRequests
        for season in requests.keys.sorted() {
            guard !Task.isCancelled else { return }
            let existing = seasons[season]
            let missing = (requests[season] ?? []).filter { existing?.episodes[$0] == nil }
            guard !missing.isEmpty || existing?.info == nil else { continue }
            let result = await TmdbClient.shared.seasonPreview(tvId: tvID, season: season, requested: missing)
            guard !Task.isCancelled else { return }
            seasons[season] = .init(info: result.info ?? existing?.info,
                                    episodes: (existing?.episodes ?? [:]).merging(result.episodes) { _, new in new })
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
    let review: DetailVersionReview
    let confirmed: Bool
    let toggle: (PreviewWorkspaceScope.VersionOption) -> Void
    let setConfirmed: (Bool) -> Bool
    @ReduceDecorativeMotion private var reduceMotion
    @State private var expanded = false
    @State private var showingConfirmation = false

    var body: some View {
        let showAll = expanded && !confirmed
        let remaining = review.rows.count - review.selected.count
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("整理哪些版本").font(.subheadline.weight(.semibold))
                Spacer()
                Button(confirmed ? "重选" : "确认版本") {
                    if confirmed {
                        if setConfirmed(false) { expanded = true }
                    } else {
                        showingConfirmation = true
                    }
                }
                .font(.subheadline.weight(.medium))
                .buttonStyle(.borderless)
                .tint(review.canConfirm ? MMTheme.accent : Color.secondary)
                .disabled(!review.canConfirm)
                .frame(minHeight: 44)
            }
            Text(confirmed ? review.summary : (review.canConfirm ? "内容不同，可以多选" : "请至少选择 1 个版本"))
                .font(.caption)
                .foregroundStyle(review.canConfirm ? Color.secondary : MMTheme.redErr)
                .padding(.bottom, 10)
            Text(review.shared)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            VStack(spacing: 6) {
                ForEach(review.visibleRows(expanded: expanded, confirmed: confirmed)) { row in
                    if confirmed {
                        versionRow(row)
                            .accessibilityElement(children: .combine)
                    } else {
                        Button { toggle(row.option) } label: { versionRow(row) }
                            .buttonStyle(.plain)
                            .disabled(!row.option.canSelect)
                            .accessibilityAddTraits(row.option.selected ? .isSelected : [])
                    }
                }
            }
            .padding(.top, 6)
            if !confirmed && (showAll || remaining > 0) {
                Button {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text(showAll ? "收起" : "其余 \(remaining) 个版本")
                        Image(systemName: showAll ? "chevron.up" : "chevron.down").font(.caption.bold())
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .font(.subheadline.weight(.medium))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(MMTheme.accent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 5)
        .padding(.bottom, 10)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        .onChange(of: review.stamp) { _, _ in showingConfirmation = false }
        .sheet(isPresented: $showingConfirmation) {
            VersionConfirmationSheet(review: review) {
                if setConfirmed(true) { expanded = false }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func versionRow(_ row: DetailVersionReview.Row) -> some View {
        let option = row.option
        return HStack(spacing: 10) {
            if !confirmed {
                Image(systemName: option.selected ? "checkmark.square.fill" : "square")
                    .font(.title3).foregroundStyle(option.selected ? MMTheme.accent : .secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    Text("\(option.fileCount) 个文件")
                    if let range = row.episodeRange { Text(range) }
                    if option.id == review.recommendation {
                        Text("推荐").fontWeight(.medium).foregroundStyle(.green)
                    }
                }
                .foregroundStyle(.secondary)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                Text(option.path).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            Text(option.sizeLabel ?? "大小未知")
                .font(.caption.weight(.semibold)).monospacedDigit()
                .layoutPriority(1)
        }
        .frame(minHeight: 44)
        .padding(10)
        .background(option.selected ? MMTheme.accent.opacity(0.10) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }
}

private struct VersionConfirmationSheet: View {
    let review: DetailVersionReview
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("确认整理版本").font(.headline).accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("此影片将整理以下版本，共 \(review.fileCount) 个文件（\(review.size)）")
                        .font(.subheadline).foregroundStyle(.secondary)
                    ForEach(review.selected) { row in
                        HStack {
                            Text(row.title).fontWeight(.medium)
                            Spacer()
                            Text("\(row.option.fileCount) 个文件").foregroundStyle(.secondary)
                        }
                        .font(.subheadline)
                        .accessibilityElement(children: .combine)
                    }
                    if review.hasOverlap {
                        Text("重复的剧集会按多版本分别保留。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 12) {
                Button(role: .cancel) { dismiss() } label: {
                    Text("取消").frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
                Button {
                    confirm()
                    dismiss()
                } label: {
                    Text("确认").frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!review.canConfirm)
            }
            .buttonBorderShape(.capsule)
            .tint(MMTheme.accent)
        }
        .padding(20)
        .padding(.top, 8)
    }
}

private struct EpisodeNumberLabel: View, Equatable {
    let preview: EpisodeNumberPreview
    @State private var resolved: (input: EpisodeNumberPreview, label: String)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.preview == rhs.preview }

    var body: some View {
        Text(verbatim: resolved?.input == preview ? (resolved?.label ?? " ") : " ")
            .task(id: preview) {
                guard resolved?.input != preview, !Task.isCancelled else { return }
                let label = await Self.resolve(preview)
                if !Task.isCancelled { resolved = (preview, label) }
            }
    }

    nonisolated private static func resolve(_ preview: EpisodeNumberPreview) async -> String {
        preview.label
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
