#if !SWIFT_PACKAGE
import XCTest
import UIKit
import SwiftUI
@testable import MediaMindAI

final class TabPageTransitionTests: XCTestCase {
    func testBothSurfacesUseTheSameProgress() {
        for width: CGFloat in [320, 375, 390, 428, 744, 1024] {
            let size = CGSize(width: width, height: 926)
            for step in 0...100 {
                let progress = CGFloat(step) / 100
                let x = TabPageMotion.frame(size: size, progress: progress, displayScale: 3)
                XCTAssertEqual(x.page, width * (1 - progress), accuracy: 0.001)
                XCTAssertEqual(x.home, -0.30 * (width - x.page), accuracy: 0.001)
                XCTAssertGreaterThanOrEqual(width + x.home, x.page - 0.001)
            }
            let half = TabPageMotion.frame(size: size, progress: 0.5, displayScale: 3)
            XCTAssertEqual(half.home, -width * 0.15, accuracy: 0.001)
            XCTAssertEqual(half.page, width / 2, accuracy: 0.001)
        }
    }

    func testRadiusMatchesTheWindowAndIsIndependentOfTravel() {
        for size in [CGSize(width: 428, height: 926), CGSize(width: 926, height: 428),
                     CGSize(width: 320, height: 568), CGSize(width: 744, height: 1133)] {
            let measured: CGFloat = 53.333
            XCTAssertEqual(TabPageMotion.cornerRadius(size: size, systemRadius: measured, roundedPhone: true),
                           measured)
            XCTAssertEqual(TabPageMotion.cornerRadius(size: size, systemRadius: 0, roundedPhone: true),
                           min(size.width, size.height) / 8)
            XCTAssertEqual(TabPageMotion.cornerRadius(size: size, systemRadius: 0, roundedPhone: false), 0)
        }
        XCTAssertEqual(TabPageMotion.cornerRadius(size: .zero, systemRadius: 53, roundedPhone: true), 0)
    }

    func testPushAndCancelledSwipesAlignToTheLastPixel() {
        let size = CGSize(width: 428, height: 926)
        // 旧录屏中的三次短滑，以及新参考录屏中接近贴边的慢拖。
        for distance: CGFloat in [1284, 122, 109, 135, 38, 10, 1] {
            let start = 1 - distance / 1284
            for fps in [30, 60, 120] {
                var previous = size.width
                for tick in 0...Int(ceil(TabPageMotion.duration * Double(fps))) {
                    let elapsed = Double(tick) / Double(fps)
                    let p = start + (1 - start) * TabPageMotion.springFraction(after: elapsed)
                    let frame = TabPageMotion.frame(size: size, progress: p, displayScale: 3)
                    XCTAssertLessThanOrEqual(frame.page, previous)
                    XCTAssertGreaterThanOrEqual(frame.page, 0)
                    XCTAssertEqual(frame.page, size.width * (1 - p), accuracy: 0.5 / 3)
                    XCTAssertTrue(frame.page == 0 || frame.page * 3 >= 1)
                    XCTAssertEqual(frame.aligned, frame.page == 0)
                    previous = frame.page
                }
                XCTAssertEqual(previous, 0)
            }
        }
    }

    func testSubpixelAlignmentWhenReversing() {
        let size = CGSize(width: 428, height: 926)
        for scale: CGFloat in [1, 2, 3] {
            for pixels: CGFloat in [2, 1.4, 1, 0.51, 0.49, 0, -2, 0.49, 0.51, 1, 1.4, 2] {
                let p = 1 - pixels / (size.width * scale)
                let frame = TabPageMotion.frame(size: size, progress: p, displayScale: scale)
                XCTAssertEqual(frame.page * scale, pixels < 0.5 ? 0 : max(1, pixels), accuracy: 0.0001)
                XCTAssertEqual(frame.home, -0.3 * (size.width - frame.page), accuracy: 0.0001)
                XCTAssertEqual(frame.aligned, pixels < 0.5)
            }
        }
    }

    func testBackSwipeStartsAtTheMatchedEdge() {
        let size = CGSize(width: 428, height: 926)
        for scale: CGFloat in [1, 2, 3] {
            // 模拟手势刚被识别、缓慢右滑、反向贴边后不松手再次右滑。
            for origin: CGFloat in [0, 6, 14] {
                for delta: CGFloat in [0, 0.49, 0.51, 1, 2, 12, 2, 1, 0, -1, 1] {
                    let p = TabPageMotion.dragProgress(translation: origin + delta / scale,
                                                       origin: origin, width: size.width)
                    let frame = TabPageMotion.frame(size: size, progress: p, displayScale: scale)
                    let expected: CGFloat = delta < 0.5 ? 0 : max(1, delta)
                    XCTAssertEqual(frame.page * scale, expected, accuracy: 0.0001)
                    XCTAssertEqual(frame.aligned, expected == 0)
                }
            }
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

    func testDirectoryBackDirectionPreservesVerticalScrolling() {
        for edge in [false, true] {
            XCTAssertTrue(TabPageMotion.beginsBackSwipe(velocity: CGPoint(x: 200, y: 30), directoryEdge: edge))
            for v in [CGPoint.zero, CGPoint(x: -210, y: 0), CGPoint(x: 35, y: 120),
                      CGPoint(x: 10, y: -150), CGPoint(x: 95, y: 95)] {
                XCTAssertFalse(TabPageMotion.beginsBackSwipe(velocity: v, directoryEdge: edge))
            }
        }
        let diagonal = CGPoint(x: 125, y: -100)
        XCTAssertTrue(TabPageMotion.beginsBackSwipe(velocity: diagonal, directoryEdge: true))
        XCTAssertFalse(TabPageMotion.beginsBackSwipe(velocity: diagonal, directoryEdge: false))
    }

    func testDirectoryPullbackCancelsEvenAfterPausingPastThreshold() {
        var direction = DirectorySwipeDirection()
        for x: CGFloat in [10, 100, 240, 235, 238] {
            direction.track(x)
            XCTAssertFalse(direction.returningToOrigin)
        }
        for x: CGFloat in [215, 190, 190, 195] {
            direction.track(x)
            XCTAssertTrue(direction.returningToOrigin)
        }
        direction.track(230)
        XCTAssertFalse(direction.returningToOrigin)
        direction.track(0)
        XCTAssertTrue(direction.returningToOrigin)
    }

    func testQuietDirectoryRefreshNeedsRealVerticalOverscroll() {
        XCTAssertTrue(DirectoryListMotion.shouldRefresh(translation: CGPoint(x: 8, y: 110), overscroll: 50))
        XCTAssertFalse(DirectoryListMotion.shouldRefresh(translation: CGPoint(x: 8, y: 110), overscroll: 49))
        for translation in [CGPoint(x: 140, y: 70), CGPoint(x: -90, y: 52), CGPoint(x: 2, y: -120),
                            CGPoint(x: 0, y: 50), CGPoint(x: 20, y: 0), CGPoint(x: 60, y: 60)] {
            XCTAssertFalse(DirectoryListMotion.shouldRefresh(translation: translation, overscroll: 80))
        }
    }

    func testSubdirectoryTracksEarlyWithoutCommittingTheBackSwipe() {
        var motion = DirectoryListMotion()
        for x: CGFloat in [0, 1, 3, 3.9] {
            XCTAssertEqual(motion.leadingOffset(CGPoint(x: x, y: 1), scale: 3), 0)
        }
        for x: CGFloat in [4, 5, 8, 12, 15, 26, 9, 4, 0, -5, 8] {
            XCTAssertEqual(motion.leadingOffset(CGPoint(x: x, y: 1), scale: 3), min(12, max(0, x - 3)))
            XCTAssertFalse(TabPageMotion.shouldReturn(distance: x, speed: 1200, width: 390))
        }
        for scale: CGFloat in [2, 3] {
            var previous: CGFloat = 0
            var updates = 0
            for i in 0...2000 {
                let x = CGFloat(i) / 10
                let offset = motion.leadingOffset(CGPoint(x: x, y: 0), scale: scale)
                if offset != previous { updates += 1 }
                previous = offset
            }
            XCTAssertEqual(previous, 12)
            XCTAssertEqual(updates, Int(12 * scale))
        }
    }

    func testSubdirectoryScrollCannotBecomeLeadingMotion() {
        for start in [CGPoint(x: 1, y: 5), CGPoint(x: 1, y: -6), CGPoint(x: -5, y: 1),
                      CGPoint(x: 4, y: 4)] {
            var motion = DirectoryListMotion()
            XCTAssertEqual(motion.leadingOffset(start, scale: 2), 0)
            XCTAssertTrue(motion.rejected)
            XCTAssertEqual(motion.leadingOffset(CGPoint(x: 100, y: 8), scale: 2), 0)
        }
    }

    @MainActor
    func testDirectoryPanSharesOnlyTheRootList() throws {
        let request = CloudDirectoryRequest(account: DriveAccount(provider: .webdav, label: "目录"),
                                            favorite: nil, onFavoritesChanged: {})
        let first = MainRoute.folder(try XCTUnwrap(CloudFolderRoute.initial(request).first))
        let home = AnyView(Color.black)
        let host = TabPageContainer.Controller(home: home)
        var visible: ((Bool) -> Void)?
        func present(atRoot: Bool) {
            let state = TabPageContainer(home: home, first: first, atFirst: atRoot, onBack: {},
                                         makePage: { _, report in visible = report; return home })
            host.update(state, reduceMotion: true)
        }
        present(atRoot: true)
        visible?(true)
        let front = try XCTUnwrap(host.children.last?.view)
        let pan = try XCTUnwrap(front.gestureRecognizers?.first { $0.delegate === host })
        let list = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        front.addSubview(list)
        func sharesScroll() -> Bool {
            host.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: list.panGestureRecognizer)
        }
        list.contentSize = CGSize(width: 390, height: 1600)
        XCTAssertTrue(sharesScroll())
        XCTAssertFalse(host.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: UITapGestureRecognizer()))
        list.contentSize.width = 780
        XCTAssertFalse(sharesScroll())
        list.contentSize.width = 390
        visible?(false)
        XCTAssertFalse(sharesScroll())
        visible?(true)
        present(atRoot: false)
        XCTAssertFalse(sharesScroll())
        present(atRoot: true)
        XCTAssertTrue(sharesScroll())
        list.removeFromSuperview()
        XCTAssertFalse(sharesScroll())
    }

    @MainActor
    func testCoveredCornerPixelsAreIndependentOfHomeColor() async throws {
        let host = TabPageContainer.Controller(home: AnyView(Color.black))
        host.traitOverrides.userInterfaceStyle = .dark
        host.view.frame = CGRect(x: 0, y: 0, width: 428, height: 926)
        host.view.layoutIfNeeded()
        let state = TabPageContainer(home: AnyView(Color.black), first: .settings(.ai), atFirst: true,
                                     onBack: {}, makePage: { _, _ in AnyView(Color.black) })
        host.update(state, reduceMotion: true)
        host.view.layoutIfNeeded()
        let home = try XCTUnwrap(host.children.first?.view)
        let front = try XCTUnwrap(host.children.last?.view)
        let viewport = try XCTUnwrap(home.superview)
        // 脱离窗口运行时也用圆角。两块纯色面板隔离真实列表及玻璃材质的变化。
        viewport.layer.cornerRadius = 53
        front.layer.cornerRadius = 53
        let marker = UIView(frame: home.bounds)
        home.addSubview(marker)
        let cover = UIView(frame: front.bounds)
        cover.backgroundColor = .black
        front.addSubview(cover)

        for scale: CGFloat in [2, 3] {
            let size = CGSize(width: 96, height: 96)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = true
            format.preferredRange = .standard
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            func pixels(behind color: UIColor) throws -> Data {
                marker.backgroundColor = color
                let image = renderer.image { output in
                    let context = output.cgContext
                    context.setFillColor(UIColor.black.cgColor)
                    context.fill(CGRect(origin: .zero, size: size))
                    context.translateBy(x: 0, y: size.height - viewport.bounds.height)
                    viewport.layer.render(in: context)
                }
                let data = try XCTUnwrap(image.cgImage?.dataProvider?.data)
                return data as Data
            }

            // 覆盖、短滑、取消、再次滑动、再次贴边。先用露出时的色差验证采样有效。
            let firstPixel = 1 / (viewport.bounds.width * scale)
            for progress: CGFloat in [0.9, 1, 1 - firstPixel, 1 - 2 * firstPixel, 1, 0.98, 1, 0.5, 1] {
                host.setProgress(progress)
                let dark = try pixels(behind: .black)
                let bright = try pixels(behind: .white)
                XCTAssertEqual(dark == bright, progress == 1, "scale=\(scale), progress=\(progress)")
            }
        }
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
        let viewport = try XCTUnwrap(home.superview)
        XCTAssertTrue(front.superview === viewport)
        XCTAssertTrue(viewport.subviews.last === front)
        XCTAssertTrue(viewport.clipsToBounds && front.clipsToBounds)
        XCTAssertEqual(viewport.bounds, front.bounds)
        XCTAssertEqual(viewport.layer.cornerCurve, .continuous)
        XCTAssertEqual(viewport.layer.cornerCurve, front.layer.cornerCurve)
        let windowCorners = viewport.layer.maskedCorners
        XCTAssertFalse(windowCorners.isEmpty)
        XCTAssertEqual(front.layer.maskedCorners, windowCorners)
        let backing = try XCTUnwrap(viewport.subviews.first { $0 !== front && $0 !== home })
        XCTAssertFalse(backing.isUserInteractionEnabled)
        XCTAssertEqual(backing.frame, viewport.bounds)
        XCTAssertFalse(backing.isHidden)
        let radius = viewport.layer.cornerRadius
        if host.traitCollection.userInterfaceIdiom == .phone && host.view.safeAreaInsets.bottom > 0 {
            XCTAssertGreaterThan(radius, 0)
        }
        if #available(iOS 26.0, *) {
            let native = host.view.effectiveRadius(corner: .allCorners)
            if native > 0 { XCTAssertEqual(radius, native, accuracy: 0.001) }
            let report = XCTAttachment(string: "UIKit 返回 \(native) pt，实际使用 \(radius) pt")
            report.name = "窗口圆角"
            report.lifetime = .keepAlways
            add(report)
        }
        XCTAssertFalse(home.isUserInteractionEnabled)
        XCTAssertTrue(home.accessibilityElementsHidden)
        XCTAssertEqual(front.bounds.size, home.bounds.size)

        // 重放刚入屏、推到半程、完全覆盖、右滑取消和返回。逐步核对真实 UITabBar 的实例和坐标。
        let scale = max(1, host.traitCollection.displayScale)
        let firstPixel = 1 / (width * scale)
        let steps: [CGFloat] = [0.13, 0.5, 0.80, 0.89, 0.98, 0.999, 1,
                                1 - 0.49 * firstPixel, 1 - firstPixel, 1 - 2 * firstPixel,
                                1 - firstPixel, 1, 0.91, 0.99, 1, 0.5, 0.25]
        for progress in steps {
            host.setProgress(progress)
            host.view.layoutIfNeeded()
            XCTAssertEqual(viewport.layer.cornerRadius, radius)
            XCTAssertEqual(front.layer.cornerRadius, radius)
            XCTAssertEqual(front.layer.cornerCurve, .continuous)
            XCTAssertEqual(viewport.bounds.size, front.bounds.size)
            XCTAssertEqual(viewport.layer.maskedCorners, windowCorners)
            XCTAssertEqual(front.layer.maskedCorners, windowCorners)
            XCTAssertTrue(viewport.clipsToBounds && front.clipsToBounds)
            if (1 - progress) * width * scale < 0.5 {
                XCTAssertFalse(backing.isHidden)
                XCTAssertEqual(front.convert(front.bounds, to: viewport), viewport.bounds)
                XCTAssertTrue(front.transform.isIdentity)
            } else {
                XCTAssertTrue(backing.isHidden)
                XCTAssertGreaterThanOrEqual(front.transform.tx * scale, 1)
            }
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
        XCTAssertTrue(backing.isHidden)
        XCTAssertEqual(host.children.count, 1)
        XCTAssertTrue(home.isUserInteractionEnabled)
        XCTAssertFalse(home.accessibilityElementsHidden)
        XCTAssertTrue(home.transform.isIdentity)
        XCTAssertTrue(tabBar(in: home) === bar)
    }
}

final class SwipeLandingTests: XCTestCase {
    func testShortSegmentDragsInBothDirectionsAndReturn() {
        for cell: CGFloat in [94, 128, 178, 360] {
            XCTAssertEqual(SwipeLanding.segment(position: 0.27, origin: 0, count: 3, cell: cell), 1)
            XCTAssertEqual(SwipeLanding.segment(position: 0.73, origin: 1, count: 3, cell: cell), 0)
            XCTAssertEqual(SwipeLanding.segment(position: 1.27, origin: 1, count: 3, cell: cell), 2)
            XCTAssertEqual(SwipeLanding.segment(position: 1.04, origin: 1, count: 3, cell: cell), 1)
            XCTAssertEqual(SwipeLanding.segment(position: 1.38, origin: 0, count: 3, cell: cell), 1)
            XCTAssertEqual(SwipeLanding.segment(position: 1.8, origin: 0, count: 3, cell: cell), 2)
        }
    }

    func testSeasonStripSeparatesDraggingFromBrowsing() {
        for rtl in [false, true] {
            for index in 0..<6 {
                let x = PageTrackGeometry.center(for: CGFloat(index), width: 630, count: 6, rightToLeft: rtl)
                for offset: CGFloat in [-49, 0, 49] {
                    XCTAssertEqual(PageTrackGeometry.hitsThumb(at: x + offset, position: 2, width: 630,
                                                               count: 6, rightToLeft: rtl), index == 2)
                }
            }
        }
        XCTAssertFalse(PageTrackGeometry.hitsThumb(at: 0, position: 0, width: 0, count: 0, rightToLeft: false))
    }

    func testQuarterCellThresholdAcrossFiltersAndSeasons() {
        for count in [2, 3, 4, 6, 12] {
            for origin in 0..<count {
                for step in [-1, 1] {
                    let next = min(count - 1, max(0, origin + step))
                    for distance: CGFloat in [0.22, 0.25] {
                        let position = CGFloat(origin) + distance * CGFloat(step)
                        XCTAssertEqual(SwipeLanding.segment(position: position, origin: origin, count: count, cell: 105),
                                       distance < 0.24 ? origin : next)
                    }
                }
            }
        }
    }

    func testMediaThumbUsesTravelFromEitherEdgeOfItsGrip() {
        for rtl in [false, true] {
            for origin in 0...1 {
                let center = PageTrackGeometry.center(for: CGFloat(origin), width: 320, count: 2, rightToLeft: rtl)
                let sign: CGFloat = (origin == 0) != rtl ? 1 : -1
                for offset: CGFloat in [-76, 0, 76] {
                    let x = center + offset
                    for delta: CGFloat in [0, 40, 110, 0] {
                        let position = PageTrackGeometry.dragPosition(startX: x, x: x + sign * delta,
                            origin: origin, width: 320, count: 2, rightToLeft: rtl)
                        XCTAssertEqual(abs(position - CGFloat(origin)), delta / 160, accuracy: 0.0001)
                        let target = SwipeLanding.segment(position: position, origin: origin, count: 2, cell: 160)
                        XCTAssertEqual(target, delta == 0 ? origin : 1 - origin)
                    }
                }
            }
        }
    }

    func testMediaReleaseHonorsNativeSelectionAndCancellation() {
        for origin in 0...1 {
            let next = 1 - origin
            XCTAssertEqual(SwipeLanding.mediaSelection(origin: origin, fallback: next, native: nil, releasedInside: true), next)
            XCTAssertEqual(SwipeLanding.mediaSelection(origin: origin, fallback: origin, native: next, releasedInside: true), next)
            XCTAssertEqual(SwipeLanding.mediaSelection(origin: origin, fallback: next, native: origin, releasedInside: true), origin)
            XCTAssertEqual(SwipeLanding.mediaSelection(origin: origin, fallback: next, native: next, releasedInside: false), origin)
        }
    }

    func testSegmentFlickNeedsRealTravelInTheReleaseDirection() {
        XCTAssertEqual(SwipeLanding.segment(position: 0.1, origin: 0, count: 2, cell: 180, speed: 500), 1)
        XCTAssertEqual(SwipeLanding.segment(position: 0.1, origin: 0, count: 2, cell: 180, speed: -500), 0)
        XCTAssertEqual(SwipeLanding.segment(position: 0.05, origin: 0, count: 2, cell: 180, speed: 900), 0)
        XCTAssertEqual(SwipeLanding.segment(position: 0.85, origin: 1, count: 2, cell: 180, speed: -450), 0)
    }

    func testTaskAndNamingPagesUseShortDistanceWithFlickGuard() {
        for width: CGFloat in [248, 320, 390, 428, 768, 1024] {
            XCTAssertEqual(SwipeLanding.page(start: 0, travel: 56, width: width, speed: 0), 1)
            XCTAssertEqual(SwipeLanding.page(start: 1, travel: -56, width: width, speed: 0), 0)
            XCTAssertEqual(SwipeLanding.page(start: 0, travel: 20, width: width, speed: 0), 0)
            XCTAssertEqual(SwipeLanding.page(start: 0, travel: 20, width: width, speed: 360), 1)
            XCTAssertEqual(SwipeLanding.page(start: 1, travel: -20, width: width, speed: 450), 1)
            XCTAssertEqual(SwipeLanding.page(start: 1, travel: -8, width: width, speed: -800), 1)
            XCTAssertEqual(SwipeLanding.page(start: 0, travel: -80, width: width, speed: -400), 0)
        }
    }

    func testInterruptedPageMotionCanReverseAndTrackMirrorsInRTL() {
        XCTAssertEqual(SwipeLanding.page(start: 0.83, travel: -60, width: 390, speed: 0), 0)
        XCTAssertEqual(SwipeLanding.page(start: 0.17, travel: 60, width: 390, speed: 0), 1)
        for x in stride(from: CGFloat(0), through: 360, by: 3) {
            let left = PageTrackGeometry.index(at: x, width: 360, count: 3, rightToLeft: false)
            let right = PageTrackGeometry.index(at: 360 - x, width: 360, count: 3, rightToLeft: true)
            XCTAssertEqual(left, right, accuracy: 0.0001)
        }
    }
}
#endif
