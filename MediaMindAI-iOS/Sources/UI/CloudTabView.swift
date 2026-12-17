import SwiftUI
import UIKit
import Observation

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
    fileprivate let pauseGate = ScanPauseGate()
    fileprivate enum State { case running, paused, cancelling, complete, dismissed }
    fileprivate var state = State.running
    var isPaused: Bool { state == .paused }
    var isCancelling: Bool { state == .cancelling }
    var isComplete: Bool { state == .complete }
    var isDismissed: Bool { state == .dismissed }
    private(set) var works: [Scanner.RecognizedWork] = []
    @ObservationIgnored private var seen = Set<Scanner.RecognizedWork.Source>()
    @ObservationIgnored private(set) var completionArcDegrees: Double?

    init(account: DriveAccount, binding: String, roots: [PlanRoot], window: NSObject?) {
        self.account = account
        self.binding = binding
        self.roots = roots
        source = roots.map(\.name).joined(separator: "、")
        self.window = window
    }

    fileprivate func finish(_ plan: ScrapePlan) {
        let notify = (state == .running || state == .paused) && !Task.isCancelled
        if notify && state == .running {
            completionArcDegrees = ScanProgressOutline.startDegrees + ActivityRotation.degrees(at: CACurrentMediaTime())
        }
        progressText = PreviewWorkspaceScope.summary(plan.groups)
        state = .complete
        if notify { AppHaptics.scanCompleted() }
    }

    fileprivate func endSession() {
        if !isComplete { state = .dismissed }
        // 多账号页面可能仍在显示，及时释放临时作品和去重记录。
        works.removeAll()
        seen.removeAll()
    }

    fileprivate func recognize(_ work: Scanner.RecognizedWork) {
        guard state == .running, seen.insert(work.id).inserted else { return }
        works.append(work)
    }

    fileprivate func update(_ value: ScanStageProgress) {
        guard state == .running, !Task.isCancelled, progress[value.stage] != value else { return }
        progress[value.stage] = value
        let text: String
        switch value.stage {
        case .reading:
            text = "正在扫描目录与文件结构"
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
    var window: NSObject? = nil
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
        let binding: String
        var preloaded: [String: [CloudEntry]] = [:]

        @MainActor init(_ request: CloudDirectoryRequest) {
            self.request = request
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

    private static func routes(_ trail: [CloudFolderLocation], in session: Session) -> [Self] {
        trail.indices.map { Self(session: session, trail: trail[...$0]) }
    }

    @MainActor static func initial(_ request: CloudDirectoryRequest) -> [Self] {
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
        return CloudDirectoryBrowserView(window: request.window, account: request.account, binding: session.binding, pathStack: Array(trail),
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

extension CloudFolderRoute {
    typealias Navigate = (Self, [Self]) -> Void

    func back(using navigate: Navigate) {
        navigate(self, Self.routes(Array(trail.dropLast()), in: session))
    }

    // 云盘主页只响应轻点。上级菜单严格使用本次浏览的目录路径。
    var parentNames: [String] {
        session.request.archiveSelection == nil ? trail.dropLast().map(\.name) : []
    }

    func returnTo(_ index: Int?, using navigate: Navigate) {
        guard let index else { navigate(self, []); return }
        guard trail.dropLast().indices.contains(index) else { return }
        navigate(self, Self.routes(Array(trail.prefix(index + 1)), in: session))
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

enum HierarchyBackMenu {
    static let cornerRadius: CGFloat = 14

    // 最近一级在最上面。长路径按手指在卡片中的位置滚动，最下方始终可达根目录。
    static func target(at point: CGPoint, in frame: CGRect, count: Int) -> Int? {
        guard count > 0, frame.height > 0, frame.contains(point) else { return nil }
        // Do not select when the finger ends in a transparent corner.
        let radius = min(cornerRadius, frame.width / 2, frame.height / 2)
        let dx = max(0, abs(point.x - frame.midX) - (frame.width / 2 - radius))
        let dy = max(0, abs(point.y - frame.midY) - (frame.height / 2 - radius))
        guard dx * dx + dy * dy <= radius * radius else { return nil }
        let row = Int((point.y - frame.minY) / frame.height * CGFloat(count))
        return count - 1 - min(row, count - 1)
    }

    // 卡片收起时允许导航立即开始。每次长按独立持有内容，旧动画不会清掉新高亮。
    @MainActor
    final class Panel {
        let surface = UIVisualEffectView(effect: nil)
        let list = UIView()
        let highlight = UIView()
        private let frame: CGRect
        private let anchor: CGRect
        private let count: Int
        private let reduceMotion: Bool
        private let reduceTransparency: Bool
        private var selection: Int?
        private static let options: UIView.AnimationOptions = [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut]

        init(parents: [String], frame: CGRect, anchor: CGRect, style: UIUserInterfaceStyle,
             reduceMotion: Bool, reduceTransparency: Bool) {
            self.frame = frame
            self.anchor = anchor
            self.count = parents.count
            self.reduceMotion = reduceMotion
            self.reduceTransparency = reduceTransparency
            surface.overrideUserInterfaceStyle = style
            surface.isUserInteractionEnabled = false
            surface.accessibilityElementsHidden = true
            surface.frame = reduceMotion ? frame : anchor
            if #available(iOS 26.0, *) {
                surface.cornerConfiguration = .uniformCorners(radius: .fixed(Double(HierarchyBackMenu.cornerRadius)))
            } else {
                surface.layer.cornerRadius = HierarchyBackMenu.cornerRadius
                surface.layer.cornerCurve = .continuous
            }
            surface.clipsToBounds = true
            list.frame = CGRect(x: 0, y: 0, width: frame.width, height: CGFloat(count) * 44)
            list.alpha = 0
            surface.contentView.addSubview(list)
            highlight.backgroundColor = .systemFill
            highlight.layer.cornerRadius = 10
            highlight.layer.cornerCurve = .continuous
            highlight.alpha = 0
            list.addSubview(highlight)
            for (index, name) in parents.enumerated() {
                let label = UILabel(frame: rowFrame(index).insetBy(dx: 16, dy: 0))
                label.text = name
                label.font = .preferredFont(forTextStyle: .body)
                label.adjustsFontSizeToFitWidth = true
                label.minimumScaleFactor = 0.8
                label.lineBreakMode = .byTruncatingMiddle
                list.addSubview(label)
            }
        }

        private func rowFrame(_ index: Int) -> CGRect {
            CGRect(x: 0, y: CGFloat(count - index - 1) * 44, width: frame.width, height: 44)
        }

        private var material: UIVisualEffect? {
            if reduceTransparency { return nil }
            #if compiler(>=6.2)
            if #available(iOS 26.0, *), !reduceMotion {
                return UIGlassEffect(style: .regular)
            }
            #endif
            return UIBlurEffect(style: .systemUltraThinMaterial)
        }

        func show(in window: UIWindow) {
            window.addSubview(surface)
            surface.layoutIfNeeded()
            // 只淡入内容和系统效果，不对 UIVisualEffectView 整体调 alpha。
            UIView.animate(withDuration: reduceMotion ? 0.14 : 0.28, delay: 0, options: Self.options) {
                self.surface.frame = self.frame
                self.surface.effect = self.material
                if self.reduceTransparency { self.surface.backgroundColor = .secondarySystemBackground }
                self.list.alpha = 1
            }
        }

        func dismiss(animated: Bool) {
            guard animated else { surface.removeFromSuperview(); return }
            UIView.animate(withDuration: reduceMotion ? 0.12 : 0.22, delay: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseInOut]) {
                if !self.reduceMotion { self.surface.frame = self.anchor }
                self.list.alpha = 0
                self.surface.effect = nil
                if self.reduceTransparency { self.surface.backgroundColor = .clear }
            } completion: { [surface] _ in
                surface.removeFromSuperview()
            }
        }

        // 动画中的表层位置不参与命中。松手时重新按最终菜单范围计算，不能使用滞后的高亮。
        func target(at point: CGPoint) -> Int? {
            HierarchyBackMenu.target(at: point, in: frame, count: count)
        }

        func track(_ point: CGPoint) {
            let next = target(at: point)
            if next != nil, list.bounds.height > frame.height {
                let fraction = (point.y - frame.minY) / frame.height
                list.frame.origin.y = fraction * (frame.height - list.bounds.height)
            }
            guard selection != next else { return }
            let previous = selection
            selection = next
            if let next {
                let destination = rowFrame(next).insetBy(dx: 5, dy: 3)
                if previous == nil || reduceMotion {
                    highlight.frame = destination
                    if reduceMotion { highlight.alpha = 0 }
                }
                UIView.animate(withDuration: reduceMotion ? 0.08 : 0.15, delay: 0, options: Self.options) {
                    self.highlight.frame = destination
                    self.highlight.alpha = 1
                }
                AppHaptics.selectionChanged()
            } else {
                UIView.animate(withDuration: 0.10, delay: 0, options: Self.options) {
                    self.highlight.alpha = 0
                }
            }
        }
    }
}

struct HierarchyBackButton: UIViewRepresentable {
    @ReduceDecorativeMotion private var reduceMotion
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
        button.addGestureRecognizer(button.panelPress)
        return button
    }

    func updateUIView(_ button: BackButton, context: Context) {
        button.isEnabled = context.environment.isEnabled
        button.accessibilityLabel = "返回" + tapTitle
        button.accessibilityHint = hint
        button.go = go
        let reduceTransparency = context.environment.accessibilityReduceTransparency
        if !button.isEnabled || button.reduceMotion != reduceMotion || button.reduceTransparency != reduceTransparency {
            button.dismiss()
        }
        button.reduceMotion = reduceMotion
        button.reduceTransparency = reduceTransparency
        button.useNativeMenu(AppSettings.shared.hapticsEnabled)
        guard button.parents != parents else { return }
        button.dismiss()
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
        var reduceMotion = false
        var reduceTransparency = false
        lazy var panelPress = UILongPressGestureRecognizer(target: self, action: #selector(hold(_:)))
        private var card: HierarchyBackMenu.Panel?

        func useNativeMenu(_ enabled: Bool) {
            panelPress.isEnabled = !enabled
            if enabled, menu == nil {
                dismiss()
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
            } else if !enabled {
                menu = nil
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { dismiss() }
        }

        func dismiss(animated: Bool = false) {
            card?.dismiss(animated: animated)
            card = nil
        }

        // 减弱动态效果开启时，由同一次长按负责展开、滑选和取消。
        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            guard let window, isEnabled else { dismiss(); return }
            switch gesture.state {
            case .began:
                cancelTracking(with: nil)
                guard !parents.isEmpty else { return }
                let safe = window.bounds.inset(by: window.safeAreaInsets).insetBy(dx: 8, dy: 8)
                let anchor = convert(bounds, to: window)
                let width = min(260, safe.width)
                let y = anchor.maxY + 6
                let height = min(44 * CGFloat(min(parents.count, 7)), safe.maxY - y)
                guard width > 0, height > 0 else { return }
                let frame = CGRect(x: min(max(safe.minX, anchor.minX), safe.maxX - width), y: y,
                                   width: width, height: height)
                let panel = HierarchyBackMenu.Panel(parents: parents, frame: frame, anchor: anchor,
                                                style: traitCollection.userInterfaceStyle,
                                                reduceMotion: reduceMotion, reduceTransparency: reduceTransparency)
                card = panel
                panel.show(in: window)
                AppHaptics.navigationRowOpened()
            case .changed:
                card?.track(gesture.location(in: window))
            case .ended:
                let target = card?.target(at: gesture.location(in: window))
                dismiss(animated: true)
                if let target { go?(target) }
            default:
                dismiss(animated: true)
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

private struct QuietAccountMenu: View {
    let actions: [CloudAccountAction]
    @State private var open = false
    @State private var pending: CloudAccountAction?
    @Namespace private var list
    @State private var frames: [String: CGRect] = [:]
    @State private var bounds: CGRect = .zero
    @GestureState private var touch: CGPoint?

    var body: some View {
        Button { open = true } label: {
            Image(systemName: "ellipsis")
                .rotationEffect(.degrees(90))
                .font(.body.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多账号操作")
        .popover(isPresented: $open, attachmentAnchor: .point(.trailing)) {
            let drag = DragGesture(minimumDistance: 0, coordinateSpace: .named(list))
            ViewThatFits(in: .vertical) {
                rows
                    .fixedSize(horizontal: false, vertical: true)
                    .highPriorityGesture(drag
                        .updating($touch) { value, point, _ in point = value.location }
                        .onEnded { finish(at: $0.location) })
                ScrollView { rows }
                    .scrollDisabled(touch != nil)
                    .highPriorityGesture(LongPressGesture(minimumDuration: 0.3).sequenced(before: drag)
                        .updating($touch) { phase, point, _ in
                            if case .second(true, let value?) = phase { point = value.location }
                        }
                        .onEnded { phase in
                            if case .second(true, let value?) = phase { finish(at: value.location) }
                        })
            }
            .frame(idealWidth: 260)
            .coordinateSpace(name: list)
            .onGeometryChange(for: CGRect.self) { CGRect(origin: .zero, size: $0.size) } action: { bounds = $0 }
            .presentationCompactAdaptation(.popover)
            .onDisappear {
                // 等卡片释放后再弹出重命名或删除确认框。
                let action = pending
                pending = nil
                action?.perform()
            }
        }
    }

    private var rows: some View {
        let highlighted = pending?.title ?? touch.flatMap { item(at: $0)?.title }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(actions, id: \.title) { item in
                if item.destructive { Divider() }
                Button(role: item.destructive ? .destructive : nil) { choose(item) } label: {
                    Label(item.title, systemImage: item.symbol)
                        .foregroundStyle(item.destructive ? Color.red : Color.primary)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CloudMenuRowStyle(highlighted: highlighted == item.title, tracking: touch != nil))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(list)) } action: { frame in
                    frames[item.title] = frame
                }
            }
        }
        .padding(8)
    }

    private func item(at point: CGPoint) -> CloudAccountAction? {
        guard bounds.contains(point) else { return nil }
        return actions.first { frames[$0.title]?.contains(point) == true }
    }

    private func finish(at point: CGPoint) {
        if let action = item(at: point) { choose(action) }
    }

    private func choose(_ item: CloudAccountAction) {
        guard open, pending == nil else { return }
        pending = item
        open = false
    }
}

private struct CloudMenuRowStyle: ButtonStyle {
    let highlighted: Bool
    let tracking: Bool
    var inset: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background {
            RoundedRectangle(cornerRadius: 10)
                .fill(highlighted || (!tracking && configuration.isPressed) ? Color.primary.opacity(0.12) : .clear)
                .padding(.horizontal, inset)
        }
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
    @State private var favorites: [FavoriteCloudFolder] = CloudFavoritesStore.load()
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
                favorites.removeAll { $0.accountId == acct.id }
                CloudFavoritesStore.save(favorites)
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
        return DiscreteTabButton(value: tab, selection: $activeTab) {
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
            }

            // 添加文件来源卡片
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
        if AppSettings.shared.reduceMotionEnabled {
            QuietAccountMenu(actions: actions)
        } else {
            CloudAccountMenuButton(actions: actions)
                .frame(width: 44, height: 44)
        }
    }

    // MARK: - 我的收藏

    private var favoritesSection: some View {
        VStack(spacing: 12) {
            let accounts = Dictionary(store.accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let validFavs = favorites.filter { accounts[$0.accountId] != nil }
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
                                favorites.removeAll { $0.id == fav.id }
                                CloudFavoritesStore.save(favorites)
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
    static func shouldRefresh(translation: CGPoint, overscroll: CGFloat) -> Bool {
        overscroll >= 50 && translation.y > 50 && translation.y > abs(translation.x)
    }

    // 所有目录共用同一距离。短甩可完成，回拉和微小抖动不能退出。
    static func shouldGoUp(distance: CGFloat, speed: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, distance >= 24, speed > -180 else { return false }
        return distance + speed * 0.16 >= min(width / 4, 150)
    }
}

/// 首行和空目录共用一个挂点。只配置现有识别器，不在列表上另装横滑手势。
private struct DirectoryListObserver: UIViewRepresentable {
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
            guard window != nil, let scroll = enclosingScrollView else { return }
            list = scroll
            scroll.panGestureRecognizer.addTarget(self, action: #selector(released(_:)))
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

private struct CloudDirectoryBrowserView: View {
    let window: NSObject?
    let account: DriveAccount
    let binding: String
    let pathStack: [CloudFolderLocation]
    let archiveSelection: ArchiveDirectorySelection?
    let close: () -> Void
    let onFavoritesChanged: () -> Void
    let browse: ([CloudFolderLocation]) -> Void
    let takePreloaded: (String) -> [CloudEntry]?
    let openResolved: (ArchiveFolderRoute) -> Void
    @ReduceDecorativeMotion private var reduceMotion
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
                    Task { if !loading { await loadCurrent() } }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(MMTheme.accent)
                }
                .accessibilityLabel("刷新当前目录")
                .disabled(isOpeningArchive || loading)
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
            directoryRows.refreshable { if !loading && !isOpeningArchive { await loadCurrent() } }
        } else {
            directoryRows
        }
    }

    @ViewBuilder
    private func listMarker<V: View>(_ view: V, first: Bool) -> some View {
        if first && !settings.hapticsEnabled {
            view.background {
                DirectoryListObserver {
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
                listMarker(ContentUnavailableView("空目录", systemImage: "folder"), first: true)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(visibleEntries) { entry in
                    listMarker(Group {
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
            guard let folder = visibleEntries.first(where: { $0.fileId == id && $0.isDir }) else { return nil }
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
                    guard store.get(id: account.id) != nil else {
                        archivePrompt = .unavailable("找不到对应的云盘账号")
                        return
                    }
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
        if settings.reduceMotionEnabled {
            // 尖角指向归档行。已设置目录时，从右侧的更多按钮打开。
            let anchor = archiveTarget == nil ? UnitPoint.bottom : UnitPoint.bottomTrailing
            archiveShortcutRow.popover(isPresented: presented, attachmentAnchor: .point(anchor), arrowEdge: .top) {
                archiveMenu(quiet: true)
                    .frame(idealWidth: 260)
                    .presentationCompactAdaptation(.popover)
            }
        } else {
            archiveShortcutRow.popover(isPresented: presented) {
                archiveMenu(quiet: false)
                    .frame(idealWidth: 300)
                    .modifier(ArchiveDestinationSurface())
                    .presentationCompactAdaptation(.popover)
            }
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
                AppActionMenu(quietSelection: .afterInstantDismissal) {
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

    private func archiveMenu(quiet: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("设置归档目录").font(.headline).padding(.horizontal)
            Text("此后「\(account.label)」的新计划将归档到")
                .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal)
            ArchiveDestinationRows(choices: archiveChoices, quiet: quiet) { choice in
                if let choice { saveArchiveTarget(choice) }
                archiveChoices = []
            }
        }
        .padding(.vertical, quiet ? 8 : 16)
        .tint(MMTheme.accent)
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
            .buttonStyle(TapOnlyStyle())

            Button {
                AppHaptics.selectionChanged()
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
            .buttonStyle(TapOnlyStyle())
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
        AppHaptics.selectionChanged()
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
            let sorted = await Self.sortedEntries(list, foldersOnly: archiveSelection != nil,
                                                  excluding: archiveSelection?.sourceId)
            guard !Task.isCancelled, epoch == loadEpoch else { return }
            guard store.approvalBinding(for: account.id) == binding else {
                throw DriveError.invalidInput("网盘登录或连接地址已变化，请退出并重新打开目录")
            }
            entries = sorted
            visibleEntries = archiveSelection == nil ? Self.visibleFoldersAndFiles(sorted, hiding: usableArchiveTarget?.folderId) : sorted
            if !selectedIds.isEmpty {
                selectedIds.formIntersection(visibleEntries.lazy.filter(\.isDir).map(\.fileId))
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

private struct ArchiveDestinationSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), !reduceTransparency {
            // 只替换弹层底材，避免系统默认背景与玻璃叠加。
            content
                .glassEffect(.regular, in: ContainerRelativeShape())
                .presentationBackground(.clear)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct ArchiveDestinationRows: View {
    let choices: [ArchiveTargetDirectory]
    let quiet: Bool
    let choose: (ArchiveTargetDirectory?) -> Void

    @ScaledMetric(relativeTo: .body) private var scaledRowHeight: CGFloat = 44
    @Namespace private var menu
    @State private var listTop: CGFloat = 0
    @GestureState private var tracking = false
    @GestureState private var highlighted: Int?

    init(choices: [ArchiveTargetDirectory], quiet: Bool, choose: @escaping (ArchiveTargetDirectory?) -> Void) {
        self.choices = choices
        self.quiet = quiet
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
                .overlay(alignment: .top) {
                    if quiet { Divider().padding(.horizontal, 8).allowsHitTesting(false) }
                }
        }
        .contentShape(Rectangle())
    }

    private var folders: some View {
        VStack(spacing: 0) {
            ForEach(Array(choices.enumerated()), id: \.element.folderId) { index, choice in
                button(index: index, title: choice.displayPath.split(separator: "/").last.map(String.init) ?? choice.displayPath,
                       locked: choice.isInDuplicateRetentionZone)
                    .overlay(alignment: .bottom) {
                        if !quiet {
                            Divider().padding(.horizontal).allowsHitTesting(false)
                        }
                    }
            }
        }
    }

    private func button(index: Int, title: String, isCancel: Bool = false, locked: Bool = false) -> some View {
        Button(role: isCancel ? .cancel : nil) { select(index) } label: {
            Group {
                if quiet {
                    Label(title, systemImage: isCancel ? "xmark" : (locked ? "lock" : "folder"))
                        .padding(.horizontal, 20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(title)
                        .padding(.horizontal, 28)
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .trailing) {
                            if locked { Image(systemName: "lock").padding(.trailing, 12) }
                        }
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(height: rowHeight)
            .foregroundStyle(quiet || isCancel ? Color.primary : MMTheme.accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(CloudMenuRowStyle(highlighted: highlighted == index, tracking: tracking, inset: 8))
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
}

struct ArchiveFolderIcon: View {
    let isOpen: Bool
    let width: CGFloat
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

private struct ScanProgressLine: View {
    let title: String
    let unit: String
    let progress: ScanStageProgress?
    let state: BackgroundScanSession.State
    @Environment(\.scenePhase) private var scenePhase
    @ReduceDecorativeMotion private var reduceMotion

    private var status: String { statusText() }

    private func statusText(forAccessibility: Bool = false) -> String {
        guard let progress else { return "等待中" }
        if progress.isComplete {
            return progress.completed == 0 ? "无待处理项" : "\(progress.completed) \(unit)"
        }
        guard let total = progress.total else {
            if progress.stage == .reading {
                return forAccessibility ? "已读 \(progress.completed) \(unit)" : "\(progress.completed)"
            }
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
        let spokenStatus = statusText(forAccessibility: true)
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
                    } else if active {
                        Image(systemName: state == .paused ? "pause.fill" : "arrow.triangle.2.circlepath")
                            .foregroundStyle(state == .paused ? Color.gray : MMTheme.accent)
                            .modifier(ActivityRotation(rotating: animate))
                            .transition(.opacity)
                    }
                }
                .animation(animate ? .smooth(duration: 0.18) : nil, value: complete)
                .id(animate)
                Text(status).foregroundStyle(.secondary).monospacedDigit().multilineTextAlignment(.trailing)
            }
            .font(.footnote)
            GeometryReader { bar in
                Capsule().fill(Color.primary.opacity(0.08))
                    .overlay(alignment: .leading) {
                        if active && progress?.stage == .reading && progress?.total == nil {
                            ScanProgressBarFill(color: MMTheme.accent.opacity(0.42), showsGlow: animate && state == .running)
                                .transition(.identity)
                        } else if active && progress?.total == nil {
                            Path { path in
                                path.move(to: CGPoint(x: 0, y: bar.size.height / 2))
                                path.addLine(to: CGPoint(x: bar.size.width, y: bar.size.height / 2))
                            }
                            .stroke(MMTheme.accent, style: StrokeStyle(lineWidth: 3, dash: [5, 5]))
                        } else {
                            let fill = fraction
                            let verifiesSourcesOrPlan = progress?.stage == .recognizing || progress?.stage == .checking
                            ScanProgressBarFill(
                                color: MMTheme.accent,
                                showsGlow: active && animate && verifiesSourcesOrPlan && fill > 0 && fill < 1
                            )
                            .frame(width: bar.size.width * fill)
                            .animation(animate ? .smooth(duration: 0.18) : nil, value: fill)
                        }
                    }
            }
            .frame(height: 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(complete || active ? "\(stage)，\(spokenStatus)" : spokenStatus))
    }
}

/// 只让当前账号的进度变化刷新它自己的三行。
private struct ScanSessionProgress: View {
    let session: BackgroundScanSession

    private var status: String {
        if session.isCancelling { return "正在取消…" }
        if session.isPaused { return "当前进度已保留" }
        return session.progressText
    }

    var body: some View {
        VStack(spacing: 16) {
            ScanProgressLine(title: "读取目录", unit: "个", progress: session.progress[.reading], state: session.state)
            ScanProgressLine(title: "识别片源", unit: "项", progress: session.progress[.recognizing], state: session.state)
            ScanProgressLine(title: "核对计划", unit: "步", progress: session.progress[.checking], state: session.state)
            Text(status).foregroundStyle(.secondary).lineLimit(2)
        }
        .font(.footnote)
    }
}

/// 高光仅在这段橙色填充的实际尺寸中活动；未知总量用淡橙轨道而非百分比。
private struct ScanProgressBarFill: View {
    let color: Color
    let showsGlow: Bool
    @Environment(\.layoutDirection) private var layoutDirection

    private static let glow = LinearGradient(
        colors: [MMTheme.accent.opacity(0), MMTheme.accent,
                 Color(red: 1, green: 0xB3 / 255.0, blue: 0x60 / 255.0),
                 MMTheme.accent, MMTheme.accent.opacity(0)],
        startPoint: .leading, endPoint: .trailing
    )

    var body: some View {
        Capsule().fill(color)
            .overlay {
                if showsGlow {
                    GeometryReader { fill in
                        let width = fill.size.width
                        if width > 0 {
                            let glowWidth = width * 0.36
                            let direction: CGFloat = layoutDirection == .leftToRight ? 1 : -1
                            // 单调时钟只更新高光相位；最新填充宽度由该胶囊自身提供。
                            TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                                let travel = CACurrentMediaTime() / 1.4
                                let phase = CGFloat(travel.truncatingRemainder(dividingBy: 1))
                                Self.glow.frame(width: glowWidth)
                                    .offset(x: direction * (width + glowWidth) * (phase - 0.5))
                                    .frame(width: width, height: fill.size.height)
                                    .transaction { $0.animation = nil }
                            }
                        }
                    }
                    .clipShape(Capsule())
                    .transition(.identity)
                }
            }
    }
}

/// 文件来源和目录共用同一个子页。退出只关闭页面，不改变扫描任务。
struct ScanProgressScreen: View {
    @Environment(\.colorScheme) private var scheme
    private let scan = BackgroundScanManager.shared
    private let window: NSObject?
    private let sessions: [BackgroundScanSession]
    let showPreview: () -> Void

    init(window: NSObject?, showPreview: @escaping () -> Void) {
        self.window = window
        self.showPreview = showPreview
        sessions = BackgroundScanManager.shared.progressSessions(in: window)
    }

    private var visibleSessions: [BackgroundScanSession] {
        // 退场期间保留页面内容，避免闪现空状态。
        let remaining = sessions.filter { !$0.isDismissed }
        return remaining.isEmpty ? sessions : remaining
    }

    var body: some View {
        let visible = visibleSessions
        let backLabel = visible.contains { $0.state == .running } ? "返回并继续后台扫描" : "返回"
        NavigationStack {
            GeometryReader { bounds in
                let diameter = max(44, min(220, bounds.size.width * 0.5, bounds.size.height * 0.38))
                ScrollView {
                    VStack(spacing: 0) {
                        if visible.isEmpty {
                            ScanProgressCircle(diameter: diameter, state: nil)
                            Text("暂无扫描任务")
                                .font(.title2.bold())
                                .accessibilityAddTraits(.isHeader)
                                .padding(.top, 36)
                            Text("进入云盘目录，轻点「扫描当前目录」，或勾选文件夹后轻点「扫描已选」。")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .padding(.top, 14)
                        } else {
                            ForEach(visible) { session in
                                if session.id != visible.first?.id { Divider().padding(.vertical, 20) }
                                progress(for: session, diameter: diameter, multiple: visible.count > 1)
                            }
                        }
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: bounds.size.height * 0.9)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !visible.isEmpty {
                    Button(action: showPreview) {
                        Text("查看预览")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: 420, minHeight: 44)
                            .foregroundStyle(Color.black)
                            .background(MMTheme.actionOrange, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("scanShowPreview")
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
                }
            }
            .background((scheme == .dark ? Color(red: 0.065, green: 0.05, blue: 0.04)
                                         : Color(uiColor: .systemBackground)).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { scan.hideProgress(in: window) } label: {
                        Image(systemName: "chevron.backward").fontWeight(.semibold)
                    }
                    .accessibilityLabel(backLabel)
                }
                if visible.count == 1, let session = visible.first, !session.isComplete {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("取消扫描", role: .destructive) { scan.cancel(id: session.id) }
                            .disabled(session.isCancelling || session.isDismissed)
                    }
                }
            }
            .accessibilityAction(.escape) { scan.hideProgress(in: window) }
        }
        .tint(Color(uiColor: .label))
    }

    // 总览中每个圆圈只控制旁边的账号，某项完成后不把操作转给另一项。
    private func progress(for session: BackgroundScanSession, diameter: CGFloat, multiple: Bool) -> some View {
        let account = session.account
        let duplicate = sessions.contains { $0.id != session.id && $0.account.label == account.label }
        let name = duplicate ? "\(account.label) · \(account.id.suffix(4))" : account.label
        let title = session.isComplete ? "扫描完成" : (session.isPaused ? "扫描已暂停" : "扫描目录")
        let action = session.isComplete ? "查看预览" : (session.isPaused ? "继续扫描" : "暂停扫描")
        let disabled = session.isCancelling || session.isDismissed
        let layout = multiple ? AnyLayout(HStackLayout(spacing: 18)) : AnyLayout(VStackLayout(spacing: 24))
        return VStack(spacing: 18) {
            layout {
                Button {
                    if session.isComplete { showPreview() }
                    else { scan.togglePause(id: session.id) }
                } label: {
                    ScanProgressCircle(diameter: multiple ? 76 : diameter, state: session.state,
                                       completionArcDegrees: session.completionArcDegrees)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .accessibilityLabel(action)
                .accessibilityValue("\(name)，\(title)")
                .accessibilityHint(session.isComplete ? "打开预览页查看扫描结果" : "")
                .accessibilityIdentifier("scanSessionControl")

                VStack(alignment: multiple ? .leading : .center, spacing: 6) {
                    Text(title)
                        .font(multiple ? .headline : .title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("轻点圆圈\(action)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .opacity(disabled ? 0 : 1)
                        .accessibilityHidden(true)
                    Text(name).font(.subheadline.weight(.semibold))
                    Text(session.source).font(.footnote).lineLimit(2).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(multiple ? .leading : .center)
                .frame(maxWidth: .infinity, alignment: multiple ? .leading : .center)
            }
            ScanSessionProgress(session: session)
            if multiple && !session.isComplete {
                Button(role: .destructive) { scan.cancel(id: session.id) } label: {
                    Text("取消此扫描").frame(minHeight: 44).contentShape(Rectangle())
                }
                .disabled(disabled)
                .accessibilityLabel("取消\(name)的扫描")
            }
        }
    }
}

private struct ScanProgressCircle: View {
    let diameter: CGFloat
    let state: BackgroundScanSession.State?
    var completionArcDegrees: Double? = nil
    @Environment(\.scenePhase) private var scenePhase
    @ReduceDecorativeMotion private var reduceMotion

    var body: some View {
        let complete = state == .complete
        let tone = state == .paused ? Color.gray : MMTheme.accent
        let animate = scenePhase == .active && !reduceMotion
        let fadeDuration = 0.36
        ZStack {
            ScanProgressOutline(state: state, completionArcDegrees: completionArcDegrees,
                                animate: animate, progress: complete ? 1 : 0)
                .animation(animate && completionArcDegrees != nil ? .linear(duration: fadeDuration) : nil,
                           value: complete)
            folderTree
                .frame(width: diameter * 0.25, height: diameter * 0.25)
                .foregroundStyle(tone)
                .opacity(complete ? 0 : 1)
                .animation(animate ? .easeOut(duration: fadeDuration) : nil, value: complete)
            Image(systemName: "checkmark")
                .font(.system(size: diameter * 0.34, weight: .bold, design: .rounded))
                .foregroundStyle(MMTheme.scanCompletionGreen)
                .scaleEffect(complete ? 1 : 0.48)
                .animation(animate ? .spring(response: 0.32, dampingFraction: 0.55).delay(fadeDuration) : nil,
                           value: complete)
                .opacity(complete ? 1 : 0)
                .animation(animate ? .easeOut(duration: 0.14).delay(fadeDuration) : nil, value: complete)
        }
        .frame(width: diameter, height: diameter)
        .overlay {
            if animate {
                ScanCompletionRays(radius: diameter / 2, progress: complete ? 1 : 0)
                    .stroke(MMTheme.scanCompletionGreen, lineWidth: max(1, diameter * 0.01))
                    .padding(-20)
                    .animation(.easeOut(duration: 0.32).delay(fadeDuration), value: complete)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        // 仅重建装饰层；离开前台或开启减弱动态效果时，不再播放上次的完成动画。
        .id(animate)
        .accessibilityHidden(state == nil)
    }

    private var folderTree: some View {
        GeometryReader { box in
            let side = box.size.width
            HStack(spacing: side * 0.10) {
                Path { branch in
                    branch.move(to: CGPoint(x: 0, y: 0))
                    branch.addLine(to: CGPoint(x: 0, y: side * 0.8))
                    branch.addLine(to: CGPoint(x: side * 0.27, y: side * 0.8))
                    branch.move(to: CGPoint(x: 0, y: side * 0.2))
                    branch.addLine(to: CGPoint(x: side * 0.27, y: side * 0.2))
                }
                .stroke(style: StrokeStyle(lineWidth: side * 0.09, lineCap: .round, lineJoin: .round))
                VStack(spacing: side * 0.12) {
                    Image(systemName: "folder")
                    Image(systemName: "folder")
                }
                .font(.system(size: side * 0.42, weight: .bold))
            }
        }
    }
}

/// 锁住成功时的橙弧角度：先补满外圈，再换色。不参与中心图案和短线的动画。
private struct ScanProgressOutline: View, Animatable {
    static let startDegrees = -135.0
    let state: BackgroundScanSession.State?
    let completionArcDegrees: Double?
    let animate: Bool
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let complete = state == .complete
        let closing = complete && animate && completionArcDegrees != nil
        let phase = closing ? min(1, max(0, progress)) : (complete ? 1 : 0)
        let closeUntil = 0.55
        let closingFraction = min(1, phase / closeUntil)
        let arcLength = 0.25 + 0.75 * CGFloat(closingFraction * closingFraction * (3 - 2 * closingFraction))
        let greenOpacity = max(0, (phase - closeUntil) / (1 - closeUntil))
        let tone = state == .paused ? Color.gray : MMTheme.accent
        ZStack {
            if greenOpacity < 1 {
                Circle().stroke(state == .paused ? tone : tone.opacity(0.16), lineWidth: 4)
                if state == .running || closing {
                    Circle().trim(from: 0, to: arcLength)
                        .stroke(tone, lineWidth: 4)
                        .rotationEffect(.degrees(completionArcDegrees ?? Self.startDegrees))
                        .modifier(ActivityRotation(rotating: animate && state == .running))
                }
            }
            if complete {
                Circle().stroke(MMTheme.scanCompletionGreen, lineWidth: 4).opacity(greenOpacity)
            }
        }
        .transaction { $0.animation = nil }
    }
}

/// 单次系统插值，只在完成过渡中绘制；不启动计时器。
private struct ScanCompletionRays: Shape {
    let radius: CGFloat
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private static let directions: [CGVector] = (0..<12).map { index in
        let angle = CGFloat(index) * .pi / 6
        return CGVector(dx: cos(angle), dy: sin(angle))
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard progress > 0, progress < 1 else { return path }
        let inner = radius + 2 + radius * 0.13 * progress
        let outer = inner + radius * 0.085 * (1 - progress)
        for ray in Self.directions {
            path.move(to: CGPoint(x: rect.midX + ray.dx * inner, y: rect.midY + ray.dy * inner))
            path.addLine(to: CGPoint(x: rect.midX + ray.dx * outer, y: rect.midY + ray.dy * outer))
        }
        return path
    }
}
