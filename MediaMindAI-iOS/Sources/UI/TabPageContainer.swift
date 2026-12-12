import SwiftUI
import UIKit

/// 位置和圆角共享同一进度。进度 0 为主页，1 为子页完全覆盖。
enum TabPageMotion {
    static let duration: TimeInterval = 0.42

    static func springFraction(after elapsed: TimeInterval) -> CGFloat {
        guard elapsed < duration else { return 1 }
        // 沿用原先质量 1、刚度 625、阻尼 50、初速度 0 的临界阻尼弹簧。
        let t = 25 * max(0, elapsed)
        return CGFloat(1 - (1 + t) * exp(-t))
    }

    static func frame(size: CGSize, progress: CGFloat) -> (home: CGFloat, page: CGFloat, radius: CGFloat) {
        let p = min(1, max(0, progress))
        let travel = size.width * p
        // 还剩 20% 屏宽时开始收圆角，最后 2% 保持直边。反向拖动沿相同曲线展开。
        let t = min(1, max(0, (0.98 - p) / (0.98 - 0.80)))
        let radius = min(size.width, size.height) * 0.13 * t * t * (3 - 2 * t)
        return (-0.30 * travel, size.width - travel, radius)
    }

    static func shouldReturn(distance: CGFloat, speed: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, distance >= 32, speed > -180 else { return false }
        return distance + speed * 0.16 >= min(width / 3, 180)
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
        private let home: UIHostingController<AnyView>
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
            view.clipsToBounds = true
            mount(home)
        }

        private func mount(_ host: UIHostingController<AnyView>) {
            addChild(host)
            let surface = host.view!
            surface.backgroundColor = .systemBackground
            surface.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(surface)
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                surface.topAnchor.constraint(equalTo: view.topAnchor),
                surface.bottomAnchor.constraint(equalTo: view.bottomAnchor)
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
                host.view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
                host.view.addGestureRecognizer(backPan)
                view.layoutIfNeeded()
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
            home.view.transform = .identity
            home.view.isUserInteractionEnabled = true
            home.view.accessibilityElementsHidden = false
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            let width = view.bounds.width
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
            let frame = TabPageMotion.frame(size: view.bounds.size, progress: progress)
            UIView.performWithoutAnimation {
                home.view.transform = CGAffineTransform(translationX: frame.home, y: 0)
                page?.view.transform = CGAffineTransform(translationX: frame.page, y: 0)
                page?.view.layer.cornerRadius = frame.radius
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

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            let v = backPan.velocity(in: view)
            return atFirst && rootVisible && !isAnimating && v.x > abs(v.y) * 1.4
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard edgeStart, atFirst, rootVisible, let surface = backPan.view else { return false }
            return other is UIPanGestureRecognizer && other.view?.isDescendant(of: surface) == true
        }

        @objc private func drag(_ pan: UIPanGestureRecognizer) {
            let width = view.bounds.width
            guard atFirst, rootVisible, !isAnimating, width > 0 else { return }
            let distance = pan.translation(in: view).x
            switch pan.state {
            case .began, .changed:
                if !reduceMotion { setProgress(1 - distance / width) }
            case .ended:
                if TabPageMotion.shouldReturn(distance: distance, speed: pan.velocity(in: view).x, width: width) {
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
