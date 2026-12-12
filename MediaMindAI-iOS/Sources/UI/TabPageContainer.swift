import SwiftUI
import UIKit

/// 同一进度同时驱动主页和子页。进度 0 为主页，1 为子页完全覆盖。
enum TabPageMotion {
    static func offsets(width: CGFloat, progress: CGFloat) -> (home: CGFloat, page: CGFloat) {
        let travel = width * min(1, max(0, progress))
        return (-0.30 * travel, width - travel)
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
        private var animator: UIViewPropertyAnimator?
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
                if !visible, self.animator == nil {
                    self.setProgress(1)
                    self.page?.view.layer.cornerRadius = 0
                }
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
            animator?.stopAnimation(true)
            animator = nil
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
            if let animator {
                animator.stopAnimation(false)
                animator.finishAnimation(at: .end)
            }
            if page != nil {
                let wasVisible = rootVisible
                rootVisible = false
                backPan.isEnabled = false
                backPan.isEnabled = true
                rootVisible = wasVisible
                setProgress(1)
                page?.view.layer.cornerRadius = 0
            }
        }

        func setProgress(_ progress: CGFloat) {
            let x = TabPageMotion.offsets(width: view.bounds.width, progress: progress)
            home.view.transform = CGAffineTransform(translationX: x.home, y: 0)
            page?.view.transform = CGAffineTransform(translationX: x.page, y: 0)
        }

        private func roundLeadingEdge() {
            page?.view.layer.cornerRadius = min(view.bounds.width, view.bounds.height) * 0.13
        }

        private func animate(to target: CGFloat) {
            guard let page else { return }
            if let animator {
                // 扫描可能恰好在目录打开时结束。从当前渲染位置返回。
                let x = page.view.layer.presentation()?.affineTransform().tx ?? page.view.transform.tx
                animator.stopAnimation(true)
                self.animator = nil
                setProgress(1 - x / max(view.bounds.width, 1))
            }
            guard !reduceMotion, view.window != nil, view.bounds.width > 0 else {
                setProgress(target)
                settle(target)
                return
            }
            roundLeadingEdge()
            page.view.isUserInteractionEnabled = false
            let spring = UISpringTimingParameters(mass: 1, stiffness: 625, damping: 50, initialVelocity: .zero)
            let animation = UIViewPropertyAnimator(duration: 0.42, timingParameters: spring)
            animator = animation
            animation.addAnimations { [weak self] in self?.setProgress(target) }
            animation.addCompletion { [weak self] _ in self?.settle(target) }
            animation.startAnimation()
        }

        private func settle(_ target: CGFloat) {
            animator = nil
            if target == 0 {
                removePage()
            } else {
                page?.view.layer.cornerRadius = 0
                page?.view.isUserInteractionEnabled = true
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard atFirst, rootVisible, animator == nil, let page else { return false }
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
            return atFirst && rootVisible && animator == nil && v.x > abs(v.y) * 1.4
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard edgeStart, atFirst, rootVisible, let surface = backPan.view else { return false }
            return other is UIPanGestureRecognizer && other.view?.isDescendant(of: surface) == true
        }

        @objc private func drag(_ pan: UIPanGestureRecognizer) {
            let width = view.bounds.width
            guard atFirst, rootVisible, animator == nil, width > 0 else { return }
            let distance = pan.translation(in: view).x
            switch pan.state {
            case .began, .changed:
                if !reduceMotion {
                    roundLeadingEdge()
                    setProgress(1 - distance / width)
                }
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
