#if !SWIFT_PACKAGE
import AVFoundation
import XCTest
import UIKit
import SwiftUI
@testable import MediaMindAI

final class TabPageTransitionTests: XCTestCase {

    // MARK: 任务中心实时回执
    private func progressRun(_ count: Int, account: String = "A", attempt: String = "first") -> TaskRun {
        let actions = (0..<114).map { i in
            PlanAction(id: "a\(i)", op: "rename", groupId: "work", fileId: "f\(i)", parentId: "folder",
                       oldName: "old", newName: "new", destParentId: nil, destRef: nil, kind: "file",
                       mediaKind: "tv", tmdbId: 1, season: 1, episode: i, artworkUrl: nil, selected: true,
                       done: i < count, error: nil, note: nil)
        }
        let group = PlanGroup(id: "work", kind: "tv", tmdbId: 1, title: "测试剧集", year: "", posterPath: nil,
                              folderId: "folder", folderName: "剧集", folderNewName: nil, rating: nil,
                              confidence: nil, note: nil, warn: nil, actionIds: actions.map(\.id))
        let date = Date(timeIntervalSince1970: 0)
        var run = TaskRun(id: attempt, planId: "plan", accountId: account, provider: "mock", sourceLabel: "",
                          status: count == 114 ? "done" : "running", total: 114, completed: count,
                          succeeded: count, failed: 0, message: "", startedAt: date, finishedAt: nil, errors: [])
        run.executionSnapshot = ScrapePlan(id: "plan", accountId: account, provider: "mock", createdAt: date,
                                           roots: [], groups: [group], actions: actions, flags: [])
        run.executionSessionId = "session"
        return run
    }

    private func lane(_ run: TaskRun, older: [TaskRun] = [], checking: Bool = false) -> RunningSession.Lane {
        let all = older + [run]
        return .init(id: run.accountId, provider: run.provider, runs: all, progress: RunningSession.progressRuns(all),
                     live: run.status == "running" ? run : nil, checking: checking)
    }

    func testExecutionProgressChangesBeforeEndingOrReleasingAnimation() throws {
        let first = progressRun(0), mid = progressRun(33)
        let initial = RunningWork.frame(lane: lane(first), attempt: first, active: ["a0"], previous: nil,
                                        animate: true, uncertain: [])
        XCTAssertEqual(initial.work?.progress, "0/114 项操作")
        let previous = try XCTUnwrap(initial.transition.next)
        for animate in [false, true] {
            // 刻意给上一帧的 lane 与未追上的动画位置；渲染必须读取当前尝试，与详情同步。
            let live = RunningWork.frame(lane: lane(first), attempt: mid, active: ["a33"], previous: previous,
                                         animate: animate, uncertain: [])
            let work = try XCTUnwrap(live.work)
            XCTAssertEqual(work.progress, "33/114 项操作")
            XCTAssertFalse(work.finished)
            XCTAssertEqual(work.rows.count, 4)
            XCTAssertEqual(work.rows.map(\.action.id), animate ? ["a0","a1","a2","a3"] : ["a33","a34","a35","a36"])
            XCTAssertEqual(work.rows.filter(\.action.done).count, animate ? 4 : 0)
            // 重入、同一回执重复送达，都不能再计一次或回到零。
            let again = RunningWork.frame(lane: lane(mid), attempt: mid, active: ["a33"], previous: nil,
                                          animate: animate, uncertain: [])
            XCTAssertEqual(again.work?.progress, work.progress)
            XCTAssertEqual(again.work?.rows.first?.id.action, "a33")
        }
    }

    func testTerminalWorkNeverKeepsOldSpinnerOrPendingRows() throws {
        let first = progressRun(0), end = progressRun(114)
        let previous = try XCTUnwrap(RunningWork.frame(lane: lane(first), attempt: first, active: [],
                                                       previous: nil, animate: true, uncertain: []).transition.next)
        let closed = RunningWork.frame(lane: lane(end), attempt: nil, active: [], previous: previous,
                                       animate: true, uncertain: [])
        let checked = try XCTUnwrap(closed.work)
        XCTAssertTrue(checked.finished)
        XCTAssertEqual(checked.progress, "114/114 项操作")
        XCTAssertTrue(checked.rows.allSatisfy { $0.action.done && !$0.active })
        XCTAssertNil(closed.transition.next)
        XCTAssertNil(RunningWork.frame(lane: lane(end), attempt: nil, active: [], previous: nil,
                                       animate: true, uncertain: []).work)
        XCTAssertNil(RunningWork.frame(lane: lane(end), attempt: nil, active: [], previous: previous,
                                       animate: false, uncertain: []).work)
        for kind in ["失败", "跳过", "取消", "未核实"] {
            var run = end
            switch kind {
            case "失败": run.executionSnapshot?.actions[0].error = "failed"
            case "跳过": run.executionSnapshot?.actions[0].note = "已跳过"
            case "取消": run.status = "stopped"; run.executionSnapshot?.actions[0].done = false
            default: break
            }
            XCTAssertNil(RunningWork.frame(lane: lane(run), attempt: nil, active: [], previous: previous,
                                           animate: true, uncertain: kind == "未核实" ? [run.id] : []).work, kind)
        }
    }

    func testExecutionProgressDoesNotCrossAccountsAttemptsOrRetryReceipts() throws {
        let first = progressRun(33), other = progressRun(2, account: "B"), fresh = progressRun(0, attempt: "new")
        let prev = try XCTUnwrap(RunningWork.frame(lane: lane(first), attempt: first, active: [], previous: nil,
                                                   animate: true, uncertain: []).transition.next)
        XCTAssertNil(RunningWork.frame(lane: lane(other), attempt: first, active: [], previous: prev,
                                       animate: true, uncertain: []).work)
        XCTAssertEqual(RunningWork.frame(lane: lane(other), attempt: other, active: [], previous: prev,
                                         animate: true, uncertain: []).work?.progress, "2/114 项操作")
        XCTAssertEqual(RunningWork.frame(lane: lane(fresh), attempt: fresh, active: [], previous: prev,
                                         animate: true, uncertain: []).work?.progress, "0/114 项操作")
        XCTAssertNil(RunningWork.frame(lane: lane(first, checking: true), attempt: first, active: [], previous: prev,
                                       animate: true, uncertain: []).work)
        var retry = progressRun(114, attempt: "retry")
        retry.retryOfRunId = first.id
        retry.retryRootRunId = first.id
        let merged = lane(retry, older: [first])
        XCTAssertEqual(merged.progress.first?.executionSnapshot?.actions.count, 114)
        let oldRetry = RunningWork.Window(id: .init(account: retry.accountId, run: retry.id, group: "work"),
                                          actions: ["a0"])
        XCTAssertEqual(RunningWork.frame(lane: merged, attempt: nil, active: [], previous: oldRetry,
                                         animate: true, uncertain: []).work?.progress, "114/114 项操作")
        XCTAssertNil(RunningWork.frame(lane: merged, attempt: nil, active: [], previous: oldRetry,
                                       animate: true, uncertain: [first.id]).work)
    }

    func testRetryUsesFreshReceiptEvenBeforeLaneProjectionCatchesUp() throws {
        var original = progressRun(33)
        original.status = "failed"
        original.failed = 1
        original.completed = 34
        original.executionSnapshot?.actions[33].error = "上次失败"
        var retry = progressRun(0, attempt: "retry")
        retry.retryOfRunId = original.id
        retry.retryRootRunId = original.id
        var plan = try XCTUnwrap(retry.executionSnapshot)
        plan.actions.removeFirst(33)
        retry.executionSnapshot = plan
        retry.total = plan.actions.count
        let stale = lane(retry, older: [original])
        let initial = RunningWork.frame(lane: stale, attempt: retry, active: ["a33"], previous: nil,
                                        animate: true, uncertain: [])
        XCTAssertEqual(initial.work?.progress, "33/114 项操作")
        XCTAssertEqual(initial.work?.hasError, false)
        retry.executionSnapshot?.actions[0].done = true
        retry.completed = 1
        retry.succeeded = 1
        // 同一重试的第一个回执已到达，父页仍是上一次投影，旧的失败不能复活。
        for animate in [true, false] {
            let work = try XCTUnwrap(RunningWork.frame(lane: stale, attempt: retry, active: ["a34"],
                previous: initial.transition.next, animate: animate, uncertain: []).work)
            XCTAssertEqual(work.progress, "34/114 项操作")
            XCTAssertFalse(work.finished)
            XCTAssertFalse(work.hasError)
            XCTAssertEqual(work.rows.first?.id.action, animate ? "a33" : "a34")
            XCTAssertEqual(work.rows.first?.action.done, animate)
        }
    }
    // MARK: 分页与行布局

    func testTaskErrorsSeparateFolderConflictsFromStorageAndHideDirectoryIDs() {
        let action = PlanAction(id: "m", op: "move", groupId: "g", fileId: nil, parentId: "internal",
                                oldName: "第一季", newName: "Season 01", destParentId: "internal-destination",
                                destRef: nil, destLabel: "internal-destination", kind: "folder", mediaKind: "tv",
                                tmdbId: nil, season: 1, episode: nil, artworkUrl: nil, selected: true,
                                done: false, error: nil, note: nil)
        let failure = TaskFailure(id: "m", action: action, raw: "目标目录已有同名对象 folderId=internal-destination",
                                  provider: "123", interruption: nil)
        XCTAssertTrue(failure.nextStep.contains("先将已有文件夹改名"))
        XCTAssertFalse(failure.explanation.contains("internal"))
        XCTAssertFalse(failure.logMessage.contains("internal"))
        XCTAssertFalse(failure.explanation.contains("删除"))
        let storage = TaskFailure(id: "p", action: nil, raw: "5055", provider: "123", interruption: .storageFull)
        XCTAssertTrue(storage.storageFull)
        XCTAssertTrue(storage.explanation.contains("5055"))
        XCTAssertTrue(storage.nextStep.contains("扩容"))
    }

    @MainActor
    func testTaskDialogMaskCoversSafeAreasDuringCardScale() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        for progress in [0.25, 0.5, 0.75, 1.0] {
            let surface = TaskDialogSurface(progress: progress, reduceMotion: false) {
                Color.blue.frame(width: 80, height: 100)
            }
            let host = UIHostingController(rootView: surface)
            host.additionalSafeAreaInsets = UIEdgeInsets(top: 24, left: 8, bottom: 18, right: 8)
            host.view.backgroundColor = .white
            window.rootViewController = host
            window.isHidden = false
            window.layoutIfNeeded()
            let bounds = host.view.bounds
            let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
                host.view.drawHierarchy(in: bounds, afterScreenUpdates: true)
            }
            let bitmap = try XCTUnwrap(image.cgImage)
            let pixels = try XCTUnwrap(bitmap.dataProvider?.data) as Data
            func green(_ x: Int, _ y: Int) -> Int {
                Int(pixels[y * bitmap.bytesPerRow + x * (bitmap.bitsPerPixel / 8) + 1])
            }
            let x = bitmap.width / 2, y = bitmap.height / 2
            let reference = green(x / 2, y / 2)
            XCTAssertLessThan(reference, 250)
            for edge in [green(0, y), green(bitmap.width - 1, y), green(x, 0), green(x, bitmap.height - 1)] {
                XCTAssertLessThanOrEqual(abs(edge - reference), 2, "progress=\(progress)")
            }
        }
    }

    @MainActor
    func testTaskConfirmationButtonsStackBeforeCancelCanBeCompressed() {
        for (text, cancel) in [("确认撤销", "取消"), ("确认继续", "取消"), ("停止任务", "返回")] {
            let buttons = TaskDialogActions(confirmText: text, destructive: text == "确认撤销", cancelText: cancel,
                                            cancel: {}, confirm: {})
            func size(_ width: CGFloat, _ type: DynamicTypeSize) -> CGSize {
                let host = UIHostingController(rootView: buttons.dynamicTypeSize(type))
                host.safeAreaRegions = []
                return host.sizeThatFits(in: CGSize(width: width, height: 1000))
            }
            let normal = size(260, .large)
            XCTAssertEqual(normal.width, 260, accuracy: 1)
            XCTAssertEqual(normal.height, 48, accuracy: 1)
            for (width, type) in [(CGFloat(176), DynamicTypeSize.large), (248, .accessibility5)] {
                let narrow = size(width, type)
                XCTAssertGreaterThanOrEqual(narrow.height, 48 * 2 + 10)
                XCTAssertLessThanOrEqual(narrow.width, width + 1)
            }
        }
    }

    @MainActor
    func testTaskNameRowsWrapIndependentlyAtNarrowWidths() {
        func height(_ names: TaskLogNames) -> CGFloat {
            let host = UIHostingController(rootView: TaskNameDetails(names: names).dynamicTypeSize(.xxxLarge))
            host.safeAreaRegions = []
            return host.sizeThatFits(in: CGSize(width: 245, height: 3000)).height
        }
        let long = String(repeating: "作品.S01E01.2160p.HEVC.", count: 5)
        let single = height(.single("Season 01"))
        let pair = height(.changed(original: "Season 1", new: "Season 01"))
        XCTAssertGreaterThan(pair, single)
        let first = height(.changed(original: long, new: "Season 01"))
        XCTAssertGreaterThan(first, pair)
        XCTAssertGreaterThan(height(.changed(original: long, new: long + ".mp4")), first)
    }

    @MainActor
    func testShortCompletedPageReservesViewportForRunningTaskDuringSwipe() {
        let view = InlineSegmentedPager(pages: [0, 1], selection: .constant(1), initialHeight: 166,
                                        motion: PageMotion(usesOuterPan: true), shortPageViewport: 520) { page in
            Color.clear.frame(height: page == 1 ? 166 : 900)
        }
        let host = UIHostingController(rootView: view)
        host.safeAreaRegions = []
        let size = host.sizeThatFits(in: CGSize(width: 390, height: 1000))
        XCTAssertEqual(size.height, 520, accuracy: 1)
    }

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

    func testLayerTravelMatchesDragAtReleaseAndSettlesBothPages() throws {
        for width: CGFloat in [320, 428, 1024] {
            let size = CGSize(width: width, height: 926)
            for start: CGFloat in [0, 0.18, 0.75, 0.999, 1] {
                for end: CGFloat in [0, 1] {
                    let frames = TabPageMotion.travel(from: start, to: end, size: size, scale: 3)
                    let initial = TabPageMotion.frame(size: size, progress: start, displayScale: 3)
                    XCTAssertEqual(try XCTUnwrap(frames.first).page, initial.page)
                    XCTAssertEqual(try XCTUnwrap(frames.last).page, width * (1 - end))
                    var previous = initial.page
                    for frame in frames {
                        XCTAssertEqual(frame.home, -0.30 * (width - frame.page), accuracy: 0.001)
                        XCTAssertEqual(frame.aligned, frame.page == 0)
                        XCTAssertTrue(end == 1 ? frame.page <= previous : frame.page >= previous)
                        previous = frame.page
                    }
                }
            }
        }
    }

    func testDirectorySwitchKeepsFilesAndRestoresFormerArchiveFolder() async {
        let raw = [CloudEntry(fileId: "v", fileName: "01.mkv", isDir: false),
                   CloudEntry(fileId: "b", fileName: "Season 10", isDir: true),
                   CloudEntry(fileId: "a", fileName: "Season 2", isDir: true)]
        let listing = await CloudDirectoryListing.sorted(raw, foldersOnly: false, excluding: nil)
        XCTAssertEqual(listing.visible(hiding: "a").map(\.fileId), ["b", "v"])
        XCTAssertEqual(listing.visible(hiding: "b").map(\.fileId), ["a", "v"])
        XCTAssertEqual(listing.visible(hiding: nil).map(\.fileId), ["a", "b", "v"])
        XCTAssertEqual(listing.visible(hiding: "elsewhere"), listing.entries)
        XCTAssertEqual(listing.visible(hiding: "v"), listing.entries)
        XCTAssertNil(listing.folder("v"))
        let picker = await CloudDirectoryListing.sorted(raw, foldersOnly: true, excluding: "a")
        XCTAssertEqual(picker.folder("b"), raw[1])
        XCTAssertNil(picker.folder("a"))
        XCTAssertEqual(picker.entries, [raw[1]])
    }

    @MainActor
    func testArchiveShortcutRefreshesOnlyItsDestinationAndReusesOneRead() async {
        let reads = CloudDirectoryReads()
        let folder = CloudEntry(fileId: "show", fileName: "Season 01", isDir: true)
        XCTAssertNil(reads.take("library"))
        reads.provide([folder], for: "library")
        XCTAssertEqual(reads.revision("elsewhere"), 0)
        XCTAssertEqual(reads.revision("library"), 1)
        XCTAssertEqual(reads.take("library"), [folder])
        XCTAssertNil(reads.take("library"))
        XCTAssertEqual(reads.revision("library"), 1)
        reads.provide([], for: "library")
        XCTAssertEqual(reads.revision("library"), 2)
        XCTAssertEqual(reads.take("library"), [])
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
        XCTAssertTrue(TabPageMotion.beginsBackSwipe(velocity: CGPoint(x: 200, y: 30)))
        for v in [CGPoint.zero, CGPoint(x: -210, y: 0), CGPoint(x: 35, y: 120),
                  CGPoint(x: 10, y: -150), CGPoint(x: 95, y: 95), CGPoint(x: 125, y: -100)] {
            XCTAssertFalse(TabPageMotion.beginsBackSwipe(velocity: v))
        }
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

    func testLegacyDirectoryReturnAcceptsQuarterWidthOrFlick() {
        for width: CGFloat in [320, 390, 428, 768, 1024] {
            let target = min(width / 4, 150)
            XCTAssertFalse(DirectoryListMotion.shouldGoUp(distance: target - 1, speed: 0, width: width))
            XCTAssertTrue(DirectoryListMotion.shouldGoUp(distance: target, speed: 0, width: width))
            XCTAssertTrue(DirectoryListMotion.shouldGoUp(distance: 24, speed: 900, width: width))
        }
    }

    func testLegacyDirectoryRejectsJitterAndReverse() {
        XCTAssertFalse(DirectoryListMotion.shouldGoUp(distance: 23, speed: 1200, width: 390))
        XCTAssertFalse(DirectoryListMotion.shouldGoUp(distance: 200, speed: -200, width: 390))
        XCTAssertFalse(DirectoryListMotion.shouldGoUp(distance: 200, speed: 0, width: 0))
    }

    @MainActor
    func testCloudBackMenuPreservesPrimaryTapWithOrWithoutFeedback() {
        let settings = AppSettings.shared
        let original = settings.hapticsEnabled
        defer { settings.hapticsEnabled = original }
        for enabled in [true, false] {
            settings.hapticsEnabled = enabled
            let button = HierarchyBackButton.BackButton(type: .system)
            button.installMenu()
            XCTAssertNotNil(button.menu)
            XCTAssertFalse(button.showsMenuAsPrimaryAction)
        }
    }

    @MainActor
    func testEveryDriveKeepsRootAndFavoriteInOneNavigationPath() throws {
        for provider in ProviderKind.allCases {
            let account = DriveAccount(provider: provider, label: provider.label)
            let favorite = FavoriteCloudFolder(accountId: account.id, provider: provider,
                accountLabel: account.label, folderId: provider.idsArePaths ? "/TV" : "42",
                folderName: "TV", pathLabel: "TV")
            let request = CloudDirectoryRequest(account: account, favorite: favorite)
            var path = CloudFolderRoute.initial(request)
            let root = try XCTUnwrap(path.first)
            let child = try XCTUnwrap(path.last)
            XCTAssertNotEqual(child, root)
            XCTAssertTrue(root.parentNames.isEmpty)
            XCTAssertEqual(child.parentNames, [account.label])
            var picker = request
            picker.archiveSelection = ArchiveDirectorySelection(sourceId: nil) { _ in XCTFail("返回不能写入归档目录") }
            XCTAssertTrue(try XCTUnwrap(CloudFolderRoute.initial(picker).last).parentNames.isEmpty)
            XCTAssertEqual(path.count, 2)
            // 新会话的回调不得与旧路径匹配。
            XCTAssertNotEqual(CloudFolderRoute.initial(request).last, child)
            let navigate: CloudFolderRoute.Navigate = { route, next in
                if path.last == route { path = next }
            }
            let initial = path
            child.returnTo(1, using: navigate)
            XCTAssertEqual(path, initial)
            child.returnTo(0, using: navigate)
            XCTAssertEqual(path, [root])
            child.returnTo(nil, using: navigate)
            XCTAssertEqual(path, [root], "过期菜单不能退出当前页面")
            path = initial
            child.returnTo(nil, using: navigate)
            XCTAssertTrue(path.isEmpty)
            path = initial
            child.back(using: navigate)
            XCTAssertEqual(path, [root])
            child.back(using: navigate)
            XCTAssertEqual(path, [root])
            root.back(using: navigate)
            XCTAssertTrue(path.isEmpty)
            let direct = CloudDirectoryRequest(account: account, favorite: nil)
            XCTAssertEqual(CloudFolderRoute.initial(direct).count, 1)
        }
    }

    func testSplashMotionFitsOneCrossfade() {
        let dip = SplashTransition.dip
        let rise = SplashTransition.rise
        XCTAssertEqual(SplashTransition.duration, 0.6)
        XCTAssertEqual(dip.duration, 0.1)
        XCTAssertEqual(dip.offset, 0.0075)
        XCTAssertEqual(rise.offset, -0.06)
        XCTAssertEqual(dip.duration + rise.duration, SplashTransition.duration)
    }

    @MainActor
    func testSplashTimingWithAndWithoutHaptics() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let settings = AppSettings.shared
        let original = (settings.themeMode, settings.hapticsEnabled)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            settings.themeMode = original.0
            settings.hapticsEnabled = original.1
        }

        func findPlayer(_ view: UIView) -> AVPlayer? {
            if let layer = view.layer as? AVPlayerLayer { return layer.player }
            for child in view.subviews {
                if let player = findPlayer(child) { return player }
            }
            return nil
        }

        func movingWordmarks(_ view: UIView) -> [UIImageView] {
            if let image = view as? UIImageView, image.layer.animation(forKey: "splashTravel") != nil {
                return [image]
            }
            return view.subviews.flatMap { movingWordmarks($0) }
        }

        for (theme, name) in [(AppThemeMode.light, "light"), (.dark, "dark")] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "splash_" + name, withExtension: "mp4"))
            XCTAssertNotNil(UIImage(named: "wordmark_" + name, in: .main, compatibleWith: nil))
            let duration = try await AVURLAsset(url: url).load(.duration)
            XCTAssertEqual(duration.seconds, 3.4, accuracy: 0.001)
            XCTAssertEqual(duration.seconds + SplashTransition.duration, 4, accuracy: 0.001)

            for enabled in [false, true] {
                settings.hapticsEnabled = enabled
                settings.themeMode = theme
                var completions = 0
                let host = UIHostingController(rootView: SplashView { completions += 1 }
                    .background(Color.gray))
                window.rootViewController = host
                window.isHidden = false
                window.layoutIfNeeded()
                for _ in 0..<30 where findPlayer(host.view) == nil {
                    try await Task.sleep(for: .milliseconds(16))
                }
                let player = try XCTUnwrap(findPlayer(host.view))
                XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url, url)
                XCTAssertTrue(player.isMuted)
                // 触发真实换层，检查交接首帧居中、转场未提前结束、双重通知只完成一次。
                player.pause()
                let item = try XCTUnwrap(player.currentItem)
                let start = CACurrentMediaTime()
                for _ in 0..<2 {
                    NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
                }
                for _ in 0..<30 where findPlayer(host.view) != nil {
                    try await Task.sleep(for: .milliseconds(16))
                }
                XCTAssertNil(findPlayer(host.view))
                host.view.layoutIfNeeded()
                let marks = movingWordmarks(host.view)
                XCTAssertEqual(marks.count, 1)
                let mark = try XCTUnwrap(marks.first)
                let motion = try XCTUnwrap(mark.layer.animation(forKey: "splashTravel") as? CAKeyframeAnimation)
                XCTAssertEqual(motion.keyPath, "transform.translation.y")
                XCTAssertEqual(motion.duration, SplashTransition.duration)
                let points = try XCTUnwrap(motion.values as? [NSNumber])
                XCTAssertEqual(points.count, 3)
                XCTAssertEqual(points.first?.doubleValue, 0)
                XCTAssertGreaterThan(points.dropFirst().first?.doubleValue ?? 0, 0)
                XCTAssertLessThan(points.last?.doubleValue ?? 0, 0)
                // 只检查中心线对比度会漏掉超出屏幕两侧的大图。核对实际承载图片的视图。
                let bounds = host.view.bounds
                let video = AVMakeRect(aspectRatio: CGSize(width: 1920, height: 1200), insideRect: bounds)
                let expectedWidth = video.width * 1032 / 1920
                let imageSize = try XCTUnwrap(mark.image?.size)
                XCTAssertEqual(mark.contentMode, .scaleAspectFit)
                let displayed = mark.convert(AVMakeRect(aspectRatio: imageSize, insideRect: mark.bounds), to: host.view)
                XCTAssertEqual(displayed.width, expectedWidth, accuracy: 1)
                XCTAssertEqual(displayed.height, expectedWidth * imageSize.height / imageSize.width, accuracy: 1)
                XCTAssertEqual(displayed.midY, video.midY, accuracy: 1)
                XCTAssertEqual(displayed.minX, video.midX - expectedWidth / 2, accuracy: 1)
                XCTAssertEqual(displayed.maxX, video.midX + expectedWidth / 2, accuracy: 1)

                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                format.preferredRange = .standard
                let strip = UIGraphicsImageRenderer(size: CGSize(width: bounds.width, height: 1), format: format)
                let line = strip.image { _ in
                    host.view.drawHierarchy(in: bounds.offsetBy(dx: 0, dy: -bounds.midY), afterScreenUpdates: true)
                }
                let image = try XCTUnwrap(line.cgImage)
                let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
                let bytes = image.bitsPerPixel / 8
                let green = stride(from: min(1, bytes - 1), to: image.width * bytes, by: bytes).map { Int(pixels[$0]) }
                XCTAssertGreaterThan((green.max() ?? 0) - (green.min() ?? 0), 80)
                XCTAssertEqual(completions, 0)
                for _ in 0..<60 where completions == 0 {
                    try await Task.sleep(for: .milliseconds(16))
                }
                XCTAssertEqual(completions, 1)
                XCTAssertEqual(CACurrentMediaTime() - start, SplashTransition.duration, accuracy: 0.15)
                window.rootViewController = nil
            }
        }
    }

    @MainActor
    func testAccountEntryPreservesHomeAndDirectoryNavigationBars() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let app = UIHostingController(rootView: AppRootView())
        app.traitOverrides.horizontalSizeClass = .compact
        window.rootViewController = app
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        func container(in controller: UIViewController) -> TabPageContainer.Controller? {
            if let host = controller as? TabPageContainer.Controller { return host }
            for child in controller.children {
                if let host = container(in: child) { return host }
            }
            return nil
        }
        func bar(in view: UIView, title: String) -> UINavigationBar? {
            guard !view.isHidden, view.alpha > 0 else { return nil }
            if let nav = view as? UINavigationBar, nav.topItem?.title == title { return nav }
            for child in view.subviews {
                if let match = bar(in: child, title: title) { return match }
            }
            return nil
        }
        func visibleBar(in view: UIView, title: String) async throws -> UINavigationBar {
            for _ in 0..<30 {
                window.layoutIfNeeded()
                if let nav = bar(in: view, title: title) { return nav }
                try await Task.sleep(for: .milliseconds(16))
            }
            return try XCTUnwrap(bar(in: view, title: title), "缺少原生导航栏 \(title)")
        }

        let homeBar = try await visibleBar(in: app.view, title: "媒体库")
        XCTAssertFalse(homeBar.topItem?.rightBarButtonItems?.isEmpty ?? true, "缺少扫描入口")
        XCTAssertFalse(homeBar.topItem?.rightBarButtonItems?.contains { $0.title == "帮助" } == true)
        let host = try XCTUnwrap(container(in: app))
        XCTAssertNil(host.navigationController, "标签和子页不能再套进隐藏顶栏的外层栈")
        let home = try XCTUnwrap(host.children.first as? UIHostingController<AnyView>)
        // 随机账号没有密钥，验证导航和凭据缺失界面，不请求真实云盘。
        let account = DriveAccount(provider: .p123, label: "测试账号")
        let favorite = FavoriteCloudFolder(accountId: account.id, provider: account.provider,
            accountLabel: account.label, folderId: "42", folderName: "测试子目录", pathLabel: "测试子目录")
        let path = CloudFolderRoute.initial(.init(account: account, favorite: favorite))
        var state = TabPageContainer(home: home.rootView, first: nil, atFirst: false,
                                     onBack: {}, makePage: { _, _ in AnyView(EmptyView()) })
        for depth in [1, 2, 1, 0, 1, 2, 0] {
            state.directories = Array(path.prefix(depth))
            host.update(state, reduceMotion: true)
            let current = try XCTUnwrap(host.children.last?.view)
            let title = ["媒体库", account.label, favorite.folderName][depth]
            let nav = try await visibleBar(in: current, title: title)
            XCTAssertEqual(host.children.count, depth + 1)
            XCTAssertTrue(home === host.children.first)
            // 主页图标和目录发起扫描走同一个宿主，每次仅安装一个全屏返回手势。
            if depth == 0 || depth == 2 {
                state.showsScan = true
                host.update(state, reduceMotion: true)
                let scan = try XCTUnwrap(host.children.last?.view)
                XCTAssertTrue(scan !== current)
                XCTAssertFalse(current.isUserInteractionEnabled)
                XCTAssertEqual(scan.gestureRecognizers?.filter { $0 is UIPanGestureRecognizer }.count, 1)
                state.showsScan = false
                host.update(state, reduceMotion: true)
                XCTAssertTrue(host.children.last?.view === current)
                XCTAssertTrue(current.isUserInteractionEnabled)
            }
            if depth == 0 {
                XCTAssertTrue(nav === homeBar)
                XCTAssertTrue(home.view.isUserInteractionEnabled)
            } else {
                XCTAssertFalse(home.view.isUserInteractionEnabled)
                XCTAssertEqual(current.gestureRecognizers?.filter { $0 is UIPanGestureRecognizer }.count, 1)
            }
        }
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
        XCTAssertEqual(MainTab.allCases.map(\.label), ["云盘", "预览", "任务", "设置"])
        let tabs = AnyView(TabView {
            ForEach(MainTab.allCases) { tab in
                Text(tab.label).tabItem { Label(tab.label, systemImage: tab.icon) }.tag(tab)
            }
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

final class ScanSessionLayoutTests: XCTestCase {
    func testScanHeaderMatchesFourRowReference() {
        let layout = ScanSessionLayout(height: 728, summaryHeight: 48, multiple: false)
        let circleTop = 102 + layout.topInset
        XCTAssertEqual(circleTop + 36, 205)
        let metricsTop = circleTop + 180 + ScanSessionLayout.metricsGap
        XCTAssertEqual(metricsTop, 377)
        XCTAssertEqual(metricsTop + 130, 507)
        XCTAssertEqual(layout.streamRows, 4)
    }

    func testCompactScanAndConcurrentSessionsKeepRoomForContent() {
        let compact = ScanSessionLayout(height: 646, summaryHeight: 48, multiple: false)
        XCTAssertEqual(compact.topInset, 26)
        XCTAssertEqual(compact.streamRows, 3)
        let short = ScanSessionLayout(height: 430, summaryHeight: 96, multiple: false)
        XCTAssertEqual(short.topInset, 12)
        XCTAssertEqual(short.streamRows, 1)
        let multiple = ScanSessionLayout(height: 728, summaryHeight: 48, multiple: true)
        XCTAssertEqual(multiple.topInset, 12)
        XCTAssertEqual(multiple.streamRows, 1)
    }

    @MainActor
    func testPreparedPosterReusesOnlyIdenticalPixelsAndBytes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = TmdbImageLoader(cacheDir: directory)
        let url = "https://image.tmdb.org/t/p/w342/detail.jpg"
        let size = CGSize(width: 60, height: 90)
        let renderer = UIGraphicsImageRenderer(size: size)
        func data(_ color: UIColor) -> Data {
            renderer.pngData { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        }
        let preview = data(.gray), full = data(.blue)
        let first = await loader.preparedImage(preview, url: url, pixels: size)
        let repeatHit = await loader.preparedImage(preview, url: url, pixels: size)
        XCTAssertNotNil(first)
        XCTAssertTrue(first === repeatHit)
        let upgrade = await loader.preparedImage(full, url: url, pixels: size)
        XCTAssertNotNil(upgrade)
        XCTAssertFalse(upgrade === first)
        let smaller = await loader.preparedImage(full, url: url, pixels: CGSize(width: 20, height: 30))
        XCTAssertNotNil(smaller)
        XCTAssertFalse(smaller === upgrade)
        await loader.clearMemoryCache()
        let restored = await loader.preparedImage(full, url: url, pixels: size)
        XCTAssertNotNil(restored)
        XCTAssertFalse(restored === upgrade)
    }

    func testScanPosterCanDisplayCachedPreviewBeforeUpgrade() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = TmdbImageLoader(cacheDir: directory)
        let preview = "https://image.tmdb.org/t/p/w92/scan.jpg"
        let target = "https://image.tmdb.org/t/p/w342/scan.jpg"
        let bytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 16, 74, 70, 73, 70])
        await loader.store(data: bytes, for: preview)
        let first = await loader.initialCardPoster(target, previewURL: nil)
        XCTAssertEqual(first?.data, bytes)
        XCTAssertEqual(first?.sufficient, false)
        await loader.store(data: bytes + Data([1]), for: target)
        let full = await loader.initialCardPoster(target, previewURL: nil)
        XCTAssertEqual(full?.data, bytes + Data([1]))
        XCTAssertEqual(full?.sufficient, true)
    }

    func testScanPostersFitOneRowIncludingMoreButton() {
        XCTAssertEqual(ScanSessionLayout.posterSize(available: 388, slots: 3), CGSize(width: 112, height: 168))
        XCTAssertEqual(ScanSessionLayout.posterSize(available: 388, slots: 0), .zero)
        for available: CGFloat in [280, 335, 350, 388, 460] {
            for slots in 1...5 {
                let size = ScanSessionLayout.posterSize(available: available, slots: slots)
                XCTAssertEqual(size.height, size.width * 1.5)
                XCTAssertGreaterThanOrEqual(size.width, 44)
                let gaps = CGFloat(slots - 1) * ScanSessionLayout.posterGap
                XCTAssertLessThanOrEqual(size.width * CGFloat(slots) + gaps, available + 0.001)
            }
        }
    }
}

final class PreviewInteractionTests: XCTestCase {
    func testResultBarsFollowPagingAndNeverOverlap() {
        for step in -1...101 {
            let page = CGFloat(step) / 100
            let ready = ResultActionMotion.visibility(pageIndex: page, manual: false, hasBatch: false)
            XCTAssertEqual(ready, min(1, max(0, 1 - page)), accuracy: 0.0001)
            XCTAssertEqual(ResultActionMotion.visibility(pageIndex: page, manual: true, hasBatch: false), 0)
            let execute = ResultActionMotion.visibility(pageIndex: page, manual: false, hasBatch: true)
            let match = ResultActionMotion.visibility(pageIndex: page, manual: true, hasBatch: true)
            XCTAssertEqual(execute * match, 0)
            XCTAssertEqual(execute + match, min(1, abs(2 * page - 1)), accuracy: 0.0001)
            XCTAssertEqual(execute, ResultActionMotion.visibility(pageIndex: 1 - page, manual: true, hasBatch: true),
                           accuracy: 0.0001)
        }
    }
}


final class WorkDetailIdentificationTests: XCTestCase {
    func testWorkHeaderKeepsYearAndOnlySeparatesTogetherOnTheCompactRow() {
        let two = WorkDetailIdentification(year: "2020", countries: ["中国大陆", "中国香港"], tmdbID: 1381967)
        XCTAssertEqual(two.year, "2020")
        XCTAssertEqual(two.identification, "中国大陆／中国香港 · TMDB 1381967")
        XCTAssertEqual(two.countries, "中国大陆／中国香港")
        XCTAssertEqual(two.tmdb, "TMDB 1381967")
        XCTAssertEqual(two.accessibilityLabel, "2020，制片国家或地区：中国大陆、中国香港，TMDB 编号 1381967")
        let compactRow = WorkDetailIdentification(year: "2020", countries: ["多国合拍"], tmdbID: 1381967)
        XCTAssertEqual(compactRow.identification, "多国合拍 · TMDB 1381967")
        let allRegions = WorkDetailIdentification(year: "2020", countries: ["中国大陆", "中国香港", "中国台湾", "中国澳门"], tmdbID: 1381967)
        XCTAssertEqual(allRegions.countries, "中国大陆／中国香港／中国台湾／中国澳门")
        XCTAssertEqual(allRegions.tmdb, "TMDB 1381967") // 窄屏使用独立的国家行和 ID 行，不留下中点。
        XCTAssertEqual(WorkDetailIdentification(year: "", countries: ["中国台湾"], tmdbID: 1381967).identification,
                       "中国台湾 · TMDB 1381967")
        XCTAssertEqual(WorkDetailIdentification(year: "2020", countries: [], tmdbID: 1381967).identification, "TMDB 1381967")
        XCTAssertEqual(WorkDetailIdentification(year: "", countries: ["中国台湾"], tmdbID: nil).identification, "中国台湾")
        XCTAssertNil(WorkDetailIdentification(year: "", countries: [], tmdbID: 0).identification)
        XCTAssertNil(WorkDetailIdentification(year: "", countries: [], tmdbID: nil).accessibilityLabel)
    }

    func testWorkHeaderCountryEvidenceKeysDoNotCarryBetweenEditionsOrRematches() throws {
        func group(id: String = "work", kind: String = "movie", tmdb: Int) -> PlanGroup {
            PlanGroup(id: id, kind: kind, tmdbId: tmdb, title: "测试作品", year: "2020", posterPath: nil,
                      folderId: "folder", folderName: "测试目录", folderNewName: nil, rating: 9.0,
                      confidence: nil, note: nil, warn: nil, actionIds: [])
        }
        let edition = try XCTUnwrap(DetailProductionSource(planID: "plan", group: group(tmdb: 1381967)))
        XCTAssertNotEqual(edition, DetailProductionSource(planID: "plan", group: group(tmdb: 535167)))
        XCTAssertNotEqual(edition, DetailProductionSource(planID: "plan", group: group(kind: "tv", tmdb: 1381967)))
        XCTAssertNotEqual(edition, DetailProductionSource(planID: "different", group: group(tmdb: 1381967)))
        XCTAssertNotEqual(edition, DetailProductionSource(planID: "plan", group: group(id: "new-work", tmdb: 1381967)))
        XCTAssertNil(DetailProductionSource(planID: "plan", group: group(kind: "collection", tmdb: 1381967)))
        XCTAssertNil(DetailProductionSource(planID: "plan", group: group(tmdb: 0)))
    }
}

final class ResultHeaderLayoutTests: XCTestCase {
    func testTitleUsesOnlyVerticalScrollWhilePagingInEitherDirection() throws {
        let offsets: [(CGFloat, CGFloat)] = [(-6, -6), (-6, -150), (-150, -6), (-6, -5_000), (-5_000, -6)]
        for width: CGFloat in [320, 430, 744] {
            for direction: CGFloat in [-1, 1] {
                for step in 0...20 {
                    let index = CGFloat(step) / 20
                    let readyX = -direction * width * index
                    let manualX = direction * width * (1 - index)
                    for (readyY, manualY) in offsets {
                        let ready = CGRect(x: readyX, y: readyY, width: width, height: 144)
                        let manual = CGRect(x: manualX, y: manualY, width: width, height: 144)
                        let layout = try XCTUnwrap(PreviewCapsuleLayout(ready: ready, manual: manual,
                            expandedHeight: 34, viewportWidth: width, topBarHeight: 52, compactHeight: 29,
                            rtl: direction < 0))
                        XCTAssertEqual(layout.pageIndex, index, accuracy: 0.001)
                        let titleExtent = 144 - 34 - PreviewCapsuleLayout.titleGap
                        let visibleFraction = (readyY == -6 ? 1 - index : 0) + (manualY == -6 ? index : 0)
                        let titleBottom = (titleExtent - 6) * visibleFraction
                        XCTAssertEqual(layout.titleOffsetY, titleBottom - titleExtent, accuracy: 0.001)
                        XCTAssertEqual(layout.titleVisible, visibleFraction > 0)
                        XCTAssertEqual(layout.titleNeedsBackdrop, manualY != readyY && step > 0 && step < 20)
                        XCTAssertGreaterThanOrEqual(layout.centerY - layout.height / 2 + 0.001,
                                                    titleBottom)
                    }
                }
            }
        }
    }

    func testSingleResultAnchorRetainsDynamicTypeAndScrollCollapse() throws {
        for expandedHeight: CGFloat in [32, 64] {
            let titleBottom: CGFloat = 115 + expandedHeight
            for offset: CGFloat in [0, -titleBottom + 1, -titleBottom, -6 * titleBottom] {
                let page = CGRect(x: 0, y: offset, width: 320,
                                  height: titleBottom + expandedHeight + PreviewCapsuleLayout.titleGap)
                for manual in [false, true] {
                    let layout = try XCTUnwrap(PreviewCapsuleLayout(ready: manual ? nil : page,
                        manual: manual ? page : nil, expandedHeight: expandedHeight, viewportWidth: 320,
                        topBarHeight: 60, compactHeight: 27, rtl: false))
                    XCTAssertEqual(layout.pageIndex, manual ? 1 : 0)
                    XCTAssertEqual(layout.titleOffsetY, max(-titleBottom, offset))
                    XCTAssertEqual(layout.titleVisible, offset > -titleBottom)
                    XCTAssertFalse(layout.titleNeedsBackdrop)
                }
            }
        }
    }
}

#else
import XCTest
@testable import MediaMindCore
#endif

final class SwipeLandingTests: XCTestCase {
    #if !SWIFT_PACKAGE
    @MainActor
    func testRestoredThemeSegmentsStartAtCurrentValueAndAcceptNextSelection() {
        let modes = AppThemeMode.allCases
        var theme = AppThemeMode.dark
        var writes = 0
        let binding = Binding(get: { theme }, set: { theme = $0; writes += 1 })
        let ordinary = NativeSegments(label: "筛选", selection: binding, values: modes) { $0.label }
        let original = ordinary.makeCoordinator()
        let normal = ordinary.makeControl(original)
        XCTAssertEqual(normal.selectedSegmentIndex, UISegmentedControl.noSegment)
        NativeSegments<AppThemeMode>.dismantleUIView(normal, coordinator: original)

        let picker = NativeSegments(label: "外观主题", selection: binding, values: modes,
                                    preselectOnMount: true) { $0.label }
        for (index, mode) in modes.enumerated() {
            theme = mode // 静音时已选定，恢复原生控件不应再写入或从旧位置起步。
            let coordinator = picker.makeCoordinator()
            let control = picker.makeControl(coordinator)
            XCTAssertEqual(control.selectedSegmentIndex, index)
            XCTAssertEqual(coordinator.pan?.modelIndex, index)
            XCTAssertEqual(writes, index)
            let next = (index + 2) % modes.count
            control.selectedSegmentIndex = next
            control.sendActions(for: .valueChanged)
            XCTAssertEqual(theme, modes[next])
            XCTAssertEqual(writes, index + 1)
            NativeSegments<AppThemeMode>.dismantleUIView(control, coordinator: coordinator)
        }
    }

    @MainActor
    func testSeasonStripKeepsBothTitlesLegibleInLightAndDark() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        format.preferredRange = .standard

        for titles in [["第 1 季 (20)", "第 2 季 (28)"], ["季号待确认 (123)", "特别篇 (9)", "第 12 季 (108)"]] {
            let picker = NativeSegments(label: "选择季", selection: .constant(titles[0]),
                                        values: titles, preselectOnMount: true, scrollable: true) { $0 }
            let coordinator = picker.makeCoordinator()
            let control = picker.makeControl(coordinator)
            defer {
                NativeSegments<String>.dismantleUIView(control, coordinator: coordinator)
                control.removeFromSuperview()
            }
            host.view.addSubview(control)
            let size = picker.scrollableSize(of: control)
            control.frame = CGRect(origin: CGPoint(x: 0, y: 100), size: size)
            XCTAssertEqual(control.selectedSegmentIndex, 0)
            XCTAssertFalse(control.apportionsSegmentWidthsByContent)
            for (index, title) in titles.enumerated() {
                XCTAssertEqual(control.titleForSegment(at: index), title)
                let width = (title as NSString).size(withAttributes: [.font: UIFont.boldSystemFont(ofSize: 17)]).width
                XCTAssertGreaterThanOrEqual(size.width / CGFloat(titles.count), width + 16)
            }
            guard titles.count == 2 else { continue }
            // Sample each title away from the divider and thumb edges. White text
            // left on the unselected light track has very little local contrast.
            for style in [UIUserInterfaceStyle.light, .dark] {
                window.overrideUserInterfaceStyle = style
                for selected in [0, 1, 0] {
                    UIView.performWithoutAnimation {
                        control.selectedSegmentIndex = selected
                        host.view.layoutIfNeeded()
                        control.layoutIfNeeded()
                    }
                    let image = UIGraphicsImageRenderer(size: size, format: format).image { output in
                        output.cgContext.setFillColor(UIColor.systemBackground.resolvedColor(with: control.traitCollection).cgColor)
                        output.fill(control.bounds)
                        control.drawHierarchy(in: control.bounds, afterScreenUpdates: true)
                    }
                    let bitmap = try XCTUnwrap(image.cgImage)
                    let pixels = try XCTUnwrap(bitmap.dataProvider?.data) as Data
                    let cell = bitmap.width / titles.count
                    for index in titles.indices {
                        var low = 255, high = 0
                        for y in (bitmap.height / 3)..<(bitmap.height * 2 / 3) {
                            for x in (cell / 4)..<(cell * 3 / 4) {
                                let offset = y * bitmap.bytesPerRow + (index * cell + x) * (bitmap.bitsPerPixel / 8)
                                let green = Int(pixels[offset + 1])
                                low = min(low, green)
                                high = max(high, green)
                            }
                        }
                        XCTAssertGreaterThan(high - low, 80, "\(titles[index]), style \(style), selected \(selected)")
                    }
                }
            }
        }
    }

    @MainActor
    func testNativeSegmentsYieldOnlyAfterCheckingTheDragInsideTheirScrollView() throws {
        let picker = NativeSegments(label: "策略类别", selection: .constant(0), values: [0, 1, 2]) { String($0) }
        let coordinator = picker.makeCoordinator()
        let control = picker.makeControl(coordinator)
        let pan = try XCTUnwrap(coordinator.pan)
        let form = UIScrollView()
        let page = UIScrollView()
        let row = UIView()
        page.addSubview(form)
        form.addSubview(row)
        row.addSubview(control)
        for scroll in [page, form] {
            XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: scroll.panGestureRecognizer))
            XCTAssertFalse(coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: scroll.panGestureRecognizer))
        }
        let other = UIScrollView()
        XCTAssertFalse(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: other.panGestureRecognizer))
        let hold = UILongPressGestureRecognizer()
        row.addGestureRecognizer(hold)
        let drag = UIPanGestureRecognizer()
        page.addGestureRecognizer(drag)
        let edge = UIScreenEdgePanGestureRecognizer()
        page.addGestureRecognizer(edge)
        XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: hold))
        XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: drag))
        XCTAssertFalse(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: edge))
        let thumb = UILongPressGestureRecognizer()
        control.addGestureRecognizer(thumb)
        XCTAssertFalse(coordinator.gestureRecognizer(pan, shouldBeRequiredToFailBy: thumb))
        XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: thumb))
        let native = UITapGestureRecognizer()
        control.addGestureRecognizer(native)
        XCTAssertTrue(coordinator.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: native))
        XCTAssertFalse(pan.cancelsTouchesInView)
        XCTAssertFalse(pan.delaysTouchesBegan)
        XCTAssertFalse(pan.delaysTouchesEnded)
        NativeSegments<Int>.dismantleUIView(control, coordinator: coordinator)
        XCTAssertNil(pan.view)
        XCTAssertNil(coordinator.pan)
    }
    #endif

    func testLastEpisodeCardUsesTheSameCurveForHeightAndScroll() {
        let height: CGFloat = 380
        let open = EpisodeRevealTravel(start: 0, offset: 800, spaceBelow: 0, roomAbove: 590,
                                       remainingScroll: 0, minimumOffset: 0)
        let close = EpisodeRevealTravel(start: 1, offset: 1180, spaceBelow: 380, roomAbove: 210,
                                        remainingScroll: 0, minimumOffset: 0)
        for step in 0...100 {
            let progress = CGFloat(step) / 100
            let shown = EpisodeRevealTravel.height(natural: height, progress: progress)
            XCTAssertEqual(shown, height * progress, accuracy: 0.001)
            // The lower edge stays above the action bar throughout both directions.
            XCTAssertEqual(open.position(height: height, progress: progress) - shown, 800, accuracy: 0.001)
            XCTAssertEqual(close.position(height: height, progress: progress) - shown, 800, accuracy: 0.001)
        }
    }

    func testEpisodeScrollMovesOnlyAsFarAsNecessaryAndKeepsTriggerOnScreen() {
        for space: CGFloat in [0, 36, 144, 380, 690] {
            let open = EpisodeRevealTravel(start: 0, offset: 100, spaceBelow: space, roomAbove: 280,
                                           remainingScroll: 600, minimumOffset: 0)
            let shift = min(280, max(0, 380 - space))
            XCTAssertEqual(open.position(height: 380, progress: 0.5), 100 + shift / 2)
            XCTAssertEqual(open.position(height: 380, progress: 1), 100 + shift)
        }
        for remaining: CGFloat in [0, 100, 380, 900] {
            let close = EpisodeRevealTravel(start: 1, offset: 300, spaceBelow: 225, roomAbove: 300,
                                            remainingScroll: remaining, minimumOffset: -12)
            let target = max(-12, 300 - max(0, 380 - remaining))
            XCTAssertEqual(close.position(height: 380, progress: 0.5), (300 + target) / 2)
            XCTAssertEqual(close.position(height: 380, progress: 0), target)
        }
    }

    func testEpisodeRevealWaitsUntilAShortListFillsTheViewport() {
        let short = EpisodeRevealTravel(start: 0, offset: -12, spaceBelow: 200, roomAbove: 340,
                                        remainingScroll: -200, minimumOffset: -12)
        XCTAssertEqual(short.position(height: 380, progress: 0.5), -12)
        XCTAssertEqual(short.position(height: 380, progress: 0.75), 73)
        XCTAssertEqual(short.position(height: 380, progress: 1), 168)
        XCTAssertEqual(short.position(height: 180, progress: 1), -12)
    }

    func testEpisodeRevealReversalStartsAtCurrentOffsetAndCanFinishImmediately() {
        let reverse = EpisodeRevealTravel(start: 0.4, offset: 952, spaceBelow: 152, roomAbove: 440,
                                          remainingScroll: 0, minimumOffset: 0)
        XCTAssertEqual(reverse.position(height: 380, progress: 0.4), 952)
        XCTAssertEqual(reverse.position(height: 380, progress: 0), 800)
        XCTAssertEqual(reverse.position(height: 380, progress: 1), 1180)
        XCTAssertEqual(EpisodeRevealTravel.height(natural: 380, progress: -0.01), 0)
        XCTAssertEqual(EpisodeRevealTravel.height(natural: 380, progress: 1.01), 380)
    }

    func testHeldThumbPreviewsEverySegmentAndReturnsWithoutCommitting() throws {
        for count in [2, 3, 4, 6] {
            for rtl in [false, true] {
                func point(_ index: Int) -> CGPoint {
                    let x = PageTrackGeometry.center(for: CGFloat(index), width: 360, count: count, rightToLeft: rtl)
                    return CGPoint(x: x, y: 16)
                }
                for origin in 0..<count {
                    var drag = try XCTUnwrap(SegmentDrag(origin: origin, count: count, width: 360,
                                                        rightToLeft: rtl, start: point(origin), time: 0))
                    XCTAssertNil(drag.move(to: point(origin), time: 1.5))
                    XCTAssertEqual(drag.direction, .undecided)
                    for index in 0..<count where index != origin {
                        let time = 2 + Double(index)
                        XCTAssertEqual(drag.move(to: point(index), time: time), index)
                        XCTAssertEqual(drag.direction, .horizontal)
                        XCTAssertEqual(drag.origin, origin)
                        XCTAssertEqual(drag.target(at: point(index).x, time: time + 0.5), index)
                    }
                    XCTAssertEqual(drag.move(to: point(origin), time: 10), origin)
                    XCTAssertEqual(drag.target(at: point(origin).x, time: 10), origin)
                }
            }
        }
    }

    func testVerticalStartYieldsToFormEvenAfterHoldingTheThumb() throws {
        var drag = try XCTUnwrap(SegmentDrag(origin: 0, count: 2, width: 320, rightToLeft: false,
                                             start: CGPoint(x: 80, y: 16), time: 0))
        XCTAssertNil(drag.move(to: CGPoint(x: 83, y: 14), time: 0.6))
        XCTAssertEqual(drag.direction, .undecided)
        XCTAssertNil(drag.move(to: CGPoint(x: 84, y: 25), time: 1))
        XCTAssertEqual(drag.direction, .vertical)
        XCTAssertNil(drag.move(to: CGPoint(x: 230, y: 26), time: 1.2))
        XCTAssertEqual(drag.target(at: 230, time: 1.2), 0)
    }

    func testFlickStopsWhenFingerPausesAndShortSwipesStillWork() throws {
        for rtl in [false, true] {
            let x: CGFloat = rtl ? 240 : 80
            let sign: CGFloat = rtl ? -1 : 1
            var drag = try XCTUnwrap(SegmentDrag(origin: 0, count: 2, width: 320, rightToLeft: rtl,
                                                 start: CGPoint(x: x, y: 16), time: 0))
            let near = x + sign * 16
            XCTAssertEqual(drag.move(to: CGPoint(x: near, y: 15), time: 0.02), 0)
            XCTAssertEqual(drag.target(at: near, time: 0.025), 1)
            XCTAssertEqual(drag.target(at: near, time: 0.5), 0)
            XCTAssertEqual(drag.target(at: x + sign * 44, time: 1.2), 1)
        }
    }

    func testMultiSegmentNativeSelectionOnlyAppliesInsideTrack() throws {
        for count in [2, 3, 4, 6] {
            let last = count - 1
            // Starting on an unselected label still honors UIKit's selection.
            var drag = try XCTUnwrap(SegmentDrag(origin: 0, count: count, width: 360, rightToLeft: false,
                                                start: CGPoint(x: 340, y: 16), time: 0))
            XCTAssertEqual(drag.move(to: CGPoint(x: 20, y: 16), time: 1), 0)
            XCTAssertEqual(drag.target(at: 20, time: 2, native: last), last)
            XCTAssertEqual(drag.target(at: 340, time: 2, native: count), last)
            XCTAssertEqual(drag.target(at: 20, time: 2, native: last, releasedInside: false), 0)
            XCTAssertEqual(drag.target(at: 340, time: 2, native: 0, releasedInside: false), last)
        }
        for (index, count, width) in [(-1, 2, 320), (2, 2, 320), (0, 1, 320), (0, 2, 0)] {
            XCTAssertNil(SegmentDrag(origin: index, count: count, width: CGFloat(width),
                                     rightToLeft: false, start: .zero, time: 0))
        }
    }

    func testHorizontalDragKeepsTrackingOutsideAndClampsAtBothEnds() throws {
        for rtl in [false, true] {
            let sign: CGFloat = rtl ? -1 : 1
            var drag = try XCTUnwrap(SegmentDrag(origin: 1, count: 3, width: 300, rightToLeft: rtl,
                                                 start: CGPoint(x: 150, y: 16), time: 0))
            XCTAssertEqual(drag.move(to: CGPoint(x: 150 + sign * 12, y: 17), time: 0.1), 1)
            for (step, y) in [(1, -80), (0, 90), (-1, 120)] {
                let x = 150 + sign * CGFloat(step) * 200
                let time = Double(2 - step)
                XCTAssertEqual(drag.move(to: CGPoint(x: x, y: CGFloat(y)), time: time), 1 + step)
                XCTAssertEqual(drag.target(at: x, time: time, releasedInside: false), 1 + step)
            }
        }
    }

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

    func testSeasonSwipePreservesEdgeAndRejectsDiagonalAndShortDrags() {
        for width: CGFloat in [375, 390] {
            func target(_ dx: CGFloat, _ dy: CGFloat, start: CGFloat? = nil, index: Int = 1) -> Int? {
                SwipeLanding.season(index: index, count: 3, startX: start ?? width / 2, horizontal: dx, vertical: dy)
            }
            XCTAssertNil(target(90, 0, start: 23))
            XCTAssertNil(target(40, 0))
            XCTAssertNil(target(-40, 0))
            XCTAssertNil(target(60, 50))
            XCTAssertNil(target(-55, 60))
            XCTAssertEqual(target(41, 0, start: 24), 2)
            XCTAssertEqual(target(-61, 50), 0)
            XCTAssertNil(target(90, 0, index: 2))
            XCTAssertNil(target(-90, 0, index: 0))
        }
    }

    func testSeasonStripSeparatesDraggingFromBrowsing() throws {
        for rtl in [false, true] {
            for index in 0..<6 {
                let x = PageTrackGeometry.center(for: CGFloat(index), width: 630, count: 6, rightToLeft: rtl)
                for offset: CGFloat in [-49, 0, 49] {
                    let drag = try XCTUnwrap(SegmentDrag(origin: 2, count: 6, width: 630, rightToLeft: rtl,
                                                         start: CGPoint(x: x + offset, y: 16), time: 0))
                    XCTAssertEqual(drag.startedOnThumb, index == 2)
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

    func testHeldPolicyThumbIgnoresLateNativeSelectionInBothDirections() throws {
        for rtl in [false, true] {
            for origin in 0...1 {
                let x = PageTrackGeometry.center(for: CGFloat(origin), width: 320, count: 2, rightToLeft: rtl)
                let start = CGPoint(x: x, y: 16)
                let end = CGPoint(x: 320 - x, y: 16)
                var drag = try XCTUnwrap(SegmentDrag(origin: origin, count: 2, width: 320, rightToLeft: rtl,
                                                    start: start, time: 0))
                XCTAssertNil(drag.move(to: start, time: 1.5))
                XCTAssertEqual(drag.move(to: end, time: 2), 1 - origin)
                XCTAssertEqual(drag.target(at: end.x, time: 2.2, native: origin), 1 - origin)
                XCTAssertEqual(drag.move(to: CGPoint(x: end.x, y: -60), time: 2.3), 1 - origin)
                XCTAssertEqual(drag.target(at: end.x, time: 2.4, native: origin, releasedInside: false), 1 - origin)
                XCTAssertEqual(drag.move(to: start, time: 3), origin)
                XCTAssertEqual(drag.target(at: start.x, time: 3.2, native: 1 - origin), origin)
            }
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

    func testDetailCardYieldsVerticalAndDiagonalDragsToThePage() {
        for x: CGFloat in [-140, -90, 0, 90, 140] {
            for y: CGFloat in [-100, 100] {
                XCTAssertFalse(SwipeLanding.canPageDetail(index: 1, count: 3, horizontal: x, vertical: y))
            }
        }
    }

    func testDetailCardOnlyTakesHorizontalDragsWithANeighbor() {
        for count in [1, 2, 6] {
            for index in 0..<count {
                XCTAssertEqual(SwipeLanding.canPageDetail(index: index, count: count, horizontal: -141, vertical: 100),
                               index > 0)
                XCTAssertEqual(SwipeLanding.canPageDetail(index: index, count: count, horizontal: 141, vertical: -100),
                               index + 1 < count)
            }
        }
    }

    func testPageStepHasOneMirroredThresholdAndIgnoresTinyOrReversedFlicks() {
        for width: CGFloat in [248, 320, 390, 428, 768, 1024] {
            let threshold = min(56, width * 0.16)
            for sign in [-1, 1] {
                let factor = CGFloat(sign)
                func step(_ distance: CGFloat, _ speed: CGFloat = 0) -> Int {
                    SwipeLanding.pageStep(travel: distance * factor, width: width, speed: speed * factor)
                }
                XCTAssertEqual(step(threshold - 0.1), 0)
                XCTAssertEqual(step(threshold), sign)
                XCTAssertEqual(step(width * 2), sign)
                XCTAssertEqual(step(17, 900), 0)
                XCTAssertEqual(step(18, -900), 0)
                XCTAssertEqual(step(18, 350), sign)
            }
        }
        XCTAssertEqual(SwipeLanding.pageStep(travel: 100, width: 0, speed: 800), 0)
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
