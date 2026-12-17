import XCTest
#if canImport(MediaMindCore)
@testable import MediaMindCore
#else
@testable import MediaMindAI
#endif

/// 第 5 批：iOS 命名样例与全子系统回归测试。
final class Batch5FixturesAndRegressionTests: XCTestCase {

    // MARK: - 1. 命名与识别样例

    private func namingFixtures() throws -> [String: Any] {
        #if SWIFT_PACKAGE
        let resourceBundle = Bundle.module
        #else
        let resourceBundle = Bundle(for: Self.self)
        #endif
        let url = try XCTUnwrap(resourceBundle.url(forResource: "naming_fixtures", withExtension: "json"),
                                "缺少 naming_fixtures.json 测试资源")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testNamingFixturesJsonLoadedAndValidated() throws {
        let root = try namingFixtures()
        // 1.1 hdr 病例
        let hdrCases = try XCTUnwrap(root["hdr"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(hdrCases.count, 5)
        for item in hdrCases {
            let stem = try XCTUnwrap(item["stem"] as? String)
            let expectedHdr = try XCTUnwrap(item["hdr"] as? String)
            let v = StandardNaming.parseVersion(fileStem: stem)
            XCTAssertEqual(v.hdr, expectedHdr, stem)
        }

        // 1.2 season_dir 病例
        let seasonDirs = try XCTUnwrap(root["season_dir"] as? [[String: Any]])
        for item in seasonDirs {
            let name = try XCTUnwrap(item["name"] as? String)
            let isSeason = try XCTUnwrap(item["is_season"] as? Bool)
            let parsedSeason = MediaParser.seasonFromName(name)
            if isSeason {
                XCTAssertEqual(parsedSeason, item["num"] as? Int, "季目录识别偏差：\(name)")
            } else {
                XCTAssertNil(parsedSeason, "非季目录不应误判：\(name)")
            }
        }

        // 1.3 folder 标准命名
        let expectedFolder = try XCTUnwrap(root["folder"] as? String)
        let actualFolder = StandardNaming.folderName(title: "盗梦空间", year: "2010", tmdbId: 27205)
        XCTAssertEqual(actualFolder, expectedFolder)
        let expectedCollection = try XCTUnwrap(root["collection"] as? String)
        XCTAssertEqual(MediaParser.buildCollectionName(name: "黑客帝国（系列）", collectionId: 2344, appendTag: true),
                       expectedCollection)

        // 1.4 movie_bases 病例
        let movieOptions = MediaNamingPrefs.movieDefault().fileOptions()
        let movieBases = try XCTUnwrap(root["movie_bases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(movieBases.count, 5)
        for item in movieBases {
            let stem = try XCTUnwrap(item["stem"] as? String)
            let title = try XCTUnwrap(item["title"] as? String)
            let year = try XCTUnwrap(item["year"] as? String)
            let expected = try XCTUnwrap(item["base"] as? String)
            let base = StandardNaming.movieFileBase(title: title, year: year, tmdbId: nil,
                                                    fileStem: stem, options: movieOptions)
            XCTAssertEqual(base, expected, stem)
        }

        // 1.5 episode_bases 病例
        let epBases = try XCTUnwrap(root["episode_bases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(epBases.count, 10)
        for item in epBases {
            let stem = try XCTUnwrap(item["stem"] as? String)
            let season = try XCTUnwrap(item["season"] as? Int)
            let episode = try XCTUnwrap(item["episode"] as? Int)
            let base = StandardNaming.episodeFileBase(
                title: "繁花",
                season: season,
                episode: episode,
                tmdbId: nil,
                fileStem: stem,
                options: MediaNamingPrefs.tvDefault().fileOptions(),
                year: "2023"
            )
            XCTAssertEqual(base, try XCTUnwrap(item["base"] as? String), stem)
        }

        let groupCases = try XCTUnwrap(root["group_cases"] as? [[String: String]])
        XCTAssertGreaterThanOrEqual(groupCases.count, 16)
        for item in groupCases {
            let stem = try XCTUnwrap(item["stem"])
            let expected = try XCTUnwrap(item["expect"])
            let base = StandardNaming.movieFileBase(title: "T", year: "2020", tmdbId: nil,
                                                    fileStem: stem, options: movieOptions)
            XCTAssertEqual(base, expected, stem)
        }
    }

    func testSearchQueriesFromFilenames() throws {
        let root = try namingFixtures()
        let queries = try XCTUnwrap(root["query_from_name"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(queries.count, 4)
        for item in queries {
            let stem = try XCTUnwrap(item["stem"] as? String)
            let title = try XCTUnwrap(item["title"] as? String)
            let year = try XCTUnwrap(item["year"])
            XCTAssertTrue(year is String || year is NSNull, stem)
            let query = TitleDeobfuscator.bestQuery(stem)
            XCTAssertEqual(query.title, title, stem)
            XCTAssertEqual(query.year, year as? String, stem)

            let parsed = MediaParser.parse(stem)
            let enriched = FolderContextResolver.enrich(parsed: parsed, folderName: "待匹配", ancestors: [])
            XCTAssertEqual(TitleDeobfuscator.queryCandidates(for: enriched).first, title, stem)
            XCTAssertEqual(enriched.year.map(String.init), year as? String, stem)
            XCTAssertEqual(enriched.episode, item["episode"] as? Int, stem)
        }
    }

    func testEpisodeOnlyFilenameUsesSeriesFolderForSearch() {
        for filename in ["01.mkv", "E11.mkv", "S01E03.mkv"] {
            let parsed = MediaParser.parse(filename)
            let enriched = FolderContextResolver.enrich(parsed: parsed, folderName: "Season 01", ancestors: ["繁花 (2023)"])
            XCTAssertEqual(TitleDeobfuscator.queryCandidates(for: enriched).first, "繁花", filename)
            XCTAssertEqual(enriched.year, 2023, filename)
        }
    }

    // MARK: - 2. StandardNaming & EditionParser 回归

    func testEditionParserAndDiscDetection() {
        let ed = EditionParser.parseEditions("Blade.Runner.1982.Final.Cut.IMAX.2160p.UHD.BluRay.Remux")
        XCTAssertFalse(ed.editions.isEmpty)
        let stack = EditionParser.parseStackPart("Lord.of.the.Rings.CD1.1080p")
        XCTAssertEqual(stack?.index, 1)
        XCTAssertEqual(EditionParser.detectDiscType(fileName: "Movie.iso"), .iso)
        XCTAssertEqual(EditionParser.detectDiscType(fileName: "BD", childDirNames: ["BDMV", "CERTIFICATE"]), .bdmv)
        XCTAssertTrue(StandardNaming.isBdmvRoot(directChildDirNames: ["BDMV"]))
        XCTAssertTrue(StandardNaming.isBdmvInternalPath("/Movies/Avatar/BDMV/STREAM/00001.m2ts"))
    }

    // MARK: - 3. 限流、证书固定与网络配置回归

    func testLanHostDetectionAndCertPinningNormalization() {
        XCTAssertTrue(DriveRateProfile.isLanHost("192.168.1.100"))
        XCTAssertTrue(DriveRateProfile.isLanHost("10.0.0.5"))
        XCTAssertTrue(DriveRateProfile.isLanHost("nas.local"))
        XCTAssertFalse(DriveRateProfile.isLanHost("api.guangyapan.com"))

        let rawFp = "aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99"
        let norm = CertPinning.normalize(rawFp)
        XCTAssertEqual(norm?.count, 95)
        XCTAssertNil(CertPinning.normalize("invalid-short"))

        let fp = CertPinning.sha256Fingerprint(of: Data("mediamind".utf8))
        XCTAssertEqual(fp.count, 95)
    }

    func testTmdbNetConfigNormalizationAndImageMirrors() async {
        let cfg = TmdbNetConfig(
            apiBase: TmdbNetConfig.altApi,
            imageBase: TmdbNetConfig.defaultImage,
            publicMirrors: true
        ).normalized()
        XCTAssertNil(cfg.apiHttpProblem())

        let candidates = await TmdbNet.shared.imageCandidates(
            for: "https://image.tmdb.org/t/p/w500/abc.jpg",
            config: cfg
        )
        XCTAssertGreaterThanOrEqual(candidates.count, 2)
    }

    // MARK: - 4. 冲突策略、重复检测、已有资产与自适应目录规划

    func testConflictPolicyAndExistingAssets() {
        XCTAssertTrue(ConflictPolicy.isDeferrableConflict("目标目录已有同名对象"))
        XCTAssertTrue(ConflictPolicy.isDeferrableConflict("HTTP 409 Conflict: already exists"))
        XCTAssertFalse(ConflictPolicy.isDeferrableConflict("unauthorized 401"))

        XCTAssertEqual(ExistingAssets.imageRole(of: "poster.jpg"), "poster")
        XCTAssertEqual(ExistingAssets.imageRole(of: "fanart.png"), "background")
        XCTAssertEqual(ExistingAssets.imageRole(of: "clearlogo.png"), "logo")

        let entries = [
            CloudEntry(fileId: "1", fileName: "poster.jpg", isDir: false, size: 12000, parentFileId: "root"),
            CloudEntry(fileId: "2", fileName: "movie.nfo", isDir: false, size: 500, parentFileId: "root"),
        ]
        XCTAssertTrue(ExistingAssets.hasExistingAsset(in: entries, kind: "poster", targetName: "poster.jpg"))
        XCTAssertTrue(ExistingAssets.hasExistingAsset(in: entries, kind: "nfo", targetName: "movie.nfo"))
        XCTAssertFalse(ExistingAssets.hasExistingAsset(in: entries, kind: "fanart", targetName: "fanart.jpg"))
    }

    func testDuplicateDetectorAndContentDigest() {
        let e1 = CloudEntry(
            fileId: "f1",
            fileName: "A.2160p.Remux.mkv",
            isDir: false,
            size: 30_000_000_000,
            parentFileId: "p",
            etag: "abc123def456",
            contentHash: "d41d8cd98f00b204e9800998ecf8427e",
            hashAlgorithm: "md5"
        )
        let e2 = CloudEntry(
            fileId: "f2",
            fileName: "A.copy.mkv",
            isDir: false,
            size: 30_000_000_000,
            parentFileId: "p",
            etag: "abc123def456",
            contentHash: "d41d8cd98f00b204e9800998ecf8427e",
            hashAlgorithm: "md5"
        )
        XCTAssertTrue(ContentDigest.isSameContent(e1, e2))

        let c1 = DuplicateDetector.Candidate(
            accountId: "acc-test",
            entry: e1,
            sourcePath: "/Movies/A.2160p.Remux.mkv",
            workKey: "movie:27205",
            workTitle: "盗梦空间",
            targetDir: "/Movies/盗梦空间 (2010)",
            targetName: "盗梦空间.2010.2160p.Remux.mkv"
        )
        let c2 = DuplicateDetector.Candidate(
            accountId: "acc-test",
            entry: e2,
            sourcePath: "/Movies/A.copy.mkv",
            workKey: "movie:27205",
            workTitle: "盗梦空间",
            targetDir: "/Movies/盗梦空间 (2010)",
            targetName: "盗梦空间.2010.2160p.Remux.mkv"
        )
        var groups = DuplicateDetector.analyze(candidates: [c1, c2])
        XCTAssertEqual(groups.count, 1)
        XCTAssertNotNil(groups[0].primaryFileId)
        groups[0].resolution = .moveToRetention
        XCTAssertEqual(groups[0].retentionTargets().count, 1)
    }

    func testLooseSeriesGroupingTemplates() {
        let t1 = LooseSeriesGrouping.templateOf("三体.第01集.1080p")
        let t2 = LooseSeriesGrouping.templateOf("三体.第02集.1080p")
        XCTAssertEqual(t1, t2)
    }

    // MARK: - 5. 更新检查回归

    func testUpdateCheckerSemverComparison() {
        XCTAssertTrue(UpdateChecker.isNewer("v0.6.0", than: "0.5.126"))
        XCTAssertEqual(UpdateChecker.compare("0.6", "0.6.0"), 0)
        XCTAssertTrue(UpdateChecker.isNewer("v0.6.1", than: "0.6.0"))
        XCTAssertFalse(UpdateChecker.isNewer("v0.6.0", than: "0.6.1"))
        XCTAssertTrue(UpdateChecker.isNewer("0.5.90", than: "0.5.85"))
        XCTAssertTrue(UpdateChecker.isNewer("v1.0.0", than: "0.9.99"))
        XCTAssertFalse(UpdateChecker.isNewer("0.5.85", than: "0.5.85"))
        XCTAssertFalse(UpdateChecker.isNewer("0.5.78", than: "0.5.90"))
    }
}
