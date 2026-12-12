#if !SWIFT_PACKAGE
import XCTest
import UIKit
import SwiftUI
@testable import MediaMindAI

final class TabPageTransitionTests: XCTestCase {
    func testBothSurfacesUseTheSameProgress() {
        for width: CGFloat in [320, 375, 390, 428, 744, 1024] {
            for step in 0...100 {
                let progress = CGFloat(step) / 100
                let x = TabPageMotion.offsets(width: width, progress: progress)
                XCTAssertEqual(x.page, width * (1 - progress), accuracy: 0.001)
                XCTAssertEqual(x.home, -0.30 * (width - x.page), accuracy: 0.001)
                XCTAssertGreaterThanOrEqual(width + x.home, x.page - 0.001)
            }
            let half = TabPageMotion.offsets(width: width, progress: 0.5)
            XCTAssertEqual(half.home, -width * 0.15, accuracy: 0.001)
            XCTAssertEqual(half.page, width / 2, accuracy: 0.001)
        }
    }

    func testCancelReverseAndFlick() {
        let width: CGFloat = 428
        XCTAssertFalse(TabPageMotion.shouldReturn(distance: 5, speed: 1200, width: width))
        XCTAssertFalse(TabPageMotion.shouldReturn(distance: 55, speed: 0, width: width))
        XCTAssertFalse(TabPageMotion.shouldReturn(distance: 210, speed: -400, width: width))
        XCTAssertTrue(TabPageMotion.shouldReturn(distance: 60, speed: 850, width: width))
        XCTAssertTrue(TabPageMotion.shouldReturn(distance: 210, speed: 0, width: width))
    }

    @MainActor
    func testNativeTabBarStaysMountedDuringPartialCover() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let tabs = AnyView(TabView {
            Text("云盘").tabItem { Label("云盘", systemImage: "cloud.fill") }
            Text("任务").tabItem { Label("任务", systemImage: "bolt.fill") }
            Text("设置").tabItem { Label("设置", systemImage: "gearshape.fill") }
        })
        let host = TabPageContainer.Controller(home: tabs)
        host.traitOverrides.horizontalSizeClass = .compact
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        let home = try XCTUnwrap(host.children.first?.view)
        func tabBar(in view: UIView) -> UITabBar? {
            if let bar = view as? UITabBar { return bar }
            for child in view.subviews {
                if let bar = tabBar(in: child) { return bar }
            }
            return nil
        }
        for _ in 0..<30 where tabBar(in: home) == nil {
            try await Task.sleep(for: .milliseconds(16))
        }
        let bar = try XCTUnwrap(tabBar(in: home))
        let width = host.view.bounds.width
        let initial = bar.convert(bar.bounds, to: host.view)
        XCTAssertGreaterThan(initial.width, 0)

        var state = TabPageContainer(home: tabs, first: .settings(.scrape), atFirst: true,
                                     onBack: {}, makePage: { _, _ in AnyView(NavigationStack { Text("刮削策略") }) })
        host.update(state, reduceMotion: true)
        let front = try XCTUnwrap(host.children.last?.view)
        XCTAssertEqual(host.children.count, 2)
        XCTAssertTrue(front.superview === home.superview)
        XCTAssertTrue(host.view.subviews.last === front)
        XCTAssertFalse(home.isUserInteractionEnabled)
        XCTAssertTrue(home.accessibilityElementsHidden)
        XCTAssertEqual(front.bounds.size, home.bounds.size)

        // 重放刚入屏、推到半程、完全覆盖、右滑取消和返回。逐步核对真实 UITabBar 的实例和坐标。
        for progress: CGFloat in [0.13, 0.5, 0.75, 1, 0.5, 1, 0.5, 0.25] {
            host.setProgress(progress)
            let rect = bar.convert(bar.bounds, to: host.view)
            XCTAssertTrue(tabBar(in: home) === bar)
            XCTAssertTrue(bar.window === window)
            var ancestor: UIView? = bar
            while let view = ancestor {
                XCTAssertFalse(view.isHidden)
                XCTAssertGreaterThan(view.alpha, 0.99)
                ancestor = view.superview
            }
            XCTAssertEqual(rect.minX, initial.minX - width * progress * 0.30, accuracy: 1)
            XCTAssertEqual(front.frame.minX, width * (1 - progress), accuracy: 1)
            if progress == 0.5 {
                XCTAssertLessThan(rect.minX, front.frame.minX)
                XCTAssertGreaterThan(rect.maxX, front.frame.minX)
            }
        }
        state = TabPageContainer(home: tabs, first: nil, atFirst: false, onBack: {}, makePage: state.makePage)
        host.update(state, reduceMotion: true)
        XCTAssertNil(front.superview)
        XCTAssertEqual(host.children.count, 1)
        XCTAssertTrue(home.isUserInteractionEnabled)
        XCTAssertFalse(home.accessibilityElementsHidden)
        XCTAssertTrue(home.transform.isIdentity)
        XCTAssertTrue(tabBar(in: home) === bar)
    }
}
#endif
