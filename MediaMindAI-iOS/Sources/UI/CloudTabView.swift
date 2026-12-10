import SwiftUI
import UIKit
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

struct CloudDirectoryRequest {
    let account: DriveAccount
    let favorite: FavoriteCloudFolder?
    let onFavoritesChanged: () -> Void
}

struct CloudDirectoryCover: ViewModifier {
    @Binding var request: CloudDirectoryRequest?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        ZStack {
            content
                .allowsHitTesting(request == nil)
                .accessibilityHidden(request != nil)
            if let request {
                CloudFolderNavigation(request: request) { self.request = nil }
                    .background(Color(uiColor: .systemBackground).ignoresSafeArea())
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    .zIndex(1)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.32), value: request != nil)
    }
}

private struct CloudFolderLocation: Hashable {
    let id: String
    let name: String
    var favorite: FavoriteCloudFolder? = nil
}

private struct CloudFolderNavigation: View {
    let request: CloudDirectoryRequest
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var path: [CloudFolderLocation]
    @State private var preloaded: [String: [CloudEntry]] = [:]

    init(request: CloudDirectoryRequest, close: @escaping () -> Void) {
        self.request = request
        self.close = close
        if let fav = request.favorite, fav.folderId != request.account.provider.rootId {
            _path = State(initialValue: [.init(id: fav.folderId, name: fav.folderName, favorite: fav)])
        } else {
            _path = State(initialValue: [])
        }
    }

    var body: some View {
        let root = CloudFolderLocation(id: request.account.provider.rootId, name: request.account.label)
        NavigationStack(path: $path) {
            page([root])
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: close) { Image(systemName: "chevron.left").foregroundStyle(.primary) }
                            .accessibilityLabel("返回文件来源")
                    }
                }
                .navigationDestination(for: CloudFolderLocation.self) { location in
                    let prefix = path.prefix { $0 != location }
                    page([root] + Array(prefix) + [location])
                }
        }
        .toolbar(.hidden, for: .tabBar)
    }

    private func page(_ trail: [CloudFolderLocation]) -> some View {
        CloudDirectoryBrowserView(account: request.account, pathStack: trail,
            onFavoritesChanged: request.onFavoritesChanged,
            browse: { next in
                guard path.elementsEqual(trail.dropFirst()) else { return }
                withAnimation(reduceMotion ? nil : .default) { path = Array(next.dropFirst()) }
            },
            takePreloaded: { preloaded.removeValue(forKey: $0) },
            openResolved: { route in
                guard path.elementsEqual(trail.dropFirst()), let target = route.path.last else { return }
                preloaded[target.id] = route.entries
                withAnimation(reduceMotion ? nil : .default) {
                    path = route.path.dropFirst().map { .init(id: $0.id, name: $0.name) }
                }
            })
    }
}

/// 全新「文件来源」页（参考文件来源卡片 Hub 风格）：
/// - 顶部「我的设备 / 我的收藏」下划线切换 + 右上角「帮助」
/// - 已登录网盘以独立圆角卡片展示，点击直接浏览目录并扫描，右侧 ⋮ 菜单支持重新登录、检测连接、删除账号
/// - 底部「+ 添加文件来源」直接呼出原生登录页（123 / 光鸭 / WebDAV）
public struct CloudTabView: View {
    public let onScanFinished: () -> Void
    private var openDirectory: ((CloudDirectoryRequest) -> Void)?
    @State private var localDirectory: CloudDirectoryRequest?

    init(onScanFinished: @escaping () -> Void, openDirectory: @escaping (CloudDirectoryRequest) -> Void) {
        self.onScanFinished = onScanFinished
        self.openDirectory = openDirectory
    }

    public init(onScanFinished: @escaping () -> Void) {
        self.onScanFinished = onScanFinished
    }

    private enum SourceTab: Int {
        case devices = 0
        case favorites = 1
    }

    @State private var store = AccountStore.shared
    @State private var activeTab: SourceTab = .devices
    @State private var favorites: [FavoriteCloudFolder] = CloudFavoritesStore.load()
    @State private var showAddAccount = false
    @State private var showHelpSheet = false
    @State private var reloginTarget: DriveAccount? = nil
    @State private var deleteTarget: DriveAccount? = nil
    @State private var renameTarget: DriveAccount? = nil
    @State private var renameDraft: String = "" 
    @State private var pingStatusByAccount: [String: String] = [:]
    @State private var pingingAccountId: String? = nil

    public var body: some View {
        NavigationStack {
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
            .navigationTitle("文件来源")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("帮助") {
                        showHelpSheet = true
                    }
                    .foregroundStyle(MMTheme.accent)
                }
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
            .sheet(isPresented: $showHelpSheet) {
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
                            Button("完成") { showHelpSheet = false }
                        }
                    }
                }
                .presentationDetents([.medium])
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
        .modifier(CloudDirectoryCover(request: $localDirectory))
    }

    private func open(account: DriveAccount, favorite: FavoriteCloudFolder?) {
        store.activeAccountId = account.id
        let request = CloudDirectoryRequest(account: account, favorite: favorite) {
            favorites = CloudFavoritesStore.load()
        }
        if let openDirectory { openDirectory(request) } else { localDirectory = request }
    }

    private func tabHeaderButton(title: String, tab: SourceTab) -> some View {
        let selected = activeTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                activeTab = tab
            }
        } label: {
            VStack(spacing: 6) {
                Text(title)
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

                    Menu {
                        Button {
                            renameDraft = acct.label
                            renameTarget = acct
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        Button {
                            Task { await testConnection(for: acct) }
                        } label: {
                            Label("检测连接", systemImage: "antenna.radiowaves.left.and.right")
                        }
                        Button {
                            reloginTarget = acct
                        } label: {
                            Label("重新登录", systemImage: "arrow.triangle.2.circlepath")
                        }
                        Divider()
                        Button(role: .destructive) {
                            deleteTarget = acct
                        } label: {
                            Label("删除账号", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .rotationEffect(.degrees(90))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 36)
                            .contentShape(Rectangle())
                    }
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

private struct CloudDirectoryBrowserView: View {
    let account: DriveAccount
    let pathStack: [CloudFolderLocation]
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
    @State private var loading = true
    @State private var errorMsg: String?
    @State private var loadEpoch = 0
    @State private var favorites: [FavoriteCloudFolder] = CloudFavoritesStore.load()
    @State private var settings = AppSettings.shared
    @State private var archivePrompt: ArchivePrompt?
    @State private var showingArchivePicker = false
    @State private var archiveOpenRequest: ArchiveTargetDirectory?
    private var initialFavorite: FavoriteCloudFolder? { pathStack.dropFirst().first?.favorite }
    private var usesFavoriteShortcut: Bool { initialFavorite != nil }

    private enum ArchivePrompt {
        case set(ArchiveTargetDirectory)
        case clear(ArchiveTargetDirectory)
        case openFailed(String)
        case restricted

        var title: String {
            switch self {
            case .set: return "设置归档目录"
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

    private var isOpeningArchive: Bool { archiveOpenRequest != nil }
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
            archiveShortcut
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            if pathStack.count > 1 {
                breadcrumbs
            }
            if let errorMsg {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(MMTheme.redErr)
                    Text(errorMsg).font(.footnote).foregroundStyle(MMTheme.redErr)
                    Spacer()
                    Button("重试") { Task { await loadCurrent() } }
                        .font(.caption.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal, 16)
            }
            directoryList
        }
        .background(Color(uiColor: .systemBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            scanBar
        }
        .softTopScrollEdge()
        .navigationTitle(currentFolder.name)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: usableArchiveTarget?.folderId, initial: true) { _, id in
            withAnimation(rowAnimation) {
                visibleEntries = Self.visibleFoldersAndFiles(entries, hiding: id)
                if let id { selectedIds.remove(id) }
            }
        }
        .sheet(isPresented: $showingArchivePicker) {
            LibraryDestinationSheet(accountId: account.id) { folderId, displayPath in
                saveArchiveTarget(.init(folderId: folderId, displayPath: displayPath))
            }
        }
        .alert(archivePrompt?.title ?? "归档目录", isPresented: Binding(
            get: { archivePrompt != nil },
            set: { if !$0 { archivePrompt = nil } }
        ), presenting: archivePrompt) { prompt in
            switch prompt {
            case .set(let target):
                Button("设为归档目录") { saveArchiveTarget(target) }
            case .clear(let target):
                Button("清除", role: .destructive) {
                    if archiveTarget == target { saveArchiveTarget(nil) }
                }
            case .openFailed, .restricted:
                Button("重新选择") { showingArchivePicker = true }
            }
            Button("取消", role: .cancel) {}
        } message: { prompt in
            switch prompt {
            case .set(let target):
                Text("此后「\(account.label)」的新计划将归档到 \(target.displayPath)。")
            case .clear(let target):
                Text("「\(account.label)」的新计划将不再归档到 \(target.displayPath)。")
            case .openFailed(let message):
                Text(message)
            case .restricted:
                Text(ArchiveTargetDirectory.duplicateRetentionRestriction)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    toggleFavoriteCurrent()
                } label: {
                    Image(systemName: isCurrentFavorited ? "star.fill" : "star")
                        .foregroundStyle(isCurrentFavorited ? MMTheme.accent : .primary)
                }
                .accessibilityLabel(isCurrentFavorited ? "取消收藏当前目录" : "收藏当前目录")
                Button {
                    Task { await loadCurrent() }
                } label: {
                    Image(systemName: "arrow.clockwise")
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
        .onDisappear { archiveOpenRequest = nil }
    }

    private var breadcrumbs: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(pathStack.enumerated()), id: \.offset) { idx, segment in
                        if idx == pathStack.count - 1 {
                            Text(segment.name)
                                .font(.caption.weight(.semibold))
                        } else {
                            Button {
                                browse(Array(pathStack.prefix(idx + 1)))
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
                    archiveFolderIcon(isOpen: true, width: 20)
                    Text("归档目录")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private static func visibleFoldersAndFiles(_ entries: [CloudEntry], hiding id: String?) -> [CloudEntry] {
        guard let id else { return entries }
        return entries.filter { !$0.isDir || $0.fileId != id }
    }

    private var directoryList: some View {
        List {
            if loading && visibleEntries.isEmpty {
                ProgressView("正在读取目录…")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .listRowSeparator(.hidden)
            } else if visibleEntries.isEmpty && errorMsg == nil {
                ContentUnavailableView("空目录", systemImage: "folder")
                    .listRowSeparator(.hidden)
            } else {
                ForEach(visibleEntries) { entry in
                    if entry.isDir {
                        folderRow(entry)
                            .modifier(DirectoryRowLayout())
                    } else {
                        entryLabel(entry)
                            .modifier(DirectoryRowLayout())
                    }
                }
            }
        }
        .listStyle(.plain)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .refreshable {
            if !isOpeningArchive { await loadCurrent() }
        }
    }

    private struct DirectoryRowLayout: ViewModifier {
        func body(content: Content) -> some View {
            content
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 8))
                .listRowBackground(Color(uiColor: .systemBackground))
                .listRowSeparatorTint(Color(uiColor: .separator).opacity(0.55))
        }
    }

    private var scanBar: some View {
        let disabled = BackgroundScanManager.shared.isScanning || isOpeningArchive || loading || errorMsg != nil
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
                startScan()
            } label: {
                Label(selectedIds.isEmpty ? "扫描当前目录" : "扫描已选（\(selectedIds.count)）", systemImage: "viewfinder")
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(disabled ? Color(uiColor: .secondaryLabel) : Color.black)
                    .background(disabled ? Color(uiColor: .tertiarySystemFill) : MMTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .animation(rowAnimation, value: selectedIds.isEmpty)
        .background(.bar)
    }

    private var archiveShortcut: some View {
        HStack(spacing: 0) {
            Button {
                if let target = usableArchiveTarget {
                    archiveOpenRequest = target
                } else {
                    showingArchivePicker = true
                }
            } label: {
                HStack(spacing: 10) {
                    archiveFolderIcon(isOpen: usableArchiveTarget != nil, width: 42)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(archiveTarget == nil ? "归档目录 · 未设置" : "归档目录")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(usableArchiveTarget?.displayPath ?? (archiveTarget == nil ? "选择目录" : "重新选择目录"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if isOpeningArchive {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isOpeningArchive || usableArchiveTarget?.folderId == currentFolder.id)

            if let target = archiveTarget {
                Divider().frame(height: 20)
                Menu {
                    Button("更换归档目录", systemImage: "folder.badge.plus") {
                        showingArchivePicker = true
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
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("管理归档目录")
                .disabled(isOpeningArchive)
            }
        }
    }

    private func archiveFolderIcon(isOpen: Bool, width: CGFloat) -> some View {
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

            if isOpen {
                Image(systemName: "film")
                    .font(.system(size: 13, weight: .semibold))
                    .rotationEffect(.degrees(-19))
                    .position(x: 15, y: 12)
                Image(systemName: "film")
                    .font(.system(size: 14, weight: .semibold))
                    .rotationEffect(.degrees(12))
                    .position(x: 28, y: 10)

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
            } else {
                Path { seam in
                    seam.move(to: CGPoint(x: 5, y: 12))
                    seam.addLine(to: CGPoint(x: 35, y: 12))
                }
                .stroke(Color.white.opacity(0.38), lineWidth: 1.2)
            }
        }
        .frame(width: drawingSize.width, height: drawingSize.height)
        .scaleEffect(scale)
        .frame(width: width, height: drawingSize.height * scale)
        .accessibilityHidden(true)
    }

    private func folderRow(_ entry: CloudEntry) -> some View {
        let isSelected = selectedIds.contains(entry.fileId)
        return HStack(spacing: 0) {
            Button {
                browse(pathStack + [.init(id: entry.fileId, name: entry.fileName)])
            } label: {
                entryLabel(entry).contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                if isSelected { selectedIds.remove(entry.fileId) }
                else { selectedIds.insert(entry.fileId) }
            } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(isSelected ? MMTheme.accent : Color(uiColor: .secondaryLabel))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isSelected ? "取消勾选 \(entry.fileName)" : "勾选 \(entry.fileName) 用于扫描")
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        }
        .disabled(isOpeningArchive)
        .contextMenu { archiveActions(for: entry) }
    }

    private func entryLabel(_ entry: CloudEntry) -> some View {
        HStack(spacing: 9) {
            if entry.isDir {
                DirectoryFolderIcon()
            } else {
                Image(systemName: MediaParser.isVideo(entry.fileName) ? "film" : "doc")
                    .font(.system(size: 16))
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                    .frame(width: 24)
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
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
    }

    @ViewBuilder
    private func archiveActions(for folder: CloudEntry) -> some View {
        let candidate = currentFolderComponents.map { names in
            ArchiveTargetDirectory(folderId: folder.fileId, displayPath: "/" + (names + [folder.fileName]).joined(separator: "/"))
        }
        let inRetention = (candidate ?? .init(folderId: folder.fileId, displayPath: "")).isInDuplicateRetentionZone
        if let target = archiveTarget, target.folderId == folder.fileId {
            Button(role: .destructive) {
                archivePrompt = .clear(target)
            } label: {
                Label("清除归档目录设置", systemImage: "folder.badge.minus")
            }
            .disabled(isOpeningArchive || loading || errorMsg != nil)
        } else if inRetention {
            Button("不可设为归档目录", systemImage: "lock") {
                archivePrompt = .restricted
            }
        } else {
            Button("设为归档目录", systemImage: "archivebox") {
                // A favorite's display path may omit parent directories in older records.
                guard !usesFavoriteShortcut, let candidate else {
                    showingArchivePicker = true
                    return
                }
                archivePrompt = .set(candidate)
            }
            .tint(MMTheme.accent)
            .disabled(isOpeningArchive || loading || errorMsg != nil)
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

    private func saveArchiveTarget(_ target: ArchiveTargetDirectory?) {
        guard store.get(id: account.id) != nil else { return }
        guard target?.isInDuplicateRetentionZone != true else {
            archivePrompt = .restricted
            return
        }
        settings.setArchiveTarget(target, for: account.id)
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

    nonisolated private static func sortedEntries(_ values: [CloudEntry]) async -> [CloudEntry] {
        values.sorted { a, b in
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
            let sorted = await Self.sortedEntries(list)
            guard !Task.isCancelled, epoch == loadEpoch else { return }
            entries = sorted
            visibleEntries = Self.visibleFoldersAndFiles(sorted, hiding: usableArchiveTarget?.folderId)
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
        let currentRoot = PlanRoot(folderId: cur.id, name: cur.name, parentId: cur.favorite == nil ? pathStack.dropLast().last?.id : nil)
        let picked: [PlanRoot]
        if selectedIds.isEmpty {
            picked = [currentRoot]
        } else {
            picked = visibleEntries
                .filter { $0.isDir && selectedIds.contains($0.fileId) }
                .map { PlanRoot(folderId: $0.fileId, name: $0.fileName, parentId: $0.parentFileId ?? cur.id) }
        }
        guard !picked.isEmpty else { return }
        selectedIds.removeAll()
        BackgroundScanManager.shared.startScan(account: account, roots: picked)
    }
}

private struct DirectoryFolderIcon: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let cover: Color = colorScheme == .dark ? .white : .black
        let paper: Color = colorScheme == .dark ? .black : .white
        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 6))
                path.addLine(to: CGPoint(x: 0, y: 2))
                path.addQuadCurve(to: CGPoint(x: 2, y: 0), control: .zero)
                path.addLine(to: CGPoint(x: 8, y: 0))
                path.addQuadCurve(to: CGPoint(x: 9.5, y: 0.6), control: CGPoint(x: 9, y: 0))
                path.addLine(to: CGPoint(x: 12, y: 2.6))
                path.addLine(to: CGPoint(x: 22, y: 2.6))
                path.addQuadCurve(to: CGPoint(x: 24, y: 4.6), control: CGPoint(x: 24, y: 2.6))
                path.addLine(to: CGPoint(x: 24, y: 12))
                path.addLine(to: CGPoint(x: 0, y: 12))
                path.closeSubpath()
            }
            .fill(cover)
            RoundedRectangle(cornerRadius: 1.4)
                .fill(paper)
                .frame(width: 21, height: 9)
                .offset(x: 1.5, y: 4)
            RoundedRectangle(cornerRadius: 1.8)
                .fill(cover)
                .frame(width: 24, height: 16)
                .offset(y: 6)
        }
        .frame(width: 24, height: 22)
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
