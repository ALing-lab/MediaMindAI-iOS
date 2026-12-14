import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import Observation

/// 全局后台非阻塞扫描管理器：扫描期间不锁屏、不阻塞切页或浏览其他目录，顶部轻量浮条实时展示进度与取消入口。
@Observable
@MainActor
public final class BackgroundScanManager {
    public static let shared = BackgroundScanManager()

    public var isScanning = false
    public var progressText = ""
    public var finishedSummary: String? = nil
    public var errorMessage: String? = nil
    private var scanTask: Task<Void, Never>? = nil
    private var scanEpoch: Int = 0
    public private(set) var policyOptions: [ScanPolicyOption] = []
    private var policyRequest: (DriveAccount, [PlanRoot])?
    public func choosePolicy(_ id: String) {
        guard let request = policyRequest else { return }
        policyOptions = []; policyRequest = nil
        startScan(account: request.0, roots: request.1, policyChoice: id)
    }
    public func dismissPolicyOptions() { policyOptions = [] }
    public func cancelPolicyChoice() { policyOptions = []; policyRequest = nil }


    private init() {}

    public func startScan(account: DriveAccount, roots: [PlanRoot], policyChoice: String? = nil) {
        guard !isScanning else { return }
        cancelPolicyChoice()
        scanEpoch += 1
        let epoch = scanEpoch
        isScanning = true
        finishedSummary = nil
        errorMessage = nil
        progressText = "正在连接网盘…"
        scanTask?.cancel()
        scanTask = Task {
            do {
                let drive = try AccountStore.shared.buildDrive(for: account)
                let plan = try await ScanPlanUpdater.scan(roots: roots, drive: drive, policyChoice: policyChoice) { msg, count in
                    Task { @MainActor in
                        guard BackgroundScanManager.shared.scanEpoch == epoch else { return }
                        BackgroundScanManager.shared.progressText = "\(msg)（已发现 \(count) 个视频）"
                    }
                }
                guard !Task.isCancelled, self.scanEpoch == epoch else { return }
                isScanning = false
                scanTask = nil
                let matchedCount = plan.groups.filter { $0.kind != "unmatched" }.count
                let unmatchedCount = plan.groups.filter { $0.kind == "unmatched" }.count
                if unmatchedCount > 0 {
                    finishedSummary = "扫描完成：已识别 \(matchedCount) 组，待确认 \(unmatchedCount) 组"
                } else {
                    finishedSummary = "扫描完成：已识别 \(matchedCount) 组作品"
                }
                if let update = plan.flags.last(where: { $0.hasPrefix("扫描更新：") }) { finishedSummary = update }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(4))
                    guard BackgroundScanManager.shared.scanEpoch == epoch else { return }
                    BackgroundScanManager.shared.finishedSummary = nil
                }
            } catch let conflict as ScanPolicyConflict {
                guard self.scanEpoch == epoch else { return }
                isScanning = false; scanTask = nil
                policyRequest = (account, roots); policyOptions = conflict.options
            } catch is CancellationError {
                guard self.scanEpoch == epoch else { return }
                isScanning = false
                scanTask = nil
                progressText = ""
            } catch {
                guard self.scanEpoch == epoch else { return }
                isScanning = false
                scanTask = nil
                errorMessage = "扫描失败：\(error.localizedDescription)"
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(6))
                    guard BackgroundScanManager.shared.scanEpoch == epoch else { return }
                    BackgroundScanManager.shared.errorMessage = nil
                }
            }
        }
    }

    public func cancel() {
        scanEpoch += 1
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        progressText = ""
    }

    public func dismissBanner() {
        finishedSummary = nil
        errorMessage = nil
    }
}

/// 收藏的云盘目录模型（持久化至 UserDefaults）。
struct FavoriteCloudFolder: Identifiable, Codable, Hashable {
    var id: String { "\(accountId)|\(folderId)" }
    let accountId: String
    let provider: ProviderKind
    let accountLabel: String
    let folderId: String
    let folderName: String
    let pathLabel: String
}

private enum CloudFavoritesStore {
    private static let key = "cloud_favorite_folders_v1"

    static func load() -> [FavoriteCloudFolder] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([FavoriteCloudFolder].self, from: data) else {
            return []
        }
        return list
    }

    static func save(_ list: [FavoriteCloudFolder]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

struct ArchiveDirectorySelection {
    let sourceId: String?
    let choose: (ArchiveTargetDirectory) -> Void

    func allows(_ target: ArchiveTargetDirectory) -> Bool {
        target.folderId != sourceId && !target.isInDuplicateRetentionZone
    }
}

struct CloudDirectoryRequest {
    let account: DriveAccount
    let favorite: FavoriteCloudFolder?
    var archiveSelection: ArchiveDirectorySelection? = nil
    let onFavoritesChanged: () -> Void
}

private struct OpenCloudDirectoryKey: EnvironmentKey {
    static let defaultValue: ((CloudDirectoryRequest) -> Void)? = nil
}

extension EnvironmentValues {
    var openCloudDirectory: ((CloudDirectoryRequest) -> Void)? {
        get { self[OpenCloudDirectoryKey.self] }
        set { self[OpenCloudDirectoryKey.self] = newValue }
    }
}

/// 归档选择和宽屏目录的独立覆盖层。
struct CloudDirectoryCover: ViewModifier {
    @Binding var request: CloudDirectoryRequest?
    @State private var rootSwipe = CloudRootSwipe()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let covered = request != nil && !reduceMotion
        let drag = rootSwipe.offset
        ZStack {
            content
                .environment(\.openCloudDirectory, { self.request = $0 })
                .visualEffect { effect, proxy in
                    effect.offset(x: covered ? -max(0, proxy.size.width - drag) / 3 : 0)
                }
                .allowsHitTesting(request == nil)
                .accessibilityHidden(request != nil)
            if let request {
                CloudFolderNavigation(request: request, rootSwipe: $rootSwipe) { self.request = nil }
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
                    .zIndex(1)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.32), value: request != nil)
        .onChange(of: request != nil) { _, presented in
            if !presented { rootSwipe = CloudRootSwipe() }
        }
    }
}

private struct CloudFolderLocation: Hashable {
    let id: String
    let name: String
    var favorite: FavoriteCloudFolder? = nil
}

/// 手机和宽屏布局共用同一组目录页面。路径包含根目录，
/// 从收藏直达子目录时可以先退回账号根目录。
struct CloudFolderRoute: Hashable {
    private final class Session {
        let request: CloudDirectoryRequest
        var preloaded: [String: [CloudEntry]] = [:]

        init(_ request: CloudDirectoryRequest) { self.request = request }
    }

    private let session: Session
    private let trail: ArraySlice<CloudFolderLocation>

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session === rhs.session && lhs.trail == rhs.trail
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(session))
        hasher.combine(trail.last)
    }

    private static func routes(_ trail: [CloudFolderLocation], in session: Session) -> [Self] {
        trail.indices.map { Self(session: session, trail: trail[...$0]) }
    }

    static func initial(_ request: CloudDirectoryRequest) -> [Self] {
        let account = request.account
        var trail = [CloudFolderLocation(id: account.provider.rootId, name: account.label)]
        if let fav = request.favorite, fav.folderId != account.provider.rootId {
            trail.append(.init(id: fav.folderId, name: fav.folderName, favorite: fav))
        }
        return routes(trail, in: Session(request))
    }

    @MainActor
    func page(close: @escaping () -> Void, navigate: @escaping ([Self]) -> Void) -> some View {
        let request = session.request
        return CloudDirectoryBrowserView(account: request.account, pathStack: Array(trail),
            archiveSelection: request.archiveSelection, close: close,
            onFavoritesChanged: request.onFavoritesChanged,
            browse: { navigate(Self.routes($0, in: session)) },
            takePreloaded: { session.preloaded.removeValue(forKey: $0) },
            openResolved: { route in
                guard let root = trail.first, let target = route.path.last else { return }
                session.preloaded[target.id] = route.entries
                let children = route.path.dropFirst().map { CloudFolderLocation(id: $0.id, name: $0.name) }
                navigate(Self.routes([root] + children, in: session))
            })
    }
}

/// Lock direction once so a vertical scroll cannot become a back gesture midway.
struct CloudRootSwipe {
    private(set) var horizontal: Bool?
    private(set) var offset: CGFloat = 0
    private var direction = DirectorySwipeDirection()

    mutating func update(_ translation: CGSize, width: CGFloat) {
        if horizontal == nil {
            horizontal = translation.width > abs(translation.height) * 1.4
        }
        guard horizontal == true else { return }
        offset = min(width, max(0, translation.width))
        direction.track(offset)
    }

    func shouldClose(translation: CGSize, projectedX: CGFloat, width: CGFloat) -> Bool {
        let distance = translation.width
        var finalDirection = direction
        finalDirection.track(distance)
        guard horizontal == true, !finalDirection.returningToOrigin, width > 0, distance >= 32,
              distance > abs(translation.height) * 1.2 else { return false }
        // A short flick can finish the gesture. Pulling back towards the origin cancels it.
        return projectedX >= min(width / 3, 180)
    }
}

struct CloudFolderNavigation: View {
    let request: CloudDirectoryRequest
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var root: CloudFolderRoute
    @State private var path: [CloudFolderRoute]
    @State private var viewportWidth: CGFloat = 0
    @GestureState private var draggingRoot = false
    @Binding private var rootSwipe: CloudRootSwipe

    private var canSwipeBack: Bool { path.isEmpty && request.archiveSelection == nil }

    private var rootBackGesture: some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .global)
            .updating($draggingRoot) { _, active, _ in active = true }
            .onChanged { drag in
                guard canSwipeBack, rootSwipe.horizontal != false else { return }
                rootSwipe.update(drag.translation, width: viewportWidth)
            }
            .onEnded { drag in
                if canSwipeBack, rootSwipe.shouldClose(translation: drag.translation,
                    projectedX: drag.predictedEndTranslation.width, width: viewportWidth) {
                    // 退出转场会移动整屏，同时归零拖动位移，避免多滑一段。
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) {
                        rootSwipe = CloudRootSwipe()
                        close()
                    }
                } else {
                    resetRootSwipe()
                }
            }
    }

    private func resetRootSwipe() {
        guard rootSwipe.horizontal != nil else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
            rootSwipe = CloudRootSwipe()
        }
    }

    init(request: CloudDirectoryRequest, rootSwipe: Binding<CloudRootSwipe> = .constant(CloudRootSwipe()),
         close: @escaping () -> Void) {
        self.request = request
        _rootSwipe = rootSwipe
        self.close = close
        let routes = CloudFolderRoute.initial(request)
        _root = State(initialValue: routes[0])
        _path = State(initialValue: Array(routes.dropFirst()))
    }

    var body: some View {
        NavigationStack(path: $path) {
            page(root)
                .simultaneousGesture(rootBackGesture, including: canSwipeBack ? .all : .subviews)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: close) {
                            Image(systemName: "chevron.left")
                                .foregroundStyle(Color(uiColor: .label))
                        }
                            .accessibilityLabel(request.archiveSelection == nil ? "返回文件来源" : "返回整理策略")
                    }
                }
                .navigationDestination(for: CloudFolderRoute.self, destination: page)
        }
        .tint(Color(uiColor: .label))
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
        .offset(x: canSwipeBack && !reduceMotion ? rootSwipe.offset : 0)
        .onChange(of: draggingRoot) { _, active in
            // GestureState also resets on interruptions that never deliver onEnded.
            if !active { resetRootSwipe() }
        }
    }

    private func page(_ route: CloudFolderRoute) -> some View {
        route.page(close: close) { next in
            guard (path.last ?? root) == route else { return }
            withAnimation(reduceMotion ? nil : .default) { path = Array(next.dropFirst()) }
        }
    }
}

private struct CloudAccountAction {
    let title: String
    let symbol: String
    let destructive: Bool
    let perform: @MainActor () -> Void

    init(_ title: String, _ symbol: String, destructive: Bool = false, perform: @escaping @MainActor () -> Void) {
        self.title = title
        self.symbol = symbol
        self.destructive = destructive
        self.perform = perform
    }
}

private struct CloudAccountMenuButton: UIViewRepresentable {
    let actions: [CloudAccountAction]

    final class MenuButton: UIButton {
        var actions: [CloudAccountAction] = []

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                             animator: UIContextMenuInteractionAnimating?) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            AppHaptics.navigationRowOpened()
        }
    }

    func makeUIView(context: Context) -> MenuButton {
        let button = MenuButton(type: .system)
        button.accessibilityLabel = "更多账号操作"
        button.tintColor = .secondaryLabel
        button.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        button.imageView?.transform = CGAffineTransform(rotationAngle: .pi / 2)
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        let items = UIDeferredMenuElement.uncached { [weak button] complete in
            let elements: [UIMenuElement] = (button?.actions ?? []).map { item in
                let action = UIAction(title: item.title, image: UIImage(systemName: item.symbol),
                                      attributes: item.destructive ? .destructive : []) { _ in item.perform() }
                if item.destructive { return UIMenu(options: .displayInline, children: [action]) }
                return action
            }
            complete(elements)
        }
        button.menu = UIMenu(children: [items])
        return button
    }

    func updateUIView(_ button: MenuButton, context: Context) {
        button.actions = actions
    }
}

struct CloudHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("使用说明") {
                    Label("点击「添加文件来源」可接入 123 云盘、光鸭云盘或 WebDAV / OpenList。", systemImage: "plus.square")
                    Label("点击已连接的网盘卡片即可浏览目录，勾选影视文件夹后开始识别与整理。", systemImage: "folder")
                    Label("在目录浏览页右上角点击星标，可将常用目录加入「我的收藏」一键直达。", systemImage: "star")
                    Label("点击网盘卡片右侧「⋮」可重命名、检测连接、重新登录或删除账号。", systemImage: "ellipsis.circle")
                }
            }
            .softTopScrollEdge()
            .navigationTitle("帮助")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// 全新「文件来源」页（参考文件来源卡片 Hub 风格）：
/// - 顶部「我的设备 / 我的收藏」下划线切换 + 右上角「帮助」
/// - 已登录网盘以独立圆角卡片展示，点击直接浏览目录并扫描，右侧 ⋮ 菜单支持重新登录、检测连接、删除账号
/// - 底部「+ 添加文件来源」直接呼出原生登录页（123 / 光鸭 / WebDAV）
struct CloudTabView: View {
    private let openDirectory: (CloudDirectoryRequest) -> Void

    init(openDirectory: @escaping (CloudDirectoryRequest) -> Void) {
        self.openDirectory = openDirectory
    }

    private enum SourceTab: Int {
        case devices = 0
        case favorites = 1
    }

    @State private var store = AccountStore.shared
    @State private var activeTab: SourceTab = .devices
    @State private var favorites: [FavoriteCloudFolder] = CloudFavoritesStore.load()
    @State private var showAddAccount = false
    @State private var reloginTarget: DriveAccount? = nil
    @State private var deleteTarget: DriveAccount? = nil
    @State private var renameTarget: DriveAccount? = nil
    @State private var renameDraft: String = "" 
    @State private var pingStatusByAccount: [String: String] = [:]
    @State private var pingingAccountId: String? = nil

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground).ignoresSafeArea()

            // 顶部柔和渐变光晕
            LinearGradient(
                colors: [
                    MMTheme.accent.opacity(0.22),
                    MMTheme.accent.opacity(0.06),
                    Color.clear
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 170)
            .ignoresSafeArea(edges: [.top, .horizontal])

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 「我的设备 / 我的收藏」下划线分段标签
                    HStack(spacing: 24) {
                        tabHeaderButton(title: "我的设备", tab: .devices)
                        tabHeaderButton(title: "我的收藏", tab: .favorites)
                        Spacer()
                    }

                    if activeTab == .devices {
                        devicesSection
                    } else {
                        favoritesSection
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
        }
        .softTopScrollEdge()
        .sensoryFeedback(.impact(weight: .light, intensity: 0.55), trigger: showAddAccount) { _, opened in
            opened && AppSettings.shared.hapticsEnabled
        }
        .sheet(isPresented: $showAddAccount) {
            AddAccountSheet()
        }
        .sheet(item: $reloginTarget) { acct in
            NavigationStack {
                Group {
                    switch acct.provider {
                    case .p123:
                        Pan123LoginView(targetAccountId: acct.id) { reloginTarget = nil }
                    case .guangya:
                        GuangyaLoginView(targetAccountId: acct.id) { reloginTarget = nil }
                    case .webdav:
                        WebDavLoginView(targetAccountId: acct.id) { reloginTarget = nil }
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { reloginTarget = nil }
                    }
                }
            }
        }
        .confirmationDialog(
            "确认删除「\(deleteTarget?.label ?? "")」？",
            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除账号", role: .destructive) {
                if let acct = deleteTarget {
                    store.remove(id: acct.id)
                    favorites.removeAll { $0.accountId == acct.id }
                    CloudFavoritesStore.save(favorites)
                    pingStatusByAccount.removeValue(forKey: acct.id)
                }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("仅移除本机保存的登录凭据，不会删除云盘中的任何文件。")
        }
        .alert(
            "自定义账号名称",
            isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
        ) {
            TextField("输入账号备注名（如：光鸭主号）", text: $renameDraft)
            Button("保存") {
                if let acct = renameTarget {
                    let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        store.rename(id: acct.id, label: trimmed)
                    }
                }
                renameTarget = nil
            }
            Button("取消", role: .cancel) {
                renameTarget = nil
            }
        } message: {
            Text("用于区分多个云盘账号，仅在本地显示。")
        }
        .onAppear {
            favorites = CloudFavoritesStore.load()
        }
    }

    private func open(account: DriveAccount, favorite: FavoriteCloudFolder?) {
        AppHaptics.navigationRowOpened()
        store.activeAccountId = account.id
        let request = CloudDirectoryRequest(account: account, favorite: favorite) {
            favorites = CloudFavoritesStore.load()
        }
        openDirectory(request)
    }

    private func tabHeaderButton(title: String, tab: SourceTab) -> some View {
        let selected = activeTab == tab
        return Button {
            guard !selected else { return }
            AppHaptics.segmentChanged()
            withAnimation(.easeInOut(duration: 0.18)) {
                activeTab = tab
            }
        } label: {
            VStack(spacing: 6) {
                Text(title)
                    .modifier(DiscreteSegmentTitle(selected: selected))
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                Capsule()
                    .fill(selected ? MMTheme.accent : Color.clear)
                    .frame(width: 22, height: 3)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 我的设备

    private var devicesSection: some View {
        VStack(spacing: 14) {
            ForEach(store.accounts) { acct in
                HStack(spacing: 14) {
                    Button {
                        open(account: acct, favorite: nil)
                    } label: {
                        HStack(spacing: 14) {
                            ProviderBadgeIcon(kind: acct.provider, size: 46)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(acct.label)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(accountSubtitle(acct))
                                    .font(.caption)
                                    .foregroundStyle(subtitleColor(for: acct))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    accountMenu(for: acct)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
            }

            // 添加文件来源卡片
            Button {
                showAddAccount = true
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "plus.square")
                        .font(.title2.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: 46, height: 32)
                    Text("添加文件来源")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 18)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func accountMenu(for account: DriveAccount) -> some View {
        let actions = [
            CloudAccountAction("重命名", "pencil") {
                renameDraft = account.label
                renameTarget = account
            },
            CloudAccountAction("检测连接", "antenna.radiowaves.left.and.right") {
                Task { await testConnection(for: account) }
            },
            CloudAccountAction("重新登录", "arrow.triangle.2.circlepath") { reloginTarget = account },
            CloudAccountAction("删除账号", "trash", destructive: true) { deleteTarget = account }
        ]
        if AppSettings.shared.hapticsEnabled {
            CloudAccountMenuButton(actions: actions)
                .frame(width: 44, height: 44)
        } else {
            AppActionMenu {
                ForEach(actions, id: \.title) { item in
                    if item.destructive { Divider() }
                    Button(role: item.destructive ? .destructive : nil, action: item.perform) {
                        Label(item.title, systemImage: item.symbol)
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多账号操作")
        }
    }

    // MARK: - 我的收藏

    private var favoritesSection: some View {
        VStack(spacing: 12) {
            let validFavs = favorites.filter { fav in
                store.accounts.contains(where: { $0.id == fav.accountId })
            }
            if validFavs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "star")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("暂无收藏目录")
                        .font(.headline)
                    Text("进入网盘目录后，点击右上角星标即可收藏常用影视目录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 44)
                .padding(.horizontal, 20)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
            } else {
                ForEach(validFavs) { fav in
                    if let acct = store.accounts.first(where: { $0.id == fav.accountId }) {
                        HStack(spacing: 12) {
                            Button {
                                open(account: acct, favorite: fav)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill")
                                        .font(.title2)
                                        .foregroundStyle(MMTheme.accent)
                                        .frame(width: 38)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(fav.folderName)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("\(acct.label) · \(fav.pathLabel)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                favorites.removeAll { $0.id == fav.id }
                                CloudFavoritesStore.save(favorites)
                            } label: {
                                Image(systemName: "star.fill")
                                    .foregroundStyle(MMTheme.accent)
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .background(
                            Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                    }
                }
            }
        }
    }

    private func accountSubtitle(_ acct: DriveAccount) -> String {
        if pingingAccountId == acct.id { return "正在检测连接…" }
        if let custom = pingStatusByAccount[acct.id] { return custom }
        if acct.provider == .webdav, let url = acct.extra["baseUrl"] ?? acct.extra["url"], !url.isEmpty {
            return "已连接 · \(url)"
        }
        return "已连接"
    }

    private func subtitleColor(for acct: DriveAccount) -> Color {
        if let status = pingStatusByAccount[acct.id], status.contains("失败") || status.contains("失效") {
            return MMTheme.redErr
        }
        return .secondary
    }

    private func testConnection(for acct: DriveAccount) async {
        pingingAccountId = acct.id
        defer { if pingingAccountId == acct.id { pingingAccountId = nil } }
        do {
            let drive = try store.buildDrive(for: acct)
            let ok = await drive.ping()
            pingStatusByAccount[acct.id] = ok ? "已连接 · 探测正常" : "连接失败，请尝试重新登录"
        } catch {
            pingStatusByAccount[acct.id] = "连接失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 网盘目录浏览与扫描页（推入二级页）

/// Only the half of the transition nearest this title can make it visible.
private struct ScanTitleVisibility: AnimatableModifier {
    var phase: Double

    var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }

    func body(content: Content) -> some View {
        let alpha = min(1, max(0, 2 * phase - 1))
        return content.opacity(alpha).animation(nil, value: alpha)
    }
}

/// Scan titles share a baseline; archive picker captions use adjacent rows.
private struct DirectoryCaptionRoll: Layout {
    var progress: CGFloat
    let isScan: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private var fraction: CGFloat { min(1, max(0, progress)) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let captionProposal = ProposedViewSize(width: proposal.width, height: nil)
        let idle = subviews[0].sizeThatFits(captionProposal)
        let selected = subviews[1].sizeThatFits(captionProposal)
        let width = isScan ? idle.width + (selected.width - idle.width) * fraction : max(idle.width, selected.width)
        return CGSize(width: width, height: max(idle.height, selected.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let travel = isScan ? 0 : bounds.height
        let captionProposal = ProposedViewSize(width: isScan ? proposal.width : bounds.width, height: nil)
        for (index, caption) in subviews.enumerated() {
            let centerY = bounds.midY + (CGFloat(index) - fraction) * travel
            caption.place(at: CGPoint(x: bounds.minX, y: centerY), anchor: .leading, proposal: captionProposal)
        }
    }
}

struct DirectoryListMotion {
    static func shouldRefresh(translation: CGPoint, overscroll: CGFloat) -> Bool {
        overscroll >= 50 && translation.y > 50 && translation.y > abs(translation.x)
    }

    // 在系统判定横滑之前，只让子目录先走一小段。纵滑、左滑一旦锁定就不再改向。
    private var rightward: Bool?
    var rejected: Bool { rightward == false }
    mutating func leadingOffset(_ delta: CGPoint, scale: CGFloat) -> CGFloat {
        if rightward == nil {
            guard max(abs(delta.x), abs(delta.y)) >= 4 else { return 0 }
            rightward = delta.x > abs(delta.y) * 1.4
        }
        guard rightward == true else { return 0 }
        let points = min(12, max(0, delta.x - 3))
        let pixels = max(1, scale)
        return (points * pixels).rounded() / pixels
    }
}

/// 只观察 List 自己的滚动手势，不在列表上再装一个会参与横滑竞争的 DragGesture。
/// 放在首行（或空目录提示）内，随该行离开窗口时解除监听。
private struct QuietDirectoryRefresh: UIViewRepresentable {
    let refresh: () -> Void

    func makeUIView(context: Context) -> Marker { Marker() }
    func updateUIView(_ marker: Marker, context: Context) { marker.refresh = refresh }
    static func dismantleUIView(_ marker: Marker, coordinator: ()) { marker.detach() }

    final class Marker: UIView {
        var refresh: (() -> Void)?
        private weak var list: UIScrollView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    list = scroll
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(released(_:)))
                    break
                }
                ancestor = view.superview
            }
        }

        func detach() {
            list?.panGestureRecognizer.removeTarget(self, action: #selector(released(_:)))
            list = nil
        }

        @objc private func released(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .ended, let list, window != nil,
                  DirectoryListMotion.shouldRefresh(translation: pan.translation(in: list),
                      overscroll: -list.contentOffset.y - list.adjustedContentInset.top) else { return }
            refresh?()
        }
    }
}

/// 子目录优先使用系统交互式返回。系统没有接手的列表横滑只在松手时退一级。
private struct DirectoryListBackSwipe: UIViewControllerRepresentable {
    let goUp: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.goUp = goUp
        controller.reduceMotion = context.environment.accessibilityReduceMotion
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.detach()
    }

    // 复用原有后备手势读取起步位移，不提前认领触摸，也不修改系统返回手势。
    final class ListPan: UIPanGestureRecognizer {
        var followsFinger = false
        private var motion = DirectoryListMotion()
        private var start: CGPoint?
        private var offset: CGFloat = 0
        private var scale: CGFloat = 1
        private static let animationKey = "MediaMind.directoryLead"

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            guard followsFinger, touches.count == 1, let touch = touches.first,
                  let surface = view, touch.location(in: surface).x > surface.safeAreaInsets.left + 24
            else { return }
            scale = surface.traitCollection.displayScale
            start = touch.location(in: nil)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesMoved(touches, with: event)
            guard let start, let point = touches.first?.location(in: nil),
                  state == .possible || state == .began || state == .changed else { return }
            let delta = CGPoint(x: point.x - start.x, y: point.y - start.y)
            let next = motion.leadingOffset(delta, scale: scale)
            if motion.rejected { self.start = nil }
            guard next != offset, let layer = view?.layer else { return }
            if offset == 0 { layer.removeAnimation(forKey: Self.animationKey) }
            move(layer, to: next)
        }

        // 拖动期间只提交实际变化的像素，不逐帧创建动画，也不覆盖 UIKit 自己的变换。
        private func move(_ layer: CALayer, to next: CGFloat, settling: Bool = false) {
            let previous = layer.sublayerTransform
            guard CATransform3DEqualToTransform(previous, CATransform3DMakeTranslation(offset, 0, 0)) else {
                offset = 0
                start = nil
                return
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayerTransform = CATransform3DMakeTranslation(next, 0, 0)
            CATransaction.commit()
            offset = next
            if settling {
                let animation = CABasicAnimation(keyPath: "sublayerTransform")
                animation.fromValue = NSValue(caTransform3D: previous)
                animation.duration = 0.10
                layer.add(animation, forKey: Self.animationKey)
            }
        }

        @objc func handOff() {
            start = nil
            guard offset > 0, let layer = view?.layer else { return }
            move(layer, to: 0, settling: true)
        }

        override func reset() {
            handOff()
            motion = DirectoryListMotion()
            super.reset()
        }

        func clearOffset() {
            start = nil
            guard let layer = view?.layer else { return }
            if offset > 0 { move(layer, to: 0) }
            layer.removeAnimation(forKey: Self.animationKey)
        }
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var goUp: (() -> Void)?
        var reduceMotion = false {
            didSet {
                guard oldValue != reduceMotion else { return }
                pan?.followsFinger = !reduceMotion
                if reduceMotion { pan?.clearOffset() }
            }
        }
        private var direction = DirectorySwipeDirection()
        private var pan: ListPan?
        private weak var contentPop: UIGestureRecognizer?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard pan == nil, let nav = navigationController else { return }
            let gesture = ListPan(target: self, action: #selector(drag(_:)))
            gesture.followsFinger = !reduceMotion
            gesture.maximumNumberOfTouches = 1
            gesture.delegate = self
            nav.view.addGestureRecognizer(gesture)
            if let edge = nav.interactivePopGestureRecognizer { gesture.require(toFail: edge) }
            if #available(iOS 26.0, *), let content = nav.interactiveContentPopGestureRecognizer {
                gesture.require(toFail: content)
                content.addTarget(gesture, action: #selector(ListPan.handOff))
                contentPop = content
            }
            pan = gesture
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            detach()
        }

        func detach() {
            if let pan {
                contentPop?.removeTarget(pan, action: #selector(ListPan.handOff))
                pan.clearOffset()
                pan.view?.removeGestureRecognizer(pan)
            }
            contentPop = nil
            pan = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            view.window != nil && navigationController?.transitionCoordinator == nil
                && view.bounds.contains(touch.location(in: view))
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan, let nav = navigationController, nav.transitionCoordinator == nil else { return false }
            return TabPageMotion.beginsBackSwipe(velocity: pan.velocity(in: nav.view), directoryEdge: false)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other.isVerticalListPan(inside: gestureRecognizer.view)
        }

        @objc private func drag(_ pan: UIPanGestureRecognizer) {
            if pan.state == .began { direction = DirectorySwipeDirection() }
            let distance = pan.translation(in: pan.view).x
            direction.track(distance)
            guard pan.state == .ended, !direction.returningToOrigin,
                  navigationController?.transitionCoordinator == nil,
                  TabPageMotion.shouldReturn(distance: distance, speed: pan.velocity(in: pan.view).x,
                                             width: view.bounds.width) else { return }
            goUp?()
        }
    }
}

private struct CloudDirectoryBrowserView: View {
    let account: DriveAccount
    let pathStack: [CloudFolderLocation]
    let archiveSelection: ArchiveDirectorySelection?
    let close: () -> Void
    let onFavoritesChanged: () -> Void
    let browse: ([CloudFolderLocation]) -> Void
    let takePreloaded: (String) -> [CloudEntry]?
    let openResolved: (ArchiveFolderRoute) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var rowAnimation: Animation? { reduceMotion ? nil : .smooth(duration: 0.26) }

    @State private var store = AccountStore.shared
    @State private var entries: [CloudEntry] = []
    @State private var visibleEntries: [CloudEntry] = []
    @State private var selectedIds: Set<String> = []
    @State private var lastNonemptySelectionCount = 1
    @State private var loading = true
    @State private var errorMsg: String?
    @State private var loadEpoch = 0
    @State private var favorites: [FavoriteCloudFolder] = CloudFavoritesStore.load()
    @State private var settings = AppSettings.shared
    @State private var archivePrompt: ArchivePrompt?
    @State private var archiveChoices: [ArchiveTargetDirectory] = []
    @State private var checkingFavorite = false
    @State private var favoriteCheck: Task<Void, Never>?
    @Environment(\.colorScheme) private var colorScheme
    @State private var archiveOpenRequest: ArchiveTargetDirectory?
    private var initialFavorite: FavoriteCloudFolder? { pathStack.dropFirst().first?.favorite }
    private var usesFavoriteShortcut: Bool { initialFavorite != nil }

    private enum ArchivePrompt {
        case set(ArchiveTargetDirectory)
        case clear(ArchiveTargetDirectory)
        case openFailed(String)
        case current(ArchiveTargetDirectory)
        case unavailable(String)
        case restricted

        var title: String {
            switch self {
            case .set, .current: return "设置归档目录"
            case .unavailable: return "无法设置归档目录"
            case .clear: return "清除归档目录设置"
            case .openFailed: return "无法打开归档目录"
            case .restricted: return "无法设为归档目录"
            }
        }
    }

    private var archiveTarget: ArchiveTargetDirectory? {
        settings.archiveTargets[account.id]
    }

    private var usableArchiveTarget: ArchiveTargetDirectory? {
        guard let archiveTarget, !archiveTarget.isInDuplicateRetentionZone else { return nil }
        return archiveTarget
    }

    private var isOpeningArchive: Bool { archiveOpenRequest != nil || checkingFavorite }
    private var defaultRootId: String { account.provider.rootId }

    private var currentFolder: CloudFolderLocation {
        pathStack.last ?? .init(id: defaultRootId, name: account.label)
    }

    private var currentPathLabel: String {
        let names = pathStack.map(\.name)
        return names.isEmpty ? "根目录" : names.joined(separator: " / ")
    }

    private var isCurrentFavorited: Bool {
        let cur = currentFolder
        return favorites.contains { $0.accountId == account.id && $0.folderId == cur.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if archiveSelection != nil {
                    archiveLabel(text: pickerTarget?.displayPath ?? currentPathLabel, title: "选择归档目录")
                } else {
                    archiveShortcut
                }
            }
            .padding(.horizontal, DirectoryRowLayout.sideInset)
            .padding(.vertical, 4)

            // Keep the boundary pinned below the archive shortcut, including during folder changes.
            Rectangle()
                .fill(Color(white: colorScheme == .dark ? 0.18 : 0.90))
                .frame(height: 1)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            if pathStack.count > 1 {
                breadcrumbs
            }
            if let errorMsg {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(MMTheme.redErr)
                    Text(errorMsg).font(.footnote).foregroundStyle(MMTheme.redErr)
                    Spacer()
                    Button("重试") {
                        AppHaptics.selectionChanged()
                        Task { await loadCurrent() }
                    }
                        .font(.caption.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal, 16)
            }
            directoryList
                .background {
                    if pathStack.count > 1, archiveSelection == nil {
                        DirectoryListBackSwipe {
                            withAnimation(reduceMotion ? nil : .default) {
                                browse(Array(pathStack.dropLast()))
                            }
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
        }
        .background(Color(uiColor: .systemBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            directoryActionBar
        }
        .softTopScrollEdge()
        .navigationTitle(currentFolder.name)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: usableArchiveTarget?.folderId, initial: true) { _, id in
            withAnimation(rowAnimation) {
                if archiveSelection != nil { return }
                visibleEntries = Self.visibleFoldersAndFiles(entries, hiding: id)
                if let id { selectedIds.remove(id) }
            }
        }
        .alert(archivePrompt?.title ?? "归档目录", isPresented: Binding(
            get: { archivePrompt != nil },
            set: { if !$0 { archivePrompt = nil } }
        ), presenting: archivePrompt) { prompt in
            switch prompt {
            case .set(let target):
                Button("设为归档目录") {
                    saveArchiveTarget(target)
                }
            case .clear(let target):
                Button("清除", role: .destructive) {
                    if archiveTarget == target { saveArchiveTarget(nil) }
                }
            case .current(let target):
                Button("设当前目录为归档目录") {
                    saveArchiveTarget(target)
                }
                    .disabled(target.isInDuplicateRetentionZone)
            case .openFailed, .unavailable, .restricted:
                EmptyView()
            }
            Button("取消", role: .cancel) {}
        } message: { prompt in
            switch prompt {
            case .set(let target):
                Text("此后「\(account.label)」的新计划将归档到 \(target.displayPath)。")
            case .clear(let target):
                Text("「\(account.label)」的新计划将不再归档到 \(target.displayPath)。")
            case .current(let target):
                Text(target.isInDuplicateRetentionZone ? ArchiveTargetDirectory.duplicateRetentionRestriction : "请先选择一个目标文件夹，或者")
            case .openFailed(let message), .unavailable(let message):
                Text(message)
            case .restricted:
                Text(ArchiveTargetDirectory.duplicateRetentionRestriction)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if archiveSelection == nil {
                    Button {
                        toggleFavoriteCurrent()
                    } label: {
                        Image(systemName: isCurrentFavorited ? "star.fill" : "star")
                            .foregroundStyle(isCurrentFavorited ? MMTheme.accent : .primary)
                    }
                    .accessibilityLabel(isCurrentFavorited ? "取消收藏当前目录" : "收藏当前目录")
                }
                Button {
                    Task { await loadCurrent() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(MMTheme.accent)
                }
                .accessibilityLabel("刷新当前目录")
                .disabled(isOpeningArchive)

            }
        }
        .task {
            favorites = CloudFavoritesStore.load()
            await loadCurrent(preloaded: takePreloaded(currentFolder.id))
        }

        .task(id: archiveOpenRequest) {
            guard let target = archiveOpenRequest else { return }
            await openArchiveTarget(target)
        }
        .onDisappear {
            favoriteCheck?.cancel()
            checkingFavorite = false
            archiveOpenRequest = nil
        }
    }

    private var breadcrumbs: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if pathStack.count > 3 {
                        AppActionMenu {
                            ForEach(0..<(pathStack.count - 2), id: \.self) { index in
                                Button(pathStack[index].name) {
                                    browse(Array(pathStack.prefix(index + 1)))
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("返回上级目录")
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    ForEach(Array(pathStack.enumerated().suffix(pathStack.count > 3 ? 2 : pathStack.count)), id: \.offset) { idx, segment in
                        if idx == pathStack.count - 1 {
                            Text(segment.name)
                                .font(.caption.weight(.semibold))
                        } else {
                            Button {
                                browse(Array(pathStack.prefix(idx + 1)))
                                AppHaptics.navigationRowOpened()
                            } label: {
                                Text(segment.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            if usableArchiveTarget?.folderId == currentFolder.id {
                HStack(spacing: 4) {
                    ArchiveFolderIcon(isOpen: true, width: 20)
                    Text("归档目录")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, DirectoryRowLayout.sideInset)
    }

    private static func visibleFoldersAndFiles(_ entries: [CloudEntry], hiding id: String?) -> [CloudEntry] {
        guard let id else { return entries }
        return entries.filter { !$0.isDir || $0.fileId != id }
    }

    @ViewBuilder
    private var directoryList: some View {
        if settings.hapticsEnabled {
            directoryRows.refreshable { if !isOpeningArchive { await loadCurrent() } }
        } else {
            directoryRows
        }
    }

    @ViewBuilder
    private func refreshMarker<V: View>(_ view: V, first: Bool) -> some View {
        if first && !settings.hapticsEnabled {
            view.background {
                QuietDirectoryRefresh {
                    Task { @MainActor in
                        guard !settings.hapticsEnabled, !loading, !isOpeningArchive else { return }
                        await loadCurrent()
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        } else {
            view
        }
    }

    private var directoryRows: some View {
        List {
            if loading && visibleEntries.isEmpty {
                ProgressView("正在读取目录…")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .listRowSeparator(.hidden)
            } else if visibleEntries.isEmpty && errorMsg == nil {
                refreshMarker(ContentUnavailableView("空目录", systemImage: "folder"), first: true)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(visibleEntries) { entry in
                    refreshMarker(Group {
                        if entry.isDir { folderRow(entry) } else { entryLabel(entry) }
                    }, first: entry.id == visibleEntries.first?.id)
                    .modifier(DirectoryRowLayout(isSelected: entry.isDir && selectedIds.contains(entry.fileId)))
                }
            }
        }
        .listStyle(.plain)
        .contentMargins(.horizontal, 0, for: .scrollContent)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
    }

    private struct DirectoryRowLayout: ViewModifier {
        static let sideInset: CGFloat = 18
        static let columnWidth: CGFloat = 48
        static let iconToTextSpacing: CGFloat = 10
        static let minimumHeight: CGFloat = 60
        let isSelected: Bool
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        func body(content: Content) -> some View {
            content
                .listRowInsets(EdgeInsets(top: 0, leading: Self.sideInset, bottom: 0, trailing: Self.sideInset))
                .listRowSeparator(.hidden)
                .listRowBackground(
                    Color(uiColor: .systemBackground).overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.065))
                            .padding(.vertical, 3)
                            .opacity(isSelected ? 1 : 0)
                            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: isSelected)
                            .padding(.horizontal, Self.sideInset)
                    }
                )
        }
    }

    private func archivePickerTarget(folder: CloudEntry?) -> ArchiveTargetDirectory {
        let parts = pathStack.dropFirst().map(\.name) + (folder.map { [$0.fileName] } ?? [])
        return ArchiveTargetDirectory(folderId: folder?.fileId ?? currentFolder.id,
                                      displayPath: "/" + parts.joined(separator: "/"))
    }

    private var pickerTarget: ArchiveTargetDirectory? {
        guard archiveSelection != nil else { return nil }
        if let id = selectedIds.first {
            guard let folder = visibleEntries.first(where: { $0.fileId == id && $0.isDir }) else { return nil }
            return archivePickerTarget(folder: folder)
        }
        return archivePickerTarget(folder: nil)
    }

    private var directoryActionBar: some View {
        let target = pickerTarget
        let picking = archiveSelection != nil
        let canPerformAction = archiveSelection.map { picker in
            target.map(picker.allows) == true
        } ?? !BackgroundScanManager.shared.isScanning
        let disabled = isOpeningArchive || loading || errorMsg != nil || !canPerformAction
        let hasSelection = !selectedIds.isEmpty
        let count = hasSelection ? selectedIds.count : lastNonemptySelectionCount
        let idleCaption = picking ? "选择当前目录" : "扫描当前目录"
        let selectedCaption = picking ? "设为归档目录" : "扫描已选（\(count)）"
        return HStack(spacing: 8) {
            if !selectedIds.isEmpty {
                Button {
                    selectedIds.removeAll()
                } label: {
                    Text("清空勾选")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .frame(minHeight: 44)
                        .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                }
                .buttonStyle(.plain)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
            Button {
                if let archiveSelection {
                    guard let target, archiveSelection.allows(target) else { return }
                    guard store.get(id: account.id) != nil else {
                        archivePrompt = .unavailable("找不到对应的云盘账号")
                        return
                    }
                    let previous = archiveTarget
                    archiveSelection.choose(target)
                    archiveTargetFeedback(previous: previous)
                    close()
                } else {
                    startScan()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: picking ? "folder" : "viewfinder")
                    DirectoryCaptionRoll(progress: hasSelection ? 1 : 0, isScan: !picking) {
                        Text(verbatim: idleCaption)
                            .modifier(ScanTitleVisibility(phase: !picking && hasSelection ? 0 : 1))
                        Text(verbatim: selectedCaption)
                            .monospacedDigit()
                            .contentTransition(reduceMotion || picking ? .identity : .numericText(value: Double(count)))
                            // The whole title changes on first selection and clear.
                            .transaction(value: hasSelection) { $0.animation = nil }
                            .animation(rowAnimation, value: count)
                            .modifier(ScanTitleVisibility(phase: !picking && !hasSelection ? 0 : 1))
                    }
                    .lineLimit(picking ? nil : 1)
                    .clipped()
                    .contentTransition(.identity)
                }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(disabled ? Color(uiColor: .secondaryLabel) : Color.black)
                    .background(disabled ? Color(uiColor: .tertiarySystemFill) : MMTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: hasSelection ? selectedCaption : idleCaption))
            .disabled(disabled)
        }
        .onChange(of: selectedIds.count) { _, count in
            if count > 0 { lastNonemptySelectionCount = count }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .animation(rowAnimation, value: selectedIds.isEmpty)
        .background(.bar)
    }

    private func archiveLabel(text: String, title: String) -> some View {
        HStack(spacing: DirectoryRowLayout.iconToTextSpacing) {
            ArchiveFolderIcon(isOpen: usableArchiveTarget != nil, width: DirectoryRowLayout.columnWidth)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(text)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if isOpeningArchive {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var archiveShortcut: some View {
        HStack(spacing: 0) {
            if let target = archiveTarget {
                Button {
                    AppHaptics.navigationRowOpened()
                    archiveOpenRequest = target
                } label: {
                    HStack(spacing: 0) {
                        archiveLabel(text: target.displayPath, title: "归档目录")
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .padding(.trailing, 10)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开归档目录")
                .accessibilityValue(target.displayPath)
                .disabled(isOpeningArchive || target.isInDuplicateRetentionZone || target.folderId == currentFolder.id)

                Divider().frame(height: 20)
                AppActionMenu(animatesQuietSelectionDismissal: false) {
                    Button("更换归档目录", systemImage: "folder.badge.plus") {
                        requestArchiveSetup()
                    }
                    Button(role: .destructive) {
                        archivePrompt = .clear(target)
                    } label: {
                        Label("清除归档目录设置", systemImage: "folder.badge.minus")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: DirectoryRowLayout.columnWidth, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("管理归档目录")
                .disabled(isOpeningArchive)
            } else {
                Button {
                    AppHaptics.navigationRowOpened()
                    requestArchiveSetup()
                } label: {
                    archiveLabel(text: selectedIds.isEmpty ? "请选择一个文件夹设为归档目录" : "设为归档目录",
                                 title: "归档目录")
                }
                .buttonStyle(.plain)
                .disabled(isOpeningArchive)
            }
        }
        .popover(isPresented: Binding(get: { !archiveChoices.isEmpty }, set: { if !$0 { archiveChoices = [] } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text("设置归档目录").font(.headline).padding(.horizontal)
                Text("此后「\(account.label)」的新计划将归档到")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal)
                ArchiveDestinationRows(choices: archiveChoices) { choice in
                    if let choice { saveArchiveTarget(choice) }
                    archiveChoices = []
                }
            }
            .padding(.vertical)
            .frame(idealWidth: 300)
            .tint(MMTheme.accent)
            .presentationCompactAdaptation(.popover)
        }
    }

    // 普通按钮允许拖出后回到热区松手。这里仅在系统识别为轻点时触发，
    // 不另加零距离拖动，以免抢走 List 的滚动或导航栈的返回手势。
    private struct DirectoryTapStyle: PrimitiveButtonStyle {
        @Environment(\.isEnabled) private var isEnabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .contentShape(Rectangle())
                .onTapGesture { if isEnabled { configuration.trigger() } }
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { if isEnabled { configuration.trigger() } }
        }
    }

    private func folderRow(_ entry: CloudEntry) -> some View {
        let isSelected = selectedIds.contains(entry.fileId)
        let restricted = archiveSelection != nil && archivePickerTarget(folder: entry).isInDuplicateRetentionZone
        return HStack(spacing: 0) {
            Button {
                browse(pathStack + [.init(id: entry.fileId, name: entry.fileName)])
                AppHaptics.navigationRowOpened()
            } label: {
                entryLabel(entry)
            }
            .buttonStyle(DirectoryTapStyle())

            Button {
                if isSelected { selectedIds.remove(entry.fileId) }
                else if archiveSelection != nil { selectedIds = [entry.fileId] }
                else { selectedIds.insert(entry.fileId) }
            } label: {
                ZStack {
                    if restricted {
                        Image(systemName: "lock").foregroundStyle(.secondary)
                    } else {
                        Circle().strokeBorder(Color(uiColor: .secondaryLabel), lineWidth: 1.5)
                        Circle().fill(colorScheme == .dark ? Color.white : .black)
                            .opacity(isSelected ? 1 : 0)
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(colorScheme == .dark ? Color.black : .white)
                            .scaleEffect(isSelected || reduceMotion ? 1 : 0.62)
                            .opacity(isSelected ? 1 : 0)
                    }
                }
                .frame(width: 18, height: 18)
                .frame(width: DirectoryRowLayout.columnWidth, height: DirectoryRowLayout.minimumHeight)
            }
            .buttonStyle(DirectoryTapStyle())
            .accessibilityLabel(isSelected ? "取消勾选 \(entry.fileName)" : "勾选 \(entry.fileName)")
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: isSelected)
        .disabled(isOpeningArchive || restricted)
        .accessibilityHint(restricted ? ArchiveTargetDirectory.duplicateRetentionRestriction : "")
    }

    private func entryLabel(_ entry: CloudEntry) -> some View {
        HStack(spacing: DirectoryRowLayout.iconToTextSpacing) {
            if entry.isDir {
                DirectoryFolderIcon()
                    .frame(width: DirectoryRowLayout.columnWidth)
            } else {
                Image(systemName: MediaParser.isVideo(entry.fileName) ? "film" : "doc")
                    .font(.system(size: 16))
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                    .frame(width: DirectoryRowLayout.columnWidth)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.fileName)
                    .font(.subheadline)
                    .lineLimit(2)
                if !entry.isDir && entry.size > 0 {
                    Text(AppDirs.formatSize(entry.size))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: DirectoryRowLayout.minimumHeight, alignment: .leading)
    }

    private func requestArchiveSetup() {
        guard !isOpeningArchive else { return }
        guard let names = currentFolderComponents else {
            archivePrompt = .unavailable("此收藏缺少完整路径，请从网盘根目录进入该文件夹。")
            return
        }
        let selected = visibleEntries.filter { $0.isDir && selectedIds.contains($0.fileId) }
        guard selected.count == selectedIds.count, !loading, errorMsg == nil else {
            archivePrompt = .unavailable("请等目录读取完成，或刷新目录后再试。")
            return
        }
        guard usesFavoriteShortcut else {
            presentArchiveOptions(parent: names, folders: selected)
            return
        }

        // 收藏可能已被移动。用云盘返回的真实路径检查保留区边界。
        let target = ArchiveTargetDirectory(folderId: currentFolder.id, displayPath: "/" + names.joined(separator: "/"))
        checkingFavorite = true
        favoriteCheck = Task {
            defer { if !Task.isCancelled { checkingFavorite = false } }
            do {
                let drive = try store.buildDrive(for: account)
                let route = try await ArchiveFolderRoute.read(target, drive: drive, rootName: account.label)
                try Task.checkCancellation()
                guard selected.allSatisfy({ item in route.entries.contains { $0.isDir && $0.fileId == item.fileId && $0.fileName == item.fileName } }) else {
                    archivePrompt = .unavailable("勾选的目录已变更，请刷新后再试。")
                    return
                }
                presentArchiveOptions(parent: route.path.dropFirst().map { $0.name }, folders: selected)
            } catch {
                if !Task.isCancelled { archivePrompt = .unavailable("无法核实收藏路径，请从网盘根目录进入该文件夹。") }
            }
        }
    }

    private func presentArchiveOptions(parent: [String], folders: [CloudEntry]) {
        if folders.isEmpty {
            archivePrompt = .current(.init(folderId: currentFolder.id, displayPath: "/" + parent.joined(separator: "/")))
            return
        }
        let targets = folders.map { folder in
            ArchiveTargetDirectory(folderId: folder.fileId, displayPath: "/" + (parent + [folder.fileName]).joined(separator: "/"))
        }
        if targets.count == 1, let target = targets.first {
            archivePrompt = target.isInDuplicateRetentionZone ? .restricted : .set(target)
        } else {
            archiveChoices = targets
        }
    }

    private var currentFolderComponents: [String]? {
        guard usesFavoriteShortcut, let favorite = initialFavorite else {
            return pathStack.dropFirst().map(\.name)
        }
        let prefix = favorite.accountLabel + " / "
        guard favorite.pathLabel.hasPrefix(prefix) else { return nil }
        let names = String(favorite.pathLabel.dropFirst(prefix.count)).components(separatedBy: " / ")
        guard names.last == favorite.folderName, names.allSatisfy({ !$0.isEmpty }) else { return nil }
        return names + pathStack.dropFirst(2).map(\.name)
    }

    @discardableResult
    private func saveArchiveTarget(_ target: ArchiveTargetDirectory?) -> Bool {
        guard store.get(id: account.id) != nil else { return false }
        guard target?.isInDuplicateRetentionZone != true else {
            archivePrompt = .restricted
            return false
        }
        let previous = archiveTarget
        settings.setArchiveTarget(target, for: account.id)
        archiveTargetFeedback(previous: previous)
        return true
    }

    private func archiveTargetFeedback(previous: ArchiveTargetDirectory?) {
        guard archiveTarget != previous else { return }
        if archiveTarget != nil {
            AppHaptics.archiveDirectorySet()
        } else {
            AppHaptics.selectionChanged()
        }
    }

    private func openArchiveTarget(_ target: ArchiveTargetDirectory) async {
        defer { if archiveOpenRequest == target { archiveOpenRequest = nil } }
        guard let connectedAccount = store.get(id: account.id) else { return }
        do {
            let drive = try store.buildDrive(for: connectedAccount)
            let result = try await ArchiveFolderRoute.read(target, drive: drive, rootName: connectedAccount.label)
            try Task.checkCancellation()
            guard archiveTarget == target, store.get(id: account.id) == connectedAccount else { return }
            openResolved(result)
        } catch {
            guard !Task.isCancelled, archiveTarget == target else { return }
            if let urlError = error as? URLError, urlError.code == .cancelled { return }
            archivePrompt = .openFailed(error.localizedDescription)
        }
    }

    private func toggleFavoriteCurrent() {
        let cur = currentFolder
        if let idx = favorites.firstIndex(where: { $0.accountId == account.id && $0.folderId == cur.id }) {
            favorites.remove(at: idx)
        } else {
            favorites.append(FavoriteCloudFolder(
                accountId: account.id,
                provider: account.provider,
                accountLabel: account.label,
                folderId: cur.id,
                folderName: cur.name,
                pathLabel: currentFolderComponents.map { ([account.label] + $0).joined(separator: " / ") } ?? currentPathLabel
            ))
        }
        CloudFavoritesStore.save(favorites)
        onFavoritesChanged()
    }

    nonisolated private static func sortedEntries(_ values: [CloudEntry], foldersOnly: Bool, excluding sourceId: String?) async -> [CloudEntry] {
        let candidates = foldersOnly ? values.filter { $0.isDir && $0.fileId != sourceId } : values
        return candidates.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir && !b.isDir }
            return a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
        }
    }

    private func loadCurrent(preloaded: [CloudEntry]? = nil) async {
        loadEpoch += 1
        let epoch = loadEpoch
        loading = true
        errorMsg = nil
        do {
            let list: [CloudEntry]
            if let preloaded {
                list = preloaded
            } else {
                let drive = try store.buildDrive(for: account)
                list = try await drive.list(folderId: currentFolder.id)
            }
            let sorted = await Self.sortedEntries(list, foldersOnly: archiveSelection != nil,
                                                  excluding: archiveSelection?.sourceId)
            guard !Task.isCancelled, epoch == loadEpoch else { return }
            entries = sorted
            visibleEntries = archiveSelection == nil ? Self.visibleFoldersAndFiles(sorted, hiding: usableArchiveTarget?.folderId) : sorted
            if !selectedIds.isEmpty {
                selectedIds.formIntersection(visibleEntries.lazy.filter(\.isDir).map(\.fileId))
            }
            loading = false
        } catch is CancellationError {
            if epoch == loadEpoch { loading = false }
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            if epoch == loadEpoch { loading = false }
        } catch {
            guard epoch == loadEpoch else { return }
            errorMsg = error.localizedDescription
            loading = false
        }
    }

    private func startScan() {
        guard !BackgroundScanManager.shared.isScanning, !isOpeningArchive, !loading, errorMsg == nil else { return }
        let cur = currentFolder
        // 单独选中季目录时把面包屑中的作品名交给扫描器，仍然只扫描用户选中的目录 ID。
        func scanName(_ name: String, child: Bool) -> String {
            guard let season = ScannerTreeEngine.seasonOfDir(name), season > 0,
                  let path = currentFolderComponents else { return name }
            let parts = child ? path + [name] : path
            return parts.count > 1 ? "/" + parts.joined(separator: "/") : name
        }
        let currentRoot = PlanRoot(folderId: cur.id, name: scanName(cur.name, child: false), parentId: cur.favorite == nil ? pathStack.dropLast().last?.id : nil)
        let picked: [PlanRoot]
        if selectedIds.isEmpty {
            picked = [currentRoot]
        } else {
            picked = visibleEntries
                .filter { $0.isDir && selectedIds.contains($0.fileId) }
                .map { PlanRoot(folderId: $0.fileId, name: scanName($0.fileName, child: true), parentId: $0.parentFileId ?? cur.id) }
        }
        guard !picked.isEmpty else { return }
        selectedIds.removeAll()
        BackgroundScanManager.shared.startScan(account: account, roots: picked)
        AppHaptics.selectionChanged()
    }
}

private struct ArchiveDestinationRows: View {
    let choices: [ArchiveTargetDirectory]
    let choose: (ArchiveTargetDirectory?) -> Void

    @ScaledMetric(relativeTo: .body) private var scaledRowHeight: CGFloat = 44
    @Namespace private var menu
    @State private var listTop: CGFloat = 0
    @GestureState private var tracking = false
    @GestureState private var highlighted: Int?

    init(choices: [ArchiveTargetDirectory], choose: @escaping (ArchiveTargetDirectory?) -> Void) {
        self.choices = choices
        self.choose = choose
    }

    private var rowHeight: CGFloat { max(44, scaledRowHeight) }
    private var visibleRows: Int { min(4, choices.count) }
    private var listHeight: CGFloat { CGFloat(visibleRows) * rowHeight }

    var body: some View {
        GeometryReader { geometry in
            let slide = DragGesture(minimumDistance: 0, coordinateSpace: .named(menu))
            if choices.count > visibleRows {
                // A normal vertical swipe scrolls. Holding first starts slide-to-select.
                rows.highPriorityGesture(
                    LongPressGesture(minimumDuration: 0.3).sequenced(before: slide)
                        .updating($tracking) { phase, active, _ in
                            if case .second(true, _) = phase { active = true }
                        }
                        .updating($highlighted) { phase, index, _ in
                            if case .second(true, let drag?) = phase {
                                index = row(at: drag.location, width: geometry.size.width)
                            }
                        }
                        .onEnded { phase in
                            if case .second(true, let drag?) = phase {
                                select(row(at: drag.location, width: geometry.size.width))
                            }
                        }
                )
            } else {
                rows.highPriorityGesture(
                    slide.updating($tracking) { _, active, _ in active = true }
                    .updating($highlighted) { drag, index, _ in
                        index = row(at: drag.location, width: geometry.size.width)
                    }
                    .onEnded { drag in
                        select(row(at: drag.location, width: geometry.size.width))
                    }
                )
            }
        }
        .frame(height: listHeight + rowHeight)
        .coordinateSpace(name: menu)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            if choices.count > visibleRows {
                ScrollView {
                    folders.onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(menu)).minY } action: { listTop = $0 }
                }
                .frame(height: listHeight)
                .scrollDisabled(tracking)
            } else {
                folders
            }
            button(index: choices.count, title: "取消", isCancel: true)
        }
        .contentShape(Rectangle())
    }

    private var folders: some View {
        VStack(spacing: 0) {
            ForEach(Array(choices.enumerated()), id: \.element.folderId) { index, choice in
                button(index: index, title: choice.displayPath.split(separator: "/").last.map(String.init) ?? choice.displayPath,
                       locked: choice.isInDuplicateRetentionZone)
                    .overlay(alignment: .bottom) { Divider().padding(.horizontal).allowsHitTesting(false) }
            }
        }
    }

    private func button(index: Int, title: String, isCancel: Bool = false, locked: Bool = false) -> some View {
        Button(role: isCancel ? .cancel : nil) { select(index) } label: {
            Text(title)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 28)
                .frame(maxWidth: .infinity)
                .frame(height: rowHeight)
                .overlay(alignment: .trailing) {
                    if locked { Image(systemName: "lock").padding(.trailing, 12) }
                }
                .foregroundStyle(isCancel ? Color.primary : MMTheme.accent)
                .contentShape(Rectangle())
        }
        .buttonStyle(ArchiveChoiceStyle(highlighted: highlighted == index, tracking: tracking))
        .disabled(locked)
        .opacity(locked ? 0.4 : 1)
    }

    private func row(at point: CGPoint, width: CGFloat) -> Int? {
        guard point.x >= 0, point.x < width, point.y >= 0, point.y < listHeight + rowHeight else { return nil }
        if point.y >= listHeight { return choices.count }
        let y = point.y - (choices.count > visibleRows ? listTop : 0)
        guard y >= 0, y < CGFloat(choices.count) * rowHeight else { return nil }
        let index = Int(y / rowHeight)
        return choices[index].isInDuplicateRetentionZone ? nil : index
    }

    private func select(_ index: Int?) {
        guard let index else { return }
        if index == choices.count {
            choose(nil)
        } else if choices.indices.contains(index), !choices[index].isInDuplicateRetentionZone {
            choose(choices[index])
        }
    }

    private struct ArchiveChoiceStyle: ButtonStyle {
        let highlighted: Bool
        let tracking: Bool

        func makeBody(configuration: Configuration) -> some View {
            configuration.label.background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(highlighted || (!tracking && configuration.isPressed) ? Color.primary.opacity(0.12) : .clear)
                    .padding(.horizontal, 8)
            }
        }
    }
}

struct ArchiveFolderIcon: View {
    let isOpen: Bool
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let drawingSize = CGSize(width: 42, height: 36)
        let scale = width / drawingSize.width
        return ZStack {
            Path { path in
                path.move(to: CGPoint(x: 3, y: 28))
                path.addLine(to: CGPoint(x: 3, y: 9))
                path.addQuadCurve(to: CGPoint(x: 7, y: 5), control: CGPoint(x: 3, y: 5))
                path.addLine(to: CGPoint(x: 13, y: 5))
                path.addQuadCurve(to: CGPoint(x: 16, y: 6.5), control: CGPoint(x: 15, y: 5))
                path.addLine(to: CGPoint(x: 18.5, y: 9))
                path.addLine(to: CGPoint(x: 33.5, y: 9))
                path.addQuadCurve(to: CGPoint(x: 37, y: 12.5), control: CGPoint(x: 37, y: 9))
                path.addLine(to: CGPoint(x: 35, y: 29))
                path.addQuadCurve(to: CGPoint(x: 32, y: 32), control: CGPoint(x: 34.5, y: 32))
                path.addLine(to: CGPoint(x: 7, y: 32))
                path.addQuadCurve(to: CGPoint(x: 3, y: 28), control: CGPoint(x: 3, y: 32))
                path.closeSubpath()
            }
            .fill(isOpen ? MMTheme.accent.opacity(0.70) : MMTheme.accent)

            Group {
                Image(systemName: "film")
                    .font(.system(size: 13, weight: .semibold))
                    .rotationEffect(.degrees(-19))
                    .position(x: 15, y: 12)
                    .offset(y: isOpen ? 0 : 9)
                    .opacity(isOpen ? 1 : 0)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isOpen)
                Image(systemName: "film")
                    .font(.system(size: 14, weight: .semibold))
                    .rotationEffect(.degrees(12))
                    .position(x: 28, y: 10)
                    .offset(y: isOpen ? 0 : 9)
                    .opacity(isOpen ? 1 : 0)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.22).delay(isOpen ? 0.04 : 0), value: isOpen)
            }

            if isOpen {

                Path { path in
                    path.move(to: CGPoint(x: 4, y: 28))
                    path.addLine(to: CGPoint(x: 8, y: 17.5))
                    path.addQuadCurve(to: CGPoint(x: 11.5, y: 15), control: CGPoint(x: 9, y: 15))
                    path.addLine(to: CGPoint(x: 37.5, y: 15))
                    path.addQuadCurve(to: CGPoint(x: 39.5, y: 18), control: CGPoint(x: 40.5, y: 15))
                    path.addLine(to: CGPoint(x: 35.5, y: 29.5))
                    path.addQuadCurve(to: CGPoint(x: 32, y: 32), control: CGPoint(x: 34.5, y: 32))
                    path.addLine(to: CGPoint(x: 7, y: 32))
                    path.addQuadCurve(to: CGPoint(x: 4, y: 28), control: CGPoint(x: 2.5, y: 32))
                    path.closeSubpath()
                }
                .fill(MMTheme.accent)
                .transition(reduceMotion ? .identity : .scale(scale: 0.88, anchor: .bottom).combined(with: .opacity))
            } else {
                Path { seam in
                    seam.move(to: CGPoint(x: 5, y: 12))
                    seam.addLine(to: CGPoint(x: 35, y: 12))
                }
                .stroke(Color.white.opacity(0.38), lineWidth: 1.2)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: isOpen)
        .frame(width: drawingSize.width, height: drawingSize.height)
        .scaleEffect(scale)
        .frame(width: width, height: drawingSize.height * scale)
        .accessibilityHidden(true)
    }
}

private struct DirectoryFolderIcon: View {
    @Environment(\.colorScheme) private var colorScheme
    static let width: CGFloat = 30

    var body: some View {
        let dark = colorScheme == .dark
        let back = dark ? Color(red: 0.62, green: 0.38, blue: 0.07)
                        : Color(red: 0.94, green: 0.57, blue: 0.04)
        let top = dark ? Color(red: 0.85, green: 0.65, blue: 0.16)
                       : Color(red: 1.0, green: 0.85, blue: 0.04)
        let bottom = dark ? Color(red: 0.74, green: 0.51, blue: 0.09)
                          : Color(red: 1.0, green: 0.73, blue: 0.02)
        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 12))
                path.addLine(to: CGPoint(x: 0, y: 2))
                path.addQuadCurve(to: CGPoint(x: 2, y: 0), control: .zero)
                path.addLine(to: CGPoint(x: 10, y: 0))
                path.addQuadCurve(to: CGPoint(x: 11.5, y: 0.6), control: CGPoint(x: 11, y: 0))
                path.addLine(to: CGPoint(x: 14, y: 2.7))
                path.addQuadCurve(to: CGPoint(x: 15.6, y: 3.2), control: CGPoint(x: 14.6, y: 3.2))
                path.addLine(to: CGPoint(x: 28, y: 3.2))
                path.addQuadCurve(to: CGPoint(x: 30, y: 5.2), control: CGPoint(x: 30, y: 3.2))
                path.addLine(to: CGPoint(x: 30, y: 12))
                path.closeSubpath()
            }
            .fill(back)
            RoundedRectangle(cornerRadius: 2)
                .fill(dark ? Color(white: 0.78) : .white)
                .frame(width: 26.5, height: 10)
                .offset(x: 1.75, y: 4.8)
            RoundedRectangle(cornerRadius: 2.3)
                .fill(LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom))
                .frame(width: Self.width, height: 20)
                .offset(y: 7)
        }
        .frame(width: Self.width, height: 27)
        .accessibilityHidden(true)
    }
}

/// Resolve parent directories from the saved path and only open the saved directory ID.
private struct ArchiveFolderRoute {
    let path: [(id: String, name: String)]
    let entries: [CloudEntry]

    static func read(_ target: ArchiveTargetDirectory, drive: any CloudDrive, rootName: String) async throws -> Self {
        let unavailable = DriveError.invalidInput("找不到已设置的归档目录。请核对目录是否已移动或删除，也可以重新选择。")
        var path = [(id: drive.rootId, name: rootName)]
        var visited = Set([drive.rootId])
        var entries = try await drive.list(folderId: drive.rootId)
        if target.folderId == drive.rootId { return Self(path: path, entries: entries) }

        var remainingParents = target.displayPath.split(separator: "/").dropLast()
        while true {
            try Task.checkCancellation()
            let matches = entries.filter { $0.fileId == target.folderId }
            if let match = matches.first {
                guard matches.count == 1, match.isDir, visited.insert(match.fileId).inserted else { throw unavailable }
                path.append((match.fileId, match.fileName))
                entries = try await drive.list(folderId: match.fileId)
                return Self(path: path, entries: entries)
            }

            guard let parentName = remainingParents.popFirst() else { throw unavailable }
            let parents = entries.filter { $0.isDir && $0.fileName == parentName }
            guard parents.count == 1, let parent = parents.first, visited.insert(parent.fileId).inserted else { throw unavailable }
            path.append((parent.fileId, parent.fileName))
            entries = try await drive.list(folderId: parent.fileId)
        }
    }
}
