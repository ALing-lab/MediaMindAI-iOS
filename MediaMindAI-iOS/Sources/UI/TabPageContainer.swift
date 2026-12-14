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

    static func beginsBackSwipe(velocity: CGPoint, directoryEdge: Bool) -> Bool {
        // 从目录左缘起手时允许少许斜向位移，纵向滚动和下拉仍交给列表。
        velocity.x > abs(velocity.y) * (directoryEdge ? 1.1 : 1.4)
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

extension UIGestureRecognizer {
    func isVerticalListPan(inside surface: UIView?) -> Bool {
        guard let surface, let list = view as? UIScrollView, list.isDescendant(of: surface),
              self === list.panGestureRecognizer else { return false }
        return list.contentSize.width <= list.bounds.width + 1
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
        private var page: UIHostingController<AnyView>?
        private var route: MainRoute?
        private let movement = MediaPageMovement()
        private var isAnimating: Bool { movement.position != nil }
        private var lastWidth: CGFloat = 0
        private var rootVisible = false
        private var atFirst = false
        private var reduceMotion = false
        private var onBack: (() -> Void)?
        private var edgeStart = false
        private var dragOrigin: CGFloat = 0
        private var directoryDirection = DirectorySwipeDirection()

        private lazy var backPan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            return pan
        }()

        init(home: AnyView) {
            self.home = UIHostingController(rootView: home)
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
            pageBacking.backgroundColor = .systemBackground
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
            surface.backgroundColor = .systemBackground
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
            onBack = state.onBack
            atFirst = state.atFirst
            self.reduceMotion = reduceMotion

            guard let first = state.first else {
                home.rootView = state.home
                guard route != nil else { return }
                route = nil
                page?.view.endEditing(true)
                animate(to: 0)
                return
            }

            let content = state.makePage(first) { [weak self] visible in
                guard let self, self.route == first else { return }
                self.rootVisible = visible
                if !visible, !self.isAnimating { self.setProgress(1) }
            }
            if route == first, let page {
                page.rootView = content
                return
            }

            // 只在首层目的地变更时建立前景。更深层的推入和返回由其 NavigationStack 管理。
            removePage()
            route = first
            let host = UIHostingController(rootView: content)
            page = host
            home.view.isUserInteractionEnabled = false
            home.view.accessibilityElementsHidden = true
            UIView.performWithoutAnimation {
                mount(host)
                host.view.accessibilityViewIsModal = true
                host.view.clipsToBounds = true
                host.view.layer.cornerCurve = .continuous
                host.view.addGestureRecognizer(backPan)
                view.layoutIfNeeded()
                matchWindowCorners()
                setProgress(0)
            }
            animate(to: 1)
        }

        private func removePage() {
            movement.reset()
            guard let page else { return }
            page.view.removeGestureRecognizer(backPan)
            page.willMove(toParent: nil)
            page.view.removeFromSuperview()
            page.removeFromParent()
            self.page = nil
            rootVisible = false
            pageBacking.isHidden = true
            home.view.transform = .identity
            home.view.isUserInteractionEnabled = true
            home.view.accessibilityElementsHidden = false
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            matchWindowCorners()
            let width = viewport.bounds.width
            guard width > 0, lastWidth != width else { return }
            lastWidth = width
            // 转屏或分屏时丢弃旧宽度下的位移，避免露出底层空隙。
            guard page != nil else { return }
            guard route != nil else { removePage(); return }
            movement.reset()
            let wasVisible = rootVisible
            rootVisible = false
            backPan.isEnabled = false
            backPan.isEnabled = true
            rootVisible = wasVisible
            settle(1)
        }

        func setProgress(_ progress: CGFloat) {
            let frame = TabPageMotion.frame(size: viewport.bounds.size, progress: progress,
                                            displayScale: traitCollection.displayScale)
            UIView.performWithoutAnimation {
                // 子页始终保持完整圆角。底色和位移在同一帧提交，不改变 TabView。
                pageBacking.isHidden = !frame.aligned
                home.view.transform = CGAffineTransform(translationX: frame.home, y: 0)
                page?.view.transform = CGAffineTransform(translationX: frame.page, y: 0)
            }
        }

        private func animate(to target: CGFloat) {
            guard let page else { return }
            // 手势松开或扫描中断推入时，从上一次实际绘制的位置续接。
            let width = view.bounds.width
            let start = 1 - page.view.transform.tx / max(width, 1)
            page.view.isUserInteractionEnabled = false
            movement.settle(from: start, to: target,
                            animated: !reduceMotion && view.window != nil && width > 0,
                            timing: .tabPage,
                            onFrame: { [weak self] value in self?.setProgress(value) },
                            completion: { [weak self] in self?.settle(target) })
        }

        private func settle(_ target: CGFloat) {
            setProgress(target)
            if target == 0 {
                removePage()
            } else {
                page?.view.isUserInteractionEnabled = true
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard atFirst, rootVisible, !isAnimating, let page else { return false }
            edgeStart = touch.location(in: view).x <= view.safeAreaInsets.left + 24
            if edgeStart { return true }

            // 屏幕边缘优先返回；内容区保留开关、分段、策略分页及预览横滑。
            var hit = touch.view
            while let current = hit, current !== page.view {
                if current is UISwitch || current is UISegmentedControl || current is UISlider { return false }
                if let scroll = current as? UIScrollView,
                   scroll.contentSize.width > scroll.bounds.width + 1,
                   scroll.contentOffset.x > -scroll.adjustedContentInset.left + 1 {
                    return false
                }
                hit = current.superview
            }
            return true
        }

        private var atDirectoryRoot: Bool {
            guard case .folder = route else { return false }
            return atFirst && rootVisible && !isAnimating
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard atFirst, rootVisible, !isAnimating else { return false }
            return TabPageMotion.beginsBackSwipe(velocity: backPan.velocity(in: view),
                                                 directoryEdge: atDirectoryRoot && edgeStart)
        }

        // List 的滚动识别器可能先开始。只与当前目录内的纵向滚动共存，
        // 不让两者再建立等待失败的依赖，也不接管子目录的系统返回。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            gestureRecognizer === backPan && atDirectoryRoot && other.isVerticalListPan(inside: backPan.view)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard edgeStart, atFirst, rootVisible, let surface = backPan.view,
                  !(atDirectoryRoot && other.isVerticalListPan(inside: surface)) else { return false }
            return other is UIPanGestureRecognizer && other.view?.isDescendant(of: surface) == true
        }

        @objc private func drag(_ pan: UIPanGestureRecognizer) {
            let width = view.bounds.width
            guard atFirst, rootVisible, !isAnimating, width > 0 else { return }
            let distance = pan.translation(in: view).x
            if pan.state == .began { directoryDirection = DirectorySwipeDirection() }
            if atDirectoryRoot { directoryDirection.track(distance) }
            switch pan.state {
            case .began:
                // 识别手势前已积累的距离不参与位移，第一帧仍贴合窗口。
                dragOrigin = distance
            case .changed:
                if !reduceMotion {
                    setProgress(TabPageMotion.dragProgress(translation: distance, origin: dragOrigin, width: width))
                }
            case .ended:
                if !directoryDirection.returningToOrigin,
                   TabPageMotion.shouldReturn(distance: distance, speed: pan.velocity(in: view).x, width: width) {
                    onBack?()
                } else {
                    animate(to: 1)
                }
            case .cancelled, .failed:
                animate(to: 1)
            default:
                break
            }
        }
    }
}
