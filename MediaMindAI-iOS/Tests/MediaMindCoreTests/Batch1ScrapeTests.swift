import XCTest
#if canImport(MediaMindCore)
@testable import MediaMindCore
#else
@testable import MediaMindAI
#endif

/// 第 1 批（data/scrape/ 1:1 逐行直译）独立单元测试套件：
/// 覆盖 PlanSelection、EpisodeStrategy、ManualConfirmation、PreviewTwoRowFilter、PreviewSectionGrouping、
/// LibraryDestination、LibraryTargets、EpisodeAssets、DuplicateRetentionPlanner 与 ScannerHeuristics。
final class Batch1ScrapeTests: XCTestCase {

    private final class StubDrive: CloudDrive, @unchecked Sendable {
        let kind: ProviderKind = .webdav
        let accountId: String = "acc-b1"
        let rootId: String = "/"
        var listings: [String: [CloudEntry]] = [:]

        func list(folderId: String) async throws -> [CloudEntry] { listings[folderId] ?? [] }
        func rename(fileId: String, newName: String) async throws -> String { fileId }
        func mkdir(parentId: String, name: String) async throws -> String { DrivePaths.join(parent: parentId, name: name) }
        func move(fileId: String, destParentId: String) async throws -> String { fileId }
        func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt { .created(fileId: DrivePaths.join(parent: parentId, name: name)) }
    }

    private func makeAction(
        id: String,
        op: String,
        groupId: String = "g1",
        fileId: String? = nil,
        parentId: String? = "/root",
        oldName: String = "a.mkv",
        newName: String = "A.mkv",
        destParentId: String? = nil,
        destRef: String? = nil,
        kind: String = "file",
        season: Int? = nil,
        episode: Int? = nil,
        selected: Bool = true,
        enabled: Bool = true
    ) -> PlanAction {
        PlanAction(
            id: id, op: op, groupId: groupId, fileId: fileId, parentId: parentId,
            oldName: oldName, newName: newName, destParentId: destParentId, destRef: destRef,
            kind: kind, mediaKind: "movie", tmdbId: 100, season: season, episode: episode,
            artworkUrl: nil, selected: selected, enabled: enabled, done: false, error: nil, note: nil
        )
    }

    func testPlanSelectionDependencyPropagationAndSharedMkdir() {
        let mk = makeAction(id: "mk1", op: "mkdir", groupId: "", newName: "电影", kind: AdaptiveDirectoryPlanner.kindCategoryMkdir, selected: true)
        let mv = makeAction(id: "mv1", op: "move", groupId: "g1", fileId: "/root/M1", destRef: "mk1", kind: AdaptiveDirectoryPlanner.kindAdaptiveMove, selected: true)
        let art = makeAction(id: "art1", op: "artwork", groupId: "g1", newName: "poster.jpg", destRef: "mk1", kind: "image", selected: true)
        let plan = ScrapePlan(id: "p", accountId: "a", provider: "webdav", createdAt: Date(), roots: [], groups: [], actions: [mk, mv, art], flags: [])

        // 取消 mkdir 自动级联取消依赖它的 move 和 artwork
        let unchecked = PlanSelection.set(plan: plan, ids: ["mk1"], on: false)
        XCTAssertTrue(unchecked.actions.allSatisfy { !$0.selected })

        // 重新勾选 move 自动补齐依赖的 mkdir
        let rechecked = PlanSelection.set(plan: unchecked, ids: ["mv1"], on: true)
        XCTAssertTrue(rechecked.actions.first(where: { $0.id == "mk1" })?.selected == true)
        XCTAssertTrue(rechecked.actions.first(where: { $0.id == "mv1" })?.selected == true)
        XCTAssertEqual(PlanSelection.selectedIds(plan: rechecked), ["mk1", "mv1"])
    }

    func testEpisodeNumberPreviewUsesSourceNameAndPlannedNumbering() {
        func label(_ source: String, _ target: String, _ season: Int, _ episode: Int) -> String {
            EpisodeNumberPreview(sourceName: source, targetName: target, season: season, episode: episode).label
        }
        XCTAssertEqual(label("Show.S01E13.mkv", "Show - S02E01.mkv", 2, 1), "S01E13 → S02E01")
        XCTAssertEqual(label("Show.S02E01.mkv", "Show - S01E13.mkv", 1, 13), "S02E01 → S01E13")
        XCTAssertEqual(label("第13集.mkv", "Show - S02E01.mkv", 2, 1), "E13 → S02E01")
        XCTAssertEqual(label("special.S00E01.mkv", "Show - S00E01.mkv", 0, 1), "S00E01")
        XCTAssertEqual(label("Show.S01E01E03.mkv", "Show - S01E01-E03.mkv", 1, 1),
                       "S01E01E03 → S01E01–E03")
        XCTAssertEqual(label("幕后花絮.mkv", "Show - S00E02.mkv", 0, 2), "原编号未知 → S00E02")
        XCTAssertEqual(label("", "Show - S01E04.mkv", 1, 4), "原编号未知 → S01E04")
    }

    func testEpisodeStrategySplitSequentialAbsoluteAndMerge() throws {
        let eps = [
            EpisodeMapping.EpisodeKey(season: 1, episode: 1),
            EpisodeMapping.EpisodeKey(season: 1, episode: 13),
            EpisodeMapping.EpisodeKey(season: 0, episode: 1),
        ]
        let counts = [1: 12, 2: 12]

        let seq = try EpisodeStrategyMapper.map(strategy: .splitSequential, episodes: eps, seasonCounts: counts)
        XCTAssertEqual(seq[0], EpisodeMapping.EpisodeKey(season: 1, episode: 1))
        XCTAssertEqual(seq[1], EpisodeMapping.EpisodeKey(season: 2, episode: 1))
        XCTAssertEqual(seq[2], EpisodeMapping.EpisodeKey(season: 0, episode: 1)) // 特别篇不变

        let absSplit = try EpisodeStrategyMapper.map(strategy: .splitAbsolute, episodes: eps, seasonCounts: counts)
        XCTAssertEqual(absSplit[1], EpisodeMapping.EpisodeKey(season: 2, episode: 13))

        let merged = try EpisodeStrategyMapper.map(strategy: .merge, episodes: [EpisodeMapping.EpisodeKey(season: 2, episode: 3)], seasonCounts: counts)
        XCTAssertEqual(merged[0], EpisodeMapping.EpisodeKey(season: 1, episode: 15))
    }

    func testManualMatchComparesCandidateWithOriginalNamesIndependently() {
        let source = ManualMatchSource(id: "g", folderName: "同名作品 (1998) {movie-tmdb-2020}",
            folderPath: "/电影/同名作品", sampleName: "同名作品.S00E03.2024.{tv-tmdb-77}.mkv")
        let candidate = MatchInfo(kind: "tv", id: 77, title: "同名作品", year: "2024")
        let folder = source.folder.compared(with: candidate)
        XCTAssertEqual(Set(folder.filter(\.differs).map(\.text)), [
            "来源年份 1998，候选 2024", "来源类型为电影，候选为剧集", "来源 TMDB 2020，候选 77"
        ])
        let file = source.file?.compared(with: candidate) ?? []
        XCTAssertFalse(file.contains(where: \.differs))
        XCTAssertTrue(file.contains { $0.text == "来源集号 · S00E03" })
        let sparse = ManualMatchSource.NameClues("示例.S01E01E03.mkv")
        XCTAssertTrue(sparse.compared(with: candidate).contains { $0.text == "来源集号 · S01E01E03" })
        let missingYear = MatchInfo(kind: "movie", id: 2020, title: "同名作品")
        XCTAssertFalse(source.folder.compared(with: missingYear).contains(where: \.differs))
        XCTAssertTrue(source.file?.compared(with: missingYear).contains { $0.differs && $0.text.contains("含集号") } == true)
        let onlyID = ManualMatchSource.NameClues("同名作品 {tmdb-2020}")
        XCTAssertEqual(onlyID.compared(with: missingYear).map(\.text), ["TMDB 编号一致 · 2020"])
        XCTAssertTrue(ManualMatchSource.NameClues("影片").compared(with: candidate).isEmpty)
    }

    func testManualExternalLookupRecognizesOnlyWholeIdentifiers() {
        XCTAssertEqual(ManualExternalID(query: "  TT0133093  "), .imdb("tt0133093"))
        XCTAssertEqual(ManualExternalID(query: "https://www.imdb.com/title/tt0133093/?ref_=abc"), .imdb("tt0133093"))
        XCTAssertEqual(ManualExternalID(query: "TVDB: 278868"), .tvdb(278868))
        XCTAssertEqual(ManualExternalID(query: "tvdb-12"), .tvdb(12))
        for input in ["278868", "1917", "tmdb-278868", "星际穿越", "影片 tt0133093",
                      "tvdb-0", "tvdb-123abc", "https://other.example/title/tt0133093/",
                      "https://www.imdb.com/name/tt0133093/"] {
            XCTAssertNil(ManualExternalID(query: input), input)
        }
    }

    func testManualEvidenceRetainsOriginalExternalIDsWithoutTreatingThemAsTMDB() {
        let clues = ManualMatchSource.NameClues("示例 (1998) [tvdb-2020] [imdb-tt0133093].mkv")
        let candidate = MatchInfo(kind: "movie", id: 123, title: "示例", year: "1998")
        for match in [nil, candidate] {
            let rows = clues.compared(with: match)
            XCTAssertTrue(rows.contains { $0.text == "来源 IMDb · tt0133093" && !$0.differs })
            XCTAssertTrue(rows.contains { $0.text == "来源 TVDB · tvdb-2020" && !$0.differs })
        }
        XCTAssertEqual(clues.parsed.year, 1998)
        XCTAssertNil(clues.tmdb)
    }

    func testReviewCardSeparatesUnmatchedCluesFromCandidateDifferences() {
        var group = PlanGroup(id: "g1", kind: "unmatched", tmdbId: nil, title: "示例", year: "",
            posterPath: nil, folderId: "d", folderName: "示例", folderNewName: nil, rating: nil,
            confidence: nil, note: nil, warn: "检查年份", actionIds: [], confirmReasons: [" 检查年份 ", "", "核对目录"])
        let source = ManualMatchSource.NameClues("示例 (1998) S00E03 {tv-tmdb-2020}.mkv")
        XCTAssertTrue(group.needsManualMatchReview)
        XCTAssertNil(group.reviewCandidate)
        let raw = source.compared(with: group.reviewCandidate)
        XCTAssertEqual(raw.map(\.text), ["来源年份 · 1998", "来源类型 · 剧集", "来源 TMDB · 2020", "来源集号 · S00E03"])
        XCTAssertFalse(raw.contains(where: \.differs))
        XCTAssertEqual(group.manualReviewReasons, ["检查年份", "核对目录"])
        group.kind = "movie"
        group.tmdbId = 999
        group.year = "2024"
        group.confirmRequired = true
        XCTAssertTrue(group.needsManualMatchReview)
        XCTAssertEqual(source.compared(with: group.reviewCandidate).filter(\.differs).count, 4)
        group.confirmRequired = false
        XCTAssertFalse(group.needsManualMatchReview)
        group.kind = "collection"
        XCTAssertNil(group.reviewCandidate)
    }

    func testManualEvidenceShowsNumberedFilesInNaturalOrderAndPreservesNames() {
        let files = (1...29).map {
            String(format: "%02d", $0) + ".2026.2160p.HD国语内封中字无水印[最新电影www.dyg7.com].mkv"
        }
        let source = ManualMatchSource(id: "g", folderName: "炽夏.2160p", folderPath: "/炽夏.2160p", names: files.reversed())
        let evidence = ManualMatchEvidence(source: source, kind: "unmatched")
        XCTAssertEqual(evidence.rows.map(\.label), ["剧名", "年份", "集号", "季号"])
        XCTAssertEqual(evidence.rows.map(\.origin), ["来自文件夹名", "来自文件名", "来自文件名开头", "文件名中未见"])
        XCTAssertEqual(evidence.rows.map(\.value), ["炽夏", "2026", "01–29 · 连续", nil])
        XCTAssertEqual(evidence.examples, [files[0], files[1], files[28]])
        XCTAssertEqual(evidence.names, files)
        XCTAssertTrue(evidence.notes.isEmpty)
    }

    func testManualEvidenceUsesActualSourceForShortAndSparseGroups() {
        let names = ["示例.S02E10.mkv", "示例.S02E03.mkv"]
        let source = ManualMatchSource(id: "g", folderName: "示例 (2024)", folderPath: "", names: names)
        let evidence = ManualMatchEvidence(source: source, kind: "tv")
        XCTAssertEqual(evidence.examples, [names[1], names[0]])
        XCTAssertEqual(evidence.rows[1].origin, "来自文件夹名")
        XCTAssertEqual(evidence.rows[1].value, "2024")
        XCTAssertEqual(evidence.rows[2].value, "03–10 · 不连续")
        XCTAssertEqual(evidence.rows[3].value, "第 2 季")
        XCTAssertEqual(evidence.rows[3].origin, "来自文件名")
        let film = ManualMatchSource(id: "film", folderName: "电影", folderPath: "", sampleName: "示例.2023.mkv")
        let single = ManualMatchEvidence(source: film, kind: "movie")
        XCTAssertEqual(single.examples, ["示例.2023.mkv"])
        XCTAssertEqual(single.rows.map(\.label), ["片名", "年份"])
        let empty = ManualMatchSource(id: "none", folderName: "", folderPath: "", sampleName: nil)
        XCTAssertTrue(ManualMatchEvidence(source: empty, kind: "unmatched").examples.isEmpty)
    }

    func testManualEvidenceKeepsCandidateConflictsAndRealSeason() {
        let source = ManualMatchSource(id: "a", folderName: "示例 第三季 (2024) {tv-tmdb-77}", folderPath: "",
                                       names: ["1.mkv", "10.mkv", "2.mkv"])
        let candidate = MatchInfo(kind: "tv", id: 88, title: "示例", year: "2021")
        let evidence = ManualMatchEvidence(source: source, kind: "tv", candidate: candidate)
        XCTAssertEqual(evidence.examples, ["1.mkv", "2.mkv", "10.mkv"])
        XCTAssertEqual(evidence.rows.last?.value, "第 3 季")
        XCTAssertEqual(evidence.rows.last?.origin, "来自文件夹名")
        XCTAssertTrue(evidence.notes.contains { $0.differs && $0.text.contains("来源 TMDB 77") })
        XCTAssertTrue(evidence.notes.contains { $0.differs && $0.text.contains("来源年份 2024") })
    }

    func testReviewSourceUsesOnlyRemainingOriginalNames() {
        let group = PlanGroup(id: "g1", kind: "movie", tmdbId: 2020, title: "示例", year: "1998",
            posterPath: nil, folderId: nil, folderName: "拟建目录 {tmdb-2020}", folderNewName: nil, rating: nil,
            confidence: nil, note: nil, warn: nil, actionIds: [])
        let history = makeAction(id: "past", op: "rename", fileId: "v1", oldName: "已提交.mkv")
        let move = makeAction(id: "move", op: "move", fileId: "v2", oldName: "规划名称.mkv")
        var remaining = makeAction(id: "next", op: "rename", fileId: "v3", oldName: "其他版本.mkv")
        remaining.folderPath = "/下载/原始目录"
        var plan = ScrapePlan(id: "p", accountId: "a", provider: "webdav", createdAt: Date(),
            roots: [], groups: [group], actions: [history, move, remaining], flags: [])
        plan.submittedActionIds = ["past"]
        var source = plan.manualMatchSource(for: group)
        XCTAssertEqual(source.folderPath, "/下载/原始目录")
        XCTAssertEqual(source.sampleName, "其他版本.mkv")
        XCTAssertNil(source.folder.tmdb)
        XCTAssertNil(plan.manualMatchSource(for: group, restrictedTo: ["past", "move"]).sampleName)
        plan.scanListings = ["/root": [CloudEntry(fileId: "v2", fileName: "真实来源.mkv", isDir: false)]]
        source = plan.manualMatchSource(for: group, restrictedTo: ["move"])
        XCTAssertEqual(source.sampleName, "真实来源.mkv")
        XCTAssertEqual(plan.manualMatchSource(for: group).names, ["真实来源.mkv", "其他版本.mkv"])
        XCTAssertTrue(source.folderPath.isEmpty)
    }

    func testDatabaseIdIsNotAReleaseYearAndReviewBlocksStaleSelections() {
        var g = PlanGroup(id: "g1", kind: "movie", tmdbId: 2020, title: "示例", year: "1998",
            posterPath: nil, folderId: "dir", folderName: "示例 {movie-tmdb-2020}", folderNewName: nil,
            rating: nil, confidence: nil, note: nil, warn: nil, actionIds: ["a1"])
        XCTAssertTrue(ManualConfirmation.evaluateGroup(g, actions: []).isEmpty)
        g.folderName = "示例 (2024) {movie-tmdb-2020}"
        let a = makeAction(id: "a1", op: "rename")
        var plan = ScrapePlan(id: "p", accountId: "a", provider: "webdav", createdAt: Date(),
            roots: [], groups: [g], actions: [a], flags: [])
        plan = ManualConfirmation.applyGate(to: plan)
        XCTAssertTrue(plan.groups[0].needsManualMatchReview)
        XCTAssertEqual(plan.groups[0].manualReviewReasons.count, 1)
        plan.actions[0].selected = true
        XCTAssertTrue(ExecutionEngine.executableActionIds(plan: plan).isEmpty)
        XCTAssertTrue(ExecutionEngine.executableActionIds(plan: plan, requested: ["a1"]).isEmpty)
        plan.groups[0].confirmRequired = false
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: plan), ["a1"])
    }

    func testManualConfirmationGateBlocksYearAndTmdbContradictions() {
        let g = PlanGroup(id: "g1", kind: "movie", tmdbId: 999, title: "盗梦空间", year: "2010", posterPath: nil, folderId: "/d", folderName: "Inception (2022) {tmdb-123}", folderNewName: nil, rating: nil, confidence: "中", note: nil, warn: nil, actionIds: ["a1"])
        let a = makeAction(id: "a1", op: "rename", groupId: "g1", fileId: "/d/a.mkv", oldName: "Inception.mkv", newName: "盗梦空间 (2010).mkv", selected: true)
        let plan = ScrapePlan(id: "p", accountId: "a", provider: "123", createdAt: Date(), roots: [], groups: [g], actions: [a], flags: [])

        let gated = ManualConfirmation.applyGate(to: plan, standardSpec: true)
        XCTAssertTrue(gated.groups[0].confirmRequired)
        XCTAssertGreaterThanOrEqual(gated.groups[0].confirmReasons.count, 2)
        XCTAssertFalse(gated.actions[0].selected) // 自动取消勾选阻止写入
    }

    func testPreviewTwoRowFilterAndSectionGrouping() {
        let g1 = PlanGroup(id: "g1", kind: "movie", tmdbId: 1, title: "流浪地球", year: "2019", posterPath: nil, folderId: "/r/m1", folderName: "m1", folderNewName: nil, rating: nil, confidence: "高", note: nil, warn: nil, actionIds: ["a1"], sourceRootId: "/r")
        let g2 = PlanGroup(id: "g2", kind: "unmatched", tmdbId: nil, title: "神秘视频", year: "", posterPath: nil, folderId: "/r/u1", folderName: "u1", folderNewName: nil, rating: nil, confidence: nil, note: nil, warn: nil, actionIds: ["a2"], sourceRootId: "/r")
        let a1 = makeAction(id: "a1", op: "rename", groupId: "g1", selected: true)
        let a2 = makeAction(id: "a2", op: "unmatched", groupId: "g2", selected: false)
        let plan = ScrapePlan(id: "p", accountId: "a", provider: "webdav", createdAt: Date(), roots: [PlanRoot(folderId: "/r", name: "电影库")], groups: [g1, g2], actions: [a1, a2], flags: [])

        let summaryAll = PreviewTwoRowFilter.aggregate(plan: plan, state: PreviewTwoRowFilter.State())
        XCTAssertEqual(summaryAll.statusCount(.all), 2)
        XCTAssertEqual(summaryAll.statusCount(.matched), 1)
        XCTAssertEqual(summaryAll.statusCount(.unmatched), 1)
        XCTAssertEqual(summaryAll.opCount("rename").label, "1/1")

        let stUnmatched = PreviewTwoRowFilter.selectStatus(PreviewTwoRowFilter.State(status: .all, op: "rename"), .unmatched)
        XCTAssertNil(stUnmatched.op) // 未匹配状态自动清除操作筛选
        let sections = PreviewSectionGrouping.sections(plan: plan, groups: [g1, g2], bySource: false)
        XCTAssertEqual(sections.map(\.title), ["电影", "待手动确认"])
    }

    func testMixedEpisodeFormatsRequireExactlyOneCompleteSeason() {
        func files(_ range: ClosedRange<Int>, _ ext: String, tag: String = "HDR.60fps") -> [PlanAction] {
            range.map { n in
                makeAction(id: "\(tag)-\(ext)-\(n)", op: "rename", oldName: "Show.S01E\(n).2160p.\(tag).AAC.\(ext)", season: 1, episode: n)
            }
        }
        func versions(_ files: [PlanAction], expected: ClosedRange<Int>? = 1...40) -> [PreviewVersions.Version] {
            PreviewVersions.episodeVersions(for: files, releaseDirName: "Show", expectedEpisodes: expected) { String($0.episode!) }
        }
        let complete = files(1...20, "mkv") + files(21...40, "mp4")
        XCTAssertTrue(versions(complete).isEmpty)
        XCTAssertTrue(versions(files(1...20, "mkv", tag: "SDR.60fps") + files(21...40, "mp4", tag: "60fps")).isEmpty)
        let gap = files(1...20, "mkv") + files(22...40, "mp4")
        XCTAssertEqual(versions(gap).count, 2)
        XCTAssertEqual(versions(files(1...20, "mkv") + files(21...39, "mp4")).count, 2)
        XCTAssertEqual(versions(complete, expected: nil).count, 2)
        XCTAssertEqual(versions(files(2...21, "mkv") + files(22...41, "mp4")).count, 2)
        let excess = files(1...40, "mkv") + files(1...20, "mp4")
        let split = versions(excess)
        XCTAssertEqual(split.map(\.partCount), [40, 20])
        XCTAssertEqual(Set(split.map(\.id)).count, 2)
        XCTAssertEqual(split.flatMap(\.items).count, 60)
        XCTAssertEqual(split.map(\.id), versions(Array(excess.reversed())).map(\.id))
        XCTAssertTrue(split[0].menuTitle(isEpisode: true).contains("MKV"))
        XCTAssertTrue(split[1].menuTitle(isEpisode: true).contains("MP4"))
        XCTAssertFalse(split[0].compactLabel.contains("MKV"))
        let overlap = files(1...20, "mkv") + files(20...39, "mp4")
        XCTAssertEqual(versions(overlap).count, 2)
        let comparison = versions(complete + files(1...10, "mkv", tag: "DV.24fps"))
        XCTAssertEqual(comparison.map(\.partCount), [40, 10])
        XCTAssertEqual(comparison.map(\.compactLabel), ["HDR · 60fps", "DV · 24fps"])
        XCTAssertTrue(comparison[0].menuTitle(isEpisode: true).contains("MKV / MP4"))
    }

    func testMultiEpisodeFilesContributeEveryCoveredEpisode() {
        let first = makeAction(id: "a", op: "rename", oldName: "Show.S01E01-E02.HDR.mkv", season: 1, episode: 1)
        let last = makeAction(id: "b", op: "rename", oldName: "Show.S01E03.HDR.mp4", season: 1, episode: 3)
        let duplicate = makeAction(id: "c", op: "rename", oldName: "Show.S01E02.HDR.mp4", season: 1, episode: 2)
        func versions(_ items: [PlanAction]) -> [PreviewVersions.Version] {
            PreviewVersions.episodeVersions(for: items, releaseDirName: "Show", expectedEpisodes: 1...3) { String($0.episode!) }
        }
        XCTAssertTrue(versions([first, last]).isEmpty)
        XCTAssertEqual(versions([first, last, duplicate]).map(\.partCount), [2, 2])
    }

    func testEpisodeVersionPreviewRetainsUnidentifiedCopiesAndSourceCohorts() {
        let first = makeAction(id: "a1", op: "rename", groupId: "g1", fileId: "file-a1", parentId: "A",
                               oldName: "Show.S01E01.mkv", season: 1, episode: 1)
        let second = makeAction(id: "b1", op: "rename", groupId: "g1", fileId: "file-b1", parentId: "B",
                                oldName: "Show.S01E01.mkv", season: 1, episode: 1)
        let duplicate = makeAction(id: "a2", op: "rename", groupId: "g1", fileId: "file-a2", parentId: "A",
                                   oldName: "Show.S01E01.mkv", season: 1, episode: 1)
        let sparse = makeAction(id: "b3", op: "rename", groupId: "g1", fileId: "file-b3", parentId: "B",
                                oldName: "Show.S01E03.mkv", season: 1, episode: 3)
        let files = [first, second, duplicate, sparse]
        let versions = PreviewVersions.episodeVersions(for: files, releaseDirName: "Show") {
            String($0.episode ?? 0)
        }
        let reversed = PreviewVersions.episodeVersions(for: Array(files.reversed()), releaseDirName: "Show") {
            String($0.episode ?? 0)
        }

        XCTAssertEqual(versions.count, 3)
        XCTAssertEqual(Set(versions.map(\.compactLabel)), ["副本 1", "副本 2", "副本 3"])
        XCTAssertEqual(versions.flatMap(\.items).map(\.id).sorted(), files.map(\.id).sorted())
        XCTAssertEqual(versions.first { $0.items.contains { $0.id == second.id } }?.items.map(\.id), [second.id, sparse.id])
        XCTAssertEqual(versions.map(\.id), reversed.map(\.id))
    }

    func testPreviewVersionButtonsShowOnlyTheAttributesNeededToTellVersionsApart() {
        func compactLabels(_ names: [String], directory: String = "Show") -> Set<String> {
            let files = names.enumerated().map { index, tag in
                makeAction(id: "v\(index)", op: "rename", oldName: "Show.S01E01.\(tag).mkv", episode: 1)
            }
            return Set(PreviewVersions.episodeVersions(for: files, releaseDirName: directory) { _ in "1" }.map(\.compactLabel))
        }

        XCTAssertEqual(compactLabels(["1080p.HDR", "2140P.HDR"]), ["1080p", "2140p"])
        XCTAssertEqual(compactLabels(["2160p.HDR", "2160p.DV", "2160p.SDR"]), ["HDR", "DV", "SDR"])
        XCTAssertEqual(compactLabels(["2160p.HDR.60fps.AAC", "2160p.60fps.AAC"]), ["HDR", "SDR"])
        XCTAssertEqual(compactLabels(["1080p.DV", "2160p.HDR", "1080p.SDR"]), ["DV", "HDR", "SDR"])
        XCTAssertEqual(compactLabels(["1080p.HDR.60fps.AAC", "1080p.HDR.60fps.FLAC"]), ["AAC", "FLAC"])
        XCTAssertEqual(compactLabels(["1080p.HDR.60fps.AAC", "2160p.HDR.60fps.FLAC"]), ["1080p", "2160p"])
        XCTAssertEqual(compactLabels(["2160p.HDR.60fps", "1080p.DV.24fps"]), ["HDR · 60fps", "DV · 24fps"])
        XCTAssertEqual(compactLabels(["1080p.TrueHD.7.1", "1080p.DDP.5.1"]), ["TrueHD 7.1", "DDP5.1"])
        XCTAssertEqual(compactLabels(["1080p.BluRay", "1080p.WEB-DL"]), ["BluRay", "WEB-DL"])
        XCTAssertEqual(compactLabels(["2160p.HDR", "2160p"]), ["HDR", "SDR"])

    }

    func testMoviePreviewDistinguishesDiscAndFileFormatsWithoutMergingOtherWorksOrSplittingParts() {
        func movie(_ id: String, tmdbId: Int) -> PlanGroup {
            PlanGroup(id: id, kind: "movie", tmdbId: tmdbId, title: "Film", year: "2025", posterPath: nil,
                      folderId: id, folderName: "Film.2160p.BluRay", folderNewName: nil,
                      rating: nil, confidence: nil, note: nil, warn: nil, actionIds: [])
        }
        let disc = movie("disc", tmdbId: 100)
        let iso = movie("iso", tmdbId: 100)
        let mkv = movie("mkv", tmdbId: 100)
        let split = movie("split", tmdbId: 101)
        let mixed = movie("mixed", tmdbId: 102)
        let actions = [
            makeAction(id: "movieMP4", op: "rename", groupId: mixed.id, oldName: "Film.2160p.AAC.mp4"),
            makeAction(id: "movieMKV", op: "rename", groupId: mixed.id, oldName: "Film.2160p.AAC.mkv"),
            makeAction(id: "image", op: "rename", groupId: iso.id, oldName: "Film.2160p.BluRay.ISO"),
            makeAction(id: "remux", op: "rename", groupId: mkv.id, oldName: "Film.2160p.BluRay.REMUX.mkv"),
            makeAction(id: "part1", op: "rename", groupId: split.id, oldName: "Film.2160p.Disc1.mkv"),
            makeAction(id: "part2", op: "rename", groupId: split.id, oldName: "Film.2160p.Disc2.mkv"),
        ]
        var plan = ScrapePlan(id: "movies", accountId: "a", provider: "webdav", createdAt: Date(), roots: [],
                             groups: [disc, iso, mkv, split, mixed], actions: actions, flags: [])
        plan.scanListings = [disc.id: [CloudEntry(fileId: "disc/BDMV", fileName: "BDMV", isDir: true)]]
        let previews = PreviewVersions.moviePreviews(plan: plan, actionsByGroup: Dictionary(grouping: actions, by: \.groupId))

        XCTAssertEqual(Set(previews[mixed.id]?.versions.map(\.compactLabel) ?? []), ["MKV", "MP4"])
        XCTAssertEqual(Set(previews[disc.id]?.versions.map(\.compactLabel) ?? []), ["BDMV", "ISO", "MKV"])
        XCTAssertEqual(Set(previews[mkv.id]?.versions.flatMap(\.items).map(\.groupId) ?? []), [disc.id, iso.id, mkv.id])
        XCTAssertEqual(previews[disc.id]?.files.first?.isBdmvDirectory, true)
        XCTAssertEqual(previews[split.id]?.files.map(\.id), ["part1", "part2"])
        XCTAssertTrue(previews[split.id]?.versions.isEmpty == true)
    }

    func testEpisodeRowsKeepEveryFileOfTheSameEpisodeTogether() {
        let actions = [
            makeAction(id: "move1", op: "move", fileId: "f1", season: 1, episode: 1),
            makeAction(id: "single", op: "rename", fileId: "f2", season: 1, episode: 2),
            makeAction(id: "otherVersion", op: "rename", fileId: "f3", season: 1, episode: 1, selected: false),
            makeAction(id: "rename1", op: "rename", fileId: "f1", season: 1, episode: 1)
        ]
        let rows = PreviewVersions.rowsByEpisode(PreviewVersions.videoActions(actions)) {
            String(format: "S%02dE%02d", $0.season!, $0.episode!)
        }
        XCTAssertEqual(rows.map(\.id), ["S01E01", "S01E02"])
        XCTAssertEqual(rows.map { $0.files.map(\.id) }, [["rename1", "otherVersion"], ["single"]])
        XCTAssertFalse(rows[0].files[1].selected)
    }

    func testEpisodeRowsUseTheSameSeasonLabelsAsTheVersionSelector() {
        let files = [
            makeAction(id: "h1", op: "rename", oldName: "Show.S01E01.2160p.HDR.mkv", newName: "E01.mkv", episode: 1),
            makeAction(id: "s1", op: "rename", oldName: "Show.S01E01.2160p.mkv", newName: "E01.mkv", episode: 1),
            makeAction(id: "h2", op: "rename", oldName: "Show.S01E02.2160p.HDR.mkv", newName: "E02.mkv", episode: 2)
        ]
        let versions = PreviewVersions.episodeVersions(for: files, releaseDirName: "Show", expectedEpisodes: 1...2) {
            String($0.episode!)
        }
        XCTAssertEqual(PreviewVersions.compactLabelsByActionID(in: versions), ["h1": "HDR", "s1": "SDR", "h2": "HDR"])
    }

    func testMovieButtonLeadsWithDiscFormatEvenWhenResolutionWouldIdentifyIt() {
        let group = PlanGroup(id: "film", kind: "movie", tmdbId: 500, title: "Film", year: "2025", posterPath: nil,
                              folderId: "root", folderName: "Film", folderNewName: nil, rating: nil,
                              confidence: nil, note: nil, warn: nil, actionIds: [])
        let actions = ["Film.1080p.iso", "Film.2160p.ISO", "Film.720p.mkv"].enumerated().map { index, name in
            makeAction(id: "file-\(index)", op: "rename", groupId: group.id, oldName: name)
        }
        var plan = ScrapePlan(id: "discs", accountId: "a", provider: "webdav", createdAt: Date(),
                              roots: [], groups: [group], actions: actions, flags: [])
        plan.scanListings = ["root": [CloudEntry(fileId: "disc", fileName: "BDMV", isDir: true)]]
        let versions = PreviewVersions.moviePreviews(plan: plan, actionsByGroup: [group.id: actions])[group.id]?.versions ?? []
        XCTAssertEqual(Set(versions.map(\.compactLabel)), ["BDMV", "ISO · 1080p", "ISO · 2160p", "720p"])
    }

    func testConflictLocationsDistinguishIdenticalSeasonFoldersAndResolvePlannedDestinations() {
        let first = makeAction(id: "a", op: "rename", fileId: "101", parentId: "10", newName: "Season 01", kind: "folder")
        let other = makeAction(id: "b", op: "move", fileId: "201", parentId: "20", newName: "Season 01",
                               destParentId: "10", kind: "folder")
        let mkdir = makeAction(id: "mk", op: "mkdir", parentId: "10", newName: "Season 02", kind: "folder")
        let poster = makeAction(id: "poster", op: "artwork", parentId: nil, newName: "poster.jpg", destRef: "mk")
        var plan = ScrapePlan(id: "conflict", accountId: "a", provider: "123", createdAt: Date(),
                              roots: [PlanRoot(folderId: "1", name: "/剧集")], groups: [], actions: [first, other, mkdir, poster], flags: [])
        plan.scanListings = [
            "1": [CloudEntry(fileId: "10", fileName: "版本 A", isDir: true), CloudEntry(fileId: "20", fileName: "版本 B", isDir: true)],
            "10": [CloudEntry(fileId: "101", fileName: "Season 1", isDir: true)],
            "20": [CloudEntry(fileId: "201", fileName: "Season 1", isDir: true)]
        ]
        let locations = ConflictLocations(plan: plan)
        XCTAssertEqual(locations.source(first).name, "Season 1")
        XCTAssertEqual(locations.source(other).name, "Season 1")
        XCTAssertTrue(locations.source(other).isFolder)
        XCTAssertEqual(locations.source(first).parent, "/剧集/版本 A")
        XCTAssertEqual(locations.source(other).parent, "/剧集/版本 B")
        XCTAssertEqual(locations.destination(other), "/剧集/版本 A")
        XCTAssertEqual(locations.destination(poster), "/剧集/版本 A/Season 02")

        plan.scanListings = nil
        let legacy = ConflictLocations(plan: plan)
        XCTAssertNil(legacy.source(other).parent)
        XCTAssertNil(legacy.destination(other))
    }

    func testConflictDetectorStillReportsAnOccupiedStandardName() throws {
        let name = "Show - S01E01.mkv"
        let existing = makeAction(id: "existing", op: "skip", fileId: "episode", oldName: name, newName: name)
        let disabled = makeAction(id: "disabled", op: "rename", fileId: "disabled-file", newName: name, enabled: false)
        let deletion = makeAction(id: "delete", op: "delete", fileId: "deleted-file", newName: name)
        XCTAssertTrue(ConflictDetector.detect(in: [existing, disabled, deletion]).isEmpty)

        let incoming = makeAction(id: "incoming", op: "move", fileId: "other-episode", parentId: "/other",
            newName: name.uppercased(), destParentId: "/root")
        let conflicts = ConflictDetector.detect(in: [existing, disabled, deletion, incoming])
        XCTAssertEqual(conflicts.count, 1)
        let conflict = try XCTUnwrap(conflicts.first)
        XCTAssertEqual(conflict.parentId, "/root")
        XCTAssertEqual(Set(conflict.actionIds), ["existing", "incoming"])
    }

    func testConflictDetectorAllowsEpisodeNfoAfterItsCompanionMove() throws {
        let name = "Show - S01E01.nfo"
        let companion = makeAction(id: "companion-move", op: "move", fileId: "existing-nfo",
            oldName: name, newName: name, destRef: "season", kind: "companion", season: 1, episode: 1)
        let scrape = makeAction(id: "scrape", op: "artwork", parentId: nil, oldName: "", newName: name,
            destRef: "season", kind: "episode_nfo", season: 1, episode: 1)
        XCTAssertTrue(ConflictDetector.detect(in: [companion, scrape]).isEmpty)

        let competing = makeAction(id: "other-move", op: "move", fileId: "other-nfo", parentId: "/other",
            oldName: name, newName: name, destRef: "season", kind: "companion", season: 1, episode: 1)
        let conflicts = ConflictDetector.detect(in: [companion, scrape, competing])
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(Set(try XCTUnwrap(conflicts.first).actionIds), ["companion-move", "other-move"])
    }

    func testExistingArtworkCompanionSharesOnlyItsOwnWorkTarget() {
        let assets = [("poster.jpg", "image"), ("fanart.jpg", "image"), ("backdrop.jpg", "image"),
                      ("clearlogo.png", "clearlogo"), ("movie.nfo", "movie_nfo"), ("tvshow.nfo", "tvshow_nfo"),
                      ("season02-poster.jpg", "image"), ("season.nfo", "season_nfo")]
        for (name, kind) in assets {
            let season = name.hasPrefix("season") ? 2 : nil
            let existing = makeAction(id: "existing", op: "skip", fileId: "file-a", oldName: name, newName: name, kind: "companion", season: season)
            let writer = makeAction(id: "writer", op: "artwork", newName: name, kind: kind, season: season)
            let foreign = makeAction(id: "other-work", op: "artwork", groupId: "g2", newName: name, kind: kind, season: season)
            let incoming = makeAction(id: "incoming", op: "move", fileId: "file-b", parentId: "elsewhere", oldName: name,
                                      newName: name, destParentId: "/root", kind: "companion", season: season)
            let elsewhere = makeAction(id: "elsewhere", op: "artwork", parentId: "another-folder", newName: name, kind: kind, season: season)
            XCTAssertTrue(ConflictDetector.detect(in: [existing, writer, elsewhere]).isEmpty, name)
            XCTAssertEqual(ConflictDetector.detect(in: [existing, foreign]).count, 1, name)
            let clash = ConflictDetector.detect(in: [incoming, writer, existing])
            XCTAssertEqual(Set(clash.first?.actionIds ?? []), Set(["existing", "incoming"]), name)
            let second = makeAction(id: "second", op: "skip", fileId: "file-b", oldName: name, newName: name, kind: "companion", season: season)
            XCTAssertEqual(Set(ConflictDetector.detect(in: [existing, second, writer]).first?.actionIds ?? []), Set(["existing", "second"]), name)
        }
    }

    func testLibraryDestinationTargetsAndEpisodeAssets() throws {
        XCTAssertTrue(LibraryTargets.overlap([
            LibraryTarget(accountId: "a", folderId: "/Movies", path: "/Movies"),
            LibraryTarget(accountId: "a", folderId: "/Movies/Action", path: "/Movies/Action"),
        ]))
        XCTAssertFalse(LibraryTargets.overlap([
            LibraryTarget(accountId: "a", folderId: "/Movies", path: "/Movies"),
            LibraryTarget(accountId: "a", folderId: "/TV", path: "/TV"),
        ]))

        let g = PlanGroup(id: "g1", kind: "tv", tmdbId: 1399, title: "权力的游戏", year: "2011", posterPath: nil, folderId: "/Inbox/GOT", folderName: "GOT", folderNewName: "权力的游戏 (2011) {tmdb-1399}", rating: nil, confidence: "高", note: nil, warn: nil, actionIds: ["f1"])
        let f1 = makeAction(id: "f1", op: "rename", groupId: "g1", fileId: "/Inbox/GOT/E01.mkv", parentId: "/Inbox/GOT", oldName: "E01.mkv", newName: "权力的游戏 - S01E01 {tmdb-1399}.mkv", season: 1, episode: 1)
        let plan = ScrapePlan(id: "p", accountId: "a", provider: "webdav", createdAt: Date(), roots: [], groups: [g], actions: [f1], flags: [])

        let moved = try LibraryDestination.set(plan: plan, groupId: "g1", targetId: "/Library/TV", targetPath: "/Library/TV")
        XCTAssertTrue(moved.actions.contains(where: { $0.kind == LibraryDestination.kind && $0.destParentId == "/Library/TV" }))

        let withAssets = try EpisodeAssets.configure(plan: moved, groupId: "g1", nfo: true, thumbnails: true)
        XCTAssertTrue(withAssets.actions.contains(where: { $0.kind == "episode_nfo" }))
        XCTAssertTrue(withAssets.actions.contains(where: { $0.newName.hasSuffix("-thumb.jpg") }))
    }

    private func episodeAssetPlan(actions: [PlanAction]) -> ScrapePlan {
        let group = PlanGroup(id: "g1", kind: "tv", tmdbId: 1399, title: "Show", year: "2020", posterPath: nil,
            folderId: "/show", folderName: "Show", folderNewName: nil, rating: nil, confidence: "高", note: nil, warn: nil,
            actionIds: actions.map(\.id))
        return ScrapePlan(id: "episode-plan", accountId: "a", provider: "webdav", createdAt: Date(), roots: [], groups: [group], actions: actions, flags: [])
    }

    func testFilmScrapingSwitchPreservesNamesAndMovesAndKeepsSeasonPosterIndependent() throws {
        let file = makeAction(id: "file", op: "rename", fileId: "/show/01.mkv", parentId: "/show",
            oldName: "01.mkv", newName: "人工命名.S01E01.mkv", season: 1, episode: 1)
        let move = makeAction(id: "archive", op: "move", fileId: "/show", destParentId: "/library", kind: "folder")
        let poster = makeAction(id: "poster", op: "artwork", oldName: "", newName: "poster.jpg", kind: "image", selected: false, enabled: false)
        let seasonPoster = makeAction(id: "season-poster", op: "artwork", oldName: "", newName: "season01-poster.jpg",
            kind: "image", season: 1, selected: false, enabled: false)
        var plan = episodeAssetPlan(actions: [file, move, poster, seasonPoster])
        var defaults = DefaultPolicies()
        defaults.scrapeEnabled = false
        defaults.episodeNfo = false
        defaults.episodeThumb = false
        defaults.seasonPoster = true
        let baseline = PlanPolicySnapshot(defaults: defaults, nfoFields: NfoFieldSelection())
        plan.policySnapshot = baseline
        let work = PolicyOverride(scrapeEnabled: true, tvAssets: MediaPolicyOverride(poster: false))
        let enabled = plan.editingFilmPolicy(groupId: "g1", override: work, fallback: baseline)
        XCTAssertEqual(enabled.actions.first { $0.id == file.id }, file)
        XCTAssertEqual(enabled.actions.first { $0.id == move.id }, move)
        XCTAssertEqual(enabled.actions.first { $0.id == poster.id }?.enabled, false)
        XCTAssertEqual(enabled.actions.first { $0.id == seasonPoster.id }?.enabled, true)
        XCTAssertEqual(enabled.actions.first { $0.id == seasonPoster.id }?.selected, true)

        let restored = enabled.editingFilmPolicy(groupId: "g1", override: nil, fallback: baseline)
        XCTAssertNil(restored.groups.first?.policyOverride)
        XCTAssertEqual(restored.actions.first { $0.id == file.id }, file)
        XCTAssertEqual(restored.actions.first { $0.id == move.id }, move)
        XCTAssertTrue(restored.actions.filter { $0.op == "artwork" }.allSatisfy { !$0.enabled && !$0.selected })
    }

    func testBatchMissingOnlyKeepsUnrelatedOverridesAndCanSkipExplicitConflicts() throws {
        let first = makeAction(id: "rename-a", op: "rename", fileId: "/show/a.mkv")
        let second = makeAction(id: "rename-b", op: "rename", groupId: "g2", fileId: "/show2/b.mkv")
        let unchecked = makeAction(id: "rename-c", op: "rename", groupId: "g3", fileId: "/show3/c.mkv", selected: false)
        var poster = makeAction(id: "poster", op: "artwork", newName: "poster.jpg", kind: "image")
        poster.replaceExisting = true
        var historical = makeAction(id: "old-nfo", op: "artwork", newName: "tvshow.nfo", kind: "tvshow_nfo")
        historical.replaceExisting = true
        let uncheckedPoster = makeAction(id: "unchecked-poster", op: "artwork", newName: "fanart.jpg", kind: "image", selected: false)
        var plan = episodeAssetPlan(actions: [first, second, unchecked, poster, historical, uncheckedPoster])
        plan.submittedActionIds = [historical.id]
        plan.groups[0].episodeGroupId = "special-order"
        plan.groups[0].policyOverride = PolicyOverride(imageQuality: .compact, seasonPoster: false, tvAssets: MediaPolicyOverride(fanart: true))
        for (id, action) in [("g2", second), ("g3", unchecked)] {
            plan.groups.append(PlanGroup(id: id, kind: "movie", tmdbId: 100, title: id, year: "", posterPath: nil,
                folderId: action.fileId, folderName: id, folderNewName: nil, rating: nil, confidence: "高", note: nil, warn: nil,
                actionIds: [action.id], policyOverride: PolicyOverride(fullScrape: true)))
        }
        let snapshot = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: NfoFieldSelection())
        plan.policySnapshot = snapshot
        plan.taskPolicy = PolicyOverride(fullScrape: true)
        let edit = BatchScrapeEdit(plan: plan, mode: .missingOnly, fallback: snapshot)
        XCTAssertEqual(edit.changes.map(\.id), ["g1", "g2"])
        XCTAssertEqual(edit.conflicts.map(\.id), ["g2"])

        let kept = try XCTUnwrap(edit.applying(includingConflicts: false))
        XCTAssertNil(kept.taskPolicy)
        XCTAssertEqual(kept.policySnapshot?.defaults.fullScrape, true)
        XCTAssertEqual(kept.groups[0].policyOverride?.fullScrape, false)
        XCTAssertEqual(kept.groups[0].policyOverride?.seasonPoster, false)
        XCTAssertEqual(kept.groups[0].policyOverride?.imageQuality, .compact)
        XCTAssertEqual(kept.groups[0].episodeGroupId, "special-order")
        XCTAssertEqual(kept.groups[1], plan.groups[1])
        XCTAssertEqual(kept.groups[2], plan.groups[2])
        XCTAssertEqual(kept.actions.first { $0.id == historical.id }, historical)
        XCTAssertEqual(kept.actions.first { $0.id == poster.id }?.replaceExisting, false)
        XCTAssertEqual(kept.actions.first { $0.id == uncheckedPoster.id }?.selected, false)
        let changedAll = try XCTUnwrap(edit.applying(includingConflicts: true))
        XCTAssertEqual(changedAll.groups[1].policyOverride?.fullScrape, false)
        XCTAssertNil(FilmOverride(changedAll.groups[1].policyOverride).legacyOverride)
        XCTAssertEqual(changedAll.groups[2], plan.groups[2])
    }

    func testBatchDisableReportsSelectedArtworkAndKeepsOrganizationActions() throws {
        let move = makeAction(id: "archive", op: "move", fileId: "/show", destParentId: "/library", kind: "folder")
        let poster = makeAction(id: "poster", op: "artwork", newName: "poster.jpg", kind: "image")
        var plan = episodeAssetPlan(actions: [move, poster])
        plan.groups[0].policyOverride = PolicyOverride(fullScrape: true, seasonPoster: false)
        let snapshot = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: NfoFieldSelection())
        let edit = BatchScrapeEdit(plan: plan, mode: .disabled, fallback: snapshot)
        XCTAssertEqual(edit.conflicts.first?.conflicts, ["取消 1 项已勾选素材"])
        XCTAssertNil(edit.applying(includingConflicts: false))
        let edited = try XCTUnwrap(edit.applying(includingConflicts: true))
        XCTAssertEqual(edited.actions.first { $0.id == move.id }, move)
        XCTAssertEqual(edited.actions.first { $0.id == poster.id }?.enabled, false)
        XCTAssertEqual(edited.actions.first { $0.id == poster.id }?.selected, false)
        XCTAssertEqual(edited.groups[0].policyOverride?.fullScrape, true)
        XCTAssertEqual(edited.groups[0].policyOverride?.seasonPoster, false)
        XCTAssertTrue(BatchScrapeEdit(plan: edited, mode: .disabled, fallback: snapshot).changes.isEmpty)
    }

    func testFilmScrapeModeRestoresExistingArtworkAndExplicitSelection() throws {
        let file = makeAction(id: "file", op: "rename", fileId: "/show/video.mkv")
        let season = CloudEntry(fileId: "s1", fileName: "Season 01", isDir: true)
        var actions = [file]
        ScannerMovieLooseAndArtwork.planTvArtwork(folderId: "/show", folderName: "Show",
            show: MatchInfo(kind: "tv", id: 1399, title: "Show"), gid: "g1", fullScrape: false,
            actions: &actions, items: [season, CloudEntry(fileId: "cover", fileName: "folder.jpg", isDir: false)],
            seasonItems: ["s1": [CloudEntry(fileId: "poster", fileName: "poster.png", isDir: false)]])
        var plan = episodeAssetPlan(actions: actions)
        let snapshot = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: NfoFieldSelection())
        plan.policySnapshot = snapshot
        let existing = actions.filter { $0.artworkScanState?.alreadyPresent == true }
        XCTAssertEqual(Set(existing.map(\.newName)), ["poster.jpg", "season01-poster.jpg"])
        XCTAssertTrue(existing.allSatisfy { !$0.enabled && !$0.selected })
        var edit = FilmOverride()
        var desired = snapshot.defaults
        desired.fullScrape = true
        edit.updateAssets(desired, baseline: snapshot.defaults, isTv: true)
        var full = plan.editingFilmPolicy(groupId: "g1", override: edit.policy, fallback: snapshot)
        for original in existing {
            let target = try XCTUnwrap(full.actions.first { $0.id == original.id })
            XCTAssertTrue(target.selected && target.enabled && target.replaceExisting)
        }
        let index = try XCTUnwrap(full.actions.firstIndex { $0.newName == "season01-poster.jpg" })
        full.actions[index].selected = false
        let missing = full.editingFilmPolicy(groupId: "g1", override: nil, fallback: snapshot)
        XCTAssertTrue(missing.actions.filter { $0.artworkScanState?.alreadyPresent == true }.allSatisfy { !$0.selected && !$0.enabled })
        let decoded = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(missing))
        let again = decoded.editingFilmPolicy(groupId: "g1", override: edit.policy, fallback: snapshot)
        XCTAssertEqual(again.actions.first { $0.newName == "season01-poster.jpg" }?.selected, false)
        XCTAssertEqual(again.actions.first { $0.newName == "poster.jpg" }?.selected, true)
        XCTAssertEqual(again.actions.first { $0.id == file.id }, file)
    }

    func testMovieArtworkInventoryIncludesExistingAlternateNames() {
        let video = CloudEntry(fileId: "movie", fileName: "Example.mkv", isDir: false)
        var actions: [PlanAction] = []
        ScannerMovieLooseAndArtwork.planMovieArtwork(folderId: "dir", tmdbId: 12, posterPath: nil, gid: "g1",
            actions: &actions, items: [video, CloudEntry(fileId: "poster", fileName: "cover.webp", isDir: false),
                CloudEntry(fileId: "nfo", fileName: "Example.nfo", isDir: false)])
        XCTAssertEqual(Set(actions.filter { !$0.selected && $0.artworkScanState?.alreadyPresent == true }.map(\.newName)), ["poster.jpg", "movie.nfo"])
        XCTAssertEqual(Set(actions.filter(\.selected).map(\.newName)), ["fanart.jpg", "clearlogo.png"])
    }

    func testSeriesGroupingPreservesDifferentWorkOverrides() {
        var plan = episodeAssetPlan(actions: [])
        plan.groups[0].policyOverride = PolicyOverride(imageQuality: .compact)
        plan.groups.append(PlanGroup(id: "g2", kind: "tv", tmdbId: 1399, title: "Show", year: "2020",
            posterPath: nil, folderId: "/show2", folderName: "Show 2", folderNewName: nil, rating: nil,
            confidence: nil, note: nil, warn: nil, actionIds: []))
        let result = SeriesMerger.mergeIfEnabled(plan, enabled: true, appendTag: false)
        XCTAssertEqual(result.groups, plan.groups)
        XCTAssertTrue(result.actions.isEmpty)
    }

    func testBatchEpisodeAssetsMatchIndividualPlansAfterChangingDirectoryPolicy() throws {
        let first = makeAction(id: "one", op: "rename", fileId: "video1", parentId: "p1",
                               oldName: "S01E01.mkv", newName: "A.mkv", season: 1, episode: 1)
        let second = makeAction(id: "two", op: "rename", groupId: "g2", fileId: "video2", parentId: "p2",
                                oldName: "S01E01.mkv", newName: "B.mkv", season: 1, episode: 1)
        let directory = makeAction(id: "season", op: "mkdir", parentId: "p1", newName: "Season 01", kind: "folder", season: 1)
        let move = makeAction(id: "move", op: "move", fileId: first.fileId, parentId: "p1", newName: first.newName,
                              destRef: directory.id, season: 1, episode: 1)
        var plan = episodeAssetPlan(actions: [first, directory, move])
        plan.actions.insert(second, at: 1)
        plan.groups.append(PlanGroup(id: "g2", kind: "tv", tmdbId: 2, title: "Other", year: "2023",
                                     posterPath: nil, folderId: "p2", folderName: "Other", folderNewName: nil,
                                     rating: nil, confidence: nil, note: nil, warn: nil, actionIds: ["two"]))
        var policy = DefaultPolicies()
        policy.episodeNfo = true
        policy.episodeThumb = true
        for organize in [true, false, true] {
            policy.seasonFolders = organize
            plan = PolicyResolver.applyOverrides(to: plan, global: policy)
            let asset = try XCTUnwrap(plan.actions.first { $0.groupId == "g1" && $0.kind == "episode_nfo" })
            XCTAssertEqual(asset.destRef, organize ? "season" : nil)
            XCTAssertEqual(asset.parentId, organize ? nil : "p1")
            XCTAssertEqual(plan.actions.first { $0.id == "move" }?.enabled, organize)
            XCTAssertEqual(plan.actions.first { $0.groupId == "g2" && $0.kind == "episode_nfo" }?.parentId, "p2")
            for thumb in [false, true] {
                var settings = policy
                settings.episodeThumb = thumb
                var individual = plan
                for group in plan.groups {
                    individual = try EpisodeAssets.configure(plan: individual, groupId: group.id, nfo: true,
                                                             thumbnails: thumb, fullScrape: policy.fullScrape)
                }
                XCTAssertEqual(EpisodeAssets.applyingPolicies(to: plan, global: settings), individual)
            }
        }
    }

    func testEpisodePolicyCreatesMissingAssetsAndTracksDisabledOrganizing() throws {
        let video = makeAction(id: "video", op: "rename", fileId: "/show/S01E01.mkv", parentId: "/show",
            oldName: "S01E01.mkv", newName: "Show.S01E01.mkv", season: 1, episode: 1)
        let mkdir = makeAction(id: "season", op: "mkdir", parentId: "/show", oldName: "", newName: "Season 01", kind: "folder", season: 1)
        let move = makeAction(id: "move", op: "move", fileId: video.fileId, parentId: "/show", oldName: video.oldName,
            newName: video.newName, destRef: mkdir.id, season: 1, episode: 1)
        var plan = episodeAssetPlan(actions: [video, mkdir, move])
        var global = DefaultPolicies(); global.episodeNfo = false; global.episodeThumb = false
        plan.taskPolicy = PolicyOverride(fullScrape: true, episodeNfo: true, downloadEpisodeThumb: true)
        let enabled = PolicyResolver.applyOverrides(to: plan, global: global)
        let assets = enabled.actions.filter { $0.op == "artwork" }
        XCTAssertEqual(assets.count, 2)
        XCTAssertTrue(assets.allSatisfy { $0.enabled && $0.selected && $0.destRef == mkdir.id && $0.parentId == nil && $0.replaceExisting })
        let finalVideo = try XCTUnwrap(enabled.actions.first { $0.id == video.id })
        XCTAssertEqual(Set(assets.map(\.newName)), [MediaParser.splitNameExt(finalVideo.newName).0 + ".nfo", MediaParser.splitNameExt(finalVideo.newName).0 + "-thumb.jpg"])
        let repeated = PolicyResolver.applyOverrides(to: enabled, global: global)
        XCTAssertEqual(repeated.actions.map(\.id), enabled.actions.map(\.id))
        XCTAssertEqual(Set(repeated.groups[0].actionIds), Set(repeated.actions.map(\.id)))

        var scrapeOnly = enabled
        scrapeOnly.taskPolicy = PolicyOverride(renameFiles: false, seasonFolders: false, episodeNfo: true, downloadEpisodeThumb: true)
        let originalLocation = PolicyResolver.applyOverrides(to: scrapeOnly, global: global)
        let sidecars = originalLocation.actions.filter { $0.op == "artwork" }
        XCTAssertEqual(sidecars.map(\.id), assets.map(\.id))
        XCTAssertTrue(sidecars.allSatisfy { $0.enabled && $0.selected && $0.destRef == nil && $0.destParentId == "/show" })
        XCTAssertEqual(Set(sidecars.map(\.newName)), ["S01E01.nfo", "S01E01-thumb.jpg"])
        XCTAssertTrue(sidecars.allSatisfy { !$0.replaceExisting })
        var disabled = originalLocation; disabled.taskPolicy = PolicyOverride(scrapeEnabled: false)
        let off = PolicyResolver.applyOverrides(to: disabled, global: global)
        XCTAssertTrue(off.actions.filter { $0.op == "artwork" }.allSatisfy { !$0.enabled && !$0.selected })
    }

    func testEpisodeAssetsPreserveSubmittedSourcesAndAllowOtherEpisodes() throws {
        let first = makeAction(id: "first", op: "rename", fileId: "/show/1.mkv", parentId: "/show",
            oldName: "1.mkv", newName: "Show.S01E01.mkv", season: 1, episode: 1)
        let second = makeAction(id: "second", op: "rename", fileId: "/show/2.mkv", parentId: "/show",
            oldName: "2.mkv", newName: "Show.S01E02.mkv", season: 1, episode: 2)
        var plan = episodeAssetPlan(actions: [first, second])
        plan = try EpisodeAssets.configure(plan: plan, groupId: "g1", nfo: true, thumbnails: false)
        let firstAssetId = try XCTUnwrap(plan.actions.first { $0.kind == "episode_nfo" && $0.episode == 1 }?.id)
        plan.submittedActionIds = [first.id, firstAssetId]
        let frozenIds = Set([first.id, firstAssetId])
        let frozenActions = plan.actions.filter { frozenIds.contains($0.id) }
        let updated = try EpisodeAssets.configure(plan: plan, groupId: "g1", nfo: true, thumbnails: true)
        XCTAssertEqual(updated.actions.filter { frozenIds.contains($0.id) }, frozenActions)
        XCTAssertEqual(updated.actions.filter { $0.op == "artwork" && $0.episode == 1 }.count, 1)
        XCTAssertEqual(updated.actions.filter { $0.op == "artwork" && $0.episode == 2 }.count, 2)
        XCTAssertTrue(updated.actions.filter { $0.op == "artwork" && $0.episode == 2 }.allSatisfy(\.selected))
    }

    func testEpisodeAssetsPreserveMetadataAndDoNotSelectUnconfirmedOrUnmatchedSources() throws {
        let video = PlanAction(id: "mapped", op: "rename", groupId: "g1", fileId: "v", parentId: "/show",
            oldName: "S01E13.mkv", newName: "Show.S02E01.mkv", destParentId: nil, destRef: nil, kind: "file", mediaKind: "tv",
            tmdbId: 1399, season: 2, episode: 1, artworkUrl: nil, selected: true, done: false, error: nil, note: nil,
            metadataSeason: 1, metadataEpisode: 13)
        let unknown = makeAction(id: "unknown", op: "unmatched", fileId: "u", season: 2, episode: 2)
        var plan = episodeAssetPlan(actions: [video, unknown]); plan.groups[0].confirmRequired = true
        let generated = try EpisodeAssets.configure(plan: plan, groupId: "g1", nfo: true, thumbnails: true)
        let assets = generated.actions.filter { $0.op == "artwork" }
        XCTAssertEqual(assets.count, 2)
        XCTAssertTrue(assets.allSatisfy { !$0.selected && $0.metadataSeason == 1 && $0.metadataEpisode == 13 })
        XCTAssertTrue(assets.allSatisfy { $0.season == 2 && $0.episode == 1 })
    }

    func testEpisodeVersionsHaveStableDistinctSidecarsAndUseUnselectedSourceLocation() throws {
        var a = makeAction(id: "a", op: "rename", fileId: "a", parentId: "/show", oldName: "raw1080.mkv", newName: "Show.S01E01.1080p.mkv", season: 1, episode: 1)
        let b = makeAction(id: "b", op: "rename", fileId: "b", parentId: "/show", oldName: "raw2160.mkv", newName: "Show.S01E01.2160p.mkv", season: 1, episode: 1)
        let plan = episodeAssetPlan(actions: [a, b])
        let generated = try EpisodeAssets.configure(plan: plan, groupId: "g1", nfo: true, thumbnails: true)
        XCTAssertEqual(generated.actions.filter { $0.op == "artwork" }.count, 4)
        XCTAssertEqual(Set(generated.actions.map(\.id)).count, generated.actions.count)
        let again = try EpisodeAssets.configure(plan: generated, groupId: "g1", nfo: true, thumbnails: true)
        XCTAssertEqual(again.actions.map(\.id), generated.actions.map(\.id))
        a.selected = false
        let move = makeAction(id: "move", op: "move", fileId: "a", parentId: "/show", destRef: "disabled-season", season: 1, episode: 1, selected: false)
        let unselected = try EpisodeAssets.configure(plan: episodeAssetPlan(actions: [a, move]), groupId: "g1", nfo: true, thumbnails: true)
        XCTAssertTrue(unselected.actions.filter { $0.op == "artwork" }.allSatisfy { !$0.selected && $0.destRef == nil && $0.destParentId == "/show" })
        XCTAssertEqual(Set(unselected.actions.filter { $0.op == "artwork" }.map(\.newName)), ["raw1080.nfo", "raw1080-thumb.jpg"])
    }

    func testSubmittedSidecarDoesNotFreezeSameNamedEpisodeInDifferentDirectory() throws {
        for legacy in [false, true] {
            let a = makeAction(id: "a", op: "skip", fileId: "/A/Show.S01E01.mkv", parentId: "/A", oldName: "Show.S01E01.mkv", newName: "Show.S01E01.mkv", season: 1, episode: 1)
            let b = makeAction(id: "b", op: "skip", fileId: "/B/Show.S01E01.mkv", parentId: "/B", oldName: a.oldName, newName: a.newName, season: 1, episode: 1)
            let c = makeAction(id: "c", op: "skip", fileId: "/B/Show.S01E02.mkv", parentId: "/B", oldName: "Show.S01E02.mkv", newName: "Show.S01E02.mkv", season: 1, episode: 2)
            var plan = episodeAssetPlan(actions: [a, b, c])
            if legacy {
                plan.actions.append(makeAction(id: "legacy-a", op: "artwork", parentId: "/A", oldName: "", newName: "Show.S01E01.nfo", kind: "episode_nfo", season: 1, episode: 1))
                plan.actions.append(makeAction(id: "legacy-b", op: "artwork", parentId: "/B", oldName: "", newName: "Show.S01E01.nfo", kind: "episode_nfo", season: 1, episode: 1))
            } else { plan = try EpisodeAssets.configure(plan: plan, groupId: "g1", nfo: true, thumbnails: false) }
            let savedA = try XCTUnwrap(plan.actions.first { $0.kind == "episode_nfo" && $0.parentId == "/A" })
            plan.submittedActionIds = [savedA.id]
            let updated = try EpisodeAssets.configure(plan: plan, groupId: "g1", nfo: true, thumbnails: true)
            XCTAssertEqual(updated.actions.first { $0.id == savedA.id }, savedA)
            XCTAssertEqual(updated.actions.filter { $0.op == "artwork" && $0.parentId == "/B" && $0.episode == 1 }.count, 2)
            XCTAssertEqual(updated.actions.filter { $0.op == "artwork" && $0.parentId == "/B" && $0.episode == 2 }.count, 2)
        }
    }

    func testEpisodeAssetsExcludeDuplicateMovedToRetentionZone() throws {
        let main = makeAction(id: "main", op: "rename", fileId: "main-file", parentId: "/show", oldName: "main.mkv", newName: "Show.S01E01.mkv", season: 1, episode: 1)
        let duplicate = makeAction(id: "duplicate", op: "rename", fileId: "duplicate-file", parentId: "/copy", oldName: "copy.mkv", newName: "Copy.S01E01.mkv", season: 1, episode: 1, selected: false, enabled: false)
        var plan = try EpisodeAssets.configure(plan: episodeAssetPlan(actions: [main, duplicate]), groupId: "g1", nfo: true, thumbnails: true)
        plan.actions.append(makeAction(id: "retention", op: "move", fileId: duplicate.fileId, parentId: "/copy", destRef: "retention-dir", kind: DuplicateRetentionPlanner.kindRetentionDuplicate))
        let updated = try EpisodeAssets.configure(plan: plan, groupId: "g1", nfo: true, thumbnails: true)
        let assets = updated.actions.filter { $0.op == "artwork" }
        XCTAssertEqual(assets.count, 2)
        XCTAssertTrue(assets.allSatisfy { $0.parentId == "/show" && $0.selected })
        XCTAssertTrue(updated.actions.contains { $0.id == "retention" && $0.selected })
        var onlyDuplicate = plan
        onlyDuplicate.actions.removeAll { $0.id == main.id || ($0.op == "artwork" && $0.parentId == "/show") }
        let cleaned = try EpisodeAssets.configure(plan: onlyDuplicate, groupId: "g1", nfo: true, thumbnails: true)
        XCTAssertFalse(cleaned.actions.contains { $0.op == "artwork" })
    }

    func testScopedMediaSwitchOffOnPersistsIndependentlyForTaskAndFilm() throws {
        let fields: [WritableKeyPath<MediaDefaults, Bool>] = [\.nfo, \.poster, \.fanart, \.logo]
        var global = DefaultPolicies()
        global.movie = MediaDefaults(nfo: true, poster: true, fanart: true, logo: true)
        global.tv = global.movie
        for filmLayer in [false, true] {
            let upper: PolicyOverride? = filmLayer ? PolicyOverride(renameFiles: false) : nil
            let base = global.applying(upper)
            for isTv in [false, true] {
                for field in fields {
                    var draft = base
                    if isTv { draft.tv[keyPath: field] = false } else { draft.movie[keyPath: field] = false }
                    let off = try JSONDecoder().decode(PolicyOverride.self, from: JSONEncoder().encode(draft.diffOverride(from: base)))
                    var reopened = base.applying(off)
                    XCTAssertFalse((isTv ? reopened.tv : reopened.movie)[keyPath: field])
                    XCTAssertTrue((isTv ? reopened.movie : reopened.tv)[keyPath: field])
                    if isTv { reopened.tv[keyPath: field] = true } else { reopened.movie[keyPath: field] = true }
                    let on = try JSONDecoder().decode(PolicyOverride.self, from: JSONEncoder().encode(reopened.diffOverride(from: base)))
                    let reloaded = base.applying(on)
                    XCTAssertTrue(reloaded.tv[keyPath: field]); XCTAssertTrue(reloaded.movie[keyPath: field])
                    let effective = PolicyResolver.resolve(isTv: isTv, global: global,
                        task: filmLayer ? upper : on, film: filmLayer ? on : nil)
                    XCTAssertTrue(effective.writeNfo && effective.downloadPoster && effective.downloadFanart && effective.downloadClearlogo)
                }
            }
        }
    }

    func testLegacySharedMediaOverrideCanReenableTvPosterAndKeepsFieldInheritance() throws {
        let legacy = try JSONDecoder().decode(PolicyOverride.self, from: Data(#"{"downloadPoster":false,"writeNfo":false}"#.utf8))
        XCTAssertNil(legacy.movieAssets); XCTAssertNil(legacy.tvAssets)
        var global = DefaultPolicies()
        var draft = global.applying(legacy)
        XCTAssertFalse(draft.movie.poster); XCTAssertFalse(draft.tv.poster)
        draft.tv.poster = true
        let edited = try JSONDecoder().decode(PolicyOverride.self, from: JSONEncoder().encode(draft.diffOverride(from: global)))
        let reopened = global.applying(edited)
        XCTAssertTrue(reopened.tv.poster); XCTAssertFalse(reopened.movie.poster)
        XCTAssertFalse(reopened.tv.nfo); XCTAssertFalse(reopened.movie.nfo)
        XCTAssertTrue(PolicyResolver.resolve(isTv: true, global: global, task: edited).downloadPoster)
        XCTAssertFalse(PolicyResolver.resolve(isTv: false, global: global, task: edited).downloadPoster)
        XCTAssertNil(edited.tvAssets?.fanart)
        global.tv.fanart = true
        XCTAssertTrue(PolicyResolver.resolve(isTv: true, global: global, task: edited).downloadFanart)
        let film = PolicyOverride(downloadPoster: false)
        XCTAssertFalse(PolicyResolver.resolve(isTv: true, global: global, task: edited, film: film).downloadPoster,
                       "影片旧式覆盖仍优先于任务新式覆盖")
        let filmSpecific = PolicyOverride(tvAssets: MediaPolicyOverride(poster: true))
        XCTAssertTrue(PolicyResolver.resolve(isTv: true, global: global, task: legacy, film: filmSpecific).downloadPoster)
    }

    func testTvPosterActionCanBeDisabledThenReenabledByScopedPolicy() {
        let poster = makeAction(id: "poster", op: "artwork", fileId: nil, oldName: "", newName: "poster.jpg", kind: "image")
        let base = DefaultPolicies()
        for filmLayer in [false, true] {
            var plan = episodeAssetPlan(actions: [poster])
            var draft = base; draft.tv.poster = false
            if filmLayer { plan.groups[0].policyOverride = draft.diffOverride(from: base) }
            else { plan.taskPolicy = draft.diffOverride(from: base) }
            let disabled = PolicyResolver.applyOverrides(to: plan, global: base)
            XCTAssertFalse(disabled.actions[0].enabled)
            var on = disabled
            draft.tv.poster = true
            if filmLayer { on.groups[0].policyOverride = draft.diffOverride(from: base) }
            else { on.taskPolicy = draft.diffOverride(from: base) }
            let enabled = PolicyResolver.applyOverrides(to: on, global: base)
            XCTAssertTrue(enabled.actions[0].enabled && enabled.actions[0].selected)
        }
    }

    func testDuplicateRetentionPlannerAndScannerHeuristics() async {
        let drive = StubDrive()
        let md5 = "0123456789abcdef0123456789abcdef"
        drive.listings["/d"] = [
            CloudEntry(fileId: "f1", fileName: "Movie (2020).mkv", isDir: false, size: 5000, contentHash: md5, hashAlgorithm: "MD5"),
            CloudEntry(fileId: "f2", fileName: "Movie_copy.mkv", isDir: false, size: 5000, contentHash: md5, hashAlgorithm: "MD5"),
        ]
        var policies = DefaultPolicies()
        policies.autoMoveConfirmedDuplicates = true

        let g = PlanGroup(id: "g1", kind: "movie", tmdbId: 55, title: "Movie", year: "2020", posterPath: nil, folderId: "/d", folderName: "Movie", folderNewName: nil, rating: nil, confidence: "高", note: nil, warn: nil, actionIds: ["a1", "a2"])
        let a1 = makeAction(id: "a1", op: "rename", groupId: "g1", fileId: "f1", parentId: "/d", oldName: "Movie (2020).mkv", newName: "Movie (2020).mkv")
        let a2 = makeAction(id: "a2", op: "rename", groupId: "g1", fileId: "f2", parentId: "/d", oldName: "Movie_copy.mkv", newName: "Movie (2020).mkv")
        let plan = ScrapePlan(id: "p", accountId: "acc-b1", provider: "webdav", createdAt: Date(), roots: [], groups: [g], actions: [a1, a2], flags: [])

        let planned = await DuplicateRetentionPlanner.apply(plan: plan, policies: policies, drive: drive)
        XCTAssertEqual(planned.actions.filter { $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate }.count, 1)
        XCTAssertEqual(planned.actions.first(where: { $0.id == "a2" })?.enabled, false)

        // ScannerHeuristics
        XCTAssertEqual(ScannerHeuristics.seasonOfDir("Season 02"), 2)
        XCTAssertEqual(ScannerHeuristics.seasonOfDir("第3季"), 3)
        XCTAssertEqual(ScannerHeuristics.seasonOfDir("Specials"), 0)
        XCTAssertEqual(ScannerHeuristics.classify(folderName: "电影", kids: []), .container)
        XCTAssertEqual(ScannerHeuristics.classify(folderName: "权力的游戏", kids: [CloudEntry(fileId: "s1", fileName: "Season 01", isDir: true)]), .title)
        XCTAssertTrue(ScannerHeuristics.folderTitleMismatch(folderName: "流浪地球", matchedTitle: "星际穿越"))
        XCTAssertFalse(ScannerHeuristics.folderTitleMismatch(folderName: "流浪地球", matchedTitle: "流浪地球2"))
    }
}

extension Batch1ScrapeTests {
    private func seriesDetailGroup(id: String = "destiny") -> PlanGroup {
        PlanGroup(id: id, kind: "collection", tmdbId: 8864, collectionId: 8864,
                  collectionName: "死神来了（系列）", title: "死神来了（系列）", year: "",
                  posterPath: nil, folderId: "collection-root", folderName: "原始合集",
                  folderNewName: nil, rating: nil, confidence: nil, note: nil, warn: nil, actionIds: [])
    }

    private func seriesDetailFile(_ key: String, _ name: String, movie: Int?,
                                  group: String = "destiny", path: String? = nil) -> PlanAction {
        PlanAction(id: "rename-\(key)", op: "rename", groupId: group, fileId: key, parentId: "src-\(key)",
                   oldName: "\(key).mkv", newName: name, destParentId: "archive-existing", destRef: nil,
                   destLabel: path, kind: "file", mediaKind: "movie", tmdbId: movie,
                   season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
    }

    func testCollectionDetailSixFirstInputDoesNotMislabelFilmsOrSplitEditions() throws {
        let six = seriesDetailFile("six", "死神来了6：血脉诅咒 (2025) {tmdb-574475} - 2160p.mkv", movie: 574475,
                                   path: "/测试用归档目录/电影")
        let one = seriesDetailFile("one", "死神来了 (2000) {tmdb-9532} - 1080p.mkv", movie: 9532)
        let two = seriesDetailFile("two", "死神来了2 (2003) {tmdb-9358}.mkv", movie: 9358)
        let three = seriesDetailFile("three", "死神来了3 (2006) {tmdb-9286}.mkv", movie: 9286)
        let four = seriesDetailFile("four", "死神来了4 (2009) {tmdb-19912}.mkv", movie: 19912)
        let five = seriesDetailFile("five", "死神来了5 (2011) {tmdb-55779}.mkv", movie: 55779)
        let otherEdition = seriesDetailFile("six-hdr", "死神来了6：血脉诅咒 (2025) {tmdb-574475} - HDR.mkv", movie: 574475,
                                            path: "/不同目录/同一部")
        let unrelated = seriesDetailFile("other", "不属于这个合集 (1991) {tmdb-100}.mkv", movie: 100, group: "other")
        let input = [six, one, two, three, four, five, otherEdition, unrelated]
        let films = CollectionDetailSequence.films(in: seriesDetailGroup(), files: input)
        XCTAssertEqual(films.map(\.tmdbId), [9532, 9358, 9286, 19912, 55779, 574475])
        XCTAssertEqual(films.enumerated().map { $0.element.tabTitle(at: $0.offset) }, (1...6).map { "第 \($0) 部" })
        XCTAssertEqual(films.first?.title, "死神来了")
        XCTAssertEqual(films.last?.title, "死神来了6：血脉诅咒")
        XCTAssertEqual(films.last?.files, [six, otherEdition])
        XCTAssertEqual(input.map(\.id), [six.id, one.id, two.id, three.id, four.id, five.id, otherEdition.id, unrelated.id])
    }

    func testCollectionDetailPartialAndUnknownEvidenceNeverInventInstallments() {
        let sixth = seriesDetailFile("six", "死神来了6 (2025) {tmdb-574475}.mkv", movie: 574475)
        let second = seriesDetailFile("two", "死神来了2 (2003) {tmdb-9358}.mkv", movie: 9358)
        let unknown = seriesDetailFile("2160p-1801", "假年份 (1888) {tmdb-1} - 2160p.mkv", movie: 300)
        let mismatched = seriesDetailFile("mismatch", "/其他档案/1910 2160p 4K.mkv", movie: nil)
        let movies = CollectionDetailSequence.films(in: seriesDetailGroup(), files: [unknown, sixth, mismatched, second])
        XCTAssertEqual(Array(movies.prefix(2).map(\.tmdbId)), [9358, 574475])
        XCTAssertEqual(movies[0].tabTitle(at: 0), "第 2 部")
        XCTAssertEqual(movies[1].tabTitle(at: 1), "第 6 部")
        XCTAssertTrue(movies.dropFirst(2).allSatisfy { $0.year == nil && $0.part == nil })
        XCTAssertEqual(movies[2].tabTitle(at: 2), "第 3 项")

        let ordinary = seriesDetailFile("base", "死神来了 (2000) {tmdb-9532}.mkv", movie: 9532)
        let partial = CollectionDetailSequence.films(in: seriesDetailGroup(), files: [sixth, ordinary])
        XCTAssertEqual(partial.first?.tabTitle(at: 0), "第 1 项") // No evidence that all films were scanned.
        XCTAssertEqual(partial.last?.tabTitle(at: 1), "第 6 部")
    }

    func testCollectionDetailSameYearUsesAvailableReleaseDatesOrStableNumbering() {
        let releasedFirst = seriesDetailFile("early", "死神来了3 (2009-01-22) {tmdb-92}.mkv", movie: 92)
        let releasedLast = seriesDetailFile("late", "死神来了4 (2009-12-11) {tmdb-8}.mkv", movie: 8)
        let undated = seriesDetailFile("year-only", "死神来了2 (2009) {tmdb-777}.mkv", movie: 777)
        let group = seriesDetailGroup()
        XCTAssertEqual(CollectionDetailSequence.films(in: group, files: [releasedLast, releasedFirst]).map(\.tmdbId), [92, 8])
        let mixed = [releasedLast, releasedFirst, undated]
        let ranked = CollectionDetailSequence.films(in: group, files: mixed)
        XCTAssertEqual(ranked.map(\.tmdbId), [777, 92, 8])
        XCTAssertEqual(CollectionDetailSequence.films(in: group, files: Array(mixed.reversed())).map(\.id), ranked.map(\.id))

        let anotherThird = seriesDetailFile("alternate-title", "死神来了3 (2009) {tmdb-7777}.mkv", movie: 7777)
        let ambiguous = CollectionDetailSequence.films(in: group, files: [releasedFirst, anotherThird])
        XCTAssertTrue(ambiguous.allSatisfy { $0.part == nil })
        XCTAssertEqual(ambiguous[0].tabTitle(at: 0), "第 1 项")
    }

    func testCollectionDetailRebindingUsesMovieIdentityAfterFilterOrMetadataRefresh() {
        let initial = ["movie-tmdb-9532", "movie-tmdb-9358", "movie-tmdb-574475"]
        let selected = initial[2]
        XCTAssertEqual(CollectionDetailSequence.index(in: initial, selectedID: selected), 2)
        let reordered = [initial[2], initial[1], initial[0]]
        XCTAssertEqual(reordered[CollectionDetailSequence.index(in: reordered, selectedID: selected)], selected)
        let filtered = [initial[0], initial[2]]
        XCTAssertEqual(filtered[CollectionDetailSequence.index(in: filtered, selectedID: selected)], selected)
        XCTAssertEqual(CollectionDetailSequence.index(in: Array(initial.prefix(2)), selectedID: selected), 0)
        XCTAssertEqual(CollectionDetailSequence.index(in: [], selectedID: nil), 0)
    }

    func testCollectionDetailLegacyPathsAndActionIDsCannotAliasMovieIdentity() throws {
        let real = seriesDetailFile("real", "死神来了 (2000) {tmdb-9532}.mkv", movie: 9532)
        let fakeKey = seriesDetailFile("legacy-path", "未识别片.mkv", movie: nil, path: "tmdb-9532")
        let loose = seriesDetailFile("loose-action", "另一文件.mkv", movie: nil)
        let sameAsAction = seriesDetailFile("other-path", "第三个文件.mkv", movie: nil, path: loose.id)
        let input = [fakeKey, loose, real, sameAsAction]
        let movies = CollectionDetailSequence.films(in: seriesDetailGroup(), files: input)
        XCTAssertEqual(movies.count, 4)
        XCTAssertEqual(Set(movies.map(\.id)).count, 4)
        let verified = try XCTUnwrap(movies.first { $0.tmdbId == 9532 })
        XCTAssertEqual(verified.id, "movie-tmdb-9532")
        XCTAssertEqual(verified.files, [real])
        XCTAssertEqual(movies.first { $0.files == [fakeKey] }?.tmdbId, nil)
        XCTAssertTrue(movies.contains { $0.files == [loose] })
        XCTAssertTrue(movies.contains { $0.files == [sameAsAction] })
    }
}
