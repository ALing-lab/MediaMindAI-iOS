import SwiftUI
import UIKit

/// 进度只控制位移。两层的轮廓由静止的窗口决定。
enum TabPageMotion {
    static let duration: TimeInterval = 0.42

    static func springFraction(after elapsed: TimeInterval) -> CGFloat {
        guard elapsed < duration else { return 1 }
        // 沿用原先质量 1、刚度 625、阻尼 50、初速度 0 的临界阻尼弹簧。
        let t = 25 * max(0, elapsed)
        return CGFloat(1 - (1 + t) * exp(-t))
    }

    // 同一条弹簧曲线交给系统插值。推入、返回和中途回弹都从手指停下的位置开始。
    private static let fractions: [CGFloat] = {
        let count = Int(ceil(duration * 120))
        return (0...count).map { springFraction(after: duration * Double($0) / Double(count)) }
    }()

    static func travel(from start: CGFloat, to target: CGFloat, size: CGSize, scale: CGFloat)
        -> [(home: CGFloat, page: CGFloat, aligned: Bool)] {
        fractions.map { frame(size: size, progress: start + (target - start) * $0, displayScale: scale) }
    }

    static func cornerRadius(size: CGSize, systemRadius: CGFloat, roundedPhone: Bool) -> CGFloat {
        let shortSide = max(0, min(size.width, size.height))
        if systemRadius.isFinite, systemRadius > 0 {
            return min(systemRadius, shortSide / 2)
        }
        // 无法读取系统半径时，仅给带底部安全区的手机估算圆角。
        return roundedPhone ? shortSide / 8 : 0
    }

    static func dragProgress(translation: CGFloat, origin: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 1 }
        return 1 - min(width, max(0, translation - origin)) / width
    }

    static func frame(size: CGSize, progress: CGFloat, displayScale: CGFloat)
        -> (home: CGFloat, page: CGFloat, aligned: Bool) {
        let p = min(1, max(0, progress))
        let remaining = size.width * (1 - p)
        // 起手和回弹共用同一边界。只在离边不足一个物理像素时取整。
        let scale = max(1, displayScale)
        let pixels = remaining * scale
        let page = pixels < 1 ? pixels.rounded() / scale : remaining
        return (-0.30 * (size.width - page), page, page == 0)
    }

    static func shouldReturn(distance: CGFloat, speed: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, distance >= 32, speed > -180 else { return false }
        return distance + speed * 0.16 >= min(width / 3, 180)
    }

    static func beginsBackSwipe(velocity: CGPoint) -> Bool {
        velocity.x > abs(velocity.y) * 1.4
    }
}

/// TabView 一直挂在底层控制器上。二级页是它的同级视图，
/// 不触发主页的导航离场，也不会让系统提前收走标签栏。
struct TabPageContainer: UIViewControllerRepresentable {
    let home: AnyView
    let first: MainRoute?
    let atFirst: Bool
    let onBack: () -> Void
    let makePage: (MainRoute, @escaping (Bool) -> Void) -> AnyView
    var showsScan = false
    var scanWindow: NSObject? = nil
    var showPreview: (MainRoute?) -> Void = { _ in }
    var directories: [CloudFolderRoute] = []
    var navigate: CloudFolderRoute.Navigate = { _, _ in }

    func makeUIViewController(context: Context) -> Controller {
        Controller(home: home)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(self, reduceMotion: context.environment.accessibilityReduceMotion)
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private let viewport = UIView()
        private let home: UIHostingController<AnyView>
        private let pageBacking = UIView()
        private typealias Host = UIHostingController<AnyView>
        private enum Level: Hashable {
            case detail(MainRoute)
            case folder(CloudFolderRoute)
            case scan
        }
        private var levels: [Level] = []
        private var hosts: [Level: Host] = [:]
        private var page: Host?
        private var background: Host
        private var popping = false
        private var navigate: CloudFolderRoute.Navigate = { _, _ in }
        private var usesDirectorySwipe: Bool {
            switch levels.last {
            case .folder, .scan: return true
            default: return false
            }
        }
        private var direction = DirectorySwipeDirection()
        private var transitionID: UUID?
        private var isAnimating: Bool { transitionID != nil }
        private static let transitionKey = "media.navigation"
        private var lastWidth: CGFloat = 0
        private var rootVisible = false
        private var atFirst = false
        private var reduceMotion = false
        private var onBack: (() -> Void)?
        private weak var scanWindow: NSObject?
        private var showPreview: (MainRoute?) -> Void = { _ in }
        private var edgeStart = false
        private var dragOrigin: CGFloat = 0

        private lazy var backPan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            return pan
        }()

        init(home: AnyView) {
            let root = UIHostingController(rootView: home)
            self.home = root
            background = root
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            // 只在静止的根视图上解析系统圆角。移动中的子页始终用固定值。
            if #available(iOS 26.0, *) {
                view.cornerConfiguration = .uniformCorners(radius: .containerConcentric())
            }
            viewport.frame = view.bounds
            viewport.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            viewport.clipsToBounds = true
            viewport.layer.cornerCurve = .continuous
            view.addSubview(viewport)
            mount(home)

            // 完全重合时，子页抗锯齿像素的底色应取自子页，不能透出主页的图标。
            pageBacking.frame = viewport.bounds
            pageBacking.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            pageBacking.backgroundColor = UIColor(ScanInk.background)
            pageBacking.isUserInteractionEnabled = false
            pageBacking.isHidden = true
            viewport.addSubview(pageBacking)
        }

        private func matchWindowCorners() {
            let systemRadius: CGFloat
            if #available(iOS 26.0, *) {
                systemRadius = view.effectiveRadius(corner: .allCorners)
            } else {
                systemRadius = 0
            }
            let radius = TabPageMotion.cornerRadius(
                size: viewport.bounds.size, systemRadius: systemRadius,
                roundedPhone: traitCollection.userInterfaceIdiom == .phone && view.safeAreaInsets.bottom > 0
            )
            // 同尺寸、同曲线。圆弧间的水平距离与直边间距相同，落位时整条边一起重合。
            UIView.performWithoutAnimation {
                if viewport.layer.cornerRadius != radius { viewport.layer.cornerRadius = radius }
                if let page, page.view.layer.cornerRadius != radius { page.view.layer.cornerRadius = radius }
            }
        }

        private func mount(_ host: UIHostingController<AnyView>) {
            addChild(host)
            let surface = host.view!
            surface.backgroundColor = host === home ? .systemBackground : UIColor(ScanInk.background)
            surface.translatesAutoresizingMaskIntoConstraints = false
            viewport.addSubview(surface)
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: viewport.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: viewport.trailingAnchor),
                surface.topAnchor.constraint(equalTo: viewport.topAnchor),
                surface.bottomAnchor.constraint(equalTo: viewport.bottomAnchor)
            ])
            host.didMove(toParent: self)
        }

        func update(_ state: TabPageContainer, reduceMotion: Bool) {
            loadViewIfNeeded()
            self.reduceMotion = reduceMotion
            onBack = state.onBack
            scanWindow = state.scanWindow
            showPreview = state.showPreview
            navigate = state.navigate
            atFirst = state.atFirst

            var next = state.first.map { [Level.detail($0)] } ?? []
            next.append(contentsOf: state.directories.map(Level.folder))
            if state.showsScan { next.append(.scan) }
            if isAnimating && (next != levels || reduceMotion) {
                cancelTransition()
                settle(popping ? 0 : 1)
            }
            if next.isEmpty {
                home.rootView = state.home
            } else if let first = state.first, state.directories.isEmpty {
                let content = state.makePage(first) { [weak self] visible in
                    guard let self, self.levels.first == .detail(first) else { return }
                    self.rootVisible = visible
                    if !visible, !self.usesDirectorySwipe, !self.isAnimating { self.setProgress(1) }
                }
                if let host = hosts[.detail(first)] {
                    host.rootView = content
                } else {
                    rootVisible = false
                    hosts[.detail(first)] = Host(rootView: content)
                }
            }
            guard levels != next else { return }
            let previous = page ?? home
            popping = next.isEmpty || next.count < levels.count && levels.starts(with: next)
            levels = next
            let target = host(at: next.last)
            guard previous !== target else { finishTransition(); return }
            previous.view.endEditing(true)
            UIView.performWithoutAnimation {
                place(popping ? previous : target, over: popping ? target : previous)
                view.layoutIfNeeded()
                matchWindowCorners()
                // 已经右滑的页面从当前帧继续退场。
                if !popping { setProgress(0) }
            }
            animate(to: popping ? 0 : 1)
        }

        // 收藏或归档直达深层时，只在实际显示或回拖预览时建立中间目录。
        private func host(at level: Level?) -> Host {
            guard let level else { return home }
            if let existing = hosts[level] { return existing }
            let host: Host
            switch level {
            case .folder(let route): host = Host(rootView: route.screen(navigate: navigate))
            case .scan: host = Host(rootView: AnyView(ScanProgressScreen(window: scanWindow, showPreview: showPreview)))
            case .detail: return home // 由 update 中的 makePage 创建。
            }
            hosts[level] = host
            return host
        }

        private func place(_ front: Host, over back: Host) {
            if back.parent == nil { mount(back) }
            if front.parent == nil { mount(front) }
            background = back
            page = front
            back.view.isHidden = false
            back.view.isUserInteractionEnabled = false
            back.view.accessibilityElementsHidden = true
            front.view.isHidden = false
            front.view.accessibilityViewIsModal = true
            front.view.clipsToBounds = true
            front.view.layer.cornerCurve = .continuous
            viewport.bringSubviewToFront(back.view)
            viewport.bringSubviewToFront(pageBacking)
            viewport.bringSubviewToFront(front.view)
        }

        private func finishTransition() {
            popping = false
            let current = host(at: levels.last)
            page = current === home ? nil : current
            if let owner = backPan.view, owner !== page?.view { owner.removeGestureRecognizer(backPan) }
            if let page, backPan.view == nil { page.view.addGestureRecognizer(backPan) }
            let retained = Set(levels)
            for (level, host) in hosts where !retained.contains(level) {
                host.willMove(toParent: nil)
                host.viewIfLoaded?.removeFromSuperview()
                host.removeFromParent()
                hosts[level] = nil
            }
            background = levels.dropLast().last.flatMap { hosts[$0] } ?? home
            for host in hosts.values where host !== page { host.view.isHidden = host !== background }
            home.view.isUserInteractionEnabled = page == nil
            home.view.accessibilityElementsHidden = page != nil
            current.view.isUserInteractionEnabled = true
            current.view.accessibilityElementsHidden = false
            current.view.transform = .identity
            pageBacking.isHidden = page == nil
            if page != nil {
                viewport.bringSubviewToFront(background.view)
                viewport.bringSubviewToFront(pageBacking)
                viewport.bringSubviewToFront(current.view)
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            matchWindowCorners()
            let width = viewport.bounds.width
            guard width > 0, lastWidth != width else { return }
            lastWidth = width
            // 转屏或分屏时丢弃旧宽度下的位移，避免露出底层空隙。
            guard page != nil else { return }
            backPan.isEnabled = false
            backPan.isEnabled = true
            cancelTransition()
            settle(popping ? 0 : 1)
        }

        func setProgress(_ progress: CGFloat) {
            let frame = TabPageMotion.frame(size: viewport.bounds.size, progress: progress,
                                            displayScale: traitCollection.displayScale)
            UIView.performWithoutAnimation {
                // 子页始终保持完整圆角。底色和位移在同一帧提交，不改变 TabView。
                if pageBacking.isHidden == frame.aligned { pageBacking.isHidden = !frame.aligned }
                if background.view.transform.tx != frame.home {
                    background.view.transform = CGAffineTransform(translationX: frame.home, y: 0)
                }
                if page?.view.transform.tx != frame.page {
                    page?.view.transform = CGAffineTransform(translationX: frame.page, y: 0)
                }
            }
        }

        private func animate(to target: CGFloat) {
            guard let page else { return }
            // 手势松开或扫描中断推入时，从上一次实际绘制的位置续接。
            let width = view.bounds.width
            let start = 1 - page.view.transform.tx / max(width, 1)
            page.view.isUserInteractionEnabled = false
            guard !reduceMotion, view.window != nil, width > 0, abs(target - start) > 0.001 else {
                settle(target)
                return
            }

            let frames = TabPageMotion.travel(from: start, to: target, size: viewport.bounds.size,
                                               scale: traitCollection.displayScale)
            let id = UUID()
            transitionID = id
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard let self, self.transitionID == id else { return }
                    self.transitionID = nil
                    self.settle(target)
                }
            }
            setProgress(target)
            let slide = CAKeyframeAnimation(keyPath: "transform.translation.x")
            slide.duration = TabPageMotion.duration
            slide.values = frames.map { NSNumber(value: Double($0.home)) }
            background.view.layer.add(slide, forKey: Self.transitionKey)
            slide.values = frames.map { NSNumber(value: Double($0.page)) }
            page.view.layer.add(slide, forKey: Self.transitionKey)

            // 只在页面对齐时遮住下层的圆角。结束前保持终点，不让返回动画闪白。
            let cover = CAKeyframeAnimation(keyPath: "opacity")
            cover.duration = slide.duration
            cover.calculationMode = .discrete
            cover.values = frames.map { NSNumber(value: $0.aligned ? 1 : 0) }
            pageBacking.isHidden = false
            pageBacking.layer.opacity = target == 1 ? 1 : 0
            pageBacking.layer.add(cover, forKey: Self.transitionKey)
            CATransaction.commit()
        }

        private func cancelTransition() {
            transitionID = nil
            background.view.layer.removeAnimation(forKey: Self.transitionKey)
            page?.view.layer.removeAnimation(forKey: Self.transitionKey)
            pageBacking.layer.removeAnimation(forKey: Self.transitionKey)
        }

        private func settle(_ target: CGFloat) {
            setProgress(target)
            finishTransition()
            UIView.performWithoutAnimation { pageBacking.layer.opacity = 1 }
        }

        private var canGoBack: Bool {
            !isAnimating && !popping && (usesDirectorySwipe || (atFirst && rootVisible))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard canGoBack, let page else { return false }
            edgeStart = touch.location(in: view).x <= view.safeAreaInsets.left + 24
            if edgeStart { return true }

            // 屏幕边缘优先返回；内容区保留开关、分段、策略分页及预览横滑。
            if !usesDirectorySwipe && touch.startsInControl { return false }
            var hit = touch.view
            while let current = hit, current !== page.view {
                if let scroll = current as? UIScrollView,
                   scroll.contentSize.width > scroll.bounds.width + 1,
                   scroll.contentOffset.x > -scroll.adjustedContentInset.left + 1 {
                    return false
                }
                hit = current.superview
            }
            return true
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            // 海报带内的手势优先翻页。边缘返回仍由 TwoPagePan 的起点判定保留。
            (levels.last == .scan || (!usesDirectorySwipe && !edgeStart)) && other is TwoPagePan.Pan
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            canGoBack && TabPageMotion.beginsBackSwipe(velocity: backPan.velocity(in: view))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard canGoBack, let surface = backPan.view else { return false }
            if usesDirectorySwipe {
                guard let list = other.view as? UIScrollView, list.isDescendant(of: surface) else { return false }
                return other === list.panGestureRecognizer && list.contentSize.width <= list.bounds.width + 1
            }
            guard edgeStart else { return false }
            return other is UIPanGestureRecognizer && other.view?.isDescendant(of: surface) == true
        }

        @objc private func drag(_ pan: UIPanGestureRecognizer) {
            let width = view.bounds.width
            guard canGoBack, let page, width > 0 else { return }
            let distance = pan.translation(in: view).x
            if pan.state == .began {
                direction = DirectorySwipeDirection()
                dragOrigin = distance
                let below = host(at: levels.dropLast().last)
                if background !== below {
                    UIView.performWithoutAnimation {
                        place(page, over: below)
                        view.layoutIfNeeded()
                        setProgress(1)
                    }
                }
            }
            if usesDirectorySwipe { direction.track(distance) }
            switch pan.state {
            case .changed:
                if !reduceMotion {
                    setProgress(TabPageMotion.dragProgress(translation: distance, origin: dragOrigin, width: width))
                }
            case .ended:
                let speed = pan.velocity(in: view).x
                let goBack = usesDirectorySwipe
                    ? !direction.returningToOrigin && DirectoryListMotion.shouldGoUp(distance: distance, speed: speed, width: width)
                    : TabPageMotion.shouldReturn(distance: distance, speed: speed, width: width)
                guard goBack else { animate(to: 1); return }
                if case .folder(let route) = levels.last { route.back(using: navigate) }
                else { onBack?() }
            case .cancelled, .failed:
                animate(to: 1)
            default:
                break
            }
        }
    }
}
