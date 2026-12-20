import Foundation

/// 1:1 逐行复刻自 Android `DuplicateRetentionPlanner.kt`（156 行）：
/// 仅对「确定重复」（字节大小一致 > 0 且同算法强格式内容哈希 MD5/SHA-1/SHA-256 完全相同）的多余副本
/// 规划移入「重复保留区/确定重复」（主本保留不动，冗余副本原有 rename/move 自动禁用）；
/// 多版本共存正常保留，疑似重复与命名冲突保留原位并写入提示。
public enum DuplicateRetentionPlanner {
    public static let kindRetentionDuplicate = "retention_duplicate"

    /// 随计划、排队确认和重试快照一起保存，两端都要与扫描时的内容相符。
    public struct Evidence: Codable, Hashable, Sendable {
        let accountId: String
        let primary: CloudEntry
        let candidate: CloudEntry

        private func relocated(_ file: CloudEntry, paths: Bool, remap: IdRemap,
                               history: [ReversibleWalRecord]) throws -> CloudEntry {
            guard var parent = file.parentFileId, !file.isDir, !file.fileId.isEmpty else {
                throw DriveError.invalidInput("重复文件的扫描位置不完整，请重新扫描")
            }
            var id = file.fileId
            var name = file.fileName
            if paths {
                guard DrivePaths.join(parent: parent, name: name) == id, let mapped = try remap.resolve(id) else {
                    throw DriveError.invalidInput("重复文件的原路径无法确认，请重新扫描")
                }
                id = mapped
                parent = DrivePaths.parentOf(id)
                name = DrivePaths.nameOf(id)
            } else {
                // 稳定 ID 在移动后通常不变，只按本计划已生效的日志跟踪父目录和文件名。
                for row in history where row.accountId == accountId && row.state == "applied" &&
                    (row.operation == "rename" || row.operation == "move") && row.before?.id == id {
                    guard let before = row.before, let after = row.after, !after.directory, !after.id.isEmpty,
                          before.parent == parent, before.name == name, before.size == file.size, after.size == file.size else {
                        throw DriveError.invalidInput("重复文件的位置变更记录不一致，请重新扫描")
                    }
                    id = after.id
                    parent = after.parent
                    name = after.name
                }
            }
            return CloudEntry(fileId: id, fileName: name, isDir: false, size: file.size, parentFileId: parent,
                              etag: file.etag, contentHash: file.contentHash, hashAlgorithm: file.hashAlgorithm)
        }

        func located(drive: any CloudDrive, remap: IdRemap, history: [ReversibleWalRecord]) throws -> Evidence {
            guard !accountId.isEmpty, accountId == drive.accountId, primary.fileId != candidate.fileId,
                  ContentDigest.isSameContent(primary, candidate) else {
                throw DriveError.invalidInput("主本和副本的扫描证据不完整，请重新扫描")
            }
            let keep = try relocated(primary, paths: drive.kind.idsArePaths, remap: remap, history: history)
            let copy = try relocated(candidate, paths: drive.kind.idsArePaths, remap: remap, history: history)
            guard keep.fileId != copy.fileId else { throw DriveError.invalidInput("主本与副本指向同一文件，已停止移动") }
            return Evidence(accountId: accountId, primary: keep, candidate: copy)
        }

        func verifiedCopy(drive: any CloudDrive) async throws -> CloudEntry {
            func check(_ expected: CloudEntry, role: String) async throws -> CloudEntry {
                guard let parent = expected.parentFileId else { throw DriveError.invalidInput("缺少\(role)所在目录") }
                let live = try await RetentionFileCheck.locate(drive: drive, parent: parent,
                                                               id: expected.fileId, name: expected.fileName)
                guard ContentDigest.isSameContent(expected, live) else {
                    throw DriveError.invalidInput("\(role)已变化或缺少完整摘要，副本保留在原处，请重新扫描")
                }
                return live
            }
            let copy = try await check(candidate, role: "副本")
            let keep = try await check(primary, role: "主本")
            guard ContentDigest.isSameContent(keep, copy) else {
                throw DriveError.invalidInput("主本与副本内容不同，已停止移动")
            }
            return copy
        }
    }

    /// 互补的重叠集并不一定是相同内容，只按扫描时的原件身份复核，单独登记以便恢复。
    static func moveSurplus(action: PlanAction, workTitle: String, ops: ReversibleTransaction,
                            engine: RetentionZoneEngine = .shared) async throws -> RetentionZoneEngine.Record {
        guard action.isRetentionMove, action.surplusFiles == nil, let file = action.surplusMembers.first else {
            throw DriveError.invalidInput("缺少互补片源的扫描记录，已留在原地")
        }
        return try await moveSurplusFile(file, key: action.id, workTitle: workTitle, ops: ops, engine: engine)
    }

    /// 计划只有一个步骤。每个原件保留独立的可撤销回执，重试时只处理未完成的原件。
    @MainActor
    static func moveSurplusBatch(action: PlanAction, workTitle: String, ops: ReversibleTransaction,
                                 prior: [ReversibleWalRecord], engine: RetentionZoneEngine = .shared,
                                 canContinue: @MainActor () async -> Bool = { true }) async throws {
        guard action.isSurplusEpisode, action.isRetentionMove, let files = action.surplusFiles, !files.isEmpty,
              Set(files.map(\.fileId)).count == files.count else {
            throw DriveError.invalidInput("互补清单已变化，请重新扫描")
        }
        let account = ops.drive.accountId
        let receipts = Dictionary(grouping: prior.filter {
            $0.accountId == account && $0.operation == "retention_move" && $0.state == "applied"
        }, by: \.actionId)
        for (index, file) in files.enumerated() {
            guard !Task.isCancelled, await canContinue() else { throw CancellationError() }
            let key = action.retentionKey(index)
            let previous = receipts[key] ?? []
            let current = ops.wal.find(taskId: ops.taskId, actionId: key)
            if let row = previous.first ?? current, row.state == "applied" {
                guard previous.count <= 1, row.before?.id == file.fileId, row.before?.name == file.name,
                      row.before?.parent == file.parent, row.before?.directory == file.evidence?.isDir,
                      file.evidence?.isDir == true || row.before?.size == file.evidence?.size else {
                    throw DriveError.invalidInput("保留区回执与互补清单不一致，请先核实")
                }
                _ = try engine.confirmAppliedMove(taskId: row.taskId, actionId: key, accountId: account)
                continue
            }
            guard current == nil || current?.state == "not_applied" else {
                throw DriveError.invalidInput("多余文件移动结果尚未核实，已暂停处理")
            }
            // 选版后可能仍有未选文件或新到的字幕。此时目录未腾空，不参与本批搬运。
            if file.evidence?.isDir == true, try await !ops.drive.list(folderId: file.fileId).isEmpty { continue }
            do {
                _ = try await moveSurplusFile(file, key: key, workTitle: workTitle, ops: ops, engine: engine)
            } catch {
                guard ops.wal.find(taskId: ops.taskId, actionId: key)?.state == "applied" else { throw error }
                _ = try engine.confirmAppliedMove(taskId: ops.taskId, actionId: key, accountId: account)
            }
        }
    }

    private static func moveSurplusFile(_ file: SurplusFile, key: String, workTitle: String, ops: ReversibleTransaction,
                                        engine: RetentionZoneEngine) async throws -> RetentionZoneEngine.Record {
        guard let saved = file.evidence, saved.fileId == file.fileId, saved.fileName == file.name, let parent = file.parent,
              saved.parentFileId == nil || saved.parentFileId == parent, saved.isDir || saved.size > 0 else {
            throw DriveError.invalidInput("缺少互补片源的扫描记录，已留在原地")
        }
        let drive = ops.drive
        @Sendable func verified() async throws -> CloudEntry {
            if saved.isDir {
                let entries = try await drive.list(folderId: parent).filter { $0.fileId == saved.fileId || $0.fileName == saved.fileName }
                guard entries.count == 1, let live = entries.first, live.isDir, live.fileId == saved.fileId,
                      live.fileName == saved.fileName, live.fileId != drive.rootId,
                      try await drive.list(folderId: live.fileId).isEmpty else {
                    throw DriveError.invalidInput("归并后的目录非空或身份已变化，已留在原地")
                }
                return live
            }
            let live = try await RetentionFileCheck.locate(drive: drive, parent: parent, id: saved.fileId, name: saved.fileName)
            guard ScanPlanUpdater.sameSource(saved, live, paths: drive.kind.idsArePaths),
                  saved.etag == nil || saved.etag == live.etag,
                  saved.contentHash == nil || (saved.contentHash == live.contentHash && saved.hashAlgorithm == live.hashAlgorithm)
            else { throw DriveError.invalidInput("互补片源已变化，已留在原地，请重新扫描") }
            return live
        }
        let entry = try await verified()
        return try await engine.moveToRetention(ops: ops, drive: drive, taskId: ops.taskId, actionId: key,
            entry: entry, originalParentId: parent, originalPath: file.path ?? parent, workTitle: workTitle,
            confirmedDuplicate: false, surplusEpisode: true, reason: saved.isDir ? "归并后腾空的目录" : "散集互补后多余的文件",
            verifyBeforeMove: { _ = try await verified() })
    }

    static func moveVerifiedCopy(action: PlanAction, workTitle: String, ops: ReversibleTransaction,
                                 remap: IdRemap, prior: [ReversibleWalRecord],
                                 engine: RetentionZoneEngine = .shared) async throws -> RetentionZoneEngine.Record {
        guard action.kind == kindRetentionDuplicate, action.op == "move",
              let saved = action.duplicateEvidence, saved.candidate.fileId == action.fileId,
              saved.candidate.parentFileId == action.parentId, saved.candidate.fileName == action.oldName else {
            throw DriveError.invalidInput("缺少主本与副本的扫描证据，已保留原件，请重新扫描")
        }
        let drive = ops.drive
        let history = prior + ops.wal.rows(taskId: ops.taskId).reversed()
        let evidence = try saved.located(drive: drive, remap: remap, history: history)
        let entry = try await evidence.verifiedCopy(drive: drive)
        guard let parent = evidence.candidate.parentFileId else { throw DriveError.invalidInput("缺少副本原目录") }
        return try await engine.moveToRetention(ops: ops, drive: drive, taskId: ops.taskId, actionId: action.id,
            entry: entry, originalParentId: parent, originalPath: action.folderPath ?? parent, workTitle: workTitle,
            confirmedDuplicate: true, reason: action.note ?? "完全重复文件", customRootId: action.destParentId,
            verifyBeforeMove: { _ = try await evidence.verifiedCopy(drive: drive) })
    }

    private static func retentionAction(meta: PlanAction, accountId: String, primary: CloudEntry,
                                        candidate: CloudEntry, note: String, selected: Bool) -> PlanAction {
        let fid = candidate.fileId
        return PlanAction(
            id: "retention-dup-\(fid)",
            op: "move",
            groupId: meta.groupId,
            fileId: fid,
            parentId: meta.parentId,
            oldName: candidate.fileName,
            newName: candidate.fileName,
            destParentId: nil,
            destRef: nil,
            destLabel: "重复保留区/确定重复",
            kind: kindRetentionDuplicate,
            mediaKind: meta.mediaKind,
            tmdbId: meta.tmdbId,
            season: meta.season,
            episode: meta.episode,
            artworkUrl: nil,
            selected: selected,
            done: false,
            error: nil,
            note: note,
            duplicateEvidence: Evidence(accountId: accountId, primary: primary, candidate: candidate)
        )
    }

    /// 只比较确定的同片、同季集以及正大小、同算法的完整摘要。路径、标题和 ETag 不能证明内容相同。
    struct VideoKey: Hashable {
        let kind: String
        let mediaID: Int
        let season: Int?
        let episode: Int?
        let part: String
        let size: Int64
        let algorithm: String
        let digest: String
    }

    struct Video {
        let key: VideoKey
        let entry: CloudEntry
        let action: PlanAction
    }

    static func verifiedVideos(in plan: ScrapePlan, includingHistory: Bool = false) -> [String: Video] {
        guard let listings = plan.scanListings else { return [:] }
        let groups = Dictionary(plan.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let submitted = includingHistory ? [] : plan.submittedSourceIds
        let actions = PreviewVersions.videoActions(plan.actions).filter {
            (includingHistory || !$0.done) && $0.kind == "file" && $0.op != "unmatched" && $0.parentId != nil
        }
        var result: [String: Video] = [:]
        for (parent, items) in Dictionary(grouping: actions, by: \.parentId) {
            guard let parent, let files = listings[parent] else { continue }
            let entries = Dictionary(grouping: files, by: \.fileId)
            for action in items {
                guard let id = action.fileId, !id.isEmpty, !submitted.contains(id),
                      let group = groups[action.groupId], !group.needsManualMatchReview,
                      let kind = group.kind == "collection" ? action.mediaKind : group.kind, ["tv", "movie"].contains(kind),
                      let media = group.kind == "collection" ? action.tmdbId : group.tmdbId, media > 0,
                      let candidates = entries[id], candidates.count == 1, let file = candidates.first,
                      !file.isDir, file.size > 0, file.parentFileId == nil || file.parentFileId == parent,
                      let hash = ContentDigest.normalize(algorithm: file.hashAlgorithm, hash: file.contentHash) else { continue }
                let season = action.metadataSeason ?? action.season
                let episode = action.metadataEpisode ?? action.episode
                guard kind != "tv" || (season != nil && episode != nil) else { continue }
                let part = kind == "tv" ? VarietyTag.parse(file.fileName)?.label ?? "" : ""
                let key = VideoKey(kind: kind, mediaID: media, season: season, episode: episode, part: part,
                                   size: file.size, algorithm: hash.algorithm, digest: hash.digest)
                let entry = CloudEntry(fileId: id, fileName: file.fileName, isDir: false, size: file.size,
                    parentFileId: parent, etag: file.etag, contentHash: file.contentHash, hashAlgorithm: file.hashAlgorithm)
                result[id] = Video(key: key, entry: entry, action: action)
            }
        }
        return result
    }

    /// 只为本次新增的副本准备可撤销的操作，不修改其他来源。执行时仍需实时核对两端。
    static func checkingCopies(in draft: ScrapePlan, against earlier: [ScrapePlan]) -> ScrapePlan {
        guard !earlier.isEmpty, let settings = draft.policySnapshot?.defaults.applying(draft.taskPolicy),
              settings.autoMoveConfirmedDuplicates, settings.organizeEnabled,
              let binding = draft.scanBinding, !binding.isEmpty else { return draft }
        let current = verifiedVideos(in: draft)
        guard !current.isEmpty else { return draft }
        let needed = Set(current.values.map(\.key))
        var originals: [VideoKey: CloudEntry] = [:]
        var protected = Set<String>()
        for old in earlier where old.id != draft.id && old.provider == draft.provider
            && old.accountId == draft.accountId && old.scanBinding == binding && old.reviewDisposition != "cancelled" {
            let copies = old.actions.compactMap(\.duplicateEvidence)
            let moved = Set(copies.map(\.candidate.fileId))
            protected.formUnion(copies.map(\.primary.fileId))
            for (id, video) in verifiedVideos(in: old) where !moved.contains(id) && needed.contains(video.key) {
                if originals[video.key] == nil { originals[video.key] = video.entry }
            }
        }
        guard !originals.isEmpty else { return draft }
        let existing = Set(draft.actions.compactMap(\.duplicateEvidence).flatMap { [$0.primary.fileId, $0.candidate.fileId] })
        let selected = Set(draft.actions.filter { $0.selected && !$0.done }.map(\.groupId))
        let excluded = Set(draft.groups.filter {
            $0.policyOverride?.renameOnly == true || $0.policyOverride?.organizeEnabled == false
        }.map(\.id))
        var additions: [PlanAction] = []
        for (id, copy) in current.sorted(by: { $0.key < $1.key }) {
            guard !existing.contains(id), !protected.contains(id), !excluded.contains(copy.action.groupId),
                  copy.action.archiveVideoId == nil, copy.action.blocked == nil,
                  let primary = originals[copy.key], primary.fileId != id,
                  ContentDigest.isSameContent(primary, copy.entry) else { continue }
            additions.append(retentionAction(meta: copy.action, accountId: draft.accountId, primary: primary,
                candidate: copy.entry, note: "另一目录已有相同视频，执行时复核后移入重复保留区",
                selected: selected.contains(copy.action.groupId)))
        }
        guard !additions.isEmpty else { return draft }
        let ids = Set(additions.compactMap(\.fileId))
        let affected = Set(additions.map(\.groupId))
        let mixed = Set(draft.actions.filter { $0.kind == "file" && !ids.contains($0.fileId ?? "") }.map(\.groupId))
        var result = draft
        for i in result.actions.indices {
            let action = result.actions[i]
            guard affected.contains(action.groupId), !action.done, action.kind != kindRetentionDuplicate,
                  action.kind != AdaptiveDirectoryPlanner.kindCategoryMkdir,
                  !mixed.contains(action.groupId) || ids.contains(action.fileId ?? "") else { continue }
            result.actions[i].enabled = false
            result.actions[i].selected = false
            result.actions[i].note = "完全重复副本，改为移入重复保留区"
        }
        result.actions = PlanSelection.selectingReferencedCategories(in: result.actions + additions)
        let byGroup = Dictionary(grouping: additions, by: \.groupId)
        for i in result.groups.indices {
            if let moves = byGroup[result.groups[i].id] {
                result.groups[i].actionIds += moves.map(\.id)
            }
        }
        result.flags.append("重复文件：其他目录已有 \(ids.count) 个相同视频，执行时将复核副本")
        return result
    }

    public static func apply(plan: ScrapePlan, policies: DefaultPolicies, drive: any CloudDrive) async -> ScrapePlan {
        let baseActions = plan.actions.filter { $0.kind != kindRetentionDuplicate }
        let baseFlags = plan.flags.filter { !$0.hasPrefix("重复文件：") }
        var stripped = plan
        stripped.actions = baseActions
        stripped.flags = baseFlags
        for i in stripped.groups.indices {
            let gid = stripped.groups[i].id
            stripped.groups[i].actionIds = baseActions.filter { $0.groupId == gid }.map(\.id)
        }
        guard policies.autoMoveConfirmedDuplicates, policies.organizeEnabled else {
            return stripped
        }

        let groupById = Dictionary(stripped.groups.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let videoActions = baseActions.filter { a in
            a.kind == "file" && !a.done && a.fileId != nil && a.parentId != nil && a.archiveVideoId == nil
                && ["rename", "move", "skip"].contains(a.op)
                && (groupById[a.groupId].map { ["movie", "tv"].contains($0.kind) && $0.tmdbId != nil } ?? false)
        }
        guard videoActions.count >= 2 else { return stripped }

        // 每个父目录拉一次实时列表获取精确大小与哈希
        var dirCache: [String: [String: CloudEntry]] = [:]
        let parentIds = Array(Set(videoActions.compactMap(\.parentId)))
        for pid in parentIds {
            if let list = try? await drive.list(folderId: pid) {
                dirCache[pid] = Dictionary(grouping: list, by: \.fileId).compactMapValues { entries in
                    guard entries.count == 1, let file = entries.first, !file.isDir,
                          file.parentFileId == nil || file.parentFileId == pid else { return nil }
                    return CloudEntry(fileId: file.fileId, fileName: file.fileName, isDir: false, size: file.size,
                                      parentFileId: pid, etag: file.etag, contentHash: file.contentHash, hashAlgorithm: file.hashAlgorithm)
                }
            } else {
                dirCache[pid] = [:]
            }
        }

        let byFileId = Dictionary(grouping: videoActions) { $0.fileId ?? "" }
        var actionMetaByFileId: [String: PlanAction] = [:]
        var candidates: [DuplicateDetector.Candidate] = []

        for (fid, acts) in byFileId where !fid.isEmpty {
            guard let primaryAct = acts.first(where: { $0.op == "rename" }) ?? acts.first,
                  let g = groupById[primaryAct.groupId],
                  let pid = primaryAct.parentId,
                  let entry = dirCache[pid]?[fid] else { continue }
            let moveAct = acts.first(where: { $0.op == "move" })
            actionMetaByFileId[fid] = primaryAct

            candidates.append(DuplicateDetector.Candidate(
                accountId: stripped.accountId,
                entry: entry,
                sourcePath: g.folderName,
                workKey: "\(g.kind)-\(g.tmdbId ?? 0)",
                workTitle: g.title.isEmpty ? g.folderName : g.title,
                season: primaryAct.season ?? moveAct?.season,
                episode: primaryAct.episode ?? moveAct?.episode,
                versionLabel: PreviewVersions.extractedLabel(primaryAct, folder: g.folderName),
                targetDir: moveAct?.destParentId ?? moveAct?.destRef ?? pid,
                targetName: primaryAct.newName.isEmpty ? entry.fileName : primaryAct.newName
            ))
        }

        let dupGroups = DuplicateDetector.analyze(candidates: candidates)
        guard !dupGroups.isEmpty else { return stripped }

        var redundantFileIds: Set<String> = []
        var retentionActions: [PlanAction] = []
        var newFlags = baseFlags

        for dg in dupGroups {
            switch dg.kind {
            case .confirmedDuplicate:
                guard let primary = dg.items.first(where: { $0.entry.fileId == dg.primaryFileId }) else { continue }
                var resolved = dg
                resolved.resolution = .moveToRetention
                let targets = resolved.retentionTargets()
                for cand in targets {
                    let fid = cand.entry.fileId
                    guard let meta = actionMetaByFileId[fid], meta.parentId != nil else { continue }
                    redundantFileIds.insert(fid)
                    retentionActions.append(retentionAction(meta: meta, accountId: stripped.accountId,
                        primary: primary.entry, candidate: cand.entry, note: dg.evidence, selected: true))
                }
                if !targets.isEmpty {
                    newFlags.append("重复文件：「\(dg.workTitle)」检测到 \(targets.count) 个完全重复副本（\(dg.evidence)），将移入重复保留区，主本保留不动")
                }
            case .suspectedDuplicate:
                newFlags.append("重复文件：「\(dg.workTitle)」存在 \(dg.items.count) 个疑似重复文件（\(dg.evidence)），缺少完整哈希校验，已保留原位")
            case .nameConflict:
                newFlags.append("重复文件：「\(dg.workTitle)」存在目标名冲突但内容不同（\(dg.targetName)），已保留原位防止覆盖")
            default:
                break
            }
        }

        let adjustedBase = baseActions.map { a -> PlanAction in
            if let fid = a.fileId, redundantFileIds.contains(fid), ["rename", "move"].contains(a.op) {
                var c = a
                c.enabled = false
                c.selected = false
                c.note = "完全重复副本，改为移入重复保留区"
                return c
            }
            return a
        }
        let finalActions = adjustedBase + retentionActions
        var seenFlags: Set<String> = []
        stripped.actions = finalActions
        stripped.flags = newFlags.filter { seenFlags.insert($0).inserted }
        for i in stripped.groups.indices {
            let gid = stripped.groups[i].id
            stripped.groups[i].actionIds = finalActions.filter { $0.groupId == gid }.map(\.id)
        }
        return stripped
    }
}
