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
private struct FavoriteCloudFolder: Identifiable, Codable, Hashable {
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

/// 全新「文件来源」页（参考文件来源卡片 Hub 风格）：
/// - 顶部「我的设备 / 我的收藏」下划线切换 + 右上角「帮助」
/// - 已登录网盘以独立圆角卡片展示，点击直接浏览目录并扫描，右侧 ⋮ 菜单支持重新登录、检测连接、删除账号
/// - 底部「+ 添加文件来源」直接呼出原生登录页（123 / 光鸭 / WebDAV）
public struct CloudTabView: View {
    public let onScanFinished: () -> Void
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
                    NavigationLink {
                        CloudDirectoryBrowserView(
                            account: acct,
                            initialFavorite: nil,
                            onFavoritesChanged: { favorites = CloudFavoritesStore.load() },
                            onScanFinished: onScanFinished
                        )
                        .onAppear {
                            store.activeAccountId = acct.id
                        }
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
                            NavigationLink {
                                CloudDirectoryBrowserView(
                                    account: acct,
                                    initialFavorite: fav,
                                    onFavoritesChanged: { favorites = CloudFavoritesStore.load() },
                                    onScanFinished: onScanFinished
                                )
                                .onAppear { store.activeAccountId = acct.id }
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
    let initialFavorite: FavoriteCloudFolder?
    let onFavoritesChanged: () -> Void
    let onScanFinished: () -> Void

    @State private var store = AccountStore.shared
    @State private var pathStack: [(id: String, name: String)] = []
    @State private var knownFolderParents: [String: String] = [:]
    @State private var entries: [CloudEntry] = []
    @State private var selectedIds: Set<String> = []
    @State private var loading = false
    @State private var errorMsg: String?
    @State private var loadEpoch = 0
    @State private var favorites: [FavoriteCloudFolder] = CloudFavoritesStore.load()
    @State private var settings = AppSettings.shared
    @State private var archivePrompt: ArchivePrompt?
    @State private var showingArchivePicker = false
    @State private var archiveOpenRequest: ArchiveTargetDirectory?
    @State private var usesFavoriteShortcut = false

    private enum ArchivePrompt {
        case set(ArchiveTargetDirectory)
        case clear(ArchiveTargetDirectory)
        case openFailed(String)
        case restricted

        var title: String {
            switch self {
            case .set: return "设置归档目标"
            case .clear: return "清除归档目标"
            case .openFailed: return "无法打开归档目标"
            case .restricted: return "无法设为归档目标"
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

    private var isAccountRoot: Bool { pathStack.count == 1 }
    private var isOpeningArchive: Bool { archiveOpenRequest != nil }
    private var defaultRootId: String { account.provider.rootId }

    private var currentFolder: (id: String, name: String) {
        pathStack.last ?? (defaultRootId, account.label)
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
        ZStack {
            VStack(spacing: 0) {
                // 面包屑导航条
                if pathStack.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(pathStack.enumerated()), id: \.offset) { idx, seg in
                                Button(seg.name) {
                                    browse(Array(pathStack.prefix(idx + 1)))
                                }
                                .font(.caption.weight(idx == pathStack.count - 1 ? .semibold : .medium))
                                .foregroundStyle(idx == pathStack.count - 1 ? Color(.label) : MMTheme.accent)
                                if idx < pathStack.count - 1 {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(Color(.tertiaryLabel))
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                    .background(Color(.secondarySystemGroupedBackground))
                }

                if let errorMsg {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(MMTheme.redErr)
                        Text(errorMsg).font(.footnote).foregroundStyle(MMTheme.redErr)
                        Spacer()
                        Button("重试") { Task { await loadCurrent() } }
                            .font(.caption.weight(.medium))
                    }
                    .padding(12)
                    .background(MMTheme.redErr.opacity(0.1))
                }

                if !isAccountRoot, usableArchiveTarget?.folderId == currentFolder.id {
                    Label("当前为归档目标目录", systemImage: "archivebox.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(MMTheme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 5)
                        .background(MMTheme.accent.opacity(0.08))
                }

                if isAccountRoot {
                    archiveTargetCard
                        .padding(.leading, 12)
                        .padding(.trailing, 8)
                        .padding(.vertical, 4)
                        .background(MMTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }

                List {
                    Section {
                        if pathStack.count > 1 {
                            Button {
                                navigateUp()
                            } label: {
                                HStack(spacing: 12) {
                                    Label("返回上一级", systemImage: "arrow.turn.up.left")
                                        .font(.subheadline.weight(.medium))
                                    Spacer()
                                    Text(pathStack[pathStack.count - 2].name)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        if loading && entries.isEmpty {
                            ProgressView("正在读取目录…")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                        } else if entries.isEmpty && errorMsg == nil {
                            ContentUnavailableView("空目录", systemImage: "folder",
                                                   description: Text("当前目录下没有文件或子文件夹。"))
                        } else {
                            ForEach(entries) { entry in
                                if entry.isDir {
                                    folderRow(entry)
                                } else {
                                    entryLabel(entry, isArchive: false)
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .refreshable {
                    if !isOpeningArchive { await loadCurrent() }
                }

                HStack(spacing: 12) {
                    if !selectedIds.isEmpty {
                        Button("清空勾选") { selectedIds.removeAll() }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(currentPathLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        startScan()
                    } label: {
                        Text(selectedIds.isEmpty ? "扫描当前目录" : "扫描已选 (\(selectedIds.count))")
                            .fontWeight(.semibold)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(MMTheme.accent, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .disabled(BackgroundScanManager.shared.isScanning || isOpeningArchive || loading || errorMsg != nil)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.bar)
            }


        }
        .softTopScrollEdge()
        .navigationTitle(currentFolder.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(pathStack.count > 1)
        .sheet(isPresented: $showingArchivePicker) {
            LibraryDestinationSheet(accountId: account.id) { folderId, displayPath in
                saveArchiveTarget(.init(folderId: folderId, displayPath: displayPath))
            }
        }
        .alert(archivePrompt?.title ?? "归档目标", isPresented: Binding(
            get: { archivePrompt != nil },
            set: { if !$0 { archivePrompt = nil } }
        ), presenting: archivePrompt) { prompt in
            switch prompt {
            case .set(let target):
                Button("设为归档目标") { saveArchiveTarget(target) }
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
            if pathStack.count > 1 {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        navigateUp()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.body.weight(.semibold))
                            Text("上一级")
                                .font(.subheadline.weight(.medium))
                        }
                        .foregroundStyle(Color(.label))
                    }
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    toggleFavoriteCurrent()
                } label: {
                    Image(systemName: isCurrentFavorited ? "star.fill" : "star")
                        .foregroundStyle(isCurrentFavorited ? MMTheme.accent : .primary)
                }
                Button {
                    Task { await loadCurrent() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isOpeningArchive)

            }
        }
        .task {
            if pathStack.isEmpty {
                let rootId = defaultRootId
                if let fav = initialFavorite, fav.folderId != rootId {
                    usesFavoriteShortcut = true
                    pathStack = [(rootId, account.label), (fav.folderId, fav.folderName)]
                } else {
                    pathStack = [(rootId, account.label)]
                }
            }
            await loadCurrent()
        }

        .task(id: archiveOpenRequest) {
            guard let target = archiveOpenRequest else { return }
            await openArchiveTarget(target)
        }
        .onDisappear { archiveOpenRequest = nil }
    }

    private var archiveTargetCard: some View {
        HStack(spacing: 4) {
            Button {
                if let target = usableArchiveTarget {
                    archiveOpenRequest = target
                } else {
                    showingArchivePicker = true
                }
            } label: {
                HStack(spacing: 12) {
                    archiveFolderIcon
                    VStack(alignment: .leading, spacing: 3) {
                        Text("归档目标")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(archiveTarget?.isInDuplicateRetentionZone == true
                             ? "重复保留区 · 请重新选择" : (archiveTarget?.displayPath ?? "未设置"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if isOpeningArchive {
                        ProgressView().controlSize(.small)
                    } else {
                        if archiveTarget == nil {
                            Text("选择目录")
                                .font(.subheadline)
                                .foregroundStyle(MMTheme.accent)
                                .lineLimit(1)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(MMTheme.accent)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isOpeningArchive)

            if let target = archiveTarget {
                Menu {
                    Button("更换归档目标", systemImage: "folder.badge.plus") {
                        showingArchivePicker = true
                    }
                    Button(role: .destructive) {
                        archivePrompt = .clear(target)
                    } label: {
                        Label("清除此账号的归档目标", systemImage: "folder.badge.minus")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("管理归档目标")
                .disabled(isOpeningArchive)
            }
        }
    }

    private var archiveFolderIcon: some View {
        Image(systemName: "archivebox.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(MMTheme.accent, in: RoundedRectangle(cornerRadius: 7))
    }

    private func folderRow(_ entry: CloudEntry) -> some View {
        let isArchive = usableArchiveTarget?.folderId == entry.fileId
        let isSelected = selectedIds.contains(entry.fileId)
        return HStack(spacing: 8) {
            Button {
                if isSelected { selectedIds.remove(entry.fileId) }
                else { selectedIds.insert(entry.fileId) }
            } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? MMTheme.accent : .secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isSelected ? "取消勾选 \(entry.fileName)" : "勾选 \(entry.fileName) 用于扫描")
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])

            Button {
                knownFolderParents[entry.fileId] = currentFolder.id
                browse(pathStack + [(entry.fileId, entry.fileName)])
            } label: {
                entryLabel(entry, isArchive: isArchive)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .disabled(isOpeningArchive)
        .listRowBackground(isArchive ? MMTheme.accent.opacity(0.06) : Color(uiColor: .secondarySystemGroupedBackground))
        .swipeActions(allowsFullSwipe: false) { archiveActions(for: entry) }
        .contextMenu { archiveActions(for: entry) }
    }

    private func entryLabel(_ entry: CloudEntry, isArchive: Bool) -> some View {
        HStack(spacing: 10) {
            if isArchive {
                archiveFolderIcon
            } else {
                Image(systemName: entry.isDir ? "folder.fill" : (MediaParser.isVideo(entry.fileName) ? "film" : "doc"))
                    .foregroundStyle(entry.isDir ? MMTheme.accent : .secondary)
                    .frame(width: 26)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.fileName)
                    .font(.subheadline.weight(isArchive ? .semibold : .regular))
                    .lineLimit(2)
                if !entry.isDir && entry.size > 0 {
                    Text(AppDirs.formatSize(entry.size))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if isArchive {
                Text("归档目标")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(MMTheme.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(MMTheme.accent.opacity(0.14), in: Capsule())
                    .fixedSize()
            }
            if entry.isDir {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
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
                Label("清除此账号的归档目标", systemImage: "folder.badge.minus")
            }
            .disabled(isOpeningArchive || loading || errorMsg != nil)
        } else if inRetention {
            Button("不可设为归档目标", systemImage: "lock") {
                archivePrompt = .restricted
            }
        } else {
            Button("设为归档目标", systemImage: "archivebox") {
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
        guard isAccountRoot, let connectedAccount = store.get(id: account.id) else { return }
        do {
            let drive = try store.buildDrive(for: connectedAccount)
            let result = try await ArchiveFolderRoute.read(target, drive: drive, rootName: connectedAccount.label)
            try Task.checkCancellation()
            guard isAccountRoot, archiveTarget == target, store.get(id: account.id) == connectedAccount else { return }
            loadEpoch += 1
            pathStack = result.path
            for (parent, child) in zip(result.path, result.path.dropFirst()) {
                knownFolderParents[child.id] = parent.id
            }
            entries = sortedEntries(result.entries)
            selectedIds.removeAll()
            loading = false
            errorMsg = nil
        } catch {
            guard !Task.isCancelled, archiveTarget == target, isAccountRoot else { return }
            if let urlError = error as? URLError, urlError.code == .cancelled { return }
            archivePrompt = .openFailed(error.localizedDescription)
        }
    }

    private func browse(_ path: [(id: String, name: String)]) {
        guard !isOpeningArchive else { return }
        loadEpoch += 1
        pathStack = path
        if path.count == 1 { usesFavoriteShortcut = false }
        selectedIds.removeAll()
        entries = []
        errorMsg = nil
        loading = true
        Task { await loadCurrent() }
    }

    private func navigateUp() {
        guard pathStack.count > 1 else { return }
        browse(Array(pathStack.dropLast()))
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

    private func sortedEntries(_ values: [CloudEntry]) -> [CloudEntry] {
        values.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir && !b.isDir }
            return a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
        }
    }

    private func loadCurrent() async {
        loadEpoch += 1
        let epoch = loadEpoch
        loading = true
        errorMsg = nil
        do {
            let drive = try store.buildDrive(for: account)
            let list = try await drive.list(folderId: currentFolder.id)
            guard epoch == loadEpoch else { return }
            entries = sortedEntries(list)
            selectedIds.formIntersection(list.filter(\.isDir).map(\.fileId))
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
        let currentRoot = PlanRoot(folderId: cur.id, name: cur.name, parentId: knownFolderParents[cur.id])
        let picked: [PlanRoot]
        if selectedIds.isEmpty {
            picked = [currentRoot]
        } else {
            picked = entries
                .filter { $0.isDir && selectedIds.contains($0.fileId) }
                .map { PlanRoot(folderId: $0.fileId, name: $0.fileName, parentId: $0.parentFileId ?? cur.id) }
        }
        guard !picked.isEmpty else { return }
        selectedIds.removeAll()
        BackgroundScanManager.shared.startScan(account: account, roots: picked)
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
