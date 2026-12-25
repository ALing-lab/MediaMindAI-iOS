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
    @AppStorage("mediaDetail.switchedSeason") private var switchedSeason = false
    @AppStorage("mediaDetail.switchedMovie") private var switchedMovie = false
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
    @State private var localPreview: (source: DetailProductionSource, value: TmdbDetailPreview)?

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
                               posterURL: g.posterPath.flatMap { settings.imageUrl(path: $0, size: "w342")?.absoluteString },
                               showManagedArchive: !plan.archiveTargetWasCleared(settings.archiveTargets[plan.accountId]))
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
                let detailSource = DetailProductionSource(planID: planId, group: g)
                let input = self.input(for: g, plan: plan, quality: eff.imageQuality)
                // 同一作品改勾选时保留滚动位置，旧按钮在新快照就绪前不能提交。
                let snapshot = prepared.flatMap { previous in
                    let old = previous.input
                    return old.primary.id == input.primary.id && old.group.kind == g.kind
                        && old.showManagedArchive == input.showManagedArchive
                        && old.group.tmdbId == g.tmdbId && old.related.map(\.id) == input.related.map(\.id)
                        ? previous : nil
                }
                let actions = snapshot?.actions ?? []
                let pageList = snapshot?.pages ?? []
                let pageIDs = snapshot?.pageIDs ?? []
                let safeIndex = CollectionDetailSequence.index(in: pageIDs, selectedID: currentPageID)
                let page = pageList.indices.contains(safeIndex) ? pageList[safeIndex] : nil
                let empty = page.map { snapshot?.needsVersionSelection(for: $0.id) == true } ?? false
                let seasonRequest = snapshot.flatMap { state in
                    !empty && state.requests.indices.contains(safeIndex) ? SeasonRequest(tvID: g.tmdbId, episodes: state.requests[safeIndex]) : nil
                }
                let mainPoster = snapshot?.assets.poster
                let mainPosterKey = artworkPreviewKey(mainPoster, quality: eff.imageQuality)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headerCard(for: g, snapshot: snapshot)
                        if let page, let snapshot, let review = snapshot.reviews[page.id] {
                            DetailVersionCard(review: review, confirmed: g.confirmedVersionPages?[page.id] == review.stamp,
                                initiallyExpanded: pageIDs.count > 1 && snapshot.reviews.count == 1,
                                toggle: { chooseVersion($0, snapshot: snapshot) },
                                setConfirmed: { setConfirmation($0, pageID: page.id, snapshot: snapshot) })
                                .disabled(snapshot.input != input)
                                .id(page.id)
                                .transition(reduceMotion ? .opacity : .modifier(
                                    active: VersionCardReveal(progress: 0), identity: VersionCardReveal(progress: 1)))
                        }
                        if let snapshot {
                            if !empty {
                                Group {
                                    quickActionsCard(for: g, actions: actions)
                                    if g.kind != "unmatched" {
                                        organizationPlanCard(for: g, plan: plan, snapshot: snapshot)
                                    }
                                    baseAssetsCard(for: g, eff: eff, assets: snapshot.assets, pageList: pageList)
                                }
                                .transition(VersionChangeMotion.transition(reduceMotion))
                            }
                            // 清空一季或一部时仍可切往其他页，版本选择卡始终留在原处。
                            if pageList.count > 1 || (!empty && !pageList.isEmpty) {
                                pagedContentSection(group: g, eff: eff, snapshot: snapshot, safeIndex: safeIndex,
                                                    showDetails: !empty)
                                    .transition(VersionChangeMotion.transition(reduceMotion))
                            }
                        } else {
                            ProgressView().frame(maxWidth: .infinity).padding()
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .background(ScanInk.background.ignoresSafeArea())
                .softTopScrollEdge()
                .onChange(of: "\(planId)|\(g.id)|\(g.kind)|\(g.tmdbId ?? 0)") { _, _ in
                    seasons.removeAll()
                    movieMetas.removeAll()
                    resolvedMainPoster = nil
                    fetchedClearlogoPath = nil
                    fetchedBackdropPath = nil
                    currentPageID = nil
                }
                .task(id: detailSource) {
                    // 仅在内存未命中时异步读本地缓存，不等进场动画或分集数据。
                    guard let source = detailSource, detailPreview(for: g) == nil,
                          let value = await TmdbClient.shared.cachedDetailPreview(kind: source.kind, id: source.tmdbID),
                          !Task.isCancelled, let current = group,
                          source == DetailProductionSource(planID: planId, group: current) else { return }
                    localPreview = (source, value)
                }
                .task(id: input) {
                    guard prepared?.input != input, let result = await input.prepare(), !Task.isCancelled else { return }
                    if let page, prepared?.input.primary.id == result.input.primary.id,
                       prepared?.reviews[page.id]?.stamp != result.reviews[page.id]?.stamp {
                        withAnimation(VersionChangeMotion.animation(reduceMotion)) { prepared = result }
                    } else {
                        prepared = result
                    }
                }
                .task(id: detailAppeared ? seasonRequest : nil) {
                    guard detailAppeared, let seasonRequest, let tid = seasonRequest.tvID, tid > 0 else { return }
                    await loadSeason(tvID: tid, requests: seasonRequest.episodes)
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
        if confirmed { updated.groups[index].versionWorkDeselected = nil }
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
        let countries = detailPreview(for: g)?.expanded ?? []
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
                        .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(snapshot.selectedFileCount)))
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

    // MARK: - 3. 整理计划与基础素材

    private func organizationPlanCard(for g: PlanGroup, plan: ScrapePlan, snapshot: WorkDetailInput.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("整理计划")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)

            VStack(alignment: .leading, spacing: 10) {
                DetailDirectoryTree(plan: snapshot.folderPlan)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    PlannedArchivePathsView(pages: snapshot.pages, group: g, actions: snapshot.actions,
                        hasArchiveTarget: plan.hasConfiguredArchiveTarget,
                        currentArchiveConfigured: settings.archiveTargets[plan.accountId] != nil, accountId: plan.accountId,
                        showManagedArchive: snapshot.input.showManagedArchive,
                        existingArchivePath: LibraryDestination.existingArchivePath(for: g, actions: snapshot.actions, plan: plan),
                        collectionArchive: snapshot.collectionArchive)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MMTheme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    @ViewBuilder
    private func baseAssetsCard(for g: PlanGroup, eff: EffectivePolicy, assets: WorkDetailInput.BaseAssets, pageList: [DetailPage]) -> some View {
        let showImages = buildBaseArtworkItems(for: g, eff: eff, assets: assets, pageList: pageList)
        let mainNfo = assets.nfo
        let incremental = assets.incremental
        let showMainNfo = g.kind != "unmatched" && eff.scrapeEnabled && eff.writeNfo && (mainNfo != nil || (g.tmdbId != nil && g.standaloneSeason == nil && g.sharedSeasonRootId == nil && !incremental))
        if showMainNfo || !showImages.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("基础信息与素材")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)

                VStack(alignment: .leading, spacing: 12) {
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

                    // 真实海报 / 背景图 / Logo 横向展示
                    if !showImages.isEmpty {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 10) {
                                ForEach(showImages) { item in
                                    artworkTile(item)
                                }
                            }
                            .scrollTargetLayout()
                            .animation(VersionChangeMotion.animation(reduceMotion), value: showImages.map(\.id))
                        }
                        .scrollIndicators(.hidden)
                        .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(g.id)
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func artworkTile(_ item: BaseArtworkItem) -> some View {
        let width: CGFloat = item.isWide ? 128 : 78
        return VStack(spacing: 5) {
            ZStack {
                Color.black.opacity(0.25)
                TmdbImageView(url: item.url, placeholderSystemName: item.placeholder,
                              thumbnailSize: CGSize(width: width, height: 108))
            }
            .frame(width: width, height: 108)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
            if let title = item.title {
                Text(title).fontWeight(.medium)
            }
            Text(item.fileName)
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
        }
        .font(.caption2)
        .lineLimit(1)
        .frame(width: width)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    // MARK: - 4. 下方可左滑切换的季卡 / 系列电影卡（完整海报 + 季目录/季NFO + 每集详情）

    private func pagedContentSection(
        group g: PlanGroup,
        eff: EffectivePolicy,
        snapshot: WorkDetailInput.Snapshot,
        safeIndex: Int,
        showDetails: Bool
    ) -> some View {
        let pageList = snapshot.pages
        let page = pageList[safeIndex]
        func select(_ index: Int) {
            guard pageList.indices.contains(index), index != safeIndex else { return }
            AppHaptics.segmentChanged()
            if g.kind == "tv" { switchedSeason = true }
            else if g.kind == "collection" { switchedMovie = true }
            pageSlideForward = index > safeIndex
            withAnimation(VersionChangeMotion.animation(reduceMotion)) { currentPageID = pageList[index].id }
        }
        return VStack(alignment: .leading, spacing: 10) {
            if pageList.count > 1 {
                WorkControlBar(interactive: true) {
                    WorkPageSelector(tabs: snapshot.tabs, currentIndex: safeIndex, markVersions: true,
                                     movieTitle: { pageTitle(pageList[$0], group: g) }, select: select)
                } menu: { EmptyView() }
            }

            if showDetails {
                // 当前季 / 当前部电影完整卡片（支持左右滑动切换，带定向滑动过渡动画）
                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 14) {
                        pageHeaderBlock(group: g, page: page, eff: eff, canSwitch: pageList.count > 1)

                        if !page.episodes.isEmpty {
                            let uniqEpCount = snapshot.tabs[safeIndex].episodes ?? 0
                            Divider()
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text(g.kind == "tv" ? "分集明细" : "文件明细")
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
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

                                episodeRows(group: g, page: page, count: uniqEpCount, eff: eff)
                            }
                        }
                    }
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    // 海报可能在翻页途中载入，让整张卡片共用同一段位移。
                    .geometryGroup()
                    .id(page.id)
                    .transition(reduceMotion ? .opacity : .asymmetric(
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
                .transition(VersionChangeMotion.transition(reduceMotion))
            }
        }
    }

    @ViewBuilder
    private func episodeRows(group: PlanGroup, page: DetailPage, count: Int, eff: EffectivePolicy) -> some View {
        let collapsible = group.kind == "tv" && count > 1
        let visible = collapsible ? page.firstEpisodeFileCount : page.episodes.count
        LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(page.episodes.prefix(visible)) { ep in
                episodeDetailRow(group: group, page: page, ep: ep, eff: eff)
                if ep.id != page.episodes.last?.id { Divider() }
            }
        }
        if collapsible {
            DetailDisclosure { expanded in
                Text(expanded ? "收起分集明细" : "查看全部 \(count) 集")
                    .foregroundStyle(MMTheme.accent)
                    .font(.subheadline.weight(.medium))
            } detail: {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(page.episodes.dropFirst(visible)) { ep in
                        episodeDetailRow(group: group, page: page, ep: ep, eff: eff)
                        if ep.id != page.episodes.last?.id { Divider() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func pageHeaderBlock(group g: PlanGroup, page: DetailPage, eff: EffectivePolicy, canSwitch: Bool) -> some View {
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
                    .id(posterURL)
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
            if canSwitch && (g.kind == "tv" ? !switchedSeason : g.kind == "collection" && !switchedMovie) {
                DetailSwipeHint(tv: g.kind == "tv")
            }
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

    private func buildBaseArtworkItems(for g: PlanGroup, eff: EffectivePolicy, assets: WorkDetailInput.BaseAssets, pageList: [DetailPage]) -> [BaseArtworkItem] {
        guard g.kind != "unmatched", eff.scrapeEnabled else { return [] }
        if (g.standaloneSeason != nil || g.sharedSeasonRootId != nil || assets.incremental)
            && !assets.hasMainArtwork { return [] }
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
            let act = assets.poster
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
            let fanartActs = assets.fanart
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
            let act = assets.clearlogo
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
        if let raw = page.posterUrl, !raw.isEmpty, let u = URL(string: raw) { return u }
        if let number = page.seasonNumber {
            // 季卡只用本季海报。缩略图沿用列表缓存，归档画质由素材策略决定。
            let path = seasons[number]?.info?.posterPath.flatMap { $0.isEmpty ? nil : $0 }
                ?? detailPreview(for: g)?.seasonPosters[number]
            return path.flatMap { settings.imageUrl(path: $0, size: CardPosterSize.grid.token) }
        }
        let posterSize = effectivePolicy(for: g).imageQuality.posterSize
        if let mid = page.movieTmdbId, let mp = movieMetas[mid]?.posterPath, !mp.isEmpty {
            return settings.imageUrl(path: mp, size: posterSize)
        }
        // 单部海报尚未返回时显示占位，避免把合集海报误当成每部电影的海报。
        if g.kind == "collection" { return nil }
        return g.posterPath.flatMap { settings.imageUrl(path: $0, size: posterSize) }
    }

    private func detailPreview(for group: PlanGroup) -> TmdbDetailPreview? {
        guard let source = DetailProductionSource(planID: planId, group: group) else { return nil }
        if let localPreview, localPreview.source == source { return localPreview.value }
        return TmdbClient.shared.memoryDetailPreview(kind: source.kind, id: source.tmdbID)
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
                if detail != nil, let source = DetailProductionSource(planID: planId, group: g),
                   let value = TmdbClient.shared.memoryDetailPreview(kind: source.kind, id: tid) {
                    localPreview = (source, value)
                }
            }
        }
    }

    private struct SeasonRequest: Equatable {
        let tvID: Int?
        let episodes: [Int: Set<Int>]
    }

    private func episodeMeta(_ row: DetailEpisodeItem) -> EpisodeMeta? {
        guard let key = row.metaLookupKey else { return nil }
        return seasons[key.season]?.episodes[key.episode]
    }

    private func loadSeason(tvID: Int, requests: [Int: Set<Int>]) async {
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

/// 与识别结果页共用箭头、裁剪布局和缓动。只让箭头和裁剪区跟随每一帧更新。
private struct DetailDisclosure<Label: View, Detail: View>: View {
    @ReduceDecorativeMotion private var reduceMotion
    @State private var expanded: Bool
    @State private var closing = false
    @State private var movement = MediaPageMovement()
    let label: (Bool) -> Label
    let detail: () -> Detail

    init(initiallyExpanded: Bool = false, @ViewBuilder label: @escaping (Bool) -> Label,
         @ViewBuilder detail: @escaping () -> Detail) {
        _expanded = State(initialValue: initiallyExpanded)
        self.label = label
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                let start = movement.position ?? (expanded ? 1 : 0)
                expanded.toggle()
                closing = !expanded
                movement.settle(from: start, to: expanded ? 1 : 0, animated: !reduceMotion,
                                timing: .materialCards) { closing = false }
            } label: {
                HStack(spacing: 6) {
                    label(expanded)
                    CardDisclosureChevron(progress: expanded ? 1 : 0, movement: movement)
                        .foregroundStyle(MMTheme.accent)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded || closing {
                CardDetailReveal(movement: movement, expanded: expanded) { detail() }
                    .clipped()
            }
        }
        .onDisappear {
            movement.reset()
            closing = false
        }
    }
}

private struct DetailDirectoryTree: View {
    let plan: DetailFolderPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(plan.title).font(.subheadline.weight(.semibold))
            if plan.rows.isEmpty {
                folderLabel
            } else {
                DetailDisclosure(initiallyExpanded: true) { _ in
                    folderLabel
                } detail: {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(plan.rows) { row in
                            HStack(spacing: 8) {
                                // 连接线随行高变化，长片名和大字号下不截断。
                                VStack(spacing: 0) {
                                    Rectangle()
                                    Rectangle().fill(row.id == plan.rows.last?.id ? Color.clear : Color.secondary.opacity(0.38))
                                }
                                .foregroundStyle(Color.secondary.opacity(0.38))
                                .frame(width: 1)
                                .overlay(alignment: .leading) {
                                    Rectangle().fill(Color.secondary.opacity(0.38)).frame(width: 10, height: 1)
                                }
                                .accessibilityHidden(true)
                                Image(systemName: "folder.fill")
                                    .padding(.leading, 8)
                                    .foregroundStyle(row.highlighted ? MMTheme.accent : Color.secondary)
                                Text(row.name).lineLimit(2).truncationMode(.middle)
                                Spacer(minLength: 0)
                                Text(row.detail)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(row.highlighted ? MMTheme.accent : Color.secondary)
                                    .layoutPriority(1)
                            }
                            .font(.subheadline)
                            .frame(minHeight: 30)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.leading, 10)
                    .padding(.top, 4)
                }
            }
        }
    }

    private var folderLabel: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "folder.fill").font(.title3).foregroundStyle(MMTheme.accent)
            VStack(alignment: .leading, spacing: 3) {
                Text(plan.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                if !plan.originals.isEmpty {
                    Text("原目录：\(plan.originals)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
        }
    }
}

private struct DetailSwipeHint: View {
    let tv: Bool
    @ReduceDecorativeMotion private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var symbol: some View {
        HStack(spacing: 2) {
            Image(systemName: "chevron.left")
            Image(systemName: "hand.point.up.left.fill")
        }
        .font(.callout)
    }

    var body: some View {
        VStack(spacing: 5) {
            if reduceMotion || scenePhase != .active {
                symbol
            } else {
                symbol.phaseAnimator([false, true]) { view, shifted in
                    view.offset(x: shifted ? -7 : 0)
                } animation: { _ in .easeInOut(duration: 0.85) }
            }
            Text(tv ? "左滑切季" : "左滑切换").font(.caption2)
        }
        .foregroundStyle(MMTheme.accent)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tv ? "向左滑动切换下一季" : "向左滑动切换下一部")
    }
}

// MARK: - 内部视图模型

struct DetailProductionSource: Equatable {
    let language = AppSettings.shared.tmdbLanguage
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

/// 切页只改变当前版本面板的可见高度，行内容按原尺寸排版。
private struct VersionCardReveal: ViewModifier, Animatable {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        EpisodeDetailReveal(progress: progress) { content }
            .clipped()
            .opacity(Double(progress))
            .allowsHitTesting(progress >= 1)
    }
}

private struct DetailVersionCard: View {
    let review: DetailVersionReview
    let confirmed: Bool
    let initiallyExpanded: Bool
    let toggle: (PreviewWorkspaceScope.VersionOption) -> Void
    let setConfirmed: (Bool) -> Bool
    @ReduceDecorativeMotion private var reduceMotion
    @State private var expanded: Bool?
    @State private var showingConfirmation = false

    var body: some View {
        let showAll = (expanded ?? initiallyExpanded) && !confirmed
        let remaining = review.rows.count - review.selected.count
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("整理哪些版本").font(.subheadline.weight(.semibold))
                Spacer()
                Button(confirmed ? "重选" : "确认版本") {
                    if confirmed {
                        if setConfirmed(false) {
                            withAnimation(VersionChangeMotion.animation(reduceMotion)) { expanded = true }
                        }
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
            Text(confirmed ? review.summary : (review.canConfirm ? "内容不同，可以多选" : "你至少选择一个版本才能为该影片建立整理预计划。"))
                .contentTransition(.opacity)
                .fixedSize(horizontal: false, vertical: true)
                .font(.caption)
                .foregroundStyle(review.canConfirm ? Color.secondary : MMTheme.accent)
                .padding(.bottom, 10)
            Text(review.shared)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            VStack(spacing: 6) {
                ForEach(review.visibleRows(expanded: showAll, confirmed: confirmed)) { row in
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
            if !confirmed && remaining > 0 {
                Button {
                    withAnimation(VersionChangeMotion.animation(reduceMotion)) { expanded = !showAll }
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
        .animation(VersionChangeMotion.animation(reduceMotion), value: confirmed)
        .onChange(of: review.stamp) { _, _ in showingConfirmation = false }
        .sheet(isPresented: $showingConfirmation) {
            VersionConfirmationSheet(review: review) {
                if setConfirmed(true) {
                    withAnimation(VersionChangeMotion.animation(reduceMotion)) { expanded = false }
                }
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
                    .contentTransition(.opacity)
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
                            PlannedArchivePathsView(pages: [], group: work, actions: actions,
                                hasArchiveTarget: proposed.hasConfiguredArchiveTarget,
                                currentArchiveConfigured: AppSettings.shared.archiveTargets[proposed.accountId] != nil,
                                accountId: proposed.accountId,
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
