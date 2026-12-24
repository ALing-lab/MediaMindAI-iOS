import Combine
import SwiftUI
import UIKit
import Observation

/// 两个页面共用一次加载及解码。只等待入场所需的缩略图，扫描任务不等待网络。
@Observable @MainActor
final class ScanPoster {
    private static let slots = AsyncSemaphore(value: 4)
    private(set) var image: UIImage?
    private(set) var canEnter = false
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?

    let size: CardPosterSize

    init(path: String?, size: CardPosterSize, event: Scanner.MergeEvent? = nil) {
        self.size = size
        guard path?.isEmpty == false || event != nil else { canEnter = true; return }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.canEnter = true
        }
        request = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await Self.slots.acquire()
            let poster = await Self.load(path, size: size, event: event)
            await Self.slots.release()
            guard !Task.isCancelled, let self else { return }
            self.timeout?.cancel()
            self.image = poster
            self.canEnter = true
        }
    }

    deinit {
        request?.cancel()
        timeout?.cancel()
    }

    private static func load(_ path: String?, size: CardPosterSize, event: Scanner.MergeEvent?) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        func thumbnail(_ path: String?) async -> UIImage? {
            guard !Task.isCancelled, let path, !path.isEmpty,
                  let url = AppSettings.shared.imageUrl(path: path, size: size.token) else { return nil }
            let loader = TmdbImageLoader.shared
            let bytes: Data?
            if let hit = await loader.cachedCardPoster(url.absoluteString, sufficientOnly: true) {
                bytes = hit.data
            } else {
                bytes = await loader.load(urlString: url.absoluteString)
            }
            guard !Task.isCancelled, let bytes else { return nil }
            return await loader.preparedImage(bytes, url: url.absoluteString)
        }
        if let event, event.incoming.kind == "tv", let season = event.season {
            let meta = await TmdbClient.shared.seasonMeta(tvId: event.incoming.tmdbID, season: season)
            if let artwork = await thumbnail(meta?.posterPath) { return artwork }
        }
        if let artwork = await thumbnail(path) { return artwork }
        guard !Task.isCancelled, let event, event.incoming.kind == "movie" else { return nil }
        let movie = await TmdbClient.shared.movieDetails(id: event.incoming.tmdbID)
        guard movie?.posterPath != path else { return nil }
        return await thumbnail(movie?.posterPath)
    }
}

/// 只有可见卡片实际接收合并动画才需要季海报或电影详情。多窗口共用一次加载。
@MainActor
final class ScanMergeNotice {
    let event: Scanner.MergeEvent
    private let size: CardPosterSize
    private(set) lazy var thumbnail = ScanPoster(path: event.poster, size: size, event: event)

    init(event: Scanner.MergeEvent, size: CardPosterSize) {
        self.event = event
        self.size = size
    }
}

/// Each scan is independent of its presentation and keeps only provisional work metadata.
@Observable
@MainActor
final class BackgroundScanSession: Identifiable {
    nonisolated let id = UUID()
    let account: DriveAccount
    let binding: String
    let roots: [PlanRoot]
    let source: String
    weak var window: NSObject?
    private(set) var progressText = "正在连接网盘…"
    private(set) var progress: [ScanStageProgress.Stage: ScanStageProgress] = [:]
    private(set) var isChecking = false
    fileprivate let pauseGate = ScanPauseGate()
    fileprivate enum State { case running, paused, cancelling, complete, dismissed }
    fileprivate var state = State.running
    var isPaused: Bool { state == .paused }
    var isCancelling: Bool { state == .cancelling }
    var isComplete: Bool { state == .complete }
    var isDismissed: Bool { state == .dismissed }
    private(set) var works: [Scanner.RecognizedWork] = []
    // 首次识别决定顺序，目录核对、版本和季信息只更新原卡。
    struct ScanArrival: Identifiable {
        static let limit = 4
        let id = UUID()
        let enteredAt = CACurrentMediaTime()
        let identity: Scanner.RecognizedWork.Identity
        var title: String
        let thumbnail: ScanPoster
        var subtitle: String
        var badge: String?
        var status = "已识别"
    }
    private(set) var recentArrivals: [ScanArrival] = []

    private var thumbnailSize: CardPosterSize {
        BackgroundScanManager.shared.progressSessions(in: window).contains { $0.id == id } ? .scan : .list
    }

    let mergeEvents = PassthroughSubject<ScanMergeNotice, Never>()
    @ObservationIgnored private(set) var thumbnails: [Scanner.RecognizedWork.Source: ScanPoster] = [:]
    @ObservationIgnored private var thumbnailOrder: [Scanner.RecognizedWork.Source] = []

    fileprivate func merge(_ event: Scanner.MergeEvent) {
        guard state == .running, !Task.isCancelled else { return }
        let target = seriesTargets[event.target] ?? event.target
        if event.target != event.incoming {
            // 识别和目录核对可能按不同顺序报告同一合集，不能把主卡再合并到自己。
            guard target != event.incoming, seriesTargets[event.incoming] == nil, titles.contains(target) else { return }
            seriesTargets[event.incoming] = target
            liveSummary.merge(event.incoming, into: target)
            works.removeAll { $0.identity == event.incoming }
            recentArrivals.removeAll { $0.identity == event.incoming }
            publishLiveCounts()
        }
        // 合并提示仅供预览页的原卡播放，不插入扫描列表。
        let notice = Scanner.MergeEvent(target: target, incoming: event.incoming, title: event.title,
                                        poster: event.poster, detail: event.detail, season: event.season, isVersion: event.isVersion)
        mergeEvents.send(.init(event: notice, size: thumbnailSize))
    }

    @ObservationIgnored private var seen = Set<Scanner.RecognizedWork.Source>()
    @ObservationIgnored private var collections: [Int: Scanner.RecognizedWork.Identity] = [:]
    @ObservationIgnored private var seriesTargets: [Scanner.RecognizedWork.Identity: Scanner.RecognizedWork.Identity] = [:]
    @ObservationIgnored private var titles = Set<Scanner.RecognizedWork.Identity>()
    // 仅记录事件时间，动画由各窗口的预览页独立处理。
    @ObservationIgnored private(set) var recognizedAt: [Scanner.RecognizedWork.Source: TimeInterval] = [:]
    private(set) var completedPlanID: String?
    private(set) var report: ScanCompletionReport?
    @ObservationIgnored private var liveSummary = Scanner.LiveSummary()
    // 会话结束时释放作品明细，保留最后一组数字直到完成报告就绪。
    private(set) var liveCounts = (recognized: 0, ready: 0, pending: 0)

    private func publishLiveCounts() {
        let counts = (works.count, liveSummary.ready, liveSummary.pending)
        if counts != liveCounts { liveCounts = counts }
    }

    fileprivate func updateRows(_ rows: [Scanner.LiveResult]) {
        guard state == .running, !Task.isCancelled else { return }
        var recent = recentArrivals
        var changed = false
        for row in rows {
            let key = seriesTargets[row.identity] ?? row.identity
            let known = titles.contains(key) || liveSummary.hasResult(for: key)
            let counts = liveSummary.record(row, as: key)
            let parts = max(row.parts, counts.movies.count)
            let index = key.tmdbID > 0 ? recent.firstIndex { $0.identity == key } : nil
            // 已滚出窗口的作品仍累计统计，但不因迟到的目录结果再次入场。
            if index == nil && known { continue }
            var arrival = index.map { recent[$0] } ?? ScanArrival(identity: key, title: row.title,
                thumbnail: ScanPoster(path: row.poster, size: thumbnailSize), subtitle: "")
            if parts > 1 {
                arrival.title = row.seriesName ?? arrival.title
                arrival.badge = "\(parts) 部"
            } else if row.multipleVersions { arrival.badge = "多版本" }
            arrival.subtitle = [parts > 1 ? "系列" : row.year, "\(counts.files) 个文件"]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            arrival.status = counts.needsReview ? "待确认" : (counts.ready ? "可整理" : "已识别")
            if let index {
                let old = recent[index]
                guard old.subtitle != arrival.subtitle || old.status != arrival.status ||
                        old.title != arrival.title || old.badge != arrival.badge else { continue }
                recent[index] = arrival
            } else {
                recent.append(arrival)
                if recent.count > ScanArrival.limit { recent.removeFirst() }
            }
            changed = true
        }
        if changed { recentArrivals = recent }
        publishLiveCounts()
    }

    /// 仅在结果页可见时生成一次摘要。离页取消不影响已提交的计划。
    func loadReport() async {
        guard report == nil, isComplete, let completedPlanID else { return }
        let peers = PlanAndTaskStore.shared.pendingPlans(accountId: account.id)
        guard let plan = peers.first(where: { $0.id == completedPlanID && $0.scanBinding == binding }) else {
            // 另一个窗口可能已提交或移除计划，不能沿用过期的作品入口。
            progressText = "没有待预览的作品"
            return
        }
        let value = await ScanCompletionReport.build(for: plan, peers: peers, grouped: true)
        guard !Task.isCancelled, isComplete else { return }
        report = value
    }

    init(account: DriveAccount, binding: String, roots: [PlanRoot], window: NSObject?) {
        self.account = account
        self.binding = binding
        self.roots = roots
        source = roots.map(\.name).joined(separator: "、")
        self.window = window
    }

    fileprivate func finish(_ plan: ScrapePlan) {
        let notify = (state == .running || state == .paused) && !Task.isCancelled
        completedPlanID = plan.id
        progressText = PreviewWorkspaceScope.summary(plan.groups)
        state = .complete
        if notify { AppHaptics.scanCompleted() }
    }

    fileprivate func endSession() {
        if !isComplete { state = .dismissed }
        // 多账号页面可能仍在显示，及时释放临时作品和去重记录。
        works.removeAll()
        recentArrivals.removeAll()
        liveSummary = Scanner.LiveSummary()
        seen.removeAll()
        titles.removeAll()
        collections.removeAll()
        seriesTargets.removeAll()
        recognizedAt.removeAll()
        thumbnails.removeAll()
        thumbnailOrder.removeAll()
    }

    fileprivate func recognize(_ work: Scanner.RecognizedWork) {
        guard state == .running, seen.insert(work.id).inserted else { return }
        guard work.identity.tmdbID <= 0 || titles.insert(work.identity).inserted else { return }
        if let collection = work.collectionID, collection > 0 {
            if let first = collections[collection] {
                merge(.init(target: first, incoming: work.identity, title: work.title,
                            poster: work.posterPath, detail: "合并至系列"))
                return
            }
            collections[collection] = work.identity
        }
        let thumbnail = ScanPoster(path: work.posterPath, size: thumbnailSize)
        thumbnails[work.id] = thumbnail
        thumbnailOrder.append(work.id)
        // 长列表只保留最近的解码结果，旧卡片仍可使用图片加载器的内存和磁盘缓存。
        if thumbnailOrder.count > 24 { thumbnails[thumbnailOrder.removeFirst()] = nil }
        recognizedAt[work.id] = CACurrentMediaTime()
        works.append(work)
        publishLiveCounts()
        let subtitle = [work.year, work.sourceLabel].filter { !$0.isEmpty }.joined(separator: " · ")
        if !liveSummary.hasResult(for: work.identity) {
            let arrival = ScanArrival(identity: work.identity, title: work.title, thumbnail: thumbnail, subtitle: subtitle)
            recentArrivals = Array(recentArrivals.suffix(ScanArrival.limit - 1)) + [arrival]
        }
        progressText = "已识别 \(works.count) 部 · \(work.title)"
    }

    fileprivate func update(_ value: ScanStageProgress) {
        guard state == .running, !Task.isCancelled, progress[value.stage] != value else { return }
        progress[value.stage] = value
        if value.stage == .checking && !isChecking { isChecking = true }
        let text: String
        switch value.stage {
        case .reading:
            text = works.isEmpty ? "正在扫描目录与文件结构" : "已识别 \(works.count) 部 · 已读 \(value.completed) 个目录"
        case .recognizing:
            text = works.last.map { "已识别《\($0.title)》" } ?? "正在识别影片信息"
        case .checking:
            switch value.completed {
            case 0: text = "正在核对源文件…"
            case 1: text = "正在核对匹配和原有选择…"
            case 2: text = "正在核对预整理计划与归档规则"
            default: text = value.isComplete ? "扫描完成" : "正在保存扫描计划…"
            }
        }
        if progressText != text { progressText = text }
    }
}

/// 返回目录或切换底栏只隐藏进度；取消以唯一运行 ID 为准。
@Observable
@MainActor
public final class BackgroundScanManager {
    public static let shared = BackgroundScanManager()
    private static let maxSessions = 3
    private(set) var sessions: [BackgroundScanSession] = []
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]

    @MainActor final class PolicyRequest: Identifiable {
        nonisolated let id: UUID
        let account: DriveAccount
        let binding: String
        let roots: [PlanRoot]
        let options: [ScanPolicyOption]
        weak var window: NSObject?

        init(session: BackgroundScanSession, options: [ScanPolicyOption]) {
            id = session.id
            account = session.account
            binding = session.binding
            roots = session.roots
            window = session.window
            self.options = options
        }
    }

    struct Failure: Identifiable {
        let id = UUID()
        weak var window: NSObject?
        let title: String
        let text: String
    }

    // 各窗口只保留自己打开时的扫描。完成后可继续查看，不占用扫描队列。
    private struct Presentation {
        weak var window: NSObject?
        let sessions: [BackgroundScanSession]
    }

    private var presentations: [ObjectIdentifier: Presentation] = [:]
    private var failures: [Failure] = []
    private var policyRequests: [PolicyRequest] = []
    public var policyOptions: [ScanPolicyOption] { policyRequests.filter { $0.window != nil }.flatMap(\.options) }
    public var isScanning: Bool { !sessions.isEmpty }

    private init() {}

    func session(accountId: String) -> BackgroundScanSession? {
        sessions.first { $0.account.id == accountId }
    }

    func showsProgress(in scene: NSObject) -> Bool {
        presentations[ObjectIdentifier(scene)]?.window === scene
    }

    func showProgress(in window: NSObject?, accountId: String? = nil) {
        guard let window else { return }
        presentations = presentations.filter { $0.value.window != nil }
        presentations[ObjectIdentifier(window)] = Presentation(
            window: window, sessions: accountId.map { id in sessions.filter { $0.account.id == id } } ?? sessions
        )
    }

    func hideProgress(in window: NSObject?) {
        if let window { presentations.removeValue(forKey: ObjectIdentifier(window)) }
    }

    func progressSessions(in window: NSObject?) -> [BackgroundScanSession] {
        guard let window, let page = presentations[ObjectIdentifier(window)], page.window === window else { return [] }
        return page.sessions
    }

    func policyRequest(in window: NSObject) -> PolicyRequest? {
        policyRequests.first { $0.window === window }
    }

    func dismissPolicy(_ request: PolicyRequest) {
        policyRequests.removeAll { $0.id == request.id || $0.window == nil }
    }

    func choosePolicy(_ option: String, for request: PolicyRequest) {
        guard policyRequests.contains(where: { $0.id == request.id }),
              let choice = request.options.first(where: { $0.id == option }) else { return }
        dismissPolicy(request)
        startScan(account: request.account, roots: request.roots, policyChoice: option,
            window: request.window, expectedBinding: request.binding, expectedPolicy: choice.snapshot)
    }

    func failure(in window: NSObject) -> Failure? { failures.first { $0.window === window } }

    func dismissFailure(_ failure: Failure) {
        failures.removeAll { $0.id == failure.id || $0.window == nil }
    }

    private func reportFailure(_ text: String, window: NSObject?, title: String = "扫描失败") {
        guard let window else { return }
        failures.removeAll { $0.window == nil }
        failures.append(Failure(window: window, title: title, text: text))
    }

    @discardableResult
    public func startScan(account: DriveAccount, roots: [PlanRoot], policyChoice: String? = nil,
                          window: NSObject? = nil, expectedBinding: String? = nil, expectedPolicy: PlanPolicySnapshot? = nil) -> Bool {
        if session(accountId: account.id) != nil {
            showProgress(in: window, accountId: account.id)
            return false
        }
        if let reason = ScanPlanUpdater.scanBlockReason(accountId: account.id) {
            reportFailure(reason, window: window, title: "请稍后扫描")
            return false
        }
        guard sessions.count < Self.maxSessions else {
            reportFailure("最多同时扫描 \(Self.maxSessions) 个账号，请等待其中一项完成", window: window)
            return false
        }
        guard let current = AccountStore.shared.get(id: account.id), current.provider == account.provider else {
            reportFailure("找不到此网盘账号，请重新打开目录", window: window)
            return false
        }
        let binding = AccountStore.shared.approvalBinding(for: account.id)
        guard expectedBinding == nil || binding == expectedBinding else {
            reportFailure("网盘登录或连接地址已变化，请重新打开目录后再扫描", window: window)
            return false
        }
        policyRequests.removeAll { $0.account.id == current.id || $0.window == nil }
        let session = BackgroundScanSession(account: current, binding: binding, roots: roots, window: window)
        sessions.append(session)
        showProgress(in: window, accountId: current.id)

        tasks[session.id] = Task { [session] in
            defer {
                tasks[session.id] = nil
                sessions.removeAll { $0.id == session.id }
                session.endSession()
                presentations = presentations.filter { _, page in
                    page.window != nil && (page.sessions.isEmpty || page.sessions.contains { !$0.isDismissed })
                }
            }
            do {
                try Task.checkCancellation()
                let drive = try AccountStore.shared.buildDrive(for: session.account)
                guard drive.approvalBinding == session.binding,
                      AccountStore.shared.approvalBinding(for: session.account.id) == session.binding else {
                    throw DriveError.invalidInput("网盘登录或连接地址已变化，请重新打开目录后再扫描")
                }
                let plan = try await ScanPlanUpdater.scan(roots: roots, drive: drive, policyChoice: policyChoice,
                    expectedPolicy: expectedPolicy, pauseGate: session.pauseGate,
                    onStageProgress: { [weak session] in session?.update($0) },
                    onMerge: { [weak session] event in session?.merge(event) },
                    onResults: { [weak session] rows in session?.updateRows(rows) },
                    onRecognition: { [weak session] work in session?.recognize(work) })
                session.finish(plan)
            } catch let conflict as ScanPolicyConflict {
                if !Task.isCancelled, session.window != nil {
                    policyRequests.append(PolicyRequest(session: session, options: conflict.options))
                }
            } catch {
                if !Task.isCancelled {
                    reportFailure("\(session.account.label)：\(error.localizedDescription)", window: session.window)
                }
            }
        }
        return true
    }

    func rescan(_ previous: BackgroundScanSession, in window: NSObject?) {
        guard let window, previous.isComplete, session(accountId: previous.account.id) == nil else { return }
        let page = progressSessions(in: window)
        guard page.contains(where: { $0.id == previous.id }),
              startScan(account: previous.account, roots: previous.roots, window: window, expectedBinding: previous.binding),
              let fresh = session(accountId: previous.account.id) else { return }
        let updated = page.map { $0.id == previous.id ? fresh : $0 }
        presentations[ObjectIdentifier(window)] = Presentation(window: window, sessions: updated)
    }

    func togglePause(id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }), !session.isCancelling, !session.isComplete else { return }
        if session.isPaused {
            session.state = .running
            session.pauseGate.resume()
        } else {
            session.pauseGate.pause()
            session.state = .paused
        }
    }

    func cancel(id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }), !session.isCancelling else { return }
        session.state = .cancelling
        tasks[id]?.cancel()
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

@MainActor @Observable
private final class CloudFavoritesStore {
    static let shared = CloudFavoritesStore()
    var folders = CloudFavoritesStore.load() {
        didSet {
            if let data = try? JSONEncoder().encode(folders) {
                UserDefaults.standard.set(data, forKey: Self.key)
            }
        }
    }

    private static let key = "cloud_favorite_folders_v1"

    private static func load() -> [FavoriteCloudFolder] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([FavoriteCloudFolder].self, from: data) else {
            return []
        }
        return list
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
    var window: NSObject? = nil
    let account: DriveAccount
    let favorite: FavoriteCloudFolder?
    var archiveSelection: ArchiveDirectorySelection? = nil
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

private struct CloudFolderLocation: Hashable {
    let id: String
    let name: String
    var favorite: FavoriteCloudFolder? = nil
}

/// 归档捷径会核实每级路径并读到目标内容。上级页已挂载时也应使用这次读取，
/// 而普通上滑、回退和取消手势不改变版本，不触发额外的云盘请求。
@MainActor @Observable
final class CloudDirectoryReads {
    private var revisions: [String: Int] = [:]
    @ObservationIgnored private var entries: [String: [CloudEntry]] = [:]

    func revision(_ id: String) -> Int { revisions[id] ?? 0 }
    func take(_ id: String) -> [CloudEntry]? { entries.removeValue(forKey: id) }
    func provide(_ listing: [CloudEntry], for id: String) {
        entries[id] = listing
        revisions[id, default: 0] += 1
    }
}

/// 手机和宽屏布局共用同一组目录页面。路径包含根目录，
/// 从收藏直达子目录时可以先退回账号根目录。
struct CloudFolderRoute: Hashable {
    private final class Session {
        let request: CloudDirectoryRequest
        let binding: String
        let reads: CloudDirectoryReads

        @MainActor init(_ request: CloudDirectoryRequest) {
            self.request = request
            reads = CloudDirectoryReads()
            binding = AccountStore.shared.approvalBinding(for: request.account.id)
        }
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

    private static func routes(_ trail: ArraySlice<CloudFolderLocation>, in session: Session) -> [Self] {
        trail.indices.map { Self(session: session, trail: trail[...$0]) }
    }

    @MainActor static func initial(_ request: CloudDirectoryRequest) -> [Self] {
        let account = request.account
        var trail = [CloudFolderLocation(id: account.provider.rootId, name: account.label)]
        if let fav = request.favorite, fav.folderId != account.provider.rootId {
            trail.append(.init(id: fav.folderId, name: fav.folderName, favorite: fav))
        }
        return routes(trail[...], in: Session(request))
    }

    @MainActor
    func page(close: @escaping () -> Void, navigate: @escaping ([Self]) -> Void) -> some View {
        let request = session.request
        return CloudDirectoryBrowserView(window: request.window, account: request.account, binding: session.binding, pathStack: Array(trail),
            archiveSelection: request.archiveSelection, close: close,
            browse: { navigate(Self.routes($0[...], in: session)) },
            reads: session.reads,
            openResolved: { route in
                guard let root = trail.first, let target = route.path.last else { return }
                session.reads.provide(route.entries, for: target.id)
                let children = route.path.dropFirst().map { CloudFolderLocation(id: $0.id, name: $0.name) }
                navigate(Self.routes(([root] + children)[...], in: session))
            })
    }
}

extension CloudFolderRoute {
    typealias Navigate = (Self, [Self]) -> Void

    func back(using navigate: Navigate) {
        navigate(self, Self.routes(trail.dropLast(), in: session))
    }

    // 云盘主页只响应轻点。上级菜单严格使用本次浏览的目录路径。
    var parentNames: [String] {
        session.request.archiveSelection == nil ? trail.dropLast().map(\.name) : []
    }

    func returnTo(_ index: Int?, using navigate: Navigate) {
        guard let index else { navigate(self, []); return }
        guard trail.dropLast().indices.contains(index) else { return }
        navigate(self, Self.routes(trail.prefix(index + 1), in: session))
    }

    @MainActor
    func screen(navigate: @escaping Navigate) -> AnyView {
        let parents = parentNames
        let home = session.request.archiveSelection == nil ? MainTab.cloud.homeTitle : "整理策略"
        return AnyView(NavigationStack {
            page(close: { navigate(self, []) }, navigate: { navigate(self, $0) })
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if parents.isEmpty {
                            Button { back(using: navigate) } label: {
                                Image(systemName: "chevron.backward").fontWeight(.semibold)
                            }
                            .accessibilityLabel("返回" + (trail.dropLast().last?.name ?? home))
                        } else {
                            HierarchyBackButton(tapTitle: home, parents: parents, hint: "长按并滑动选择上级目录") { index in
                                returnTo(index, using: navigate)
                            }
                            .frame(width: 44, height: 44)
                        }
                    }
                }
                .accessibilityAction(.escape) { back(using: navigate) }
        }.tint(Color(uiColor: .label)))
    }
}

struct HierarchyBackButton: UIViewRepresentable {
    let tapTitle: String
    // 根页在前，显示时最近的上级排在首行。轻点以 nil 表示，由当前页面决定落点。
    let parents: [String]
    let hint: String
    let go: (Int?) -> Void

    func makeUIView(context: Context) -> BackButton {
        let button = BackButton(type: .system)
        button.setImage(UIImage(systemName: "chevron.backward",
                                withConfiguration: UIImage.SymbolConfiguration(weight: .semibold)), for: .normal)
        button.tintColor = .label
        button.isExclusiveTouch = true
        button.addAction(UIAction { [weak button] _ in button?.go?(nil) }, for: .primaryActionTriggered)
        return button
    }

    func updateUIView(_ button: BackButton, context: Context) {
        button.isEnabled = context.environment.isEnabled
        button.accessibilityLabel = "返回" + tapTitle
        button.accessibilityHint = hint
        button.go = go
        if button.menu == nil { button.installMenu() }
        guard button.parents != parents else { return }
        button.parents = parents
        button.accessibilityCustomActions = parents.indices.reversed().map { index in
            UIAccessibilityCustomAction(name: "返回上 \(parents.count - index) 级，\(parents[index])") { [weak button] _ in
                button?.go?(index)
                return true
            }
        }
    }

    final class BackButton: FeedbackMenuButton {
        var parents: [String] = []
        var go: ((Int?) -> Void)?
        func installMenu() {
            // 轻点仍走主操作，长按交给与设置行相同的 UIKit 菜单。
            setDeferredMenu { [weak self] in
                guard let self, isEnabled else { return [] }
                let trail = parents
                return trail.indices.reversed().map { index in
                    UIAction(title: trail[index]) { [weak self] _ in
                        guard let self, window != nil, isEnabled, menu != nil, parents == trail else { return }
                        go?(index)
                    }
                }
            }
        }
    }
}

/// 独立弹窗中的归档选择器也复用同一套目录转场。
struct CloudFolderNavigation: View {
    let close: () -> Void
    @State private var path: [CloudFolderRoute]

    init(request: CloudDirectoryRequest, close: @escaping () -> Void) {
        self.close = close
        _path = State(initialValue: CloudFolderRoute.initial(request))
    }

    var body: some View {
        TabPageContainer(home: AnyView(Color(uiColor: .systemBackground)), first: nil, atFirst: false,
                         onBack: close, makePage: { _, _ in AnyView(EmptyView()) },
                         directories: path) { route, next in
            guard path.last == route else { return }
            if next.isEmpty { close() } else { path = next }
        }
        .ignoresSafeArea()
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

    final class MenuButton: FeedbackMenuButton {
        var actions: [CloudAccountAction] = []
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
        button.isEnabled = context.environment.isEnabled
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
/// - 顶部「我的设备 / 我的收藏」下划线切换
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
    private let favorites = CloudFavoritesStore.shared
    @State private var showAddAccount = false
    @State private var reloginTarget: DriveAccount? = nil
    @State private var deleteTarget: (account: DriveAccount, binding: String)?
    @State private var renameTarget: DriveAccount? = nil
    @State private var renameDraft: String = "" 
    @State private var pingStatusByAccount: [String: String] = [:]
    @State private var pingingAccounts: Set<String> = []

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground).ignoresSafeArea()

            TopAmbientGlow(height: 170)

            List {
                HStack(spacing: 24) {
                    tabHeaderButton(title: "我的设备", tab: .devices)
                    tabHeaderButton(title: "我的收藏", tab: .favorites)
                    Spacer()
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 18, bottom: 11, trailing: 18))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

                if activeTab == .devices {
                    devicesSection
                } else {
                    favoritesSection
                        .listRowInsets(EdgeInsets(top: 7, leading: 18, bottom: 24, trailing: 18))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .softTopScrollEdge()
        .sheet(isPresented: $showAddAccount) {
            AddAccountSheet()
        }
        .sheet(item: $reloginTarget) { acct in
            NavigationStack {
                ProviderLoginForm(provider: acct.provider, targetAccountId: acct.id) {
                    pingStatusByAccount[acct.id] = nil
                    reloginTarget = nil
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { reloginTarget = nil }
                    }
                }
            }
        }
        .alert(
            "确认删除「\(deleteTarget?.account.label ?? "")」？",
            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            presenting: deleteTarget
        ) { target in
            Button("删除账号", role: .destructive) {
                let acct = target.account
                guard store.get(id: acct.id) == acct, store.approvalBinding(for: acct.id) == target.binding else { return }
                pingingAccounts.remove(acct.id)
                store.remove(id: acct.id)
                favorites.folders.removeAll { $0.accountId == acct.id }
                pingStatusByAccount.removeValue(forKey: acct.id)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("从本机移除账号、登录凭据和该账号的收藏，不会删除云盘中的文件。")
        }
        .alert(
            "自定义账号名称",
            isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
        ) {
            TextField("输入账号备注名（如：光鸭主号）", text: $renameDraft)
            Button("保存") {
                if let acct = renameTarget { store.rename(id: acct.id, label: renameDraft) }
                renameTarget = nil
            }
            .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {
                renameTarget = nil
            }
        } message: {
            Text("用于区分多个云盘账号，仅在本地显示。")
        }
    }

    private func open(account: DriveAccount, favorite: FavoriteCloudFolder?) {
        AppHaptics.navigationRowOpened()
        store.activeAccountId = account.id
        let request = CloudDirectoryRequest(account: account, favorite: favorite)
        openDirectory(request)
    }

    private func tabHeaderButton(title: String, tab: SourceTab) -> some View {
        let selected = activeTab == tab
        return DiscreteTabButton(value: tab, selection: $activeTab) {
            VStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                Capsule()
                    .fill(selected ? MMTheme.accent : Color.clear)
                    .frame(width: 22, height: 3)
            }
        }
    }

    // MARK: - 我的设备

    @ViewBuilder
    private var devicesSection: some View {
        let accounts = store.accounts
        let ids = accounts.map(\.id)
        ForEach(accounts) { acct in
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
                    .viewRequest(Binding(get: { pingingAccounts.contains(acct.id) }, set: { busy in
                        if !busy { pingingAccounts.remove(acct.id) }
                    })) { await testConnection(for: acct) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
            .moveDisabled(accounts.count < 2)
            .listRowInsets(EdgeInsets(top: 7, leading: 18, bottom: 7, trailing: 18))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
        .onMove { offsets, destination in
            store.moveAccounts(from: offsets, to: destination, displayedIDs: ids)
        }

        Button {
            AppHaptics.navigationRowOpened()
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
        .listRowInsets(EdgeInsets(top: 7, leading: 18, bottom: 24, trailing: 18))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private func accountMenu(for account: DriveAccount) -> some View {
        let actions = [
            CloudAccountAction("重命名", "pencil") {
                renameDraft = account.label
                renameTarget = account
            },
            CloudAccountAction("检测连接", "antenna.radiowaves.left.and.right") {
                pingingAccounts.insert(account.id)
            },
            CloudAccountAction("重新登录", "arrow.triangle.2.circlepath") {
                pingingAccounts.remove(account.id)
                reloginTarget = account
            },
            CloudAccountAction("删除账号", "trash", destructive: true) {
                guard deleteTarget == nil, store.get(id: account.id) == account else { return }
                deleteTarget = (account, store.approvalBinding(for: account.id))
            }
        ]
        CloudAccountMenuButton(actions: actions)
            .frame(width: 44, height: 44)
    }

    // MARK: - 我的收藏

    private var favoritesSection: some View {
        VStack(spacing: 12) {
            let accounts = Dictionary(store.accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let validFavs = favorites.folders.filter { accounts[$0.accountId] != nil }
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
                    if let acct = accounts[fav.accountId] {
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
                                AppHaptics.selectionChanged()
                                favorites.folders.removeAll { $0.id == fav.id }
                            } label: {
                                Image(systemName: "star.fill")
                                    .foregroundStyle(MMTheme.accent)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("取消收藏 \(fav.folderName)")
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
        if pingingAccounts.contains(acct.id) { return "正在检测连接…" }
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
        do {
            let drive = try store.buildDrive(for: acct)
            let ok = await drive.ping()
            guard !Task.isCancelled, store.get(id: acct.id) == acct else { return }
            pingStatusByAccount[acct.id] = ok ? "已连接 · 探测正常" : "连接失败，请尝试重新登录"
        } catch {
            guard !Task.isCancelled else { return }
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

/// 保留最近一次明确的拖动方向。回拖后即使停住，也不会因为仍超过阈值而退出。
struct DirectorySwipeDirection {
    private var pivot: CGFloat = 0
    private(set) var returningToOrigin = false

    mutating func track(_ distance: CGFloat) {
        let x = max(0, distance)
        if returningToOrigin {
            pivot = min(pivot, x)
            guard x - pivot >= 16 else { return }
        } else {
            pivot = max(pivot, x)
            guard pivot - x >= 16 else { return }
        }
        returningToOrigin.toggle()
        pivot = x
    }
}

enum DirectoryListMotion {
    // 所有目录共用同一距离。短甩可完成，回拉和微小抖动不能退出。
    static func shouldGoUp(distance: CGFloat, speed: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, distance >= 24, speed > -180 else { return false }
        return distance + speed * 0.16 >= min(width / 4, 150)
    }
}

/// 一次排序建立目录索引。切换归档目录时，绝大多数层级可以直接复用原数组。
struct CloudDirectoryListing: Sendable {
    let entries: [CloudEntry]
    private let folders: [String: Int]

    init(_ entries: [CloudEntry] = []) {
        self.entries = entries
        var index: [String: Int] = [:]
        for (i, entry) in entries.enumerated() where entry.isDir { index[entry.fileId] = i }
        folders = index
    }

    nonisolated static func sorted(_ values: [CloudEntry], foldersOnly: Bool, excluding sourceId: String?) async -> Self {
        let candidates = foldersOnly ? values.filter { $0.isDir && $0.fileId != sourceId } : values
        return Self(candidates.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir && !b.isDir }
            return a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
        })
    }

    func folder(_ id: String) -> CloudEntry? { folders[id].map { entries[$0] } }

    func visible(hiding id: String?) -> [CloudEntry] {
        guard let id, folders[id] != nil else { return entries }
        return entries.filter { !$0.isDir || $0.fileId != id }
    }
}

private struct CloudDirectoryBrowserView: View {
    let window: NSObject?
    let account: DriveAccount
    let binding: String
    let pathStack: [CloudFolderLocation]
    let archiveSelection: ArchiveDirectorySelection?
    let close: () -> Void
    let browse: ([CloudFolderLocation]) -> Void
    let reads: CloudDirectoryReads
    let openResolved: (ArchiveFolderRoute) -> Void
    @ReduceDecorativeMotion private var reduceMotion
    private var rowAnimation: Animation? { reduceMotion ? nil : .smooth(duration: 0.26) }

    @State private var store = AccountStore.shared
    @State private var listing = CloudDirectoryListing()
    @State private var visibleEntries: [CloudEntry] = []
    @State private var selectedIds: Set<String> = []
    @State private var lastNonemptySelectionCount = 1
    @State private var loading = true
    @State private var errorMsg: String?
    @State private var loadEpoch = 0
    private let favorites = CloudFavoritesStore.shared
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
        return favorites.folders.contains { $0.accountId == account.id && $0.folderId == cur.id }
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
                        Task { if !loading { await loadCurrent() } }
                    }
                        .font(.caption.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal, 16)
            }
            directoryList
        }
        .background(Color(uiColor: .systemBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            directoryActionBar
        }
        .softTopScrollEdge()
        .navigationTitle(currentFolder.name)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: usableArchiveTarget?.folderId) { old, id in
            guard archiveSelection == nil,
                  old.flatMap(listing.folder) != nil || id.flatMap(listing.folder) != nil else { return }
            withAnimation(rowAnimation) {
                visibleEntries = listing.visible(hiding: id)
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
                    Task { if !loading { await loadCurrent() } }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(MMTheme.accent)
                }
                .accessibilityLabel("刷新当前目录")
                .disabled(isOpeningArchive || loading)
            }
        }
        .task(id: reads.revision(currentFolder.id)) {
            guard !Task.isCancelled else { return }
            await loadCurrent(preloaded: reads.take(currentFolder.id))
        }

        .task(id: archiveOpenRequest) {
            guard let target = archiveOpenRequest else { return }
            await openArchiveTarget(target)
        }
        .onDisappear {
            loadEpoch += 1
            loading = false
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
                        Menu {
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

    @ViewBuilder
    private var directoryList: some View {
        directoryRows.refreshable { if !loading && !isOpeningArchive { await loadCurrent() } }
    }

    private var directoryRows: some View {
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
                    let selected = entry.isDir && selectedIds.contains(entry.fileId)
                    DirectoryEntryRow(entry: entry, isSelected: selected, isOpeningArchive: isOpeningArchive,
                                      restricted: archiveSelection != nil && archivePickerTarget(folder: entry).isInDuplicateRetentionZone,
                                      open: { browse(pathStack + [.init(id: entry.fileId, name: entry.fileName)]) },
                                      toggle: {
                        if selectedIds.contains(entry.fileId) { selectedIds.remove(entry.fileId) }
                        else if archiveSelection != nil { selectedIds = [entry.fileId] }
                        else { selectedIds.insert(entry.fileId) }
                    })
                    .equatable()
                    .modifier(DirectoryRowLayout(isSelected: selected))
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
        @ReduceDecorativeMotion private var reduceMotion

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
            guard let folder = listing.folder(id) else { return nil }
            return archivePickerTarget(folder: folder)
        }
        return archivePickerTarget(folder: nil)
    }

    private var directoryActionBar: some View {
        let target = pickerTarget
        let picking = archiveSelection != nil
        let scan = BackgroundScanManager.shared
        let resume = !picking && scan.session(accountId: account.id) != nil
        let canPerformAction = archiveSelection.map { picker in
            target.map(picker.allows) == true
        } ?? true
        let disabled = !resume && (isOpeningArchive || loading || errorMsg != nil || !canPerformAction)
        let hasSelection = !resume && !selectedIds.isEmpty
        let count = hasSelection ? selectedIds.count : lastNonemptySelectionCount
        let idleCaption = picking ? "选择当前目录" : (resume ? "查看扫描进度" : "扫描当前目录")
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
                    guard canSaveArchiveTarget() else { return }
                    let previous = archiveTarget
                    archiveSelection.choose(target)
                    archiveTargetFeedback(previous: previous)
                    close()
                } else if resume {
                    scan.showProgress(in: window, accountId: account.id)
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
                    .background(disabled ? Color(uiColor: .tertiarySystemFill) : MMTheme.actionOrange, in: Capsule())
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

    @ViewBuilder
    private var archiveShortcut: some View {
        let presented = Binding(get: { !archiveChoices.isEmpty }, set: { if !$0 { archiveChoices = [] } })
        archiveShortcutRow.confirmationDialog("设置归档目录", isPresented: presented, titleVisibility: .visible) {
            ForEach(archiveChoices, id: \.folderId) { target in
                Button(target.displayPath) {
                    guard !target.isInDuplicateRetentionZone else { return }
                    saveArchiveTarget(target)
                }
                .disabled(target.isInDuplicateRetentionZone)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此后「\(account.label)」的新计划将归档到所选目录。")
        }
    }

    private var archiveShortcutRow: some View {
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
                Menu {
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
    }


    // 每项固定生成一行，List 可按需构建。回调只访问当前层固定的路由和实时的选择状态。
    private struct DirectoryEntryRow: View, Equatable {
        let entry: CloudEntry
        let isSelected: Bool
        let isOpeningArchive: Bool
        let restricted: Bool
        let open: () -> Void
        let toggle: () -> Void
        @Environment(\.colorScheme) private var colorScheme
        @ReduceDecorativeMotion private var reduceMotion

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.entry == rhs.entry && lhs.isSelected == rhs.isSelected &&
                lhs.isOpeningArchive == rhs.isOpeningArchive && lhs.restricted == rhs.restricted
        }

        var body: some View {
            if entry.isDir { folderRow } else { entryLabel(entry) }
        }

        private var folderRow: some View {
            HStack(spacing: 0) {
                Button {
                    open()
                    AppHaptics.navigationRowOpened()
                } label: {
                    entryLabel(entry)
                }
                .buttonStyle(.plain)

                Button {
                    AppHaptics.selectionChanged()
                    toggle()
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
                .buttonStyle(.plain)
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

    private func canSaveArchiveTarget() -> Bool {
        guard store.get(id: account.id) != nil, store.approvalBinding(for: account.id) == binding else {
            archivePrompt = .unavailable("网盘登录或连接地址已变化，请退出并重新打开目录")
            return false
        }
        return true
    }

    @discardableResult
    private func saveArchiveTarget(_ target: ArchiveTargetDirectory?) -> Bool {
        guard canSaveArchiveTarget() else { return false }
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
        guard let connectedAccount = store.get(id: account.id), store.approvalBinding(for: account.id) == binding else {
            archivePrompt = .openFailed("网盘登录或连接地址已变化，请退出并重新打开目录")
            return
        }
        do {
            let drive = try store.buildDrive(for: connectedAccount)
            let result = try await ArchiveFolderRoute.read(target, drive: drive, rootName: connectedAccount.label)
            try Task.checkCancellation()
            guard archiveTarget == target, store.get(id: account.id) == connectedAccount else { return }
            guard store.approvalBinding(for: account.id) == binding else {
                archivePrompt = .openFailed("网盘登录或连接地址已变化，请退出并重新打开目录")
                return
            }
            openResolved(result)
        } catch {
            guard !Task.isCancelled, archiveTarget == target else { return }
            if let urlError = error as? URLError, urlError.code == .cancelled { return }
            archivePrompt = .openFailed(error.localizedDescription)
        }
    }

    private func toggleFavoriteCurrent() {
        AppHaptics.selectionChanged()
        let cur = currentFolder
        if let idx = favorites.folders.firstIndex(where: { $0.accountId == account.id && $0.folderId == cur.id }) {
            favorites.folders.remove(at: idx)
        } else {
            favorites.folders.append(FavoriteCloudFolder(
                accountId: account.id,
                provider: account.provider,
                accountLabel: account.label,
                folderId: cur.id,
                folderName: cur.name,
                pathLabel: currentFolderComponents.map { ([account.label] + $0).joined(separator: " / ") } ?? currentPathLabel
            ))
        }
    }

    private func loadCurrent(preloaded: [CloudEntry]? = nil) async {
        loadEpoch += 1
        let epoch = loadEpoch
        defer { if epoch == loadEpoch { loading = false } }
        loading = true
        errorMsg = nil
        do {
            guard let current = store.get(id: account.id), store.approvalBinding(for: account.id) == binding else {
                throw DriveError.invalidInput("网盘登录或连接地址已变化，请退出并重新打开目录")
            }
            let list: [CloudEntry]
            if let preloaded {
                list = preloaded
            } else {
                let drive = try store.buildDrive(for: current)
                list = try await drive.list(folderId: currentFolder.id)
            }
            guard !Task.isCancelled, epoch == loadEpoch else { return }
            let sorted = await CloudDirectoryListing.sorted(list, foldersOnly: archiveSelection != nil,
                                                            excluding: archiveSelection?.sourceId)
            guard !Task.isCancelled, epoch == loadEpoch else { return }
            guard store.approvalBinding(for: account.id) == binding else {
                throw DriveError.invalidInput("网盘登录或连接地址已变化，请退出并重新打开目录")
            }
            let hidden = archiveSelection == nil ? usableArchiveTarget?.folderId : nil
            listing = sorted
            visibleEntries = sorted.visible(hiding: hidden)
            if !selectedIds.isEmpty {
                selectedIds = selectedIds.filter { $0 != hidden && sorted.folder($0) != nil }
            }
        } catch {
            guard !Task.isCancelled, epoch == loadEpoch, !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled else { return }
            errorMsg = error.localizedDescription
        }
    }

    private func startScan() {
        guard BackgroundScanManager.shared.session(accountId: account.id) == nil,
              !isOpeningArchive, !loading, errorMsg == nil else { return }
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
        if BackgroundScanManager.shared.startScan(account: account, roots: picked, window: window, expectedBinding: binding) {
            selectedIds.removeAll()
            AppHaptics.selectionChanged()
        }
    }
}

struct ArchiveFolderIcon: View {
    let isOpen: Bool
    let width: CGFloat
    var tint: Color = MMTheme.accent
    @ReduceDecorativeMotion private var reduceMotion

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
            .fill(isOpen ? tint.opacity(0.70) : tint)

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
                .fill(tint)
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

private struct ScanProgressLine: View {
    let title: String
    let unit: String
    let progress: ScanStageProgress?
    let state: BackgroundScanSession.State
    let sweepStart: CFTimeInterval
    @Environment(\.scenePhase) private var scenePhase
    @ReduceDecorativeMotion private var reduceMotion

    private var status: String {
        guard let progress else { return "等待中" }
        if progress.isComplete {
            return progress.completed == 0 ? "无待处理项" : "\(progress.completed) \(unit)"
        }
        guard let total = progress.total else {
            if progress.stage == .reading {
                return "已读 \(progress.completed) \(unit)"
            }
            if progress.stage == .recognizing { return "已处理 \(progress.completed) \(unit)" }
            return state == .paused ? "等待继续" : "正在检查"
        }
        return "\(progress.completed) / \(total) \(unit)"
    }

    private var fraction: CGFloat {
        guard let progress, let total = progress.total else { return 0 }
        return total > 0 ? min(1, CGFloat(progress.completed) / CGFloat(total)) : 1
    }

    var body: some View {
        let complete = progress?.isComplete == true
        let active = progress != nil && !complete && (state == .running || state == .paused)
        let animate = scenePhase == .active && !reduceMotion && (state == .running || state == .complete)
        let stage = complete ? "已完成" : (state == .paused ? "已暂停" : "进行中")
        let indeterminate = active && progress?.total == nil
        let detail = status
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text(title)
                    .fontWeight(active ? .semibold : .regular)
                    .foregroundStyle(progress == nil ? Color.secondary : Color.primary)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                ZStack {
                    if complete {
                        Image(systemName: "circle.fill")
                            .foregroundStyle(MMTheme.scanCompletionGreen)
                            .overlay {
                                Image(systemName: "checkmark").fontWeight(.bold)
                                    .scaleEffect(0.62).foregroundStyle(.white)
                            }
                            .transition(.scale(scale: 0.72).combined(with: .opacity))
                    } else if active && !indeterminate {
                        Image(systemName: state == .paused ? "pause.fill" : "arrow.triangle.2.circlepath")
                            .foregroundStyle(state == .paused ? Color.gray : MMTheme.accent)
                            .modifier(ActivityRotation(rotating: animate))
                            .transition(.opacity)
                    }
                }
                .animation(animate ? .smooth(duration: 0.18) : nil, value: complete)
                .id(animate)
                Text(indeterminate ? "\(stage) · \(detail)" : detail)
                    .foregroundStyle(.secondary).monospacedDigit().multilineTextAlignment(.trailing)
            }
            .font(.footnote)
            GeometryReader { bar in
                Capsule().fill(Color.primary.opacity(0.08))
                    .overlay(alignment: .leading) {
                        if indeterminate {
                            if animate {
                                ScanProgressLight(mode: .sweep(sweepStart))
                                    .transition(.identity)
                            } else {
                                Capsule().fill(MMTheme.accent).frame(width: bar.size.width * 0.35)
                                    .frame(width: bar.size.width)
                                    .transition(.identity)
                            }
                        } else {
                            let fill = fraction
                            let verifiesSourcesOrPlan = progress?.stage == .recognizing || progress?.stage == .checking
                            Capsule().fill(MMTheme.accent)
                                .overlay {
                                    if active && animate && verifiesSourcesOrPlan && fill > 0 && fill < 1 {
                                        ScanProgressLight(mode: .glow).clipShape(Capsule()).transition(.identity)
                                    }
                                }
                                .frame(width: bar.size.width * fill)
                                .animation(animate ? .smooth(duration: 0.18) : nil, value: fill)
                        }
                    }
            }
            .frame(height: 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(complete || active ? "\(stage)，\(detail)" : detail))
    }
}

/// 只让当前账号的进度变化刷新它自己的三行。
private struct ScanSessionProgress: View {
    let session: BackgroundScanSession
    @State private var sweepStart = CACurrentMediaTime()

    private var status: String {
        if session.isCancelling { return "正在取消…" }
        if session.isPaused { return "当前进度已保留" }
        return session.progressText
    }

    var body: some View {
        VStack(spacing: 16) {
            ScanProgressLine(title: "读取目录", unit: "个", progress: session.progress[.reading], state: session.state, sweepStart: sweepStart)
            ScanProgressLine(title: "识别片源", unit: "项", progress: session.progress[.recognizing], state: session.state, sweepStart: sweepStart)
            ScanProgressLine(title: "核对计划", unit: "步", progress: session.progress[.checking], state: session.state, sweepStart: sweepStart)
            Text(status).foregroundStyle(.secondary).lineLimit(2)
        }
        .font(.footnote)
    }
}

/// 未知总量的往返滑块、已知总量的高光共用合成层。计数变化不再逐帧构建视图。
private struct ScanProgressLight: UIViewRepresentable {
    enum Mode: Equatable { case sweep(CFTimeInterval), glow }
    let mode: Mode

    func makeUIView(context: Context) -> Track { Track() }
    func updateUIView(_ track: Track, context: Context) {
        track.configure(mode: mode, rtl: context.environment.layoutDirection == .rightToLeft)
    }

    final class Track: UIView {
        private let light = CAGradientLayer()
        private var mode: Mode?
        private var rtl = false
        private var renderedSize: CGSize = .zero

        func configure(mode: Mode, rtl: Bool) {
            guard self.mode != mode || self.rtl != rtl else { return }
            self.mode = mode
            self.rtl = rtl
            isUserInteractionEnabled = false
            if light.superlayer == nil { layer.addSublayer(light) }
            renderedSize = .zero
            setNeedsLayout()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            renderedSize = .zero
            if window == nil { light.removeAnimation(forKey: "travel") }
            else { setNeedsLayout() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let mode, window != nil, renderedSize != bounds.size else { return }
            renderedSize = bounds.size
            guard !bounds.isEmpty else { light.removeAnimation(forKey: "travel"); return }
            let width = bounds.width
            let glow = mode == .glow
            let length = width * (glow ? 0.36 : 0.35)
            let start = (glow ? -length : length) / 2
            let animation = CABasicAnimation(keyPath: "position.x")
            animation.duration = 1.4
            animation.repeatCount = .infinity
            animation.fromValue = rtl ? width - start : start
            animation.toValue = rtl ? start : width - start
            let accent = UIColor(MMTheme.accent).cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            light.bounds = CGRect(x: 0, y: 0, width: length, height: bounds.height)
            light.position = CGPoint(x: width / 2, y: bounds.midY)
            light.cornerRadius = glow ? 0 : min(length, bounds.height) / 2
            switch mode {
            case .sweep(let origin):
                light.colors = nil
                light.backgroundColor = accent
                animation.autoreverses = true
                animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                // 后加入的识别行沿用读取行的起始时刻，保持相位同步。
                animation.beginTime = light.convertTime(origin, from: nil)
            case .glow:
                light.backgroundColor = nil
                light.startPoint = CGPoint(x: 0, y: 0.5)
                light.endPoint = CGPoint(x: 1, y: 0.5)
                let transparent = UIColor.clear.cgColor
                let highlight = UIColor(red: 1, green: 179 / 255, blue: 96 / 255, alpha: 1).cgColor
                light.colors = [transparent, accent, highlight, accent, transparent]
                animation.timingFunction = CAMediaTimingFunction(name: .linear)
                let now = CACurrentMediaTime()
                animation.beginTime = light.convertTime(now - now.truncatingRemainder(dividingBy: animation.duration), from: nil)
            }
            light.add(animation, forKey: "travel")
            CATransaction.commit()
        }
    }
}

private enum ScanInk {
    static func color(_ dark: Int, _ light: Int) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }
    static let background = color(0x0E0D0D, 0xF4F2F0)
    static let foreground = color(0xF5F2EF, 0x1C1917)
    static let secondary = color(0xA39E99, 0x6B6560)
    static let control = color(0x1F1D1C, 0xE9E5E1)
    static let surface = color(0x1A1817, 0xFFFFFF)
    static let divider = color(0x2A2725, 0xEEEAE6)
    static let orange = color(0xF28C38, 0xF28C38)
    static let green = color(0x7FD99A, 0x1A6E36)
    static let greenFill = color(0x1F3D2A, 0xDFF3E3)
    static let blue = color(0x8FB6DB, 0x3E6A94)
    static let blueFill = color(0x22313F, 0xE4EDF6)
    static let violet = color(0xCFA9E8, 0x7A479A)
    static let violetFill = color(0x33243F, 0xE9DDF2)
}

private struct ScanCover: View {
    let title: String
    var path: String?
    var thumbnail: ScanPoster?
    var attentionBadge: String?
    var posterSize: CGSize?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let large = posterSize != nil
        let fills = [ScanInk.color(0x4A4416, 0xF1E7A8), ScanInk.color(0x24384A, 0xD6E6F5),
                     ScanInk.color(0x20393B, 0xD5E8E8), ScanInk.color(0x4A1B25, 0xF3C9CF)]
        let ink = [ScanInk.color(0xEBDD8A, 0x6B5E0A), ScanInk.color(0xBCD7F0, 0x1F4E79),
                   ScanInk.color(0xB5DDE0, 0x1E5A5E), ScanInk.color(0xF2B3BF, 0x8A1F32)]
        let index = switch attentionBadge {
        case "待确认": 1
        case "多版本": 2
        default: Int(title.unicodeScalars.first?.value ?? 0) % fills.count
        }
        Text(String(title.prefix(1))).font(large ? .headline : .subheadline.bold())
            .lineLimit(1).minimumScaleFactor(0.6)
            .foregroundStyle(ink[index])
            .frame(width: posterSize?.width ?? 32, height: posterSize?.height ?? 44)
            .background(fills[index])
            .overlay {
                if let image = thumbnail?.image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if let path, !path.isEmpty, let posterSize,
                          let url = AppSettings.shared.imageUrl(path: path,
                              size: CardPosterSize.forGrid(pixels: posterSize.width * displayScale).token) {
                    TmdbImageView(url: url, allowRetry: false, hidePlaceholderOnFailure: true,
                                  fadeOnLoad: true, cardThumbnail: true,
                                  previewURL: AppSettings.shared.imageUrl(path: path, size: CardPosterSize.scan.token))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: large ? 8 : 6))
            .accessibilityHidden(true)
    }
}

private struct ScanPill: View {
    let text: String
    var small = false

    private var colors: (Color, Color) {
        switch text {
        case "可整理": return (ScanInk.green, ScanInk.greenFill)
        case "多版本": return (ScanInk.violet, ScanInk.violetFill)
        case "已识别", "识别中…", "核对中…", "已暂停": return (ScanInk.secondary, ScanInk.divider)
        default:
            if text.hasSuffix(" 部") { return (ScanInk.color(0xF0A468, 0x8D490F), ScanInk.color(0x432C1A, 0xFCE7D4)) }
            return (ScanInk.blue, ScanInk.blueFill)
        }
    }

    var body: some View {
        Text(text).font(small ? .caption : .footnote).lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(colors.0)
            .padding(.horizontal, small ? 8 : 10).padding(.vertical, small ? 2 : 3)
            .background(colors.1, in: Capsule())
            .layoutPriority(1)
    }
}

private struct ScanWorkStream: View {
    let session: BackgroundScanSession
    let capacity: Int
    @ReduceDecorativeMotion private var reduceMotion

    private var arrivalAnimation: Animation? {
        guard !reduceMotion else { return nil }
        let duration = 0.3
        // 同批或快速连续到达的作品直接落位，避免多张卡同时穿过同一行。
        let last = session.recentArrivals.suffix(2)
        if let first = last.first, let next = last.last, first.id != next.id,
           next.enteredAt - first.enteredAt < duration { return nil }
        return .easeOut(duration: duration)
    }

    var body: some View {
        // 首字占位，海报回填不改变卡片数量或顺序。入场动画只作用于作品区域。
        let recent = Array(session.recentArrivals.suffix(capacity))
        VStack(spacing: 10) {
            VStack(spacing: 10) {
                ForEach(recent) { work in
                    HStack(spacing: 12) {
                        ScanCover(title: work.title, thumbnail: work.thumbnail)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(work.title).font(.callout.weight(.semibold)).lineLimit(1)
                                if let badge = work.badge { ScanPill(text: badge, small: true) }
                            }
                            Text(work.subtitle).font(.footnote).foregroundStyle(ScanInk.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        ScanPill(text: work.status)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(ScanInk.surface, in: RoundedRectangle(cornerRadius: 16))
                    .opacity(reduceMotion || recent.count < 4 ? 1 : (work.id == recent[0].id ? 0.45 : (work.id == recent[1].id ? 0.7 : 1)))
                    .accessibilityElement(children: .combine)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .offset(y: 70).combined(with: .opacity), removal: .offset(y: -70).combined(with: .opacity)))
                }
            }
            .frame(minHeight: CGFloat(capacity * 70 - 10), alignment: .bottom)
            .clipped()
            .animation(arrivalAnimation, value: recent.map(\.id))
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 6).fill(ScanInk.divider).frame(width: 32, height: 44)
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 4).fill(ScanInk.divider).frame(maxWidth: 112, maxHeight: 14)
                    RoundedRectangle(cornerRadius: 4).fill(ScanInk.divider).frame(maxWidth: 76, maxHeight: 10)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ScanPill(text: session.isPaused ? "已暂停" : (session.isChecking ? "核对中…" : "识别中…"))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(ScanInk.surface, in: RoundedRectangle(cornerRadius: 16))
            .accessibilityElement(children: .combine)
        }
    }
}

/// 一排能放下时，整排同步轻浮。暂停时移除重复动画，保留按钮原有操作。
private struct ScanPosterFloat: ViewModifier {
    let active: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if active {
            content.phaseAnimator([false, true]) { row, raised in
                row.offset(y: raised ? -4 : 4)
            } animation: { _ in .easeInOut(duration: 2) }
        } else {
            content
        }
    }
}

/// 不在滚动时重建扫描计划。只加载当前窗口中的海报，手动滑动后重新计时。
private struct ScanPosterReel: View {
    let items: [ScanCompletionReport.Item]
    let width: CGFloat
    let open: (ScanCompletionReport.Item) -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @ReduceDecorativeMotion private var reduceMotion
    @State private var start = 0
    @State private var forward = true
    @State private var appeared = false
    @State private var dragging = false

    private func advance(_ step: Int, automatic: Bool = false) {
        guard items.count > ScanPosterWindow.capacity else { return }
        forward = step > 0
        withAnimation(reduceMotion || voiceOver ? nil : .easeInOut(duration: automatic ? 1.15 : 0.38)) {
            start += step
        }
    }

    var body: some View {
        // 逻辑位置跨圈递增，让进出两端的海报各自淡变，中央海报保持不透明。
        let visible = ScanPosterWindow.indices(count: items.count, start: start).enumerated().map {
            (position: start + $0.offset, item: items[$0.element])
        }
        let motion = ScanPosterWindow.motion(count: items.count, enabled: phase == .active && !reduceMotion && !voiceOver)
        let playing = motion == .scrolling && !dragging
        // 只让海报在窗口内移动，右侧余数按钮固定。
        let more = items.count > visible.count
        let poster = ScanSessionLayout.posterSize(available: width, slots: visible.count + (more ? 1 : 0))
        let gap = ScanSessionLayout.posterGap
        let step = poster.width + gap
        HStack(spacing: gap) {
            HStack(spacing: gap) {
                ForEach(visible, id: \.position) { slot in
                    let item = slot.item
                    Button { open(item) } label: {
                        ScanCover(title: item.title, path: item.poster, posterSize: poster)
                    }
                    .buttonStyle(.plain).accessibilityLabel(item.title)
                    .accessibilityHint("查看作品详情")
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .offset(x: forward ? step : -step).combined(with: .opacity),
                        removal: .offset(x: forward ? -step : step).combined(with: .opacity)))
                }
            }
            .frame(width: max(0, CGFloat(visible.count) * step - gap), height: poster.height)
            .clipped()
            if more {
                Button { advance(1) } label: {
                    Text("+\(items.count - visible.count)").font(.subheadline.weight(.semibold))
                        .minimumScaleFactor(0.65).lineLimit(1).foregroundStyle(ScanInk.secondary)
                        .frame(width: poster.width, height: poster.height)
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ScanInk.color(0x3A3633, 0xD2CCC6),
                            style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                }
                .buttonStyle(.plain).accessibilityLabel("还有 \(items.count - visible.count) 部，显示下一张海报")
            }
        }
        .modifier(ScanPosterFloat(active: motion == .floating))
        .opacity(appeared || motion == .still ? 1 : 0)
        .offset(y: !appeared && motion == .floating ? 12 : 0)
        .onAppear {
            withAnimation(motion == .still ? nil : .easeOut(duration: 0.5)) { appeared = true }
        }
        .contentShape(Rectangle())
        .background {
            if items.count > ScanPosterWindow.capacity {
                // 复用详情卡片的起滑判定。循环队列的当前位置始终有前后两页。
                TwoPagePan(area: .detailCard(count: 3), position: { 1 },
                           began: { dragging = true }, move: { _ in }) { target in
                    dragging = false
                    if let target, target != 1 { advance(target - 1) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scanPosterReel")
        .task(id: playing ? start : nil) {
            guard playing else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            if !Task.isCancelled { advance(1, automatic: true) }
        }
    }
}

private struct ScanResultDetails: View {
    let report: ScanCompletionReport
    let width: CGFloat
    let open: (ScanCompletionReport.Item) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        VStack(spacing: 0) {
            if report.attention.isEmpty {
                if !report.covers.isEmpty {
                    ScanPosterReel(items: report.covers, width: width, open: open)
                        .padding(.top, 36)
                }
            } else {
                let layout = dynamicType.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(spacing: 8))
                HStack {
                    Text("需要留意").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text("\(report.attention.count) 项").font(.footnote).foregroundStyle(ScanInk.secondary)
                }
                .frame(minHeight: 20).padding(.horizontal, 2).padding(.top, 28)
                LazyVStack(spacing: 0) {
                    ForEach(report.attention) { item in
                        if item.id != report.attention.first?.id { Rectangle().fill(ScanInk.divider).frame(height: 1) }
                        Button { open(item) } label: {
                            HStack(spacing: 12) {
                                ScanCover(title: item.title, attentionBadge: item.badge)
                                VStack(alignment: .leading, spacing: 2) {
                                    layout {
                                        Text(item.title).font(.callout.weight(.semibold))
                                            .lineLimit(dynamicType.isAccessibilitySize ? 2 : 1)
                                        ScanPill(text: item.badge, small: true)
                                    }
                                    Text(item.detail).font(.footnote).foregroundStyle(ScanInk.secondary)
                                        .lineLimit(dynamicType.isAccessibilitySize ? nil : 2).multilineTextAlignment(.leading)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                    .foregroundStyle(ScanInk.secondary).accessibilityHidden(true)
                            }
                            .padding(.horizontal, 14).padding(.vertical, 8).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("查看作品详情")
                    }
                }
                .background(ScanInk.surface, in: RoundedRectangle(cornerRadius: 16))
                .padding(.top, 8)
            }
        }
    }
}

private struct ScanMetrics: View {
    let recognized: Int
    let ready: Int
    let pending: Int
    @ReduceDecorativeMotion private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            metric("已识别", recognized, ink: ScanInk.foreground, fill: ScanInk.surface)
            metric("可整理", ready, ink: ScanInk.green, fill: ScanInk.greenFill)
            metric("待确认", pending, ink: ScanInk.blue, fill: ScanInk.blueFill)
        }
    }

    private func metric(_ label: String, _ value: Int, ink: Color, fill: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(value)").font(.title.bold()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
                .foregroundStyle(ink)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: value)
            Text(label).font(.footnote).foregroundStyle(label == "已识别" ? ScanInk.secondary : ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(fill, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label).accessibilityValue("\(value) 部")
    }
}

struct ScanSessionLayout {
    static let metricsGap: CGFloat = 28
    static let posterGap: CGFloat = 10
    let topInset: CGFloat
    let streamRows: Int

    init(height: CGFloat, summaryHeight: CGFloat, multiple: Bool) {
        // 以四条留意项的完成页为基准，扫描中、暂停和完成共用同一个圆心。
        let titleBlock: CGFloat = 132  // 圆标和标题含间距
        let header = titleBlock + max(48, summaryHeight) + Self.metricsGap + 74
        let attention: CGFloat = 299  // 标题区 56、四行 240、分隔线 3
        let inset = ((height - header - attention - 14) / 2).rounded()
        topInset = multiple ? 12 : min(67, max(12, inset))
        // 给识别中占位行、间距和底部留白预留空间。
        let remaining = height - topInset - header - 84
        streamRows = multiple ? 1 : max(1, Int(remaining / 70))
    }

    static func posterSize(available: CGFloat, slots: Int) -> CGSize {
        guard slots > 0 else { return .zero }
        let gaps = CGFloat(slots - 1) * posterGap
        let width = min(112, max(0, (available - gaps) / CGFloat(slots)))
        return CGSize(width: width, height: width * 1.5)
    }
}

private struct ScanSessionMetrics: View {
    let session: BackgroundScanSession

    var body: some View {
        let counts = session.report.map {
            (recognized: $0.recognized, ready: $0.ready, pending: $0.pending)
        } ?? session.liveCounts
        return ScanMetrics(recognized: counts.recognized, ready: counts.ready, pending: counts.pending)
            .padding(.top, ScanSessionLayout.metricsGap)
    }
}

/// 高频计数只刷新标题下的摘要和展开的进度行。作品列表和海报不订阅进度。
private struct ScanSessionSummary: View {
    let session: BackgroundScanSession
    @Binding var expanded: Bool
    @ReduceDecorativeMotion private var reduceMotion

    private var progressLabel: String {
        let stage: ScanStageProgress.Stage = session.isChecking ? .checking :
            (session.progress[.reading]?.isComplete == true ? .recognizing : .reading)
        let progress = session.progress[stage]
        let name = stage == .reading ? "读取目录" : (stage == .recognizing ? "识别片源" : "核对计划")
        let count = progress?.completed ?? 0
        let unit = stage == .reading ? "个" : (stage == .recognizing ? "项" : "步")
        let number = progress?.total.map { "\(count) / \($0)" } ?? "\(count) \(unit)"
        return "已识别 \(session.liveCounts.recognized) 部 · \(name) \(number)"
    }

    @ViewBuilder
    var body: some View {
        if session.isComplete {
            VStack(spacing: 8) {
                Text(session.report?.summary ?? session.progressText)
                    .font(.subheadline).foregroundStyle(ScanInk.secondary).frame(minHeight: 22)
                let folders = session.progress[.reading]?.completed ?? 0
                let sources = session.progress[.recognizing]?.completed ?? 0
                let steps = session.progress[.checking]?.completed ?? 0
                Text("已读取 \(folders) 个目录 · 识别 \(sources) 项 · 核对 \(steps) 步")
                    .font(.caption).foregroundStyle(ScanInk.color(0x8A847E, 0x6B6560)).frame(minHeight: 18)
            }
            .multilineTextAlignment(.center)
        } else {
            Button {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) { expanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Text(progressLabel).font(.subheadline).monospacedDigit()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                }
                .foregroundStyle(ScanInk.secondary).frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("展开或收起目录与进度明细")
        }
    }
}

private struct ScanSessionBody: View {
    let session: BackgroundScanSession
    let size: CGSize
    let multiple: Bool
    let preview: () -> Void
    let open: (ScanCompletionReport.Item) -> Void
    @ReduceDecorativeMotion private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var summaryHeight: CGFloat = 48
    @State private var expanded = false

    private var title: String {
        if session.isComplete { return "扫描完成" }
        if session.isCancelling || session.isDismissed { return "正在取消扫描" }
        return session.isPaused ? "扫描已暂停" : "正在扫描"
    }

    var body: some View {
        let enabled = !session.isCancelling && !session.isDismissed
        let layout = ScanSessionLayout(height: size.height, summaryHeight: summaryHeight, multiple: multiple)
        let capacity = min(BackgroundScanSession.ScanArrival.limit, layout.streamRows)
        VStack(spacing: 0) {
            Button {
                if session.isComplete { preview() }
                else { BackgroundScanManager.shared.togglePause(id: session.id) }
            } label: {
                ScanStatusMark(session: session)
            }
            .buttonStyle(.plain)
            .disabled(!enabled || (session.isComplete && (session.report?.total ?? 0) == 0))
            .accessibilityLabel(session.isComplete ? "查看预览" : (session.isPaused ? "继续扫描" : "暂停扫描"))
            .accessibilityValue("\(session.account.label)，\(title)")
            .accessibilityIdentifier("scanSessionControl")
            Text(title).font(.title.bold()).multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader).padding(.top, 22).padding(.bottom, 4)
            // 进度、报告加载和最终结果共用顶部布局，列表长度不参与定位。
            if enabled {
                ScanSessionSummary(session: session, expanded: $expanded).frame(minHeight: max(48, summaryHeight))
                if session.report?.attention.isEmpty != true { ScanSessionMetrics(session: session) }
            }
            if let report = session.report {
                ScanResultDetails(report: report, width: size.width, open: open)
                    .transition(reduceMotion ? .identity : .opacity)
            } else if enabled && !session.isComplete {
                if expanded {
                    VStack(spacing: 10) {
                        Text(session.source).font(.footnote).foregroundStyle(ScanInk.secondary).lineLimit(3)
                        ScanSessionProgress(session: session)
                    }
                    .padding(14)
                    .background(ScanInk.surface, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.top, 10)
                } else {
                    Spacer(minLength: 0)
                }
                ScanWorkStream(session: session, capacity: expanded ? 1 : capacity).padding(.top, 10)
            }
        }
        .padding(.top, layout.topInset)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, minHeight: multiple ? 0 : size.height, alignment: .top)
        .animation(reduceMotion ? nil : .smooth(duration: 0.32), value: session.report != nil)
        .task(id: session.isComplete) {
            if session.isComplete { await session.loadReport() }
        }
    }
}

private struct ScanStatusMark: View {
    let session: BackgroundScanSession
    @ReduceDecorativeMotion private var reduceMotion

    var body: some View {
        ZStack {
            // 两种状态的主圆均为 72 点，外圈各延伸 8 点，描边不改变直径。
            Circle().strokeBorder((session.isComplete ? ScanInk.green : ScanInk.orange).opacity(0.1), lineWidth: 8)
                .padding(-8)
            if session.isComplete {
                Circle().fill(ScanInk.greenFill)
                Image(systemName: "checkmark").resizable().scaledToFit().fontWeight(.bold)
                    .frame(width: 24, height: 18)
                    .foregroundStyle(ScanInk.green)
            } else {
                Circle().strokeBorder(ScanInk.divider, lineWidth: 5)
                Circle().inset(by: 2.5).trim(from: 0, to: 0.60)
                    .stroke(ScanInk.orange, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .modifier(ActivityRotation(rotating: session.state == .running))
                Image(systemName: session.isPaused ? "play.fill" : "magnifyingglass")
                    .font(.title3.weight(.semibold)).foregroundStyle(ScanInk.orange)
            }
        }
        .frame(width: 72, height: 72)
        .contentShape(Circle())
        .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: session.isComplete)
    }
}

struct ScanProgressScreen: View {
    private let scan = BackgroundScanManager.shared
    private let window: NSObject?
    private let snapshot: [BackgroundScanSession]
    let showPreview: (MainRoute?) -> Void

    init(window: NSObject?, showPreview: @escaping (MainRoute?) -> Void) {
        self.window = window
        self.showPreview = showPreview
        snapshot = BackgroundScanManager.shared.progressSessions(in: window)
    }

    private func open(_ item: ScanCompletionReport.Item, for session: BackgroundScanSession) {
        guard let plan = PlanAndTaskStore.shared.pendingPlan(id: item.id.plan),
              plan.accountId == session.account.id, plan.scanBinding == session.binding,
              plan.groups.contains(where: { $0.id == item.id.group }) else {
            showPreview(nil)
            return
        }
        showPreview(.preview(PreviewWorkspaceScope.accountKey(session.account), workID: item.id))
    }

    private func accountTitle(_ session: BackgroundScanSession) -> String {
        let title = PreviewWorkspaceScope.accountTitle(session.account)
        let provider = session.account.provider.label
        guard provider.hasSuffix("云盘"), provider.count > 2 else { return title }
        return String(provider.dropLast(2)) + String(title.dropFirst(provider.count))
    }

    private func action(for session: BackgroundScanSession) -> some View {
        let complete = session.isComplete
        return Button {
            if complete { scan.rescan(session, in: window) }
            else { scan.cancel(id: session.id) }
        } label: {
            Image(systemName: complete ? "arrow.clockwise" : "stop.fill")
                .font(.system(size: complete ? 18 : 13, weight: .semibold))
                .frame(width: 44, height: 44).background(ScanInk.control, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(complete ? "重新扫描" : "取消扫描")
        .accessibilityValue(session.account.label)
        .disabled(session.isCancelling || session.isDismissed || (complete && scan.session(accountId: session.account.id) != nil))
    }

    var body: some View {
        GeometryReader { bounds in
            content(safeArea: bounds.safeAreaInsets)
        }
    }

    private func content(safeArea: EdgeInsets) -> some View {
        // 重扫时跟随当前窗口的新会话，退场时保留原画面。
        let current = scan.progressSessions(in: window)
        let visible = (current.isEmpty ? snapshot : current).filter { !$0.isDismissed }
        let single = visible.count == 1 ? visible.first : nil
        let total = visible.reduce(0) { $0 + ($1.report?.total ?? 0) }
        let ready = total > 0
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { scan.hideProgress(in: window) } label: {
                    Image(systemName: "chevron.backward").font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44).background(ScanInk.control, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(visible.contains { $0.state == .running } ? "返回并继续后台扫描" : "返回")
                Text(single.map(accountTitle) ?? "扫描进度")
                    .font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity)
                if let single { action(for: single) }
                else { Color.clear.frame(width: 44, height: 44) }
            }
            // 扫描和完成共用定位，避免切换状态时返回和重扫按钮跳位。
            .padding(.top, safeArea.top > 0 ? max(0, 52 - safeArea.top) : 6)
            .padding(.bottom, 6)
            GeometryReader { bounds in
                ScrollView {
                    VStack(spacing: 0) {
                        if visible.isEmpty {
                            ContentUnavailableView("暂无扫描任务", systemImage: "magnifyingglass",
                                description: Text("进入云盘目录，轻点「扫描当前目录」，或勾选文件夹后轻点「扫描已选」。"))
                                .frame(minHeight: bounds.size.height)
                        }
                        ForEach(visible) { session in
                            if visible.count > 1 {
                                let duplicate = visible.contains { $0.id != session.id && $0.account.label == session.account.label }
                                HStack {
                                    Text(accountTitle(session) + (duplicate ? " · \(session.account.id.suffix(4))" : ""))
                                        .font(.headline).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    action(for: session)
                                }.padding(.top, 12)
                            }
                            ScanSessionBody(session: session, size: bounds.size, multiple: visible.count > 1,
                                            preview: { showPreview(nil) }, open: { open($0, for: session) })
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            if !visible.isEmpty {
                Button { showPreview(nil) } label: {
                    Text(ready ? "查看预览 · \(total) 部" : "查看预览")
                        .font(.body.bold()).lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .foregroundStyle(ready ? ScanInk.color(0x1A1208, 0x1A1208) : ScanInk.secondary)
                        .background(ready ? ScanInk.orange : ScanInk.control, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("scanShowPreview")
                .disabled(!ready)
                .padding(.top, 8)
                .padding(.bottom, max(0, 28 - safeArea.bottom))
            }
        }
        .frame(maxWidth: 460)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(ScanInk.foreground)
        .background(ScanInk.background.ignoresSafeArea())
        .accessibilityAction(.escape) { scan.hideProgress(in: window) }
    }
}
