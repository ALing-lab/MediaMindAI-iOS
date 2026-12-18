import XCTest
@testable import MediaMindCore

final class CollectionArchivePreviewTests: XCTestCase {
    private let accountID = "archive-account"

    private func series(_ kind: String = "collection", policy: PolicyOverride? = nil) -> PlanGroup {
        PlanGroup(id: "collection", kind: kind, tmdbId: 8864, collectionId: 8864,
                  collectionName: "死神来了", title: "死神来了（系列）", year: "2000",
                  posterPath: nil, folderId: "series-root", folderName: "系列原目录", folderNewName: nil,
                  rating: nil, confidence: "中", note: nil, warn: nil, actionIds: [], policyOverride: policy)
    }

    private func action(_ name: String, movie: Int?, title: String = "", parent: String? = "/电影",
                        op: String = "mkdir", kind: String = "folder", media: String? = "movie",
                        group: String = "collection", source: String? = nil, selected: Bool = true,
                        enabled: Bool = true, done: Bool = false, blocked: String? = nil,
                        account: String? = "archive-account", archiveVideoID: String? = nil,
                        note: String? = "自适应目录：在目标分类下建立电影文件夹") -> PlanAction {
        PlanAction(id: name, op: op, groupId: group, fileId: source, parentId: "source-parent",
                   oldName: title, newName: title, destParentId: nil, destRef: nil, destLabel: parent,
                   kind: kind, mediaKind: media, tmdbId: movie, season: nil, episode: nil, artworkUrl: nil,
                   selected: selected, enabled: enabled, blocked: blocked, done: done, error: nil, note: note,
                   archiveTargetAccountId: account, archiveVideoId: archiveVideoID)
    }

    private func allDestinations(_ snapshot: LibraryDestination.CollectionArchivePreview) -> [String: Bool] {
        let all = snapshot.byMovie.values.flatMap(\.destinations) + snapshot.unassignedDestinations
        XCTAssertEqual(Set(all.map(\.path)).count, all.count, "每条原路径只出现一次")
        return Dictionary(all.map { ($0.path, $0.selected) }, uniquingKeysWith: { first, _ in first })
    }

    func testSixUnselectedTargetsFollowTheSameFilmIDsAsSortedPages() throws {
        let films = [
            (9532, "死神来了 (2000) {tmdb-9532}"),
            (9358, "死神来了2 (2003) {tmdb-9358}"),
            (9286, "死神来了3 (2006) {tmdb-9286}"),
            (19912, "死神来了4 (2009) {tmdb-19912}"),
            (55779, "死神来了5 (2011) {tmdb-55779}"),
            (574475, "死神来了6：血脉诅咒 (2025) {tmdb-574475}"),
        ]
        let mixed = [films[5]] + films.prefix(5)
        let files = mixed.map { id, title in
            action("video-\(id)", movie: id, title: "\(title).mkv", parent: nil, op: "rename",
                   kind: "file", source: "file-\(id)", account: nil, note: nil)
        }
        let moves = mixed.map { id, title in
            action("archive-\(id)", movie: id, title: title, parent: "/测试用归档目录/电影", selected: false)
        }
        let group = series()
        let pages = CollectionDetailSequence.films(in: group, files: files)
        let result = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: files + moves,
            accountId: accountID, showManagedArchive: true, movieIDs: Set(pages.compactMap(\.tmdbId))))
        XCTAssertEqual(pages.compactMap(\.tmdbId), films.map(\.0))
        XCTAssertEqual(pages.enumerated().map { $0.element.tabTitle(at: $0.offset) }, (1...6).map { "第 \($0) 部" })
        let pagePaths = pages.compactMap(\.tmdbId).map { result.byMovie[$0]?.destinations.first?.path }
        XCTAssertEqual(pagePaths, films.map { "/测试用归档目录/电影/\($0.1)" as String? })
        XCTAssertEqual(result.plannedMovieCount, 0)
        XCTAssertTrue(result.hasDestinations)
        XCTAssertTrue(result.showsUnselected)
        XCTAssertFalse(result.needsReview)
        XCTAssertTrue(result.unassignedDestinations.isEmpty)
        XCTAssertTrue(allDestinations(result).values.allSatisfy { !$0 })
    }

    func testOnlySelectedExecutableDestinationsCountOncePerFilmAcrossVersionsAndRoots() throws {
        let input = [
            action("six", movie: 6, title: "第六部", parent: "/光鸭/电影", selected: false),
            action("one", movie: 1, title: "第一部", parent: "/光鸭/电影", op: "move",
                   kind: AdaptiveDirectoryPlanner.kindAdaptiveMove, source: "single-movie", selected: false),
            action("one-same-path", movie: 1, title: "第一部", parent: "/光鸭/电影"),
            action("two-existing", movie: 2, title: "part-two.mkv", parent: "/另一个媒体库/电影/第二部",
                   op: "move", kind: "file", source: "video-two", archiveVideoID: "video-two"),
            action("one-other-root", movie: 1, title: "第一部另一个剪辑", parent: "/另一个媒体库/电影"),
            action("two-disabled", movie: 2, title: "失效的路径", enabled: false),
            action("extra-version", movie: 1, title: "1080p.mkv", parent: "/命名预览", op: "rename",
                   kind: "file", account: nil, note: nil),
        ]
        let group = series()
        let original = LibraryDestination.verifiedPreviewDestinations(for: group, actions: input, accountId: accountID)
        let result = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: input,
            accountId: accountID, showManagedArchive: true, movieIDs: [1, 2, 6]))
        XCTAssertEqual(result.plannedMovieCount, 2)
        XCTAssertEqual(result.byMovie[1]?.destinations.map(\.path), ["/光鸭/电影/第一部", "/另一个媒体库/电影/第一部另一个剪辑"])
        XCTAssertEqual(result.byMovie[2]?.destinations.map(\.path), ["/另一个媒体库/电影/第二部"])
        XCTAssertEqual(result.byMovie[6]?.destinations.map(\.selected), [false])
        XCTAssertTrue(result.unassignedDestinations.isEmpty)
        XCTAssertEqual(allDestinations(result), Dictionary(uniqueKeysWithValues: original.map { ($0.path, $0.selected) }))
    }

    func testSharedCustomUnknownAndWholeCollectionTargetsAreNotGuessed() throws {
        let input = [
            action("collision-2", movie: 2, title: "同名", selected: false),
            action("collision-1", movie: 1, title: "同名"),
            action("known", movie: 1, title: "同一路径缺一个来源", selected: false),
            action("unproven", movie: nil, title: "同一路径缺一个来源"),
            action("unknown", movie: nil, title: "第一部 (2000) {tmdb-1}", parent: "/自定义归档"),
            action("invisible-film", movie: 99, title: "当前没有可见影片卡"),
            action("manual-group", movie: 1, title: "改名以后", parent: "/手动目的地", op: "move",
                   kind: LibraryDestination.kind, source: "series-root", account: nil, note: nil),
            action("adaptive-group", movie: 1, title: "也是整组", parent: "/另一个目的地", op: "move",
                   kind: AdaptiveDirectoryPlanner.kindAdaptiveMove, source: "series-root"),
            action("distinct", movie: 2, title: "第二部明确目的地", parent: "/明确路径"),
        ]
        let group = series()
        let result = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: input,
            accountId: accountID, showManagedArchive: true, movieIDs: [1, 2]))
        XCTAssertNil(result.byMovie[1])
        XCTAssertEqual(result.byMovie[2]?.destinations.map(\.path), ["/明确路径/第二部明确目的地"])
        XCTAssertEqual(result.plannedMovieCount, 1)
        XCTAssertEqual(result.unassignedDestinations.map(\.path), [
            "/电影/同名", "/电影/同一路径缺一个来源", "/自定义归档/第一部 (2000) {tmdb-1}",
            "/电影/当前没有可见影片卡", "/手动目的地/系列原目录", "/另一个目的地/系列原目录",
        ])
        XCTAssertTrue(result.unassignedDestinations.allSatisfy(\.selected))
        let original = LibraryDestination.verifiedPreviewDestinations(for: group, actions: input, accountId: accountID)
        XCTAssertEqual(allDestinations(result), Dictionary(uniqueKeysWithValues: original.map { ($0.path, $0.selected) }))
    }

    func testManagedAccountLegacyVisibilityAndTerminalGatesKeepTheirExistingSemantics() throws {
        let input = [
            action("mine", movie: 1, title: "第一部 (2000)", parent: nil, op: "move",
                   kind: AdaptiveDirectoryPlanner.kindAdaptiveMove, source: "movie-one",
                   note: AdaptiveDirectoryPlanner.legacyMoveNotePrefix + "/电影"),
            action("manual", movie: nil, title: "手动路径", parent: "/自选", op: "move",
                   kind: LibraryDestination.kind, source: "series-root", account: nil, note: nil),
            action("foreign", movie: 1, title: "其他账号目录", parent: "/不应出现", account: "another-account"),
            action("no-binding", movie: 2, title: "旧无归属", parent: "/不应出现", account: nil),
            action("other-group", movie: 2, title: "其他作品", parent: "/不应出现", group: "unrelated"),
            action("done", movie: 2, title: "之前已完成", parent: "/不应出现", done: true),
            action("disabled", movie: 2, title: "未启用", parent: "/不应出现", enabled: false),
        ]
        for (account, show, expected) in [(accountID as String?, true, 1), (accountID, false, 0), (nil, true, 0)] {
            let group = series()
            let result = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: input,
                accountId: account, showManagedArchive: show, movieIDs: [1, 2]))
            let original = LibraryDestination.verifiedPreviewDestinations(for: group, actions: input, accountId: account,
                showManagedArchive: show)
            XCTAssertEqual(result.plannedMovieCount, expected)
            XCTAssertEqual(result.unassignedDestinations.map(\.path), ["/自选/系列原目录"])
            XCTAssertEqual(allDestinations(result), Dictionary(uniqueKeysWithValues: original.map { ($0.path, $0.selected) }))
            XCTAssertEqual(result.byMovie[1]?.destinations.first?.path, expected == 1 ? "/电影/第一部 (2000)" : nil)
            XCTAssertNil(result.byMovie[2])
        }
    }

    func testLegacyWholeCollectionOrMissingMoveSourceNeverCountsAsAnIndividualFilm() throws {
        let input = [
            action("stale-manual", movie: 1, title: "旧整组目标", parent: "/手动", op: "move",
                   kind: LibraryDestination.kind, source: "legacy-series-root", account: nil, note: nil),
            action("no-source", movie: 1, title: "缺少源目录", parent: "/目标", op: "move",
                   kind: AdaptiveDirectoryPlanner.kindAdaptiveMove),
            action("empty-video-id", movie: 2, title: "视频.mkv", parent: "/旧目标/未知来源", op: "move",
                   kind: "file", source: "", archiveVideoID: "old-link"),
            action("known", movie: 2, title: "第二部有效目标", parent: "/目标", op: "move",
                   kind: AdaptiveDirectoryPlanner.kindAdaptiveMove, source: "actual-movie-folder"),
        ]
        let group = series()
        let result = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: input,
            accountId: accountID, showManagedArchive: true, movieIDs: [1, 2]))
        XCTAssertEqual(result.plannedMovieCount, 1)
        XCTAssertNil(result.byMovie[1])
        XCTAssertEqual(result.byMovie[2]?.destinations.map(\.path), ["/目标/第二部有效目标"])
        XCTAssertEqual(result.unassignedDestinations.map(\.path), ["/手动/旧整组目标", "/目标/缺少源目录", "/旧目标/未知来源"])
        let original = LibraryDestination.verifiedPreviewDestinations(for: group, actions: input, accountId: accountID)
        XCTAssertEqual(allDestinations(result), Dictionary(uniqueKeysWithValues: original.map { ($0.path, $0.selected) }))
    }

    func testBlockedAndSkippedReasonsRemainVisibleWithoutCountingPaths() throws {
        let input = [
            action("known1", movie: 1, title: "第一部", blocked: "目标已有同名目录"),
            action("known2", movie: 1, title: "第一部", op: "move", kind: AdaptiveDirectoryPlanner.kindAdaptiveMove,
                   source: "known-source", blocked: "目标已有同名目录"),
            action("skip", movie: 2, title: "第二部", op: "skip", kind: "file",
                   blocked: "保留版本", archiveVideoID: "skip-video"),
            action("unknown", movie: nil, title: "旧计划", blocked: "无法核实来源"),
            action("whole", movie: 1, title: "整个系列", op: "move", kind: LibraryDestination.kind,
                   source: "series-root", blocked: "整组目标不可用", account: nil),
            action("done", movie: 2, title: "已处理", done: true, blocked: "不再显示"),
            action("artwork", movie: 1, title: "poster.jpg", op: "artwork", kind: "image", blocked: "非归档操作"),
        ]
        var group = series()
        group.archiveScanStatus = .skipped("部分电影留在原处")
        let result = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: input,
            accountId: accountID, showManagedArchive: true, movieIDs: [1, 2]))
        XCTAssertEqual(result.byMovie[1]?.issues, ["目标已有同名目录"])
        XCTAssertEqual(result.byMovie[2]?.issues, ["保留版本"])
        XCTAssertEqual(result.unassignedIssues, ["无法核实来源", "整组目标不可用"])
        XCTAssertFalse(result.hasDestinations)
        XCTAssertEqual(result.plannedMovieCount, 0)
        XCTAssertEqual(group.archiveScanStatus, .skipped("部分电影留在原处"))
    }

    func testIncrementalOverviewUsesOnlyTheVerifiedAccountAndValidSource() throws {
        let input = [
            action("own-move", movie: 1, title: "影片.mkv", parent: "/当前/第一部", op: "move",
                   kind: "file", source: "real-source", archiveVideoID: "mine"),
            action("foreign-move", movie: 1, title: "影片.mkv", parent: "/其他账号/第一部", op: "move",
                   kind: "file", source: "foreign-source", account: "another-account", archiveVideoID: "foreign"),
            action("unverified-move", movie: 2, title: "影片.mkv", parent: "/缺源/第二部", op: "move",
                   kind: "file", archiveVideoID: "missing-source"),
            action("own-skip", movie: 1, op: "skip", kind: "file", blocked: "保留当前版本", archiveVideoID: "mine"),
            action("foreign-skip", movie: 1, op: "skip", kind: "file", blocked: "其他账号保留",
                   account: "another-account", archiveVideoID: "foreign"),
            action("closed-skip", movie: 2, op: "skip", kind: "file", done: true, blocked: "已结束", archiveVideoID: "done"),
        ]
        let group = series()
        let preview = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: input,
            accountId: accountID, showManagedArchive: true, movieIDs: [1, 2]))
        XCTAssertEqual(preview.incrementalChanges.additions, 1)
        XCTAssertEqual(preview.incrementalChanges.skipped, 1)
        XCTAssertEqual(preview.byMovie[1]?.destinations.map(\.path), ["/当前/第一部"])
        XCTAssertEqual(preview.byMovie[1]?.issues, ["保留当前版本"])
        XCTAssertEqual(preview.unassignedDestinations.map(\.path), ["/缺源/第二部"])
        XCTAssertEqual(preview.plannedMovieCount, 1)

        let cleared = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: input,
            accountId: accountID, showManagedArchive: false, movieIDs: [1, 2]))
        XCTAssertEqual(cleared.incrementalChanges.additions, 0)
        XCTAssertEqual(cleared.incrementalChanges.skipped, 0)
        XCTAssertFalse(cleared.hasDestinations)
        XCTAssertTrue(cleared.byMovie.isEmpty)
    }

    func testOverviewNeverConfusesUnselectedWithSelectedFallbackNoPlanOrPendingConfirmation() throws {
        let group = series()
        let unselected = action("known-unselected", movie: 1, title: "第一部", selected: false)
        let fallback = action("manual-unselected", movie: nil, title: "整组", op: "move",
            kind: LibraryDestination.kind, source: "series-root", selected: false, account: nil, note: nil)
        func preview(_ group: PlanGroup, _ actions: [PlanAction]) throws -> LibraryDestination.CollectionArchivePreview {
            try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: actions,
                accountId: accountID, showManagedArchive: true, movieIDs: [1, 2]))
        }

        let allUnselected = try preview(group, [unselected, fallback])
        XCTAssertTrue(allUnselected.showsUnselected)
        XCTAssertEqual(allUnselected.plannedMovieCount, 0)
        XCTAssertFalse(allUnselected.needsReview)

        let partial = try preview(group, [unselected, action("known-selected", movie: 2, title: "第二部")])
        XCTAssertFalse(partial.showsUnselected)
        XCTAssertEqual(partial.plannedMovieCount, 1)
        XCTAssertFalse(partial.needsReview)

        var selectedFallback = fallback
        selectedFallback.selected = true
        let fallbackOnlySelected = try preview(group, [unselected, selectedFallback])
        XCTAssertFalse(fallbackOnlySelected.showsUnselected)
        XCTAssertEqual(fallbackOnlySelected.plannedMovieCount, 0)
        XCTAssertFalse(fallbackOnlySelected.needsReview)
        XCTAssertEqual(fallbackOnlySelected.unassignedDestinations.first?.selected, true)

        let empty = try preview(group, [])
        XCTAssertFalse(empty.hasDestinations)
        XCTAssertFalse(empty.showsUnselected)
        XCTAssertFalse(empty.needsReview)

        var confirmation = group
        confirmation.confirmRequired = true
        let pending = try preview(confirmation, [unselected, action("old-selected", movie: 2, title: "第二部")])
        XCTAssertTrue(pending.requiresGroupConfirmation)
        XCTAssertTrue(pending.needsReview)
        XCTAssertFalse(pending.showsUnselected)
        XCTAssertEqual(pending.plannedMovieCount, 0)
        XCTAssertEqual(pending.byMovie[2]?.destinations.first?.selected, true, "只呈现待核实，不修改存储的勾选")
        XCTAssertEqual(pending.byMovie[1]?.destinations.first?.path, "/电影/第一部")
        let pendingWithoutDestinations = try preview(group, [
            action("unmatched", movie: nil, op: "unmatched", kind: "file", blocked: "作品信息待确认", account: nil)])
        XCTAssertFalse(pendingWithoutDestinations.hasDestinations)
        XCTAssertFalse(pendingWithoutDestinations.showsUnselected)
        XCTAssertTrue(pendingWithoutDestinations.needsReview)
    }

    func testLegacyIncrementalMoveWithoutAccountBindingRemainsPendingAndNeverCounts() throws {
        let group = series()
        let input = [
            action("old-move", movie: 1, title: "旧记录", parent: "/旧目标/第一部", op: "move",
                   kind: "file", source: "old-source", account: nil, archiveVideoID: "old-video"),
            action("valid-move", movie: 2, title: "新记录", parent: "/当前目标/第二部", op: "move",
                   kind: "file", source: "new-source", archiveVideoID: "new-video"),
            action("current-skip", movie: 2, op: "skip", kind: "file", blocked: "保留源文件",
                   account: nil, archiveVideoID: "already-there"),
        ]
        let result = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: input,
            accountId: accountID, showManagedArchive: true, movieIDs: [1, 2]))
        XCTAssertTrue(result.needsReview)
        XCTAssertFalse(result.showsUnselected)
        XCTAssertTrue(result.hasUnverifiedTargets)
        XCTAssertEqual(result.pendingPaths, ["/旧目标/第一部"])
        XCTAssertNil(result.byMovie[1])
        XCTAssertEqual(result.byMovie[2]?.destinations.map(\.path), ["/当前目标/第二部"])
        XCTAssertEqual(result.byMovie[2]?.issues, ["保留源文件"], "正常无账号字段的 skip 仍有理由")
        XCTAssertEqual(result.plannedMovieCount, 1)
        XCTAssertEqual(result.incrementalChanges.additions, 1)
        XCTAssertEqual(result.incrementalChanges.skipped, 1)
        XCTAssertEqual(result.unassignedDestinations.map(\.path), ["/旧目标/第一部"])
        XCTAssertEqual(result.unassignedDestinations.map(\.selected), [true])
        let original = LibraryDestination.verifiedPreviewDestinations(for: group, actions: input, accountId: accountID)
        XCTAssertEqual(allDestinations(result), Dictionary(uniqueKeysWithValues: original.map { ($0.path, $0.selected) }))

        let cleared = try XCTUnwrap(LibraryDestination.collectionArchivePreview(for: group, actions: input,
            accountId: accountID, showManagedArchive: false, movieIDs: [1, 2]))
        XCTAssertFalse(cleared.needsReview)
        XCTAssertFalse(cleared.hasDestinations)
        XCTAssertTrue(cleared.pendingPaths.isEmpty)
        XCTAssertTrue(cleared.unassignedDestinations.isEmpty)
        XCTAssertEqual(cleared.byMovie[2]?.issues, ["保留源文件"])
    }

    func testNonCollectionAndRenameOnlyKeepTheirExistingEntryPoints() {
        var rename = PolicyOverride()
        rename.renameOnly = true
        for group in [series("movie"), series("tv"), series(policy: rename)] {
            XCTAssertNil(LibraryDestination.collectionArchivePreview(for: group, actions: [],
                accountId: accountID, showManagedArchive: true, movieIDs: [1, 2]))
        }
    }
}
