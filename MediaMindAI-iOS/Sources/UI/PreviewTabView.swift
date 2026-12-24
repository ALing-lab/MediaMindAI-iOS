import Combine
import SwiftUI
import UIKit

/// The primary preview belongs to the workspace, not a scan or an execution card.
struct PreviewWorkspaceView: View {
    let open: (MainRoute) -> Void
    @State private var store = PlanAndTaskStore.shared
    @State private var accounts = AccountStore.shared
    @State private var scan = BackgroundScanManager.shared
    // 只传递绑定，在子视图读取选中值。切换账号无需重新投影、排序所有扫描计划。
    let accountFilter: Binding<PreviewAccountFilter>

    // 账号数据不变时，筛选、网格切换与过渡快照共享投影。隐藏账号按需生成。
    fileprivate final class Source: Identifiable {
        let id: String
        let label: String
        let provider: ProviderKind?
        let plans: [ScrapePlan]
        let session: BackgroundScanSession?
        let name: String

        init(id: String, label: String, provider: ProviderKind?, plans: [ScrapePlan],
             session: BackgroundScanSession?, name: String) {
            self.id = id
            self.label = label
            self.provider = provider
            self.plans = plans
            self.session = session
            self.name = name
        }

        lazy var cards = PreviewWorkspaceScope.cards(in: plans)
        lazy var counts = PreviewWorkspaceScope.recognitionCounts(cards.lazy.map { $0.primary.group })
        lazy var represented = PreviewWorkspaceScope.representedSources(in: plans)
    }

    var body: some View {
        let plans = store.pendingPlans.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let sources = makeSources(plans)
        PreviewFilteredWorkspace(open: open, sources: sources, accountFilter: accountFilter)
    }

    private func makeSources(_ plans: [ScrapePlan]) -> [Source] {
        let plansByAccount = Dictionary(grouping: plans) {
            PreviewWorkspaceScope.accountKey(provider: $0.provider, accountID: $0.accountId)
        }
        let scansByAccount = Dictionary(grouping: scan.sessions) { PreviewWorkspaceScope.accountKey($0.account) }
        let deviceOrder = accounts.accounts.map(PreviewWorkspaceScope.accountKey)
        let keys = Set(plansByAccount.keys).union(scansByAccount.keys)
        let ordered = deviceOrder.filter { keys.contains($0) } + keys.subtracting(deviceOrder).sorted()
        let byTitle = Dictionary(grouping: accounts.accounts, by: PreviewWorkspaceScope.accountTitle)
        let rows = ordered.map { key in
            let ready = plansByAccount[key] ?? []
            let session = scansByAccount[key]?.first
            let account = accounts.accounts.first { PreviewWorkspaceScope.accountKey($0) == key } ?? session?.account
            let provider = account?.provider ?? ProviderKind.ofOrNull(ready.first?.provider)
            let label = account?.label ?? "已移除账号 · \((ready.first?.accountId ?? "").suffix(4))"
            let title = account.map(PreviewWorkspaceScope.accountTitle) ?? "\(provider?.label ?? "云盘") · \(label)"
            let suffix = (byTitle[title]?.count ?? 0) > 1 ? " · \((account?.id ?? key).suffix(4))" : ""
            return Source(id: key, label: label + suffix, provider: provider, plans: ready, session: session,
                          name: title + suffix)
        }
        // Stable provider order; accounts of that provider retain device-list order.
        return ProviderKind.allCases.flatMap { kind in rows.filter { $0.provider == kind } }
            + rows.filter { $0.provider == nil }
    }
}

/// 每次真实切换只有一张旧视口快照；当前滚动视图不与离场内容共享状态。
private struct PreviewFilterDissolve {
    static let duration = 0.18
    let id = UUID()
    let target: PreviewAccountFilter
    let snapshot: PreviewFilterSnapshot?
    var startOpacity = 1.0
    var startedAt: TimeInterval?

    func remainingOpacity(at now: TimeInterval) -> Double {
        guard let startedAt else { return startOpacity }
        return startOpacity * max(0, 1 - max(0, now - startedAt) / Self.duration)
    }
}

/// 不重排旧卡片，也不让快照触发点击、手势或旁白。安全区改变时按窗口对齐，只裁切不拉伸。
private struct PreviewFilterSnapshot: UIViewRepresentable {
    let view: UIView
    let frameInWindow: CGRect

    final class Surface: UIView {
        var frameInWindow = CGRect.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let window else { return }
            let origin = convert(frameInWindow, from: window).origin
            subviews.first?.frame = CGRect(origin: origin, size: frameInWindow.size)
        }
    }

    func makeUIView(context: Context) -> Surface {
        let holder = Surface()
        holder.isUserInteractionEnabled = false
        holder.accessibilityElementsHidden = true
        holder.clipsToBounds = true
        holder.frameInWindow = frameInWindow
        holder.addSubview(view)
        return holder
    }

    func updateUIView(_ view: Surface, context: Context) {}
}

private struct PreviewFilteredWorkspace: View {
    typealias Source = PreviewWorkspaceView.Source
    let open: (MainRoute) -> Void
    let sources: [Source]
    @State private var store = PlanAndTaskStore.shared
    @State private var scan = BackgroundScanManager.shared
    @Binding var accountFilter: PreviewAccountFilter
    @AppStorage("previewGridLayout") private var grid = false
    @ReduceDecorativeMotion private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var removal: Source?
    @State private var message: String?
    @State private var scrollAnchor = MaterialScrollAnchor()
    @State private var viewport: (filter: PreviewAccountFilter, width: CGFloat)?
    @State private var dissolve: PreviewFilterDissolve?

    var body: some View {
        let requested = accountFilter
        let filter = availableFilter(requested)
        let visible = sources.filter { filter.includes($0.id, provider: $0.provider) }
        let transition = !reduceMotion && scenePhase == .active && dissolve?.target == filter ? dissolve : nil
        let waitingForFirstFrame = transition.map { $0.startedAt == nil && $0.snapshot == nil } ?? false
        let readyTransition = viewport?.filter == filter ? transition?.id : nil
        ZStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if visible.isEmpty {
                        ContentUnavailableView("暂无预览作品", systemImage: "rectangle.stack",
                            description: Text("在媒体库中打开云盘并扫描目录，识别出的作品会在这里显示。"))
                            .frame(maxWidth: .infinity)
                    } else {
                        ForEach(visible) { source in
                            sourceSection(source)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background { MaterialScrollMarker(anchor: scrollAnchor).frame(width: 0, height: 0) }
            }
            .scrollBounceBehavior(.always, axes: .vertical)
            .softTopScrollEdge()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                viewportDidLayout(filter, size: size)
            }
            // 在目标内容的首帧就采用新视口，绝不等布局改变后再动画滚回顶部。
            .id(filter)
            .transition(.identity)
            .opacity(waitingForFirstFrame ? 0 : 1)
            // 旧图可见期间不让触摸/旁白进入尚未露出的新账号，顶栏筛选仍可用。
            .allowsHitTesting(transition == nil)
            .accessibilityHidden(transition != nil)
        }
        .overlay(alignment: .topLeading) {
            if let transition, let snapshot = transition.snapshot {
                snapshot
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background { workspaceBackdrop(extendsUnderBars: false) }
                    .clipped()
                    .opacity(transition.startedAt == nil ? transition.startOpacity : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .id(transition.id)
                    .transition(.identity)
            }
        }
        .background { workspaceBackdrop(extendsUnderBars: true) }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { sourceFilter(sources, selected: filter) }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    $grid.withSelectionFeedback(AppHaptics.selectionChanged).wrappedValue.toggle()
                } label: {
                    Image(systemName: grid ? "list.bullet" : "square.grid.2x2")
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: grid)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(grid ? "切换为列表" : "切换为网格")
                .accessibilityValue(grid ? "网格" : "列表")
                .accessibilityIdentifier("previewLayoutToggle")
            }
        }
        // 账号移除时，本帧直接用全部账号；再同步失效的绑定，不先画一个空列表。
        .onChange(of: requested == filter ? nil : requested, initial: true) { _, invalid in
            guard let invalid, accountFilter == invalid else { return }
            withoutViewAnimation { accountFilter = .all }
        }
        .onChange(of: filter) { _, _ in
            if dissolve?.target != availableFilter(accountFilter) { cancelDissolve() }
        }
        .task(id: readyTransition) { @MainActor in
            guard let readyTransition else { return }
            // 新视口已布局。等本轮状态提交，不用延迟滚动或定时器。
            await Task.yield()
            guard !Task.isCancelled else { return }
            startDissolve(for: filter, id: readyTransition)
        }
        .onChange(of: reduceMotion || scenePhase != .active) { _, muted in
            if muted { cancelDissolve() }
        }
        .onDisappear { cancelDissolve() }
        .alert("移出此账号的预览？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { target in
            Button("移出此账号的预览", role: .destructive) { remove(target.plans) }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("仅将「\(target.name)」当前显示的 \(target.cards.count) 部作品移出预览。不删除云盘文件或历史记录。")
        }
        .alert("无法移出预览", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(message ?? "") }
        .accessibilityIdentifier("previewWorkspace")
    }

    private func workspaceBackdrop(extendsUnderBars: Bool) -> some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground).ignoresSafeArea(edges: extendsUnderBars ? .all : [])
            TopAmbientGlow()
        }
    }

    private func availableFilter(_ filter: PreviewAccountFilter) -> PreviewAccountFilter {
        sources.contains { filter.includes($0.id, provider: $0.provider) } ? filter : .all
    }

    private func selectFilter(_ filter: PreviewAccountFilter) {
        let current = availableFilter(accountFilter)
        guard filter != current, availableFilter(filter) == filter else { return }
        // A→B→A 尚未布局 B 时只取消待切换，不让原本停在深处的 A 闪白。
        let next = !reduceMotion && scenePhase == .active && viewport?.filter != filter
            ? makeDissolve(to: filter, current: current) : nil
        withoutViewAnimation {
            dissolve = next
            $accountFilter.withSelectionFeedback(AppHaptics.selectionChanged).wrappedValue = filter
        }
    }

    private func makeDissolve(to filter: PreviewAccountFilter, current: PreviewAccountFilter) -> PreviewFilterDissolve {
        // 连点时保留屏上同一张位图及其剩余透明度，不改抓被遮住的下一账号。
        if let pending = dissolve {
            return PreviewFilterDissolve(target: filter, snapshot: pending.snapshot,
                                         startOpacity: pending.remainingOpacity(at: CACurrentMediaTime()))
        }
        // 只从当前已布局的滚动视口取短暂内存快照，不读取离屏内容。
        guard viewport?.filter == current, let scroll = scrollAnchor.marker?.enclosingScrollView,
              let window = scroll.window, !scroll.bounds.isEmpty,
              let view = scroll.snapshotView(afterScreenUpdates: false) else {
            return PreviewFilterDissolve(target: filter, snapshot: nil)
        }
        let frame = scroll.convert(scroll.bounds, to: window)
        view.frame = CGRect(origin: .zero, size: frame.size)
        return PreviewFilterDissolve(target: filter, snapshot: PreviewFilterSnapshot(view: view, frameInWindow: frame))
    }

    private func viewportDidLayout(_ filter: PreviewAccountFilter, size: CGSize) {
        guard size.width > 0, size.height > 0, filter == availableFilter(accountFilter) else { return }
        if let old = viewport, abs(old.width - size.width) > 0.5 { cancelDissolve() }
        if viewport?.filter != filter || viewport?.width != size.width { viewport = (filter, size.width) }
    }

    private func startDissolve(for filter: PreviewAccountFilter, id: UUID) {
        guard let pending = dissolve, pending.id == id, pending.target == filter, pending.startedAt == nil,
              viewport?.filter == filter, accountFilter == filter, !reduceMotion, scenePhase == .active else { return }
        withAnimation(.linear(duration: PreviewFilterDissolve.duration), completionCriteria: .removed) {
            dissolve?.startedAt = CACurrentMediaTime()
        } completion: {
            // 连续点选后，旧动画的回调不能提前开放新账号的输入。
            if dissolve?.id == id { cancelDissolve() }
        }
    }

    private func cancelDissolve() {
        guard dissolve != nil else { return }
        withoutViewAnimation { dissolve = nil }
    }

    private func openPreview(_ route: MainRoute) {
        cancelDissolve()
        open(route)
    }

    private func filterOption(_ filter: PreviewAccountFilter, title: String, selected: PreviewAccountFilter) -> some View {
        Button { selectFilter(filter) } label: {
            if filter == selected { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
        .accessibilityAddTraits(filter == selected ? .isSelected : [])
    }

    private func sourceFilter(_ sources: [Source], selected: PreviewAccountFilter) -> some View {
        let kind: ProviderKind?
        let title: String
        let value: String
        switch selected {
        case .all:
            (kind, title, value) = (nil, "全部账号", "全部账号")
        case .provider(let provider):
            (kind, title, value) = (provider, provider.label, provider.label)
        case .account(let id):
            let source = sources.first { $0.id == id }
            (kind, title, value) = (source?.provider, source?.label ?? "全部账号", source?.name ?? "全部账号")
        }
        return Menu {
            filterOption(.all, title: "全部账号", selected: selected)
            ForEach(ProviderKind.allCases) { provider in
                if sources.filter({ $0.provider == provider }).count > 1 || selected == .provider(provider) {
                    filterOption(.provider(provider), title: "\(provider.label) · 全部账号", selected: selected)
                }
            }
            ForEach(sources) { source in filterOption(.account(source.id), title: source.name, selected: selected) }
        } label: {
            HStack(spacing: 6) {
                Group {
                    if let kind {
                        ProviderBadgeIcon(kind: kind, size: 22)
                    } else {
                        Image(systemName: "line.3.horizontal.decrease")
                    }
                }
                .fixedSize()
                Text(title).lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.8)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(kind.map(MMTheme.providerColor) ?? MMTheme.accent)
            .frame(minWidth: 44, maxWidth: 120, minHeight: 44)
            .contentShape(Rectangle())
        }
        // 顶栏按图标与账号名的合计宽度布局，避免普通按钮被压成单图标宽度。
        .fixedSize(horizontal: true, vertical: false)
        .disabled(sources.isEmpty)
        .accessibilityLabel("筛选云盘和账号")
        .accessibilityValue(value)
        .accessibilityIdentifier("previewAccountFilter")
    }

    private func sourceSection(_ source: Source) -> some View {
        let cards = source.cards
        let represented: Set<Scanner.RecognizedWork.Source> = source.session == nil ? [] : source.represented
        return Section {
            PreviewAccountCards(accountKey: source.id, plans: source.plans, cards: cards, session: source.session,
                                represented: represented, grid: grid, open: openPreview)
        } header: {
            VStack(alignment: .leading, spacing: 0) {
                if !source.plans.isEmpty {
                    let counts = source.counts
                    accountHeader(source, matched: counts.matched)
                    if counts.unmatched > 0 {
                        Text("未识别：\(counts.unmatched)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Label(source.name, systemImage: "viewfinder")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.primary.opacity(0.66))
                        .accessibilityAddTraits(.isHeader)
                }
                if let session = source.session { PreviewScanProgress(session: session) }
            }
            .padding(.top, 8)
        }
    }

    private func accountHeader(_ source: Source, matched: Int) -> some View {
        let showResults = {
            AppHaptics.navigationRowOpened()
            openPreview(.preview(source.id))
        }
        return HStack(spacing: 0) {
            Button(action: showResults) {
                Text(source.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.primary.opacity(0.66))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(source.name)
            .accessibilityHint("查看识别结果")
            .accessibilityAddTraits(.isHeader)

            Text("(\(matched))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize()
                .padding(.horizontal, 6)
                .accessibilityLabel("已识别 \(matched) 部")
                .accessibilityIdentifier("previewRecognitionSummary")

            Button(action: showResults) {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
            Spacer(minLength: 0)

            Button(role: .destructive) {
                removal = source
            } label: {
                Image(systemName: "minus.circle")
                    .font(.title3)
                    .foregroundStyle(.red)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移出此账号的待整理预览，\(source.name)")
            .accessibilityHint("确认后仅移出此账号的待整理作品，不删除云盘文件或历史记录")
            .disabled(removalBlocked(source.plans))
        }
    }

    private func removalBlocked(_ plans: [ScrapePlan]) -> Bool {
        guard let first = plans.first, scan.session(accountId: first.accountId) == nil else { return true }
        let ids = Set(plans.map(\.id))
        return TaskQueue.shared.items.contains { ids.contains($0.planId) }
    }

    private func remove(_ plans: [ScrapePlan]) {
        guard !removalBlocked(plans) else {
            message = "该账号正在扫描或已有排队操作，请稍后再试。"
            return
        }
        do { try store.removeAccountPreviews(expected: plans) }
        catch { message = error.localizedDescription }
    }
}

/// 各次扫描共用一个网格，跨计划连续排版。临时卡片仍不可操作。
private struct PreviewAccountCards: View {
    let accountKey: String
    let plans: [ScrapePlan]
    let cards: [PreviewWorkspaceScope.Card]
    let session: BackgroundScanSession?
    let represented: Set<Scanner.RecognizedWork.Source>
    @State private var arrivals = PreviewArrivals()
    @State private var lastScanBinding: String?
    let grid: Bool
    let open: (MainRoute) -> Void
    @State private var details: [PreviewWorkspaceScope.Work.ID: PreviewWorkspaceScope.CardInfo] = [:]

    var body: some View {
        let sources = plans.map { PreviewWorkspaceScope.CardSource(plan: $0, grouped: true) }
        let binding = session?.binding ?? lastScanBinding
        let boundPlans = Set(plans.compactMap { $0.scanBinding == binding && binding != nil ? $0.id : nil })
        PreviewCards(grid: grid) {
            ForEach(cards) { card in
                let work = card.primary
                let group = work.group
                let info = details[card.id]
                let count = card.sources.count
                let status = info?.status ?? (group.needsManualMatchReview ? "待确认" : "已识别")
                let copies = info?.hasCopies == true ? " · 含重复视频" : (info?.unverifiedCopies == true ? " · 同名待核实" : "")
                Button {
                    AppHaptics.navigationRowOpened()
                    open(.preview(accountKey, workID: work.id))
                } label: {
                    PreviewWorkCard(grid: grid, title: group.title.isEmpty ? group.folderName : group.title,
                                    year: group.year, path: work.path, poster: group.posterPath,
                                    status: status, sourceCount: count, copies: copies,
                                    kind: group.kind, info: info)
                }
                .buttonStyle(.plain)
                .accessibilityHint("查看作品详情")
                .mergeAnchor(group.tmdbId.flatMap { id in
                    guard id > 0, !group.needsManualMatchReview,
                          boundPlans.contains(work.id.plan)
                    else { return nil }
                    return Scanner.RecognizedWork.Identity(kind: group.kind == "collection" ? "movie" : group.kind, tmdbID: id)
                })
            }
            if let session, !session.isCancelling, !session.isComplete {
                let existing = Set(plans.filter { $0.scanBinding == session.binding }.flatMap { plan in
                    plan.groups.compactMap { group -> Scanner.RecognizedWork.Identity? in
                        guard !group.needsManualMatchReview, let id = group.tmdbId, id > 0 else { return nil }
                        return .init(kind: group.kind, tmdbID: id)
                    }
                })
                LiveCards(session: session, existing: existing, represented: represented, grid: grid,
                          arrivals: arrivals, priorCount: cards.count)
            }
        }
        .mergeLandings(session: session, grid: grid)
        .onChange(of: session?.id, initial: true) { old, new in
            if old != new { arrivals = PreviewArrivals() }
            if let session { lastScanBinding = session.binding }
        }
        .task(id: sources) {
            let next = await PreviewWorkspaceScope.CardSource.details(for: cards, in: sources)
            if !Task.isCancelled { details = next }
        }
    }

    private struct LiveCards: View {
        let session: BackgroundScanSession
        let existing: Set<Scanner.RecognizedWork.Identity>
        let represented: Set<Scanner.RecognizedWork.Source>
        let grid: Bool
        let arrivals: PreviewArrivals
        let priorCount: Int

        var body: some View {
            let live = session.works.filter { work in
                !existing.contains(work.identity) && !represented.contains(work.id)
                    && (work.fileId.map { !represented.contains(.file($0)) } ?? true)
            }
            let ready = live.prefix { session.thumbnails[$0.id]?.canEnter != false }
            ForEach(Array(ready.enumerated()), id: \.element.id) { index, work in
                PreviewWorkCard(grid: grid, title: work.title, year: work.year,
                                path: work.sourceLabel, poster: work.posterPath,
                                status: session.isPaused ? "已识别 · 扫描已暂停" : "已识别 · 扫描中",
                                kind: work.identity.kind, thumbnail: session.thumbnails[work.id])
                    .mergeAnchor(work.identity)
                    .modifier(PreviewLanding(arrivals: arrivals, key: work.id, grid: grid,
                                             firstRow: priorCount + index < (grid ? 3 : 1),
                                             recognizedAt: session.recognizedAt[work.id]))
                    .transition(.identity)
            }
        }
    }
}

/// 更新扫描进度时不重算已核对作品。
private struct PreviewScanProgress: View {
    let session: BackgroundScanSession

    var body: some View {
        Text(session.isCancelling ? "正在取消扫描…" : session.isPaused ? "扫描已暂停" : "正在扫描 · \(session.progressText)")
            .font(.caption).foregroundStyle(.secondary)
            .padding(.top, 3)
    }
}

private struct PreviewCards<Content: View>: View {
    let grid: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        let column = GridItem(.flexible(minimum: 0), spacing: 12, alignment: .top)
        LazyVGrid(columns: Array(repeating: column, count: grid ? 3 : 1), spacing: grid ? 16 : 12, content: content)
    }
}

private struct ResultBadge: View {
    let title: String
    let tint: Color

    var body: some View {
        Text(title)
            .font(WorkBadge.labelFont)
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

struct WorkRecognitionBadges: View {
    let confidence: String?
    let multipleVersions: Bool
    var versionTitle = "多版本"
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let conf = confidence, !conf.isEmpty {
            let confColor: Color = switch conf {
            case "高": MMTheme.greenOk
            case "手动": MMTheme.accent
            case "中": .orange
            default: MMTheme.redErr
            }
            ResultBadge(title: "置信度：\(conf)", tint: confColor)
        }

        if multipleVersions {
            ResultBadge(title: versionTitle, tint: WorkBadge.versionTint(colorScheme))
        }
    }
}

struct WorkBadge: View {
    enum Kind {
        case quantity(Int, String)
        case multipleVersions
        case ready
        case pending
    }

    fileprivate static let labelFont = Font.caption2.weight(.medium)

    let kind: Kind
    @ScaledMetric(relativeTo: .caption2) private var scale: CGFloat = 1
    @Environment(\.colorScheme) private var colorScheme

    // 以多版本紫色为基准，共用饱和度，按色相调整亮度。
    private static func tint(_ scheme: ColorScheme, hue: Double, dark: Double, light: Double) -> Color {
        Color(hue: hue / 360, saturation: scheme == .dark ? 0.40 : 0.57,
              brightness: scheme == .dark ? dark : light)
    }

    static func versionTint(_ scheme: ColorScheme) -> Color {
        tint(scheme, hue: 275, dark: 1, light: 0.89)
    }

    private static func rgb(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double(hex >> 16) / 255,
              green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    private var label: (title: String, tint: Color, background: Color) {
        let title: String
        let tint: Color
        switch kind {
        case let .quantity(count, unit):
            title = "\(count) \(unit)"
            let dark = colorScheme == .dark
            return (title, Self.rgb(dark ? 0xFFBE85 : 0x9A5016), Self.rgb(dark ? 0x46301E : 0xFBE5D2))
        case .multipleVersions:
            title = "多版本"
            tint = Self.versionTint(colorScheme)
        case .pending:
            title = "待确认"
            tint = Self.tint(colorScheme, hue: 210, dark: 0.91, light: 0.66)
        case .ready:
            title = "可整理"
            tint = Self.tint(colorScheme, hue: 142, dark: 0.85, light: 0.52)
        }
        return (title, tint, tint.opacity(0.14))
    }

    var body: some View {
        let badge = label
        Text(badge.title)
            .font(Self.labelFont)
            .foregroundStyle(badge.tint)
            .lineLimit(1)
            .padding(.horizontal, 3.5 * scale)
            .frame(minWidth: 39 * scale, minHeight: 17 * scale)
            .background(badge.background, in: Capsule())
            .fixedSize()
    }
}

struct WorkMetadataRow<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing, content: content)
            VStack(alignment: .leading, spacing: 4, content: content)
        }
    }
}

// 每个账号的列表独立收集目标。只在事件到达时检查可见性，不缓存待播放的离屏事件。
private typealias MergeID = Scanner.RecognizedWork.Identity
private struct MergeAnchors: PreferenceKey {
    static var defaultValue: [MergeID: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [MergeID: Anchor<CGRect>], nextValue: () -> [MergeID: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { first, _ in first })
    }
}

extension View {
    func mergeAnchor(_ id: Scanner.RecognizedWork.Identity?) -> some View {
        anchorPreference(key: MergeAnchors.self, value: .bounds) { anchor in
            guard let id else { return [:] }
            return [id: anchor]
        }
    }

    func mergeLandings(session: BackgroundScanSession?, grid: Bool) -> some View {
        overlayPreferenceValue(MergeAnchors.self) { anchors in
            MergeLandingLayer(session: session, grid: grid, anchors: anchors)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct MergeLandingLayer: View {
    struct Pulse: Identifiable {
        let id = UUID()
        let event: Scanner.MergeEvent
        let thumbnail: ScanPoster
    }
    let session: BackgroundScanSession?
    let grid: Bool
    let anchors: [MergeID: Anchor<CGRect>]
    @State private var pulses: [MergeID: [Pulse]] = [:]
    @ReduceDecorativeMotion private var reduceMotion
    @Environment(\.scenePhase) private var phase

    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.bounds(of: .scrollView) ?? CGRect(origin: .zero, size: proxy.size)
            ZStack(alignment: .topLeading) {
                ForEach(pulses.values.compactMap { $0.first }) { pulse in
                    if let anchor = anchors[pulse.event.target] {
                        let rect = proxy[anchor]
                        MergeLandingFace(event: pulse.event, grid: grid, thumbnail: pulse.thumbnail) {
                            let key = pulse.event.target
                            guard pulses[key]?.first?.id == pulse.id else { return }
                            pulses[key]?.removeFirst()
                            if pulses[key]?.isEmpty == true { pulses[key] = nil }
                        }
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .onReceive(session?.mergeEvents.eraseToAnyPublisher() ?? Empty<ScanMergeNotice, Never>().eraseToAnyPublisher()) { notice in
                let event = notice.event
                guard phase == .active, !reduceMotion, let anchor = anchors[event.target],
                      viewport.intersects(proxy[anchor]) else { return }
                pulses[event.target, default: []].append(Pulse(event: event, thumbnail: notice.thumbnail))
            }
            .onChange(of: Set(anchors.keys)) { _, keys in
                pulses = pulses.filter { keys.contains($0.key) }
            }
            .onChange(of: session?.id) { _, next in if next != nil { pulses.removeAll() } }
            .onChange(of: grid) { _, _ in pulses.removeAll() }
            .onChange(of: phase) { _, _ in pulses.removeAll() }
            .onDisappear { pulses.removeAll() }
        }
    }
}

private struct MergeLandingFace: View {
    let event: Scanner.MergeEvent
    let grid: Bool
    @State private var lifted = true
    let thumbnail: ScanPoster
    let finished: () -> Void
    @State private var alpha = 0.0

    private var poster: some View {
        Color(uiColor: .secondarySystemGroupedBackground)
            .aspectRatio(2.0 / 3, contentMode: .fit)
            .overlay {
                if let image = thumbnail.image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: event.incoming.kind == "tv" ? "tv" : "film")
                        .foregroundStyle(.secondary)
                }
            }
    }

    var body: some View {
        Group {
            if grid {
                poster
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                HStack(spacing: 10) {
                    poster.clipShape(RoundedRectangle(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(event.incoming == event.target ? event.detail : "合并至系列")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(7)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(WorkCardSurface(lifted: lifted))
            }
        }
        .scaleEffect(lifted ? 1.05 : 1)
        .offset(y: lifted ? (grid ? -34 : -28) : 0)
        .opacity(alpha)
        .task(id: thumbnail.canEnter) {
            guard thumbnail.canEnter, !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.12)) { alpha = 1 }
            withAnimation(.timingCurve(0.22, 0.72, 0.25, 1, duration: 0.36)) { lifted = false }
            do { try await Task.sleep(for: .milliseconds(340)) } catch { return }
            withAnimation(.easeInOut(duration: 0.18)) { alpha = 0 }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            finished()
        }
    }
}

/// 每个账号分区独立消费新到的作品。懒加载重建、切换布局和返回预览不重播。
private final class PreviewArrivals {
    private let opened = CACurrentMediaTime()
    private var shown = Set<Scanner.RecognizedWork.Source>()
    private var nextStart: TimeInterval = 0

    func delay(for key: Scanner.RecognizedWork.Source, recognizedAt: TimeInterval?) -> TimeInterval? {
        let now = CACurrentMediaTime()
        guard let recognizedAt, recognizedAt >= opened, now - recognizedAt < 0.45,
              shown.insert(key).inserted else { return nil }
        // 缓存同时命中多部时略微错开，限制等待时间，避免积压。
        let start = min(now + 0.18, max(now, nextStart))
        nextStart = start + 0.055
        return start - now
    }
}

private struct PreviewLanding: ViewModifier {
    let arrivals: PreviewArrivals
    let key: Scanner.RecognizedWork.Source
    let grid: Bool
    let firstRow: Bool
    let recognizedAt: TimeInterval?
    @ReduceDecorativeMotion private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var lifted = true
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .environment(\.previewCardLifted, lifted)
            .scaleEffect(lifted ? 1.05 : 1)
            .offset(y: lifted ? (firstRow ? -10 : (grid ? -32 : -27)) : 0)
            .opacity(visible ? 1 : 0)
            .zIndex(lifted ? 1 : 0)
            .onAppear {
                guard let delay = arrivals.delay(for: key, recognizedAt: recognizedAt),
                      !reduceMotion, phase == .active else {
                    lifted = false
                    visible = true
                    return
                }
                withAnimation(.easeOut(duration: 0.17).delay(delay)) { visible = true }
                withAnimation(.timingCurve(0.22, 0.72, 0.25, 1, duration: 0.36).delay(delay)) { lifted = false }
            }
    }
}

private struct PreviewLiftKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var previewCardLifted: Bool {
        get { self[PreviewLiftKey.self] }
        set { self[PreviewLiftKey.self] = newValue }
    }
}

@MainActor
private final class MaterialScrollAnchor {
    weak var marker: UIView?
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

private struct PreviewWorkCard: View {
    @Environment(\.previewCardLifted) private var lifted
    let grid: Bool
    let title: String
    let year: String
    let path: String
    let poster: String?
    let status: String
    var sourceCount = 1
    var copies = ""
    var kind = ""
    var info: PreviewWorkspaceScope.CardInfo?
    var thumbnail: ScanPoster? = nil
    @Environment(\.displayScale) private var displayScale
    @State private var gridSize: CardPosterSize?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var listScale: CGFloat = 1
    @State private var loaded: (key: PreviewWorkspaceScope.CardLookup, value: PreviewWorkspaceScope.CardMetadata)?

    var body: some View {
        let lookup = info?.lookup
        let heading = PreviewWorkspaceScope.CardHeading(title: title, year: year, poster: poster, kind: kind,
            info: info, metadata: loaded?.key == lookup ? loaded?.value : nil)
        let versions = info?.multipleVersions == true
        let files = info?.scannedFiles
        let sources = sourceCount > 1 ? "\(sourceCount) 个来源" : ""
        let summary = [files?.fileSummary ?? "", sources].filter { !$0.isEmpty }.joined(separator: " · ")
        let accessible = dynamicTypeSize.isAccessibilitySize
        Group {
            if grid {
                VStack(alignment: .leading, spacing: 6) {
                    cover(heading.poster)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(heading.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        WorkMetadataRow(spacing: 4) {
                            if !heading.detail.isEmpty || heading.amount == nil {
                                Text(heading.detail.isEmpty ? (kind == "unmatched" ? "待确认" : "—") : heading.detail)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if let amount = heading.amount {
                                WorkBadge(kind: .quantity(amount.count, amount.unit))
                            }
                            if versions {
                                WorkBadge(kind: .multipleVersions)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 8)
                }
            } else {
                HStack(spacing: 12) {
                    cover(heading.poster).frame(width: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        listHeading(heading, versions: versions)
                            .frame(height: accessible ? nil : 21 * listScale)
                        Group {
                            if !path.isEmpty {
                                HStack(spacing: 4) {
                                    Image(systemName: "folder")
                                    Text(PreviewWorkspaceScope.compactPath(path))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .foregroundStyle(Color.primary.opacity(0.55))
                                .frame(height: accessible ? nil : 17 * listScale)
                            }
                            if !summary.isEmpty {
                                HStack(spacing: 4) {
                                    ScanProgressIcon(size: 13 * listScale)
                                    ViewThatFits(in: .horizontal) {
                                        Text(summary).fixedSize()
                                        VStack(alignment: .leading, spacing: 2) {
                                            if let files { Text(files.fileSummary) }
                                            if !sources.isEmpty { Text(sources) }
                                        }
                                        .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .frame(minHeight: 17 * listScale)
                            }
                            HStack(spacing: 0) {
                                statusLabel
                                if !copies.isEmpty { Text(copies) }
                            }
                            .frame(minHeight: 17 * listScale)
                        }
                        .font(.system(size: 13 * listScale))
                        .foregroundStyle(Color.primary.opacity(0.72))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 12)
                .modifier(WorkCardSurface(lifted: lifted))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([heading.title, heading.note,
            versions ? "多版本" : "", path, files?.summary ?? "", sources, status + copies].filter { !$0.isEmpty }.joined(separator: "，"))
        .task(id: lookup) {
            guard let lookup, loaded?.key != lookup, let value = await lookup.load(), !Task.isCancelled else { return }
            loaded = (lookup, value)
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        if status == "可整理" {
            WorkBadge(kind: .ready)
        } else if status == "待确认" {
            WorkBadge(kind: .pending)
        } else {
            Text(status)
        }
    }

    private func listHeading(_ heading: PreviewWorkspaceScope.CardHeading, versions: Bool) -> some View {
        let accessible = dynamicTypeSize.isAccessibilitySize
        let layout = accessible
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            Text(heading.title)
                .font(.system(size: 17 * listScale, weight: .semibold))
                .lineLimit(accessible ? nil : 1)
            if !heading.detail.isEmpty {
                Text(heading.detail)
                    .font(.system(size: 15 * listScale))
                    .foregroundStyle(Color.primary.opacity(0.60))
                    .fixedSize(horizontal: !accessible, vertical: true)
            }
            if let amount = heading.amount {
                WorkBadge(kind: .quantity(amount.count, amount.unit))
            }
            if versions {
                WorkBadge(kind: .multipleVersions)
            }
        }
    }

    private func cover(_ path: String?) -> some View {
        let size = grid ? gridSize : CardPosterSize.list
        let url = path.flatMap { path in size.flatMap { AppSettings.shared.imageUrl(path: path, size: $0.token) } }
        return Color.secondary.opacity(0.10)
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                if let image = thumbnail?.image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
                // 大网格在小图上原位补清晰度，等待时不清空已有海报。
                if let size, thumbnail == nil || size.rawValue > (thumbnail?.size.rawValue ?? 0) {
                    TmdbImageView(url: url, placeholderSystemName: kind == "tv" ? "tv" : "film",
                                  allowRetry: false, hidePlaceholderOnFailure: thumbnail?.image != nil, cardThumbnail: true)
                } else if thumbnail?.image == nil {
                    Image(systemName: kind == "tv" ? "tv" : "film").foregroundStyle(.secondary)
                }
            }
            .onGeometryChange(for: CardPosterSize.self) { geometry in
                CardPosterSize.forGrid(pixels: geometry.size.width * displayScale)
            } action: { measured in
                if grid { gridSize = measured }
            }
            .clipShape(RoundedRectangle(cornerRadius: grid ? 13 : 8, style: .continuous))
    }
}

/// 识别结果预览、作品策略调整、冲突预警、批量手动修正与保留区。
struct PreviewTabView: View {
    private typealias Work = PreviewWorkspaceScope.Work
    private typealias Results = PreviewWorkspaceScope.Results
    private static let resultsTitle = "识别结果"
    private static let clearVisibleSelectionRed = Color(uiColor: UIColor { traits in
        if traits.userInterfaceStyle == .dark {
            return UIColor(red: 1, green: 123 / 255.0, blue: 116 / 255.0, alpha: 1)
        }
        return UIColor(red: 184 / 255.0, green: 28 / 255.0, blue: 26 / 255.0, alpha: 1)
    })
    let accountKey: String
    let initialWorkID: PreviewWorkspaceScope.Work.ID?
    let onReturn: () -> Void
    let onStartExecution: () -> Void
    @Environment(\.layoutDirection) private var layoutDirection
    @ReduceDecorativeMotion private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ScaledMetric(relativeTo: .footnote) private var expandedCapsuleHeight: CGFloat = 32
    @ScaledMetric(relativeTo: .footnote) private var capsuleFontSize: CGFloat = 13
    @State private var showSearch = false
    @State private var wantsSearchFocus = false
    @FocusState private var searchFocused: Bool

    @State private var planStore = PlanAndTaskStore.shared
    @State private var settledManualTab = false
    @State private var resultMotion = PageMotion(tapTiming: .resultTap)
    @State private var readyActionHeight: CGFloat = 0
    @State private var manualActionHeight: CGFloat = 0
    @State private var searchBarHeight: CGFloat = 0
    @State private var manualTab = false
    @State private var detailGroup: Work?
    @State private var comparingCopy = false
    @State private var reviewedInputs: [PreviewWorkspaceScope.CardSource] = []
    @State private var copySessions: [Work.ID: CopyReviewSession] = [:]
    @State private var chosenFiles: [String: String] = [:]
    @State private var choosingCopy = false
    @State private var mergedInfo: [Work.ID: PreviewWorkspaceScope.CardInfo] = [:]
    @State private var didOpenInitialWork = false
    private struct RematchRequest: Identifiable {
        let id = UUID()
        let works: [Work]
        let drafts: [ScrapePlan]
        let targets: [MatchTargetGroup]
        let scoped: Bool
    }

    @State private var rematchRequest: RematchRequest?
    @State private var rematchApplying = false
    @State private var rematchError: String?
    @State private var editingStrategyGroup: Work?
    @State private var strategyEpisodeGroups: [TmdbEpisodeGroupSummary] = []
    @State private var strategyLoadEpoch = 0
    @State private var strategyApplying = false
    @State private var strategyError: String?
    @State private var categoryFilter: String?
    @State private var searchQuery = ""
    @State private var filmPolicyRequest: FilmPolicyRequest?
    private struct BatchReview: Identifiable {
        let id = UUID()
        let mode: BatchScrapeEdit.Mode
        let edits: [BatchScrapeEdit]
        var count: Int { edits.reduce(0) { $0 + $1.changes.count } }
        var conflicts: [BatchScrapeEdit.Change] { edits.flatMap(\.conflicts) }
    }

    @State private var batchScrapeEdit: BatchReview?
    @State private var batchScrapeNotice: String?
    @State private var conflictSource: ScrapePlan?
    @State private var renameSource: String?
    @State private var renameScopeError: String?

    @State private var batchSelectedManualIds: Set<Work.ID> = []
    private struct IncompleteVersionConfirmation {
        let title: String
        let drafts: [ScrapePlan]
        let included: Set<Work.ID>
        let message: String
    }

    @State private var checkingVersionCoverage = false
    @State private var versionCoverageTask: Task<Void, Never>?
    @State private var movieEditTask: Task<Void, Never>?
    @State private var incompleteVersion: IncompleteVersionConfirmation?
    @State private var errorMsg: String?

    private var drafts: [ScrapePlan] { planStore.pendingDrafts(accountKey: accountKey) }

    private func source(_ id: String) -> ScrapePlan? {
        guard let draft = planStore.pendingPlan(id: id),
              PreviewWorkspaceScope.accountKey(provider: draft.provider, accountID: draft.accountId) == accountKey else { return nil }
        return draft
    }

    private struct CardSource {
        let plan: ScrapePlan
        let actions: [String: [PlanAction]]
        let movies: [String: PreviewVersions.MoviePreview]
        let movieSizes: [String: Int64]
        let archiveCleared: Bool
        let pendingArchive: Bool
        let previousTarget: ArchiveTargetDirectory?
        let unverified: Bool
        let renameWarning: String?
        let conflictExample: String?
        let conflictCount: Int

        init(plan: ScrapePlan, target: ArchiveTargetDirectory?) {
            self.plan = plan
            let pending = PreviewVersions.pendingActionsByGroup(in: plan)
            actions = pending
            movies = PreviewVersions.moviePreviews(plan: plan, actionsByGroup: pending)
            var sizes: [String: Int64] = [:]
            if !movies.isEmpty || plan.groups.contains(where: { $0.kind == "collection" }) {
                for entries in plan.scanListings?.values ?? [:].values {
                    for file in entries where !file.isDir && file.size > 0 { sizes[file.fileId] = file.size }
                }
            }
            movieSizes = sizes
            archiveCleared = plan.archiveTargetWasCleared(target)
            previousTarget = plan.previousArchiveTarget(ifDifferentFrom: target)
            let submitted = Set(plan.submittedActionIds ?? [])
            pendingArchive = (archiveCleared || previousTarget != nil) && plan.actions.contains {
                !$0.done && !submitted.contains($0.id) && AdaptiveDirectoryPlanner.isManagedArchiveAction($0)
            }
            unverified = plan.hasUnverifiedArchiveActions
            renameWarning = renameOnlyWarning(in: plan)
            let conflicts = previewNamingConflicts(for: plan)
            conflictExample = conflicts.first?.targetName
            conflictCount = conflicts.count
        }
    }

    private struct ResultRequest: Equatable, Sendable {
        let drafts: [ScrapePlan]
        let target: ArchiveTargetDirectory?

        nonisolated func prepare() async -> ResultIndex {
            ResultIndex(drafts, target: target)
        }
    }

    // 导航、搜索焦点和布局变化都沿用上一次结果。原始计划或归档目标变化才重建。
    private struct ResultIndex: Sendable {
        let drafts: [ScrapePlan]
        let target: ArchiveTargetDirectory?
        let raw: Results
        let inputs: [PreviewWorkspaceScope.CardSource]
        let inventory: [PreviewWorkspaceScope.CardSource]
        let cards: [String: CardSource]

        init(_ drafts: [ScrapePlan], target: ArchiveTargetDirectory?) {
            self.drafts = drafts
            self.target = target
            let raw = Results(drafts)
            self.raw = raw
            let combined = Set(raw.checks.flatMap { $0.sources.map(\.id.plan) })
            inputs = drafts.filter { combined.contains($0.id) }.map { .init(plan: $0, grouped: true) }
            inventory = inputs.map { $0.ignoringSelection() }
            cards = raw.sources.mapValues { CardSource(plan: $0, target: target) }
        }
    }

    private struct ResultDisplay {
        let checking: Bool
        let category: String?
        let query: String
        let results: Results
        let ready: [PreviewWorkspaceScope.ResultSection]
        let manual: [PreviewWorkspaceScope.ResultSection]
        let filters: [String]
        let actions: Results.VisibleSelection

        init(reviewed: Results, checking: Bool, category: String?, query: String) {
            self.checking = checking
            self.category = category
            self.query = query
            results = reviewed
            let sections = reviewed.sections(manual: false, category: category, query: query)
            ready = sections
            manual = reviewed.sections(manual: true, category: nil, query: query)
            filters = reviewed.filters
            actions = reviewed.visibleSelection(in: sections)
        }
    }

    private final class ResultCache {
        private var last: ResultIndex?
        private var visible: ResultDisplay?

        func install(_ index: ResultIndex) {
            last = index
            visible = nil
        }

        func index(_ drafts: [ScrapePlan], target: ArchiveTargetDirectory?) -> ResultIndex {
            if let last, last.target == target, last.drafts == drafts { return last }
            let next = ResultIndex(drafts, target: target)
            install(next)
            return next
        }

        func display(_ index: ResultIndex, details: [Work.ID: PreviewWorkspaceScope.CardInfo],
                     checking: Bool, category: String?, query: String) -> ResultDisplay {
            if let visible, visible.checking == checking, visible.category == category,
               visible.query == query { return visible }
            // install 在草稿变化时清理 visible。只改搜索或分类时复用已核对的版本和提交范围。
            let reviewed: Results
            if let visible, visible.checking == checking { reviewed = visible.results }
            else { reviewed = index.raw.reviewing(details) }
            let next = ResultDisplay(reviewed: reviewed, checking: checking, category: category, query: query)
            visible = next
            return next
        }

        func card(for id: Work.ID, in drafts: [ScrapePlan]) -> PreviewWorkspaceScope.Card? {
            func includes(_ card: PreviewWorkspaceScope.Card) -> Bool { card.sources.contains { $0.id == id } }
            if let last, last.drafts == drafts {
                return last.raw.readyCards.first(where: includes) ?? last.raw.manualCards.first(where: includes)
            }
            return PreviewWorkspaceScope.cards(in: drafts).first(where: includes)
        }
    }

    @State private var resultCache = ResultCache()
    @State private var preparedFirstPage = false

    private var compactCapsuleHeight: CGFloat { max(27, expandedCapsuleHeight - 5) }
    private var topBarHeight: CGFloat { max(52, compactCapsuleHeight + 12) }

    private var previewPageContent: some View {
        Group {
            let drafts = self.drafts
            if let first = drafts.first, !preparedFirstPage, drafts.reduce(0, { $0 + $1.actions.count }) > 300 {
                // 大计划冷启动先让出导航首帧。取消、换账号或变更计划后丢弃旧结果。
                let request = ResultRequest(drafts: drafts, target: AppSettings.shared.archiveTargets[first.accountId])
                ProgressView("正在准备识别结果…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topLeading) {
                        previewBackButton.padding(.horizontal, 20).frame(height: topBarHeight)
                    }
                    .task(id: request) {
                        guard !Task.isCancelled else { return }
                        let index = await request.prepare()
                        guard !Task.isCancelled else { return }
                        resultCache.install(index)
                        preparedFirstPage = true
                    }
            } else if let first = drafts.first {
                let settings = AppSettings.shared
                let index = resultCache.index(drafts, target: settings.archiveTargets[first.accountId])
                let raw = index.raw
                let combined = raw.checks
                let inputs = index.inputs
                let inventory = index.inventory
                let checking = reviewedInputs != inventory
                let details = checking ? [:] : mergedInfo
                let display = resultCache.display(index, details: details, checking: checking,
                                                  category: categoryFilter, query: searchQuery)
                let results = display.results
                let categories = manualTab ? [] : display.filters
                let cards = index.cards
                let archiveConfigured = settings.policies(for: first.accountId).hasArchiveTarget(for: first.accountId)
                let bar = previewTopBar()
                let backdrop = previewBarBackground
                ZStack(alignment: .bottom) {
                    GeometryReader { viewport in
                        InlineSegmentedPager(pages: [false, true], selection: $manualTab,
                                             initialHeight: viewport.size.height, motion: resultMotion,
                                             fixedHeight: viewport.size.height,
                                             didSettle: { settledManualTab = $0 }) { isManual in
                            let sections = isManual ? display.manual : display.ready
                            ScrollViewReader { scroll in
                                ScrollView(.vertical) {
                                    VStack(spacing: 12) {
                                        previewHeader
                                            .anchorPreference(key: PreviewPageBounds.self, value: .bounds) { [isManual: $0] }
                                            .id(PreviewScrollAnchor.top)
                                        LazyVStack(alignment: .leading, spacing: 12) {
                                            if !isManual, let categoryFilter {
                                                categoryChip(categoryFilter).padding(.horizontal, 20)
                                            }
                                            if let errorMsg {
                                                Text(errorMsg).font(.footnote).foregroundStyle(MMTheme.redErr).padding(.horizontal, 20)
                                            }
                                            if !isManual {
                                                ForEach(drafts) { draft in
                                                    if let source = cards[draft.id] { previewWarnings(source) }
                                                }
                                            }
                                            if checking {
                                                ProgressView("正在核对来源").font(.footnote).frame(maxWidth: .infinity)
                                            } else if sections.isEmpty {
                                                ContentUnavailableView(
                                                    isManual && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                                        ? "没有待手动识别的项目" : "暂无匹配作品",
                                                    systemImage: "magnifyingglass"
                                                )
                                            }
                                            resultCards(cards, sections: sections, details: details, results: results, isManual: isManual, currentArchiveConfigured: archiveConfigured)
                                        }
                                        .padding(.bottom, 12)
                                    }
                                }
                                .scrollTargetBehavior(ResultListScrollBehavior())
                                .scrollBounceBehavior(.always, axes: .vertical)
                                .scrollIndicators(.automatic, axes: .vertical)
                                .onChange(of: categoryFilter) { _, _ in
                                    if !isManual { scroll.scrollTo(PreviewScrollAnchor.top, anchor: .top) }
                                }
                                // Each list keeps its own resting height throughout a swipe.
                                .padding(.bottom, bottomInset(manual: isManual))
                            }
                        }
                        .overlayPreferenceValue(PreviewPageBounds.self) { anchors in
                            GeometryReader { geometry in
                                let layout = capsuleLayout(anchors, in: geometry)
                                fixedPreviewTitle(layout)
                                bar.background(alignment: .top) {
                                    backdrop.opacity(Double(layout?.progress ?? 0))
                                }
                                if let layout {
                                    PreviewStatusCapsule(
                                        manualSelected: $manualTab, motion: resultMotion, pageIndex: layout.pageIndex,
                                        readyCount: results.readyCards.count, manualCount: results.manualCards.count,
                                        trackHeight: layout.height, fontSize: capsuleFontSize,
                                        labelScale: 1 - layout.progress / max(1, capsuleFontSize)
                                    )
                                    .frame(width: layout.width)
                                    .geometryGroup()
                                    .position(x: geometry.size.width / 2, y: layout.centerY)
                                    // Follow each scroll sample without starting another animation.
                                    .transaction { $0.animation = nil }
                                }
                            }
                        }
                    }
                    VStack(spacing: 0) {
                        if showSearch {
                            searchKeyboardBar(categories: categories)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { searchBarHeight = $0 }
                        }
                        if !searchFocused {
                            bottomActions(drafts: drafts, results: results, selection: display.actions)
                                .allowsHitTesting(manualTab == settledManualTab)
                                .accessibilityHidden(manualTab != settledManualTab)
                        }
                    }
                }
                .task(id: inventory) {
                    if !preparedFirstPage { preparedFirstPage = true }
                    // 单来源直接打开。多来源复用本页的异步核对，不先把副本当成版本显示。
                    if !didOpenInitialWork, let initialWorkID,
                       !checking || !combined.contains(where: { $0.sources.count > 1 && $0.sources.contains { $0.id == initialWorkID } }) {
                        openInitialDetail(initialWorkID)
                    }
                    guard checking else { return }
                    let details = await PreviewWorkspaceScope.CardSource.details(for: combined, in: inputs)
                    guard !Task.isCancelled else { return }
                    let tracked = Set(copySessions.values.flatMap(\.members).map(\.plan))
                    let previous = Dictionary(uniqueKeysWithValues: reviewedInputs.filter { tracked.contains($0.plan.id) }.map { ($0.plan.id, $0) })
                    let changed = Set(inventory.filter { tracked.contains($0.plan.id) && previous[$0.plan.id] != $0 }.map(\.plan.id))
                    var next: [Work.ID: CopyReviewSession] = [:]
                    for card in details.values {
                        for copies in card.duplicateSets where copies.files.isEmpty {
                            guard let key = copies.ids.first else { continue }
                            if !copies.ids.contains(where: { changed.contains($0.plan) }),
                               let existing = copySessions[key], existing.members == copies.ids {
                                next[key] = existing
                            } else {
                                next[key] = CopyReviewSession(members: copies.ids)
                            }
                        }
                    }
                    for (id, old) in copySessions where next[id] !== old { old.cancel() }
                    copySessions = next
                    mergedInfo = details
                    reviewedInputs = inventory
                    if let initialWorkID { openInitialDetail(initialWorkID) }
                    if raw.readyCards.allSatisfy({ details[$0.id]?.duplicateSets.isEmpty == false }),
                       !raw.manualCards.isEmpty || !raw.readyCards.isEmpty { manualTab = true }
                }
            } else {
                ContentUnavailableView("暂无待执行内容", systemImage: "film",
                    description: Text("这些作品可能已经提交整理，请返回预览查看剩余作品。"))
                    .overlay(alignment: .topLeading) {
                        previewBackButton
                            .padding(.horizontal, 20)
                            .frame(height: topBarHeight)
                    }
            }
        }
        .background { previewBackground }
    }

    private var previewBackground: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground).ignoresSafeArea()
            TopAmbientGlow()
        }
    }

    var body: some View {
        previewPageContent
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $detailGroup) { work in
                detailDestination(for: work)
            }
            .onDisappear {
                for session in copySessions.values { session.cancel() }
                endSearchEditing()
                versionCoverageTask?.cancel()
                versionCoverageTask = nil
                movieEditTask?.cancel()
                movieEditTask = nil
                checkingVersionCoverage = false
            }
            .sheet(item: $rematchRequest, onDismiss: {
                rematchApplying = false
                rematchError = nil
            }) { request in
                rematchSheet(for: request)
                    .interactiveDismissDisabled(rematchApplying)
            }
            .sheet(item: $editingStrategyGroup) { work in
                let grp = work.group
                EpisodeStrategySheet(
                    current: EpisodeStrategy.fromId(grp.episodeStrategy),
                    applying: strategyApplying,
                    error: strategyError,
                    episodeGroups: strategyEpisodeGroups,
                    selectedEpisodeGroupId: grp.episodeGroupId,
                    onConfirm: { picked in
                        applyEpisodeStrategy(work: work, strategy: picked, episodeGroupId: nil)
                    },
                    onSelectEpisodeGroup: { gid in
                        applyEpisodeStrategy(work: work, strategy: EpisodeStrategy.fromId(grp.episodeStrategy), episodeGroupId: gid)
                    }
                )
                .interactiveDismissDisabled(strategyApplying)
            }
            .sheet(item: $filmPolicyRequest) { request in
                NavigationStack {
                    FilmPolicyScreen(group: request.group, snapshot: request.baseline, hasArtworkInventory: request.hasArtworkInventory) { override, previous in
                        try applyFilmPolicy(request, override: override, previous: previous)
                    }
                }
            }
            .sheet(item: $conflictSource) { NamingConflictDetails(plan: $0) }
            .sheet(isPresented: Binding(get: { renameSource != nil }, set: { if !$0 { renameSource = nil } }), onDismiss: { renameScopeError = nil }) {
                renameScopeReview
            }
            .sheet(item: $batchScrapeEdit, onDismiss: { batchScrapeNotice = nil }) { edit in
                batchScrapeReview(edit)
            }
            .alert(incompleteVersion?.title ?? "核对整理版本", isPresented: Binding(
                get: { incompleteVersion != nil }, set: { if !$0 { incompleteVersion = nil } }
            ), presenting: incompleteVersion) { request in
                Button("返回选版本", role: .cancel) { incompleteVersion = nil }
                Button("继续整理") {
                    incompleteVersion = nil
                    execute(request.drafts, included: request.included)
                }
            } message: { request in
                Text(request.message)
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

    private var previewTitle: some View {
        Text(Self.resultsTitle)
            .font(.largeTitle.bold())
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 20)
            .padding(.top, topBarHeight + 6)
    }

    private var previewHeader: some View {
        // 每个列表只保留标题占位，滚动锚点和动态字号的高度不变。
        previewTitle.hidden()
            .padding(.bottom, expandedCapsuleHeight + PreviewCapsuleLayout.titleGap)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHidden(true)
    }

    private func fixedPreviewTitle(_ layout: PreviewCapsuleLayout?) -> some View {
        previewTitle
            .offset(y: layout?.titleOffsetY ?? 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(alignment: .top) {
                if let layout, layout.titleNeedsBackdrop {
                    previewBackground.frame(height: layout.titleBottomY, alignment: .top)
                        .clipped()
                        .accessibilityHidden(true)
                }
            }
            .clipped()
            .opacity(layout?.titleVisible == false ? 0 : 1)
            .allowsHitTesting(false)
            .accessibilityHidden(layout?.titleVisible == false)
            .transaction { $0.animation = nil }
    }

    private func capsuleLayout(_ anchors: PreviewPageBounds.Value, in geometry: GeometryProxy) -> PreviewCapsuleLayout? {
        // Resolve both axes together so the capsule never uses the previous scroll sample.
        PreviewCapsuleLayout(ready: anchors[false].map { geometry[$0] },
                             manual: anchors[true].map { geometry[$0] },
                             expandedHeight: expandedCapsuleHeight, viewportWidth: geometry.size.width,
                             topBarHeight: topBarHeight, compactHeight: compactCapsuleHeight,
                             rtl: layoutDirection == .rightToLeft)
    }

    private var previewBackButton: some View {
        Button(action: onReturn) {
            Image(systemName: "chevron.left")
                .foregroundStyle(Color(uiColor: .label))
                .modifier(PreviewNavigationButtonSurface())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("返回预览")
    }

    private func previewTopBar() -> some View {
        HStack {
            previewBackButton
            Spacer()
            searchButton
        }
        .padding(.horizontal, 20)
        .frame(height: topBarHeight)
    }

    private var previewBarBackground: some View {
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
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func previewWarnings(_ source: CardSource) -> some View {
        let plan = source.plan
        if let example = source.conflictExample {
            Button {
                conflictSource = plan
            } label: {
                Label("检测到 \(source.conflictCount) 处命名冲突（如：\(example)），查看冲突详情", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).multilineTextAlignment(.leading)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
        }
        if !plan.renameOnlyGroupIds.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if let renameWarning = source.renameWarning {
                    Label(renameWarning, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                Button("查看和勾选改名操作", systemImage: "list.bullet") { renameSource = plan.id }
                    .font(.footnote.weight(.semibold))
            }
            .padding(.horizontal, 20)
        }
        if source.archiveCleared && source.pendingArchive {
            Label("此账号的归档目录设置已清除，请重新扫描以更新归档相关操作", systemImage: "archivebox")
                .font(.caption).foregroundStyle(.orange).padding(.horizontal, 20)
        } else if !source.archiveCleared {
            if let previous = source.previousTarget, source.pendingArchive {
                let path = previous.displayPath.isEmpty ? "原归档目录" : "「\(previous.displayPath)」"
                Label("此计划保留原归档设置，目标为\(path)。新目录仅对新计划生效。", systemImage: "archivebox")
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal, 20)
            }
            if source.unverified {
                Label(AdaptiveDirectoryPlanner.unverifiedTargetMessage, systemImage: "folder.badge.questionmark")
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal, 20)
            }
            if let archiveError = plan.flags.first(where: { $0.hasPrefix("自适应目录：无法读取") }) {
                Label(archiveError, systemImage: "folder.badge.questionmark")
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal, 20)
            }
        }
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
            AppSearchField(prompt: "搜索片名、目录、年份或 TMDB ID", text: $searchQuery,
                           focus: $searchFocused, submitted: endSearchEditing)
            .font(.subheadline).padding(.horizontal, 12).padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            if !manualTab, !categories.isEmpty {
                Menu {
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

    private func openInitialDetail(_ id: Work.ID) {
        guard !didOpenInitialWork, detailGroup == nil else { return }
        didOpenInitialWork = true
        if let plan = source(id.plan), let group = plan.groups.first(where: { $0.id == id.group }) {
            comparingCopy = false
            detailGroup = Work(id: id, group: group, root: plan.roots.first?.name)
        }
    }

    private func openPreviewDetail(_ group: Work, comparingCopy: Bool = false) {
        guard detailGroup == nil else { return }
        didOpenInitialWork = true
        self.comparingCopy = comparingCopy
        AppHaptics.navigationRowOpened()
        let wasEditingSearch = searchFocused
        endSearchEditing()
        if wasEditingSearch {
            // Resign before the navigation transition changes the search field's hosting view.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        detailGroup = group
    }

    private func detailDestination(for work: Work) -> some View {
        // 两个入口都在当前账号的识别结果上方。直返预览时一次退出整条路径。
        func goBack(_ index: Int?) {
            guard detailGroup?.id == work.id else { return }
            if index == 0 { onReturn() } else { detailGroup = nil }
        }
        let card = resultCache.card(for: work.id, in: drafts)
        let sources = card.map {
            $0.detailSources(for: work, review: mergedInfo[$0.id], comparingCopy: comparingCopy)
        } ?? [work]
        return previewDetail(for: sources.first ?? work, additionalWorks: sources.dropFirst().map(\.id), goBack: goBack)
        .tint(Color(uiColor: .label))
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden()
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .accessibilityAction(.escape) { goBack(nil) }
        .background { DetailBackSwipe().allowsHitTesting(false).accessibilityHidden(true) }
    }

    private func previewDetail(for work: Work, additionalWorks: [Work.ID], goBack: @escaping (Int?) -> Void) -> some View {
        let group = work.group
        var detail = MediaDetailView(
            planId: work.id.plan,
            groupId: group.id,
            onEditPolicy: { presentFilmPolicy(work.id) },
            onEditEpisodeStrategy: group.kind == "tv" ? {
                guard let latest = source(work.id.plan)?.groups.first(where: { $0.id == group.id }) else { return }
                strategyError = nil
                strategyEpisodeGroups = []
                editingStrategyGroup = Work(id: work.id, group: latest, root: work.root)
                if let tid = latest.tmdbId {
                    strategyLoadEpoch += 1
                    let epoch = strategyLoadEpoch
                    let targetGid = work.id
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
        detail.additionalWorks = additionalWorks
        detail.seriesTitle = group.kind == "collection" ? group.title : nil
        return detail
        .safeAreaInset(edge: .top, spacing: 0) {
            ZStack {
                Text(group.title.isEmpty ? "作品详情" : group.title)
                    .font(.headline)
                    .lineLimit(1)
                    .padding(.horizontal, 108)
                    .accessibilityAddTraits(.isHeader)
                HStack {
                    HierarchyBackButton(tapTitle: Self.resultsTitle,
                        parents: [MainTab.preview.homeTitle, Self.resultsTitle],
                        hint: "长按并滑动选择返回层级", go: goBack)
                        .frame(width: 44, height: 44)
                        .background(Color(.secondarySystemGroupedBackground), in: Circle())
                    Spacer()
                    Button {
                        let members = PreviewWorkspaceScope.works(in: drafts).filter {
                            $0.id == work.id || additionalWorks.contains($0.id)
                        }
                        presentRematch(members)
                    } label: {
                        Label("手动识别", systemImage: "magnifyingglass")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(MMTheme.accent)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(Color(.systemGroupedBackground))
        }

    }

    private func setVisibleSelection(_ selected: Bool, groupIds: Set<Work.ID>, in results: Results) {
        do {
            let edits = results.selectionEdits(selected, ids: groupIds)
            try withAnimation(VersionChangeMotion.animation(reduceMotion)) { try planStore.saveEdits(edits) }
        } catch { errorMsg = error.localizedDescription }
    }

    private func chooseMovieVersion(_ choice: PreviewWorkspaceScope.CardVersions.MovieChoice,
                                    card: PreviewWorkspaceScope.Card, results: Results) {
        guard movieEditTask == nil, let versions = results.versions[card.id] else { return }
        movieEditTask = Task { @MainActor in
            defer { if !Task.isCancelled { movieEditTask = nil } }
            do {
                let change = try await versions.prepareChoice(choice, card: card, plans: results.sources)
                guard !Task.isCancelled, !change.edits.isEmpty else { return }
                guard drafts.count == results.sources.count, drafts.allSatisfy({ results.sources[$0.id] == $0 }) else {
                    throw DriveError.invalidInput("整理计划已变化，请重新核对版本。")
                }
                try withAnimation(VersionChangeMotion.animation(reduceMotion)) {
                    try planStore.saveEdits(change.edits)
                    // 选版只改变操作和确认摘要，文件身份已核对。原位刷新，保留展开位置和滚动状态。
                    let changes = Dictionary(uniqueKeysWithValues: change.edits.map { ($0.0.id, $0.1) })
                    mergedInfo[card.id]?.options = change.rows
                    reviewedInputs = reviewedInputs.map { source in
                        guard let updated = changes[source.plan.id] else { return source }
                        return PreviewWorkspaceScope.CardSource(plan: updated, grouped: true).ignoringSelection()
                    }
                }
            } catch {
                if !Task.isCancelled { errorMsg = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func resultCards(_ sources: [String: CardSource], sections: [PreviewWorkspaceScope.ResultSection],
                             details: [Work.ID: PreviewWorkspaceScope.CardInfo], results: Results, isManual: Bool, currentArchiveConfigured: Bool) -> some View {
        ForEach(sections) { sec in
            Section {
                ForEach(sec.cards) { card in
                    let work = card.primary
                    if let source = sources[work.id.plan] {
                        VStack(alignment: .leading, spacing: 10) {
                            let info = details[card.id]
                            if isManual && info == nil && results.checks.contains(where: { $0.id == card.id }) {
                                verifyingCard(card)
                            } else if let info, !info.duplicateSets.isEmpty {
                                duplicatePanel(card, info: info, results: results)
                            } else {
                                resultCard(work, source: source, summary: info, results: results, card: card, sources: sources,
                                           isManual: isManual, currentArchiveConfigured: currentArchiveConfigured)
                                    .id(work.id)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .modifier(WorkCardSurface(radius: 16))
                        .padding(.horizontal, 20)
                    }
                }
            } header: {
                Text("\(sec.title) · \(sec.cards.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 24)
            }
        }
    }

    private func verifyingCard(_ card: PreviewWorkspaceScope.Card) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(card.primary.group.title).font(.headline)
            ProgressView("正在核对视频清单和可用的文件哈希").font(.subheadline).tint(.blue)
            ForEach(card.sources) { work in
                Text(work.path).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Text("核对期间可以先整理其他作品。").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.bottom, 12)
    }

    private func duplicatePanel(_ card: PreviewWorkspaceScope.Card, info: PreviewWorkspaceScope.CardInfo,
                                results: Results) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            let group = card.primary.group
            HStack(alignment: .top, spacing: 12) {
                let url = group.posterPath.flatMap { AppSettings.shared.imageUrl(path: $0, size: CardPosterSize.list.token) }
                TmdbImageView(url: url, placeholderSystemName: group.kind == "tv" ? "tv" : "film", cardThumbnail: true)
                    .frame(width: 64, height: 92).clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 5) {
                    Text(group.title.isEmpty ? group.folderName : group.title).font(.headline)
                    WorkDetailIdentificationRow(metadata: WorkDetailIdentification(year: group.year, countries: [], tmdbID: group.tmdbId), spacing: 6)
                    if let scanned = info.scannedFiles {
                        Text(scanned.summary).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        if let confidence = group.confidence { ResultBadge(title: "置信度 " + confidence, tint: MMTheme.accent) }
                        if info.duplicateSets.count == 1, let copies = info.duplicateSets.first,
                           copies.files.isEmpty, let key = copies.ids.first, let session = copySessions[key] {
                            CopyReviewBadge(session: session, count: copies.ids.count, verified: copies.verified)
                        } else {
                            ResultBadge(title: info.status, tint: .blue)
                        }
                    }
                }
            }
            Divider()
            ForEach(info.duplicateSets.indices, id: \.self) { index in
                let copies = info.duplicateSets[index]
                if let first = copies.files.first {
                    fileCopies(copies, key: first.id, results: results)
                } else {
                    let works = card.sources.filter { copies.ids.contains($0.id) }
                    if let key = copies.ids.first, let session = copySessions[key] {
                        DuplicateSourceChoice(session: session, works: works, info: info, copies: copies, results: results,
                            showDetail: { openPreviewDetail($0, comparingCopy: true) },
                            submit: { id, choice, review in
                                keepSource(id, copies: copies, results: results, choice: choice, review: review)
                            })
                    }
                }
            }
        }
        .padding(.bottom, 12).disabled(choosingCopy)
    }

    private func fileCopies(_ copies: PreviewWorkspaceScope.DuplicateSet, key: String, results: Results) -> some View {
        let available = copies.files.filter { !$0.retention }
        let chosen = available.first { $0.id == chosenFiles[key] } ?? available.first
        return VStack(alignment: .leading, spacing: 8) {
            Label("重复 · \(copies.files.count) 份文件已核实相同", systemImage: "checkmark.shield.fill")
                .font(.footnote.weight(.medium)).foregroundStyle(.green)
            ForEach(copies.files) { file in
                Button { chosenFiles[key] = file.id } label: {
                    Label(file.path, systemImage: chosen?.id == file.id ? "largecircle.fill.circle" : "circle")
                        .font(.footnote).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .disabled(file.retention)
                .accessibilityAddTraits(chosen?.id == file.id ? .isSelected : [])
            }
            Text("仅跳过其余副本，保留其他集数和版本。").font(.caption).foregroundStyle(.secondary)
            Button("确认保留所选文件") {
                if let chosen { keepSource(chosen.work, copies: copies, results: results, file: chosen.id) }
            }
            .disabled(chosen == nil).frame(minHeight: 44)
        }
    }

    private func keepSource(_ id: Work.ID, copies: PreviewWorkspaceScope.DuplicateSet, results: Results, file: String? = nil,
                            choice: DuplicateRetentionPlanner.Disposition = .leave,
                            review: DuplicateRetentionPlanner.Review? = nil) {
        guard !choosingCopy else { return }
        choosingCopy = true
        Task {
            defer { choosingCopy = false }
            do {
                var edits = try results.keeping(id, in: copies, file: file)
                if let i = edits.firstIndex(where: { $0.0.id == id.plan }) {
                    let (original, edited) = edits[i]
                    if file == nil, edited.hasConfiguredArchiveTarget,
                       let account = AccountStore.shared.accounts.first(where: { $0.id == edited.accountId }) {
                        let drive = try AccountStore.shared.buildDrive(for: account)
                        edits[i].1 = try await Scanner.restoringKeeper(id.group, in: edited, original: original, drive: drive)
                    }
                    if choice != .leave {
                        guard let review else { throw DriveError.invalidInput("请先核实副本") }
                        edits[i].1 = try review.scheduling(choice, keeping: id, in: edits[i].1)
                    }
                }
                try Task.checkCancellation()
                try withAnimation(VersionChangeMotion.animation(reduceMotion)) { try planStore.saveEdits(edits) }
                errorMsg = nil
                if results.manualCards.count == 1, !results.manual.contains(where: { $0.id == id }) { manualTab = false }
            } catch { errorMsg = error.localizedDescription }
        }
    }

    private func resultCard(_ work: Work, source: CardSource, summary: PreviewWorkspaceScope.CardInfo?,
                            results: Results, card: PreviewWorkspaceScope.Card, sources: [String: CardSource],
                            isManual: Bool, currentArchiveConfigured: Bool) -> some View {
        let plan = source.plan
        let group = work.group
        let groupActions = source.actions[group.id] ?? []
        let otherActions = card.sources.filter { $0.id != work.id }.flatMap { item in
            sources[item.id.plan]?.actions[item.id.group] ?? []
        }
        let versions = results.versions[card.id]
        let movieFiles: [PreviewVersions.File] = group.kind == "movie" ? card.sources.flatMap { item in
            sources[item.id.plan]?.movies[item.id.group]?.files ?? []
        } : []
        let archiveRows = group.kind == "collection" ? groupActions + otherActions.map { row in
            var copy = row
            copy.groupId = group.id
            return copy
        } : groupActions
        let archivePreview = LibraryDestination.cardPreview(
            for: group, actions: archiveRows, plan: plan, showManagedArchive: !source.archiveCleared,
            currentArchiveConfigured: currentArchiveConfigured
        )
        return MediaGroupCardRow(
            planID: plan.id, topBarHeight: topBarHeight,
            group: group,
            actions: groupActions + (isManual ? [] : otherActions),
            archivePreview: archivePreview,
            movieFiles: movieFiles, movieSizes: source.movieSizes,
            sourceSummary: summary,
            separateSeasons: group.kind == "tv" && !plan.mergesSeries(for: group),
            complement: plan.policySnapshot?.defaults.episodeFileComplement ?? true,
            versions: versions, isChecked: card.sources.contains { results.selected.contains($0.id) },
            chooseMovie: { choice in chooseMovieVersion(choice, card: card, results: results) },
            isManualMode: isManual,
            reviewSource: { plan.manualMatchSource(for: group) },
            isBatchSelected: batchSelectedManualIds.contains(work.id),
            onToggleBatchManual: {
                if batchSelectedManualIds.contains(work.id) {
                    batchSelectedManualIds.remove(work.id)
                } else {
                    batchSelectedManualIds.insert(work.id)
                }
            },
            onToggleGroup: { on in setVisibleSelection(on, groupIds: Set(card.sources.map(\.id)), in: results) },
            onRematch: { season in
                let matches = card.sources.filter { candidate in
                    guard let season else { return true }
                    return sources[candidate.id.plan]?.actions[candidate.id.group]?.contains { $0.season == season } == true
                }
                presentRematch(matches.isEmpty ? [work] : matches, season: season)
            },
            onReviewEpisode: { action in
                let owner = card.sources.first { candidate in
                    sources[candidate.id.plan]?.actions[candidate.id.group]?.contains { $0.id == action.id } == true
                }
                presentRematch([owner ?? work], actionID: action.id)
            },
            onOpenDetail: { openPreviewDetail(work) }
        )
    }

    private func bottomInset(manual: Bool) -> CGFloat {
        let search = showSearch ? searchBarHeight : 0
        guard !searchFocused else { return search }
        return search + (manual ? (batchSelectedManualIds.isEmpty ? 0 : manualActionHeight) : readyActionHeight)
    }

    @ViewBuilder
    private func bottomActions(drafts: [ScrapePlan], results: Results, selection: Results.VisibleSelection) -> some View {
        let hasBatch = !batchSelectedManualIds.isEmpty
        if hasBatch {
            HStack {
                Text("已选 \(batchSelectedManualIds.count) 组待确认项").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button {
                    presentRematch(results.manual.filter { batchSelectedManualIds.contains($0.id) })
                } label: {
                    Text("批量匹配 (\(batchSelectedManualIds.count))")
                        .fontWeight(.semibold)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(MMTheme.actionOrange, in: Capsule())
                        .foregroundStyle(.white)
                }
            }
            .padding()
            .modifier(ResultActionBar(motion: resultMotion, manual: true, hasBatch: true,
                                      settled: settledManualTab, height: $manualActionHeight))
        }
        Group {
            let selectedGroups = results.selected
            let selectedCount = selection.selectedCardCount
            let visibleIds = selection.sourceIDs
            let hiddenCount = selection.hiddenCount
            let canBatchScrape = selection.canBatchScrape
            let isRunning = ExecutionEngine.shared.activeSessionId != nil
            let actionTitle = isRunning ? "追加到当前任务" : "立即执行"
            let scope = "\(selectedCount) 部"
            VStack(spacing: 5) {
                if hiddenCount > 0 {
                    Button {
                        categoryFilter = nil
                        searchQuery = ""
                    } label: {
                        HStack {
                            Label("有 \(hiddenCount) 个已选来源被筛选隐藏", systemImage: "eye.slash")
                            Spacer()
                            Text("显示全部").foregroundStyle(MMTheme.accent)
                        }
                        .font(.footnote)
                        .multilineTextAlignment(.leading)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 12) {
                    Menu {
                        if selection.hasActions {
                            Section("当前显示的作品") {
                                Button("全选显示项") { setVisibleSelection(true, groupIds: visibleIds, in: results) }
                                    .disabled(!selection.canSelect)
                                let canClearVisibleSelection = selection.canClear
                                Button(role: .destructive) {
                                    setVisibleSelection(false, groupIds: visibleIds, in: results)
                                } label: {
                                    Text("取消勾选显示项")
                                        .foregroundStyle(canClearVisibleSelection ? Self.clearVisibleSelectionRed : Color.secondary.opacity(0.65))
                                }
                                .accessibilityHint("取消勾选，不会移除作品或删除文件")
                                .disabled(!canClearVisibleSelection)
                            }
                        }
                        Section("对所有已勾选作品") {
                            ForEach(BatchScrapeEdit.Mode.allCases, id: \.self) { mode in
                                Button(mode.title) { prepareBatchScraping(mode, selected: selectedGroups) }
                                    .disabled(!canBatchScrape)
                            }
                        }
                    } label: {
                        Label("批量调整", systemImage: "slider.horizontal.3")
                            .resultActionCapsule(.thinMaterial)
                    }
                    .disabled(movieEditTask != nil || (!selection.hasActions && !canBatchScrape))

                    Button {
                        checkVersionsThenExecute(drafts, included: selectedGroups, pending: results.pendingVersionMessages)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isRunning ? "text.badge.plus" : "play.fill")
                            Text(selectedGroups.isEmpty ? actionTitle : "\(actionTitle) · \(scope)")
                                .lineLimit(1).minimumScaleFactor(0.8).monospacedDigit()
                                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(selectedCount)))
                                .transaction(value: selectedGroups.isEmpty) { $0.animation = nil }
                                .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: selectedCount)
                        }
                        .multilineTextAlignment(.center)
                        .foregroundStyle(selectedGroups.isEmpty ? Color(.secondaryLabel) : Color.black)
                        .resultActionCapsule(selectedGroups.isEmpty ? Color(.tertiarySystemFill) : MMTheme.actionOrange)
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedGroups.isEmpty || checkingVersionCoverage || movieEditTask != nil)
                    .accessibilityHint(hiddenCount > 0 ? "也包含被筛选隐藏的已勾选作品" : "")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 1)
            .padding(.bottom, 3)
            .modifier(ResultActionBar(motion: resultMotion, manual: false, hasBatch: hasBatch,
                                      settled: settledManualTab, height: $readyActionHeight))
        }
    }

    private var renameScopeReview: some View {
        NavigationStack {
            List {
                if let id = renameSource, let plan = source(id) {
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
                    Button("完成") { renameSource = nil }
                }
            }
        }
    }

    private func updateRenameSelection(_ actionId: String, selected: Bool) {
        guard let id = renameSource, let plan = source(id), !(plan.submittedActionIds ?? []).contains(actionId),
              plan.actions.contains(where: { $0.id == actionId && $0.op == "rename" && PlanSelection.executable($0) }) else { return }
        do {
            let updated = PlanSelection.set(plan: plan, ids: [actionId], on: selected)
            try planStore.saveEditedPlan(updated, original: plan)
            renameScopeError = nil
        } catch {
            renameScopeError = error.localizedDescription
        }
    }

    private func prepareBatchScraping(_ mode: BatchScrapeEdit.Mode, selected: Set<Work.ID>) {
        let edits = drafts.map { plan in
            BatchScrapeEdit(plan: plan, mode: mode, fallback: plan.policySnapshot ?? .capture(accountId: plan.accountId),
                            included: Set(selected.filter { $0.plan == plan.id }.map(\.group)))
        }.filter { !$0.changes.isEmpty }
        let edit = BatchReview(mode: mode, edits: edits)
        guard !edits.isEmpty else {
            batchScrapeNotice = "已勾选作品无需应用这项设置。"
            return
        }
        if edit.conflicts.isEmpty && mode != .renameOnly {
            applyBatchScraping(edit, includingConflicts: false)
        } else {
            batchScrapeEdit = edit
        }
    }

    private func applyBatchScraping(_ edit: BatchReview, includingConflicts: Bool) {
        do {
            try planStore.saveEdits(edit.edits.compactMap { draft in
                draft.applying(includingConflicts: includingConflicts).map { (draft.original, $0) }
            })
            batchScrapeNotice = nil
            batchScrapeEdit = nil
        } catch {
            batchScrapeNotice = error.localizedDescription
        }
    }

    private func batchScrapeReview(_ edit: BatchReview) -> some View {
        let conflicts = edit.conflicts
        let unaffectedCount = edit.count - conflicts.count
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
                    Button("应用到全部 \(edit.count) 部") {
                        applyBatchScraping(edit, includingConflicts: true)
                    }
                    if let batchScrapeNotice {
                        Text(batchScrapeNotice).font(.footnote).foregroundStyle(MMTheme.redErr)
                    }
                }
                Section("受影响作品（\(conflicts.count) 部）") {
                    ForEach(conflicts.indices, id: \.self) { index in
                        let change = conflicts[index]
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

    private func presentFilmPolicy(_ id: Work.ID) {
        guard let plan = source(id.plan), let group = plan.groups.first(where: { $0.id == id.group }) else { return }
        let snapshot = plan.policySnapshot ?? PlanPolicySnapshot.capture(accountId: plan.accountId)
        let hasInventory = plan.actions.contains { $0.groupId == group.id && $0.artworkScanState != nil }
        filmPolicyRequest = FilmPolicyRequest(draftID: plan.id, group: group, fallback: snapshot, baseline: snapshot.applying(plan.taskPolicy),
            hasArtworkInventory: hasInventory)
    }

    private func applyFilmPolicy(_ request: FilmPolicyRequest, override: PolicyOverride?, previous: PolicyOverride?) throws {
        let group = request.group
        guard let activePlan = source(request.draftID), let current = activePlan.groups.first(where: { $0.id == group.id }) else {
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

    private func checkVersionsThenExecute(_ snapshot: [ScrapePlan], included: Set<Work.ID>, pending: [String]) {
        guard !checkingVersionCoverage else { return }
        let candidates = PreviewWorkspaceScope.VersionCoverage.candidates(in: snapshot, included: included)
        guard !candidates.isEmpty || !pending.isEmpty else { execute(snapshot, included: included); return }
        checkingVersionCoverage = true
        versionCoverageTask = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    checkingVersionCoverage = false
                    versionCoverageTask = nil
                }
            }
            var counts: [Int: [Int: Int]] = [:]
            var messages = pending
            for candidate in candidates {
                let season = candidate.season
                if counts[season.showID] == nil {
                    counts[season.showID] = await TmdbClient.shared.tvSeasonCounts(id: season.showID)
                }
                guard !Task.isCancelled else { return }
                let missing = candidate.missing(expected: counts[season.showID]?[season.number])
                guard !missing.isEmpty else { continue }
                let episodes = missing.prefix(6).map(String.init).joined(separator: "、")
                let ending = missing.count > 6 ? " 等 \(missing.count) 集" : " 集"
                messages.append("《\(candidate.title)》第 \(season.number) 季缺第 \(episodes)\(ending)")
            }
            guard drafts == snapshot else {
                errorMsg = "整理计划已变化，请核对版本后再执行。"
                return
            }
            if messages.isEmpty {
                execute(snapshot, included: included)
            } else {
                incompleteVersion = IncompleteVersionConfirmation(title: pending.isEmpty ? "所选版本缺集" : "核对整理版本",
                    drafts: snapshot, included: included,
                    message: messages.joined(separator: "\n") + "\n继续后只整理已选版本。")
            }
        }
    }

    private func execute(_ drafts: [ScrapePlan], included: Set<Work.ID>) {
        guard self.drafts == drafts else {
            errorMsg = "整理计划已变化，请核对版本后再执行。"
            return
        }
        guard let plan = drafts.first, let acct = AccountStore.shared.accounts.first(where: { $0.id == plan.accountId }) else {
            errorMsg = "找不到对应的云盘账号"
            return
        }
        do {
            let drive = try AccountStore.shared.buildDrive(for: acct)
            if ExecutionEngine.shared.submitSelection(from: drafts, drive: drive, included: included) {
                onStartExecution()
            } else {
                errorMsg = ExecutionEngine.shared.lastStartError
            }
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func presentRematch(_ works: [Work], season: Int? = nil, actionID: String? = nil) {
        guard !works.isEmpty else { return }
        let ids = Set(works.map(\.id.plan))
        let originals = drafts.filter { ids.contains($0.id) }
        let latest = Dictionary(uniqueKeysWithValues: PreviewWorkspaceScope.works(in: originals).map { ($0.id, $0) })
        let current = works.compactMap { latest[$0.id] }
        guard current.count == works.count else {
            errorMsg = "识别结果已更新，请重新选择作品"
            return
        }
        let byPlan = Dictionary(grouping: current, by: \.id.plan)
        let hasSubmitted = originals.contains { plan in
            let submitted = Set(plan.submittedActionIds ?? [])
            let groups = Set((byPlan[plan.id] ?? []).map(\.id.group))
            return plan.actions.contains { submitted.contains($0.id) && groups.contains($0.groupId) }
        }
        let scoped = actionID != nil || season != nil || hasSubmitted || current.contains { $0.group.kind == "unmatched" }
        let targets = originals.flatMap { plan in
            buildMatchTargetGroups(for: byPlan[plan.id] ?? [], plan: plan, seasonFilter: season,
                                   actionID: actionID, scoped: scoped)
        }
        rematchRequest = RematchRequest(works: current, drafts: originals, targets: targets, scoped: scoped)
    }

    @ViewBuilder
    private func rematchSheet(for request: RematchRequest) -> some View {
        if request.targets.isEmpty {
            rematchUnavailable("没有可重新识别的剩余视频",
                detail: "已提交的文件可在历史任务中查看，剩余操作仍可在原计划预览。")
        } else {
            ManualMatchSheet(targets: request.targets, scoped: request.scoped,
                             applying: $rematchApplying, applyError: $rematchError) { match, overrides in
                applyManualMatch(request, match: match, overrides: overrides)
            }
        }
    }

    private func rematchUnavailable(_ title: String, detail: String) -> some View {
        VStack {
            ContentUnavailableView(title, systemImage: "film", description: Text(detail))
            Button("关闭") { rematchRequest = nil }.padding()
        }
    }

    private func buildMatchTargetGroups(for works: [Work], plan: ScrapePlan, seasonFilter: Int?, actionID: String?, scoped: Bool) -> [MatchTargetGroup] {
        return works.compactMap { work in
            let grp = work.group
            let allFiles = plan.manualMatchActions(groupId: grp.id)
            let fileActions: [PlanAction]
            if let actionID {
                fileActions = allFiles.filter { $0.id == actionID }
            } else if let seasonFilter {
                let bySeason = allFiles.filter { act in
                    let s = act.season ?? MediaParser.parse(act.oldName.isEmpty ? act.newName : act.oldName, folderHint: grp.folderName).season ?? 1
                    return s == seasonFilter
                }
                fileActions = bySeason
            } else {
                fileActions = allFiles
            }
            guard !scoped || !fileActions.isEmpty else { return nil }
            let source = plan.manualSourceFolder(for: grp, sample: fileActions.first)
            let files = zip(fileActions, plan.manualSourceNames(for: fileActions)).map { action, name in
                MatchTargetGroup.FileItem(id: action.id, name: name)
            }
            let seasons = Set(fileActions.compactMap(\.season))
            return MatchTargetGroup(id: work.id.key, folderPath: source.path, folderName: source.name,
                                    files: files, kind: grp.kind == "collection" ? "movie" : grp.kind, fallbackTitle: grp.title,
                                    suggestedSeason: seasonFilter ?? (seasons.count == 1 ? seasons.first : nil),
                                    multipleSeasons: seasons.count > 1, suggestedEpisode: fileActions.first?.episode)
        }
    }

    private func applyManualMatch(_ request: RematchRequest, match: MatchInfo, overrides: [GroupMatchOverride]) {
        guard let first = request.drafts.first, !rematchApplying else { return }
        let account = AccountStore.shared.accounts.first { $0.id == first.accountId }
        let drive = account.flatMap { try? AccountStore.shared.buildDrive(for: $0) }
        if drive == nil {
            if request.drafts.contains(where: { $0.withPolicySnapshot(.capture(accountId: $0.accountId)).hasConfiguredArchiveTarget }) {
                rematchError = "无法连接云盘核对归档目录，请检查账号后重试。"
                return
            }
            if !overrides.isEmpty || request.works.contains(where: { $0.group.confirmRequired }) {
                rematchError = "需要连接此计划的云盘账号才能重新核对文件并更新整理操作。"
                return
            }
        }
        rematchApplying = true
        rematchError = nil
        Task {
            defer { rematchApplying = false }
            do {
                let bySource = Dictionary(grouping: request.works, by: \.id.plan)
                var edits: [(ScrapePlan, ScrapePlan)] = []
                for original in request.drafts {
                    guard let works = bySource[original.id] else { continue }
                    let targetsToEdit = works.filter { work in
                        !request.scoped || overrides.contains { $0.key == work.id.key }
                    }
                    let selection = VersionSelectionReplay(original, groups: Set(targetsToEdit.map(\.id.group)))
                    var cur = selection.baseline
                    if let drive {
                        guard original.provider == drive.kind.rawValue,
                              original.scanBinding?.isEmpty != false || original.scanBinding == drive.approvalBinding else {
                            throw DriveError.invalidInput("云盘账号已变化，请重新扫描后再匹配")
                        }
                        let keys = Set(works.map(\.id.key))
                        let targets = overrides.filter { keys.contains($0.key) }
                        if request.scoped && targets.isEmpty { continue }
                        if !targets.isEmpty {
                            cur = try await Scanner.replanTargetGroups(plan: cur, targets: targets, info: match, drive: drive)
                        }
                        if !request.scoped {
                            let changed = Set(targets.map(\.key))
                            for work in works where !changed.contains(work.id.key) {
                                cur = try await Scanner.replanGroup(plan: cur, groupId: work.group.id, info: match, drive: drive)
                            }
                        }
                    } else {
                        cur = await applyManualMatchLocalFallback(cur, groups: works.map(\.group), match: match)
                    }
                    if let failure = cur.flags.first(where: { !original.flags.contains($0) && $0.contains("批量识别未完成") }) {
                        throw DriveError.invalidInput(failure)
                    }
                    edits.append((original, selection.restoring(in: cur)))
                }
                try planStore.saveEdits(edits)
                batchSelectedManualIds.removeAll()
                rematchRequest = nil
                // 整目录纠正会更换分组 ID。跟随原片源进入新详情，避免导航仍引用旧电影卡。
                if let opened = detailGroup, let (before, after) = edits.first(where: { $0.0.id == opened.id.plan }) {
                    let works = PreviewWorkspaceScope.works(in: [after])
                    if let retained = works.first(where: { $0.id == opened.id }) {
                        detailGroup = retained
                    } else {
                        let files = Set(before.manualMatchActions(groupId: opened.id.group).compactMap(\.fileId))
                        let owners = Set(after.actions.filter {
                            $0.kind == "file" && $0.fileId.map(files.contains) == true
                        }.map(\.groupId))
                        detailGroup = owners.count == 1 ? works.first { owners.contains($0.id.group) } : nil
                    }
                }
            } catch {
                rematchError = error.localizedDescription
            }
        }
    }

    private func applyEpisodeStrategy(work: Work, strategy: EpisodeStrategy, episodeGroupId: String?) {
        let group = work.group
        guard let original = source(work.id.plan),
              let acct = AccountStore.shared.accounts.first(where: { $0.id == original.accountId }),
              let drive = try? AccountStore.shared.buildDrive(for: acct),
              let tmdbId = group.tmdbId else {
            strategyError = "缺少有效云盘账号或 TMDB ID，无法切换剧集策略"
            return
        }
        var plan = original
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
            rating: group.rating,
            genreIds: group.genreIds, originalLanguage: group.originalLanguage,
            titleTranslations: group.titleTranslations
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
                    do { try PlanAndTaskStore.shared.saveEditedPlan(replanned, original: original) }
                    catch { strategyApplying = false; strategyError = error.localizedDescription; return }
                    strategyApplying = false
                    if editingStrategyGroup?.id == work.id, let updated = replanned.groups.first(where: { $0.id == group.id }) {
                        editingStrategyGroup = Work(id: work.id, group: updated, root: work.root)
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

    private func applyManualMatchLocalFallback(_ activePlan: ScrapePlan, groups: [PlanGroup], match: MatchInfo) async -> ScrapePlan {
        let snapshot = activePlan.policySnapshot ?? .capture(accountId: activePlan.accountId)
        var plan = activePlan.withPolicySnapshot(snapshot)
        let global = snapshot.defaults
        let targetIds = Set(groups.map(\.id))

        for i in plan.groups.indices where targetIds.contains(plan.groups[i].id) {
            let isTv = match.kind == "tv"
            let eff = PolicyResolver.resolve(isTv: isTv, global: global, task: plan.taskPolicy, film: plan.groups[i].policyOverride)
            let fileOpts = eff.naming.fileOptions()
            let rawFolder = plan.groups[i].folderName
            let named = await RealScannerTmdbProvider().preparedForNaming(match, prefs: eff.naming)
            let titles = eff.naming.titles(for: named)
            let targetFolder = StandardNaming.folderName(title: titles.folder, year: match.year, tmdbId: match.id, prefs: eff.naming)

            let previous = plan.groups[i]
            plan.groups[i].genreIds = match.genreIds ?? (previous.kind == match.kind && previous.tmdbId == match.id ? previous.genreIds : [])
            plan.groups[i].kind = match.kind
            plan.groups[i].tmdbId = match.id
            plan.groups[i].folderInstallment = nil
            plan.groups[i].collectionId = match.collectionId
            plan.groups[i].collectionName = match.collectionName
            plan.groups[i].title = match.title
            plan.groups[i].originalTitle = named.originalTitle
            plan.groups[i].originalLanguage = named.originalLanguage
            plan.groups[i].titleTranslations = named.titleTranslations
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
                let requiresReview = isTv && VarietyTag.needsEpisodeReview(oldStem)
                let stem = requiresReview ? VarietyTag.removingDate(from: oldStem) : oldStem
                let pm = MediaParser.parse(stem, folderHint: rawFolder)
                if requiresReview && (pm.episode == nil || pm.season == nil || VarietyTag.explicit.firstMatch(
                    in: stem, range: NSRange(stem.startIndex..., in: stem)) == nil) {
                    // 无法访问原目录时，手动匹配作品身份不能替代季集核对。
                    plan.actions[aIdx].selected = false
                    plan.actions[aIdx].enabled = false
                    plan.actions[aIdx].blocked = "请核对季集后再整理。"
                    continue
                }
                let newName: String
                if isTv {
                    newName = StandardNaming.episodeFileBase(
                        title: titles.file,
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
                        title: titles.file,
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
        return await Scanner.numberingFolders(plan, provider: RealScannerTmdbProvider(), global: global, matching: match)
    }
}

private enum PreviewScrollAnchor: Hashable {
    case top
}

private extension View {
    /// Keep a full touch target around the shorter capsule and allow larger text to grow.
    func resultActionCapsule(_ fill: some ShapeStyle) -> some View {
        font(.footnote.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(fill, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

enum ResultActionMotion {
    static func visibility(pageIndex: CGFloat, manual: Bool, hasBatch: Bool) -> CGFloat {
        let page = min(1, max(0, pageIndex))
        guard hasBatch else { return manual ? 0 : 1 - page }
        // With two bars, clear the outgoing actions before showing the new ones.
        return max(0, manual ? 2 * page - 1 : 1 - 2 * page)
    }
}

/// Only the bar observes frame updates. Keep the buttons at their natural height.
private struct ResultActionBar: ViewModifier {
    let motion: PageMotion
    let manual: Bool
    let hasBatch: Bool
    let settled: Bool
    @Binding var height: CGFloat
    @ReduceDecorativeMotion private var reduceMotion

    func body(content: Content) -> some View {
        let page = motion.indicatorIndex ?? (settled ? 1 : 0)
        let visible = ResultActionMotion.visibility(pageIndex: page, manual: manual, hasBatch: hasBatch)
        // A resting contentOffset can differ from the target by a fraction of a pixel.
        let active = settled == manual && visible >= 0.995
        content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .frame(height: height == 0 && active ? nil : height * visible,
                   alignment: reduceMotion ? .bottom : .top)
            .clipped()
            .background(.bar)
            .opacity(reduceMotion ? Double(visible) : min(1, Double(visible) * 4))
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
    }
}

/// Keep the vertical list's proposed stopping point inside the horizontal paging container.
private struct ResultListScrollBehavior: ScrollTargetBehavior {
    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {}
}

private struct PreviewPageBounds: PreferenceKey {
    typealias Value = [Bool: Anchor<CGRect>]
    static var defaultValue: Value { [:] }

    static func reduce(value: inout Value, nextValue: () -> Value) {
        value.merge(nextValue()) { _, next in next }
    }
}

struct PreviewCapsuleLayout {
    static let titleGap: CGFloat = 8
    let centerY: CGFloat
    let width: CGFloat
    let height: CGFloat
    let progress: CGFloat
    let pageIndex: CGFloat
    let titleOffsetY: CGFloat
    let titleBottomY: CGFloat
    let titleNeedsBackdrop: Bool
    var titleVisible: Bool { titleBottomY > 0 }

    init?(ready: CGRect?, manual: CGRect?,
          expandedHeight: CGFloat, viewportWidth: CGFloat, topBarHeight: CGFloat, compactHeight: CGFloat,
          rtl: Bool) {
        guard let page = ready ?? manual, page.width > 0 else { return nil }
        let displacement = (viewportWidth / 2 - page.midX) / page.width
        let pageIndex = min(1, max(0, (ready == nil ? 1 : 0) + (rtl ? -displacement : displacement)))
        self.pageIndex = pageIndex
        let ready = ready ?? page
        let manual = manual ?? page
        func betweenPages(_ start: CGFloat, _ end: CGFloat) -> CGFloat {
            start + (end - start) * pageIndex
        }

        // 深滚的列表最多算完全折叠；切换时共用标题不叠在另一页的作品上。
        let titleInset = expandedHeight + Self.titleGap
        let titleBottom = betweenPages(max(0, ready.maxY - titleInset), max(0, manual.maxY - titleInset))
        titleBottomY = titleBottom
        titleOffsetY = titleBottom - (betweenPages(ready.height, manual.height) - titleInset)
        titleNeedsBackdrop = titleBottom > 0 && pageIndex > 0 && pageIndex < 1
            && titleBottom > min(ready.maxY, manual.maxY)
        let dockY = topBarHeight / 2
        let half = expandedHeight / 2
        let restingCenterY = ready.height - half + (manual.height - ready.height) * pageIndex
        let start = max(dockY, ready.maxY - half)
        let end = max(dockY, manual.maxY - half)
        let capsuleCenterY = betweenPages(start, end)
        let expandedWidth = min(520, max(0, viewportWidth - 40))
        let distanceToDock = max(1, restingCenterY - dockY)
        let amount = min(1, max(0, (restingCenterY - capsuleCenterY) / distanceToDock))
        let compactWidth = min(expandedWidth, min(188, max(0, viewportWidth - 144)))
        let widthProgress = amount * (2 - amount)
        centerY = max(dockY, capsuleCenterY)
        width = expandedWidth + (compactWidth - expandedWidth) * widthProgress
        height = expandedHeight + (compactHeight - expandedHeight) * amount
        progress = amount
    }
}

private struct PreviewStatusCapsule: View {
    @Binding var manualSelected: Bool
    let motion: PageMotion
    let pageIndex: CGFloat
    let readyCount: Int
    let manualCount: Int
    let trackHeight: CGFloat
    let fontSize: CGFloat
    let labelScale: CGFloat
    @Environment(\.layoutDirection) private var direction
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            tabButton(manual: false, title: "可整理", count: readyCount)
            tabButton(manual: true, title: "待手动识别", count: manualCount)
        }
        .background {
            GeometryReader { geometry in
                let half = max(0, geometry.size.width / 2 - 2)
                Capsule()
                    .fill(colorScheme == .dark ? Color(uiColor: .systemGray3) : Color.white)
                    .shadow(color: .black.opacity(0.07), radius: 1.5, y: 1)
                    .frame(width: half, height: max(0, trackHeight - 4))
                    .position(x: PageTrackGeometry.center(for: pageIndex, width: geometry.size.width, count: 2, rightToLeft: direction == .rightToLeft), y: geometry.size.height / 2)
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
        .modifier(PageTrackDrag(motion: motion, count: 2, selectedIndex: manualSelected ? 1 : 0) { select($0 == 1) })
    }

    private func select(_ manual: Bool) {
        if manualSelected == manual, motion.releaseIndex != nil {
            motion.commands.send(.snap(manual ? 1 : 0))
            return
        }
        guard manualSelected != manual else { return }
        AppHaptics.segmentChanged()
        manualSelected = manual
    }

    private func tabButton(manual: Bool, title: String, count: Int) -> some View {
        let selected = manualSelected == manual
        return Button {
            select(manual)
        } label: {
            Text("\(title) (\(count))")
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .allowsTightening(true)
                .font(.system(size: fontSize, weight: selected ? .semibold : .medium))
                .foregroundStyle(.primary)
                .scaleEffect(labelScale)
                .padding(.horizontal, 4)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: max(44, trackHeight))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) (\(count))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 隐藏系统返回键后，详情页仍使用导航栈自己的交互式返回和回拖取消。
private struct DetailBackSwipe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.restore() }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private struct SavedGesture {
            weak var recognizer: UIGestureRecognizer?
            weak var delegate: UIGestureRecognizerDelegate?
            let enabled: Bool
        }
        private var saved: [SavedGesture] = []

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard saved.isEmpty, let nav = navigationController, nav.viewControllers.count > 1 else { return }
            var gestures = [nav.interactivePopGestureRecognizer]
            if #available(iOS 26.0, *) { gestures.append(nav.interactiveContentPopGestureRecognizer) }
            for case let gesture? in gestures {
                saved.append(SavedGesture(recognizer: gesture, delegate: gesture.delegate, enabled: gesture.isEnabled))
                gesture.delegate = self
                gesture.isEnabled = true
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            restore()
        }

        func restore() {
            for item in saved {
                guard let gesture = item.recognizer, gesture.delegate === self else { continue }
                gesture.delegate = item.delegate
                gesture.isEnabled = item.enabled
            }
            saved.removeAll()
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let content = navigationController?.topViewController?.viewIfLoaded,
                  let hit = touch.view, hit.isDescendant(of: content), !touch.startsInControl else { return false }
            // 素材横滑到头后继续向右拖，不应触发整页返回。保留系统屏幕边缘返回。
            if gesture !== navigationController?.interactivePopGestureRecognizer {
                var node: UIView? = hit
                while let current = node, current !== content {
                    if let scroll = current as? UIScrollView, scroll.isScrollEnabled,
                       scroll.contentSize.width > scroll.bounds.width + 1 { return false }
                    node = current.superview
                }
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let nav = navigationController, nav.transitionCoordinator == nil, nav.viewControllers.count > 1,
                  let top = nav.topViewController, view.isDescendant(of: top.view) else { return false }
            guard gesture !== nav.interactivePopGestureRecognizer, let pan = gesture as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: view)
            let forward = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -velocity.x : velocity.x
            return forward > abs(velocity.y)
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            // 正文优先切季、切部和浏览横向素材。屏幕边缘交给系统返回。
            guard gesture !== navigationController?.interactivePopGestureRecognizer else { return false }
            if other is TwoPagePan.Pan { return true }
            guard let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer else { return false }
            return scroll.contentSize.width > scroll.bounds.width + 1
        }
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
    @State private var unassignedExpanded = false
    @ReduceDecorativeMotion private var reduceMotion

    let pages: [DetailPage]
    let group: PlanGroup
    let actions: [PlanAction]
    let hasArchiveTarget: Bool
    let currentArchiveConfigured: Bool
    let accountId: String?
    let showManagedArchive: Bool
    let existingArchivePath: String?
    let collectionArchive: LibraryDestination.CollectionArchivePreview?

    var body: some View {
        if group.policyOverride?.renameOnly == true {
            Text("仅重命名，归档已停用")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            if let collectionArchive {
                collectionOverview(collectionArchive)
            } else {
                let changes = incrementalChanges
                let destinations = LibraryDestination.verifiedPreviewDestinations(for: group, actions: actions,
                    accountId: accountId, showManagedArchive: showManagedArchive)
                if !destinations.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        archiveNotes(changes)
                        ArchivePreviewDetails(destinations: destinations, tv: group.kind == "tv")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    noPlannedPaths(skipped: changes.skipped)
                }
            }
        }
    }

    private var incrementalChanges: (additions: Int, skipped: Int) {
        guard showManagedArchive else { return (0, 0) }
        var additions = 0
        var skipped = 0
        for action in actions where action.archiveVideoId != nil && action.kind == "file" {
            if action.op == "move", action.selected, PlanSelection.executable(action) { additions += 1 }
            if action.op == "skip", action.blocked != nil { skipped += 1 }
        }
        return (additions, skipped)
    }

    private var archiveSkipReason: String? {
        guard showManagedArchive, case .skipped(let reason) = group.archiveScanStatus else { return nil }
        return reason
    }

    @ViewBuilder
    private func archiveNotes(_ changes: (additions: Int, skipped: Int)) -> some View {
        if changes.additions > 0 || changes.skipped > 0 {
            Text("增量归档 · 补入 \(changes.additions) 个视频 · 跳过 \(changes.skipped) 个")
                .font(.caption.weight(.medium))
        }
        if let archiveSkipReason {
            Text(archiveSkipReason)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func noPlannedPaths(skipped: Int) -> some View {
        if showManagedArchive && hasArchiveTarget && group.kind != "unmatched" {
            if let existingArchivePath {
                VStack(alignment: .leading, spacing: 2) {
                    Text("已在归档目录")
                    Text(existingArchivePath)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if let archiveSkipReason {
                Text(skipped > 0 ? "跳过 \(skipped) 个视频 · \(archiveSkipReason)" : archiveSkipReason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("本作品暂无归档操作")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(currentArchiveConfigured ? "归档目录待重扫" : "未设置归档目录，将留在原路径")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func collectionOverview(_ preview: LibraryDestination.CollectionArchivePreview) -> some View {
        let changes = preview.incrementalChanges
        let hasDestinations = preview.hasDestinations
        let shownGroupReason = hasDestinations || (hasArchiveTarget && existingArchivePath == nil) ? archiveSkipReason : nil
        let issues = preview.unassignedIssues.filter { $0 != shownGroupReason }
        let whole = preview.unassignedDestinations.filter { preview.wholeCollectionPaths.contains($0.path) }
        let destinations = preview.unassignedDestinations.filter { !preview.wholeCollectionPaths.contains($0.path) }
        let needsReview = preview.needsReview
        if hasDestinations || needsReview || !issues.isEmpty || !preview.byMovie.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if preview.hasUnverifiedTargets || (!hasDestinations && needsReview) {
                    ArchivePreviewStatusLabel(state: .pending)
                }
                if hasDestinations { archiveNotes(changes) }
                if !whole.isEmpty {
                    ArchivePreviewDetails(destinations: whole, allowsCopy: true,
                        requiresConfirmation: preview.requiresGroupConfirmation, pendingPaths: preview.pendingPaths)
                }
                ForEach(pages) { page in
                    if let movie = page.movieTmdbId, let archive = preview.byMovie[movie] {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(page.headerTitle).font(.subheadline.weight(.medium))
                            ArchivePreviewDetails(destinations: archive.destinations, issues: archive.issues,
                                allowsCopy: true, requiresConfirmation: preview.requiresGroupConfirmation,
                                pendingPaths: preview.pendingPaths)
                        }
                        .padding(.vertical, 2)
                    }
                }
                // Blocked/skipped reasons are never hidden inside the disclosure.
                if !issues.isEmpty { ArchivePreviewDetails(destinations: [], issues: issues) }
                if !destinations.isEmpty {
                    let unassignedDetails = ArchivePreviewDetails(destinations: destinations, allowsCopy: true,
                        requiresConfirmation: preview.requiresGroupConfirmation, pendingPaths: preview.pendingPaths)
                    if destinations.count == 1 {
                        Text("归档目标无法对应到单部影片")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        unassignedDetails
                    } else {
                        DisclosureGroup(isExpanded: $unassignedExpanded) {
                            unassignedDetails.padding(.top, 4)
                        } label: {
                            Text("无法对应到单部影片 · \(destinations.count) 个归档目标")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .transaction {
                            if reduceMotion {
                                $0.animation = nil
                                $0.disablesAnimations = true
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if !hasDestinations { noPlannedPaths(skipped: changes.skipped) }
    }
}

struct ArchivePreviewDetails: View {
    let destinations: [LibraryDestination.PreviewDestination]
    var issues: [String] = []
    var allowsCopy = false
    var requiresConfirmation = false
    var pendingPaths: Set<String> = []
    var tv = false

    // 多季补入同一作品时，父路径只出现一次。状态不同的目标仍需分别呈现。
    private var displayed: [LibraryDestination.PreviewDestination] {
        var seen = Set<String>()
        return destinations.filter { destination in
            let parent = LibraryDestination.detailArchiveParent(destination.path, tv: tv)
            let status = requiresConfirmation || pendingPaths.contains(destination.path) ? "pending" : String(destination.selected)
            return seen.insert(status + parent).inserted
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(issues, id: \.self) { issue in
                Label(issue, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(displayed) { destination in
                VStack(alignment: .leading, spacing: 2) {
                    let pending = requiresConfirmation || pendingPaths.contains(destination.path)
                    ArchivePreviewStatusLabel(state: pending ? .pending : (destination.selected ? .selected : .unselected))
                    let path = Text(verbatim: LibraryDestination.detailArchiveParent(destination.path, tv: tv))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if allowsCopy { path.textSelection(.enabled) }
                    else { path }
                }
            }
        }
    }
}

private struct ArchivePreviewStatusLabel: View {
    enum State {
        case selected, unselected, pending

        var title: LocalizedStringKey {
            switch self {
            case .selected: "计划归档至"
            case .unselected: "归档未勾选"
            case .pending: "待核实"
            }
        }

        var tint: Color { self == .unselected ? .secondary : MMTheme.accent }
    }

    let state: State

    var body: some View {
        Text(state.title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(state.tint)
    }
}

private struct FilmPolicyRequest: Identifiable {
    let draftID: String
    let group: PlanGroup
    let fallback: PlanPolicySnapshot
    let baseline: PlanPolicySnapshot
    let hasArtworkInventory: Bool

    var id: String { group.id }
}

@MainActor
private final class EpisodeRevealScroll {
    let anchor = MaterialScrollAnchor()
    private weak var list: UIScrollView?
    private var travel: EpisodeRevealTravel?
    private var height: CGFloat = 0
    private var awaitingLayout = false

    func begin(from progress: CGFloat, topBarHeight: CGFloat, mounting: Bool) {
        cancel()
        if mounting { height = 0 }
        guard let marker = anchor.marker, let list = marker.enclosingScrollView else { return }
        let button = marker.convert(marker.bounds, to: list)
        let bottom = list.bounds.maxY - list.adjustedContentInset.bottom
        self.list = list
        travel = EpisodeRevealTravel(
            start: progress, offset: list.contentOffset.y,
            spaceBelow: bottom - button.maxY - 12,
            roomAbove: max(0, button.minY - list.bounds.minY - list.adjustedContentInset.top - topBarHeight),
            remainingScroll: list.contentSize.height - bottom,
            minimumOffset: -list.adjustedContentInset.top
        )
    }

    func measured(_ value: CGFloat) {
        height = value
        if awaitingLayout && value > 0 { finish(at: 1) }
    }

    func move(to progress: CGFloat) {
        guard let travel, let list, list.window != nil,
              !list.isDragging, !list.isDecelerating else { cancel(); return }
        guard height > 0 else { return }
        let y = travel.position(height: height, progress: progress)
        if abs(list.contentOffset.y - y) > 0.01 {
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: y), animated: false)
        }
    }

    func finish(at progress: CGFloat) {
        // With reduced motion the first measurement arrives after the tap.
        if progress == 1, height == 0, travel != nil {
            awaitingLayout = true
            return
        }
        move(to: progress)
        cancel()
    }

    func cancel() {
        awaitingLayout = false
        travel = nil
        list = nil
    }
}

/// Lay out the episode list at its natural height and reveal it from the top.
struct EpisodeDetailReveal: Layout {
    let progress: CGFloat

    struct Cache {
        var width: CGFloat?
        var naturalSize: CGSize?
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let detail = subviews.first else { return CGSize(width: proposal.width ?? 0, height: 0) }
        if cache.width != proposal.width || cache.naturalSize == nil {
            cache.width = proposal.width
            cache.naturalSize = detail.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        }
        let size = cache.naturalSize ?? .zero
        return CGSize(width: size.width, height: EpisodeRevealTravel.height(natural: size.height, progress: progress))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                              proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

struct CardDisclosureChevron: View {
    let progress: CGFloat
    let movement: MediaPageMovement?

    var body: some View {
        Image(systemName: "chevron.down")
            .font(.caption2.weight(.semibold))
            .rotationEffect(.degrees(180 * Double(movement?.position ?? progress)))
    }
}

struct CardDetailReveal<Content: View>: View {
    let movement: MediaPageMovement
    let expanded: Bool
    @ViewBuilder let content: Content

    var body: some View {
        let position = movement.position
        let interactive = expanded && position == nil
        // The enclosing disclosure already clips at its lower edge.
        EpisodeDetailReveal(progress: position ?? (expanded ? 1 : 0)) { content }
            .allowsHitTesting(interactive)
            .accessibilityHidden(!interactive)
    }
}

private struct PreviewDisclosureLabel: View {
    let title: String
    let progress: CGFloat
    var movement: MediaPageMovement? = nil

    var body: some View {
        HStack {
            Text(title).font(.caption.weight(.medium))
            Spacer()
            CardDisclosureChevron(progress: progress, movement: movement)
        }
        .foregroundStyle(MMTheme.accent)
    }
}

/// Keep the expensive season grouping outside the animation and build details only on demand.
private struct EpisodeDisclosure<Detail: View>: View {
    let topBarHeight: CGFloat
    let title: String
    @Binding var expanded: Bool
    @ViewBuilder let detail: () -> Detail
    @ReduceDecorativeMotion private var reduceMotion
    @State private var movement = MediaPageMovement()
    @State private var scroll = EpisodeRevealScroll()
    @State private var mounted = false

    var body: some View {
        // Only the chevron and the reveal layout observe the display link.
        VStack(spacing: 0) {
            Button(action: toggle) {
                PreviewDisclosureLabel(title: title, progress: expanded ? 1 : 0, movement: movement)
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background { MaterialScrollMarker(anchor: scroll.anchor) }
            if mounted {
                CardDetailReveal(movement: movement, expanded: expanded) {
                    detail().padding(.top, 2).padding(.bottom, 12)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { scroll.measured($0) }
                }
            }
        }
        .onDisappear {
            scroll.cancel()
            movement.reset()
            mounted = expanded
        }
    }

    private func toggle() {
        let start = movement.position ?? (expanded ? 1 : 0)
        scroll.begin(from: start, topBarHeight: topBarHeight, mounting: !mounted)
        expanded.toggle()
        if expanded { mounted = true }
        let target: CGFloat = expanded ? 1 : 0
        movement.settle(from: start, to: target, animated: !reduceMotion,
                        timing: .materialCards, onFrame: scroll.move(to:)) {
            scroll.finish(at: target)
            if !expanded { mounted = false }
        }
    }
}

private struct MediaGroupCardRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let planID: String
    let topBarHeight: CGFloat
    @ReduceDecorativeMotion private var reduceMotion
    let group: PlanGroup
    let actions: [PlanAction]
    let archivePreview: LibraryDestination.CardPreview
    let movieFiles: [PreviewVersions.File]
    let movieSizes: [String: Int64]
    let sourceSummary: PreviewWorkspaceScope.CardInfo?
    let separateSeasons: Bool
    let complement: Bool
    private typealias Option = PreviewWorkspaceScope.VersionOption
    private typealias Versions = PreviewWorkspaceScope.CardVersions
    let versions: PreviewWorkspaceScope.CardVersions?
    let isChecked: Bool
    let chooseMovie: (PreviewWorkspaceScope.CardVersions.MovieChoice) -> Void
    let isManualMode: Bool
    let reviewSource: @Sendable () -> ManualMatchSource
    private func seasonSummary(count: Int, buckets: [PreviewVersions.SeasonBucket]) -> String {
        guard separateSeasons, buckets.count == 1, let bucket = buckets.first else { return "已识别 \(count) 季" }
        let number = group.episodeGroupId == nil ? (bucket.items.first?.metadataSeason ?? bucket.season) : bucket.season
        return number == 0 ? "特别篇" : "第 \(number) 季"
    }

    private var selectionName: String { group.title.isEmpty ? group.folderName : group.title }
    let isBatchSelected: Bool
    let onToggleBatchManual: () -> Void
    let onToggleGroup: (Bool) -> Void
    let onRematch: (Int?) -> Void
    let onReviewEpisode: (PlanAction) -> Void

    let onOpenDetail: () -> Void

    @State private var expanded = false
    @State private var showArchivePaths = false
    @State private var selectedSeason: Int?
    @State private var previewVersionBySeason: [Int: String] = [:]
    @State private var movingForward = true
    @State private var inventoryKey: [String] = []
    @State private var productionRegions: (source: DetailProductionSource, names: [String])?
    @State private var seasonEpisodeCounts: [Int: Int] = [:]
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
            return AppSettings.shared.imageUrl(path: pp, size: CardPosterSize.list.token)
        }
        if let fallback = actions.first(where: { $0.kind == "image" && $0.newName.lowercased() == "poster.jpg" })?.artworkUrl {
            guard let range = fallback.range(of: #"/t/p/(?:original|w[0-9]+)/"#, options: .regularExpression) else { return nil }
            return URL(string: fallback.replacingCharacters(in: range, with: "/t/p/w185/"))
        }
        return nil
    }

    // Keep one result per lazy row, never across plans. Array equality is cheap for
    // unchanged storage and detects edits to existing actions, including rematches.
    private final class EpisodeIndex {
        var source: [PlanAction] = []
        var folder: String?
        var complement = true
        var buckets: [SeasonBucket] = []
        var collection: PlanGroup?
        var films: [CollectionDetailSequence.Film] = []
    }
    @State private var episodeIndex = EpisodeIndex()

    private typealias SeasonBucket = PreviewVersions.SeasonBucket

    private func expectedEpisodeRange(for season: Int) -> ClosedRange<Int>? {
        let strategy = EpisodeStrategy.fromId(group.episodeStrategy)
        if group.episodeGroupId == nil, strategy == .merge, season == 1, let total = tmdbTotalCounts?.episodes, total > 0 {
            return 1...total
        }
        guard let count = seasonEpisodeCounts[season], count > 0 else { return nil }
        var offset = 0
        if group.episodeGroupId == nil, strategy == .splitAbsolute, season > 1 {
            let previous = seasonEpisodeCounts.filter { $0.key > 0 && $0.key < season }
            guard previous.count == season - 1 else { return nil }
            offset = previous.values.reduce(0, +)
        }
        return (offset + 1)...(offset + count)
    }

    private var seasonBuckets: [SeasonBucket] {
        let index = episodeIndex
        if index.folder == group.folderName, index.complement == complement, index.source == actions,
           !index.buckets.contains(where: { $0.mixedFormats && $0.expected != expectedEpisodeRange(for: $0.season) }) {
            return index.buckets
        }

        index.collection = nil
        index.films = []
        index.buckets = PreviewVersions.seasonBuckets(actions, folder: group.folderName, grouped: true, complement: complement,
                                                       expectedEpisodeRange: expectedEpisodeRange(for:))
        index.source = actions
        index.folder = group.folderName
        index.complement = complement
        return index.buckets
    }

    var body: some View {
        let key = [planID, group.id, group.kind, group.tmdbId.map { String($0) } ?? "", group.episodeGroupId ?? ""]
        let regionSource = DetailProductionSource(planID: planID, group: group)
        let countries = productionRegions.flatMap { $0.source == regionSource ? $0.names : nil } ?? []
        let metadata = WorkDetailIdentification(year: group.year, countries: countries, tmdbID: group.tmdbId)
        let buckets = group.kind == "tv" ? seasonBuckets : []
        let uniqueEpisodeCount = buckets.reduce(0) { $0 + $1.uniqueEpisodes }
        let hasMultiVersion = versions != nil || sourceSummary?.multipleVersions == true || buckets.contains(where: \.hasMultiVersion)
        let previewFileCount = !movieFiles.isEmpty ? movieFiles.count : (group.kind == "tv"
            ? buckets.reduce(0) { $0 + $1.items.count } : PreviewVersions.videoActions(actions).count)
        let archivePaths = archivePreview.paths
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: isManualMode ? 12 : 4) {
                Button {
                    onOpenDetail()
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.secondary.opacity(0.16))
                            TmdbImageView(
                                url: posterUrl,
                                placeholderSystemName: group.kind == "tv" ? "tv" : "film", cardThumbnail: true
                            )
                        }
                        .frame(width: 64, height: 94)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.title.isEmpty ? group.folderName : group.title)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            WorkDetailIdentificationRow(metadata: metadata, spacing: 6)

                            if !buckets.isEmpty {
                                let count = buckets.filter { $0.uniqueEpisodes > 0 }.count
                                let pending = buckets.reduce(0) { $0 + $1.pendingCount }
                                let recText = seasonSummary(count: count, buckets: buckets) + " \(uniqueEpisodeCount) 集" + (pending > 0 ? " · \(pending) 待确认" : "")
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
                            } else if movieFiles.contains(where: \.isBdmvDirectory) {
                                Text("BDMV 原盘")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if previewFileCount == 0, group.kind != "unmatched" {
                                Text("目录或素材操作")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 6) {
                                HStack(spacing: 3) {
                                    Image(systemName: "film").font(.caption2)
                                    Text("\(previewFileCount)").font(.caption.monospacedDigit())
                                }
                                .foregroundStyle(.secondary)
                                WorkRecognitionBadges(confidence: group.confidence, multipleVersions: hasMultiVersion,
                                                      versionTitle: versionTitle(buckets))
                            }
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)

                            if let badge = group.filmPolicyBadge {
                                Text(badge).font(.caption2).foregroundStyle(MMTheme.accent)
                            }

                            if actions.contains(where: { $0.kind == DuplicateRetentionPlanner.reviewedDelete }) {
                                Label("执行时复核并删除副本，回滚不恢复", systemImage: "trash")
                                    .font(.caption).foregroundStyle(.red)
                            } else if actions.contains(where: { $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate || $0.kind == DuplicateRetentionPlanner.reviewedMove }) {
                                Label("确定重复 · 执行时复核后移入保留区", systemImage: "doc.on.doc")
                                    .font(.caption).foregroundStyle(.orange)
                            } else if sourceSummary?.hasCopies == true {
                                Label("不同来源含重复视频", systemImage: "doc.on.doc")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            if sourceSummary?.unverifiedCopies == true {
                                Label("同名文件内容待核实，暂不判重", systemImage: "questionmark.folder")
                                    .font(.caption).foregroundStyle(.secondary)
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
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                VStack(alignment: .trailing, spacing: 6) {
                    if isManualMode {
                        SelectionButton(selected: isBatchSelected, name: selectionName, action: onToggleBatchManual)
                    } else if versions?.ready != false, actions.contains(where: { PlanSelection.executable($0) }) {
                        SelectionButton(selected: isChecked, name: selectionName) { onToggleGroup(!isChecked) }
                            .transition(VersionChangeMotion.transition(reduceMotion))
                    }
                }
            }
            .animation(VersionChangeMotion.animation(reduceMotion), value: versions?.ready)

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
                        if let status = archivePreview.status {
                            Text(status)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                EpisodeDisclosure(topBarHeight: topBarHeight, title: detailToggleTitle, expanded: $expanded) {
                    expandedDetailContent(buckets: buckets)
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
                        .textSelection(.enabled)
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
        .task(id: key) {
            if inventoryKey != key {
                inventoryKey = key
                tmdbTotalCounts = nil
                seasonEpisodeCounts = [:]
            }
            if group.kind == "movie" { await loadProductionRegions(for: regionSource) }
            guard group.kind == "tv", let tid = group.tmdbId else { return }
            let inventory = await TmdbClient.shared.tvEpisodeInventory(id: tid)
            // 季集清单已经用同一条详情；仅读已缓存的制作地区，不发第二次请求。
            await loadProductionRegions(for: regionSource)
            guard !Task.isCancelled else { return }
            var counts = inventory?.counts ?? [:]
            if let groupId = group.episodeGroupId {
                let groups = await TmdbClient.shared.tvEpisodeGroupDetails(groupId: groupId)
                counts = Dictionary(grouping: EpisodeStrategyMapper.groupMap(groups: groups).values, by: \.season).mapValues(\.count)
            } else if let inventory, inventory.seasons == 1, inventory.episodes > 0, counts[1] == nil {
                counts[1] = inventory.episodes
            }
            guard !Task.isCancelled else { return }
            if let inventory, inventory.seasons > 0, inventory.episodes > 0 {
                tmdbTotalCounts = (inventory.seasons, inventory.episodes)
            } else {
                tmdbTotalCounts = nil
            }
            seasonEpisodeCounts = counts
        }
    }

    private func loadProductionRegions(for source: DetailProductionSource?) async {
        guard let source, productionRegions?.source != source, !Task.isCancelled else { return }
        let names = await TmdbClient.shared.cachedProductionRegions(kind: source.kind, id: source.tmdbID, presentation: .compact)
        guard !names.isEmpty, !Task.isCancelled else { return }
        productionRegions = (source, names)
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

    private var ungroupedFiles: [PlanAction] {
        let files = PreviewVersions.videoActions(actions)
        let bySeason = Dictionary(grouping: files) { action -> Int in
            if let season = action.season { return season }
            if action.op == "unmatched", action.blocked != nil { return -1 }
            let name = action.oldName.isEmpty ? action.newName : action.oldName
            return MediaParser.parse(name, folderHint: group.folderName).season ?? 1
        }
        return bySeason.keys.sorted().flatMap { (bySeason[$0] ?? []).sorted(by: PreviewVersions.fileOrder) }
    }

    @ViewBuilder
    private func expandedDetailContent(buckets: [SeasonBucket]) -> some View {
        let activeSeason = buckets.first(where: { $0.season == selectedSeason }) ?? buckets.first
        let films = !isManualMode && group.kind == "collection" ? collectionFilms : []
        let episodeFileActions = !isManualMode && group.kind != "collection" && buckets.isEmpty && movieFiles.isEmpty ? ungroupedFiles : []
        VStack(alignment: .leading, spacing: isManualMode ? 6 : 10) {
            if isManualMode {
                ForEach(group.manualReviewReasons.dropFirst(), id: \.self) { reason in
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ManualMatchSourceView(group: group, actions: actions) { @Sendable [source = reviewSource] in
                    source()
                }
                if buckets.count > 1, let activeSeason {
                    seasonSelector(buckets, current: activeSeason)
                }
            } else if let currentSeason = activeSeason {
                seasonSelector(buckets, current: currentSeason)

                if buckets.count > 1 {
                    let index = buckets.firstIndex { $0.season == currentSeason.season } ?? 0
                    seasonFileRows(currentSeason)
                        .id(currentSeason.season)
                        .transition(reduceMotion ? .opacity : .asymmetric(
                            insertion: .opacity.combined(with: .offset(x: movingForward ? 22 : -22)),
                            removal: .opacity))
                        .background {
                            TwoPagePan(area: .seasons(count: buckets.count), position: { CGFloat(index) }, move: { _ in }) { target in
                                guard let target, buckets.indices.contains(target) else { return }
                                switchSeason(buckets[target].season, from: currentSeason.season)
                            }
                            .allowsHitTesting(false)
                        }
                    Text("← 左右滑动切换季 (\(index + 1)/\(buckets.count)) →")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                } else {
                    seasonFileRows(currentSeason)
                }
            } else if !films.isEmpty {
                collectionRows(films)
            } else if group.kind == "movie", !movieFiles.isEmpty || !episodeFileActions.isEmpty {
                movieContent(movieFiles.isEmpty ? episodeFileActions.map {
                    PreviewVersions.File(action: $0, releaseDirectory: group.folderName)
                } : movieFiles)
            } else if !episodeFileActions.isEmpty {
                previewFileRows(episodeFileActions.map { PreviewVersions.File(action: $0, releaseDirectory: group.folderName) })
            } else {
                Text("当前剩余操作不包含视频文件，可进入作品详情查看目录和素材。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            let rematchSeason: Int? = (group.kind == "tv" && buckets.count > 1 && (activeSeason?.season ?? -1) >= 0) ? activeSeason?.season : nil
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
                    .font(isManualMode ? .subheadline.weight(.semibold) : .caption.weight(.semibold))
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, minHeight: isManualMode ? 48 : nil)
                    .background(MMTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: isManualMode ? 12 : 10, style: .continuous))
                    .foregroundStyle(MMTheme.accent)
            }
            .buttonStyle(.plain)
            .padding(.top, isManualMode ? 0 : 4)

            if isManualMode {
                ForEach(actions.filter { $0.op == "unmatched" && $0.blocked != nil && VarietyTag.needsEpisodeReview($0.oldName) }) { action in
                    Button { onReviewEpisode(action) } label: {
                        Label("核对季集 · \(action.oldName)", systemImage: "number")
                            .font(.caption.weight(.medium))
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.borderless)
                }
                // 多版本和分段综艺仍可核对计划名、切版本或逐文件改季集。
                if let season = activeSeason, season.inlineVariety || season.pendingCount > 0 || season.hasMultiVersion {
                    DisclosureGroup("分集整理计划") { seasonFileRows(season) }
                        .font(.footnote)
                } else if movieFiles.count > 1 {
                    DisclosureGroup("版本整理计划") { previewFileRows(movieFiles) }
                        .font(.footnote)
                }
            }
        }
    }

    private func episodeBadge(_ title: String, isVersion: Bool = true) -> some View {
        let color = isVersion ? WorkBadge.versionTint(colorScheme) : MMTheme.accent
        return Text(title)
            .font(WorkBadge.labelFont)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(isVersion ? 0.14 : 0.12), in: Capsule())
    }

    @ViewBuilder
    private func seasonFileRows(_ season: SeasonBucket) -> some View {
        if !season.inlineVariety, let version = previewOption(for: season) {
            let selected = season.items.filter { $0.op == "unmatched" || version.videoIDs.contains($0.fileId ?? $0.id) }
            previewFileRows(selected.map { PreviewVersions.File(action: $0, releaseDirectory: group.folderName) })
                .id(version.id)
                .transition(VersionChangeMotion.transition(reduceMotion))
        } else if !season.inlineVariety && season.pendingCount == 0 {
            previewFileRows(season.items.map { PreviewVersions.File(action: $0, releaseDirectory: group.folderName) })
        } else {
            let labels = PreviewVersions.compactLabelsByActionID(in: season.versions)
            previewList(season.rows) { row in
                if row.files.count == 1, let action = row.files.first {
                    previewFileLabel(PreviewVersions.File(action: action, releaseDirectory: group.folderName))
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(row.id).font(.caption.weight(.semibold))
                            episodeBadge(row.countText)
                        }
                        ForEach(row.files) { action in
                            let file = PreviewVersions.File(action: action, releaseDirectory: group.folderName)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    let tag = VarietyTag.parse(action.oldName)
                                    episodeBadge(tag?.label ?? labels[action.id] ?? "规格未识别",
                                                 isVersion: tag?.isCut ?? true)
                                        .lineLimit(1)
                                    Text(file.targetName).font(.caption).lineLimit(1).truncationMode(.middle)
                                    if row.hasParts {
                                        Button("改季集") { onReviewEpisode(action) }
                                            .font(.caption.weight(.medium))
                                            .buttonStyle(.borderless)
                                            .fixedSize()
                                            .accessibilityLabel("修改\(file.sourceName)的季集号")
                                    }
                                }
                                if file.sourceName != file.targetName {
                                    Text(file.sourceName).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            .padding(.leading, 4)
                        }
                    }
                }
            }
        }
    }

    private func versionTitle(_ buckets: [SeasonBucket]) -> String {
        guard let versions else { return "多版本" }
        if group.kind == "collection" { return "\(versions.multiple.count) 部多版本" }
        if buckets.count > 1, versions.multiple.count == 1,
           let bucket = buckets.first(where: { versions.multiple["season-\($0.season)"] != nil }) {
            return bucket.label + "多版本"
        }
        return "多版本"
    }

    private func switchSeason(_ season: Int, from current: Int) {
        guard season != current else { return }
        movingForward = season > current
        AppHaptics.segmentChanged()
        withAnimation(VersionChangeMotion.animation(reduceMotion)) { selectedSeason = season }
    }

    private func previewOptions(_ season: SeasonBucket) -> [Option] {
        versions?.confirmedRows("season-\(season.season)").filter(\.selected) ?? []
    }

    private func previewOption(for season: SeasonBucket) -> Option? {
        let rows = previewOptions(season)
        return rows.first { $0.id == previewVersionBySeason[season.season] } ?? rows.first
    }

    private func seasonSelector(_ buckets: [SeasonBucket], current: SeasonBucket) -> some View {
        let active = previewOption(for: current)
        let index = buckets.firstIndex { $0.season == current.season } ?? 0
        let tabs = buckets.map { bucket in
            WorkPageTab(label: bucket.label, episodes: bucket.uniqueEpisodes,
                        versionCount: versions?.multiple["season-\(bucket.season)"]?.count ?? 0)
        }
        return WorkControlBar(interactive: buckets.count > 1 || active != nil) {
            WorkPageSelector(tabs: tabs, currentIndex: index, markVersions: tabs.contains { $0.versionCount < 2 },
                             select: { switchSeason(buckets[$0].season, from: current.season) })
        } menu: {
            if let active {
                let rows = previewOptions(current)
                VersionMenu(title: active.label, name: "预览已确认版本") {
                    ForEach(rows) { option in
                        Button {
                            guard active.id != option.id else { return }
                            AppHaptics.selectionChanged()
                            withAnimation(VersionChangeMotion.animation(reduceMotion)) {
                                previewVersionBySeason[current.season] = option.id
                            }
                        } label: {
                            Text(option.menuLabel(in: rows))
                            if active.id == option.id { Image(systemName: "checkmark") }
                        }
                    }
                    Divider()
                    Button("调整整理版本", action: onOpenDetail)
                }
                .frame(minWidth: 70, maxWidth: buckets.count == 3 ? 87 : 122, alignment: .trailing)
                .layoutPriority(2)
            }
        }
    }

    private func movieContent(_ files: [PreviewVersions.File]) -> some View {
        let page = versions?.multiple.keys.first ?? "movie-single"
        let rows = versions?.confirmedRows(page) ?? []
        let visible = movieSelection(files, rows: rows)
        let size = movieSize(files, rows: rows)
        return VStack(alignment: .leading, spacing: 4) {
            WorkControlBar(interactive: !rows.isEmpty) {
                Text("共 1 部 · \(size)").fontWeight(.semibold).foregroundStyle(MMTheme.accent)
            } menu: {
                if !rows.isEmpty { filmMenu(page, rows: rows) }
            }
            previewFileRows(visible)
                .contentTransition(.opacity)
        }
    }

    private func movieSize(_ files: [PreviewVersions.File], rows: [Option]) -> String {
        var size = PreviewWorkspaceScope.ScannedFiles()
        if rows.isEmpty, let all = versions?.multiple.values.first {
            for option in all { size.record(option.bytes) }
        } else if rows.isEmpty {
            for id in Set(files.map(\.fileId)) { size.record(movieSizes[id]) }
        } else {
            for option in rows where option.selected { size.record(option.bytes) }
        }
        return VersionDisplayLabels.fileSize(size.bytes) ?? "大小未知"
    }

    private func movieSelection(_ files: [PreviewVersions.File], rows: [Option]) -> [PreviewVersions.File] {
        guard !rows.isEmpty else { return files }
        let selected = Option.selectedVideos(in: rows)
        return files.filter { selected.contains($0.fileId) }
    }

    // 电影按 TMDB 身份分组，无需逐文件解析季号。缓存仅与当前展开行同寿命。
    private var collectionFilms: [CollectionDetailSequence.Film] {
        let index = episodeIndex
        if index.collection == group, index.source == actions { return index.films }
        let members = PreviewVersions.videoActions(actions).map { action in
            var movie = action
            movie.groupId = group.id
            return movie
        }
        index.buckets = []
        index.collection = group
        index.source = actions
        index.folder = nil
        index.films = CollectionDetailSequence.films(in: group, files: members)
        return index.films
    }

    @ViewBuilder
    private func collectionRows(_ films: [CollectionDetailSequence.Film]) -> some View {
        if films.count == 1, let film = films.first {
            movieContent(film.files.map { PreviewVersions.File(action: $0, releaseDirectory: group.folderName) })
        } else {
            let batch = versions.flatMap { $0.canBatch ? $0 : nil }
            WorkControlBar(interactive: batch != nil) {
                Text("共 \(films.count) 部").fontWeight(.semibold).foregroundStyle(MMTheme.accent)
            } menu: {
                if let batch {
                    VersionMenu(title: "批量：" + batch.batchLabel, name: "批量选择电影版本") {
                        ForEach(batch.commonLabels, id: \.self) { label in
                            Button {
                                chooseMovie(.batch(label: label))
                            } label: {
                                Text(label)
                                if label == batch.batchLabel { Image(systemName: "checkmark") }
                            }
                        }
                        Button("全部保留") { chooseMovie(.batch(label: nil)) }
                    }
                }
            }
            previewList(films) { film in
                let rows = versions?.confirmedRows(film.id) ?? []
                let files = film.files.map { PreviewVersions.File(action: $0, releaseDirectory: group.folderName) }
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(movieSelection(files, rows: rows), id: \.fileId) { file in
                        previewFileLabel(file)
                    }
                    if !rows.isEmpty {
                        WorkControlBar(interactive: true) {
                            EmptyView()
                        } menu: {
                            filmMenu(film.id, rows: rows)
                        }
                    }
                }
            }
        }
    }

    private func filmMenu(_ page: String, rows: [Option]) -> some View {
        VersionMenu(title: Versions.selectionLabel(rows), name: "选择整理版本") {
            ForEach(rows) { option in
                Button {
                    chooseMovie(.film(page: page, option: option.id))
                } label: {
                    Text(option.menuLabel(in: rows))
                    if option.selected { Image(systemName: "checkmark") }
                }
                .disabled(!option.canSelect)
            }
            Divider()
            Button("全部保留") { chooseMovie(.film(page: page, option: nil)) }
                .disabled(rows.contains { !$0.canSelect && !$0.selected })
        }
        .frame(maxWidth: 148, alignment: .trailing)
    }

    private func previewFileLabel(_ file: PreviewVersions.File) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let note = file.numberingNote {
                Label(note, systemImage: "checkmark.circle")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(MMTheme.accent)
            }
            Text(file.targetName)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            if file.sourceName != file.targetName {
                Text(file.sourceName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func previewFileRows(_ items: [PreviewVersions.File]) -> some View {
        previewList(items, label: previewFileLabel)
    }

    @ViewBuilder
    private func previewList<Item, Row: View>(_ items: [Item],
                                                             @ViewBuilder label: @escaping (Item) -> Row) -> some View {
        let content = LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                label(item)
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

/// 识别结果与作品详情共用。显示位置由外层当前页派生，点选与横滑走同一入口。
struct WorkPageSelector: View {
    @Environment(\.colorScheme) private var colorScheme
    let tabs: [WorkPageTab]
    let currentIndex: Int
    let markVersions: Bool
    var movieTitle: ((Int) -> String?)? = nil
    let select: (Int) -> Void

    var body: some View {
        if tabs.indices.contains(currentIndex) {
            if tabs.count == 1 {
                title(at: currentIndex)
            } else if tabs.count < 4 {
                ViewThatFits(in: .horizontal) {
                    buttons(compact: false).fixedSize()
                    buttons(compact: true).fixedSize()
                    ScrollView(.horizontal, showsIndicators: false) {
                        buttons(compact: true)
                    }
                }
            } else {
                pageMenu
            }
        }
    }

    private func menuTitle(at index: Int) -> String {
        let tab = tabs[index]
        return tab.menuTitle(movieTitle: tab.episodes == nil ? movieTitle?(index) : nil)
    }

    private var pageMenu: some View {
        let current = tabs[currentIndex]
        return Menu {
            ForEach(tabs.indices, id: \.self) { index in
                Button {
                    select(index)
                } label: {
                    Text(menuTitle(at: index))
                    if index == currentIndex {
                        Image(systemName: "checkmark")
                    } else if tabs[index].versionCount > 1 {
                        Image(systemName: "square.stack.fill").foregroundStyle(WorkBadge.versionTint(colorScheme))
                    }
                }
                .accessibilityAddTraits(index == currentIndex ? .isSelected : [])
            }
        } label: {
            HStack(spacing: 5) {
                title(at: currentIndex)
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(MMTheme.accent)
                Text("\(currentIndex + 1)/\(tabs.count)")
                    .font(.caption2.bold().monospacedDigit())
                    .foregroundStyle(colorScheme == .dark ? Color.orange : Color(red: 0.60, green: 0.31, blue: 0.09))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(MMTheme.accent.opacity(0.14), in: Capsule())
            }
            .frame(minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(current.episodes == nil ? "切换电影" : "切换季")
        .accessibilityValue("\(menuTitle(at: currentIndex))，第 \(currentIndex + 1) 页，共 \(tabs.count) 页")
    }

    private func title(at index: Int, compact: Bool = false) -> some View {
        let tab = tabs[index]
        let active = index == currentIndex
        return HStack(spacing: 3) {
            Text(compact ? tab.label.replacingOccurrences(of: " ", with: "") : tab.label)
                .fontWeight(active ? .bold : .regular)
                .foregroundStyle(active ? MMTheme.accent : Color.secondary)
            if active, let count = tab.episodes {
                Text(tabs.count == 1 ? "(\(count) 集)" : "(\(count))")
                    .foregroundStyle(.secondary)
            }
            if markVersions, tabs.count > 1, tab.versionCount > 1 {
                Circle().fill(WorkBadge.versionTint(colorScheme)).frame(width: 4, height: 4)
            }
        }
    }

    private func buttons(compact: Bool) -> some View {
        HStack(spacing: compact ? 2 : 5) {
            ForEach(tabs.indices, id: \.self) { index in
                if index > 0 { Text("·").foregroundStyle(.tertiary).accessibilityHidden(true) }
                Button {
                    select(index)
                } label: {
                    title(at: index, compact: compact)
                        .frame(minHeight: 26)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(menuTitle(at: index))
                .accessibilityAddTraits(index == currentIndex ? .isSelected : [])
            }
            HStack(spacing: 0) {
                ForEach(tabs.indices, id: \.self) { index in
                    let active = index == currentIndex
                    Button {
                        select(index)
                    } label: {
                        Capsule()
                            .fill(active ? MMTheme.accent : Color.secondary.opacity(0.28))
                            .frame(width: active ? 12 : 5, height: 5)
                            .frame(width: active ? 17 : (compact ? 10 : 14), height: 26)
                            .contentShape(Rectangle())
                    }
                }
            }
            .accessibilityHidden(true)
        }
        .font(.system(size: compact ? 11 : 12))
        .buttonStyle(.plain)
    }
}

struct WorkControlBar<Leading: View, Selector: View>: View {
    let interactive: Bool
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let menu: () -> Selector

    var body: some View {
        HStack(spacing: 4) {
            leading().layoutPriority(1)
            Spacer(minLength: 0)
            menu()
        }
        .font(.caption)
        .lineLimit(1)
        .contentTransition(.opacity)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, interactive ? 10 : 0)
        .padding(.vertical, 6)
        .background(interactive ? Color(.systemGray6).opacity(0.65) : .clear,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private extension PreviewWorkspaceScope.VersionOption {
    func menuLabel(in rows: [Self]) -> String {
        let difference = VersionDisplayLabels(rows.map(\.label)).differences(label)
        let name = difference == "原始规格" ? label : difference
        let suffix = rows.filter { $0.label == label }.count > 1 ? " · \(path)" : ""
        let count = episodes.isEmpty ? "\(fileCount) 个文件" : "\(episodes.count) 集"
        return "\(name) · \(count) · \(sizeLabel ?? "大小未知")\(suffix)"
    }
}

private struct VersionMenu<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let name: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        let tint = WorkBadge.versionTint(scheme)
        Menu(content: content) {
            HStack(spacing: 3) {
                Text(title.components(separatedBy: " · ").prefix(2).joined(separator: " · "))
                    .contentTransition(.opacity)
                    .lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.caption2.bold()).fixedSize()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .frame(minHeight: 26)
            .background(tint.opacity(0.14), in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(name)
        .accessibilityValue(title)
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

/// Keep warnings about the current draft visible while works are checked or unchecked.
private func previewNamingConflicts(for plan: ScrapePlan) -> [ConflictDetector.Conflict] {
    let held = plan.versionHeldActionIDs().union(plan.submittedActionIds ?? [])
    return ConflictDetector.detect(in: plan.actions.compactMap { action in
        guard !held.contains(action.id) else { return nil }
        var candidate = action
        candidate.selected = true
        return candidate
    })
}

private struct NamingConflictDetails: View {
    let plan: ScrapePlan
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let conflicts = previewNamingConflicts(for: plan)
        let locations = ConflictLocations(plan: plan)
        NavigationStack {
            List {
                if conflicts.isEmpty { Text("当前没有命名冲突") }
                ForEach(conflicts, id: \.actionIds) { conflict in
                    conflictSection(conflict, locations: locations)
                }
            }
            .navigationTitle("命名冲突详情").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }

    private func conflictSection(_ conflict: ConflictDetector.Conflict, locations: ConflictLocations) -> some View {
        let actions = conflict.actionIds.compactMap { locations.actions[$0] }
        let targets = actions.compactMap(locations.destination)
        let path = targets.first { $0.hasPrefix("/") } ?? targets.first
        let renaming = actions.allSatisfy { $0.op == "rename" }
        let occupied = actions.contains { $0.op == "skip" }
        let sameGroup = Set(actions.map(\.groupId)).count == 1
        let title = actions.first.flatMap { locations.groups[$0.groupId]?.title }
        let summary: String
        if occupied {
            summary = "目标名称已被占用"
        } else if renaming {
            summary = "重命名冲突 · 以下 \(actions.count) 项都将改为"
        } else {
            summary = "以下 \(actions.count) 项的目标名称相同"
        }

        return Section {
            VStack(alignment: .leading, spacing: 6) {
                Label(summary, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                Text(verbatim: conflict.targetName)
                    .font(.headline).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if sameGroup, let title, !title.isEmpty {
                    Text("所属作品：\(title)").font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(actions) { action in
                conflictRow(action, locations: locations, target: conflict.targetName,
                            path: path, showWork: !sameGroup)
            }
        } footer: {
            let directory = path ?? "路径未记录"
            Text("目标目录：\(directory)").textCase(nil).textSelection(.enabled)
        }
    }

    private func conflictRow(_ action: PlanAction, locations: ConflictLocations, target: String,
                             path: String?, showWork: Bool) -> some View {
        let source = locations.source(action)
        let creating = action.op == "mkdir" || action.op == "artwork"
        let name = creating ? action.newName : source.name
        let folder = action.op == "mkdir" || source.isFolder
        let operation: String
        switch action.op {
        case "skip": operation = "已有同名项 · 保留原名"
        case "rename": operation = folder ? "文件夹重命名" : "文件重命名"
        case "move": operation = folder ? "移入文件夹" : "移入文件"
        case "artwork": operation = action.newName.lowercased().hasSuffix(".nfo") ? "生成 NFO" : "写入素材"
        default: operation = MMTheme.opLabel(action.op)
        }
        return VStack(alignment: .leading, spacing: 4) {
            Label(operation, systemImage: folder ? "folder" : "doc")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(verbatim: name).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if !creating, action.newName != target {
                Text("目标名称：\(action.newName)").font(.subheadline)
            }
            if showWork, let title = locations.groups[action.groupId]?.title, !title.isEmpty {
                Text("所属作品：\(title)").font(.subheadline).foregroundStyle(.secondary)
            }
            if !creating, source.parent == nil || source.parent != path || action.op == "move" {
                let parent = source.parent ?? "路径未记录"
                Text("来源目录：\(parent)").font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }
}

/// 页面持有核实任务。筛选、切换分栏和滚动都不会重启请求。
@MainActor @Observable
private final class CopyReviewSession {
    typealias ID = PreviewWorkspaceScope.Work.ID
    let members: [ID]
    init(members: [ID]) { self.members = members }
    var keeper: ID?
    var choice = DuplicateRetentionPlanner.Disposition.leave
    var review: DuplicateRetentionPlanner.Review?
    var failure: String?
    var progress: DuplicateRetentionPlanner.CheckProgress?
    var showingOptions = false
    private(set) var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
        progress = nil
    }

    func check(_ copies: PreviewWorkspaceScope.DuplicateSet, in results: PreviewWorkspaceScope.Results,
               thenEdit: Bool = false) {
        guard task == nil, let first = copies.ids.first, let owner = results.sources[first.plan] else { return }
        failure = nil
        progress = nil
        choice = .leave
        let sources = Dictionary(uniqueKeysWithValues: Set(copies.ids.map(\.plan)).compactMap { key in
            results.sources[key].map { (key, $0) }
        })
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do {
                try Task.checkCancellation()
                guard let account = AccountStore.shared.accounts.first(where: { $0.id == owner.accountId }) else {
                    throw DriveError.invalidInput("原网盘账号不可用，请重新登录")
                }
                let drive = try AccountStore.shared.buildDrive(for: account)
                let result = try await DuplicateRetentionPlanner.review(copies, sources: sources, drive: drive) { value in
                    await MainActor.run { if !Task.isCancelled { self.progress = value } }
                }
                try Task.checkCancellation()
                review = result
                showingOptions = thenEdit
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}

private struct CopyReviewBadge: View {
    let session: CopyReviewSession
    let count: Int
    let verified: Bool

    private var title: String {
        if session.task != nil {
            if let p = session.progress { return "核实中 \(p.checked)/\(p.total)" }
            return "核实中"
        }
        if session.failure != nil { return "未核实相同" }
        return session.review != nil || verified ? "重复 · \(count) 份相同" : "疑似重复待核实"
    }

    var body: some View { ResultBadge(title: title, tint: .blue) }
}

private struct CopyCheckProgress: View {
    let session: CopyReviewSession
    var body: some View {
        let current = session.progress
        VStack(alignment: .leading, spacing: 9) {
            if let current {
                ProgressView(value: Double(current.checked), total: Double(current.total)).tint(.blue)
                Label("文件数一致，每份 \(current.total) 个视频", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if let bytes = current.bytes {
                    Label("文件大小一致，每份 \(VersionDisplayLabels.fileSize(bytes) ?? "")", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            } else {
                ProgressView().progressViewStyle(.linear).tint(.blue)
            }
            HStack {
                ProgressView().controlSize(.small).tint(.blue)
                if let current, current.bytes != nil {
                    Text("校验文件哈希 \(current.checked)/\(current.total)").monospacedDigit()
                } else { Text("读取目录，核对视频清单") }
            }
        }
        .font(.footnote)
    }
}

private struct DuplicateSourceChoice: View {
    typealias Work = PreviewWorkspaceScope.Work
    typealias Choice = DuplicateRetentionPlanner.Disposition
    let session: CopyReviewSession
    let works: [Work]
    let info: PreviewWorkspaceScope.CardInfo
    let copies: PreviewWorkspaceScope.DuplicateSet
    let results: PreviewWorkspaceScope.Results
    let showDetail: (Work) -> Void
    let submit: (Work.ID, Choice, DuplicateRetentionPlanner.Review?) -> Void
    @ReduceDecorativeMotion private var reduceMotion
    @State private var draftKeeper: Work.ID?
    @State private var draftChoice = Choice.leave
    @State private var confirmDeletion = false

    private var preferred: Work? {
        let available = works.filter { info.sourceDetails[$0.id]?.retention != true }
        return available.first { work in
            if case .alreadyInLibrary = work.group.archiveScanStatus { return true }
            return false
        } ?? available.first
    }

    private var chosen: Work? {
        works.first { $0.id == session.keeper && info.sourceDetails[$0.id]?.retention != true } ?? preferred
    }

    // 部分网盘返回的是相对路径，两次扫描可能都只显示同一个目录名。
    private func location(_ work: Work) -> String {
        guard works.contains(where: { $0.id != work.id && $0.path == work.path }) else { return work.path }
        if let folder = work.group.folderId, !folder.isEmpty,
           !works.contains(where: { $0.id != work.id && $0.group.folderId == folder }) {
            return work.path + " · 目录 ID " + folder
        }
        let index = works.firstIndex(where: { $0.id == work.id }) ?? 0
        return work.path + " · 来源 " + String(index + 1)
    }

    private var other: String { works.count == 2 ? "另一份" : "其他副本" }
    private var verified: Bool { session.review != nil || (copies.verified && session.failure == nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.task != nil {
                checking.transition(VersionChangeMotion.transition(reduceMotion))
            } else {
                options.transition(VersionChangeMotion.transition(reduceMotion))
            }
            HStack {
                Button("查看详情") { if let chosen { showDetail(chosen) } }
                Spacer()
                Button("确认保留") {
                    if let chosen { submit(chosen.id, session.choice, session.review) }
                }
                .buttonStyle(.borderedProminent).tint(MMTheme.actionOrange).foregroundStyle(.black)
            }
            .frame(minHeight: 44).disabled(chosen == nil || session.task != nil)
        }
        .animation(VersionChangeMotion.animation(reduceMotion), value: session.task != nil)
        .sheet(isPresented: Binding(get: { session.showingOptions }, set: { session.showingOptions = $0 })) {
            if let review = session.review {
                editSheet(review)
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private var checking: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(works.count == 2 ? "正在核实两个位置的内容是否相同" : "正在核实各位置的内容是否相同").font(.subheadline.bold())
                Spacer(minLength: 4)
                Button("取消") { session.cancel() }.font(.footnote).frame(minHeight: 44)
            }
            CopyCheckProgress(session: session)
            ForEach(works) { work in
                HStack {
                    if let provider = ProviderKind.ofOrNull(results.sources[work.id.plan]?.provider) {
                        Text(provider.label).font(.caption.bold())
                    }
                    Text(location(work)).font(.footnote).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(10).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }
            Text("核实完成后可以选择保留哪一份。核实期间可以先整理其他作品。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("保留哪一份").font(.subheadline.bold())
                Spacer()
                if verified {
                    Label("已核实相同", systemImage: "checkmark").font(.footnote).foregroundStyle(.blue)
                } else {
                    Button { session.check(copies, in: results) } label: {
                        Label(session.failure == nil ? "进行核实" : "重新核实", systemImage: "checkmark.shield")
                            .font(.footnote.bold()).foregroundStyle(.blue)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Color.blue.opacity(0.1), in: Capsule())
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            if !verified {
                Text(session.failure ?? "文件清单相似，缺少可比的完整哈希，请核对路径和文件。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            rows(selected: chosen?.id, expanded: false) { id in
                guard chosen?.id != id else { return }
                session.keeper = id
                session.choice = .leave
            }
            if verified {
                Button {
                    draftKeeper = chosen?.id
                    draftChoice = session.choice
                    if session.review != nil { session.showingOptions = true }
                    else { session.check(copies, in: results, thenEdit: true) }
                } label: {
                    HStack(spacing: 6) {
                        Text(other + "：").foregroundStyle(.secondary)
                        Text(session.choice.rawValue).foregroundStyle(session.choice == .delete ? Color.red : .primary)
                        Spacer(minLength: 2)
                        HStack(spacing: 4) {
                            Text("更改")
                            Image(systemName: "chevron.down").font(.caption)
                        }.foregroundStyle(MMTheme.accent).fixedSize()
                    }
                    .font(.footnote).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(chosen == nil)
            } else {
                Label("其他副本 · 留在原地，不参与整理", systemImage: "folder")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func rows(selected: Work.ID?, expanded: Bool, select: @escaping (Work.ID) -> Void) -> some View {
        let recommended = preferred?.id
        return ForEach(works) { work in
            choiceRow(work, provider: results.sources[work.id.plan]?.provider, detail: info.sourceDetails[work.id],
                      selected: selected == work.id, recommended: recommended == work.id, expanded: expanded) {
                withAnimation(VersionChangeMotion.animation(reduceMotion)) { select(work.id) }
            }
            .disabled(info.sourceDetails[work.id]?.retention == true)
        }
    }

    private func applyOptions() {
        withAnimation(VersionChangeMotion.animation(reduceMotion)) {
            session.keeper = draftKeeper
            session.choice = draftChoice
        }
        session.showingOptions = false
    }

    private func editSheet(_ review: DuplicateRetentionPlanner.Review) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("保留哪一份？").font(.title3.bold())
                    Text("已核实每份的 \(review.count) 个视频相同（\(VersionDisplayLabels.fileSize(review.bytes) ?? "")）。仅整理保留的一份，字幕、NFO 和其他文件不参与副本处理。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    rows(selected: draftKeeper, expanded: true) { id in
                        if draftKeeper != id { draftKeeper = id; draftChoice = .leave }
                    }
                    Text(other + "怎么处理").font(.headline).padding(.top, 6)
                    VStack(spacing: 0) {
                        ForEach(Choice.allCases, id: \.self) { choice in
                            if choice != .leave { Divider().padding(.leading, 46) }
                            disposition(choice, support: review.trash)
                        }
                    }
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                    Text("只有已核实相同的视频才能选择删除。确认保留后，在执行整理时再次核实并处理。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(16)
            }
            HStack(spacing: 12) {
                Button { session.showingOptions = false } label: {
                    Text("取消").frame(maxWidth: .infinity, minHeight: 48)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                Button {
                    if draftChoice == .delete { confirmDeletion = true } else { applyOptions() }
                } label: {
                    Text("确定").frame(maxWidth: .infinity, minHeight: 48).foregroundStyle(.black)
                        .background(MMTheme.actionOrange, in: Capsule())
                }.disabled(draftKeeper == nil || (draftChoice == .delete && review.trash == .none))
            }
            .font(.headline).buttonStyle(.plain).padding(16)
        }
        .padding(.top, 12).background(Color(uiColor: .systemGroupedBackground))
        .alert("确认在整理时删除副本？", isPresented: $confirmDeletion) {
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) { applyOptions() }
        } message: {
            let paths = works.filter { $0.id != draftKeeper }.map { location($0) }.joined(separator: "\n")
            Text("将删除以下位置共 \(review.count * (works.count - 1)) 个重复视频。\n\(paths)\n\(review.trash.rawValue)。撤销整理不会恢复已删除的副本。")
        }
    }

    private func disposition(_ choice: Choice, support: TrashSupport) -> some View {
        let selected = draftChoice == choice
        let hint: String = switch choice {
        case .leave: "文件不动，不参与本次整理"
        case .move: "移到当前网盘的「重复保留区/确定重复」，可在保留区还原"
        case .delete: support.rawValue + (support == .none ? "" : "，点确定后再次确认")
        }
        return Button {
            withAnimation(VersionChangeMotion.animation(reduceMotion)) { draftChoice = choice }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.title3).foregroundStyle(selected ? MMTheme.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(choice.rawValue).font(.subheadline.bold()).foregroundStyle(choice == .delete ? Color.red : .primary)
                        if choice == .leave { ResultBadge(title: "默认", tint: .secondary) }
                    }
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }.padding(12).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(choice == .delete && support == .none)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choiceRow(_ work: Work, provider: String?, detail: PreviewWorkspaceScope.SourceDetail?,
                           selected: Bool, recommended: Bool, expanded: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.title3).foregroundStyle(selected ? MMTheme.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        let name = (work.path as NSString).lastPathComponent
                        if let badge = ProviderKind.ofOrNull(provider)?.label {
                            Text(badge).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                        }
                        if !expanded { Text(name).font(.subheadline.weight(.semibold)).lineLimit(2) }
                        if recommended { Text("推荐").font(.caption.bold()).foregroundStyle(MMTheme.accent) }
                    }
                    Text(location(work)).font(expanded ? .subheadline.weight(.medium) : .caption).foregroundStyle(expanded ? Color.primary : .secondary).fixedSize(horizontal: false, vertical: true)
                    if expanded, let note = session.review?.extras[work.id] {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                    if expanded, case .alreadyInLibrary = work.group.archiveScanStatus {
                        Text("已在媒体库目录内").font(.caption).foregroundStyle(.secondary)
                    }
                    if let detail {
                        Text(detail.summary).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(selected ? MMTheme.actionOrange.opacity(0.09) : Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? MMTheme.accent : Color.secondary.opacity(0.2)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

}
