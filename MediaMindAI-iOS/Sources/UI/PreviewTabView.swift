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

    fileprivate struct Source: Identifiable {
        let id: String
        let label: String
        let provider: ProviderKind?
        let plans: [ScrapePlan]
        let session: BackgroundScanSession?
        let name: String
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
    @State private var removal: (plans: [ScrapePlan], name: String)?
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
            Text("仅将「\(target.name)」当前显示的 \(PreviewWorkspaceScope.cards(in: target.plans).count) 部作品移出预览。不删除云盘文件或历史记录。")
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
        let cards = PreviewWorkspaceScope.cards(in: source.plans)
        let represented = source.session == nil ? [] : PreviewWorkspaceScope.representedSources(in: source.plans)
        return Section {
            PreviewAccountCards(accountKey: source.id, plans: source.plans, cards: cards, session: source.session,
                                represented: represented, grid: grid, open: openPreview)
        } header: {
            VStack(alignment: .leading, spacing: 0) {
                if !source.plans.isEmpty {
                    let counts = PreviewWorkspaceScope.recognitionCounts(cards.lazy.map { $0.primary.group })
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
                removal = (source.plans, source.name)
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
                                                 firstRow: cards.count + index < (grid ? 3 : 1),
                                                 recognizedAt: session.recognizedAt[work.id]))
                        .transition(.identity)
                }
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
            ResultBadge(title: "多版本", tint: WorkBadge.versionTint(colorScheme))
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
    @State private var reviewedInputs: [PreviewWorkspaceScope.CardSource] = []
    @State private var displayedSources: [Work.ID: Work.ID] = [:]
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
    @State private var parking = false
    @State private var batchSelectedManualIds: Set<Work.ID> = []
    private struct IncompleteVersionConfirmation {
        let drafts: [ScrapePlan]
        let included: Set<Work.ID>
        let message: String
    }

    @State private var checkingVersionCoverage = false
    @State private var versionCoverageTask: Task<Void, Never>?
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
        let archiveCleared: Bool

        init(plan: ScrapePlan, target: ArchiveTargetDirectory?) {
            self.plan = plan
            let pending = PreviewVersions.pendingActionsByGroup(in: plan)
            actions = pending
            movies = PreviewVersions.moviePreviews(plan: plan, actionsByGroup: pending)
            archiveCleared = plan.archiveTargetWasCleared(target)
        }
    }

    // 导航、搜索焦点和布局变化都沿用上一次结果。原始计划或归档目标变化才重建。
    private struct ResultIndex {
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

    private final class ResultCache {
        private var last: ResultIndex?

        func index(_ drafts: [ScrapePlan], target: ArchiveTargetDirectory?) -> ResultIndex {
            if let last, last.target == target, last.drafts == drafts { return last }
            let next = ResultIndex(drafts, target: target)
            last = next
            return next
        }
    }

    @State private var resultCache = ResultCache()

    private var compactCapsuleHeight: CGFloat { max(27, expandedCapsuleHeight - 5) }
    private var topBarHeight: CGFloat { max(52, compactCapsuleHeight + 12) }

    private var previewPageContent: some View {
        Group {
            let drafts = self.drafts
            if let first = drafts.first {
                let settings = AppSettings.shared
                let index = resultCache.index(drafts, target: settings.archiveTargets[first.accountId])
                let raw = index.raw
                let combined = raw.checks
                let inputs = index.inputs
                let inventory = index.inventory
                let checking = reviewedInputs != inventory
                let details = checking ? [:] : mergedInfo
                let results = raw.reviewing(details)
                let readySections = results.sections(manual: false, category: categoryFilter, query: searchQuery)
                let manualSections = results.sections(manual: true, category: nil, query: searchQuery)
                let categories = manualTab ? [] : results.filters
                let visibleReadyIds = Set(readySections.flatMap(\.sourceIDs))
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
                            let sections = isManual ? manualSections : readySections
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
                                                    previewWarnings(draft, archiveCleared: cards[draft.id]?.archiveCleared == true)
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
                            bottomActions(drafts: drafts, results: results, visibleIds: visibleReadyIds)
                                .allowsHitTesting(manualTab == settledManualTab)
                                .accessibilityHidden(manualTab != settledManualTab)
                        }
                    }
                }
                .task(id: inventory) {
                    guard checking else { return }
                    let details = await PreviewWorkspaceScope.CardSource.details(for: combined, in: inputs)
                    guard !Task.isCancelled else { return }
                    mergedInfo = details
                    reviewedInputs = inventory
                    let reviewed = raw.reviewing(details)
                    if reviewed.readyCards.isEmpty, !reviewed.manualCards.isEmpty { manualTab = true }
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
            .disabled(parking)
            .overlay { if parking { ProgressView("正在移入保留区…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $detailGroup) { work in
                detailDestination(for: work)
            }
            .onAppear {
                guard !didOpenInitialWork, let initialWorkID else { return }
                didOpenInitialWork = true
                if let plan = source(initialWorkID.plan), let group = plan.groups.first(where: { $0.id == initialWorkID.group }) {
                    detailGroup = Work(id: initialWorkID, group: group, root: plan.roots.first?.name)
                }
            }
            .onDisappear {
                endSearchEditing()
                versionCoverageTask?.cancel()
                versionCoverageTask = nil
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
            .alert("所选版本缺集", isPresented: Binding(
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
    private func previewWarnings(_ plan: ScrapePlan, archiveCleared: Bool) -> some View {
        let conflicts = previewNamingConflicts(for: plan)
        if let conflict = conflicts.first {
            Button {
                conflictSource = plan
            } label: {
                Label("检测到 \(conflicts.count) 处命名冲突（如：\(conflict.targetName)），查看冲突详情", systemImage: "exclamationmark.triangle.fill")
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
                Button("查看和勾选改名操作", systemImage: "list.bullet") { renameSource = plan.id }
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

    private func openPreviewDetail(_ group: Work) {
        guard detailGroup == nil else { return }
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
        let card = PreviewWorkspaceScope.cards(in: drafts).first { $0.sources.contains { $0.id == work.id } }
        let copies = card.map { mergedInfo[$0.id]?.duplicateSets.isEmpty == false } ?? false
        let primary = copies ? work : (card?.primary ?? work)
        let otherWorks = copies ? [] : (card?.sources.filter { $0.id != primary.id }.map(\.id) ?? [])
        return previewDetail(for: primary, additionalWorks: work.group.needsManualMatchReview ? [] : otherWorks,
                             goBack: goBack)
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

    private func setVisibleSelection(_ selected: Bool, groupIds: Set<Work.ID>) {
        let grouped = Dictionary(grouping: groupIds, by: \.plan)
        let edits = drafts.compactMap { plan -> (ScrapePlan, ScrapePlan)? in
            guard let keys = grouped[plan.id] else { return nil }
            let groups = Set(keys.map(\.group))
            let submitted = Set(plan.submittedActionIds ?? [])
            let held = selected ? plan.versionHeldActionIDs() : []
            let ids = plan.actions.filter {
                groups.contains($0.groupId) && !submitted.contains($0.id) && !held.contains($0.id)
                    && PlanSelection.executable($0)
            }.map(\.id)
            return ids.isEmpty ? nil : (plan, PlanSelection.set(plan: plan, ids: ids, on: selected))
        }
        do { try planStore.saveEdits(edits) }
        catch { errorMsg = error.localizedDescription }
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
                                let options = info?.options.filter { row in card.sources.contains { $0.id == row.work } } ?? []
                                resultCard(work, source: source, summary: info, options: options, card: card, sources: sources,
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

    private func choiceRow(_ work: Work, provider: String?, detail: PreviewWorkspaceScope.SourceDetail?,
                           selected: Bool, recommended: Bool = false, action: @escaping () -> Void) -> some View {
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
                        Text(name)
                            .font(.subheadline.weight(.semibold)).lineLimit(2)
                        if recommended { Text("推荐").font(.caption.bold()).foregroundStyle(MMTheme.accent) }
                    }
                    Text(work.path).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
                        ResultBadge(title: info.status, tint: .blue)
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
                    let available = works.filter { info.sourceDetails[$0.id]?.retention != true }
                    let preferred = available.first { work in
                        if case .alreadyInLibrary = work.group.archiveScanStatus { return true }
                        return false
                    } ?? available.first
                    let chosen = available.first { $0.id == displayedSources[works.first?.id ?? card.id] } ?? preferred
                    HStack {
                        Text("保留哪一份").font(.subheadline.bold())
                        Spacer()
                        Label(copies.verified ? "重复 · \(works.count) 份视频相同" : "疑似重复 · 待核实",
                              systemImage: copies.verified ? "checkmark.shield.fill" : "questionmark.folder")
                            .font(.caption.weight(.medium)).foregroundStyle(copies.verified ? Color.green : MMTheme.accent)
                    }
                    if !copies.verified {
                        Text("文件清单相似，缺少可比的完整哈希，请核对路径和文件。").font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(works) { work in
                        choiceRow(work, provider: results.sources[work.id.plan]?.provider, detail: info.sourceDetails[work.id],
                                  selected: chosen?.id == work.id, recommended: preferred?.id == work.id) {
                            displayedSources[works.first?.id ?? card.id] = work.id
                        }
                        .disabled(info.sourceDetails[work.id]?.retention == true)
                    }
                    Label("其他副本 · 留在原地，不参与整理", systemImage: "folder")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("查看详情") { if let chosen { openPreviewDetail(chosen) } }
                        Spacer()
                        Button("确认保留") {
                            if let chosen { keepSource(chosen.id, copies: copies, results: results) }
                        }
                        .buttonStyle(.borderedProminent).tint(MMTheme.actionOrange).foregroundStyle(.black)
                    }
                    .frame(minHeight: 44).disabled(chosen == nil)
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

    private func keepSource(_ id: Work.ID, copies: PreviewWorkspaceScope.DuplicateSet, results: Results, file: String? = nil) {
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
                }
                try Task.checkCancellation()
                try planStore.saveEdits(edits)
                errorMsg = nil
                if results.manualCards.count == 1, !results.manual.contains(where: { $0.id == id }) { manualTab = false }
            } catch { errorMsg = error.localizedDescription }
        }
    }

    private func resultCard(_ work: Work, source: CardSource, summary: PreviewWorkspaceScope.CardInfo?,
                            options: [PreviewWorkspaceScope.VersionOption], card: PreviewWorkspaceScope.Card, sources: [String: CardSource],
                            isManual: Bool, currentArchiveConfigured: Bool) -> some View {
        let plan = source.plan
        let group = work.group
        let groupActions = source.actions[group.id] ?? []
        let otherActions = card.sources.filter { $0.id != work.id }.flatMap { item in
            sources[item.id.plan]?.actions[item.id.group] ?? []
        }
        let selectedFiles = Set(options.flatMap { option -> [String] in
            guard let source = sources[option.work.plan] else { return [] }
            if let group = source.plan.groups.first(where: { $0.id == option.work.group }),
               let excluded = group.versionExcludedVideos, !option.videoIDs.isDisjoint(with: excluded) { return [] }
            let local = source.actions[option.work.group] ?? []
            if local.contains(where: { option.actions.contains($0.id) && $0.selected && PlanSelection.executable($0) }) {
                return Array(option.videoIDs)
            }
            let folders = local.filter { $0.isVersionArchiveFolderMove && $0.selected && PlanSelection.executable($0) }
            return folders.flatMap {
                source.plan.versionArchiveVideos(in: $0, group: option.work.group).compactMap(\.fileId)
            }.filter(option.videoIDs.contains)
        })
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
            moviePreview: group.kind == "collection" ? nil : source.movies[group.id],
            sourceSummary: summary,
            complement: plan.policySnapshot?.defaults.episodeFileComplement ?? true,
            managesVersions: !options.isEmpty,
            selectedVersionFiles: selectedFiles,
            versionOptions: options,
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
            onToggleGroup: { on in setVisibleSelection(on, groupIds: Set(card.sources.map(\.id))) },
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
            onParkRetention: {
                parkToRetention(plan: plan, group: group, actions: groupActions)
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
    private func bottomActions(drafts: [ScrapePlan], results: Results, visibleIds: Set<Work.ID>) -> some View {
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
            let selectedCount = results.selectedCardCount
            let hiddenCount = selectedGroups.subtracting(visibleIds).count
            let visibleActions = drafts.flatMap { plan in
                let submitted = Set(plan.submittedActionIds ?? [])
                return plan.actions.filter {
                    visibleIds.contains(.init(plan: plan.id, group: $0.groupId)) && !$0.isSurplusEpisode && !submitted.contains($0.id) && PlanSelection.executable($0)
                }
            }
            let canBatchScrape = !selectedGroups.isEmpty && drafts.contains(where: \.hasSelectedWorksForBatchScrape)
            let isRunning = ExecutionEngine.shared.activeSessionId != nil
            let actionTitle = isRunning ? "追加到当前任务" : "立即执行"
            let scope = selectedCount == selectedGroups.count ? "\(selectedCount) 部" : "\(selectedCount) 部 / \(selectedGroups.count) 个来源"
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
                        if !visibleActions.isEmpty {
                            Section("当前显示的作品") {
                                Button("全选显示项") { setVisibleSelection(true, groupIds: visibleIds) }
                                    .disabled(visibleActions.allSatisfy(\.selected))
                                let canClearVisibleSelection = visibleActions.contains(where: \.selected)
                                Button(role: .destructive) {
                                    setVisibleSelection(false, groupIds: visibleIds)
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
                    .disabled(visibleActions.isEmpty && !canBatchScrape)

                    Button {
                        checkVersionsThenExecute(drafts, included: selectedGroups)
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
                    .disabled(selectedGroups.isEmpty || checkingVersionCoverage)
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

    private func checkVersionsThenExecute(_ snapshot: [ScrapePlan], included: Set<Work.ID>) {
        guard !checkingVersionCoverage else { return }
        let candidates = PreviewWorkspaceScope.VersionCoverage.candidates(in: snapshot, included: included)
        guard !candidates.isEmpty else { execute(snapshot, included: included); return }
        checkingVersionCoverage = true
        versionCoverageTask = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    checkingVersionCoverage = false
                    versionCoverageTask = nil
                }
            }
            var counts: [Int: [Int: Int]] = [:]
            var messages: [String] = []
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
                incompleteVersion = IncompleteVersionConfirmation(drafts: snapshot, included: included,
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

    private func parkToRetention(plan: ScrapePlan, group: PlanGroup, actions: [PlanAction]) {
        guard let acct = AccountStore.shared.accounts.first(where: { $0.id == plan.accountId }),
              let drive = try? AccountStore.shared.buildDrive(for: acct) else {
            errorMsg = "未找到该计划对应的原网盘账号，已取消移入保留区"
            return
        }
        guard plan.provider == drive.kind.rawValue,
              plan.scanBinding?.isEmpty != false || plan.scanBinding == drive.approvalBinding else {
            errorMsg = "原网盘账号或登录信息已变化，请重新扫描并确认"
            return
        }
        guard !parking else { return }
        let targets = actions.filter { !$0.done && ($0.fileId ?? "").isEmpty == false }
        guard !targets.isEmpty, let current = source(plan.id), current.accountId == plan.accountId,
              current.groups.contains(where: { $0.id == group.id }) else {
            errorMsg = "计划已变化或没有可移动的文件，请重新打开预览"
            return
        }
        let submitted = Set(current.submittedActionIds ?? [])
        guard current.actions.filter({ $0.groupId == group.id && !$0.isSurplusEpisode && !$0.done &&
            !submitted.contains($0.id) && ($0.fileId ?? "").isEmpty == false }) == targets else {
            errorMsg = "文件列表已变化，请重新确认"
            return
        }
        guard ScanPlanUpdater.beginRetentionMaintenance(accountId: plan.accountId) else {
            errorMsg = "这个网盘或同一连接正在扫描、整理或等待恢复，暂不能移入保留区"
            return
        }
        parking = true
        errorMsg = nil
        Task {
            defer {
                parking = false
                ScanPlanUpdater.endExclusiveActivity(accountId: plan.accountId)
            }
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
            // 移动动作可能已使用新名称，只从扫描快照读取原文件名。
            let parents = Set(fileActions.filter { $0.op == "move" }.compactMap(\.parentId))
            var originals: [String: String] = [:]
            for parent in parents {
                for entry in plan.scanListings?[parent] ?? [] where !entry.isDir { originals[entry.fileId] = entry.fileName }
            }
            let files = fileActions.map { action in
                MatchTargetGroup.FileItem(id: action.id, name: action.op == "move"
                    ? (action.fileId.flatMap { originals[$0] } ?? "") : action.oldName)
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
            guard let content = navigationController?.topViewController?.viewIfLoaded else { return false }
            return touch.view?.isDescendant(of: content) == true && !touch.startsInControl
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

    let group: PlanGroup
    let actions: [PlanAction]
    let hasArchiveTarget: Bool
    let accountId: String?
    let showManagedArchive: Bool
    let existingArchivePath: String?
    let collectionArchive: LibraryDestination.CollectionArchivePreview?

    var body: some View {
        if group.policyOverride?.renameOnly == true {
            Label("仅重命名，归档已停用", systemImage: "pencil")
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
                        ArchivePreviewDetails(destinations: destinations)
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
            Label(archiveSkipReason, systemImage: "folder")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func noPlannedPaths(skipped: Int) -> some View {
        if showManagedArchive && hasArchiveTarget && group.kind != "unmatched" {
            if let existingArchivePath {
                VStack(alignment: .leading, spacing: 2) {
                    Label("已在归档目录", systemImage: "archivebox.fill")
                    Text(existingArchivePath)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if let archiveSkipReason {
                Label(skipped > 0 ? "跳过 \(skipped) 个视频 · \(archiveSkipReason)" : archiveSkipReason, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label("本作品暂无归档操作", systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func collectionOverview(_ preview: LibraryDestination.CollectionArchivePreview) -> some View {
        let changes = preview.incrementalChanges
        let hasDestinations = preview.hasDestinations
        let shownGroupReason = hasDestinations || (hasArchiveTarget && existingArchivePath == nil) ? archiveSkipReason : nil
        let issues = preview.unassignedIssues.filter { $0 != shownGroupReason }
        let destinations = preview.unassignedDestinations
        let hasNotes = hasDestinations && (changes.additions > 0 || changes.skipped > 0 || shownGroupReason != nil)
        let showsUnselected = preview.showsUnselected
        let needsReview = preview.needsReview
        if showsUnselected || needsReview || hasNotes || !issues.isEmpty || !destinations.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if showsUnselected { ArchivePreviewStatusLabel(state: .unselected) }
                if needsReview { ArchivePreviewStatusLabel(state: .pending) }
                if hasDestinations { archiveNotes(changes) }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(issues, id: \.self) { issue in
                Label(issue, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(destinations) { destination in
                VStack(alignment: .leading, spacing: 2) {
                    let pending = requiresConfirmation || pendingPaths.contains(destination.path)
                    ArchivePreviewStatusLabel(state: pending ? .pending : (destination.selected ? .selected : .unselected))
                    let path = Text(verbatim: destination.path)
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

    @ScaledMetric(relativeTo: .caption) private var archiveIconWidth: CGFloat = 16
    let state: State

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            switch state {
            case .selected:
                ArchiveFolderIcon(isOpen: true, width: archiveIconWidth)
                    .foregroundStyle(.primary)
            case .unselected:
                ArchiveFolderIcon(isOpen: false, width: archiveIconWidth, tint: .secondary)
            case .pending:
                Image(systemName: "folder.badge.questionmark")
                    .frame(width: archiveIconWidth)
                    .accessibilityHidden(true)
            }
            Text(state.title)
        }
        .font(.caption.weight(.medium))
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

private struct PreviewDisclosureLabel: View {
    let title: String
    let progress: CGFloat
    var movement: MediaPageMovement? = nil

    var body: some View {
        HStack {
            Text(title).font(.caption.weight(.medium))
            Spacer()
            Chevron(progress: progress, movement: movement)
        }
        .foregroundStyle(MMTheme.accent)
    }

    private struct Chevron: View {
        let progress: CGFloat
        let movement: MediaPageMovement?

        var body: some View {
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.semibold))
                .rotationEffect(.degrees(180 * Double(movement?.position ?? progress)))
        }
    }
}

/// Keep the expensive season grouping outside the animation and build details only on demand.
private struct EpisodeDisclosure<Trailing: View, Detail: View>: View {
    let topBarHeight: CGFloat
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let detail: () -> Detail
    @ReduceDecorativeMotion private var reduceMotion
    @State private var movement = MediaPageMovement()
    @State private var scroll = EpisodeRevealScroll()
    @State private var expanded = false
    @State private var mounted = false

    var body: some View {
        // Only the chevron and the reveal layout observe the display link.
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: toggle) {
                    PreviewDisclosureLabel(title: expanded ? "收起剧集详情" : "查看剧集详情",
                                           progress: expanded ? 1 : 0, movement: movement)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background { MaterialScrollMarker(anchor: scroll.anchor) }
                trailing()
            }
            if mounted {
                Reveal(movement: movement, expanded: expanded) {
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

    private struct Reveal<Content: View>: View {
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
}

private struct MediaGroupCardRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let planID: String
    let topBarHeight: CGFloat
    @ReduceDecorativeMotion private var reduceMotion
    @State private var seasonMotion = PageMotion()
    let group: PlanGroup
    let actions: [PlanAction]
    let archivePreview: LibraryDestination.CardPreview
    let moviePreview: PreviewVersions.MoviePreview?
    let sourceSummary: PreviewWorkspaceScope.CardInfo?
    let complement: Bool
    let managesVersions: Bool
    let selectedVersionFiles: Set<String>
    let versionOptions: [PreviewWorkspaceScope.VersionOption]
    let isManualMode: Bool
    let reviewSource: () -> ManualMatchSource
    private var selectionName: String { group.title.isEmpty ? group.folderName : group.title }
    let isBatchSelected: Bool
    let onToggleBatchManual: () -> Void
    let onToggleGroup: (Bool) -> Void
    let onRematch: (Int?) -> Void
    let onReviewEpisode: (PlanAction) -> Void
    let onParkRetention: () -> Void
    let onOpenDetail: () -> Void

    @State private var expanded = false
    @State private var showArchivePaths = false
    @State private var selectedSeason: Int?
    @State private var previewVersionBySeason: [Int: PreviewVersions.Version.ID] = [:]
    @State private var previewMovieVersion: PreviewVersions.Version.ID?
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
        let hasMultiVersion = sourceSummary?.multipleVersions ?? (buckets.contains(where: \.hasMultiVersion) || (moviePreview?.versions.count ?? 0) > 1
            || (group.kind == "collection" && PreviewVersions.collectionInfo(actions, folder: group.folderName).multipleVersions))
        let previewFileCount = moviePreview?.files.count ?? (group.kind == "tv"
            ? buckets.reduce(0) { $0 + $1.items.count } : PreviewVersions.videoActions(actions).count)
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
                                let recText = "已识别 \(count) 季 \(uniqueEpisodeCount) 集" + (pending > 0 ? " · \(pending) 待确认" : "")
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

                            WorkMetadataRow(spacing: 10) {
                                if !managesVersions {
                                    HStack(spacing: 4) {
                                        Image(systemName: "film")
                                            .font(.caption2)
                                        Text("\(previewFileCount)")
                                            .font(.caption.monospacedDigit())
                                    }
                                    .foregroundStyle(.secondary)
                                }

                                WorkRecognitionBadges(confidence: group.confidence, multipleVersions: hasMultiVersion)
                            }

                            if let badge = group.filmPolicyBadge {
                                Text(badge).font(.caption2).foregroundStyle(MMTheme.accent)
                            }

                            if actions.contains(where: { $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate }) {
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
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                VStack(alignment: .trailing, spacing: 6) {
                    if isManualMode {
                        SelectionButton(selected: isBatchSelected, name: selectionName, action: onToggleBatchManual)

                        if group.kind == "unmatched" {
                            ConfirmedButton("移入保留区", message: "将「\(selectionName)」对应的源文件移动到当前云盘的保留区。可在设置中还原。", action: onParkRetention)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .buttonStyle(.borderless)
                        }
                    } else if !managesVersions {
                        let execs = actions.filter { PlanSelection.executable($0) }
                        if !execs.isEmpty {
                            let allOn = execs.contains(where: \.selected)
                            SelectionButton(selected: allOn, name: selectionName) { onToggleGroup(!allOn) }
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
                        if let status = archivePreview.status {
                            Text(status)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                if group.kind == "tv" && !isManualMode {
                    EpisodeDisclosure(topBarHeight: topBarHeight) {
                        if let season = buckets.first(where: { $0.season == selectedSeason }) ?? buckets.first {
                            let versions = selectedPreviewVersions(season.versions)
                            if let current = versions.first(where: { $0.id == previewVersionBySeason[season.season] }) ?? versions.first {
                                versionSelector(versions, comparedTo: season.versions, current: current, isEpisode: true) {
                                    previewVersionBySeason[season.season] = $0
                                }
                                .frame(maxWidth: 180, alignment: .trailing)
                            }
                        }
                    } detail: {
                        expandedDetailContent(buckets: buckets)
                    }
                } else {
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { expanded.toggle() }
                    } label: {
                        PreviewDisclosureLabel(title: detailToggleTitle, progress: expanded ? 1 : 0)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if expanded {
                        expandedDetailContent(buckets: buckets)
                            .padding(.top, 2)
                            .padding(.bottom, 12)
                            .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -6)))
                    }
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
        let episodeFileActions = isManualMode || (buckets.isEmpty && moviePreview?.files.isEmpty != false)
            ? (buckets.isEmpty ? ungroupedFiles : buckets.flatMap(\.items)) : []
        VStack(alignment: .leading, spacing: 10) {
            if isManualMode {
                ForEach(group.manualReviewReasons.dropFirst(), id: \.self) { reason in
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ManualMatchSourceView(source: reviewSource(), candidate: group.reviewCandidate)
                ForEach(episodeFileActions.filter { $0.op == "unmatched" && $0.blocked != nil && VarietyTag.needsEpisodeReview($0.oldName) }) { action in
                    Button { onReviewEpisode(action) } label: {
                        Label("核对季集 · \(action.oldName)", systemImage: "number")
                            .font(.caption.weight(.medium))
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.borderless)
                }
            }
            if let currentSeason = activeSeason {
                seasonSelector(buckets, current: currentSeason)

                if buckets.count > 1 {
                    InlineSegmentedPager(pages: buckets.map(\.season),
                        selection: Binding(get: { currentSeason.season }, set: { selectedSeason = $0 }),
                        initialHeight: 160, motion: seasonMotion) { season in
                        if let bucket = buckets.first(where: { $0.season == season }) {
                            seasonFileRows(bucket)
                        }
                    }
                } else {
                    seasonFileRows(currentSeason)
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
        if !season.inlineVariety && season.pendingCount == 0 {
            let versions = selectedPreviewVersions(season.versions)
            let version = versions.first { $0.id == previewVersionBySeason[season.season] } ?? versions.first
            previewFileRows(version?.items ?? season.items.map { PreviewVersions.File(action: $0, releaseDirectory: group.folderName) })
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

    @ViewBuilder
    private func seasonSelector(_ buckets: [SeasonBucket], current: SeasonBucket) -> some View {
        if buckets.count > 1 {
            let seasons = buckets.map(\.season)
            let titles = Dictionary(uniqueKeysWithValues: buckets.map { ($0.season, "\($0.label) (\($0.uniqueEpisodes))") })
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    NativeSegments(label: "选择季",
                        selection: Binding(get: { current.season }, set: { selectedSeason = $0 }),
                        values: seasons, preselectOnMount: true, scrollable: true) { titles[$0] ?? "" }
                        .background {
                            // UIKit draws all titles. Only supply scroll targets for the surrounding strip.
                            HStack(spacing: 0) {
                                ForEach(seasons, id: \.self) { season in
                                    Color.clear.id(season)
                                }
                            }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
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
        let versions = selectedPreviewVersions(preview.versions)
        let current = versions.first { $0.id == previewMovieVersion } ?? versions.first
        if let current {
            versionSelector(versions, comparedTo: preview.versions, current: current, isEpisode: false) { previewMovieVersion = $0 }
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

    private func selectedPreviewVersions(_ versions: [PreviewVersions.Version]) -> [PreviewVersions.Version] {
        return versions.filter { version in version.items.contains { selectedVersionFiles.contains($0.fileId) } }
    }

    private func versionSelector(
        _ versions: [PreviewVersions.Version],
        comparedTo allVersions: [PreviewVersions.Version],
        current: PreviewVersions.Version,
        isEpisode: Bool,
        onSelect: @escaping (PreviewVersions.Version.ID) -> Void
    ) -> some View {
        let labels = VersionDisplayLabels(allVersions.map(\.label))
        let rows = versions.map { version in
            let files = Set(version.items.map(\.fileId))
            let size = versionOptions.first(where: { $0.videoIDs == files })?.sizeLabel ?? "大小未知"
            let count = isEpisode && version.partCount == files.count ? "\(version.partCount) 集" : "\(files.count) 个文件"
            return PreviewVersionSelector.Row(id: version.id, title: "\(labels.differences(version.label)) · \(count) · \(size)")
        }
        return PreviewVersionSelector(rows: rows, current: current, label: labels.differences(current.label)) { id in
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.18)) { onSelect(id) }
        }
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
    }

    private func previewFileRows(_ items: [PreviewVersions.File]) -> some View {
        previewList(items, label: previewFileLabel)
    }

    @ViewBuilder
    private func previewList<Item: Identifiable, Row: View>(_ items: [Item],
                                                             @ViewBuilder label: @escaping (Item) -> Row) -> some View {
        let content = LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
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

private struct PreviewVersionSelector: View {
    struct Row: Identifiable {
        let id: PreviewVersions.Version.ID
        let title: String
    }

    @Environment(\.colorScheme) private var colorScheme
    let rows: [Row]
    let current: PreviewVersions.Version
    let label: String
    let onSelect: (PreviewVersions.Version.ID) -> Void

    private var currentTitle: String { rows.first(where: { $0.id == current.id })?.title ?? label }

    var body: some View {
        if rows.count > 1 {
            Menu {
                Picker("预览版本", selection: Binding(
                    get: { current.id },
                    set: { id in
                        guard id != current.id else { return }
                        AppHaptics.selectionChanged()
                        onSelect(id)
                    }
                )) {
                    ForEach(rows) { row in
                        Text(row.title).tag(row.id)
                    }
                }
            } label: {
                versionLabel(hasMenu: true)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("预览版本")
            .accessibilityValue(currentTitle)
            .accessibilityHint("只切换已选版本的预览")
        } else {
            versionLabel(hasMenu: false).accessibilityLabel(currentTitle)
        }
    }

    private func versionLabel(hasMenu: Bool) -> some View {
        let tint = WorkBadge.versionTint(colorScheme)
        return HStack(spacing: 4) {
            Text(label).lineLimit(1).minimumScaleFactor(0.78).contentTransition(.opacity)
            if hasMenu { Image(systemName: "chevron.down").accessibilityHidden(true) }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(tint.opacity(0.14), in: Capsule())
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
