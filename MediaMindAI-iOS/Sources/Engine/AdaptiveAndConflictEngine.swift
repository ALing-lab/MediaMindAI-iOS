import Foundation

/// 1:1 复刻自 Android `ConflictPolicy.kt`：
/// 区分「可挂起业务冲突（目标已存在 / 409）」与「致命安全/网络异常（401/403/429/5xx/超时/凭据）」，
/// 并通过 BFS 计算受影响的下游依赖动作，挂起冲突链同时允许独立项继续执行。
public enum ConflictPolicy {
    private static let fatalKeywords = [
        "待核实", "uncertain",
        "账号不匹配", "账号已变化", "账号已删除", "账号凭据", "凭据",
        "找不到待操作对象", "已被修改", "超时", "timeout", "timed out",
    ]
    private static let conflictKeywords = [
        "目标名称已存在",
        "目标目录已有同名对象",
        "目录名称已被文件占用",
        "素材目标被目录占用",
        "目标有多个同名对象",
        "同名对象",
        "已存在同名文件或目录",
        "已存在，未覆盖",
        "already exists",
    ]
    private static let fatalStatusCodes = ["401", "403", "429", "500", "502", "503", "504"]
    private static let conflictStatusCodes = ["409"]

    private static func containsStatusCode(_ msg: String, codes: [String]) -> Bool {
        for code in codes {
            if let rx = try? NSRegularExpression(pattern: #"(?<!\d)\#(code)(?!\d)"#),
               rx.firstMatch(in: msg, range: NSRange(msg.startIndex..<msg.endIndex, in: msg)) != nil {
                return true
            }
        }
        return false
    }

    public static func isDeferrableConflict(_ errorMessage: String?) -> Bool {
        let msg = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !msg.isEmpty else { return false }
        if fatalKeywords.contains(where: { msg.localizedCaseInsensitiveContains($0) }) { return false }
        if containsStatusCode(msg, codes: fatalStatusCodes) { return false }
        if conflictKeywords.contains(where: { msg.localizedCaseInsensitiveContains($0) }) { return true }
        return containsStatusCode(msg, codes: conflictStatusCodes)
    }

    /// BFS 计算因 `conflictAction` 挂起而必须一并挂起的未完成下游依赖动作 ID（不影响其他独立项）。
    public static func dependentActionIds(conflictAction: PlanAction, allActions: [PlanAction]) -> Set<String> {
        var out: Set<String> = []
        var queue: [String] = [conflictAction.id]
        while !queue.isEmpty {
            let cur = queue.removeFirst()
            for a in allActions where a.id != conflictAction.id && !out.contains(a.id) && !a.done {
                let dependsOnRef = a.destRef == cur || a.sourceDirectoryRef == cur
                let sameFileMove = (conflictAction.op == "rename" && a.op == "move" && conflictAction.fileId != nil && a.fileId == conflictAction.fileId)
                let deleteDepends = (a.op == "delete" || a.op == "trash") && PlanSelection.deleteNeeds(a, all: allActions).contains { $0.id == cur }
                let episodeDependency = conflictAction.archiveVideoId != nil && conflictAction.kind == "file"
                    && conflictAction.archiveVideoId == a.archiveVideoId && (a.op == "move" || a.op == "artwork")
                if dependsOnRef || sameFileMove || deleteDepends || episodeDependency {
                    out.insert(a.id)
                    queue.append(a.id)
                }
            }
        }
        return out
    }
}

/// 1:1 复刻自 Android `ExistingAssets.kt`：识别云端目录已存在的标准海报/背景图/Logo/NFO，在「补全缺失」模式下自动跳过重复下载。
public enum ExistingAssets {
    private static let imageExtensions: Set<String> = [".jpg", ".jpeg", ".png", ".webp"]

    public static func imageRole(of fileName: String) -> String? {
        let (stem, ext) = MediaParser.splitNameExt(fileName.lowercased())
        guard imageExtensions.contains(ext) else { return nil }
        if ["poster", "folder", "cover", "show", "movie", "season-poster"].contains(stem) || stem.hasSuffix("-poster") {
            return "poster"
        }
        if ["fanart", "backdrop", "background"].contains(stem) || stem.hasSuffix("-fanart") || stem.hasSuffix("-backdrop") {
            return "background"
        }
        if ["logo", "clearlogo"].contains(stem) || stem.hasSuffix("-clearlogo") || stem.hasSuffix("-logo") {
            return "logo"
        }
        return nil
    }

    public static func hasExistingAsset(in entries: [CloudEntry], kind: String, targetName: String) -> Bool {
        let lowTarget = targetName.lowercased()
        let files = entries.filter { !$0.isDir }
        if files.contains(where: { $0.fileName.lowercased() == lowTarget }) { return true }
        switch kind {
        case "image":
            if lowTarget.hasPrefix("poster") {
                return files.contains { imageRole(of: $0.fileName) == "poster" }
            }
            if lowTarget.hasPrefix("fanart") || lowTarget.hasPrefix("backdrop") {
                return files.contains { imageRole(of: $0.fileName) == "background" }
            }
        case "clearlogo":
            return files.contains { imageRole(of: $0.fileName) == "logo" }
        default:
            break
        }
        return false
    }
}

/// 1:1 复刻自 Android `LooseSeriesGrouping.kt`：
/// 同一目录内未识别的散落剧集，去掉集数标记后文件名模板一致且集数互不重复时自动聚为候选组，支持一次整组匹配。
public enum LooseSeriesGrouping {
    public struct Candidate: Identifiable, Sendable {
        public let id: String
        public let files: [PlanAction]

        public init(id: String, files: [PlanAction]) {
            self.id = id
            self.files = files
        }
    }

    private static let epTokenRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:s\d{1,2}\s*[._-]?\s*e\d{1,3}(?:\s*-\s*e?\d{1,3})?|第\s*\d{1,3}\s*[集话話]|(?:^|[\s._-])(?:ep?|#)\s*\d{1,3}(?=[\s._\-\[\(]|$)|(?:^|\s)-\s*\d{1,3}(?=\s|\[|\(|$))"#
    )

    public static func templateOf(_ stem: String) -> String {
        var cut = stem
        if let rx = epTokenRegex,
           let m = rx.firstMatch(in: stem, range: NSRange(stem.startIndex..<stem.endIndex, in: stem)),
           let r = Range(m.range, in: stem) {
            cut.removeSubrange(r)
        }
        return cut.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9\p{Han}]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func candidates(from actions: [PlanAction]) -> [Candidate] {
        struct Parsed {
            let file: PlanAction
            let season: Int
            let episode: Int
            let key: String
        }
        let parsed: [Parsed] = actions.compactMap { act in
            let (stem, _) = MediaParser.splitNameExt(act.oldName)
            let pm = MediaParser.parse(act.oldName)
            guard let ep = pm.episode else { return nil }
            let key = "\(act.parentId ?? act.groupId)|\(templateOf(stem))"
            return Parsed(file: act, season: pm.season ?? 1, episode: ep, key: key)
        }
        let grouped = Dictionary(grouping: parsed, by: \.key)
        return grouped.values.compactMap { members -> Candidate? in
            guard members.count >= 2 else { return nil }
            let eps = members.map { "\($0.season)-\($0.episode)" }
            guard Set(eps).count == eps.count else { return nil } // 集数重复视为歧义，绝不自动合并
            let sorted = members.map(\.file).sorted { $0.oldName < $1.oldName }
            return Candidate(id: members[0].key, files: sorted)
        }.sorted { ($0.files.first?.oldName ?? "") < ($1.files.first?.oldName ?? "") }
    }
}

/// 开启归档后按作品分类。独立季只移动所选目录，已有作品需核实身份并排除同季冲突。
public enum AdaptiveDirectoryPlanner {
    public static let kindCategoryMkdir = "adaptive_category_mkdir"
    public static let kindAdaptiveMove = "adaptive_library_move"
    public static var kindManualDestination: String { LibraryDestination.kind }
    private static let autoKinds: Set<String> = [kindCategoryMkdir, kindAdaptiveMove]
    static let legacyMoveNotePrefix = "自适应归档至 "

    static let unverifiedTargetMessage = "旧计划的归档目录缺少有效的网盘账号归属，请为此账号设置目标目录后重新扫描"

    static func isManagedArchiveAction(_ action: PlanAction) -> Bool {
        action.archiveTargetAccountId != nil || autoKinds.contains(action.kind)
            || (action.op == "mkdir" && action.kind == "folder" && action.note?.hasPrefix("自适应目录：") == true)
    }

    public static func categoryDir(for group: PlanGroup, sourceName: String = "") -> String {
        switch PreviewFilter.mediaKind(group, sourceName: sourceName) {
        case .movie: return "电影"
        case .variety: return "综艺"
        case .animation: return "动漫"
        default: return "剧集"
        }
    }

    public static func apply(plan: ScrapePlan, policies: DefaultPolicies, drive: any CloudDrive,
                             replacingGroupId: String? = nil, previousSourceParent: String? = nil) async -> ScrapePlan {
        let plan = plan.protectingSurplusFolders()
        let submitted = Set(plan.submittedActionIds ?? [])
        let redirectedRefs = Set(plan.actions.filter { $0.op == "mkdir" && $0.kind == "folder" }.compactMap(\.destRef))
        let baseActions = plan.actions.filter { action in
            let managed = action.isVersionArchive || autoKinds.contains(action.kind) || (action.archiveVideoId != nil && (action.op == "move" || action.op == "artwork")) || (action.op == "rename" && action.archiveTargetAccountId != nil)
            return !(managed && (replacingGroupId == nil || action.groupId == replacingGroupId)
                && !action.done && !submitted.contains(action.id) && !redirectedRefs.contains(action.id))
        }
        let baseFlags = plan.flags.filter { replacingGroupId != nil || !$0.hasPrefix("自适应目录：") }
        var stripped = plan
        stripped.actions = baseActions
        stripped.flags = baseFlags
        for i in stripped.groups.indices where replacingGroupId == nil || stripped.groups[i].id == replacingGroupId {
            let gid = stripped.groups[i].id
            stripped.groups[i].actionIds = baseActions.filter { $0.groupId == gid }.map(\.id)
            stripped.groups[i].archiveScanStatus = nil
            stripped.groups[i].archivedSeasonFolders = nil
            if stripped.groups[i].standaloneSeason != nil && !baseActions.contains(where: {
                $0.groupId == gid && $0.kind == "folder" && $0.op == "rename"
            }) {
                stripped.groups[i].folderNewName = nil
            }
        }

        let separateSuffixes = SeriesMerger.separateSuffixes(in: plan)
        // 预览可能追加另一季，独立季目录必须共用同一个作品父目录。
        let standalone = Dictionary(grouping: plan.groups.filter { $0.standaloneSeason != nil }, by: \.tmdbId)
            .mapValues { Set($0.compactMap(\.standaloneSeason)) }
        for i in stripped.groups.indices where stripped.groups[i].standaloneSeason != nil {
            let group = stripped.groups[i]
            if let id = group.tmdbId, let seasons = standalone[id], seasons.count > 1 {
                stripped.groups[i].folderInstallment = nil
            }
        }
        let targetRootId = policies.adaptiveTargetDirId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard plan.accountId == drive.accountId, policies.hasArchiveTarget(for: drive.accountId),
              !targetRootId.isEmpty || drive.rootId.isEmpty else {
            return stripped
        }

        let targetRootPath = policies.adaptiveTargetDirPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let rootLabel = targetRootPath.isEmpty ? "目标影视库" : targetRootPath
        func categoryPath(_ name: String) -> String {
            policies.adaptiveTargetDirPath == "/" ? name : "\(rootLabel)/\(name)"
        }
        let rootEntries: [CloudEntry]
        do {
            rootEntries = try await drive.list(folderId: targetRootId)
        } catch {
            stripped.flags.append("自适应目录：无法读取目标媒体库「\(rootLabel)」")
            return stripped
        }
        let entriesByName = Dictionary(grouping: rootEntries) { $0.fileName.lowercased() }
        let existingCatDirs = entriesByName.compactMapValues { entries in
            entries.count == 1 && entries[0].isDir ? entries[0] : nil
        }
        let rootDirectoryIds = Set(rootEntries.filter(\.isDir).map(\.fileId))
        var catChildrenCache: [String: Set<String>] = [:]
        var showsByCategory: [String: TVArchiveMerger.ShowIndex] = [:]
        var catDirectoryIds: [String: Set<String>] = [:]

        var incrementalGroups = Set<String>()
        var newActions = baseActions
        var prependedCatMkdirs: [PlanAction] = []
        var newFlags = baseFlags
        var createdCatMkdir: [String: String] = [:]

        for item in baseActions where item.kind == kindCategoryMkdir && item.destRef == nil && item.parentId == targetRootId
            && item.archiveTargetAccountId == drive.accountId
            && item.enabled && item.blocked == nil {
            createdCatMkdir[item.newName] = item.id
        }
        func newCategoryId(_ name: String) -> String {
            let preferred = "adaptive-mkdir-\(name)"
            return baseActions.contains { $0.id == preferred } ? UUID().uuidString : preferred
        }
        func categoryRef(_ name: String) -> String? {
            if existingCatDirs[name.lowercased()] != nil { return nil }
            if let id = createdCatMkdir[name] { return id }
            let id = newCategoryId(name)
            createdCatMkdir[name] = id
            prependedCatMkdirs.append(PlanAction(
                id: id, op: "mkdir", groupId: "", fileId: nil, parentId: targetRootId,
                oldName: "", newName: name, destParentId: targetRootId, destRef: nil,
                kind: kindCategoryMkdir, mediaKind: nil, tmdbId: nil, season: nil, episode: nil,
                artworkUrl: nil, selected: true, done: false, error: nil,
                note: "自适应目录：创建分类子目录 \(name)", archiveTargetAccountId: drive.accountId
            ))
            return id
        }
        func reservedNames(_ category: String) -> Set<String> {
            guard let replacingGroupId else { return [] }
            return Set(baseActions.filter {
                $0.groupId != replacingGroupId
                    && ($0.destLabel == categoryPath(category) || $0.destLabel == "\(rootLabel)/\(category)")
                    && ($0.op == "move" || $0.op == "mkdir")
            }.map { $0.newName.lowercased() })
        }

        var unavailableCategories = Set<String>()
        func canArchive(in name: String) async -> Bool {
            let key = name.lowercased()
            if unavailableCategories.contains(key) { return false }
            if catChildrenCache[key] != nil { return true }
            let matches = entriesByName[key] ?? []
            if matches.isEmpty {
                catChildrenCache[key] = reservedNames(name)
                return true
            }
            guard matches.count == 1, let category = matches.first, category.isDir else {
                unavailableCategories.insert(key)
                newFlags.append("自适应目录：目标库中的「\(name)」存在名称冲突，已跳过该分类归档")
                return false
            }
            do {
                let children = try await drive.list(folderId: category.fileId)
                catChildrenCache[key] = Set(children.map { $0.fileName.lowercased() }).union(reservedNames(name))
                if name != "电影" { showsByCategory[key] = TVArchiveMerger.ShowIndex(children) }
                catDirectoryIds[key] = Set(children.filter(\.isDir).map(\.fileId))
                return true
            } catch {
                unavailableCategories.insert(key)
                newFlags.append("自适应目录：无法读取「\(rootLabel)/\(name)」，已跳过该分类归档")
                return false
            }
        }

        let guangya = drive.kind == .guangya && plan.provider == drive.kind.rawValue
            && (plan.scanBinding?.isEmpty != false || plan.scanBinding == drive.approvalBinding)
        let emptySourceRoot = guangya && drive.rootId.isEmpty
        // ScanSnapshotDrive already holds these reads after a scan. Do not infer a source from the target listing.
        var sourceLists: [String: [CloudEntry]?] = [:]
        func sourceEntries(_ id: String) async -> [CloudEntry]? {
            if let cached = sourceLists[id] { return cached }
            let found = try? await drive.list(folderId: id)
            sourceLists[id] = .some(found)
            return found
        }
        func sourceFolder(_ id: String, in parent: String) async -> CloudEntry? {
            guard id != parent, let objects = await sourceEntries(parent) else { return nil }
            let matches = objects.filter { $0.fileId == id }
            guard matches.count == 1, let folder = matches.first, folder.isDir,
                  folder.parentFileId == nil || folder.parentFileId == parent else { return nil }
            return folder
        }

        for groupIndex in stripped.groups.indices where replacingGroupId == nil || stripped.groups[groupIndex].id == replacingGroupId {
            let g = stripped.groups[groupIndex]
            if let notice = g.episodeResolution?.archiveNotice {
                stripped.groups[groupIndex].archiveScanStatus = .skipped(notice)
                continue
            }
            let actions = newActions.filter { $0.groupId == g.id }
            guard !actions.contains(where: { $0.kind == kindManualDestination || $0.done || submitted.contains($0.id) }) else { continue }
            if let mk = actions.first(where: { $0.op == "mkdir" && $0.mediaKind == "collection" }),
               let parent = mk.parentId {
                // 保持原地建目录和单片移动不变，最后仅移动新建的合集。
                let category = "电影"
                let dest = existingCatDirs[category]?.fileId
                let name = mk.newName
                let members = baseActions.filter { $0.op == "move" && $0.kind == "folder" && $0.destRef == mk.id }
                guard mk.enabled, mk.selected, !g.needsManualMatchReview, plan.provider == drive.kind.rawValue,
                      plan.scanBinding?.isEmpty != false || plan.scanBinding == drive.approvalBinding,
                      members.count >= 2, members.allSatisfy({ $0.enabled && $0.selected && $0.blocked == nil }),
                      !members.contains(where: { row in
                          guard let id = row.fileId else { return false }
                          return id == dest || ScanPlanUpdater.contains(targetRootId, root: id, parents: stripped.scanParents ?? [:], paths: drive.kind.idsArePaths)
                      }) else {
                    stripped.groups[groupIndex].archiveScanStatus = .skipped("合集来源未核实或未完整选择")
                    continue
                }
                if parent == dest {
                    stripped.groups[groupIndex].archiveScanStatus = .alreadyInLibrary(parentPath: categoryPath(category) + "/" + name)
                    continue
                }
                guard await canArchive(in: category), catChildrenCache[category]?.contains(name.lowercased()) != true else {
                    stripped.groups[groupIndex].archiveScanStatus = .skipped("电影归档目录不可用或已有同名合集")
                    continue
                }
                catChildrenCache[category, default: []].insert(name.lowercased())
                var archive = PlanAction(id: "adaptive-collection-\(g.id)", op: "move", groupId: g.id,
                    fileId: nil, parentId: parent, oldName: name, newName: name, destParentId: dest,
                    destRef: categoryRef(category), destLabel: categoryPath(category), kind: kindAdaptiveMove,
                    mediaKind: "collection", tmdbId: mk.tmdbId, season: nil, episode: nil, artworkUrl: nil,
                    selected: true, done: false, error: nil, note: "归档整套电影合集", archiveTargetAccountId: drive.accountId)
                archive.sourceDirectoryRef = mk.id
                newActions.append(archive)
                continue
            }
            if actions.contains(where: { $0.isMovieCollectionMemberMove }) { continue }
            // Collections and loose movies already plan their own folders. Redirect those
            // mkdirs without moving a source folder that can contain unrelated videos.
            let splitMovies = g.kind == "collection" || (g.kind == "movie" && g.tmdbId == nil)
            let looseMovie = g.kind == "movie" && g.folderId == nil
            if splitMovies || looseMovie {
                let perMovieMkIndices = newActions.indices.filter { idx in
                    let a = newActions[idx]
                    return a.groupId == g.id && a.op == "mkdir" && a.kind == "folder" && a.mediaKind == "movie"
                        && a.note?.hasPrefix("自适应目录：") != true
                        && (splitMovies || (a.season == nil && a.destRef == nil && a.destLabel == nil))
                }
                let newMovieIds = Set(perMovieMkIndices.compactMap { newActions[$0].tmdbId })
                // 合卡不等于源目录。只从已识别、按部归属的源视频反查原有电影目录。
                let byFolder: [String?: [PlanAction]]
                if splitMovies && guangya && !g.needsManualMatchReview && g.confidence != "低"
                    && g.policyOverride?.renameOnly != true && plan.taskPolicy?.renameOnly != true
                    && policies.applying(g.policyOverride).hasArchiveTarget(for: drive.accountId) {
                    byFolder = Dictionary(grouping: actions.filter {
                        $0.kind == "file" && $0.mediaKind == "movie" && ($0.op == "rename" || $0.op == "skip")
                            && $0.blocked == nil && ($0.tmdbId ?? 0) > 0 && !newMovieIds.contains($0.tmdbId ?? 0)
                    }, by: \.parentId)
                } else {
                    byFolder = [:]
                }
                guard !perMovieMkIndices.isEmpty || !byFolder.isEmpty else {
                    stripped.groups[groupIndex].archiveScanStatus = .skipped("未规划独立归档目录")
                    continue
                }
                let catName = "电影"
                let catKey = catName.lowercased()
                let catPath = categoryPath(catName)
                let existingCat = existingCatDirs[catKey]
                guard await canArchive(in: catName) else {
                    stripped.groups[groupIndex].archiveScanStatus = .skipped("归档分类目录不可用")
                    continue
                }
                var redirectedCount = 0
                var hadNameConflict = false
                var movedCount = 0
                var alreadyArchived = 0
                var unverifiedCount = 0
                for idx in perMovieMkIndices {
                    let mk = newActions[idx]
                    let targetName = mk.newName
                    guard !targetName.isEmpty else { continue }
                    if catChildrenCache[catKey]?.contains(targetName.lowercased()) == true {
                        hadNameConflict = true
                        newFlags.append("自适应目录：目标「\(catPath)」已存在同名目录「\(targetName)」，已留在原地")
                        continue
                    }
                    let catMkdirId = categoryRef(catName)
                    catChildrenCache[catKey]?.insert(targetName.lowercased())
                    newActions[idx] = PlanAction(
                        id: mk.id, op: mk.op, groupId: mk.groupId, fileId: mk.fileId,
                        parentId: existingCat?.fileId ?? targetRootId,
                        oldName: mk.oldName, newName: mk.newName,
                        destParentId: existingCat?.fileId,
                        destRef: catMkdirId,
                        destLabel: catPath,
                        kind: mk.kind, mediaKind: mk.mediaKind, tmdbId: mk.tmdbId,
                        season: mk.season, episode: mk.episode, artworkUrl: mk.artworkUrl,
                        selected: mk.selected, enabled: mk.enabled, blocked: mk.blocked,
                        done: mk.done, error: mk.error,
                        note: "自适应目录：在 \(catPath) 下建立电影文件夹",
                        metadataSeason: mk.metadataSeason, metadataEpisode: mk.metadataEpisode,
                        replaceExisting: mk.replaceExisting, folderPath: mk.folderPath,
                        artworkUrlQuality: mk.artworkUrlQuality, artworkRenderConfig: mk.artworkRenderConfig,
                        artworkScanState: mk.artworkScanState, archiveTargetAccountId: drive.accountId
                    )
                    redirectedCount += 1
                }
                for (fileId, files) in byFolder.sorted(by: { ($0.key ?? "") < ($1.key ?? "") }) {
                    guard !Task.isCancelled else { return plan }
                    guard let id = fileId, !id.isEmpty, id != drive.rootId, id != targetRootId,
                          let movie = files.first?.tmdbId, files.allSatisfy({ $0.tmdbId == movie }),
                          !newActions.contains(where: { a in
                              (a.fileId == id && (a.op == "move" || (a.op == "rename" && a.selected && a.enabled)))
                                  || (a.parentId == id && a.op == "move" && a.destParentId != id)
                          }) else { unverifiedCount += 1; continue }
                    var parent = stripped.scanParents?[id] ?? stripped.roots.first { $0.folderId == id }?.parentId
                    if parent == nil { parent = try? await drive.parentIdOf(fileId: id) }
                    if parent == nil, let wrapper = g.folderId, await sourceFolder(id, in: wrapper) != nil {
                        parent = wrapper
                    }
                    if parent == nil, let root = g.sourceRootId, await sourceFolder(id, in: root) != nil {
                        parent = root
                    }
                    guard let parent, !parent.isEmpty || emptySourceRoot,
                          let folder = await sourceFolder(id, in: parent),
                          let hint = MediaParser.tmdbHint(folder.fileName), hint.kind != "tv", hint.id == movie,
                          let contents = await sourceEntries(id), !contents.contains(where: \.isDir) else {
                        unverifiedCount += 1; continue
                    }
                    let videos = contents.filter(ScannerTreeEngine.isVideo)
                    let ids = Set(videos.map(\.fileId))
                    let identified = Dictionary(grouping: files.compactMap { action in
                        action.fileId.map { ($0, action.oldName) }
                    }, by: \.0)
                    guard !ids.isEmpty, !ids.contains(""), ids.count == videos.count, ids == Set(identified.keys),
                          videos.allSatisfy({ video in
                              (video.parentFileId == nil || video.parentFileId == id)
                                  && identified[video.fileId]?.contains { $0.1 == video.fileName } == true
                          }), !ScanPlanUpdater.contains(targetRootId, root: id, parents: stripped.scanParents ?? [:], paths: false),
                        existingCat?.fileId != id else {
                        unverifiedCount += 1; continue
                    }
                    if parent == existingCat?.fileId {
                        alreadyArchived += 1
                        continue
                    }
                    let name = folder.fileName
                    if catChildrenCache[catKey]?.contains(name.lowercased()) == true {
                        hadNameConflict = true
                        newFlags.append("自适应目录：目标「\(catPath)」已存在同名作品「\(name)」，已留在原地")
                        continue
                    }
                    catChildrenCache[catKey]?.insert(name.lowercased())
                    let ref = categoryRef(catName)
                    newActions.append(PlanAction(
                        id: "adaptive-movie-\(g.id.utf8.count):\(g.id)\(id)", op: "move", groupId: g.id, fileId: id, parentId: parent,
                        oldName: name, newName: name, destParentId: existingCat?.fileId, destRef: ref, destLabel: catPath,
                        kind: kindAdaptiveMove, mediaKind: "movie", tmdbId: movie, season: nil, episode: nil,
                        artworkUrl: nil, selected: true, done: false, error: nil,
                        note: legacyMoveNotePrefix + catPath, archiveTargetAccountId: drive.accountId
                    ))
                    movedCount += 1
                }
                if splitMovies && (redirectedCount > 0 || movedCount > 0) {
                    if let outerFid = g.folderId {
                        newActions.removeAll { a in
                            a.groupId == g.id && a.op == "rename" && a.kind == "folder" && a.fileId == outerFid && !a.done
                                && (redirectedCount > 0 || a.mediaKind == "collection")
                        }
                    }
                    stripped.groups[groupIndex].folderNewName = nil
                }
                if splitMovies && redirectedCount > 0 {
                    newFlags.append("自适应目录：已将「\(g.title)」内 \(redirectedCount) 部电影拆开独立建文件夹归档至「\(catPath)」")
                }
                if movedCount > 0 {
                    newFlags.append("自适应目录：「\(g.title)」内 \(movedCount) 个已有电影目录计划移至「\(catPath)」")
                }
                if hadNameConflict || unverifiedCount > 0 {
                    let reason = unverifiedCount == 0 ? "归档目录已有同名作品"
                        : (hadNameConflict ? "存在同名作品或未核实的源电影目录" : "无法确认源电影目录与片源归属")
                    let message = redirectedCount + movedCount > 0 ? "部分电影留在原处：\(reason)" : reason
                    stripped.groups[groupIndex].archiveScanStatus = .skipped(message)
                    newFlags.append("自适应目录：「\(g.title)」\(message)")
                } else if redirectedCount + movedCount == 0 && alreadyArchived > 0 {
                    stripped.groups[groupIndex].archiveScanStatus = .alreadyInLibrary(parentPath: catPath)
                }
                continue
            }

            guard (g.kind == "movie" || g.kind == "tv"), g.tmdbId != nil else { continue }
            let separateFiles = g.kind == "tv" && (g.sharedSeasonRootId != nil || actions.contains(where: \.protectsSourceTree))
            let folderId = g.folderId ?? g.sharedSeasonRootId ?? drive.rootId
            guard separateFiles || folderId != drive.rootId else {
                stripped.groups[groupIndex].archiveScanStatus = .skipped("缺少独立作品目录")
                continue
            }
            let sourceName = PreviewSectionGrouping.source(plan: plan, group: g)?.name ?? ""
            var catName = categoryDir(for: g, sourceName: sourceName)
            // 已符合命名规则的目录可能来自旧计划，不能用跳过改名时保存的父目录覆盖本次扫描位置。
            var sourceParent = actions.first {
                $0.fileId == folderId && $0.kind == "folder" && $0.op != "skip"
                    && ($0.parentId?.isEmpty == false || (emptySourceRoot && $0.parentId != nil))
            }?.parentId ?? stripped.scanParents?[folderId]
                ?? stripped.roots.first(where: { $0.folderId == folderId })?.parentId
                ?? (drive.kind.idsArePaths ? DrivePaths.parentOf(folderId) : nil)
            if !emptySourceRoot && sourceParent?.isEmpty == true { sourceParent = nil }
            if sourceParent == nil, !targetRootId.isEmpty, rootDirectoryIds.contains(folderId) {
                sourceParent = targetRootId
            }
            if sourceParent == nil {
                sourceParent = (try? await drive.parentIdOf(fileId: folderId)) ?? previousSourceParent
            }
            if emptySourceRoot && sourceParent?.isEmpty != false {
                let rootFolder = await sourceFolder(folderId, in: drive.rootId)
                sourceParent = rootFolder?.fileName == g.folderName ? drive.rootId : nil
            }
            // 优先使用新分类。旧「剧集」目录里身份已核实的作品仍可原位续归档。
            if g.kind == "tv", catName != "剧集", let showId = g.tmdbId,
               let legacy = existingCatDirs["剧集"], await canArchive(in: "剧集") {
                let legacyShows = showsByCategory["剧集"]?.candidates(id: showId, title: "", folder: nil) ?? []
                let inLegacy = g.standaloneSeason == nil
                    ? (sourceParent == legacy.fileId || catDirectoryIds["剧集"]?.contains(folderId) == true)
                    : legacyShows.contains { $0.fileId == sourceParent && TVArchiveMerger.showID($0) == showId }
                if inLegacy {
                    catName = "剧集"
                } else if legacyShows.count == 1, TVArchiveMerger.showID(legacyShows[0]) == showId,
                          await canArchive(in: catName),
                          (showsByCategory[catName]?.candidates(id: showId, title: "", folder: nil) ?? []).isEmpty {
                    catName = "剧集"
                }
            }
            let catKey = catName.lowercased()
            let catPath = categoryPath(catName)
            let existingCat = existingCatDirs[catKey]
            if sourceParent == nil, let existingCat, await canArchive(in: catName),
               catDirectoryIds[catKey]?.contains(folderId) == true {
                sourceParent = existingCat.fileId
            }
            let parent = sourceParent ?? ""
            guard separateFiles || (sourceParent != nil && (!parent.isEmpty || emptySourceRoot) && parent != folderId) else {
                stripped.groups[groupIndex].archiveScanStatus = .skipped("无法确认源目录位置")
                continue
            }

            // 防止移入自身或子目录
            if folderId != drive.rootId, ScanPlanUpdater.contains(targetRootId, root: folderId, parents: stripped.scanParents ?? [:], paths: drive.kind.idsArePaths) {
                stripped.groups[groupIndex].archiveScanStatus = .skipped("源目录与归档目录重叠")
                newFlags.append("自适应目录：「\(g.folderName)」与目标目录存在包含关系，已留在原地")
                continue
            }

            if g.standaloneSeason == nil, let existingCat, sourceParent == existingCat.fileId {
                stripped.groups[groupIndex].archiveScanStatus = .alreadyInLibrary(parentPath: catPath)
                continue
            }
            if folderId == existingCat?.fileId { continue }

            let folderFinalName = (g.folderNewName ?? g.folderName).isEmpty ? g.title : (g.folderNewName ?? g.folderName)
            guard separateFiles || !folderFinalName.isEmpty else { continue }

            guard await canArchive(in: catName) else {
                stripped.groups[groupIndex].archiveScanStatus = .skipped("归档分类目录不可用")
                continue
            }
            var existingShow: CloudEntry?
            if g.kind == "tv", let showId = g.tmdbId {
                let effective = PolicyResolver.resolve(isTv: true, global: policies, task: plan.taskPolicy, film: g.policyOverride)
                let title = StandardNaming.folderName(title: effective.naming.titles(for: g).folder, year: g.year, tmdbId: showId, prefs: effective.naming, installment: g.folderInstallment)
                    + (effective.mergeTvSeries ? "" : separateSuffixes[g.id] ?? "")
                let matches = showsByCategory[catKey]?.candidates(id: showId, title: title,
                    folder: g.standaloneSeason == nil ? folderFinalName : nil) ?? []
                let candidates = effective.mergeTvSeries ? matches : matches.filter { $0.fileName.lowercased() == title.lowercased() }
                if !effective.mergeTvSeries && !candidates.isEmpty {
                    stripped.groups[groupIndex].archiveScanStatus = .skipped("归档目录已有同名作品，已关闭同剧归并")
                    continue
                }
                if separateFiles && candidates.isEmpty {
                    guard effective.organizeEnabled, effective.seasonFolders, !title.isEmpty,
                          catChildrenCache[catKey]?.contains(title.lowercased()) == false else {
                        stripped.groups[groupIndex].archiveScanStatus = .skipped("无法安全创建作品或季目录")
                        continue
                    }
                    // 多余片源占用源目录。按 分类 → 作品 → 季 建立目标，只移动已纳入计划的文件。
                    let showRef = UUID().uuidString
                    let merged = await TVArchiveMerger.plan(group: g, actions: actions, show: nil, contents: [],
                        showPath: "\(catPath)/\(title)", policy: effective, drive: drive,
                        otherActions: prependedCatMkdirs + newActions.filter { $0.groupId != g.id }, showRef: showRef)
                    guard merged.actions.contains(where: { $0.op == "move" && $0.kind == "file" }) else {
                        stripped.groups[groupIndex].archiveScanStatus = .skipped(merged.warnings.first ?? "没有可安全归档的片源")
                        continue
                    }
                    let ref = categoryRef(catName)
                    catChildrenCache[catKey]?.insert(title.lowercased())
                    prependedCatMkdirs.append(PlanAction(
                        id: showRef, op: "mkdir", groupId: "", fileId: nil, parentId: existingCat?.fileId ?? targetRootId,
                        oldName: "", newName: title, destParentId: existingCat?.fileId, destRef: ref, destLabel: catPath,
                        kind: kindCategoryMkdir, mediaKind: "tv", tmdbId: g.tmdbId, season: nil, episode: nil,
                        artworkUrl: nil, selected: true, done: false, error: nil,
                        note: "自适应目录：创建作品目录 \(title)", archiveTargetAccountId: drive.accountId))
                    prependedCatMkdirs += merged.directories
                    newActions.removeAll { $0.groupId == g.id }
                    newActions += merged.actions
                    stripped.groups[groupIndex].folderNewName = nil
                    incrementalGroups.insert(g.id)
                    newFlags += merged.warnings.map { "自适应目录：「\(g.title)」\($0)" }
                    continue
                }
                if let show = candidates.first {
                    guard candidates.count == 1, show.isDir, show.fileId != folderId,
                          (g.standaloneSeason != nil && parent == show.fileId) || TVArchiveMerger.showID(show) == showId else {
                        stripped.groups[groupIndex].archiveScanStatus = .skipped(candidates.count == 1 && show.fileName == folderFinalName ? "归档目录已有同名作品" : "作品目录有冲突或无法确认 TMDB 身份")
                        newFlags.append("自适应目录：「\(g.title)」归档作品身份不唯一或无法核实，已跳过")
                        continue
                    }
                    guard effective.organizeEnabled, let contents = try? await drive.list(folderId: show.fileId) else {
                        stripped.groups[groupIndex].archiveScanStatus = .skipped("无法读取目标作品目录或整理已关闭")
                        continue
                    }
                    existingShow = show
                    var folders: [Int: String] = [:]
                    for entry in contents where entry.isDir {
                        if let number = ScannerTreeEngine.seasonOfDir(entry.fileName) {
                            folders[number] = entry.fileName
                        }
                    }
                    stripped.groups[groupIndex].archivedSeasonFolders = folders
                    // 缺少的独立季沿用整季移动。已存在的季及整部作品均按文件补缺。
                    let needsMerge = g.standaloneSeason.map { season in
                        parent != show.fileId && contents.contains {
                            ScannerTreeEngine.seasonOfDir($0.fileName) == season
                                || (ScannerTreeEngine.isVideo($0) && MediaParser.parse($0.fileName).season == season)
                        }
                    } ?? true
                    if separateFiles || needsMerge {
                        let path = "\(catPath)/\(show.fileName)"
                        let merged = await TVArchiveMerger.plan(group: g, actions: actions, show: show, contents: contents,
                            showPath: path, policy: effective, drive: drive, otherActions: prependedCatMkdirs + newActions.filter { $0.groupId != g.id })
                        newActions.removeAll { $0.groupId == g.id }
                        newActions += merged.actions
                        prependedCatMkdirs += merged.directories
                        stripped.groups[groupIndex].folderNewName = nil
                        incrementalGroups.insert(g.id)
                        let count = merged.actions.filter { $0.kind == "file" && $0.op == "move" }.count
                        let kept = merged.actions.filter { $0.kind == "file" && $0.op == "skip" && $0.blocked != nil }
                        if count == 0 {
                            stripped.groups[groupIndex].archiveScanStatus = .skipped(merged.warnings.first ?? kept.first?.blocked ?? "没有可安全补入的新集")
                        }
                        newFlags.append("自适应目录：「\(show.fileName)」增量归档 \(count) 个视频，跳过 \(kept.count) 个")
                        newFlags += merged.warnings.map { "自适应目录：「\(g.title)」\($0)" }
                        continue
                    }
                }
            }
            // 单独扫描的是季目录。分类 → 作品 → 季，禁止把源作品目录或其他季一起移走。
            if let season = g.standaloneSeason {
                let effective = PolicyResolver.resolve(isTv: true, global: policies, task: plan.taskPolicy, film: g.policyOverride)
                let title = StandardNaming.folderName(title: effective.naming.titles(for: g).folder, year: g.year, tmdbId: g.tmdbId, prefs: effective.naming, installment: g.folderInstallment)
                    + (effective.mergeTvSeries ? "" : separateSuffixes[g.id] ?? "")
                func skip(_ reason: String) {
                    stripped.groups[groupIndex].archiveScanStatus = .skipped(reason)
                    newFlags.append("自适应目录：「\(title) / \(g.folderName)」\(reason)，已留在原地")
                }
                guard effective.organizeEnabled, !g.title.isEmpty, !title.isEmpty,
                      !actions.contains(where: { ($0.kind == "folder" && ($0.op == "mkdir" || $0.op == "rename"))
                          || ($0.kind == "file" && $0.season != nil && $0.season != season) }) else {
                    skip("无法确认单季结构，请从作品目录扫描")
                    continue
                }
                let key = title.lowercased()
                let existing = existingShow
                let shared = (baseActions + prependedCatMkdirs).first {
                    $0.kind == kindCategoryMkdir && $0.mediaKind == "tv" && $0.tmdbId == g.tmdbId
                        && $0.destLabel == catPath && $0.newName.lowercased() == key
                        && $0.archiveTargetAccountId == drive.accountId && $0.enabled && $0.blocked == nil
                }
                let showPath = "\(catPath)/\(existing?.fileName ?? title)"
                if existing == nil && shared == nil && catChildrenCache[catKey]?.contains(key) == true {
                    skip("本次已有同名作品归档计划")
                    continue
                }
                guard !newActions.contains(where: {
                    $0.kind == kindAdaptiveMove && $0.destLabel?.lowercased() == showPath.lowercased() && $0.season == season
                }) else {
                    skip("本次已安排同一季归档")
                    continue
                }

                let normalized = StandardNaming.seasonDirName(season)
                let rename = effective.renameFolders && effective.seasonFolders && normalized != g.folderName
                if rename {
                    // 执行器先改名再移动，源目录也必须没有冲突。
                    guard let siblings = try? await drive.list(folderId: parent),
                          !siblings.contains(where: { $0.fileId != folderId && $0.fileName.lowercased() == normalized.lowercased() }) else {
                        skip("无法安全规范源季目录名")
                        continue
                    }
                    stripped.groups[groupIndex].folderNewName = normalized
                    newActions.append(PlanAction(
                        id: "adaptive-season-rename-\(g.id)", op: "rename", groupId: g.id, fileId: folderId, parentId: parent,
                        oldName: g.folderName, newName: normalized, destParentId: nil, destRef: nil,
                        kind: "folder", mediaKind: "tv", tmdbId: g.tmdbId, season: season, episode: nil,
                        artworkUrl: nil, selected: true, done: false, error: nil,
                        note: "自适应目录：规范季目录名", archiveTargetAccountId: drive.accountId
                    ))
                }
                if existing?.fileId == parent {
                    stripped.groups[groupIndex].archiveScanStatus = .alreadyInLibrary(parentPath: showPath)
                    continue
                }
                var showRef: String?
                if existing == nil {
                    if let shared {
                        showRef = shared.id
                    } else {
                        let ref = categoryRef(catName)
                        let id = UUID().uuidString
                        showRef = id
                        catChildrenCache[catKey]?.insert(key)
                        prependedCatMkdirs.append(PlanAction(
                            id: id, op: "mkdir", groupId: "", fileId: nil, parentId: existingCat?.fileId ?? targetRootId,
                            oldName: "", newName: title, destParentId: existingCat?.fileId, destRef: ref, destLabel: catPath,
                            kind: kindCategoryMkdir, mediaKind: "tv", tmdbId: g.tmdbId, season: nil, episode: nil,
                            artworkUrl: nil, selected: true, done: false, error: nil,
                            note: "自适应目录：创建作品目录 \(title)", archiveTargetAccountId: drive.accountId
                        ))
                    }
                }
                let name = rename ? normalized : g.folderName
                newActions.append(PlanAction(
                    id: "adaptive-move-\(g.id)", op: "move", groupId: g.id, fileId: folderId, parentId: parent,
                    oldName: name, newName: name, destParentId: existing?.fileId, destRef: showRef,
                    destLabel: showPath, kind: kindAdaptiveMove, mediaKind: "tv", tmdbId: g.tmdbId, season: season, episode: nil,
                    artworkUrl: nil, selected: true, done: false, error: nil,
                    note: legacyMoveNotePrefix + showPath, archiveTargetAccountId: drive.accountId
                ))
                continue
            }
            if catChildrenCache[catKey]?.contains(folderFinalName.lowercased()) == true {
                stripped.groups[groupIndex].archiveScanStatus = .skipped("归档目录已有同名作品")
                newFlags.append("自适应目录：目标「\(catPath)」已存在同名目录「\(folderFinalName)」，已留在原地")
                continue
            }
            catChildrenCache[catKey]?.insert(folderFinalName.lowercased())

            let catMkdirId = categoryRef(catName)
            newActions.append(PlanAction(
                id: "adaptive-move-\(g.id)", op: "move", groupId: g.id, fileId: folderId, parentId: parent,
                oldName: folderFinalName, newName: folderFinalName, destParentId: existingCat?.fileId, destRef: catMkdirId,
                destLabel: catPath, kind: kindAdaptiveMove, mediaKind: g.kind, tmdbId: g.tmdbId, season: nil, episode: nil,
                artworkUrl: nil, selected: true, done: false, error: nil,
                note: legacyMoveNotePrefix + catPath, archiveTargetAccountId: drive.accountId
            ))
        }

        stripped.actions = prependedCatMkdirs + newActions
        var seenFlags: Set<String> = []
        stripped.flags = newFlags.filter { seenFlags.insert($0).inserted }
        for i in stripped.groups.indices where replacingGroupId == nil || stripped.groups[i].id == replacingGroupId {
            let gid = stripped.groups[i].id
            stripped.groups[i].actionIds = newActions.filter { $0.groupId == gid }.map(\.id)
        }
        if !incrementalGroups.isEmpty {
            stripped = EpisodeAssets.applyingPolicies(to: stripped, global: policies, groupIds: incrementalGroups)
            stripped.actions = PlanSelection.selectingReferencedCategories(in: stripped.actions, reserved: submitted)
        }
        return stripped.replanningSelectedVersionArchives(only: replacingGroupId)
    }
}

extension PlanAction {
    var isMovieCollectionMemberMove: Bool {
        op == "move" && kind == "folder" && mediaKind == "movie" && destRef != nil
    }
    var isVersionArchive: Bool { id.hasPrefix("version-archive:") }
    var isVersionArchiveFolderMove: Bool {
        op == "move" && (kind == AdaptiveDirectoryPlanner.kindAdaptiveMove || kind == LibraryDestination.kind)
    }
}

extension ScrapePlan {
    /// A collection card can represent several independent directories. Resolve folder
    /// membership from source ancestry, never from the display title or a shared TMDB ID.
    func versionArchiveVideos(in folder: PlanAction, group groupID: String) -> [PlanAction] {
        guard let root = folder.fileId else { return [] }
        let parents = scanParents ?? [:]
        let paths = ProviderKind.ofOrNull(provider)?.idsArePaths == true
        let local = actions.filter { $0.groupId == groupID }
        let sources = PreviewVersions.videoActions(local).filter { $0.kind == "file" && !$0.isVersionArchive }
        return sources.filter { video in
            guard let parent = video.parentId else { return false }
            return ScanPlanUpdater.contains(parent, root: root, parents: parents, paths: paths)
        }
    }

    /// Change a verified, whole-folder archive into a directory dependency and
    /// individual moves for the chosen files. Only pending generated actions are rebuilt.
    func planningVersionArchive(group groupID: String, folderMoves: [PlanAction],
                                selectedVideos: Set<String>) -> ScrapePlan {
        var result = self
        let reserved = Set(submittedActionIds ?? [])
        let local = actions.filter { $0.groupId == groupID && !$0.isVersionArchive }
        let videos = PreviewVersions.videoActions(local)
        let linked = PreviewWorkspaceScope.VersionOption.linked(videos, in: local)
        let originals = Dictionary(grouping: local.filter { !$0.done && !reserved.contains($0.id) }, by: \.fileId)
        let members = Dictionary(grouping: local.filter { linked[$0.id] != nil }, by: { linked[$0.id] ?? "" })
        result.actions.removeAll { $0.groupId == groupID && $0.isVersionArchive && !$0.done && !reserved.contains($0.id) }
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return self }
        var suspended = Set(groups[index].versionSuspendedActions ?? [])
        var generated: [PlanAction] = []
        var occupied = Set<String>()
        let prior = result.actions.filter { $0.isVersionArchive && ($0.done || reserved.contains($0.id)) }
        for archive in folderMoves {
            guard (archive.archiveTargetAccountId == accountId || (archive.kind == LibraryDestination.kind && archive.archiveTargetAccountId == nil)),
                  archive.blocked == nil, archive.enabled,
                  archive.destParentId != nil || archive.destRef != nil,
                  let destination = archive.destLabel, !archive.newName.isEmpty else { continue }
            let prefix = "version-archive:\(archive.id.utf8.count):" + archive.id
            let rootPath = DrivePaths.join(parent: destination, name: archive.newName)
            var directories = Set<String>()
            func directory(id: String, name: String, parent: String?, ref: String?, path: String, season: Int?) {
                guard directories.insert(id).inserted, !prior.contains(where: { $0.id == id }) else { return }
                generated.append(PlanAction(id: id, op: "mkdir", groupId: groupID, fileId: nil, parentId: parent,
                    oldName: "", newName: name, destParentId: parent, destRef: ref, destLabel: path,
                    kind: AdaptiveDirectoryPlanner.kindCategoryMkdir, mediaKind: archive.mediaKind,
                    tmdbId: archive.tmdbId, season: season, episode: nil, artworkUrl: nil, selected: true,
                    done: false, error: nil, note: nil, archiveTargetAccountId: accountId))
            }
            for file in versionArchiveVideos(in: archive, group: groupID) {
                guard let id = file.fileId, selectedVideos.contains(id), !file.done, !reserved.contains(file.id),
                      file.blocked == nil, let parent = file.parentId,
                      !prior.contains(where: { $0.op == "move" && $0.kind == "file" && $0.fileId == id }) else { continue }
                if let entries = scanListings?[parent],
                   !entries.contains(where: { $0.fileId == id && $0.fileName == file.oldName && !$0.isDir }) { continue }
                let season = archive.mediaKind == "tv" && archive.season == nil ? file.season : nil
                let seasonName = season.map { StandardNaming.seasonDirName($0) }
                let path = seasonName.map { DrivePaths.join(parent: rootPath, name: $0) } ?? rootPath
                let ref = season.map { prefix + ":season-\($0)" } ?? prefix
                let related = members[id] ?? []
                func addFile(fileID: String, name: String, kind: String, archiveName: String, from: String) -> Bool {
                    let moveID = prefix + ":file:" + fileID
                    guard occupied.insert(path.lowercased() + "/" + archiveName.lowercased()).inserted,
                          !prior.contains(where: { $0.id == moveID }) else { return false }
                    directory(id: prefix, name: archive.newName, parent: archive.destParentId, ref: archive.destRef,
                              path: destination, season: archive.season)
                    if let seasonName { directory(id: ref, name: seasonName, parent: nil, ref: prefix, path: rootPath, season: season) }
                    generated.append(PlanAction(id: moveID, op: "move", groupId: groupID, fileId: fileID, parentId: from,
                        oldName: name, newName: archiveName, destParentId: nil, destRef: ref, destLabel: path,
                        kind: kind, mediaKind: file.mediaKind, tmdbId: file.tmdbId, season: file.season, episode: file.episode,
                        artworkUrl: nil, selected: true, done: false, error: nil, note: "所选版本逐文件归档",
                        metadataSeason: file.metadataSeason, metadataEpisode: file.metadataEpisode,
                        archiveTargetAccountId: accountId, archiveVideoId: id))
                    suspended.formUnion((originals[fileID] ?? []).filter { $0.selected && $0.op == "move" }.map(\.id))
                    return true
                }
                let renamed = file.op == "rename" && file.selected && PlanSelection.executable(file) ? file.newName : file.oldName
                guard addFile(fileID: id, name: file.oldName, kind: file.kind, archiveName: renamed, from: parent) else { continue }
                for sidecar in Set(related.compactMap { action in
                    ["subtitle", "companion"].contains(action.kind) ? action.fileId : nil
                }).sorted() {
                    let actions = originals[sidecar] ?? []
                    guard let source = actions.first(where: { $0.op == "rename" }) ?? actions.first,
                          let from = source.parentId else { continue }
                    let name = source.op == "rename" && source.selected && PlanSelection.executable(source) ? source.newName : source.oldName
                    _ = addFile(fileID: sidecar, name: source.oldName, kind: source.kind, archiveName: name, from: from)
                }
                for var item in related where item.op == "artwork" && item.selected && !item.done && !reserved.contains(item.id) {
                    suspended.insert(item.id)
                    item.destRef = ref
                    item.destParentId = nil
                    item.destLabel = path
                    item.archiveTargetAccountId = accountId
                    item.archiveVideoId = id
                    item.replaceExisting = false
                    generated.append(item.withId(prefix + ":asset:" + item.id))
                }
            }
        }
        result = PlanSelection.set(plan: result, ids: Array(suspended.subtracting(reserved)), on: false)
        result.actions.append(contentsOf: generated)
        result.actions = PlanSelection.selectingReferencedCategories(in: result.actions, reserved: reserved)
        result.groups[index].versionSuspendedActions = suspended.isEmpty ? nil : suspended.sorted()
        result.groups[index].actionIds = result.actions.filter { $0.groupId == groupID }.map(\.id)
        return result
    }
}

extension ScrapePlan {
    func replanningSelectedVersionArchives(only groupID: String?) -> ScrapePlan {
        var result = self
        for group in groups where groupID == nil || groupID == group.id {
            let excluded = Set(group.versionExcludedVideos ?? [])
            guard !excluded.isEmpty else { continue }
            let folderMoves = result.actions.filter { action in
                action.groupId == group.id && action.isVersionArchiveFolderMove && action.selected
                    && PlanSelection.executable(action)
                    && result.versionArchiveVideos(in: action, group: group.id).contains {
                        $0.fileId.map(excluded.contains) == true
                    }
            }
            guard !folderMoves.isEmpty else { continue }
            let selected = Set(folderMoves.flatMap { result.versionArchiveVideos(in: $0, group: group.id).compactMap(\.fileId) })
                .subtracting(excluded)
            let held = Set(folderMoves.map(\.id)).union(group.versionSuspendedActions ?? [])
            if let index = result.groups.firstIndex(where: { $0.id == group.id }) {
                result.groups[index].versionSuspendedActions = held.sorted()
            }
            result = result.planningVersionArchive(group: group.id, folderMoves: folderMoves, selectedVideos: selected)
        }
        return result
    }

    func versionHeldActionIDs() -> Set<String> {
        let filtered = groups.filter { $0.versionExcludedVideos?.isEmpty == false || $0.versionSuspendedActions?.isEmpty == false }
        guard !filtered.isEmpty else { return [] }
        let byGroup = Dictionary(grouping: actions, by: \.groupId)
        var held = Set<String>()
        for group in filtered {
            let local = byGroup[group.id] ?? []
            held.formUnion(group.versionSuspendedActions ?? [])
            let excluded = Set(group.versionExcludedVideos ?? [])
            guard !excluded.isEmpty else { continue }
            let links = PreviewWorkspaceScope.VersionOption.linked(PreviewVersions.videoActions(local), in: local)
            for action in local {
                if let evidence = action.duplicateEvidence, excluded.contains(evidence.primary.fileId) {
                    held.insert(action.id)
                } else if links[action.id].map(excluded.contains) == true {
                    held.insert(action.id)
                } else if action.affectsSourceFolder, !action.isRetentionMove,
                          versionArchiveVideos(in: action, group: group.id).contains(where: {
                              $0.fileId.map(excluded.contains) == true
                          }) {
                    held.insert(action.id)
                }
            }
        }
        return held
    }
}
