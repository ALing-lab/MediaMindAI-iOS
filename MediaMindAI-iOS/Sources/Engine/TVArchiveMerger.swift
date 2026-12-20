import Foundation

/// 只向身份已核实的作品补充缺集。保留作品目录、季目录以及库中原有的所有文件。
enum TVArchiveMerger {
    struct Result {
        var actions: [PlanAction] = []
        var directories: [PlanAction] = []
        var warnings: [String] = []
    }

    // 支持旧库的 {124265} 和常见 TMDB 标签。标题相似、年份相同都不足以证明是同一作品。
    static func showID(_ entry: CloudEntry) -> Int? {
        guard entry.isDir else { return nil }
        if let hint = MediaParser.tmdbHint(entry.fileName) {
            return hint.kind != "movie" && hint.id > 0 ? hint.id : nil
        }
        let name = entry.fileName.trimmingCharacters(in: .whitespaces)
        guard name.last == "}", let start = name.lastIndex(of: "{"),
              let id = Int(name[start...].dropFirst().dropLast()), id > 0 else { return nil }
        return id
    }

    /// 每次扫描只索引一次剧集分类。按目录位置去重，同名多份仍然作为冲突处理。
    struct ShowIndex {
        private let entries: [CloudEntry]
        private var ids: [Int: [Int]] = [:]
        private var names: [String: [Int]] = [:]

        init(_ entries: [CloudEntry]) {
            self.entries = entries
            for (position, entry) in entries.enumerated() {
                if let id = showID(entry) { ids[id, default: []].append(position) }
                names[entry.fileName.lowercased(), default: []].append(position)
            }
        }

        func candidates(id: Int, title: String, folder: String?) -> [CloudEntry] {
            var positions = Set(ids[id] ?? [])
            positions.formUnion(names[title.lowercased()] ?? [])
            if let folder { positions.formUnion(names[folder.lowercased()] ?? []) }
            return positions.sorted().map { entries[$0] }
        }
    }

    // 仅缓存文件名的纯解析结果，绝不缓存网盘中的文件是否存在。并发移动时相同名字无需反复跑解析器。
    private final class ParsedName: NSObject {
        let media: ParsedMedia
        let tag: VarietyTag?
        init(_ name: String) {
            media = MediaParser.parse(name)
            tag = VarietyTag.parse(name)
        }
    }
    private static let parseCache: NSCache<NSString, ParsedName> = {
        let cache = NSCache<NSString, ParsedName>()
        cache.countLimit = 2048
        return cache
    }()

    private static func parsedName(_ name: String) -> ParsedName {
        if let hit = parseCache.object(forKey: name as NSString) { return hit }
        let parsed = ParsedName(name)
        parseCache.setObject(parsed, forKey: name as NSString)
        return parsed
    }

    struct Episode {
        let range: ClosedRange<Int>
        let tag: VarietyTag?

        init(_ start: Int, name: String) {
            let parsed = parsedName(name).media
            range = start...max(start, parsed.episodeEnd ?? start)
            tag = parsedName(name).tag
        }

        func overlaps(_ other: Episode) -> Bool {
            guard range.overlaps(other.range) else { return false }
            // 明确标注的同一期上、下段及不同剪辑允许共存。分辨率和扩展名不是新集。
            if range == other.range, let tag, let second = other.tag, let issue = tag.issue, issue == second.issue {
                if !tag.part.isEmpty && !second.part.isEmpty && tag.part != second.part { return false }
                if tag.edition != second.edition && (tag.isCut || second.isCut) { return false }
            }
            return true
        }
    }

    struct Inventory {
        var names = Set<String>()
        var episodes: [Episode] = []
        var uncertain = false

        init(_ entries: [CloudEntry], season: Int, atShowRoot: Bool = false) {
            for entry in entries {
                if !atShowRoot { names.insert(entry.fileName.lowercased()) }
                guard ScannerTreeEngine.isVideo(entry) else { continue }
                let parsed = parsedName(entry.fileName).media
                if atShowRoot && parsed.season != season { continue }
                guard let number = parsed.episode, number > 0, parsed.season == nil || parsed.season == season else {
                    uncertain = true
                    continue
                }
                episodes.append(Episode(number, name: entry.fileName))
            }
        }

        func reason(for episode: Episode, name: String) -> String? {
            if uncertain { return "目标季存在集号不明或季号不符的视频，请先核实" }
            if names.contains(name.lowercased()) { return "目标已有同名文件" }
            if episodes.contains(where: { $0.overlaps(episode) }) { return "目标已包含该集或重叠集段" }
            return nil
        }
    }

    /// 普通增量归档防止重复补集。用户明确选中的不同版本可共存，
    /// 仍须核对目标季和文件名，不能覆盖已有文件。
    static func verifyMove(_ action: PlanAction, entries: [CloudEntry]) throws {
        guard action.archiveVideoId != nil, action.kind == "file" else { return }
        if action.isVersionArchive || action.id.hasPrefix("complement-version:") {
            if entries.contains(where: { $0.fileName.caseInsensitiveCompare(action.newName) == .orderedSame }) {
                throw DriveError.invalidInput("目标已有同名文件，未移动，请重新扫描")
            }
            if let season = action.season, Inventory(entries, season: season).uncertain {
                throw DriveError.invalidInput("目标季存在集号不明或季号不符的视频，未移动，请重新扫描")
            }
            return
        }
        guard let season = action.season, let episode = action.episode else { return }
        let inventory = Inventory(entries, season: season)
        if let reason = inventory.reason(for: Episode(episode, name: action.oldName), name: action.newName) {
            throw DriveError.invalidInput("\(reason)，未移动，请重新扫描")
        }
    }

    /// 一个批次只解析一次目标目录。重试时排除已经有成功日志的项。
    static func batchValidator(for actions: [PlanAction]) -> (@Sendable ([CloudEntry], Set<String>) throws -> Void)? {
        let videos = actions.filter { $0.archiveVideoId != nil && $0.kind == "file" && $0.op == "move" }
        guard !videos.isEmpty else { return nil }
        return { entries, pending in
            var inventory: Inventory?
            var checkedSeason: Int?
            var names = Set(entries.map { $0.fileName.lowercased() })
            for file in videos where pending.contains(file.id) {
                guard names.insert(file.newName.lowercased()).inserted else {
                    throw DriveError.invalidInput("目标已有同名文件，未移动，请重新扫描")
                }
                if file.isVersionArchive && file.season == nil { continue }
                guard let season = file.season, let ep = file.episode, checkedSeason == nil || checkedSeason == season else {
                    throw DriveError.invalidInput("批量移动包含不一致的季号，请重扫")
                }
                if inventory == nil {
                    inventory = Inventory(entries, season: season)
                    checkedSeason = season
                }
                if file.isVersionArchive || file.id.hasPrefix("complement-version:") {
                    if inventory?.uncertain == true {
                        throw DriveError.invalidInput("目标季存在集号不明或季号不符的视频，未移动，请重新扫描")
                    }
                    continue
                }
                let candidate = Episode(ep, name: file.oldName)
                if let reason = inventory?.reason(for: candidate, name: file.newName) {
                    throw DriveError.invalidInput("\(reason)，未移动，请重新扫描")
                }
                inventory?.episodes.append(candidate)
            }
        }
    }

    private static func skip(_ video: PlanAction, _ reason: String) -> PlanAction {
        PlanAction(id: video.id, op: "skip", groupId: video.groupId, fileId: video.fileId, parentId: video.parentId,
            oldName: video.oldName, newName: video.oldName, destParentId: nil, destRef: nil,
            kind: "file", mediaKind: video.mediaKind, tmdbId: video.tmdbId, season: video.season, episode: video.episode,
            artworkUrl: nil, selected: false, enabled: false, blocked: reason, done: false, error: nil,
            note: "增量归档跳过：\(reason)，保留源文件", metadataSeason: video.metadataSeason,
            metadataEpisode: video.metadataEpisode, archiveVideoId: video.fileId)
    }

    static func plan(group: PlanGroup, actions: [PlanAction], show: CloudEntry?, contents: [CloudEntry],
                     showPath: String, policy: EffectivePolicy, drive: any CloudDrive,
                     otherActions: [PlanAction], showRef: String? = nil) async -> Result {
        var result = Result()
        let videos = actions.filter { $0.kind == "file" && ($0.op == "skip" || $0.op == "rename") && $0.fileId != nil }
        let bySeason = Dictionary(grouping: videos, by: { $0.season ?? -1 })
        let byParent = Dictionary(grouping: videos, by: { $0.parentId ?? "" })
        let surplus = Dictionary(grouping: actions.flatMap(\.surplusMembers), by: { $0.parent ?? "" })
        let retained = Set(actions.filter { $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate || $0.isSurplusEpisode }.flatMap(\.sourceIDs))
        // 扫描时已标记为待确认的源文件不能被移动，也不能从计划消失。
        result.actions = actions.filter { $0.op == "unmatched" || $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate || $0.isSurplusEpisode }
        var listings: [String: [CloudEntry]] = [:]
        var paired: [String: [(CloudEntry, String)]] = [:]
        for season in bySeason.keys.sorted() {
            guard let files = bySeason[season] else { continue }
            func leaveSeason(_ reason: String) {
                result.actions += files.map { skip($0, reason) }
                result.warnings.append("第 \(season) 季：\(reason)")
            }
            guard season >= 0, group.standaloneSeason == nil || group.standaloneSeason == season else {
                leaveSeason("季号无法核实")
                continue
            }
            let matches = contents.filter { ScannerTreeEngine.seasonOfDir($0.fileName) == season }
            guard matches.count <= 1, matches.first?.isDir != false else {
                leaveSeason("目标季目录不唯一或名称已被文件占用")
                continue
            }
            let existing = matches.first
            let seasonName = existing?.fileName ?? StandardNaming.seasonDirName(season)
            let path = "\(showPath)/\(seasonName)"
            let entries: [CloudEntry]
            if let existing {
                guard let values = try? await drive.list(folderId: existing.fileId) else {
                    leaveSeason("无法读取目标季目录")
                    continue
                }
                entries = values
            } else {
                guard policy.seasonFolders else {
                    leaveSeason("目标缺少该季，已关闭整理季目录")
                    continue
                }
                entries = []
            }
            var occupied = Inventory(entries, season: season)
            occupied.episodes += Inventory(contents, season: season, atShowRoot: true).episodes
            let prior = otherActions.filter { $0.op == "move" && $0.destLabel?.lowercased() == path.lowercased() }
            for item in prior {
                occupied.names.insert(item.newName.lowercased())
                if item.kind == "file", let episode = item.episode {
                    occupied.episodes.append(Episode(episode, name: item.oldName))
                }
            }
            var ref = otherActions.first {
                $0.op == "mkdir" && $0.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir &&
                $0.parentId == show?.fileId && $0.destRef == showRef && $0.season == season && $0.archiveTargetAccountId == drive.accountId
            }?.id
            // 同批互补版与未参与的独立版本可以共存，仍拒绝覆盖库中已有集数、重名和不明文件。
            let library = occupied
            let versions = files.contains { $0.complemented == true } && files.contains { $0.complemented != true }
            for file in files {
                guard let id = file.fileId, let parent = file.parentId, let number = file.episode,
                      number > 0, file.blocked == nil, !retained.contains(id) else {
                    result.actions.append(skip(file, "集号未确认或已单独处理"))
                    continue
                }
                let episode = Episode(number, name: file.oldName)
                let rename = file.op == "rename" && policy.renameFiles && file.enabled && file.selected
                let name = rename ? file.newName : file.oldName
                let check = versions && !occupied.names.contains(name.lowercased()) ? library : occupied
                if let reason = check.reason(for: episode, name: name) {
                    result.actions.append(skip(file, reason))
                    continue
                }
                if listings[parent] == nil {
                    let items = (try? await drive.list(folderId: parent)) ?? []
                    listings[parent] = items
                    for item in items where ScannerTreeEngine.isSub(item) || ScannerTreeEngine.isCompanion(item) {
                        if surplus[parent]?.contains(where: {
                            ScannerTvAndBdmv.companionSuffix(fileName: item.fileName, videoBase: MediaParser.splitNameExt($0.name).0) != nil
                        }) == true { continue }
                        if let (owner, suffix) = linkedSuffix(item, candidates: byParent[parent] ?? [], actions: actions) {
                            paired[owner, default: []].append((item, suffix))
                        }
                    }
                }
                guard let sources = listings[parent], let source = sources.first(where: {
                    $0.fileId == id && $0.fileName == file.oldName && ScannerTreeEngine.isVideo($0)
                }), !sources.contains(where: { $0.fileId != id && $0.fileName.lowercased() == name.lowercased() }) else {
                    result.actions.append(skip(file, "无法核实来源或源目录内存在同名文件"))
                    continue
                }
                if existing == nil && ref == nil {
                    let directoryId = UUID().uuidString
                    ref = directoryId
                    result.directories.append(PlanAction(id: directoryId, op: "mkdir", groupId: "", fileId: nil,
                        parentId: show?.fileId, oldName: "", newName: seasonName, destParentId: show?.fileId,
                        destRef: showRef, destLabel: showPath, kind: AdaptiveDirectoryPlanner.kindCategoryMkdir,
                        mediaKind: "tv", tmdbId: group.tmdbId, season: season, episode: nil, artworkUrl: nil,
                        selected: true, done: false, error: nil, note: "增量归档：创建缺少的季目录",
                        archiveTargetAccountId: drive.accountId))
                }
                var original = file
                original.archiveVideoId = id
                result.actions.append(original)
                occupied.episodes.append(episode)
                occupied.names.insert(name.lowercased())
                func move(_ item: CloudEntry, _ target: String, _ kind: String) -> PlanAction {
                    PlanAction(id: (versions ? "complement-version:" : "") + UUID().uuidString, op: "move", groupId: group.id, fileId: item.fileId, parentId: parent,
                        oldName: item.fileName, newName: target, destParentId: existing?.fileId, destRef: ref,
                        destLabel: path, kind: kind, mediaKind: "tv", tmdbId: group.tmdbId, season: season, episode: number,
                        artworkUrl: nil, selected: !group.confirmRequired, done: false, error: nil,
                        note: "增量归档至 \(path)", archiveTargetAccountId: drive.accountId, archiveVideoId: id)
                }
                result.actions.append(move(source, name, "file"))
                for (item, suffix) in paired[id] ?? [] {
                    let target = rename ? MediaParser.splitNameExt(name).0 + suffix : item.fileName
                    let kind = ScannerTreeEngine.isSub(item) ? "subtitle" : "companion"
                    guard !occupied.names.contains(target.lowercased()),
                          !sources.contains(where: { $0.fileId != item.fileId && $0.fileName.lowercased() == target.lowercased() }) else {
                        result.warnings.append("保留冲突的附属文件 \(item.fileName)")
                        continue
                    }
                    occupied.names.insert(target.lowercased())
                    if item.fileName != target {
                        result.actions.append(PlanAction(id: UUID().uuidString, op: "rename", groupId: group.id,
                            fileId: item.fileId, parentId: parent, oldName: item.fileName, newName: target,
                            destParentId: nil, destRef: nil, kind: kind, mediaKind: "tv", tmdbId: group.tmdbId,
                            season: season, episode: number, artworkUrl: nil, selected: !group.confirmRequired,
                            done: false, error: nil, note: "跟随新增集改名", archiveVideoId: id))
                    }
                    result.actions.append(move(item, target, kind))
                }
            }
        }
        if let showRef {
            for var asset in actions where asset.op == "artwork" && asset.episode == nil {
                if let season = asset.season {
                    guard let directory = result.directories.first(where: { $0.season == season }) else { continue }
                    asset.destRef = directory.id
                } else {
                    asset.destRef = showRef
                }
                asset.destParentId = nil
                asset.archiveTargetAccountId = drive.accountId
                asset.replaceExisting = false
                asset.artworkScanState = nil
                result.actions.append(asset)
            }
        }
        return result
    }

    private static func linkedSuffix(_ item: CloudEntry, candidates: [PlanAction],
                                     actions: [PlanAction]) -> (String, String)? {
        let prior = actions.first { $0.fileId == item.fileId && ($0.op == "rename" || $0.op == "skip") }
        for useOriginal in [true, false] {
            let name = useOriginal ? item.fileName : (prior?.newName ?? item.fileName)
            let matches = candidates.compactMap { candidate -> (String?, String, Int)? in
                let base = MediaParser.splitNameExt(useOriginal ? candidate.oldName : candidate.newName).0
                guard let suffix = ScannerTvAndBdmv.companionSuffix(fileName: name, videoBase: base) else { return nil }
                return (candidate.fileId, suffix, base.count)
            }
            guard let length = matches.map(\.2).max() else { continue }
            let best = matches.filter { $0.2 == length }
            guard best.count == 1, let owner = best[0].0 else { return nil }
            return (owner, best[0].1)
        }
        return nil
    }
}
