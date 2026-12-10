import SwiftUI
import UIKit

/// 识别结果预览、作品策略调整、冲突预警、批量手动修正与保留区。
public struct PreviewTabView: View {
    public let onStartExecution: () -> Void
    private let planId: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ScaledMetric(relativeTo: .footnote) private var expandedCapsuleHeight: CGFloat = 32
    @ScaledMetric(relativeTo: .footnote) private var capsuleFontSize: CGFloat = 13
    @State private var showSearch = false
    @State private var wantsSearchFocus = false
    @FocusState private var searchFocused: Bool

    public init(planId: String, onStartExecution: @escaping () -> Void = {}) {
        self.planId = planId
        self.onStartExecution = onStartExecution
    }

    @State private var planStore = PlanAndTaskStore.shared
    @State private var resultHeights: [Bool: CGFloat] = [:]
    @State private var resultViewport: CGFloat = 0
    @State private var resultHeaderHeight: CGFloat = 0
    @State private var settledManualTab = false
    @State private var resultMotion = PageMotion()
    @State private var manualTab = false
    @State private var detailGroup: PlanGroup?
    private struct RematchRequest: Identifiable {
        let id = UUID()
        let groups: [PlanGroup]
        let season: Int?
    }

    @State private var rematchRequest: RematchRequest?
    @State private var rematchApplying = false
    @State private var rematchError: String?
    @State private var editingStrategyGroup: PlanGroup?
    @State private var strategyEpisodeGroups: [TmdbEpisodeGroupSummary] = []
    @State private var strategyLoadEpoch = 0
    @State private var strategyApplying = false
    @State private var strategyError: String?
    @State private var categoryFilter: String?
    @State private var searchQuery = ""
    @State private var capsuleReturnProgress: CGFloat?
    @State private var copyReceipt: UUID?
    private var copiedTaskIdentifier: Bool { copyReceipt != nil }
    @State private var filmPolicyRequest: FilmPolicyRequest?
    @State private var batchScrapeEdit: BatchScrapeEdit?
    @State private var batchScrapeNotice: String?
    @State private var showingNamingConflicts = false
    @State private var changeReviewError: String?
    @State private var changeSummary: ExecutionChangeSummary?
    @State private var showRenameScope = false
    @State private var renameScopeError: String?
    @State private var batchSelectedManualIds: Set<String> = []
    @State private var errorMsg: String?

    private var activePlan: ScrapePlan? {
        planStore.pendingPlans.first { $0.id == planId }
    }

    private var compactCapsuleHeight: CGFloat { max(27, expandedCapsuleHeight - 5) }
    private var topBarHeight: CGFloat { max(52, compactCapsuleHeight + 12) }
    private var tabReturnAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.34) }

    private var previewPageContent: some View {
        Group {
            if let plan = activePlan {
                let ready = plan.groups.filter { !$0.needsManualMatchReview }
                let manual = plan.groups.filter(\.needsManualMatchReview)
                let readyGroups = PreviewSectionGrouping.sections(plan: plan, groups: ready, bySource: false)
                let readySections = visibleSections(readyGroups, isManual: false)
                let manualSections = visibleSections(PreviewSectionGrouping.sections(plan: plan, groups: manual, bySource: false), isManual: true)
                let submitted = Set(plan.submittedActionIds ?? [])
                let actionsByGroup = Dictionary(grouping: plan.actions.filter { !submitted.contains($0.id) }, by: \.groupId)
                let moviePreviews = PreviewVersions.moviePreviews(plan: plan, actionsByGroup: actionsByGroup)
                let categories = manualTab ? [] : readyGroups.map(\.title)
                let visibleIds = Set((manualTab ? manualSections : readySections).flatMap { $0.groups.map(\.id) })
                let settings = AppSettings.shared
                let archiveCleared = plan.archiveTargetWasCleared(settings.archiveTargets[plan.accountId])
                let archiveConfigured = settings.policies(for: plan.accountId).hasArchiveTarget(for: plan.accountId)
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(spacing: 12) {
                            previewHeader
                                .id(PreviewScrollAnchor.top)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { resultHeaderHeight = $0 }
                            InlineSegmentedPager(pages: [false, true], selection: $manualTab, initialHeight: 300, motion: resultMotion, didSettle: { settledManualTab = $0 },
                                didMeasure: { resultHeights[$0] = $1 }) { isManual in
                                let sections = isManual ? manualSections : readySections
                                LazyVStack(alignment: .leading, spacing: 12) {
                                    if !isManual, let categoryFilter {
                                        categoryChip(categoryFilter).padding(.horizontal, 20)
                                    }
                                    previewWarnings(plan, archiveCleared: archiveCleared, isManual: isManual)
                                    if sections.isEmpty {
                                        ContentUnavailableView(
                                            isManual && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                                ? "没有待手动识别的项目" : "暂无匹配作品",
                                            systemImage: "magnifyingglass"
                                        )
                                    }
                                    resultCards(plan: plan, sections: sections, isManual: isManual, actionsByGroup: actionsByGroup,
                                                moviePreviews: moviePreviews, showManagedArchive: !archiveCleared,
                                                currentArchiveConfigured: archiveConfigured)
                                    taskIdentifier(plan)
                                }
                                .padding(.bottom, 12)
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height - $0.safeAreaInsets.top - $0.safeAreaInsets.bottom } action: { resultViewport = $0 }
                    .overlayPreferenceValue(PreviewHeaderAnchors.self) { anchors in
                        GeometryReader { geometry in
                            if let header = anchors.header, let capsule = anchors.capsule {
                                let layout = PreviewCapsuleLayout(
                                    capsuleFrame: geometry[capsule], headerTop: geometry[header].minY,
                                    viewportWidth: geometry.size.width, topBarHeight: topBarHeight,
                                    compactHeight: compactCapsuleHeight,
                                    returnProgress: capsuleReturnProgress
                                )
                                previewTopBar(blur: layout.progress)
                                PreviewStatusCapsule(
                                    manualSelected: manualTab, motion: resultMotion,
                                    onPageMovement: { position in
                                        if position == nil, capsuleReturnProgress == nil {
                                            capsuleReturnProgress = layout.progress
                                        } else if position == settledManualTab, manualTab == settledManualTab {
                                            capsuleReturnProgress = nil
                                        }
                                    },
                                    readyCount: ready.count,
                                    manualCount: manual.count,
                                    trackHeight: layout.height,
                                    fontSize: capsuleFontSize - layout.progress
                                ) { requested in
                                    guard requested != manualTab else { return }
                                    capsuleReturnProgress = requested == settledManualTab ? nil : layout.progress
                                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { manualTab = requested }
                                }
                                .frame(width: layout.width)
                                .position(x: geometry.size.width / 2, y: layout.centerY)
                            } else {
                                previewTopBar(blur: 0)
                            }
                        }
                    }
                    .onChange(of: categoryFilter) { _, _ in scroll.scrollTo(PreviewScrollAnchor.top, anchor: .top) }
                    .onChange(of: settledManualTab) { _, selected in
                        guard let height = resultHeights[selected], height + resultHeaderHeight + 12 <= resultViewport + 1 else {
                            capsuleReturnProgress = nil
                            return
                        }
                        scroll.scrollTo(PreviewScrollAnchor.top, anchor: .top)
                        guard let progress = capsuleReturnProgress, progress > 0, !reduceMotion else {
                            capsuleReturnProgress = nil
                            return
                        }
                        withAnimation(tabReturnAnimation, completionCriteria: .removed) {
                            capsuleReturnProgress = 0
                        } completion: {
                            if manualTab == selected && capsuleReturnProgress == 0 {
                                capsuleReturnProgress = nil
                            }
                        }
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        if showSearch {
                            searchKeyboardBar(categories: categories)
                        }
                        if !searchFocused {
                            bottomActions(plan: plan, manual: manual, visibleIds: visibleIds)
                        }
                    }
                }
            } else {
                ContentUnavailableView("暂无待执行内容", systemImage: "film",
                    description: Text("任务可能已取消或已提交执行，请返回任务中心查看。"))
                    .overlay(alignment: .topLeading) {
                        previewBackButton
                            .padding(.horizontal, 20)
                            .frame(height: topBarHeight)
                    }
            }
        }
        .background {
            ZStack(alignment: .top) {
                Color(.systemGroupedBackground).ignoresSafeArea()
                TopAmbientGlow()
            }
        }
    }

    public var body: some View {
        NavigationStack {
            previewPageContent
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(.hidden, for: .tabBar)
            .navigationDestination(item: $detailGroup) { group in
                previewDetail(for: group)
            }
            .onDisappear(perform: endSearchEditing)
            .sheet(item: $rematchRequest, onDismiss: {
                rematchApplying = false
                rematchError = nil
            }) { request in
                rematchSheet(for: request)
                    .interactiveDismissDisabled(rematchApplying)
            }
            .sheet(item: $editingStrategyGroup) { grp in
                EpisodeStrategySheet(
                    current: EpisodeStrategy.fromId(grp.episodeStrategy),
                    applying: strategyApplying,
                    error: strategyError,
                    episodeGroups: strategyEpisodeGroups,
                    selectedEpisodeGroupId: grp.episodeGroupId,
                    onConfirm: { picked in
                        applyEpisodeStrategy(group: grp, strategy: picked, episodeGroupId: nil)
                    },
                    onSelectEpisodeGroup: { gid in
                        applyEpisodeStrategy(group: grp, strategy: EpisodeStrategy.fromId(grp.episodeStrategy), episodeGroupId: gid)
                    }
                )
            }
            .sheet(item: $filmPolicyRequest) { request in
                NavigationStack {
                    FilmPolicyScreen(group: request.group, snapshot: request.baseline, hasArtworkInventory: request.hasArtworkInventory) { override, previous in
                        try applyFilmPolicy(request, override: override, previous: previous)
                    }
                }
            }
            .sheet(isPresented: $showingNamingConflicts) {
                if let plan = activePlan { NamingConflictDetails(plan: plan) }
            }
            .sheet(item: $changeSummary) { summary in
                ExecutionChangeSheet(summary: summary)
            }
            .sheet(isPresented: $showRenameScope, onDismiss: { renameScopeError = nil }) {
                renameScopeReview
            }
            .sheet(item: $batchScrapeEdit, onDismiss: { batchScrapeNotice = nil }) { edit in
                batchScrapeReview(edit)
            }
            .alert("批量调整", isPresented: Binding(
                get: { batchScrapeEdit == nil && batchScrapeNotice != nil },
                set: { if !$0 { batchScrapeNotice = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(batchScrapeNotice ?? "")
            }
        }
    }

    private var previewHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("识别结果")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Color.clear
                .frame(height: expandedCapsuleHeight)
                .anchorPreference(key: PreviewHeaderAnchors.self, value: .bounds) { anchor in
                    PreviewHeaderAnchors.Value(capsule: anchor)
                }
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 20)
        .padding(.top, topBarHeight + 6)
        .transformAnchorPreference(key: PreviewHeaderAnchors.self, value: .bounds) { value, anchor in
            value.header = anchor
        }
    }

    private var previewBackButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "chevron.left")
                .foregroundStyle(Color(uiColor: .label))
                .modifier(PreviewNavigationButtonSurface())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("返回任务中心")
    }

    private func previewTopBar(blur: CGFloat) -> some View {
        HStack {
            previewBackButton
            Spacer()
            searchButton
        }
        .padding(.horizontal, 20)
        .frame(height: topBarHeight)
        .background(alignment: .top) {
            Group {
                if reduceTransparency {
                    Color(uiColor: .systemGroupedBackground)
                } else {
                    Rectangle().fill(.ultraThinMaterial)
                }
            }
            .mask(alignment: .top) {
                VStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 14)
                }
            }
            .padding(.bottom, -14)
            .ignoresSafeArea(.container, edges: .top)
            .opacity(Double(blur))
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func previewWarnings(_ plan: ScrapePlan, archiveCleared: Bool, isManual: Bool) -> some View {
        if !isManual {
            let conflicts = ConflictDetector.detect(in: plan.actions)
            if let conflict = conflicts.first {
                Button {
                    showingNamingConflicts = true
                } label: {
                    Label("检测到 \(conflicts.count) 处命名冲突（如：\(conflict.targetName)），查看来源", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange).multilineTextAlignment(.leading)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
            }
            if !plan.renameOnlyGroupIds.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if let renameWarning = renameOnlyWarning(in: plan) {
                        Label(renameWarning, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Button("查看和勾选改名操作", systemImage: "list.bullet") { showRenameScope = true }
                        .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 20)
            }
            let submitted = Set(plan.submittedActionIds ?? [])
            if archiveCleared && plan.actions.contains(where: {
                !$0.done && !submitted.contains($0.id) && AdaptiveDirectoryPlanner.isManagedArchiveAction($0)
            }) {
                Label("此账号的归档目录设置已清除，请重新扫描以更新归档相关操作", systemImage: "archivebox")
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal, 20)
            } else if !archiveCleared {
                if plan.hasUnverifiedArchiveActions {
                    Label(AdaptiveDirectoryPlanner.unverifiedTargetMessage, systemImage: "folder.badge.questionmark")
                        .font(.caption).foregroundStyle(.orange).padding(.horizontal, 20)
                }
                if let archiveError = plan.flags.first(where: { $0.hasPrefix("自适应目录：无法读取") }) {
                    Label(archiveError, systemImage: "folder.badge.questionmark")
                        .font(.caption).foregroundStyle(.orange).padding(.horizontal, 20)
                }
            }
        }
        if let errorMsg {
            Text(errorMsg).font(.footnote).foregroundStyle(MMTheme.redErr).padding(.horizontal, 20)
        }
    }

    private func taskIdentifier(_ plan: ScrapePlan) -> some View {
        Button {
            UIPasteboard.general.string = plan.id
            copyReceipt = UUID()
        } label: {
            Label(copiedTaskIdentifier ? "已复制任务 ID" : "任务 ID：\(plan.id) · \(plan.uniqueMediaCount) 部作品", systemImage: copiedTaskIdentifier ? "checkmark" : "doc.on.doc")
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: copiedTaskIdentifier)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .task(id: copyReceipt) {
            guard let receipt = copyReceipt else { return }
            do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
            if copyReceipt == receipt { copyReceipt = nil }
        }
        .accessibilityHint(copiedTaskIdentifier ? "已复制任务 ID" : "复制任务 ID")

    }

    private var searchButton: some View {
        Button {
            if showSearch {
                closeSearch()
            } else {
                wantsSearchFocus = true
                showSearch = true
            }
        } label: {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(MMTheme.accent)
                .modifier(PreviewNavigationButtonSurface())
                .overlay(alignment: .topTrailing) {
                    if !manualTab, categoryFilter != nil {
                        Circle().fill(MMTheme.accent).frame(width: 6, height: 6).padding(4)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索识别结果")
        .accessibilityValue(manualTab ? "" : categoryFilter ?? "")
    }

    private func categoryChip(_ category: String) -> some View {
        Button {
            categoryFilter = nil
        } label: {
            Label(category, systemImage: "xmark")
                .labelStyle(.titleAndIcon)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .foregroundStyle(MMTheme.accent)
                .background(MMTheme.accent.opacity(0.14), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("清除\(category)筛选")
    }

    @ViewBuilder
    private func categoryFilterOptions(_ categories: [String]) -> some View {
        Button {
            categoryFilter = nil
            endSearchEditing()
        } label: {
            if categoryFilter == nil { Label("全部", systemImage: "checkmark") } else { Text("全部") }
        }
        ForEach(categories, id: \.self) { category in
            Button {
                categoryFilter = category
                endSearchEditing()
            } label: {
                if categoryFilter == category { Label(category, systemImage: "checkmark") } else { Text(category) }
            }
        }
    }

    private func searchKeyboardBar(categories: [String]) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索片名、目录、年份或 TMDB ID", text: $searchQuery)
                    .focused($searchFocused).submitLabel(.search)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit(endSearchEditing)
                if !searchQuery.isEmpty {
                    Button { searchQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("清空搜索")
                }
            }
            .font(.subheadline).padding(.horizontal, 12).padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            if !manualTab, !categories.isEmpty {
                AppActionMenu {
                    categoryFilterOptions(categories)
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("筛选", systemImage: "line.3.horizontal.decrease")
                        Image(systemName: "line.3.horizontal.decrease")
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("分类筛选")
                .accessibilityValue(categoryFilter ?? "全部")
            }
            Button("取消", action: closeSearch)
                .font(.subheadline)
                .foregroundStyle(MMTheme.accent)
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20).padding(.vertical, 8)
        .background(.bar)
        .onAppear {
            guard wantsSearchFocus, detailGroup == nil else { return }
            wantsSearchFocus = false
            searchFocused = true
        }
    }

    private func endSearchEditing() {
        wantsSearchFocus = false
        searchFocused = false
    }

    private func closeSearch() {
        endSearchEditing()
        showSearch = false
        searchQuery = ""
    }

    private func openPreviewDetail(_ group: PlanGroup) {
        guard detailGroup == nil else { return }
        let wasEditingSearch = searchFocused
        endSearchEditing()
        if wasEditingSearch {
            // Resign before the navigation transition changes the search field's hosting view.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        detailGroup = group
    }

    private func previewDetail(for group: PlanGroup) -> some View {
        MediaDetailView(
            planId: planId,
            groupId: group.id,
            onRematch: {
                let latest = activePlan?.groups.first(where: { $0.id == group.id }) ?? group
                presentRematch(groups: [latest])
            },
            onEditPolicy: {
                presentFilmPolicy(groupId: group.id)
            },
            onEditEpisodeStrategy: group.kind == "tv" ? {
                let latest = activePlan?.groups.first(where: { $0.id == group.id }) ?? group
                strategyError = nil
                strategyEpisodeGroups = []
                editingStrategyGroup = latest
                if let tid = latest.tmdbId {
                    strategyLoadEpoch += 1
                    let epoch = strategyLoadEpoch
                    let targetGid = group.id
                    Task {
                        let loaded = await TmdbClient.shared.tvEpisodeGroups(tvId: tid)
                        await MainActor.run {
                            guard strategyLoadEpoch == epoch, editingStrategyGroup?.id == targetGid else { return }
                            strategyEpisodeGroups = loaded
                        }
                    }
                }
            } : nil
        )
        .tint(Color(uiColor: .label))
        .toolbar(.visible, for: .navigationBar)
    }

    private func visibleSections(_ grouped: [PreviewSectionGrouping.Section], isManual: Bool) -> [PreviewSectionGrouping.Section] {
        grouped.compactMap { section in
            if !isManual, let categoryFilter, section.title != categoryFilter { return nil }
            let matches = PreviewFilter.apply(groups: section.groups, kind: .all, query: searchQuery)
            return matches.isEmpty ? nil : .init(key: section.key, title: section.title, groups: matches)
        }
    }

    private func setVisibleSelection(_ selected: Bool, groupIds: Set<String>) {
        guard let plan = activePlan else { return }
        let submitted = Set(plan.submittedActionIds ?? [])
        let actions = plan.actions.filter {
            groupIds.contains($0.groupId) && !submitted.contains($0.id) && PlanSelection.executable($0)
        }
        guard !actions.isEmpty else { return }
        planStore.savePendingPlan(PlanSelection.set(plan: plan, ids: actions.map(\.id), on: selected))
    }

    @ViewBuilder
    private func resultCards(plan: ScrapePlan, sections: [PreviewSectionGrouping.Section], isManual: Bool,
                             actionsByGroup: [String: [PlanAction]], moviePreviews: [String: PreviewVersions.MoviePreview],
                             showManagedArchive: Bool, currentArchiveConfigured: Bool) -> some View {
        ForEach(sections) { sec in
            Section {
                ForEach(sec.groups) { group in
                    let groupActions = actionsByGroup[group.id] ?? []
                    let archivePreview = LibraryDestination.cardPreview(
                        for: group, actions: groupActions, plan: plan, showManagedArchive: showManagedArchive,
                        currentArchiveConfigured: currentArchiveConfigured
                    )
                    MediaGroupCardRow(
                        group: group,
                        actions: groupActions,
                        archivePreview: archivePreview,
                        moviePreview: moviePreviews[group.id],
                        isManualMode: isManual,
                        reviewSource: { plan.manualMatchSource(for: group) },
                        isBatchSelected: batchSelectedManualIds.contains(group.id),
                        onToggleBatchManual: {
                            if batchSelectedManualIds.contains(group.id) {
                                batchSelectedManualIds.remove(group.id)
                            } else {
                                batchSelectedManualIds.insert(group.id)
                            }
                        },
                        onToggleGroup: { on in toggleGroup(groupId: group.id, selected: on) },
                        onRematch: { season in
                            presentRematch(groups: [group], season: season)
                        },
                        onParkRetention: {
                            parkToRetention(plan: plan, group: group, actions: groupActions)
                        },
                        onOpenDetail: { openPreviewDetail(group) }
                    )
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
                    .padding(.horizontal, 20)
                }
            } header: {
                Text("\(sec.title) · \(sec.groups.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 24)
            }
        }
    }

    @ViewBuilder
    private func bottomActions(plan: ScrapePlan, manual: [PlanGroup], visibleIds: Set<String>) -> some View {
        if manualTab && !batchSelectedManualIds.isEmpty {
            HStack {
                Text("已选 \(batchSelectedManualIds.count) 组待确认项").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button {
                    presentRematch(groups: manual.filter { batchSelectedManualIds.contains($0.id) })
                } label: {
                    Text("批量匹配 (\(batchSelectedManualIds.count))")
                        .fontWeight(.semibold)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(MMTheme.accent, in: Capsule())
                        .foregroundStyle(.white)
                }
            }
            .padding()
            .background(.bar)
        } else if !manualTab {
            let ids = Set(ExecutionEngine.executableActionIds(plan: plan)).subtracting(planStore.reservedActionIds(planId: plan.id))
            let selectedGroups = Set(plan.actions.filter { ids.contains($0.id) }.map(\.groupId))
                .intersection(plan.groups.map(\.id))
            let hiddenCount = selectedGroups.subtracting(visibleIds).count
            let submitted = Set(plan.submittedActionIds ?? [])
            let visibleActions = plan.actions.filter {
                visibleIds.contains($0.groupId) && !submitted.contains($0.id) && PlanSelection.executable($0)
            }
            let canBatchScrape = plan.hasSelectedWorksForBatchScrape
            let isRunning = ExecutionEngine.shared.isRunning
            let actionTitle = isRunning ? "加入队列" : "立即执行"
            VStack(spacing: 5) {
                if !ids.isEmpty {
                    Button {
                        do {
                            changeSummary = try ExecutionEngine.shared.previewChanges(in: plan)
                        } catch {
                            changeReviewError = error.localizedDescription
                        }
                    } label: {
                        HStack {
                            Label("本次变更", systemImage: "list.bullet.rectangle")
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("已选 \(ids.count) 项")
                                if hiddenCount > 0 {
                                    Text("含筛选隐藏的 \(hiddenCount) 部作品").font(.caption2)
                                }
                            }
                            .foregroundStyle(.secondary)
                            Image(systemName: "chevron.up").accessibilityHidden(true)
                        }
                        .font(.footnote)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .alert("暂时无法列出本次变更", isPresented: Binding(
                        get: { changeReviewError != nil }, set: { if !$0 { changeReviewError = nil } }
                    )) {
                        Button("好", role: .cancel) {}
                    } message: { Text(changeReviewError ?? "") }
                }
                HStack(spacing: 10) {
                    AppActionMenu {
                        if !visibleActions.isEmpty {
                            Section("当前显示的作品") {
                                Button("全选显示项") { setVisibleSelection(true, groupIds: visibleIds) }
                                    .disabled(visibleActions.allSatisfy(\.selected))
                                Button("取消勾选显示项") { setVisibleSelection(false, groupIds: visibleIds) }
                                    .disabled(!visibleActions.contains(where: \.selected))
                            }
                        }
                        Section("对所有已勾选作品") {
                            ForEach(BatchScrapeEdit.Mode.allCases, id: \.self) { mode in
                                Button(mode.title) { prepareBatchScraping(mode) }
                                    .disabled(!canBatchScrape)
                            }
                        }
                    } label: {
                        Label("批量调整", systemImage: "slider.horizontal.3")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(.thinMaterial, in: Capsule())
                    }
                    .disabled(visibleActions.isEmpty && !canBatchScrape)

                    Button {
                        execute(plan: plan)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isRunning ? "text.badge.plus" : "play.fill")
                            Text(selectedGroups.isEmpty ? actionTitle : "\(actionTitle) · \(selectedGroups.count) 部")
                        }
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(ids.isEmpty ? Color(.secondaryLabel) : Color.black)
                        .background(ids.isEmpty ? Color(.tertiarySystemFill) : MMTheme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(ids.isEmpty)
                    .accessibilityHint(hiddenCount > 0 ? "也包含被筛选隐藏的已勾选作品" : "")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private func renameOnlyWarning(in plan: ScrapePlan) -> String? {
        guard !plan.renameOnlyGroupIds.isEmpty else { return nil }
        let ids = Set(ExecutionEngine.executableActionIds(plan: plan))
        do {
            _ = try RenameOnlyScope.validate(plan: plan, actions: plan.actions.filter { ids.contains($0.id) })
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var renameScopeReview: some View {
        NavigationStack {
            List {
                if let plan = activePlan {
                    let modeGroups = plan.renameOnlyGroupIds
                    let submitted = Set(plan.submittedActionIds ?? [])
                    let candidates = Dictionary(grouping: plan.actions.filter { action in
                        action.op == "rename" && PlanSelection.executable(action) && !submitted.contains(action.id)
                            && (modeGroups.contains(action.groupId) || action.kind == "folder" || action.kind == "disc_folder")
                    }, by: \.groupId)
                    if let message = renameScopeError ?? renameOnlyWarning(in: plan) {
                        Section { Text(message).font(.footnote).foregroundStyle(.orange) }
                    }
                    if candidates.isEmpty {
                        ContentUnavailableView("没有可勾选的改名", systemImage: "pencil")
                    }
                    ForEach(plan.groups) { group in
                        if let actions = candidates[group.id] {
                            Section(group.title.isEmpty ? group.folderName : group.title) {
                                ForEach(actions) { action in
                                    Toggle(isOn: Binding(
                                        get: { action.selected },
                                        set: { updateRenameSelection(action.id, selected: $0) }
                                    )) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Label(action.newName, systemImage: action.kind == "folder" || action.kind == "disc_folder" ? "folder" : "doc")
                                            Text(action.oldName).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("改名操作明细")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showRenameScope = false }
                }
            }
        }
    }

    private func updateRenameSelection(_ actionId: String, selected: Bool) {
        guard let plan = activePlan, !(plan.submittedActionIds ?? []).contains(actionId),
              plan.actions.contains(where: { $0.id == actionId && $0.op == "rename" && PlanSelection.executable($0) }) else { return }
        do {
            let updated = PlanSelection.set(plan: plan, ids: [actionId], on: selected)
            try planStore.saveEditedPlan(updated, original: plan)
            renameScopeError = nil
        } catch {
            renameScopeError = error.localizedDescription
        }
    }

    private func prepareBatchScraping(_ mode: BatchScrapeEdit.Mode) {
        guard let plan = activePlan else { return }
        let fallback = plan.policySnapshot ?? PlanPolicySnapshot.capture(accountId: plan.accountId)
        let edit = BatchScrapeEdit(plan: plan, mode: mode, fallback: fallback)
        guard !edit.changes.isEmpty else {
            batchScrapeNotice = "已勾选作品无需应用这项设置。"
            return
        }
        if edit.conflicts.isEmpty && mode != .renameOnly {
            applyBatchScraping(edit, includingConflicts: false)
        } else {
            batchScrapeEdit = edit
        }
    }

    private func applyBatchScraping(_ edit: BatchScrapeEdit, includingConflicts: Bool) {
        guard let updated = edit.applying(includingConflicts: includingConflicts) else { return }
        do {
            try planStore.saveEditedPlan(updated, original: edit.original)
            batchScrapeNotice = nil
            batchScrapeEdit = nil
        } catch {
            batchScrapeNotice = error.localizedDescription
        }
    }

    private func batchScrapeReview(_ edit: BatchScrapeEdit) -> some View {
        let conflicts = edit.conflicts
        let unaffectedCount = edit.changes.count - conflicts.count
        return NavigationStack {
            List {
                Section {
                    if edit.mode == .renameOnly {
                        Text("所选作品只执行勾选的改名项。目录有共享冲突时，可在操作明细取消目录改名。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if unaffectedCount > 0, !conflicts.isEmpty {
                        Button("保留这些作品，仅修改其余 \(unaffectedCount) 部") {
                            applyBatchScraping(edit, includingConflicts: false)
                        }
                    }
                    Button("应用到全部 \(edit.changes.count) 部") {
                        applyBatchScraping(edit, includingConflicts: true)
                    }
                    if let batchScrapeNotice {
                        Text(batchScrapeNotice).font(.footnote).foregroundStyle(MMTheme.redErr)
                    }
                }
                Section("受影响作品（\(conflicts.count) 部）") {
                    ForEach(conflicts) { change in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(change.group.title.isEmpty ? change.group.folderName : change.group.title)
                            if let path = change.group.folderPath, !path.isEmpty {
                                Text(path).font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(change.conflicts, id: \.self) { reason in
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .softTopScrollEdge()
            .navigationTitle(edit.mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { batchScrapeEdit = nil }
                }
            }
        }
    }

    private func presentFilmPolicy(groupId: String) {
        guard let plan = activePlan, let group = plan.groups.first(where: { $0.id == groupId }) else { return }
        let snapshot = plan.policySnapshot ?? PlanPolicySnapshot.capture(accountId: plan.accountId)
        let hasInventory = plan.actions.contains { $0.groupId == group.id && $0.artworkScanState != nil }
        filmPolicyRequest = FilmPolicyRequest(group: group, fallback: snapshot, baseline: snapshot.applying(plan.taskPolicy),
            hasArtworkInventory: hasInventory)
    }

    private func applyFilmPolicy(_ request: FilmPolicyRequest, override: PolicyOverride?, previous: PolicyOverride?) throws {
        let group = request.group
        guard let activePlan, let current = activePlan.groups.first(where: { $0.id == group.id }) else {
            throw DriveError.invalidInput("作品已从当前计划移除，请重新打开预览")
        }
        let currentBaseline = (activePlan.policySnapshot ?? request.fallback).applying(activePlan.taskPolicy)
        guard currentBaseline == request.baseline, current.kind == group.kind, current.tmdbId == group.tmdbId,
              FilmOverride(current.policyOverride).policy == previous else {
            throw DriveError.invalidInput("计划或作品设置已更新，请重新打开作品设置")
        }
        let edited = activePlan.editingFilmPolicy(groupId: group.id, override: override, fallback: request.fallback)
        try PlanAndTaskStore.shared.saveEditedPlan(edited, original: activePlan)
    }

    private func execute(plan: ScrapePlan) {
        guard let acct = AccountStore.shared.accounts.first(where: { $0.id == plan.accountId }) else {
            errorMsg = "找不到对应的云盘账号"
            return
        }
        do {
            let drive = try AccountStore.shared.buildDrive(for: acct)
            if ExecutionEngine.shared.enqueueOrStart(plan: plan, drive: drive) {
                onStartExecution()
                dismiss()
            } else {
                errorMsg = ExecutionEngine.shared.lastStartError
            }
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func parkToRetention(plan: ScrapePlan, group: PlanGroup, actions: [PlanAction]) {
        guard let acct = AccountStore.shared.accounts.first(where: { $0.id == plan.accountId }),
              let drive = try? AccountStore.shared.buildDrive(for: acct) else {
            errorMsg = "未找到该计划对应的原网盘账号，已取消移入保留区"
            return
        }
        let targets = actions.filter { ($0.fileId ?? "").isEmpty == false }
        guard !targets.isEmpty else {
            return
        }
        Task {
            var movedIds: [String] = []
            for act in targets {
                guard let fid = act.fileId, !fid.isEmpty else { continue }
                let fname = act.oldName.isEmpty ? group.folderName : act.oldName
                let origParent = act.parentId ?? group.folderId ?? drive.rootId
                do {
                    _ = try await CloudRetentionZone.parkToCloud(
                        fileId: fid, fileName: fname, originalParentId: origParent,
                        reason: "预览页手动移入保留区", drive: drive
                    )
                    movedIds.append(act.id)
                } catch {
                    await MainActor.run { errorMsg = "移入保留区失败（\(fname)）：\(error.localizedDescription)" }
                }
            }
            if !movedIds.isEmpty {
                await MainActor.run {
                    let latest = PlanAndTaskStore.shared.plans.first(where: { $0.id == plan.id }) ?? plan
                    PlanAndTaskStore.shared.savePendingPlan(PlanSelection.set(plan: latest, ids: movedIds, on: false))
                }
            }
        }
    }


    private func toggleGroup(groupId: String, selected: Bool) {
        guard let plan = activePlan else { return }
        let ids = PlanSelection.groupIds(plan: plan, groupId: groupId).filter { !(plan.submittedActionIds ?? []).contains($0) }
        PlanAndTaskStore.shared.savePendingPlan(PlanSelection.set(plan: plan, ids: ids, on: selected))
    }

    private func presentRematch(groups: [PlanGroup], season: Int? = nil) {
        guard !groups.isEmpty else { return }
        rematchRequest = RematchRequest(groups: groups, season: season)
    }

    @ViewBuilder
    private func rematchSheet(for request: RematchRequest) -> some View {
        if let primary = request.groups.first, let plan = activePlan {
            let groupIds = Set(request.groups.map(\.id))
            let submitted = Set(plan.submittedActionIds ?? [])
            let hasSubmittedActions = plan.actions.contains { action in
                submitted.contains(action.id) && groupIds.contains(action.groupId)
            }
            let useTargetMode = request.groups.contains { $0.kind == "unmatched" } || request.season != nil || hasSubmittedActions
            let targets = useTargetMode
                ? buildMatchTargetGroups(for: request.groups, plan: plan, seasonFilter: request.season)
                : []
            let parsed = MediaParser.parse(primary.folderName)
            if useTargetMode && targets.isEmpty {
                rematchUnavailable("没有可重新识别的剩余视频",
                    detail: "已提交的文件可在历史任务中查看，剩余操作仍可在原计划预览。")
            } else {
                ManualMatchSheet(
                    initialQuery: parsed.cleanTitle.isEmpty ? primary.title : parsed.cleanTitle,
                    initialKind: primary.kind == "tv" ? "tv" : "movie",
                    initialYear: primary.year.isEmpty ? (parsed.year.map { String($0) } ?? "") : primary.year,
                    applying: $rematchApplying,
                    applyError: $rematchError,
                    targetGroups: targets,
                    sources: request.groups.compactMap { group in
                        let target = targets.first { item in
                            item.key == (request.season.map { "\(group.id)-s\($0)" } ?? group.id)
                        }
                        if useTargetMode && target == nil { return nil }
                        return plan.manualMatchSource(for: group, restrictedTo: target.map { Set($0.actionIds) })
                    },
                    onApply: { match in applyManualMatch(groups: request.groups, match: match) },
                    onApplyGroups: useTargetMode ? { match, overrides in
                        applyManualMatch(groups: request.groups, match: match, overrides: overrides)
                    } : nil
                )
            }
        } else {
            rematchUnavailable("计划已不可用", detail: "请返回任务中心打开待执行计划。")
        }
    }

    private func rematchUnavailable(_ title: String, detail: String) -> some View {
        VStack {
            ContentUnavailableView(title, systemImage: "film", description: Text(detail))
            Button("关闭") { rematchRequest = nil }.padding()
        }
    }

    private func buildMatchTargetGroups(for groups: [PlanGroup], plan: ScrapePlan, seasonFilter: Int? = nil) -> [MatchTargetGroup] {
        return groups.compactMap { grp in
            let allFiles = plan.manualMatchActions(groupId: grp.id)
            let fileActions: [PlanAction]
            if let seasonFilter {
                let bySeason = allFiles.filter { act in
                    let s = act.season ?? MediaParser.parse(act.oldName.isEmpty ? act.newName : act.oldName, folderHint: grp.folderName).season ?? 1
                    return s == seasonFilter
                }
                fileActions = bySeason
            } else {
                fileActions = allFiles
            }
            guard !fileActions.isEmpty else { return nil }
            let files = fileActions.map { MatchTargetGroup.FileItem(id: $0.id, name: $0.oldName.isEmpty ? $0.newName : $0.oldName) }
            let first = fileActions.first
            let basePath = grp.folderPath ?? grp.folderName
            let displayPath = seasonFilter.map { "\(basePath) · \($0 == 0 ? "特别篇" : "第 \($0) 季")" } ?? basePath
            return MatchTargetGroup(
                key: seasonFilter.map { "\(grp.id)-s\($0)" } ?? grp.id,
                folderPath: displayPath,
                actionIds: fileActions.map(\.id),
                files: files,
                sampleFileName: first?.oldName ?? "",
                suggestedSeason: seasonFilter ?? first?.season,
                suggestedYear: grp.year,
                suggestedEpisode: first?.episode
            )
        }
    }

    private func applyManualMatch(groups: [PlanGroup], match: MatchInfo, overrides: [GroupMatchOverride] = []) {
        if let plan = activePlan,
           let acct = AccountStore.shared.accounts.first(where: { $0.id == plan.accountId }),
           let drive = try? AccountStore.shared.buildDrive(for: acct) {
            rematchApplying = true
            rematchError = nil
            Task {
                do {
                    var cur = plan
                    let hasFileOverrides = overrides.contains { !$0.actionIds.isEmpty }
                    let beforeFlags = Set(cur.flags)
                    if hasFileOverrides {
                        cur = try await Scanner.replanTargetGroups(plan: cur, targets: overrides, info: match, drive: drive)
                    } else {
                        for grp in groups {
                            cur = try await Scanner.replanGroup(plan: cur, groupId: grp.id, info: match, drive: drive)
                        }
                    }
                    let newFailFlag = cur.flags.first(where: { !beforeFlags.contains($0) && $0.contains("批量识别未完成") })
                    await MainActor.run {
                        do { try PlanAndTaskStore.shared.saveEditedPlan(cur, original: plan) }
                        catch { rematchApplying = false; rematchError = error.localizedDescription; return }
                        batchSelectedManualIds.removeAll()
                        rematchApplying = false
                        if let failMsg = newFailFlag {
                            rematchError = failMsg
                        } else {
                            rematchError = nil
                            rematchRequest = nil
                        }
                    }
                } catch {
                    await MainActor.run {
                        rematchApplying = false
                        rematchError = error.localizedDescription
                    }
                }
            }
            return
        }
        if let activePlan, activePlan.withPolicySnapshot(.capture(accountId: activePlan.accountId)).hasConfiguredArchiveTarget {
            rematchError = "无法连接云盘核对归档目录，请检查账号后重试。"
            return
        }
        if groups.contains(where: \.confirmRequired) {
            rematchError = "需要连接此计划的云盘账号才能重新核对文件并更新整理操作。"
            return
        }
        applyManualMatchLocalFallback(groups: groups, match: match)
        batchSelectedManualIds.removeAll()
        rematchRequest = nil
    }

    private func applyEpisodeStrategy(group: PlanGroup, strategy: EpisodeStrategy, episodeGroupId: String?) {
        guard var plan = activePlan,
              let acct = AccountStore.shared.accounts.first(where: { $0.id == plan.accountId }),
              let drive = try? AccountStore.shared.buildDrive(for: acct),
              let tmdbId = group.tmdbId else {
            strategyError = "缺少有效云盘账号或 TMDB ID，无法切换剧集策略"
            return
        }
        if let idx = plan.groups.firstIndex(where: { $0.id == group.id }) {
            plan.groups[idx].episodeStrategy = strategy.rawValue
            plan.groups[idx].episodeGroupId = episodeGroupId
            plan.groups[idx].episodeGroupName = strategyEpisodeGroups.first(where: { $0.id == episodeGroupId })?.name ?? (episodeGroupId == group.episodeGroupId ? group.episodeGroupName : nil)
        }
        let info = MatchInfo(
            kind: "tv",
            id: tmdbId,
            title: group.title,
            year: group.year,
            posterPath: group.posterPath,
            backdropPath: nil,
            originalTitle: group.originalTitle,
            overview: "",
            rating: group.rating
        )
        strategyApplying = true
        strategyError = nil
        let targetPlan = plan
        Task {
            do {
                let pickedGroupName = strategyEpisodeGroups.first(where: { $0.id == episodeGroupId })?.name
                let replanned = try await Scanner.replanGroup(
                    plan: targetPlan,
                    groupId: group.id,
                    info: info,
                    drive: drive,
                    strategy: strategy,
                    episodeGroupId: episodeGroupId,
                    episodeGroupName: pickedGroupName
                )
                await MainActor.run {
                    do { try PlanAndTaskStore.shared.saveEditedPlan(replanned, original: targetPlan) }
                    catch { strategyApplying = false; strategyError = error.localizedDescription; return }
                    strategyApplying = false
                    if editingStrategyGroup?.id == group.id, let updated = replanned.groups.first(where: { $0.id == group.id }) {
                        editingStrategyGroup = updated
                    }
                }
            } catch {
                await MainActor.run {
                    strategyApplying = false
                    strategyError = error.localizedDescription
                }
            }
        }
    }

    private func applyManualMatchLocalFallback(groups: [PlanGroup], match: MatchInfo) {
        guard let activePlan else { return }
        let snapshot = activePlan.policySnapshot ?? .capture(accountId: activePlan.accountId)
        var plan = activePlan.withPolicySnapshot(snapshot)
        let global = snapshot.defaults
        let targetIds = Set(groups.map(\.id))

        for i in plan.groups.indices where targetIds.contains(plan.groups[i].id) {
            let isTv = match.kind == "tv"
            let eff = PolicyResolver.resolve(isTv: isTv, global: global, task: plan.taskPolicy, film: plan.groups[i].policyOverride)
            let fileOpts = eff.naming.fileOptions()
            let rawFolder = plan.groups[i].folderName
            let targetFolder = StandardNaming.folderName(title: match.title, year: match.year, tmdbId: match.id, prefs: eff.naming)

            plan.groups[i].kind = match.kind
            plan.groups[i].tmdbId = match.id
            plan.groups[i].title = match.title
            plan.groups[i].year = match.year
            plan.groups[i].posterPath = match.posterPath
            plan.groups[i].folderNewName = targetFolder == rawFolder ? nil : targetFolder
            plan.groups[i].confidence = "手动"
            plan.groups[i].confirmReasons = []
            plan.groups[i].warn = nil

            let gid = plan.groups[i].id
            plan.actions.removeAll { a in
                a.groupId == gid && !a.done && a.op == "artwork" && a.mediaKind != nil && a.mediaKind != match.kind
            }
            for aIdx in plan.actions.indices where plan.actions[aIdx].groupId == gid && plan.actions[aIdx].op == "unmatched" {
                let old = plan.actions[aIdx].oldName
                let (oldStem, ext) = MediaParser.splitNameExt(old)
                let pm = MediaParser.parse(old, folderHint: rawFolder)
                let newName: String
                if isTv {
                    newName = StandardNaming.episodeFileBase(
                        title: match.title,
                        season: pm.season ?? 1,
                        episode: pm.episode ?? 1,
                        episodeEnd: pm.episodeEnd,
                        tmdbId: match.id,
                        fileStem: oldStem,
                        releaseDirName: rawFolder,
                        options: fileOpts,
                        year: match.year,
                        fullFileSeparator: snapshot.fullFileSeparator == true
                    ) + ext
                } else {
                    newName = StandardNaming.movieFileBase(
                        title: match.title,
                        year: match.year,
                        tmdbId: match.id,
                        fileStem: oldStem,
                        releaseDirName: rawFolder,
                        options: fileOpts,
                        fullFileSeparator: snapshot.fullFileSeparator == true
                    ) + ext
                }
                plan.actions[aIdx] = PlanAction(
                    id: plan.actions[aIdx].id,
                    op: "rename",
                    groupId: gid,
                    fileId: plan.actions[aIdx].fileId,
                    parentId: plan.actions[aIdx].parentId,
                    oldName: old,
                    newName: newName,
                    destParentId: nil,
                    destRef: nil,
                    kind: "file",
                    mediaKind: match.kind,
                    tmdbId: match.id,
                    season: isTv ? (pm.season ?? 1) : nil,
                    episode: isTv ? (pm.episode ?? 1) : nil,
                    artworkUrl: nil,
                    selected: eff.organizeEnabled && eff.renameFiles,
                    done: false,
                    error: nil,
                    note: "手动匹配生成"
                )
            }

            let settings = AppSettings.shared
            if let fid = plan.groups[i].folderId {
                if eff.scrapeEnabled && eff.writeNfo {
                    let nfoKind = isTv ? "tvshow_nfo" : "movie_nfo"
                    let nfoName = isTv ? "tvshow.nfo" : "movie.nfo"
                    if !plan.actions.contains(where: { $0.groupId == gid && $0.kind == nfoKind }) {
                        plan.actions.append(PlanAction(id: "act-\(UUID().uuidString.prefix(8).lowercased())", op: "artwork", groupId: gid, fileId: nil, parentId: fid, oldName: "", newName: nfoName, destParentId: fid, destRef: nil, kind: nfoKind, mediaKind: match.kind, tmdbId: match.id, season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: "手动匹配生成 NFO"))
                    }
                }
                if eff.scrapeEnabled && eff.downloadPoster, let pp = match.posterPath,
                   !plan.actions.contains(where: { $0.groupId == gid && $0.newName == "poster.jpg" }) {
                    let url = settings.imageUrl(path: pp, size: eff.imageQuality.posterSize)?.absoluteString
                    plan.actions.append(PlanAction(id: "act-\(UUID().uuidString.prefix(8).lowercased())", op: "artwork", groupId: gid, fileId: nil, parentId: fid, oldName: "", newName: "poster.jpg", destParentId: fid, destRef: nil, kind: "image", mediaKind: match.kind, tmdbId: match.id, season: nil, episode: nil, artworkUrl: url, selected: true, done: false, error: nil, note: "手动匹配下载海报", artworkUrlQuality: url == nil ? nil : eff.imageQuality))
                }
            }

            let cleanPat = MediaParser.parse(rawFolder).cleanTitle
            Task {
                await AiRuleDistiller.shared.distill(pattern: cleanPat, targetTitle: match.title, mediaType: match.kind, tmdbId: match.id)
            }
        }
        PlanAndTaskStore.shared.savePendingPlan(plan)
    }
}

private enum PreviewScrollAnchor: Hashable {
    case top
}

private struct PreviewHeaderAnchors: PreferenceKey {
    struct Value {
        var header: Anchor<CGRect>?
        var capsule: Anchor<CGRect>?
    }

    static var defaultValue: Value { Value() }

    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.header = next.header ?? value.header
        value.capsule = next.capsule ?? value.capsule
    }
}

private struct PreviewCapsuleLayout {
    let centerY: CGFloat
    let width: CGFloat
    let height: CGFloat
    let progress: CGFloat

    init(capsuleFrame: CGRect, headerTop: CGFloat, viewportWidth: CGFloat, topBarHeight: CGFloat, compactHeight: CGFloat,
         returnProgress: CGFloat?) {
        let dockY = topBarHeight / 2
        let expandedWidth = min(520, capsuleFrame.width)
        let restingFrame = CGRect(x: capsuleFrame.midX - expandedWidth / 2, y: capsuleFrame.minY - headerTop,
                              width: expandedWidth, height: capsuleFrame.height)
        let distanceToDock = max(1, restingFrame.midY - dockY)
        let amount = returnProgress ?? min(1, max(0, -headerTop / distanceToDock))
        let compactWidth = min(expandedWidth, min(188, max(0, viewportWidth - 144)))
        let widthProgress = amount * (2 - amount)
        centerY = returnProgress == nil ? max(dockY, capsuleFrame.midY) : restingFrame.midY - amount * distanceToDock
        width = expandedWidth + (compactWidth - expandedWidth) * widthProgress
        height = capsuleFrame.height + (compactHeight - capsuleFrame.height) * amount
        progress = amount
    }
}

private struct PreviewStatusCapsule: View {
    let manualSelected: Bool
    let motion: PageMotion
    let onPageMovement: (Bool?) -> Void
    let readyCount: Int
    let manualCount: Int
    let trackHeight: CGFloat
    let fontSize: CGFloat
    let onSelect: (Bool) -> Void
    @Environment(\.layoutDirection) private var direction
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            tabButton(manual: false, title: "可整理", shortTitle: "可整理", count: readyCount)
            tabButton(manual: true, title: "待手动识别", shortTitle: "待手动", count: manualCount)
        }
        .background {
            GeometryReader { geometry in
                let half = max(0, geometry.size.width / 2 - 2)
                Capsule()
                    .fill(colorScheme == .dark ? Color(uiColor: .secondarySystemGroupedBackground) : Color.white)
                    .shadow(color: .black.opacity(0.07), radius: 1.5, y: 1)
                    .frame(width: half, height: max(0, trackHeight - 4))
                    .position(x: PageTrackGeometry.center(for: motion.index ?? (manualSelected ? 1 : 0), width: geometry.size.width, count: 2, rightToLeft: direction == .rightToLeft), y: geometry.size.height / 2)

            }
            .allowsHitTesting(false)
        }
        .background {
            Capsule()
                .fill(Color(uiColor: .tertiarySystemFill))
                .frame(height: trackHeight)
                .allowsHitTesting(false)
        }
        .frame(height: max(44, trackHeight))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("识别状态")
        .modifier(PageTrackDrag(motion: motion, count: 2))
        .onChange(of: alignedTab) { _, page in onPageMovement(page) }
    }

    private var alignedTab: Bool? {
        guard let index = motion.index else { return manualSelected }
        if index <= 0.0001 { return false }
        if index >= 0.9999 { return true }
        return nil
    }

    private func tabButton(manual: Bool, title: String, shortTitle: String, count: Int) -> some View {
        let selected = manualSelected == manual
        return Button {
            if !selected { AppHaptics.selectionChanged() }
            onSelect(manual)
        } label: {
            ViewThatFits(in: .horizontal) {
                Text("\(title) (\(count))").fixedSize()
                Text("\(shortTitle) (\(count))").fixedSize()
                Text("\(shortTitle) (\(count))").lineLimit(1).minimumScaleFactor(0.72)
            }
            .font(.system(size: fontSize, weight: selected ? .semibold : .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: max(44, trackHeight))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) (\(count))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PreviewNavigationButtonSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        glassSurface(for: content.font(.system(size: 19, weight: .semibold))
            .frame(width: 44, height: 44))
            .contentShape(Circle())
    }

    @ViewBuilder
    private func glassSurface<V: View>(for content: V) -> some View {
        if reduceTransparency {
            content.background(Color(uiColor: .secondarySystemBackground), in: Circle())
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                content.glassEffect(.regular.interactive(), in: .circle)
            } else {
                content.background(.ultraThinMaterial, in: Circle())
            }
            #else
            content.background(.ultraThinMaterial, in: Circle())
            #endif
        }
    }
}

struct PlannedArchivePathsView: View {
    let group: PlanGroup
    let actions: [PlanAction]
    let hasArchiveTarget: Bool
    let accountId: String?
    let showManagedArchive: Bool
    let existingArchivePath: String?

    var body: some View {
        let destinations = LibraryDestination.verifiedPreviewDestinations(for: group, actions: actions, accountId: accountId,
                                                                          showManagedArchive: showManagedArchive)
        if group.policyOverride?.renameOnly == true {
            Label("仅重命名，归档已停用", systemImage: "pencil")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if !destinations.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(destinations) { destination in
                    VStack(alignment: .leading, spacing: 2) {
                        Label(destination.selected ? "计划归档至" : "归档未勾选", systemImage: "archivebox.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(destination.selected ? MMTheme.accent : .secondary)
                        Text(destination.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if showManagedArchive && hasArchiveTarget && group.kind != "unmatched" {
            if let existingArchivePath {
                VStack(alignment: .leading, spacing: 2) {
                    Label("已在归档目录", systemImage: "archivebox.fill")
                    Text(existingArchivePath)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if case .skipped(let reason) = group.archiveScanStatus {
                Label(reason, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label("本作品暂无归档操作", systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct FilmPolicyRequest: Identifiable {
    let group: PlanGroup
    let fallback: PlanPolicySnapshot
    let baseline: PlanPolicySnapshot
    let hasArtworkInventory: Bool

    var id: String { group.id }
}

private struct MediaGroupCardRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var seasonMotion = PageMotion()
    let group: PlanGroup
    let actions: [PlanAction]
    let archivePreview: LibraryDestination.CardPreview
    let moviePreview: PreviewVersions.MoviePreview?
    let isManualMode: Bool
    let reviewSource: () -> ManualMatchSource
    let isBatchSelected: Bool
    let onToggleBatchManual: () -> Void
    let onToggleGroup: (Bool) -> Void
    let onRematch: (Int?) -> Void
    let onParkRetention: () -> Void
    let onOpenDetail: () -> Void

    @State private var expanded = false
    @State private var showArchivePaths = false
    @State private var selectedSeason: Int?
    @State private var previewVersionBySeason: [Int: PreviewVersions.Version.ID] = [:]
    @State private var previewMovieVersion: PreviewVersions.Version.ID?
    @State private var tmdbTotalCounts: (seasons: Int, episodes: Int)? = nil

    private var folderPathParts: (srcParent: String, srcName: String, dstParent: String, dstName: String) {
        let rawPath = (group.folderPath?.isEmpty == false ? group.folderPath : nil)
            ?? actions.first(where: { ($0.folderPath ?? "").isEmpty == false })?.folderPath
            ?? ""
        let cleanPath = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fallbackName = group.folderName.isEmpty
            ? (cleanPath.split(separator: "/").last.map(String.init) ?? "")
            : group.folderName

        let srcParent: String
        let srcName: String
        if !cleanPath.isEmpty {
            let comps = cleanPath.split(separator: "/").map(String.init)
            if comps.count >= 2 {
                if comps.last == fallbackName || group.folderName.isEmpty {
                    srcParent = "/" + comps.dropLast().joined(separator: "/")
                    srcName = comps.last ?? fallbackName
                } else {
                    srcParent = "/" + comps.joined(separator: "/")
                    srcName = fallbackName
                }
            } else if comps.first == fallbackName {
                srcParent = ""
                srcName = fallbackName
            } else {
                srcParent = "/" + comps.joined(separator: "/")
                srcName = fallbackName
            }
        } else {
            srcParent = ""
            srcName = fallbackName
        }

        let folderActions = actions.filter {
            $0.kind == "folder" && $0.fileId == group.folderId && $0.selected && PlanSelection.executable($0)
        }
        let move = folderActions.first {
            $0.op == "move" && !AdaptiveDirectoryPlanner.isManagedArchiveAction($0)
        }
        let dstParent = move?.destLabel.map { label in
            let parent = label.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if label.isEmpty {
                return srcParent
            }
            return parent.isEmpty ? "" : "/\(parent)"
        } ?? srcParent
        let rename = folderActions.first { $0.op == "rename" && !$0.newName.isEmpty }
        let dstName = rename?.newName ?? srcName
        return (srcParent, srcName, dstParent, dstName)
    }

    private var posterUrl: URL? {
        if let pp = group.posterPath, !pp.isEmpty {
            return AppSettings.shared.imageUrl(path: pp, size: "w185")
        }
        if let fallback = actions.first(where: { $0.kind == "image" && $0.newName.lowercased() == "poster.jpg" })?.artworkUrl {
            return URL(string: fallback.replacingOccurrences(of: "/t/p/w780/", with: "/t/p/w185/"))
        }
        return nil
    }

    /// 仅保留视频/集文件条目并按 fileId 去重（合并 rename + move，避免同一集重复计数）。
    private var episodeFileActions: [PlanAction] {
        PreviewVersions.videoActions(actions)
            .sorted { a, b in
                let sa = resolvedSeason(for: a)
                let sb = resolvedSeason(for: b)
                if sa != sb { return sa < sb }
                let ea = a.episode ?? Int.max
                let eb = b.episode ?? Int.max
                if ea != eb { return ea < eb }
                let na = a.newName.isEmpty ? a.oldName : a.newName
                let nb = b.newName.isEmpty ? b.oldName : b.newName
                return na.localizedStandardCompare(nb) == .orderedAscending
            }
    }

    private func resolvedSeason(for act: PlanAction) -> Int {
        if let s = act.season { return s }
        let parsed = MediaParser.parse(act.oldName.isEmpty ? act.newName : act.oldName, folderHint: group.folderName)
        return parsed.season ?? 1
    }

    private func resolvedEpisode(for act: PlanAction) -> Int? {
        if let e = act.episode { return e }
        return MediaParser.parse(act.oldName.isEmpty ? act.newName : act.oldName, folderHint: group.folderName).episode
    }

    private func episodeGroupKey(for act: PlanAction) -> String {
        if group.kind == "tv", let ep = resolvedEpisode(for: act) {
            return String(format: "S%02dE%02d", resolvedSeason(for: act), ep)
        }
        return act.fileId ?? act.id
    }

    private var uniqueEpisodeCount: Int {
        guard group.kind == "tv" else { return episodeFileActions.count }
        return Set(episodeFileActions.map { episodeGroupKey(for: $0) }).count
    }

    private var hasMultiVersion: Bool {
        if group.kind == "tv" {
            return episodeFileActions.count > uniqueEpisodeCount
        }
        if group.kind == "movie" {
            return (moviePreview?.versions.count ?? 0) > 1
        }
        return false
    }

    private var previewFileCount: Int { moviePreview?.files.count ?? episodeFileActions.count }

    private struct SeasonBucket: Identifiable {
        let season: Int
        let items: [PlanAction]
        let uniqueEpisodes: Int
        var id: Int { season }
        var label: String { season == 0 ? "特别篇" : "第 \(season) 季" }
        var countLabel: String {
            if items.count > uniqueEpisodes {
                return "\(uniqueEpisodes) 集 · \(items.count) 文件"
            }
            return "\(items.count)"
        }
    }

    private var seasonBuckets: [SeasonBucket] {
        guard group.kind == "tv" else { return [] }
        var map: [Int: [PlanAction]] = [:]
        for act in episodeFileActions {
            let s = resolvedSeason(for: act)
            map[s, default: []].append(act)
        }
        return map.keys.sorted().map { s in
            let bucketItems = map[s] ?? []
            let uniq = Set(bucketItems.map { episodeGroupKey(for: $0) }).count
            return SeasonBucket(season: s, items: bucketItems, uniqueEpisodes: uniq)
        }
    }

    private var activeSeasonNumber: Int {
        let buckets = seasonBuckets
        if let s = selectedSeason, buckets.contains(where: { $0.season == s }) {
            return s
        }
        return buckets.first?.season ?? 1
    }

    var body: some View {
        let archivePaths = archivePreview.paths
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 12) {
                Button {
                    onOpenDetail()
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.secondary.opacity(0.16))
                            TmdbImageView(
                                url: posterUrl,
                                placeholderSystemName: group.kind == "tv" ? "tv" : "film"
                            )
                        }
                        .frame(width: 64, height: 94)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.title.isEmpty ? group.folderName : group.title)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            HStack(spacing: 6) {
                                if !group.year.isEmpty { Text(group.year) }
                                if let r = group.rating, r > 0 { Text(String(format: "★ %.1f", r)) }
                                if let tid = group.tmdbId { Text("TMDB \(String(tid))") }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)

                            if group.kind == "tv", !episodeFileActions.isEmpty {
                                let recText = "已识别 \(max(1, seasonBuckets.count)) 季 \(uniqueEpisodeCount) 集"
                                let fullText: String = {
                                    if let c = tmdbTotalCounts {
                                        return "\(recText) | 共 \(c.seasons) 季 \(c.episodes) 集"
                                    }
                                    return recText
                                }()
                                Text(fullText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.88)
                            } else if moviePreview?.files.contains(where: \.isBdmvDirectory) == true {
                                Text("BDMV 原盘")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if previewFileCount == 0, group.kind != "unmatched" {
                                Text("目录或素材操作")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 10) {
                                HStack(spacing: 4) {
                                    Image(systemName: "film")
                                        .font(.caption2)
                                    Text("\(previewFileCount)")
                                        .font(.caption.monospacedDigit())
                                }
                                .foregroundStyle(.secondary)

                                if let conf = group.confidence, !conf.isEmpty {
                                    let confColor: Color = switch conf {
                                    case "高": MMTheme.greenOk
                                    case "手动": MMTheme.accent
                                    case "中": .orange
                                    default: MMTheme.redErr
                                    }
                                    Text("置信度：\(conf)")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(confColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(confColor.opacity(0.14), in: Capsule())
                                }

                                if hasMultiVersion {
                                    Text("多版本")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(MMTheme.purpleBadge)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(MMTheme.purpleBadge.opacity(0.14), in: Capsule())
                                }
                            }

                            if let badge = group.filmPolicyBadge {
                                Text(badge).font(.caption2).foregroundStyle(MMTheme.accent)
                            }

                            if isManualMode {
                                Text(group.manualReviewReasons.first ?? (group.kind == "unmatched" ? "未能自动识别影视信息" : "匹配结果待确认"))
                                    .lineLimit(expanded ? nil : 2)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if let warn = group.warn {
                                Text(warn).font(.caption2).foregroundStyle(.orange)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                VStack(alignment: .trailing, spacing: 6) {
                    if isManualMode {
                        Button {
                            onToggleBatchManual()
                        } label: {
                            Image(systemName: isBatchSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isBatchSelected ? MMTheme.accent : .secondary)
                                .font(.title3)
                        }
                        .buttonStyle(.plain)

                        if group.kind == "unmatched" {
                            Button("保留区") {
                                onParkRetention()
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .buttonStyle(.borderless)
                        }
                    } else {
                        let execs = actions.filter { PlanSelection.executable($0) }
                        if !execs.isEmpty {
                            let allOn = execs.allSatisfy(\.selected)
                            Button {
                                onToggleGroup(!allOn)
                            } label: {
                                Image(systemName: allOn ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(allOn ? MMTheme.accent : .secondary)
                                    .font(.title3)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            let fp = folderPathParts
            if !fp.srcName.isEmpty || !archivePaths.isEmpty {
                Divider().opacity(0.45)
                VStack(alignment: .leading, spacing: 2) {
                    if !fp.srcName.isEmpty {
                        let source = fp.srcParent.isEmpty ? fp.srcName : "\(fp.srcParent)/\(fp.srcName)"
                        Button {
                            onOpenDetail()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                folderPathLine(source, tint: .secondary)
                                if group.kind != "unmatched", archivePaths.isEmpty {
                                    let destination = fp.dstParent.isEmpty ? fp.dstName : "\(fp.dstParent)/\(fp.dstName)"
                                    HStack(spacing: 8) {
                                        folderPathLine(destination, iconTint: MMTheme.accent)
                                        if let status = archivePreview.status {
                                            Text(status)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    if let path = LibraryDestination.cardSummaryPath(archivePaths) {
                        Button {
                            showArchivePaths = true
                        } label: {
                            HStack(spacing: 6) {
                                folderPathLine(path, iconTint: MMTheme.accent)
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("归档目录 \(path)")
                        .accessibilityHint("查看完整归档路径")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) {
                        expanded.toggle()
                    }
                } label: {
                    HStack {
                        Text(detailToggleTitle)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(MMTheme.accent)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(MMTheme.accent)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if expanded {
                    expandedDetailContent
                        .padding(.top, 2)
                        .padding(.bottom, 12)
                        .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -6)))
                }
            }
            .overlay(alignment: .top) {
                Divider()
                    .opacity(0.45)
                    .allowsHitTesting(false)
            }
            .clipped()
        }
        .sheet(isPresented: $showArchivePaths) {
            NavigationStack {
                List(archivePaths, id: \.self) { path in
                    Text(path)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                        .appCopyable(path)
                }
                .navigationTitle("归档目录")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showArchivePaths = false }
                    }
                }
            }
        }
        .task(id: group.tmdbId) {
            guard group.kind == "tv", let tid = group.tmdbId else {
                tmdbTotalCounts = nil
                return
            }
            let counts = await TmdbClient.shared.tvSeasonEpisodeCounts(id: tid)
            guard !Task.isCancelled else { return }
            tmdbTotalCounts = counts
        }
    }

    private func folderPathLine(_ path: String, tint: Color = .primary,
                                iconTint: Color? = nil) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "folder")
                .foregroundStyle(iconTint ?? tint)
                .accessibilityHidden(true)
            Text(path)
                .foregroundStyle(tint)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var detailToggleTitle: String {
        if isManualMode { return expanded ? "收起识别依据" : "查看识别依据" }
        if group.kind == "tv" { return expanded ? "收起剧集详情" : "查看剧集详情" }
        return expanded ? "收起整理详情" : "查看整理详情"
    }

    @ViewBuilder
    private var expandedDetailContent: some View {
        let buckets = seasonBuckets
        VStack(alignment: .leading, spacing: 10) {
            if isManualMode {
                ForEach(group.manualReviewReasons.dropFirst(), id: \.self) { reason in
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ManualMatchSourceView(source: reviewSource(), candidate: group.reviewCandidate)
            }
            if let currentSeason = buckets.first(where: { $0.season == activeSeasonNumber }) {
                let versions = PreviewVersions.episodeVersions(
                    for: currentSeason.items, releaseDirName: group.folderName, episodeKey: episodeGroupKey(for:)
                )
                let currentVersion = versions.first { $0.id == previewVersionBySeason[currentSeason.season] } ?? versions.first
                let activeItems = currentVersion?.items ?? currentSeason.items.map {
                    PreviewVersions.File(action: $0, releaseDirectory: group.folderName)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        seasonSelector(buckets, current: currentSeason)
                        Spacer(minLength: 0)
                        if let currentVersion {
                            versionSelector(versions, current: currentVersion, isEpisode: true) {
                                previewVersionBySeason[currentSeason.season] = $0
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        seasonSelector(buckets, current: currentSeason)
                        if let currentVersion {
                            versionSelector(versions, current: currentVersion, isEpisode: true) {
                                previewVersionBySeason[currentSeason.season] = $0
                            }
                        }
                    }
                }

                if buckets.count > 1 {
                    InlineSegmentedPager(pages: buckets.map(\.season),
                        selection: Binding(get: { currentSeason.season }, set: { selectedSeason = $0 }),
                        initialHeight: 160, motion: seasonMotion) { season in
                        if season == currentSeason.season {
                            previewFileRows(activeItems)
                        } else if let bucket = buckets.first(where: { $0.season == season }) {
                            let variants = PreviewVersions.episodeVersions(for: bucket.items, releaseDirName: group.folderName,
                                                                         episodeKey: episodeGroupKey(for:))
                            let variant = variants.first { $0.id == previewVersionBySeason[season] } ?? variants.first
                            previewFileRows(variant?.items ?? bucket.items.map { PreviewVersions.File(action: $0, releaseDirectory: group.folderName) })
                        }
                    }
                } else {
                    previewFileRows(activeItems)
                }
            } else if let moviePreview, !moviePreview.files.isEmpty {
                moviePreviewContent(moviePreview)
            } else if !episodeFileActions.isEmpty {
                previewFileRows(episodeFileActions.map { PreviewVersions.File(action: $0, releaseDirectory: group.folderName) })
            } else {
                Text("当前剩余操作不包含视频文件，可进入作品详情查看目录和素材。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            let rematchSeason: Int? = (group.kind == "tv" && buckets.count > 1) ? activeSeasonNumber : nil
            let rematchTitle: String = {
                if let s = rematchSeason {
                    return s == 0 ? "手动识别特别篇" : "手动识别第 \(s) 季"
                }
                return "手动识别"
            }()
            Button {
                onRematch(rematchSeason)
            } label: {
                Label(rematchTitle, systemImage: "magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(MMTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(MMTheme.accent)
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
    }

    @ViewBuilder
    private func seasonSelector(_ buckets: [SeasonBucket], current: SeasonBucket) -> some View {
        if buckets.count > 1 {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    MotionSegments(pages: buckets.map(\.season),
                        selection: Binding(get: { current.season }, set: { selectedSeason = $0 }),
                        motion: seasonMotion, tint: MMTheme.accent, scrollableTrack: buckets.count > 2) { season in
                        guard let bucket = buckets.first(where: { $0.season == season }) else { return "" }
                        return "\(bucket.label) (\(bucket.uniqueEpisodes))"
                    }
                    .frame(width: CGFloat(buckets.count) * 105)
                }
                .onChange(of: current.season, initial: true) { _, season in
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) { proxy.scrollTo(season, anchor: .center) }
                }
            }
            .frame(minWidth: 80)
        } else {
            Text("\(current.label)（\(current.countLabel)）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(MMTheme.accent)
        }
    }

    @ViewBuilder
    private func moviePreviewContent(_ preview: PreviewVersions.MoviePreview) -> some View {
        let current = preview.versions.first { $0.id == previewMovieVersion }
            ?? preview.versions.first { $0.items.first?.groupId == group.id }
            ?? preview.versions.first
        if let current {
            versionSelector(preview.versions, current: current, isEpisode: false) { previewMovieVersion = $0 }
            if let file = current.items.first, file.groupId != group.id, !file.sourcePath.isEmpty {
                Text("预览来源：\(file.sourcePath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            previewFileRows(current.items)
        } else {
            previewFileRows(preview.files)
        }
    }

    private func versionSelector(
        _ versions: [PreviewVersions.Version],
        current: PreviewVersions.Version,
        isEpisode: Bool,
        onSelect: @escaping (PreviewVersions.Version.ID) -> Void
    ) -> some View {
        let title = isEpisode ? "\(current.label)，\(current.items.count) 集" : current.label
        return AppActionMenu {
            Section("切换仅影响预览，执行按已勾选操作") {
                ForEach(versions) { version in
                    let optionTitle = isEpisode ? "\(version.label) · \(version.items.count) 集"
                        : (version.items.count > 1 ? "\(version.label) · \(version.items.count) 个文件" : version.label)
                    let selected = version.id == current.id
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.18)) { onSelect(version.id) }
                    } label: {
                        if selected { Label(optionTitle, systemImage: "checkmark") } else { Text(optionTitle) }
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(current.compactLabel).lineLimit(2).contentTransition(.opacity)
                Image(systemName: "chevron.down")
                    .accessibilityHidden(true)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(MMTheme.purpleBadge)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(MMTheme.purpleBadge.opacity(0.14), in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("预览版本")
        .accessibilityValue(title)
        .accessibilityHint("切换仅影响预览，执行按已勾选操作")

    }

    @ViewBuilder
    private func previewFileRows(_ items: [PreviewVersions.File]) -> some View {
        let content = LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, file in
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.targetName)
                        .font(.caption.weight(.medium))
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if file.sourceName != file.targetName {
                        Text(file.sourceName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)

                if index < items.count - 1 {
                    Divider().opacity(0.4)
                }
            }
        }
        if items.count > 5 {
            ScrollView {
                content
            }
            .frame(height: 280)
        } else {
            content
        }
    }
}

private struct ExecutionChangeSheet: View {
    let summary: ExecutionChangeSummary
    @Environment(\.dismiss) private var dismiss

    @State private var expandedWorks = Set<String?>()

    init(summary: ExecutionChangeSummary) { self.summary = summary }

    var body: some View {
        NavigationStack {
            List {
                if !summary.conflicts.isEmpty {
                    Section("需要检查的命名冲突") {
                        ForEach(summary.conflicts) { conflict in
                            Label(conflict.targetName, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    }
                }
                ForEach(summary.works) { work in
                    Section {
                        if summary.works.count == 1 {
                            workRows(work)
                        } else {
                            DisclosureGroup(isExpanded: Binding(
                                get: { expandedWorks.contains(work.id) },
                                set: { open in
                                    if open {
                                        expandedWorks.insert(work.id)
                                    } else {
                                        expandedWorks.remove(work.id)
                                    }
                                }
                            )) {
                                workRows(work)
                            } label: {
                                Text("\(work.title) · \(work.actions.count) 项")
                            }
                        }
                    } header: {
                        if summary.works.count == 1 { Text(work.title) }
                    }
                }
            }
            .navigationTitle("本次变更 · \(summary.operationCount) 项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private func workRows(_ work: ExecutionChangeSummary.Work) -> some View {
        ForEach(work.archivePaths, id: \.self) { path in
            VStack(alignment: .leading, spacing: 4) {
                Label("归档目录", systemImage: "folder").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: path).appCopyable(path)
            }
        }
        ForEach(work.actions) { action in
            VStack(alignment: .leading, spacing: 4) {
                if summary.conflictingIds.contains(action.id) {
                    Label("命名冲突", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                if action.op == "rename" {
                    Label(action.oldName, systemImage: "minus").foregroundStyle(.secondary)
                        .accessibilityLabel("原名，\(action.oldName)")
                    Label(action.newName, systemImage: "arrow.right").accessibilityLabel("新名，\(action.newName)")
                } else if action.op == "move" {
                    Text("移动 \(action.oldName.isEmpty ? action.newName : action.oldName)")
                    if let target = action.destLabel ?? action.destParentId ?? action.destRef.flatMap({ summary.directoryNames[$0] }) {
                        Label(target, systemImage: "arrow.turn.down.right").foregroundStyle(.secondary)
                    }
                } else if action.op == "delete" || action.op == "trash" {
                    Text("清理 \(action.oldName)")
                    Text("移入可恢复暂存目录").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(ExecutionEngine.labelOf(action))
                }
                if action.op == "artwork" {
                    Text(action.replaceExisting ? "允许更新已有素材" : "只补缺失素材")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

}

private struct NamingConflictDetails: View {
    let plan: ScrapePlan
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let conflicts = ConflictDetector.detect(in: plan.actions)
        let actions = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        NavigationStack {
            List {
                if conflicts.isEmpty { Text("当前没有命名冲突") }
                ForEach(conflicts, id: \.actionIds) { conflict in
                    Section {
                        ForEach(conflict.actionIds, id: \.self) { id in
                            if let action = actions[id] {
                                VStack(alignment: .leading, spacing: 3) {
                                    if action.op == "artwork" {
                                        let title = action.newName.lowercased().hasSuffix(".nfo") ? "生成 NFO" : "写入刮削素材"
                                        Label(title, systemImage: "doc.badge.plus").appCopyable(title)
                                    } else if action.op == "mkdir" {
                                        Label("新建目录", systemImage: "folder.badge.plus").appCopyable("新建目录")
                                    } else {
                                        let observedName = action.parentId.flatMap { plan.scanListings?[$0] }?
                                            .first { $0.fileId == action.fileId }?.fileName
                                        let name = observedName ?? (action.oldName.isEmpty ? action.newName : action.oldName)
                                        Text(name).appCopyable(name)
                                        if let parent = action.parentId { Text("来源目录：\(parent)").foregroundStyle(.secondary).appCopyable(parent) }
                                        if let file = action.fileId, !file.isEmpty {
                                            Text("文件 ID：\(file)").foregroundStyle(.secondary).appCopyable(file)
                                        }
                                    }
                                }
                            }
                        }
                    } header: {
                        Text(conflict.targetName)
                    } footer: {
                        let firstAction = conflict.actionIds.first.flatMap { actions[$0] }
                        let target = firstAction?.destLabel ?? firstAction?.destRef.flatMap { actions[$0]?.newName } ?? conflict.parentId
                        Text("目标目录：\(target)")
                    }
                }
            }
            .navigationTitle("命名冲突来源").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}
