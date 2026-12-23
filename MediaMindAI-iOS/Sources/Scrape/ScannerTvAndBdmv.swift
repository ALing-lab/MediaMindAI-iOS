import Foundation

/// 1:1 逐行复刻自 Android `Scanner.kt`（L1117–L1548）：
/// BDMV 原盘外层目录保护（`planBdmvFolder`）、作品目录总分发（`planTitleFolder`）与
/// 剧集多季混排/特别篇/剧场版分离/剧集组与分季策略/字幕与附属资产跟随/多余目录清理 10 步规划器（`planTvFolder`）。
public final class ScannerTvVideo: @unchecked Sendable {
    public let entry: CloudEntry
    public let node: ScanTreeNode
    public let stem: String
    public let ext: String
    public var season: Int = 1
    public var episode: Int = 0
    public var episodeEnd: Int? = nil
    public var metadataSeason: Int? = nil
    public var metadataEpisode: Int? = nil
    public var special: Bool = false
    var varietyNote: String?
    public var number: Int? = nil
    public var newName: String
    public var newBase: String
    public var target: ScannerSeasonTarget? = nil

    public init(entry: CloudEntry, node: ScanTreeNode, stem: String, ext: String) {
        self.entry = entry
        self.node = node
        self.stem = stem
        self.ext = ext
        self.newName = entry.fileName
        self.newBase = stem
    }
}

public final class ScannerSeasonTarget: @unchecked Sendable {
    public let season: Int
    public let label: String
    public let dirId: String?
    public let mkdirId: String?

    public init(season: Int, label: String, dirId: String?, mkdirId: String?) {
        self.season = season
        self.label = label
        self.dirId = dirId
        self.mkdirId = mkdirId
    }
}

/// 剧集与标题目录规划所需的外部回调（由批次 1.4 电影/海报规划器或单测注入）。
public struct ScannerTvAndBdmvHooks: Sendable {
    public let planMovieFolder: @Sendable (
        _ folder: CloudEntry,
        _ tree: [ScanTreeNode],
        _ allVideos: [CloudEntry],
        _ actions: inout [PlanAction],
        _ groups: inout [PlanGroup],
        _ flags: inout [String],
        _ rootTaken: inout Set<String>,
        _ forced: MatchInfo?,
        _ remembered: MatchInfo?,
        _ doneId: Int?
    ) async throws -> Int

    public let planExtraMovie: @Sendable (
        _ video: ScannerTvVideo,
        _ info: MatchInfo,
        _ folderName: String,
        _ parentId: String,
        _ show: MatchInfo,
        _ actions: inout [PlanAction],
        _ groups: inout [PlanGroup],
        _ flags: inout [String]
    ) async throws -> Void

    public let planArtwork: @Sendable (
        _ folderId: String,
        _ folderName: String,
        _ info: MatchInfo,
        _ gid: String,
        _ actions: inout [PlanAction],
        _ virtualItems: [CloudEntry],
        _ newSeasonDirs: [Int: (String, String)],
        _ dirItems: [String: [CloudEntry]]
    ) -> Void

    public init(
        planMovieFolder: @escaping @Sendable (
            CloudEntry, [ScanTreeNode], [CloudEntry],
            inout [PlanAction], inout [PlanGroup], inout [String], inout Set<String>,
            MatchInfo?, MatchInfo?, Int?
        ) async throws -> Int,
        planExtraMovie: @escaping @Sendable (
            ScannerTvVideo, MatchInfo, String, String, MatchInfo,
            inout [PlanAction], inout [PlanGroup], inout [String]
        ) async throws -> Void,
        planArtwork: @escaping @Sendable (
            String, String, MatchInfo, String, inout [PlanAction],
            [CloudEntry], [Int: (String, String)], [String: [CloudEntry]]
        ) -> Void
    ) {
        self.planMovieFolder = planMovieFolder
        self.planExtraMovie = planExtraMovie
        self.planArtwork = planArtwork
    }
}

public enum ScannerTvAndBdmv {
    private static let explicitEpisodeRx = VarietyTag.explicit
    static func hasExplicitRegularEpisode(_ name: String, season: Int?, episode: Int?) -> Bool {
        guard let season, season > 0, let episode,
              let match = explicitEpisodeRx.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let s = Range(match.range(at: 1), in: name), let e = Range(match.range(at: 2), in: name) else { return false }
        return Int(name[s]) == season && Int(name[e]) == episode
    }

    /// 手动匹配整季或初扫提示疑似剧集时接受「01.2026.2160p…」或「01」。
    /// 必须同一命名模板、从 1 连续且不重复，不按云盘返回顺序补号。
    static func numberedSeason(_ names: [String]) -> [String: Int] {
        guard names.count > 1 else { return [:] }
        var suffix: Substring?
        var seen = Set<Int>()
        var episodes: [String: Int] = [:]
        for name in names {
            let stem = MediaParser.splitNameExt(name).0
            let digits = stem.prefix { $0 >= "0" && $0 <= "9" }
            let tail = stem.dropFirst(digits.count)
            guard digits.count <= 3, let number = Int(digits), (1...names.count).contains(number),
                  seen.insert(number).inserted, suffix == nil || suffix == tail else { return [:] }
            if suffix == nil, !tail.isEmpty {
                let parsed = MediaParser.parse(stem)
                guard let separator = tail.first, ". _-".contains(separator),
                      parsed.cleanTitle == String(digits), parsed.year != nil || parsed.resolution != nil,
                      parsed.season == nil, parsed.episode == nil, !VarietyTag.needsEpisodeReview(stem),
                      extraKind(of: stem) == nil else { return [:] }
            }
            suffix = tail
            episodes[name] = number
        }
        return episodes
    }

    /// 连号仅是待确认线索，不直接推断剧名、季号或 TMDB 身份。
    static func suspectedEpisodes(folder: String, files: [String]) -> [String: Int] {
        guard files.count >= 3, !folder.isEmpty, !ScannerTreeEngine.isGenericDir(folder),
              !ScannerTreeEngine.isCategoryDir(folder), !ScannerTreeEngine.looksLikeCollectionName(folder),
              MediaParser.tmdbHint(folder) == nil, files.allSatisfy({ MediaParser.tmdbHint($0) == nil }) else { return [:] }
        return numberedSeason(files)
    }

    private static func pendingShow(folder: CloudEntry, videos: [CloudEntry], reason: String? = nil,
                                    actions: inout [PlanAction], groups: inout [PlanGroup]) -> Int {
        let title = reason == nil ? folder.fileName : MediaParser.parse(folder.fileName).cleanTitle
        let gid = "unmatched-\(folder.fileId)"
        groups.append(PlanGroup(
            id: gid, kind: "unmatched", tmdbId: nil, title: title.isEmpty ? folder.fileName : title, year: "",
            posterPath: nil, folderId: folder.fileId, folderName: folder.fileName,
            folderNewName: nil, rating: nil, confidence: nil,
            note: reason ?? "剧集 TMDB 未匹配", warn: reason, actionIds: []
        ))
        for v in videos {
            actions.append(PlanAction(
                id: aid(), op: "unmatched", groupId: gid, fileId: v.fileId,
                parentId: v.parentFileId ?? folder.fileId,
                oldName: v.fileName, newName: "", destParentId: nil, destRef: nil, destLabel: nil,
                kind: "file", mediaKind: nil, tmdbId: nil, season: nil, episode: nil, artworkUrl: nil,
                selected: false, enabled: true, blocked: nil, done: false, error: nil, note: nil
            ))
        }
        return videos.count
    }

    private static let cnExtraRx = try! NSRegularExpression(
        pattern: #"番外|花絮|加更|彩蛋|先导|纯享|特辑|特别篇|特別篇|幕后|剧场版|劇場版|OVA|OAD"#,
        options: [.caseInsensitive]
    )
    private static let extraMovieRx = try! NSRegularExpression(
        pattern: #"(?i)剧场版|劇場版|\bThe\s+Movie\b|\bMovie\b"#,
        options: []
    )
    private static let extraSpecialRx = try! NSRegularExpression(
        pattern: #"(?i)番外|花絮|加更|彩蛋|先导|纯享|特辑|特别篇|特別篇|幕后|\b(?:OVA|OAD|SP|Special|Bonus|Extra|PV|NCOP|NCED|CM)\b"#,
        options: []
    )
    private static let extraNumRx = try! NSRegularExpression(
        pattern: #"(?i)(?:SP|OVA|OAD|特别篇|特別篇|番外|花絮|加更|彩蛋|第)\s*0*(\d{1,3})"#
    )
    private static let langTokenRx = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[._\-\s])(chs|cht|zh|zh-cn|zh-tw|sc|tc|简体|繁体|简繁|双语|eng|en|jpn|ja|kor|ko|forced|default)(?:$|[._\-\s])"#
    )

    private static func aid() -> String { String(UUID().uuidString.prefix(8)) }

    private static func matches(_ rx: NSRegularExpression, _ s: String) -> Bool {
        let ns = s as NSString
        return rx.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) != nil
    }

    public static func extraKind(of stem: String) -> String? {
        if matches(extraMovieRx, stem) { return "movie" }
        if matches(extraSpecialRx, stem) { return "special" }
        return nil
    }

    public static func extraNumber(of stem: String) -> Int? {
        let ns = stem as NSString
        guard let m = extraNumRx.firstMatch(in: stem, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return Int(ns.substring(with: m.range(at: 1)))
    }

    public static func langSuffix(of stem: String) -> String {
        let ns = stem as NSString
        let hits = langTokenRx.matches(in: stem, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)).lowercased() }
        var seen = Set<String>()
        return hits.filter { seen.insert($0).inserted }.joined(separator: ".")
    }

    public static func companionSuffix(fileName: String, videoBase: String) -> String? {
        let lowerFile = fileName.lowercased()
        let lowerBase = videoBase.lowercased()
        guard lowerFile.hasPrefix(lowerBase), lowerFile.count > lowerBase.count else { return nil }
        let idx = fileName.index(fileName.startIndex, offsetBy: videoBase.count)
        let tail = String(fileName[idx...])
        guard let first = tail.first, first == "." || first == "-" else { return nil }
        return tail
    }

    /// 目标文件名防冲突占用（1:1 对标 Android `Naming.claim`）。
    public static func claimName(_ want: String, currentName: String, taken: inout Set<String>) -> String? {
        let low = want.lowercased()
        if low == currentName.lowercased() {
            taken.insert(low)
            return want
        }
        if taken.contains(low) { return nil }
        taken.insert(low)
        return want
    }

    /// 目标名冲突时保留真实源文件，禁止把它当作已改名、可移动或可清理的视频。
    static func conflictingEpisode(
        _ entry: CloudEntry, parentId: String?, groupId: String, showId: Int,
        season: Int, episode: Int, target: String, flags: inout [String]
    ) -> PlanAction {
        let reason = "命名冲突：「\(entry.fileName)」的目标名「\(target)」已被占用，请核对季集编号或命名规则后重新扫描"
        flags.append(reason)
        return PlanAction(
            id: aid(), op: "unmatched", groupId: groupId, fileId: entry.fileId, parentId: parentId,
            oldName: entry.fileName, newName: "", destParentId: nil, destRef: nil,
            kind: "file", mediaKind: "tv", tmdbId: showId, season: season, episode: episode, artworkUrl: nil,
            selected: false, enabled: false, blocked: reason, done: false, error: nil, note: reason
        )
    }

    // MARK: - 1. BDMV 原盘外层目录保护（1:1 对标 planBdmvFolder）

    public static func planBdmvFolder(
        folder: CloudEntry,
        items: [CloudEntry],
        driveRootId: String,
        tmdb: any ScannerTmdbProvider,
        actions: inout [PlanAction],
        groups: inout [PlanGroup],
        flags: inout [String],
        rootTaken: inout Set<String>,
        forced: MatchInfo?
    ) async -> Int {
        let doneId = MediaParser.tmdbHint(folder.fileName)?.id
        let candidate: MatchInfo?
        if let forced {
            candidate = forced
        } else {
            candidate = await tmdb.matchedMovie(stem: folder.fileName, fallbackNames: [], fallbackId: doneId)
        }
        let gid = candidate.map { "\($0.kind)-\($0.id)-\(folder.fileId)" } ?? "unmatched-\(folder.fileId)"
        guard let candidate else {
            groups.append(PlanGroup(
                id: gid, kind: "unmatched", tmdbId: nil, title: folder.fileName, year: "",
                posterPath: nil, folderId: folder.fileId, folderName: folder.fileName,
                folderNewName: nil, rating: nil, confidence: nil,
                note: "BDMV 原盘目录未匹配 TMDB（内部结构受保护）", warn: nil, actionIds: []
            ))
            flags.append("BDMV 目录「\(folder.fileName)」未匹配 TMDB，保持原样")
            return 0
        }

        let info = await tmdb.preparedForNaming(candidate)
        await Scanner.didRecognize(info, folder: folder)
        let target = StandardNaming.folderName(title: info.folderTitle, year: info.year, tmdbId: info.id, isTv: info.kind == "tv")
        var ids: [String] = []
        if target != folder.fileName {
            if rootTaken.contains(target.lowercased()) && target.lowercased() != folder.fileName.lowercased() {
                flags.append("BDMV 目标目录「\(target)」已被占用，「\(folder.fileName)」保持不变")
            } else {
                let id = aid()
                actions.append(PlanAction(
                    id: id, op: "rename", groupId: gid, fileId: folder.fileId,
                    parentId: folder.parentFileId ?? driveRootId,
                    oldName: folder.fileName, newName: target, destParentId: nil, destRef: nil, destLabel: nil,
                    kind: "folder", mediaKind: info.kind, tmdbId: info.id,
                    season: nil, episode: nil, artworkUrl: nil,
                    selected: true, enabled: true, blocked: nil, done: false, error: nil,
                    note: "BDMV 原盘：仅重命名外层目录，保护内部结构"
                ))
                ids.append(id)
                rootTaken.insert(target.lowercased())
            }
        }
        groups.append(PlanGroup(
            id: gid, kind: info.kind, tmdbId: info.id,
            collectionId: info.collectionId, collectionName: info.collectionName,
            title: info.title, year: info.year, posterPath: info.posterPath,
            folderId: folder.fileId, folderName: folder.fileName,
            folderNewName: (target != folder.fileName && !ids.isEmpty) ? target : nil,
            rating: info.rating, confidence: forced != nil ? "手动" : "高",
            note: "BDMV 原盘（仅改外层目录，内部结构保持原样）", warn: nil, actionIds: ids, genreIds: info.genreIds ?? [],
            originalTitle: info.originalTitle, originalLanguage: info.originalLanguage,
            titleTranslations: info.titleTranslations
        ))
        return 1
    }

    // MARK: - 2. 作品目录总分发（1:1 对标 planTitleFolder）

    public static func planTitleFolder(
        folder: CloudEntry,
        items: [CloudEntry],
        drive: any CloudDrive,
        tmdb: any ScannerTmdbProvider,
        visited: inout Set<String>,
        dirPathMap: inout [String: String],
        actions: inout [PlanAction],
        groups: inout [PlanGroup],
        flags: inout [String],
        rootTaken: inout Set<String>,
        forced: MatchInfo? = nil,
        remembered: MatchInfo? = nil,
        strategy: EpisodeStrategy = .original,
        episodeGroupId: String? = nil,
        episodeGroupName: String? = nil,
        manualSeason: Int? = nil,
        hooks: ScannerTvAndBdmvHooks
    ) async throws -> Int {
        try await ScanPauseGate.checkpoint()
        guard visited.insert(folder.fileId).inserted else { return 0 }
        if StandardNaming.isBdmvRoot(directChildDirNames: items.filter { $0.isDir }.map { $0.fileName }) {
            return await planBdmvFolder(
                folder: folder, items: items, driveRootId: drive.rootId, tmdb: tmdb,
                actions: &actions, groups: &groups, flags: &flags, rootTaken: &rootTaken, forced: forced
            )
        }

        let maxReads = DriveRateProfile.forDrive(drive).maxConcurrentReads
        let tree = try await ScannerTreeEngine.buildTree(
            folder: folder,
            items: items,
            descend: forced?.kind != "movie",
            maxDepth: 3,
            flags: &flags,
            visited: visited,
            dirPathMap: &dirPathMap,
            maxConcurrentReads: maxReads,
            list: { fid in try await drive.list(folderId: fid) }
        )
        for node in tree.dropFirst() { visited.insert(node.id) }

        let allVideos = tree.flatMap { n in n.items.filter { ScannerTreeEngine.isVideo($0) } }
        if allVideos.isEmpty {
            flags.append("「\(folder.fileName)」没有视频文件，跳过")
            return 0
        }

        let match0 = forced ?? remembered
        let folderHint = MediaParser.tmdbHint(folder.fileName)
        let distinctFileHints = Array(Set(allVideos.compactMap { v -> String? in
            guard let h = MediaParser.tmdbHint(v.fileName) else { return nil }
            return "\(h.kind ?? "")|\(h.id)"
        }))
        let fileHint: (kind: String?, id: Int)? = distinctFileHints.count == 1
            ? MediaParser.tmdbHint(allVideos.first(where: { MediaParser.tmdbHint($0.fileName) != nil })?.fileName ?? "")
            : nil
        let tagHint = folderHint ?? fileHint

        // “加更上 / 加更下”也会命中电影分段标记，不能盖过各自的 SxxEyy。
        let isMultiPartMovie = allVideos.count >= 2 && allVideos.allSatisfy {
            let stem = MediaParser.splitNameExt($0.fileName).0
            return EditionParser.parseStackPart(stem) != nil && !matches(explicitEpisodeRx, stem) && !VarietyTag.suggestsTV(stem)
        }
        let hasSeasonSubdir = tree.count > 1 && tree.dropFirst().contains(where: { ScannerTreeEngine.seasonOfDir($0.entry.fileName) != nil })
        let varietyFolder = PreviewFilter.isVariety(name: dirPathMap[folder.fileId] ?? folder.fileName)
        let hasEpisodeVideo = allVideos.contains(where: {
            MediaParser.parse(MediaParser.splitNameExt($0.fileName).0).episode != nil || VarietyTag.suggestsTV($0.fileName)
                || (varietyFolder && VarietyTag.date($0.fileName) != nil)
        })

        var resolvedIsTv: Bool
        if let match0 {
            resolvedIsTv = match0.kind == "tv"
        } else if tagHint?.kind == "tv" {
            resolvedIsTv = true
        } else if tagHint?.kind == "movie" || isMultiPartMovie {
            resolvedIsTv = false
        } else {
            resolvedIsTv = hasSeasonSubdir || hasEpisodeVideo
            if !resolvedIsTv, tree.count == 1, allVideos.count >= 3,
               InstallmentHint(MediaParser.parse(folder.fileName)).number != nil,
               !numberedSeason(allVideos.map(\.fileName)).isEmpty {
                resolvedIsTv = true
            }
        }

        // 不把 01、02 等集号分别当作电影片名。保留全部源文件，确认前不建立任何整理或归档动作。
        if match0 == nil, !resolvedIsTv, !isMultiPartMovie, tree.count == 1,
           folder.fileId != drive.rootId, !items.contains(where: \.isDir),
           !suspectedEpisodes(folder: folder.fileName, files: allVideos.map(\.fileName)).isEmpty {
            let reason = "疑似剧集，检测到连续编号的 \(allVideos.count) 个文件，请确认剧名和季号"
            return pendingShow(folder: folder, videos: allVideos, reason: reason, actions: &actions, groups: &groups)
        }

        let doneId = folderHint?.id ?? tagHint?.id
        // 纯 TMDB 标签目录（无片名且未写 tv/movie 前缀）：按电影查不到时自动尝试按剧集 ID 查询
        if match0 == nil && !resolvedIsTv, let doneId, tagHint?.kind == nil,
           TitleDeobfuscator.extract(folder.fileName).queries.isEmpty {
            try await ScanPauseGate.checkpoint()
            let asMovie = await tmdb.movieInfo(id: doneId)
            if asMovie == nil {
                try await ScanPauseGate.checkpoint()
                let (asTv, _) = await tmdb.show(names: [], fixedId: doneId)
                if asTv != nil { resolvedIsTv = true }
            }
        }

        let startIdx = actions.count
        if resolvedIsTv {
            let parentName = dirPathMap[folder.fileId]?.split(separator: "/").dropLast().last.map(String.init)
            return try await planTvFolder(
                folder: folder, tree: tree, allVideos: allVideos, drive: drive, tmdb: tmdb,
                actions: &actions, groups: &groups, flags: &flags, rootTaken: &rootTaken,
                forced: forced, remembered: remembered, doneId: doneId, startIdx: startIdx,
                strategy: strategy, episodeGroupId: episodeGroupId, episodeGroupName: episodeGroupName,
                parentName: parentName, manualSeason: manualSeason, hooks: hooks
            )
        } else {
            return try await hooks.planMovieFolder(
                folder, tree, allVideos, &actions, &groups, &flags, &rootTaken, forced, remembered, doneId
            )
        }
    }

    // MARK: - 3. 剧集多季混排 10 步规划器（1:1 对标 planTvFolder）

    public static func planTvFolder(
        folder: CloudEntry,
        tree: [ScanTreeNode],
        allVideos: [CloudEntry],
        drive: any CloudDrive,
        tmdb: any ScannerTmdbProvider,
        actions: inout [PlanAction],
        groups: inout [PlanGroup],
        flags: inout [String],
        rootTaken: inout Set<String>,
        forced: MatchInfo?,
        remembered: MatchInfo?,
        doneId: Int?,
        startIdx: Int,
        strategy: EpisodeStrategy = .original,
        episodeGroupId: String? = nil,
        episodeGroupName: String? = nil,
        parentName: String? = nil,
        manualSeason: Int? = nil,
        hooks: ScannerTvAndBdmvHooks
    ) async throws -> Int {
        let root = tree[0]
        // 单扫季目录和再次匹配共用一条规划路径，季目录本身就是目标位置。
        var seasonRoot = tree.count == 1 ? ScannerTreeEngine.seasonOfDir(folder.fileName).flatMap { $0 > 0 ? $0 : nil } : nil
        var names = seasonRoot == nil ? [folder.fileName] : []
        if seasonRoot != nil, let parentName, !ScannerTreeEngine.isCategoryDir(parentName) { names.append(parentName) }
        if let firstVid = allVideos.first {
            names.append(MediaParser.splitNameExt(firstVid.fileName).0)
        }
        var matchedBy = -1
        let fileIds = Array(Set(allVideos.compactMap { MediaParser.tmdbHint($0.fileName)?.id }))
        let parentHint = seasonRoot == nil ? nil : parentName.flatMap { MediaParser.tmdbHint($0)?.id }
        let hintId = doneId ?? parentHint ?? (fileIds.count == 1 ? fileIds[0] : nil)

        let candidate: MatchInfo?
        if let forced {
            candidate = forced
        } else if let remembered {
            candidate = remembered
        } else {
            try await ScanPauseGate.checkpoint()
            let (m, idx) = await tmdb.show(names: names, fixedId: hintId)
            matchedBy = idx
            // 子目录可能只写了「二」或季名。只有上级剧名和 TMDB 的季表都能验证才借用上级。
            if m == nil, hintId == nil, seasonRoot == nil, tree.count == 1, let parentName,
               !ScannerTreeEngine.isCategoryDir(parentName), !FolderContextResolver.isGenericContainer(parentName),
               let parent = await tmdb.show(names: [parentName], fixedId: nil).0,
               InstallmentHint(MediaParser.parse(parentName)).matches(parent),
               let season = InstallmentHint(MediaParser.parse(folder.fileName)).seasonDirectory(
                    in: await tmdb.seasons(showId: parent.id), show: parent) {
                seasonRoot = season
                candidate = parent
            } else {
                candidate = m
            }
        }

        try await ScanPauseGate.checkpoint()
        guard let candidate else {
            flags.append("剧集「\(folder.fileName)」TMDB 未匹配，整个文件夹未改名")
            return pendingShow(folder: folder, videos: allVideos, actions: &actions, groups: &groups)
        }

        let show = await tmdb.preparedForNaming(candidate)
        await Scanner.didRecognize(show, folder: folder)
        try await ScanPauseGate.checkpoint()
        let gid = "tv-\(show.id)-\(folder.fileId)"
        let folderClean = MediaParser.parse(folder.fileName).cleanTitle
        let titleNorms = [show.title, folderClean].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 2 }
        func stemForExtra(_ stem: String) -> String {
            var acc = stem
            for t in titleNorms {
                acc = acc.replacingOccurrences(of: t, with: " ", options: [.caseInsensitive])
            }
            return acc
        }

        // ① 收集视频：正片 / 特别篇 / 剧场版
        var vids: [ScannerTvVideo] = []
        var movieCands: [ScannerTvVideo] = []
        let seasonIndex = ScanSeasonIndex(show: show, seasons: await tmdb.seasons(showId: show.id))
        try await ScanPauseGate.checkpoint()
        var sourceYears = Set<Int>()
        var hints: [String: Int] = [:]
        var directorySeasons: [String: Int] = [:]
        var chapterSeasons: [String: (label: String, season: Int)] = [:]
        for node in tree {
            let number = node.chain().compactMap { ScannerTreeEngine.seasonOfDir($0.entry.fileName) }.first
                ?? (node.parent === root ? ScannerTreeEngine.versionSeason(node.entry.fileName) : nil)
            let inherited = node.parent.flatMap { directorySeasons[$0.id] }
            let directory = InstallmentHint(MediaParser.parse(node.entry.fileName))
            let childNumber = node.parent === root ? directory.seasonDirectory(in: seasonIndex.seasons, show: show) : nil
            let resolved = directory.season(in: seasonIndex.seasons, show: show, inferYear: inherited == nil)
            let season = number ?? seasonRoot ?? childNumber ?? resolved ?? inherited
            if let chapter = directory.chapter, directory.number == 1, let resolved, resolved > 1, resolved == season {
                chapterSeasons[node.id] = (chapter.label, resolved)
            }
            directorySeasons[node.id] = season
            if let season {
                for entry in node.items where ScannerTreeEngine.isVideo(entry) { hints[entry.fileId] = season }
            }
        }
        // 只有季号、连续编号及 TMDB 全季集数都能相互印证，才自动接纳纯数字集名。
        let completeSeason = seasonIndex.seasons.contains {
            $0.number > 0 && $0.number == directorySeasons[root.id] && $0.count == allVideos.count
        }
        let numbered = tree.count == 1 && (forced != nil || completeSeason) ? numberedSeason(allVideos.map(\.fileName)) : [:]
        let variety = await VarietyEpisodes.resolve(allVideos, hints: hints, show: show.id, tmdb: tmdb)
        // 综艺已按期号或播出表核对，不再自动套用全局拆并季。作品手动选择仍优先。
        let isVariety = !variety.isEmpty || PreviewFilter.isVariety(genreIds: show.genreIds ?? [],
            name: "\(show.title) \(folder.fileName) \(parentName ?? "")")
        let strategy: EpisodeStrategy = forced == nil && isVariety ? .original : strategy
        for n in tree {
            let hint = directorySeasons[n.id]
            for f in n.items where ScannerTreeEngine.isVideo(f) {
                try await ScanPauseGate.checkpoint()
                let (stem, ext) = MediaParser.splitNameExt(f.fileName)
                let normalizedEntry = f.parentFileId == nil
                    ? CloudEntry(fileId: f.fileId, fileName: f.fileName, isDir: f.isDir, size: f.size, parentFileId: n.id, etag: f.etag, contentHash: f.contentHash, hashAlgorithm: f.hashAlgorithm)
                    : f
                let v = ScannerTvVideo(entry: normalizedEntry, node: n, stem: stem, ext: ext)
                if let decision = variety[f.fileId] {
                    guard let season = decision.season, let episode = decision.episode else {
                        actions.append(decision.review(f, parent: n.id, gid: gid, show: show.id, flags: &flags))
                        continue
                    }
                    v.season = season
                    v.episode = episode
                    v.varietyNote = decision.note
                    vids.append(v)
                    continue
                }
                let parsed = MediaParser.parse(stem)
                let s2 = stemForExtra(stem)
                var extra = extraKind(of: s2)
                // S03E49.第12期加更上 和 S03E50.第12期加更下 是两个独立编号。
                // 只有文件名自身给出明确的正季季集号时，才覆盖中文特别篇关键词。
                if extra != nil, let ps = parsed.season, ps > 0,
                   !matches(cnExtraRx, s2) || hasExplicitRegularEpisode(stem, season: ps, episode: parsed.episode) {
                    extra = nil
                }
                if parsed.episodeEnd != nil && (strategy != .original || episodeGroupId != nil || extra != nil || hint == 0) {
                    let note = "多集文件暂不自动映射剧集策略或特别篇，请使用默认策略并核实季集编号"
                    flags.append("\(note)：\(f.fileName)")
                    actions.append(PlanAction(
                        id: aid(), op: "unmatched", groupId: gid, fileId: f.fileId, parentId: n.id,
                        oldName: f.fileName, newName: "", destParentId: nil, destRef: nil,
                        kind: "file", mediaKind: "tv", tmdbId: show.id, season: parsed.season,
                        episode: parsed.episode, artworkUrl: nil, selected: false, done: false, error: nil, note: note
                    ))
                    continue
                }
                if extra == "movie" && parsed.episode == nil {
                    movieCands.append(v)
                    continue
                } else if extra != nil || hint == 0 {
                    v.special = true
                    v.season = 0
                    v.number = (parsed.season == 0 ? parsed.episode : nil) ?? extraNumber(of: stem)
                } else if let epNum = parsed.episode ?? numbered[f.fileName] {
                    if let manualSeason {
                        v.season = manualSeason
                    } else if parsed.season == 1, let chapter = chapterSeasons[n.id],
                              parsed.cleanTitle.isEmpty || SeasonChapter(parsed)?.label == chapter.label {
                        v.season = chapter.season
                    } else {
                        v.season = seasonIndex.resolve(parsed, folder: hint) ?? 1
                    }
                    if let year = parsed.year { sourceYears.insert(year) }
                    v.episode = epNum
                    v.episodeEnd = parsed.episodeEnd
                } else {
                    flags.append("剧集文件认不出集数，未改名：\(f.fileName)")
                    actions.append(PlanAction(
                        id: aid(), op: "unmatched", groupId: gid, fileId: f.fileId, parentId: n.id,
                        oldName: f.fileName, newName: "", destParentId: nil, destRef: nil, destLabel: nil,
                        kind: "file", mediaKind: nil, tmdbId: nil, season: nil, episode: nil, artworkUrl: nil,
                        selected: false, enabled: true, blocked: nil, done: false, error: nil, note: "无集数"
                    ))
                    continue
                }
                vids.append(v)
            }
        }

        // ② 剧场版：按电影匹配 TMDB，命中则在剧集旁边建电影目录，未命中降级为特别篇
        for v in movieCands {
            try await ScanPauseGate.checkpoint()
            let parent = folder.parentFileId
            let qClean = MediaParser.parse(v.stem).cleanTitle
            let q = qClean.isEmpty ? show.title : qClean
            var info: MatchInfo?
            if parent != nil, let movie = await tmdb.matchedMovie(stem: q, fallbackNames: [v.stem], fallbackId: nil) {
                info = await tmdb.preparedForNaming(movie)
            }
            let folderName = info.map { StandardNaming.folderName(title: $0.folderTitle, year: $0.year, tmdbId: $0.id, isTv: $0.kind == "tv") }
            if let info, let parent, let folderName, !rootTaken.contains(folderName.lowercased()) {
                await Scanner.didRecognize(info, folder: folder, file: v.entry, distinctFile: true)
                try await hooks.planExtraMovie(v, info, folderName, parent, show, &actions, &groups, &flags)
                rootTaken.insert(folderName.lowercased())
            } else {
                v.special = true
                v.season = 0
                v.number = extraNumber(of: v.stem)
                vids.append(v)
            }
        }

        let sourceSeasons = Set(vids.filter { !$0.special }.map(\.season))
        // ③ 特别篇编号 + 剧集组 / 分季策略映射
        let sp = vids.filter { $0.special }.sorted { a, b in
            let na = a.number ?? Int.max
            let nb = b.number ?? Int.max
            return na != nb ? na < nb : a.entry.fileName < b.entry.fileName
        }
        let nums = sp.compactMap { $0.number }
        let useOwn = nums.count == sp.count && Set(nums).count == nums.count && nums.allSatisfy { $0 > 0 }
        for (i, v) in sp.enumerated() {
            v.episode = useOwn ? (v.number ?? (i + 1)) : (i + 1)
        }

        let groupMap: [EpisodeMapping.EpisodeKey: EpisodeMapping.EpisodeKey]
        if let egId = episodeGroupId {
            try await ScanPauseGate.checkpoint()
            groupMap = await tmdb.episodeGroupMap(groupId: egId)
            if groupMap.isEmpty {
                flags.append("剧集组「\(episodeGroupName ?? egId)」数据不可用，已按默认播出顺序编号：\(folder.fileName)")
            }
        } else {
            groupMap = [:]
        }

        if !groupMap.isEmpty {
            let original = vids.map { EpisodeMapping.EpisodeKey(season: $0.season, episode: $0.episode) }
            let mapped = EpisodeStrategyMapper.mapWithGroup(episodes: original, groupMap: groupMap)
            for i in vids.indices {
                vids[i].season = mapped[i].season
                vids[i].episode = mapped[i].episode
                vids[i].metadataSeason = original[i].season
                vids[i].metadataEpisode = original[i].episode
            }
        } else if strategy != .original {
            try await ScanPauseGate.checkpoint()
            let counts = await tmdb.seasonCounts(showId: show.id)
            let original = vids.map { EpisodeMapping.EpisodeKey(season: $0.season, episode: $0.episode) }
            do {
                let mapped = try EpisodeStrategyMapper.map(strategy: strategy, episodes: original, seasonCounts: counts)
                let metadata: [EpisodeMapping.EpisodeKey]
                switch strategy {
                case .merge:
                    metadata = original
                case .splitAbsolute:
                    metadata = (try? EpisodeStrategyMapper.map(strategy: .splitSequential, episodes: original, seasonCounts: counts)) ?? mapped
                default:
                    metadata = mapped
                }
                for i in vids.indices {
                    vids[i].season = mapped[i].season
                    vids[i].episode = mapped[i].episode
                    vids[i].metadataSeason = metadata[i].season
                    vids[i].metadataEpisode = metadata[i].episode
                }
            } catch {
                flags.append("剧集「\(folder.fileName)」\(error.localizedDescription)，已保持原集序策略")
            }
        }

        let usedSeasons = Set(vids.map { $0.season })

        // ④ 季文件夹：已有季目录占位 -> 单季杂目录直接改名 -> 缺失季目录创建 mkdir
        let holders = tree.filter { $0.parent === root }
        var targets: [Int: ScannerSeasonTarget] = [:]

        for h in holders {
            guard let n = ScannerTreeEngine.seasonOfDir(h.entry.fileName) else { continue }
            if (strategy != .original || !groupMap.isEmpty) && !usedSeasons.contains(n) { continue }
            if targets[n] != nil { continue }
            let want = StandardNaming.seasonDirName(n)
            targets[n] = ScannerSeasonTarget(season: n, label: want, dirId: h.id, mkdirId: nil)
            // 空季没有视频动作可推导目录 ID；仍需让其他来源复用这个已存在的季目录。
            if h.entry.fileName != want || !usedSeasons.contains(n) {
                actions.append(PlanAction(
                    id: aid(), op: h.entry.fileName == want ? "skip" : "rename", groupId: gid, fileId: h.id, parentId: folder.fileId,
                    oldName: h.entry.fileName, newName: want, destParentId: nil, destRef: nil, destLabel: nil,
                    kind: "folder", mediaKind: nil, tmdbId: nil, season: n, episode: nil, artworkUrl: nil,
                    selected: true, enabled: true, blocked: nil, done: false, error: nil, note: nil
                ))
            }
        }

        for h in holders {
            if targets.values.contains(where: { $0.dirId == h.id }) { continue }
            if ScannerTreeEngine.seasonOfDir(h.entry.fileName) != nil { continue }
            let seasons = Set(vids.filter { $0.node.holder(root: root) === h }.map { $0.season })
            guard seasons.count == 1, let n = seasons.first, targets[n] == nil else { continue }
            let want = StandardNaming.seasonDirName(n)
            if root.items.contains(where: { $0.isDir && $0.fileName.caseInsensitiveCompare(want) == .orderedSame && $0.fileId != h.id }) {
                continue
            }
            targets[n] = ScannerSeasonTarget(season: n, label: want, dirId: h.id, mkdirId: nil)
            let note = n == 0
                ? "这个子文件夹只装着特别篇，直接改名为 \(want)"
                : "这个子文件夹只装着第 \(n) 季的视频，直接改名为季文件夹（不新建、不移动）"
            actions.append(PlanAction(
                id: aid(), op: "rename", groupId: gid, fileId: h.id, parentId: folder.fileId,
                oldName: h.entry.fileName, newName: want, destParentId: nil, destRef: nil, destLabel: nil,
                kind: "folder", mediaKind: nil, tmdbId: nil, season: n, episode: nil, artworkUrl: nil,
                selected: true, enabled: true, blocked: nil, done: false, error: nil, note: note
            ))
        }

        var newSeasonDirs: [Int: (String, String)] = [:]
        let sortedVids = vids.sorted { a, b in
            a.season != b.season ? a.season < b.season : a.episode < b.episode
        }
        for v in sortedVids {
            if let seasonRoot {
                v.target = ScannerSeasonTarget(season: seasonRoot, label: folder.fileName, dirId: root.id, mkdirId: nil)
            } else if let existing = targets[v.season] {
                v.target = existing
            } else {
                let name = StandardNaming.seasonDirName(v.season)
                let mkId = aid()
                actions.append(PlanAction(
                    id: mkId, op: "mkdir", groupId: gid, fileId: nil, parentId: folder.fileId,
                    oldName: "", newName: name, destParentId: nil, destRef: nil, destLabel: nil,
                    kind: "folder", mediaKind: nil, tmdbId: nil, season: v.season, episode: nil, artworkUrl: nil,
                    selected: true, enabled: true, blocked: nil, done: false, error: nil,
                    note: v.season == 0 ? "特别篇需要 \(name) 文件夹（执行阶段创建）" : "散落单集需要季文件夹（执行阶段创建）"
                ))
                newSeasonDirs[v.season] = (mkId, name)
                let created = ScannerSeasonTarget(season: v.season, label: name, dirId: nil, mkdirId: mkId)
                targets[v.season] = created
                v.target = created
            }
        }

        // ⑤ 改名（按目标季文件夹查重）
        var takenBySeason: [Int: Set<String>] = [:]
        func ensureTaken(for t: ScannerSeasonTarget) {
            if takenBySeason[t.season] == nil {
                let existing = tree.first(where: { $0.id == t.dirId })?.items ?? []
                takenBySeason[t.season] = Set(existing.map { $0.fileName.lowercased() })
            }
        }

        var conflictedIds = Set<String>()
        // 季目录优先占名。根目录的同名集先分配备用名，之后仅清除确实参与互补的重叠集。
        let namingOrder = vids.filter { $0.node.id == $0.target?.dirId } + vids.filter { $0.node.id != $0.target?.dirId }
        for v in namingOrder {
            try await ScanPauseGate.checkpoint()
            guard let t = v.target else { continue }
            ensureTaken(for: t)
            let standard = StandardNaming.episodeFileBase(
                title: show.fileTitle,
                season: v.season,
                episode: v.episode,
                episodeEnd: v.episodeEnd,
                tmdbId: show.id,
                fileStem: v.stem,
                releaseDirName: folder.fileName,
                year: show.year
            ) + EpisodeConflictReview.suffix(v.entry.fileId)
            let curName = v.node.id == t.dirId ? v.entry.fileName : ""
            var set = takenBySeason[t.season] ?? []
            var base = set.contains((standard + v.ext).lowercased()) ? PreviewVersions.distinctBase(
                standard, ext: v.ext, original: v.entry.fileName, folder: folder.fileName, media: show.id, actions: actions) : standard
            if v.node === root, let target = t.dirId, target != root.id,
               set.contains((base + v.ext).lowercased()), actions.contains(where: {
                   $0.groupId == gid && $0.parentId == target && $0.kind == "file" && $0.season == v.season &&
                   $0.episode == v.episode && $0.newName.lowercased() == (base + v.ext).lowercased()
               }) {
                base += " - 版本 2"
            }
            guard let claimed = claimName(base + v.ext, currentName: curName, taken: &set) else {
                actions.append(conflictingEpisode(
                    v.entry, parentId: v.node.id, groupId: gid, showId: show.id,
                    season: v.season, episode: v.episode, target: base + v.ext, flags: &flags
                ))
                conflictedIds.insert(v.entry.fileId)
                continue
            }
            takenBySeason[t.season] = set
            v.newName = claimed
            v.newBase = MediaParser.splitNameExt(claimed).0
            let op = claimed == v.entry.fileName ? "skip" : "rename"
            actions.append(PlanAction(
                id: aid(), op: op, groupId: gid, fileId: v.entry.fileId, parentId: v.node.id,
                oldName: v.entry.fileName, newName: claimed, destParentId: nil, destRef: nil, destLabel: nil,
                kind: "file", mediaKind: "tv", tmdbId: show.id, season: v.season, episode: v.episode, artworkUrl: nil,
                selected: true, enabled: true, blocked: nil, done: false, error: nil,
                note: v.special ? String(format: "特别篇 → S00E%02d", v.episode) : v.varietyNote,
                metadataSeason: v.metadataSeason,
                metadataEpisode: v.metadataEpisode
            ))
        }

        // ⑥ 字幕与附属资产跟随
        var subsOf: [String: [(CloudEntry, String)]] = [:]
        for n in tree {
            let local = vids.filter { $0.node === n }
            for s in n.items where ScannerTreeEngine.isSub(s) {
                let (stem, ext) = MediaParser.splitNameExt(s.fileName)
                var matched: ScannerTvVideo? = nil
                var lang = ""

                outer: for useOld in [true, false] {
                    let ordered = local.sorted { (useOld ? $0.stem.count : $0.newBase.count) > (useOld ? $1.stem.count : $1.newBase.count) }
                    for v in ordered {
                        let k = useOld ? v.stem : v.newBase
                        if stem.lowercased().hasPrefix(k.lowercased()) {
                            let rest = String(stem.dropFirst(k.count))
                            if rest.isEmpty || ".-_ ".contains(rest.first!) {
                                matched = v
                                lang = rest.trimmingCharacters(in: CharacterSet(charactersIn: ".-_ ")).replacingOccurrences(of: " ", with: ".")
                                break outer
                            }
                        }
                    }
                }
                if matched == nil {
                    let ep = MediaParser.parse(stem)
                    if let epNum = ep.episode {
                        let tag = VarietyTag.parse(stem)
                        let choices = local.filter {
                            !$0.special && $0.episode == epNum && $0.season == (ep.season ?? $0.season)
                                && (tag == nil || VarietyTag.parse($0.stem) == tag)
                        }
                        if choices.count == 1 { matched = choices[0] }
                    } else if local.count == 1 {
                        matched = local[0]
                    }
                    lang = langSuffix(of: stem)
                }
                guard let m = matched else {
                    flags.append("字幕找不到对应的视频，未改名：\(s.fileName)")
                    continue
                }
                if conflictedIds.contains(m.entry.fileId) { continue }
                guard let t = m.target else { continue }
                ensureTaken(for: t)
                var set = takenBySeason[t.season] ?? []
                let desired = m.newBase + (lang.isEmpty ? "" : ".\(lang)") + ext
                let curName = n.id == t.dirId ? s.fileName : ""
                guard let want = claimName(desired, currentName: curName, taken: &set) else {
                    flags.append("字幕目标名已被占用（命名冲突），未改名：\(s.fileName)")
                    continue
                }
                takenBySeason[t.season] = set
                // 同剧跨目录归并时，已在原季目录且无需改名的字幕也要能跟随视频。
                if want != s.fileName || t.dirId == n.id {
                    actions.append(PlanAction(
                        id: aid(), op: want == s.fileName ? "skip" : "rename", groupId: gid, fileId: s.fileId, parentId: n.id,
                        oldName: s.fileName, newName: want, destParentId: nil, destRef: nil, destLabel: nil,
                        kind: "subtitle", mediaKind: nil, tmdbId: nil, season: m.season, episode: m.episode, artworkUrl: nil,
                        selected: true, enabled: true, blocked: nil, done: false, error: nil, note: nil
                    ))
                }
                subsOf[m.entry.fileId, default: []].append((s, want))
            }
        }

        var companionsOf: [String: [(CloudEntry, String)]] = [:]
        for node in tree {
            for entry in node.items where ScannerTreeEngine.isCompanion(entry) {
                let cands: [(ScannerTvVideo, String)] = vids
                    .filter { $0.node === node && !conflictedIds.contains($0.entry.fileId) }
                    .compactMap { video in
                        let suf = companionSuffix(fileName: entry.fileName, videoBase: video.stem)
                            ?? companionSuffix(fileName: entry.fileName, videoBase: video.newBase)
                        return suf.map { (video, $0) }
                    }
                guard cands.count == 1 else { continue }
                let (video, suffix) = cands[0]
                guard let t = video.target else { continue }
                ensureTaken(for: t)
                let name = video.newBase + suffix
                let set = takenBySeason[t.season] ?? []
                if set.contains(name.lowercased()) && !(t.dirId == node.id && name.caseInsensitiveCompare(entry.fileName) == .orderedSame) {
                    flags.append("附属文件「\(entry.fileName)」目标同名文件已存在，原文件保留，未覆盖")
                    continue
                }
                takenBySeason[t.season, default: []].insert(name.lowercased())
                actions.append(PlanAction(
                    id: aid(), op: name == entry.fileName ? "skip" : "rename", groupId: gid,
                    fileId: entry.fileId, parentId: node.id, oldName: entry.fileName, newName: name,
                    destParentId: nil, destRef: nil, destLabel: nil,
                    kind: "companion", mediaKind: "tv", tmdbId: nil, season: video.season, episode: video.episode, artworkUrl: nil,
                    selected: true, enabled: true, blocked: nil, done: false, error: nil,
                    note: "已有图片 / NFO 跟随对应单集，保留原内容"
                ))
                companionsOf[video.entry.fileId, default: []].append((entry, name))
            }
        }

        // ⑦ 移动：不在目标季目录里的视频（连同字幕及附属素材）移入
        var moved = Set<String>()
        for v in vids where !conflictedIds.contains(v.entry.fileId) {
            guard let t = v.target, t.dirId != v.node.id else { continue }
            let mvNote = "移入 \(t.label)" + (v.node !== root ? "（原在 \(v.node.pathFrom(root: root))）" : "（执行阶段）")
            actions.append(ScannerTreeEngine.makeMoveAction(
                gid: gid, entry: v.entry, fromId: v.node.id, name: v.newName,
                destId: t.dirId, destLabel: t.label, destRef: t.mkdirId, kind: "file",
                note: mvNote, season: v.season, episode: v.episode
            ))
            moved.insert(v.entry.fileId)
            for (s, name) in subsOf[v.entry.fileId] ?? [] {
                actions.append(ScannerTreeEngine.makeMoveAction(
                    gid: gid, entry: s, fromId: v.node.id, name: name,
                    destId: t.dirId, destLabel: t.label, destRef: t.mkdirId, kind: "subtitle",
                    note: "字幕跟随视频移入 \(t.label)", season: v.season, episode: v.episode
                ))
                moved.insert(s.fileId)
            }
            for (entry, name) in companionsOf[v.entry.fileId] ?? [] {
                actions.append(ScannerTreeEngine.makeMoveAction(
                    gid: gid, entry: entry, fromId: v.node.id, name: name,
                    destId: t.dirId, destLabel: t.label, destRef: t.mkdirId, kind: "companion",
                    note: "已有图片 / NFO 跟随单集移入 \(t.label)", season: v.season, episode: v.episode
                ))
                moved.insert(entry.fileId)
            }
        }

        // ⑧ 多余文件夹（默认不勾选删除）
        let keepIds = Set(targets.values.compactMap { $0.dirId })
        ScannerTreeEngine.planLeftovers(
            root: root, tree: tree, keepIds: keepIds, movedIds: moved, gid: gid,
            trashSupportLabel: drive.trashSupport.rawValue, trashBlockedHint: drive.trashSupport == .none ? TrashSupport.none.rawValue : nil, actions: &actions
        )

        // ⑨ 剧集文件夹改名
        var folderTarget = seasonRoot != nil ? folder.fileName : StandardNaming.folderName(title: show.folderTitle, year: show.year, tmdbId: show.id, isTv: true)
        if folderTarget != folder.fileName {
            if rootTaken.contains(folderTarget.lowercased()) && folderTarget.lowercased() != folder.fileName.lowercased() {
                flags.append("文件夹目标名「\(folderTarget)」已被占用，「\(folder.fileName)」保持不变")
                folderTarget = folder.fileName
            } else {
                actions.append(PlanAction(
                    id: aid(), op: "rename", groupId: gid, fileId: folder.fileId, parentId: folder.parentFileId,
                    oldName: folder.fileName, newName: folderTarget, destParentId: nil, destRef: nil, destLabel: nil,
                    kind: "folder", mediaKind: "tv", tmdbId: show.id, season: nil, episode: nil, artworkUrl: nil,
                    selected: true, enabled: true, blocked: nil, done: false, error: nil, note: nil
                ))
                rootTaken.remove(folder.fileName.lowercased())
                rootTaken.insert(folderTarget.lowercased())
            }
        } else {
            actions.append(PlanAction(
                id: aid(), op: "skip", groupId: gid, fileId: folder.fileId, parentId: folder.parentFileId,
                oldName: folder.fileName, newName: folderTarget, destParentId: nil, destRef: nil, destLabel: nil,
                kind: "folder", mediaKind: nil, tmdbId: nil, season: nil, episode: nil, artworkUrl: nil,
                selected: true, enabled: true, blocked: nil, done: false, error: nil, note: "文件夹已是目标名"
            ))
        }

        // ⑩ 海报 / NFO 规划与分组汇总
        let seasonDirsAfter = targets.values.compactMap { t -> CloudEntry? in
            guard let dirId = t.dirId else { return nil }
            return CloudEntry(fileId: dirId, fileName: t.label, isDir: true, parentFileId: folder.fileId)
        }
        let virtualItems = root.items.filter { !$0.isDir } + seasonDirsAfter
        let dirItems = Dictionary(tree.map { ($0.id, $0.items) }, uniquingKeysWith: { _, last in last })
        if seasonRoot == nil {
            hooks.planArtwork(folder.fileId, folder.fileName, show, gid, &actions, virtualItems, newSeasonDirs, dirItems)
        }

        let mismatch = seasonRoot == nil && forced == nil && remembered == nil && matchedBy > 0 && ScannerHeuristics.folderTitleMismatch(folderName: folder.fileName, matchedTitle: show.title, matchedOriginal: show.originalTitle)
        let conf: String
        if forced != nil { conf = "手动" }
        else if remembered != nil { conf = "历史" }
        else if doneId != nil || matchedBy == 0 { conf = "高" }
        else if mismatch { conf = "低" }
        else { conf = "中" }

        let warn = mismatch ? "文件夹名与文件名不一致：按文件名匹配到《\(show.title)》" : nil
        if let warn { flags.append("「\(folder.fileName)」\(warn)，请确认或点分组重新匹配") }

        let ids = actions[startIdx..<actions.count].filter { $0.groupId == gid }.map { $0.id }
        var noteParts: [String] = []
        let spCount = vids.filter { $0.special }.count
        if spCount > 0 { noteParts.append("特别篇 \(spCount) 个 → \(StandardNaming.seasonDirName(0))") }
        if !movieCands.isEmpty { noteParts.append("剧场版 \(movieCands.count) 个") }
        if let egName = episodeGroupName, !groupMap.isEmpty { noteParts.append("按剧集组「\(egName)」编号") }

        groups.append(PlanGroup(
            id: gid, kind: "tv", tmdbId: show.id,
            title: show.title, year: show.year, posterPath: show.posterPath,
            folderId: folder.fileId, folderName: folder.fileName,
            folderNewName: folderTarget != folder.fileName ? folderTarget : nil,
            rating: show.rating, confidence: conf,
            note: noteParts.isEmpty ? nil : noteParts.joined(separator: " · "),
            warn: warn, actionIds: ids,
            episodeStrategy: strategy.rawValue,
            episodeGroupId: episodeGroupId,
            episodeGroupName: episodeGroupName,
            genreIds: show.genreIds ?? [],
            originalTitle: show.originalTitle, originalLanguage: show.originalLanguage,
            titleTranslations: show.titleTranslations
        ))
        groups[groups.count - 1].verifiedSeasonDirectory = seasonRoot
        seasonIndex.attach(to: &groups[groups.count - 1], numbers: sourceSeasons, years: sourceYears,
                           manual: forced != nil || remembered != nil)
        return allVideos.count
    }
}

/// 仅在用户确认的本次重规划中附加版本名。字幕和移动步骤沿用同一个命名结果。
enum EpisodeConflictReview {
    /// 版本名按已核对的文件身份保存。来源序号只在当前表单内有效。
    struct Resolution: Codable, Hashable, Sendable {
        let labels: [String: String]
        let onlyLabel: String?
        let moveCopies: Bool

        var archiveNotice: String? {
            onlyLabel.map { "仅重命名「" + $0 + "」，不移动整个作品目录" }
        }

        func permits(_ action: PlanAction) -> Bool {
            guard let onlyLabel else { return true }
            return action.op == "rename" && action.kind == "file" && labels[action.fileId ?? ""] == onlyLabel
        }
    }

    @TaskLocal static var suffixes: [String: String] = [:]

    static func suffix(_ id: String) -> String {
        suffixes[id].map { " - " + $0 } ?? ""
    }

    struct Batch {
        struct Row: Identifiable {
            let file: PlanAction
            let target: String
            let slot: Int
            var id: String { file.fileId! }
        }
        let rows: [Row]
        let count: Int
        let slots: [Int]

        init(_ actions: [PlanAction]) {
            let files = PreviewVersions.videoActions(actions).filter { $0.fileId != nil && !$0.done }
            let pending = files.filter { $0.op == "unmatched" && $0.blocked?.hasPrefix("命名冲突：") == true }
            count = pending.count
            var targets: [String: String] = [:]
            for file in pending {
                let prefix = "命名冲突：「\(file.oldName)」的目标名「"
                guard let reason = file.blocked, reason.hasPrefix(prefix),
                      let end = reason.range(of: "」已被占用", options: .backwards),
                      end.lowerBound >= reason.index(reason.startIndex, offsetBy: prefix.count) else { continue }
                let target = String(reason[..<end.lowerBound].dropFirst(prefix.count))
                targets[file.fileId!] = target
                for peer in files where peer.season == file.season && peer.episode == file.episode &&
                    peer.newName.lowercased() == target.lowercased() {
                    targets[peer.fileId!] = target
                }
            }
            let peers = files.filter { targets[$0.fileId!] != nil }
            let groups = Dictionary(grouping: peers) { $0.parentId ?? "" }
            var result: [Row] = []
            var offset = 0
            for parent in groups.keys.sorted() {
                let batches = Dictionary(grouping: groups[parent]!) { targets[$0.fileId!]!.lowercased() }
                for batch in batches.values {
                    let ordered = batch.sorted { ($0.oldName, $0.fileId!) < ($1.oldName, $1.fileId!) }
                    for (index, file) in ordered.enumerated() {
                        result.append(Row(file: file, target: targets[file.fileId!]!, slot: offset + index + 1))
                    }
                }
                offset += batches.values.map(\.count).max() ?? 0
            }
            rows = result.sorted { ($0.file.season ?? 0, $0.file.episode ?? 0, $0.slot) < ($1.file.season ?? 0, $1.file.episode ?? 0, $1.slot) }
            slots = Array(Set(rows.map(\.slot))).sorted()
        }

        func labels(_ names: [Int: String]) throws -> [String: String] {
            let values = slots.map { (names[$0] ?? "版本\($0)").trimmingCharacters(in: .whitespacesAndNewlines) }
            guard count > 0, rows.filter({ $0.file.op == "unmatched" }).count == count,
                  Set(values.map { $0.lowercased() }).count == slots.count,
                  values.allSatisfy({ !$0.isEmpty && $0.count <= 32 && $0.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)) == nil })
            else { throw DriveError.invalidInput("请检查版本名称，使用不同的名称且不含路径符号") }
            let labels = Dictionary(uniqueKeysWithValues: zip(slots, values))
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, labels[$0.slot]!) })
        }
    }
}

extension EpisodeConflictReview {
    /// 调用方已核对新旧快照的文件身份。只对同一账号、目录、作品、季集和冲突来源复用选择。
    static func replay(plan: ScrapePlan, group: PlanGroup, previous: ScrapePlan, oldGroup: PlanGroup,
                       drive: any CloudDrive, policies: DefaultPolicies,
                       provider: (any ScannerTmdbProvider)?) async throws -> ScrapePlan {
        guard let saved = oldGroup.episodeResolution, !oldGroup.needsManualMatchReview,
              previous.accountId == drive.accountId, previous.provider == drive.kind.rawValue,
              previous.scanBinding == drive.approvalBinding, group.folderId == oldGroup.folderId,
              group.kind == "tv", group.tmdbId == oldGroup.tmdbId,
              group.episodeStrategy == oldGroup.episodeStrategy, group.episodeGroupId == oldGroup.episodeGroupId,
              group.confirmReasons.allSatisfy({ $0.hasPrefix("命名冲突：") }) else { return plan }
        let current = plan.actions.filter { $0.groupId == group.id }
        guard !current.contains(where: { $0.duplicateEvidence != nil }) else { return plan }
        let batch = Batch(current)
        guard batch.count > 0, Set(batch.rows.map(\.id)) == Set(saved.labels.keys) else { return plan }
        let reserved = Set(previous.submittedActionIds ?? [])
        let old = PreviewVersions.videoActions(previous.actions.filter { $0.groupId == oldGroup.id })
        let before = Dictionary(uniqueKeysWithValues: old.compactMap { action in action.fileId.map { ($0, action) } })
        guard previous.scanListings != nil else { return plan }
        var names: [Int: String] = [:]
        for row in batch.rows {
            guard let prior = before[row.id], !prior.done, !reserved.contains(prior.id),
                  prior.oldName == row.file.oldName, prior.parentId == row.file.parentId,
                  prior.season == row.file.season, prior.episode == row.file.episode,
                  let label = saved.labels[row.id], names[row.slot] == nil || names[row.slot] == label else { return plan }
            names[row.slot] = label
        }
        let onlySlot = saved.onlyLabel.flatMap { label in names.first { $0.value == label }?.key }
        guard saved.onlyLabel == nil || onlySlot != nil else { return plan }
        var input = plan
        input.scanBinding = drive.approvalBinding
        var settings = policies
        settings.autoMoveConfirmedDuplicates = settings.autoMoveConfirmedDuplicates && saved.moveCopies
        // 原始名称重新参与占用检查。归档由扫描器在所有作品校验完成后统一规划。
        return try await preview(plan: input, group: group, drive: drive, names: names, policies: settings,
                                 onlySlot: onlySlot, provider: provider, planAdaptiveArchive: false)
    }

    static func preview(plan: ScrapePlan, group: PlanGroup, drive: any CloudDrive,
                        names: [Int: String], policies: DefaultPolicies, onlySlot: Int? = nil,
                        provider: (any ScannerTmdbProvider)? = nil, planAdaptiveArchive: Bool = true) async throws -> ScrapePlan {
        guard drive.accountId == plan.accountId, drive.kind.rawValue == plan.provider,
              (plan.scanBinding ?? "") == drive.approvalBinding,
              let show = group.tmdbId, show > 0, group.kind == "tv", plan.groups.contains(group)
        else { throw DriveError.invalidInput("请核对网盘连接并重新扫描") }
        let old = plan.actions.filter { $0.groupId == group.id }
        let submitted = Set(plan.submittedActionIds ?? [])
        guard !old.contains(where: { $0.done || submitted.contains($0.id) || $0.duplicateEvidence != nil }),
              !group.confirmReasons.contains(where: { !$0.contains("命名冲突") })
        else { throw DriveError.invalidInput("请先核对其他待确认项或已提交的操作") }
        let batch = Batch(old)
        let labels = try batch.labels(names)
        let info = MatchInfo(kind: "tv", id: show, title: group.title, year: group.year,
            posterPath: group.posterPath, originalTitle: group.originalTitle, rating: group.rating,
            genreIds: group.genreIds, originalLanguage: group.originalLanguage, titleTranslations: group.titleTranslations)
        let snapshot = ScanSnapshotDrive(drive)
        // 冲突门禁将常规操作和目录归档一起取消勾选。只在临时输入上解除这次自动取消，
        // 避免文件重规划和目录重规划分别将其误读为手动取消。原计划在应用之前不变。
        var input = plan
        if group.confirmRequired {
            for i in input.actions.indices where input.actions[i].groupId == group.id {
                let action = input.actions[i]
                if PlanSelection.executable(action), action.kind != "cleanup", action.op != "delete" {
                    input.actions[i].selected = true
                }
            }
        }
        var result = try await $suffixes.withValue(labels) {
            try await Scanner.replanGroup(plan: input, groupId: group.id, info: info, drive: snapshot,
                strategy: EpisodeStrategy(rawValue: group.episodeStrategy), episodeGroupId: group.episodeGroupId,
                episodeGroupName: group.episodeGroupName, tmdbProvider: provider, planAdaptiveArchive: planAdaptiveArchive)
        }
        let fresh = result.actions.filter { $0.groupId == group.id }
        let files = PreviewVersions.videoActions(fresh)
        guard Set(files.compactMap(\.fileId)) == Set(PreviewVersions.videoActions(old).compactMap(\.fileId)),
              batch.rows.allSatisfy({ row in files.contains {
                  $0.fileId == row.id && $0.oldName == row.file.oldName && $0.parentId == row.file.parentId &&
                  $0.season == row.file.season && $0.episode == row.file.episode && $0.op != "unmatched" &&
                  MediaParser.splitNameExt($0.newName).stem.hasSuffix(" - " + labels[row.id]!)
              } }), !files.contains(where: { $0.blocked != nil })
        else { throw DriveError.invalidInput("片源、集号有变化或名称仍被占用，请调整版本名或重新扫描") }
        let reasons = Set(old.compactMap(\.blocked))
        result.flags.removeAll { reasons.contains($0) }
        let onlyLabel = onlySlot.flatMap { slot in
            batch.rows.first { $0.slot == slot }.flatMap { labels[$0.id] }
        }
        guard onlySlot == nil || onlyLabel != nil, let index = result.groups.firstIndex(where: { $0.id == group.id })
        else { throw DriveError.invalidInput("请重新选择版本") }
        let resolution = Resolution(labels: labels, onlyLabel: onlyLabel, moveCopies: policies.autoMoveConfirmedDuplicates)
        result.groups[index].episodeResolution = resolution
        if let notice = resolution.archiveNotice {
            // 不移动父目录，防止未选择的版本随文件夹一起归档。
            result.groups[index].archiveScanStatus = .skipped(notice)
            for i in result.actions.indices where result.actions[i].groupId == group.id {
                let action = result.actions[i]
                let allowed = resolution.permits(action) && PlanSelection.executable(action)
                result.actions[i].enabled = allowed
                result.actions[i].selected = allowed
            }
            result.actions = PlanSelection.selectingReferencedCategories(in: result.actions)
        } else if policies.autoMoveConfirmedDuplicates && policies.organizeEnabled && group.policyOverride?.renameOnly != true {
            var scope = result
            scope.groups = result.groups.filter { $0.id == group.id }
            scope.actions = fresh.filter { labels[$0.fileId ?? ""] != nil && $0.kind == "file" }
            scope.flags = []
            let checked = await DuplicateRetentionPlanner.apply(plan: scope, policies: policies, drive: snapshot)
            let moves = checked.actions.filter { $0.duplicateEvidence != nil }
            let copies = Set(moves.compactMap(\.fileId))
            for i in result.actions.indices where result.actions[i].groupId == group.id &&
                copies.contains(result.actions[i].fileId ?? "") && result.actions[i].kind == "file" {
                result.actions[i].selected = false
                result.actions[i].enabled = false
            }
            result.groups[index].actionIds += moves.map(\.id)
            result.actions += moves
            result.flags += checked.flags
        }
        let affected = Set(fresh.map(\.id))
        guard !ConflictDetector.detect(in: result.actions).contains(where: { !affected.isDisjoint(with: $0.actionIds) }) else {
            throw DriveError.invalidInput("新名称与其他操作冲突，请更换版本名称")
        }
        return result
    }
}
