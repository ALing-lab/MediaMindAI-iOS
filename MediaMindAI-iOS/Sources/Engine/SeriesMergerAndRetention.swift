import Foundation
import Observation

/// 跨目录同系列电影与同剧多季归并器（1:1 移植自 Android SeriesMerger.kt）。
public enum SeriesMerger {
    /// 对扫描生成的计划执行跨目录归并：
    /// 1. 同一 TMDB 合集的 2 部以上独立电影目录（且位于同一父目录下）→ 建立 `{tmdb-collection-ID}` 目录并移入；
    /// 2. 同一 TMDB ID 的多季独立剧集目录 → 合并到主剧集目录并保留各自 Season 文件夹。
    public static func mergeIfEnabled(
        _ plan: ScrapePlan,
        enabled: Bool,
        appendTag: Bool,
        mergeMovies: Bool? = nil,
        mergeTv: Bool? = nil
    ) -> ScrapePlan {
        let doMovies = enabled && (mergeMovies ?? true)
        let doTv = enabled && (mergeTv ?? true)
        var out = plan
        if !doTv {
            let suffixes = separateSuffixes(in: plan)
            for index in out.groups.indices {
                let group = out.groups[index]
                guard let suffix = suffixes[group.id], let folder = group.folderId,
                      let row = out.actions.firstIndex(where: { $0.groupId == group.id && $0.fileId == folder &&
                          $0.kind == "folder" && $0.op == "rename" && !$0.done && !(plan.submittedActionIds ?? []).contains($0.id) })
                else { continue }
                let base = group.folderNewName ?? group.folderName
                let name = base.hasSuffix(suffix) ? base : base + suffix
                out.groups[index].folderNewName = name
                out.actions[row].newName = name
            }
        }
        guard doMovies || doTv else { return out }

        // 1. 跨目录同剧多季归并：自动提级 Season XX 子目录 / 重定向缺失季 mkdir 至主剧集目录，避免多套一层外层目录
        // 独立季不能充当作品父目录。归档时各季共享同一个作品目录。
        let (byShow, indices) = mergeableShows(plan, enabled: doTv)
        var removed = Set<String>()
        for (showId, list) in byShow {
            let primary = list[0]
            guard let primaryFolderId = primary.folderId else { continue }
            // 散文件保留原有的只改名语义；它们可以合卡，但不是可移动的作品目录。
            let shared = shareSeasonTargets(list.filter { $0.folderId != nil }, primaryFolder: primaryFolderId,
                                            indices: indices, in: &out, removed: &removed)
            for dup in list.dropFirst() {
                guard let dupFolderId = dup.folderId, dupFolderId != primaryFolderId else { continue }
                let local = (indices[dup.id] ?? []).filter { !shared.contains(out.actions[$0].season ?? -1) }
                let hasShared = local.count != (indices[dup.id]?.count ?? 0)

                // 情况 A：dup 下本来就存在待新建的 Season XX mkdir（散落文件），直接把 mkdir 父目录重定向到 primaryFolderId
                var redirectedSeasonMkdir = false
                for aIdx in local {
                    let a = out.actions[aIdx]
                    if a.groupId == dup.id && a.op == "mkdir" && a.kind == "folder" && a.parentId == dupFolderId && a.season != nil {
                        out.actions[aIdx] = reparent(a, to: primary)
                        redirectedSeasonMkdir = true
                    }
                }

                // 情况 B：dup 内已有独立的季子目录（如 Season 02 / S02），直接把季子目录移入 primaryFolderId 成为主剧集下的 Season XX
                var seasonSubdirIds: [(id: String, name: String, season: Int?)] = []
                var seenSubIds = Set<String>()
                for idx in local {
                    let a = out.actions[idx]
                    if a.op == "rename" && a.kind == "folder" && a.fileId != dupFolderId,
                       let fid = a.fileId, a.parentId == dupFolderId, !seenSubIds.contains(fid) {
                        seenSubIds.insert(fid)
                        seasonSubdirIds.append((fid, a.newName.isEmpty ? a.oldName : a.newName, a.season))
                    } else if a.kind == "file", a.season != nil, ["rename", "skip"].contains(a.op),
                              let pid = a.parentId, pid != dupFolderId, !seenSubIds.contains(pid) {
                        seenSubIds.insert(pid)
                        let sLabel = a.season.map { StandardNaming.seasonDirName($0) } ?? dup.folderName
                        seasonSubdirIds.append((pid, sLabel, a.season))
                    }
                }

                if !seasonSubdirIds.isEmpty {
                    for sub in seasonSubdirIds {
                        if out.actions.contains(where: { $0.op == "move" && $0.kind == "folder" && $0.fileId == sub.id && $0.destParentId == primaryFolderId }) {
                            continue
                        }
                        let moveAct = PlanAction(
                            id: "merge-\(UUID().uuidString.prefix(8).lowercased())",
                            op: "move",
                            groupId: primary.id,
                            fileId: sub.id,
                            parentId: dupFolderId,
                            oldName: sub.name,
                            newName: sub.name,
                            destParentId: primaryFolderId,
                            destRef: nil,
                            kind: "folder",
                            mediaKind: "tv",
                            tmdbId: showId,
                            season: sub.season,
                            episode: nil,
                            artworkUrl: nil,
                            selected: true,
                            done: false,
                            error: nil,
                            note: "同剧多季归并：将「\(sub.name)」直接移入《\(primary.title)》"
                        )
                        out.actions.append(moveAct)
                        if let pIdx = out.groups.firstIndex(where: { $0.id == primary.id }) {
                            out.groups[pIdx].actionIds.append(moveAct.id)
                        }
                    }
                    out.flags.append("同剧多季归并：已将「\(dup.folderName)」季目录合并至「\(primary.folderName)」")
                } else if redirectedSeasonMkdir {
                    out.flags.append("同剧多季归并：已将「\(dup.folderName)」分集规划移入「\(primary.folderName)」")
                } else if !hasShared {
                    if out.actions.contains(where: { $0.op == "move" && $0.kind == "folder" && $0.fileId == dupFolderId && $0.destParentId == primaryFolderId }) {
                        continue
                    }
                    let origParent = out.actions.first(where: { $0.fileId == dupFolderId })?.parentId
                    let moveAct = PlanAction(
                        id: "merge-\(UUID().uuidString.prefix(8).lowercased())",
                        op: "move",
                        groupId: primary.id,
                        fileId: dupFolderId,
                        parentId: origParent,
                        oldName: dup.folderName,
                        newName: dup.folderName,
                        destParentId: primaryFolderId,
                        destRef: nil,
                        kind: "folder",
                        mediaKind: "tv",
                        tmdbId: showId,
                        season: nil,
                        episode: nil,
                        artworkUrl: nil,
                        selected: true,
                        done: false,
                        error: nil,
                        note: "同剧多季跨目录归并至《\(primary.title)》"
                    )
                    out.actions.append(moveAct)
                    if let pIdx = out.groups.firstIndex(where: { $0.id == primary.id }) {
                        out.groups[pIdx].actionIds.append(moveAct.id)
                    }
                    out.flags.append("同剧多季归并：已将「\(dup.folderName)」规划移入「\(primary.folderName)」")
                }
            }
        }

        if !removed.isEmpty { out.actions.removeAll { removed.contains($0.id) } }

        // 2. 跨目录同系列电影合集归并（同一父目录下 2 部以上属于同一 TMDB Collection 的独立电影目录）
        let movieColGroups = doMovies ? out.groups.filter { $0.kind == "movie" && $0.collectionId != nil && $0.folderId != nil } : []
        let byCol = Dictionary(grouping: movieColGroups) { $0.collectionId ?? -1 }.filter { $0.key > 0 && Set($0.value.compactMap(\.tmdbId)).count >= 2 }
        for (cid, list) in byCol {
            guard sharesOverrides(list, with: list[0]) else { continue }
            // 光鸭逐部归档与本地建合集互斥。仍合并展示卡，保留带有正确电影标记的原目录名。
            if plan.provider == ProviderKind.guangya.rawValue, plan.taskPolicy?.renameOnly != true,
               let defaults = plan.policySnapshot?.defaults.applying(plan.taskPolicy),
               defaults.hasArchiveTarget(for: plan.accountId),
               defaults.applying(list[0].policyOverride).hasArchiveTarget(for: plan.accountId) {
                let groupIDs = Set(list.map(\.id))
                let submitted = Set(plan.submittedActionIds ?? [])
                // 手动重规划可能已经生成归档动作，不能移除其依赖的改名或再次安排移动。
                guard !out.actions.contains(where: {
                    groupIDs.contains($0.groupId) && ($0.done || submitted.contains($0.id)
                        || $0.kind == LibraryDestination.kind || AdaptiveDirectoryPlanner.isManagedArchiveAction($0))
                }) else { continue }
                var memberFolders: [String: String] = [:]
                for movie in list {
                    guard let tag = MediaParser.tmdbHint(movie.folderName), tag.kind != "tv",
                          tag.id > 0, tag.id == movie.tmdbId else { continue }
                    memberFolders[movie.id] = movie.folderId
                }
                out.actions.removeAll { action in
                    guard let id = action.fileId, memberFolders[action.groupId] == id else { return false }
                    return action.op == "rename" && action.kind == "folder" && action.mediaKind == "movie"
                }
                continue
            }
            // 仅当这些电影目录共享同一个父目录时才建合集文件夹，避免跨磁盘/跨根目录误移
            let parents = Set(list.compactMap { g in out.actions.first(where: { $0.fileId == g.folderId })?.parentId })
            guard parents.count == 1, let sharedParent = parents.first else { continue }
            let colName = list.compactMap(\.collectionName).first ?? list[0].title
            let colFolderName = MediaParser.buildCollectionName(name: colName, collectionId: cid, appendTag: appendTag)
            if out.actions.contains(where: { $0.op == "mkdir" && $0.mediaKind == "collection" && $0.tmdbId == cid && $0.parentId == sharedParent }) {
                continue
            }
            let mkId = "mkcol-\(UUID().uuidString.prefix(8).lowercased())"
            let primaryGroupId = list[0].id
            out.actions.append(PlanAction(
                id: mkId,
                op: "mkdir",
                groupId: primaryGroupId,
                fileId: nil,
                parentId: sharedParent,
                oldName: "",
                newName: colFolderName,
                destParentId: sharedParent,
                destRef: nil,
                kind: "folder",
                mediaKind: "collection",
                tmdbId: cid,
                season: nil,
                episode: nil,
                artworkUrl: nil,
                selected: true,
                done: false,
                error: nil,
                note: "创建电影系列合集目录"
            ))
            var addedColIds: [String] = [mkId]
            for mv in list {
                guard let fid = mv.folderId else { continue }
                let mvId = "mvcol-\(UUID().uuidString.prefix(8).lowercased())"
                addedColIds.append(mvId)
                out.actions.append(PlanAction(
                    id: mvId,
                    op: "move",
                    groupId: primaryGroupId,
                    fileId: fid,
                    parentId: sharedParent,
                    oldName: mv.folderName,
                    newName: mv.folderName,
                    destParentId: nil,
                    destRef: mkId,
                    kind: "folder",
                    mediaKind: "movie",
                    tmdbId: mv.tmdbId,
                    season: nil,
                    episode: nil,
                    artworkUrl: nil,
                    selected: true,
                    done: false,
                    error: nil,
                    note: "归并至系列合集「\(colFolderName)」"
                ))
            }
            if let pIdx = out.groups.firstIndex(where: { $0.id == primaryGroupId }) {
                out.groups[pIdx].actionIds.append(contentsOf: addedColIds)
            }
            out.flags.append("同系列电影归并：已将 \(list.count) 部《\(colName)》电影规划归入「\(colFolderName)」")
        }

        return mergeCards(out, mergeMovies: doMovies, byShow: byShow)
    }

    /// 跨文件夹合并同剧多季与同系列电影合集为同一张作品卡（即使文件分散在不同目录）。
    public static func mergeSplitTvSeasons(_ plan: ScrapePlan, mergeMovies: Bool = true, mergeTv: Bool = true) -> ScrapePlan {
        mergeCards(plan, mergeMovies: mergeMovies, byShow: mergeableShows(plan, enabled: mergeTv).0)
    }

    private static func mergeCards(_ plan: ScrapePlan, mergeMovies: Bool, byShow: [Int: [PlanGroup]]) -> ScrapePlan {
        var remap: [String: String] = [:]
        var secondaryRoots: [String: [PlanRoot]] = [:]
        var upgradedCollectionTitle: [String: String] = [:]
        var droppedDuplicateFolderRenameIds = Set<String>()
        var extraFlags: [String] = []

        // 1. 同一 TMDB 剧集（即使分散在不同目录）统一合并到主作品卡
        for bucket in byShow.values {
            let primary = bucket[0]
            for extra in bucket.dropFirst() {
                remap[extra.id] = primary.id
                if let id = extra.folderId {
                    let parent = plan.actions.first { $0.groupId == extra.id && $0.fileId == id && $0.kind == "folder" }?.parentId
                        ?? plan.roots.first { $0.folderId == id }?.parentId
                    secondaryRoots[primary.id, default: []].append(PlanRoot(folderId: id, name: extra.folderName, parentId: parent))
                }
                // 避免副目录与主目录重命名为相同剧集目录名，并去重副目录重复的整剧级素材
                let dupArtNames: Set<String> = ["tvshow.nfo", "poster.jpg", "fanart.jpg", "backdrop.jpg", "clearlogo.png"]
                for act in plan.actions where act.groupId == extra.id {
                    if let fid = extra.folderId, act.op == "rename", act.kind == "folder", act.fileId == fid {
                        droppedDuplicateFolderRenameIds.insert(act.id)
                    } else if act.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove {
                        droppedDuplicateFolderRenameIds.insert(act.id)
                    } else if act.op == "artwork", dupArtNames.contains(act.newName.lowercased()) {
                        droppedDuplicateFolderRenameIds.insert(act.id)
                    }
                }
            }
            extraFlags.append("已合并《\(primary.title)》跨目录 \(bucket.count) 组剧集为同一作品卡")
        }

        // 2. 同一 TMDB 系列电影合集（即使分散在不同目录）统一合并为一张合集作品卡
        let movieGroups = mergeMovies ? plan.groups.filter { $0.kind == "movie" && ($0.collectionId ?? 0) > 0 } : []
        let byCollection = Dictionary(grouping: movieGroups) { $0.collectionId ?? -1 }
        for (_, bucket) in byCollection where Set(bucket.compactMap(\.tmdbId)).count >= 2 {
            guard sharesOverrides(bucket, with: bucket[0]) else { continue }
            let primary = bucket[0]
            let colName = bucket.compactMap(\.collectionName).first(where: { !$0.isEmpty }) ?? primary.title
            upgradedCollectionTitle[primary.id] = colName
            for extra in bucket.dropFirst() {
                remap[extra.id] = primary.id
            }
            extraFlags.append("已合并《\(colName)》系列 \(bucket.count) 部电影为同一作品卡")
        }

        guard !remap.isEmpty else { return plan }
        let newActions = plan.actions.compactMap { a -> PlanAction? in
            if droppedDuplicateFolderRenameIds.contains(a.id) { return nil }
            guard let targetGid = remap[a.groupId] else { return a }
            var copy = a
            copy.groupId = targetGid
            return copy
        }
        let newGroups = plan.groups.filter { remap[$0.id] == nil }.map { g -> PlanGroup in
            var copy = g
            if let roots = secondaryRoots[g.id] { copy.mergedTVRoots = (g.mergedTVRoots ?? []) + roots }
            if let colTitle = upgradedCollectionTitle[copy.id] {
                copy.kind = "collection"
                copy.title = colTitle
            }
            copy.actionIds = newActions.filter { $0.groupId == copy.id }.map { $0.id }
            return copy
        }
        var out = plan
        out.actions = newActions
        out.groups = newGroups
        out.flags.append(contentsOf: extraFlags)
        return out
    }

    /// 仅合并同一份扫描中尚未提交、未手工指定去向的作品；不重写增量归档或另一账号的动作。
    private static func mergeableShows(_ plan: ScrapePlan, enabled: Bool) -> ([Int: [PlanGroup]], [String: [Int]]) {
        guard enabled else { return ([:], [:]) }
        let tv = plan.groups.filter { $0.kind == "tv" && ($0.tmdbId ?? 0) > 0 && $0.standaloneSeason == nil }
        let shows = Dictionary(grouping: tv) { $0.tmdbId ?? -1 }.filter { $0.value.count > 1 }
        guard !shows.isEmpty, !plan.accountId.isEmpty else { return ([:], [:]) }
        let indices = Dictionary(grouping: plan.actions.indices) { plan.actions[$0].groupId }
        let reserved = Set(plan.submittedActionIds ?? [])
        func eligible(_ group: PlanGroup) -> Bool {
            guard !group.confirmRequired, group.confidence != "低", group.warn == nil, group.folderId?.isEmpty != true,
                  ManualConfirmation.evaluateGroup(group, actions: []).isEmpty else { return false }
            return (indices[group.id] ?? []).allSatisfy { i in
                let a = plan.actions[i]
                if a.kind == "surplus_episode" { return true }
                if ["mkdir", "move", "skip"].contains(a.op) && (!a.selected || !a.enabled || a.blocked != nil) { return false }
                return !a.done && !reserved.contains(a.id) && a.archiveVideoId == nil && a.op != "unmatched"
                    && a.kind != DuplicateRetentionPlanner.kindRetentionDuplicate
                    && !AdaptiveDirectoryPlanner.isManagedArchiveAction(a) && a.kind != LibraryDestination.kind
                    && (a.kind != "file" || a.tmdbId == nil || a.tmdbId == group.tmdbId)
            }
        }
        let digests = DuplicateRetentionPlanner.verifiedVideos(in: plan)
        let verified = shows.filter { _, list in
            // 两份相同片单必须保留独立的移动、归档及撤销边界。展示层按作品合卡。
            var inventories = Set<[String]>()
            var contentSets = Set<[DuplicateRetentionPlanner.VideoKey: Int]>()
            for group in list {
                let actions = (indices[group.id] ?? []).map { plan.actions[$0] }
                let files = PreviewVersions.inventoryNames(actions)
                if !digests.isEmpty {
                    let keys = PreviewVersions.videoActions(actions).compactMap { digests[$0.fileId ?? ""]?.key }
                    if !keys.isEmpty, keys.count == files.count {
                        let counts = Dictionary(grouping: keys, by: { $0 }).mapValues(\.count)
                        if !contentSets.insert(counts).inserted { return false }
                    }
                }
                if !files.isEmpty, files.count > 1 || plan.scanListings != nil,
                   !inventories.insert(files).inserted { return false }
            }
            let folders = list.compactMap(\.folderId)
            return sharesOverrides(list, with: list[0]) && list.allSatisfy(eligible)
                && Set(folders).count == folders.count
        }
        return (verified.mapValues { list in
            let actions = list.flatMap { indices[$0.id] ?? [] }.map { plan.actions[$0] }
            return orderedShows(list, videos: PreviewVersions.videoActions(actions))
        }, indices)
    }

    /// 只按季和集号计数，不能让同一集的多个版本改变主目录。路径和稳定 ID 用于打破平局。
    static func orderedShows(_ groups: [PlanGroup], videos: [PlanAction]) -> [PlanGroup] {
        let grouped = Dictionary(grouping: videos, by: \.groupId)
        let ranks = groups.map { group in
            let seasons = Dictionary(grouping: grouped[group.id] ?? []) { $0.metadataSeason ?? $0.season ?? 0 }
            let first = seasons.keys.filter { $0 > 0 }.min() ?? Int.max
            let episodes = Set((seasons[first] ?? []).compactMap { $0.metadataEpisode ?? $0.episode })
            return (group, (group.folderId == nil ? 1 : 0, first, episodes.contains(1) ? 0 : 1,
                            -episodes.count, group.folderPath ?? group.folderName, group.folderId ?? ""))
        }
        return ranks.sorted { $0.1 < $1.1 }.map { $0.0 }
    }

    /// 分别归档时先区分季号，同一季的多个来源再按稳定顺序编号。
    static func separateSuffixes(in plan: ScrapePlan) -> [String: String] {
        let tv = plan.groups.filter { $0.kind == "tv" && ($0.tmdbId ?? 0) > 0 && $0.folderId != nil && $0.standaloneSeason == nil }
        let groups = Dictionary(grouping: tv, by: \.tmdbId).values.filter { $0.count > 1 }
        guard !groups.isEmpty else { return [:] }
        let local = Dictionary(grouping: PreviewVersions.videoActions(plan.actions), by: \.groupId)
        var names: [String: String] = [:]
        for shows in groups {
            let seasons = Dictionary(grouping: shows) { show in
                Set((local[show.id] ?? []).compactMap(\.season)).sorted().map { String(format: "S%02d", $0) }.joined(separator: "-")
            }
            for (season, list) in seasons where !season.isEmpty {
                let ordered = orderedShows(list, videos: list.flatMap { local[$0.id] ?? [] })
                for (i, group) in ordered.enumerated() {
                    let suffix = " - " + season + (list.count > 1 ? " - 来源 \(i + 1)" : "")
                    names[group.id] = suffix
                }
            }
        }
        return names
    }

    private static func reparent(_ a: PlanAction, to group: PlanGroup) -> PlanAction {
        PlanAction(id: a.id, op: a.op, groupId: group.id, fileId: a.fileId, parentId: group.folderId,
            oldName: a.oldName, newName: a.newName, destParentId: a.op == "mkdir" ? group.folderId : nil,
            destRef: a.destRef, destLabel: a.destLabel, kind: a.kind, mediaKind: a.mediaKind, tmdbId: a.tmdbId,
            season: a.season, episode: a.episode, artworkUrl: a.artworkUrl,
            selected: a.selected, enabled: a.enabled, blocked: a.blocked, done: a.done, error: a.error, note: a.note,
            metadataSeason: a.metadataSeason, metadataEpisode: a.metadataEpisode, replaceExisting: a.replaceExisting,
            folderPath: group.folderPath, artworkUrlQuality: a.artworkUrlQuality,
            artworkRenderConfig: a.artworkRenderConfig, artworkScanState: a.artworkScanState)
    }

    /// 同一集的不同版本保留各自文件名。先选定一个季目录，再让所有文件共用该目录或同一 mkdir 引用。
    private static func shareSeasonTargets(_ groups: [PlanGroup], primaryFolder: String, indices: [String: [Int]],
                                           in plan: inout ScrapePlan, removed: inout Set<String>) -> Set<Int> {
        let primary = groups[0]
        let rows = groups.flatMap { indices[$0.id] ?? [] }.filter { plan.actions[$0].season != nil }
        let bySeason = Dictionary(grouping: rows) { plan.actions[$0].season ?? -1 }
        var shared = Set<Int>()
        for (season, ids) in bySeason where season >= 0 {
            let owners = Set(ids.compactMap { i -> String? in
                let a = plan.actions[i]
                if a.kind == "folder" && ["rename", "skip"].contains(a.op) { return a.groupId }
                return a.kind == "file" && (a.episode ?? 0) > 0 && a.op != "unmatched" ? a.groupId : nil
            })
            guard owners.count > 1, ids.contains(where: { plan.actions[$0].kind == "file" }) else { continue }
            shared.insert(season)
            let own = ids.map { plan.actions[$0] }.filter { $0.groupId == primary.id }
            let label = StandardNaming.seasonDirName(season)
            let moving = Set(own.filter { $0.op == "move" }.compactMap(\.fileId))
            let existing = Set(own.compactMap { a -> String? in
                if a.kind == "folder" && ["rename", "skip"].contains(a.op) && a.parentId == primaryFolder { return a.fileId }
                guard a.kind == "file" else { return nil }
                if a.op == "move" { return a.destParentId }
                return ["rename", "skip"].contains(a.op) && !moving.contains(a.fileId ?? "") && a.parentId != primaryFolder
                    ? a.parentId : nil
            })
            let creates = own.filter { $0.kind == "folder" && $0.op == "mkdir" && $0.parentId == primaryFolder }
            guard existing.count + creates.count <= 1,
                  creates.allSatisfy({ $0.selected && $0.enabled && $0.blocked == nil }) else {
                plan.flags.append("《\(primary.title)》\(label) 目标不唯一或未启用，保留各来源目录")
                continue
            }
            var ref = creates.first?.id
            let dest = existing.first
            if dest == nil && ref == nil {
                let id = UUID().uuidString
                ref = id
                plan.actions.append(PlanAction(id: id, op: "mkdir", groupId: primary.id, fileId: nil,
                    parentId: primaryFolder, oldName: "", newName: label, destParentId: nil, destRef: nil,
                    kind: "folder", mediaKind: "tv", tmdbId: primary.tmdbId, season: season, episode: nil,
                    artworkUrl: nil, selected: true, done: false, error: nil, note: "创建共用季目录"))
            }
            let files: Set<String> = ["file", "subtitle", "companion"]
            var occupied = Set(own.filter { files.contains($0.kind) }.map { $0.newName.lowercased() })
            var posters = Set(own.filter { $0.op == "artwork" && $0.episode == nil }.map(\.newName))
            let byGroup = Dictionary(grouping: ids) { plan.actions[$0].groupId }
            for extra in groups.dropFirst() {
                guard let bucket = byGroup[extra.id], owners.contains(extra.id) else { continue }
                let source = bucket.map { plan.actions[$0] }
                let moved = Set(source.filter { $0.op == "move" }.compactMap(\.fileId))
                // 同一集可能既有冲突副本，也有能安全移入的另一版，按源视频身份关联而非按集号拦截。
                let videos = Dictionary(grouping: source.filter { $0.kind == "file" && ["rename", "skip"].contains($0.op) }, by: \.episode)
                func owner(_ a: PlanAction) -> String? {
                    if a.kind == "file" { return a.fileId }
                    return videos[a.episode]?.filter {
                        $0.parentId == a.parentId &&
                        ScannerTvAndBdmv.companionSuffix(fileName: a.newName, videoBase: MediaParser.splitNameExt($0.newName).0) != nil
                    }.max { $0.newName.count < $1.newName.count }?.fileId ?? a.fileId
                }
                let collisions = Set(source.filter {
                    files.contains($0.kind) && occupied.contains($0.newName.lowercased())
                }.compactMap(owner))
                for index in bucket {
                    let a = plan.actions[index]
                    if a.op == "artwork" && a.episode == nil {
                        if posters.insert(a.newName).inserted { plan.actions[index] = reparent(a, to: primary) }
                        else { removed.insert(a.id) }
                        continue
                    }
                    if a.kind == "folder" && ["mkdir", "rename"].contains(a.op) {
                        removed.insert(a.id)
                        continue
                    }
                    let sidecar = EpisodeAssets.isSidecar(a)
                    guard files.contains(a.kind) || sidecar else { continue }
                    if !collisions.isEmpty, let episode = a.episode, let key = owner(a), collisions.contains(key) {
                        if a.kind == "file", a.op != "move", let showID = primary.tmdbId {
                            plan.actions[index] = ScannerTvAndBdmv.conflictingEpisode(
                                CloudEntry(fileId: key, fileName: a.oldName, isDir: false), parentId: a.parentId,
                                groupId: extra.id, showId: showID, season: season, episode: episode,
                                target: a.newName, flags: &plan.flags)
                        } else { removed.insert(a.id) }
                        continue
                    }
                    if a.op == "move" || sidecar {
                        plan.actions[index].destParentId = dest
                        plan.actions[index].destRef = ref
                        plan.actions[index].destLabel = label
                    } else if ["rename", "skip"].contains(a.op), let id = a.fileId, let parent = a.parentId,
                              !moved.contains(id), parent != dest, a.selected, a.enabled, a.blocked == nil {
                        var move = ScannerTreeEngine.makeMoveAction(gid: extra.id,
                            entry: CloudEntry(fileId: id, fileName: a.oldName, isDir: false), fromId: parent,
                            name: a.newName, destId: dest, destLabel: label, destRef: ref, kind: a.kind,
                            note: "同剧同季归并至 \(label)", season: season, episode: a.episode)
                        move.folderPath = a.folderPath
                        plan.actions.append(move)
                    }
                    occupied.insert(a.newName.lowercased())
                }
            }
        }
        return shared
    }

    private static func sharesOverrides(_ groups: [PlanGroup], with primary: PlanGroup) -> Bool {
        let policy = FilmOverride(primary.policyOverride).policy
        guard policy?.renameOnly != true else { return false }
        return groups.dropFirst().allSatisfy { group in
            FilmOverride(group.policyOverride).policy == policy
                && (group.kind != "tv" || (group.episodeStrategy == primary.episodeStrategy && group.episodeGroupId == primary.episodeGroupId))
        }
    }
}

/// 检查计划中争用同一目标名称的操作。
public enum ConflictDetector {
    public struct Conflict: Identifiable, Sendable {
        public let id = UUID()
        public let parentId: String
        public let targetName: String
        public let actionIds: [String]

        public init(parentId: String, targetName: String, actionIds: [String]) {
            self.parentId = parentId
            self.targetName = targetName
            self.actionIds = actionIds
        }
    }

    public static func detect(in actions: [PlanAction]) -> [Conflict] {
        let claims = actions.filter { action in
            guard action.selected, !action.isRetentionMove, !action.newName.isEmpty else { return false }
            if action.op == "skip" {
                // 已符合命名的文件仍占用原路径，其他文件改名或移入时需要检查它。
                return action.enabled && !action.done && action.blocked == nil
                    && action.fileId?.isEmpty == false && action.parentId != nil && action.oldName == action.newName
            }
            return action.op != "delete" && PlanSelection.executable(action)
        }
        struct Target: Hashable {
            let directory: String
            let isPlannedDirectory: Bool
            let name: String
        }
        let grouped = Dictionary(grouping: claims) { action in
            Target(directory: action.destRef ?? action.destParentId ?? action.parentId ?? "root",
                   isPlannedDirectory: action.destRef != nil, name: action.newName.lowercased())
        }
        return grouped.compactMap { target, list -> Conflict? in
            guard list.count > 1, list.contains(where: { $0.op != "skip" }) else { return nil }
            let conflicting = list.filter { action in
                list.contains { other in action.id != other.id && clash(action, other) }
            }
            guard let first = conflicting.first else { return nil }
            return Conflict(parentId: target.directory, targetName: first.newName, actionIds: conflicting.map(\.id))
        }.sorted { ($0.targetName, $0.parentId) < ($1.targetName, $1.parentId) }
    }

    private static func clash(_ first: PlanAction, _ second: PlanAction) -> Bool {
        if let id = first.fileId, !id.isEmpty, id == second.fileId { return false }
        if first.op == "artwork" { return !followsCompanion(first, second) }
        if second.op == "artwork" { return !followsCompanion(second, first) }
        return true
    }

    private static func followsCompanion(_ asset: PlanAction, _ source: PlanAction) -> Bool {
        guard source.kind == "companion", source.fileId?.isEmpty == false,
              ["skip", "rename", "move"].contains(source.op),
              (asset.destRef ?? asset.destParentId ?? asset.parentId)?.isEmpty == false,
              (source.destRef ?? source.destParentId ?? source.parentId)?.isEmpty == false,
              !asset.groupId.isEmpty, asset.groupId == source.groupId else { return false }
        if let tmdb = asset.tmdbId, let other = source.tmdbId, tmdb != other { return false }
        if EpisodeAssets.isSidecar(asset) {
            return asset.season != nil && asset.season == source.season
                && asset.episode != nil && asset.episode == source.episode
        }
        guard asset.episode == nil, source.episode == nil else { return false }
        if let season = source.season, season != asset.season { return false }
        let name = asset.newName.lowercased()
        switch asset.kind {
        case "image":
            let role = ExistingAssets.imageRole(of: name)
            return role == "poster" || role == "background"
        case "clearlogo": return ExistingAssets.imageRole(of: name) == "logo"
        case "movie_nfo": return name == "movie.nfo"
        case "tvshow_nfo": return name == "tvshow.nfo"
        case "season_nfo": return name == "season.nfo" && asset.season != nil && asset.season == source.season
        default: return false
        }
    }
}

/// 保留区项（对标 Android RetentionZone：用于暂存待人工确认删除/洗版/隔离的文件，避免误删）。
public struct RetentionItem: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let accountId: String
    public let provider: String
    public let fileId: String
    public let fileName: String
    public let originalParentId: String
    public let reason: String
    public let parkedAt: Date
    // 旧版记录缺少这些字段，仍可展示，不能用当前路径的内容补签旧记录。
    public let retainedEntry: CloudEntry?
    public let retentionRootId: String?
    public let accountBinding: String?

    public init(id: String = UUID().uuidString, accountId: String, provider: String, fileId: String,
                fileName: String, originalParentId: String, reason: String, parkedAt: Date = Date(),
                retainedEntry: CloudEntry? = nil, retentionRootId: String? = nil, accountBinding: String? = nil) {
        self.id = id
        self.accountId = accountId
        self.provider = provider
        self.fileId = fileId
        self.fileName = fileName
        self.originalParentId = originalParentId
        self.reason = reason
        self.parkedAt = parkedAt
        self.retainedEntry = retainedEntry
        self.retentionRootId = retentionRootId
        self.accountBinding = accountBinding
    }
}

@MainActor
@Observable
public final class RetentionZoneStore {
    public static let shared = RetentionZoneStore()

    public private(set) var items: [RetentionItem] = []
    private let fileUrl: URL

    init(fileURL: URL? = nil) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = dir.appendingPathComponent("MediaMindAI", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.fileUrl = fileURL ?? folder.appendingPathComponent("retention_zone.json")
        if let data = try? Data(contentsOf: fileUrl), let list = try? JSONDecoder().decode([RetentionItem].self, from: data) {
            self.items = list
        }
    }

    public func add(_ item: RetentionItem) {
        if !items.contains(where: { $0.accountId == item.accountId && $0.fileId == item.fileId }) {
            items.insert(item, at: 0)
            persist()
        }
    }

    public func remove(id: String) {
        items.removeAll { $0.id == id }
        persist()
    }

    public func clear() {
        items.removeAll()
        try? FileManager.default.removeItem(at: fileUrl)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: fileUrl, options: .atomic)
        }
    }
}
