import Foundation

/// 1:1 逐行复刻自 Android `PlanSelection.kt`（153 行）：
/// - 只有可执行的操作（rename / mkdir / move / artwork / delete）可以勾选；
/// - 勾选「移动」自动勾上它依赖的「新建文件夹」；取消「新建文件夹」同时取消依赖它的「移动」与「素材」；
/// - 勾选「删除多余文件夹」自动勾上清空该目录所必需的「移动」及其依赖的「新建文件夹」；
/// - 共享分类目录 mkdir（groupId 为空）随已勾选移动自动联动。
public enum PlanSelection {
    public static let execOps: Set<String> = ["rename", "mkdir", "move", "artwork", "delete"]

    public enum Tri: String, Sendable {
        case all, some, none, empty
    }

    public static func configurable(_ a: PlanAction) -> Bool {
        execOps.contains(a.op) && !a.done && a.blocked == nil
    }

    public static func executable(_ a: PlanAction) -> Bool {
        configurable(a) && a.enabled
    }

    /// 策略禁用项在重新勾选卡片时保持禁用（1:1 对标 Android `PlanSelection.setEnabled`）。
    public static func setEnabled(plan: ScrapePlan, ids: [String], enabled: Bool) -> ScrapePlan {
        var scratch = plan
        scratch.actions = plan.actions.map { act in
            var c = act
            c.enabled = true
            c.selected = !enabled
            return c
        }
        let expanded = set(plan: scratch, ids: ids, on: enabled)
        // Category selection follows references. It must not disable the directory itself.
        let requested = Set(ids)
        let affected = Set(expanded.actions.filter {
            $0.selected == enabled && configurable($0)
                && ($0.kind != AdaptiveDirectoryPlanner.kindCategoryMkdir || requested.contains($0.id))
        }.map(\.id))
        var out = plan
        out.actions = plan.actions.map { act in
            guard affected.contains(act.id) else { return act }
            var c = act
            c.enabled = enabled
            c.selected = enabled
            return c
        }
        out.actions = selectingReferencedCategories(in: out.actions)
        return out
    }

    /// 删除多余文件夹前必须先完成的移动（把视频/字幕从这个文件夹移走）。
    public static func deleteNeeds(_ del: PlanAction, all: [PlanAction]) -> [PlanAction] {
        guard del.op == "delete", del.kind != DuplicateRetentionPlanner.reviewedDelete, let delFileId = del.fileId else { return [] }
        let delPrefix = "/" + delFileId.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
        return all.filter { m in
            guard m.op == "move", m.kind != "cleanup" else { return false }
            var parent = m.parentId
            var seen: Set<String> = []
            while let p = parent, seen.insert(p).inserted {
                if p == delFileId || (delFileId.hasPrefix("/") && p.hasPrefix(delPrefix)) {
                    return true
                }
                parent = all.first(where: { $0.fileId == p && ($0.kind == "folder" || $0.op == "delete") })?.parentId
            }
            return false
        }
    }

    /// 明确的建目录引用允许跨作品共享。仅有目录名的旧计划必须在本作品、本父目录中唯一匹配。
    public static func dependencyOf(_ move: PlanAction, all: [PlanAction]) -> PlanAction? {
        if let ref = move.sourceDirectoryRef {
            guard move.op == "move", move.fileId == nil, let parent = move.parentId, !ref.isEmpty else { return nil }
            let matches = all.filter { $0.id == ref }
            guard matches.count == 1, let source = matches.first, source.op == "mkdir", source.kind == "folder",
                  source.groupId == move.groupId, source.season == move.season, source.newName == move.newName,
                  source.parentId == parent, source.destParentId == nil || source.destParentId == parent,
                  source.destRef == nil, parent != move.destParentId else { return nil }
            if move.season != nil {
                guard move.kind == "folder", move.destRef == nil, move.destParentId != nil else { return nil }
            } else {
                guard move.mediaKind == source.mediaKind, move.tmdbId == source.tmdbId,
                      (move.kind == "folder" && move.mediaKind == "movie" && move.destRef != nil) ||
                      (move.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && move.mediaKind == "collection")
                else { return nil }
            }
            return source
        }
        if let ref = move.destRef {
            guard !ref.isEmpty else { return nil }
            let matches = all.filter { $0.id == ref }
            return matches.count == 1 && matches[0].op == "mkdir" ? matches[0] : nil
        }
        guard move.op == "move", !move.isRetentionMove,
              move.destParentId == nil, !move.groupId.isEmpty, let parent = move.parentId,
              let label = move.destLabel, !label.isEmpty else {
            return nil
        }
        let matches = all.filter {
            $0.op == "mkdir" && $0.groupId == move.groupId && $0.destRef == nil &&
            ($0.destParentId ?? $0.parentId) == parent &&
            $0.newName.caseInsensitiveCompare(label) == .orderedSame
        }
        guard matches.count == 1, let target = matches.first, target.newName == label,
              !target.id.isEmpty, all.filter({ $0.id == target.id }).count == 1 else { return nil }
        return target
    }

    // 新建的单片目录和合集目录均可再被移动，来源与目标各自有独立的建目录回执。
    static func dependencies(_ action: PlanAction, all: [PlanAction]) -> [PlanAction] {
        guard let first = dependencyOf(action, all: all) else { return [] }
        guard action.sourceDirectoryRef != nil, let ref = action.destRef else { return [first] }
        let matches = all.filter { $0.id == ref }
        guard matches.count == 1, let dest = matches.first, dest.op == "mkdir", dest.id != first.id,
              action.destParentId == nil else { return [] }
        if action.mediaKind == "collection" {
            guard dest.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir, dest.newName == "电影",
                  dest.archiveTargetAccountId == action.archiveTargetAccountId else { return [] }
        } else {
            guard dest.mediaKind == "collection", dest.kind == "folder", dest.newName == action.destLabel else { return [] }
        }
        return [first, dest]
    }

    /// 不动点依赖传播勾选/取消勾选（1:1 复刻 Android `PlanSelection.set`）。
    public static func set(plan: ScrapePlan, ids: [String], on: Bool) -> ScrapePlan {
        var target = Set(ids)
        let byId = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let linked = Dictionary(grouping: plan.actions.filter { $0.archiveVideoId != nil }, by: { $0.archiveVideoId! })
        var prevSize = -1
        while target.count != prevSize {
            prevSize = target.count
            // 补集时不允许把字幕或 NFO 留在已取消的视频目标下。
            for id in Array(target) {
                guard let action = byId[id], let video = action.archiveVideoId,
                      let related = linked[video] else { continue }
                if action.kind == "file" && action.op == "move" {
                    target.formUnion(related.filter { !on || $0.op != "artwork" }.map(\.id))
                } else if on && (action.op == "move" || action.op == "artwork") {
                    target.formUnion(related.filter { $0.kind == "file" && $0.op == "move" }.map(\.id))
                }
            }
            if on {
                for id in Array(target) {
                    guard let a = byId[id] else { continue }
                    for dep in dependencies(a, all: plan.actions) {
                        target.insert(dep.id)
                    }
                    for m in deleteNeeds(a, all: plan.actions) {
                        target.insert(m.id)
                        for dep in dependencies(m, all: plan.actions) {
                            target.insert(dep.id)
                        }
                    }
                }
            } else {
                let mkdirIds = Set(target.compactMap { byId[$0] }.filter { $0.op == "mkdir" }.map(\.id))
                if !mkdirIds.isEmpty {
                    for m in plan.actions where m.op == "move" || m.op == "mkdir" {
                        if dependencies(m, all: plan.actions).contains(where: { mkdirIds.contains($0.id) }) {
                            target.insert(m.id)
                        }
                    }
                    for a in plan.actions where a.op == "artwork" && a.destRef != nil {
                        if let ref = a.destRef, mkdirIds.contains(ref) {
                            target.insert(a.id)
                        }
                    }
                }
                let moveIds = Set(target.compactMap { byId[$0] }.filter { $0.op == "move" }.map(\.id))
                if !moveIds.isEmpty {
                    for d in plan.actions where d.op == "delete" {
                        if deleteNeeds(d, all: plan.actions).contains(where: { moveIds.contains($0.id) }) {
                            target.insert(d.id)
                        }
                    }
                }
            }
        }

        let updated = plan.actions.map { act -> PlanAction in
            guard target.contains(act.id) && executable(act) else { return act }
            var c = act
            c.selected = on
            return c
        }

        var out = plan
        out.actions = selectingReferencedCategories(in: updated)
        return out
    }

    /// 单季移动依赖作品目录，作品目录再依赖分类。仅从实际使用目录的操作向上展开。
    fileprivate static func directoryRefs(from consumers: [PlanAction], in actions: [PlanAction]) -> Set<String> {
        let parents = Dictionary(actions.compactMap { action -> (String, String)? in
            guard action.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir, let ref = action.destRef else { return nil }
            return (action.id, ref)
        }, uniquingKeysWith: { first, _ in first })
        var refs = Set(consumers.compactMap(\.destRef))
        var pending = Array(refs)
        while let id = pending.popLast() {
            if let parent = parents[id], refs.insert(parent).inserted { pending.append(parent) }
        }
        return refs
    }

    static func selectingReferencedCategories(in actions: [PlanAction], reserved: Set<String> = []) -> [PlanAction] {
        guard actions.contains(where: { $0.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir }) else { return actions }
        let activeRefs = directoryRefs(from: actions.filter {
            $0.selected && ($0.op == "move" || $0.op == "mkdir") &&
                ($0.kind != AdaptiveDirectoryPlanner.kindCategoryMkdir || reserved.contains($0.id))
        }, in: actions)
        return actions.map { action in
            guard action.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir && executable(action)
                && !reserved.contains(action.id) else { return action }
            var copy = action
            copy.selected = activeRefs.contains(action.id)
            return copy
        }
    }

    public static func setAll(plan: ScrapePlan, on: Bool, filter: (PlanAction) -> Bool = { _ in true }) -> ScrapePlan {
        let ids = plan.actions.filter { executable($0) && filter($0) }.map(\.id)
        return set(plan: plan, ids: ids, on: on)
    }

    public static func groupIds(plan: ScrapePlan, groupId: String) -> [String] {
        plan.actions.filter {
            $0.groupId == groupId && $0.kind != "cleanup" && $0.op != "delete" && executable($0)
        }.map(\.id)
    }

    public static func groupState(plan: ScrapePlan, groupId: String) -> Tri {
        let ids = Set(groupIds(plan: plan, groupId: groupId))
        let acts = plan.actions.filter { ids.contains($0.id) }
        if acts.isEmpty { return .empty }
        let n = acts.filter(\.selected).count
        if n == 0 { return .none }
        return n == acts.count ? .all : .some
    }

    /// 要执行的 ID（按计划顺序，已补齐依赖）。
    public static func selectedIds(plan: ScrapePlan) -> [String] {
        var sel = Set(plan.actions.filter { executable($0) && $0.selected }.map(\.id))
        var prevCount = -1
        while sel.count != prevCount {
            prevCount = sel.count
            for a in plan.actions where sel.contains(a.id) {
                for dep in dependencies(a, all: plan.actions) where executable(dep) {
                    sel.insert(dep.id)
                }
                for m in deleteNeeds(a, all: plan.actions) where executable(m) {
                    sel.insert(m.id)
                    for dep in dependencies(m, all: plan.actions) where executable(dep) {
                        sel.insert(dep.id)
                    }
                }
            }
        }
        return plan.actions.filter { sel.contains($0.id) }.map(\.id)
    }

    public static func summary(plan: ScrapePlan, ids: [String]) -> String {
        let set = Set(ids)
        let acts = plan.actions.filter { set.contains($0.id) }
        let renameCount = acts.filter { $0.op == "rename" }.count
        let mkdirCount = acts.filter { $0.op == "mkdir" && $0.kind != "cleanup" }.count
        let moveCount = acts.filter { $0.op == "move" && $0.kind != "cleanup" }.count
        let artworkCount = acts.filter { $0.op == "artwork" }.count
        let cleanupCount = acts.filter { $0.kind == "cleanup" && $0.op == "move" }.count
        let deleteCount = acts.filter { $0.op == "delete" }.count
        let parts: [(String, Int)] = [
            ("命名", renameCount),
            ("新建", mkdirCount),
            ("移动", moveCount),
            ("海报", artworkCount),
            ("清理", cleanupCount),
            ("删除", deleteCount),
        ].filter { $0.1 > 0 }
        return parts.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }
}

extension ScrapePlan {
    var renameOnlyGroupIds: Set<String> {
        Set(groups.filter { $0.policyOverride?.renameOnly == true }.map(\.id))
    }

    func restoringRenameOnlySelections() -> Self {
        guard let saved = renameOnlySelections else { return self }
        let reserved = Set(submittedActionIds ?? [])
        var copy = self
        for index in copy.actions.indices {
            let action = copy.actions[index]
            guard !action.done, !reserved.contains(action.id), let selection = saved[action.id] else { continue }
            copy.actions[index].enabled = selection.enabled
            copy.actions[index].selected = selection.selected
        }
        copy.renameOnlySelections = nil
        return copy
    }

    /// Keep the inactive inventory locally so leaving the mode can restore the original choices.
    func applyingRenameOnly() -> Self {
        var copy = restoringRenameOnlySelections()
        let groups = copy.renameOnlyGroupIds
        guard !groups.isEmpty else { return copy }
        let reserved = Set(submittedActionIds ?? [])
        let restricted = copy.actions.filter {
            groups.contains($0.groupId) && !$0.done && !reserved.contains($0.id)
                && ExecutionEngine.execOps.contains($0.op) && $0.op != "rename"
        }
        let disabled = Set(restricted.map(\.id))
        let affectedCategories = PlanSelection.directoryRefs(from: restricted, in: copy.actions)
        let remaining = copy.actions.filter {
            !$0.done && $0.enabled && $0.blocked == nil && !disabled.contains($0.id)
                && ($0.kind != AdaptiveDirectoryPlanner.kindCategoryMkdir || reserved.contains($0.id))
        }
        let remainingRefs = PlanSelection.directoryRefs(from: remaining, in: copy.actions)
        let selectedRefs = PlanSelection.directoryRefs(from: remaining.filter(\.selected), in: copy.actions)

        var saved: [String: UnsubmittedActionSelection] = [:]
        for index in copy.actions.indices {
            let action = copy.actions[index]
            let isCategory = action.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir
                && affectedCategories.contains(action.id) && !action.done && !reserved.contains(action.id)
            guard isCategory || disabled.contains(action.id) else { continue }
            saved[action.id] = .init(enabled: action.enabled, selected: action.selected)
            if disabled.contains(action.id) || !remainingRefs.contains(action.id) {
                copy.actions[index].enabled = false
                copy.actions[index].selected = false
            } else {
                copy.actions[index].selected = action.enabled && selectedRefs.contains(action.id)
            }
        }
        copy.renameOnlySelections = saved.isEmpty ? nil : saved
        return copy
    }

    func selectionBeforeRenameOnly(for action: PlanAction) -> UnsubmittedActionSelection {
        renameOnlySelections?[action.id] ?? .init(enabled: action.enabled, selected: action.selected)
    }
}

/// A folder rename also changes every path below it. Require a complete inventory
/// from the scan and explicit coverage by the actual submitted rename actions.
enum RenameOnlyScope {
    struct Folder: Sendable {
        let label: String
        let listings: [String: [CloudEntry]]

        func verify(drive: any CloudDrive, resolveId: @Sendable (String) -> String) async throws {
            for (id, scanned) in listings.sorted(by: { $0.key < $1.key }) {
                try Task.checkCancellation()
                let current = try await drive.list(folderId: resolveId(id))
                let expected = Set(scanned.map { Entry(id: resolveId($0.fileId), isDirectory: $0.isDir) })
                let observed = Set(current.map { Entry(id: $0.fileId, isDirectory: $0.isDir) })
                guard current.count == expected.count, observed == expected else {
                    throw DriveError.invalidInput("目录「\(label)」的内容已变化。请重新扫描，或取消该目录改名。")
                }
            }
        }

        private struct Entry: Hashable {
            let id: String
            let isDirectory: Bool
        }
    }

    static func validate(plan: ScrapePlan, actions: [PlanAction], groupIds: Set<String>? = nil,
                         alreadyApprovedRenames: [PlanAction] = []) throws -> [String: Folder] {
        let restricted = groupIds ?? plan.renameOnlyGroupIds
        guard !restricted.isEmpty else { return [:] }
        if let invalid = actions.first(where: {
            restricted.contains($0.groupId) && ($0.op != "rename" || $0.destRef != nil)
        }) {
            throw DriveError.invalidInput("「仅重命名」仍依赖非改名操作「\(invalid.newName)」。请取消相关操作后重新确认。")
        }

        let inventory = plan.scanListings ?? [:]
        let folderRenames = actions.filter { action in
            action.op == "rename" && (action.kind == "folder" || action.kind == "disc_folder"
                || action.fileId.map { inventory[$0] != nil } == true)
        }
        let otherWrites = actions.filter {
            !restricted.contains($0.groupId) && $0.op != "rename" && ExecutionEngine.execOps.contains($0.op)
        }
        guard !folderRenames.isEmpty || !otherWrites.isEmpty else { return [:] }

        var parents = plan.scanParents ?? [:]
        for (parent, entries) in inventory {
            for entry in entries where parents[entry.fileId] == nil { parents[entry.fileId] = parent }
        }
        for root in plan.roots where parents[root.folderId] == nil {
            parents[root.folderId] = root.parentId
        }
        var locations: [String: Set<String>] = [:]
        for group in plan.groups {
            if let folderId = group.folderId { locations[group.id, default: []].insert(folderId) }
        }
        for action in plan.actions where !action.groupId.isEmpty {
            if let fileId = action.fileId, let parentId = action.parentId, parents[fileId] == nil {
                parents[fileId] = parentId
            }
            locations[action.groupId, default: []].formUnion([action.fileId, action.parentId, action.destParentId].compactMap { $0 })
        }
        let paths = ProviderKind.ofOrNull(plan.provider)?.idsArePaths == true
        let titles = Dictionary(plan.groups.map { ($0.id, $0.title.isEmpty ? $0.folderName : $0.title) },
                                uniquingKeysWith: { first, _ in first })
        let protectedFolders = Set(plan.groups.filter { restricted.contains($0.id) }.compactMap(\.folderId))
        let protectedFiles = Set(plan.actions.filter { restricted.contains($0.groupId) }.compactMap(\.fileId))
        func isInProtectedWork(_ id: String) -> Bool {
            protectedFiles.contains(id) || protectedFolders.contains {
                ScanPlanUpdater.contains(id, root: $0, parents: parents, paths: paths)
            }
        }
        for action in otherWrites {
            let touchesProtectedSource = action.fileId.map { fileId in
                isInProtectedWork(fileId) || protectedFolders.contains {
                    ScanPlanUpdater.contains($0, root: fileId, parents: parents, paths: paths)
                } || protectedFiles.contains {
                    ScanPlanUpdater.contains($0, root: fileId, parents: parents, paths: paths)
                }
            } ?? false
            let touchesProtectedDestination = [action.destParentId, action.parentId].compactMap { $0 }.contains(where: isInProtectedWork)
            if touchesProtectedSource || touchesProtectedDestination {
                let name = action.newName.isEmpty ? action.oldName : action.newName
                throw DriveError.invalidInput("「\(name)」会改动设为「仅重命名」的作品目录。请取消该操作或对应作品后重新确认。")
            }
        }
        let covered = Dictionary(grouping: (actions + alreadyApprovedRenames).filter { $0.op == "rename" && $0.destRef == nil },
                                 by: \.groupId).mapValues { Set($0.compactMap(\.fileId)) }

        var proofs: [String: Folder] = [:]
        for action in folderRenames {
            let label = action.oldName.isEmpty ? action.newName : action.oldName
            let unknown = DriveError.invalidInput("无法核实目录「\(label)」的完整范围。请重新扫描，或取消该目录改名。")
            guard let folder = action.fileId else { throw unknown }
            let affected = Set(locations.compactMap { group, ids in
                ids.contains { ScanPlanUpdater.contains($0, root: folder, parents: parents, paths: paths) } ? group : nil
            })
            guard restricted.contains(action.groupId) || !affected.isDisjoint(with: restricted) else {
                // An opaque ID without a scanned subtree cannot rule out an overlap.
                if !paths && inventory[folder] == nil { throw unknown }
                continue
            }
            let others = affected.subtracting([action.groupId])
            if !others.isEmpty {
                let names = others.compactMap { titles[$0] }.sorted().prefix(3).joined(separator: "、")
                let works = names.isEmpty ? "其他作品" : names
                throw DriveError.invalidInput("改名目录「\(label)」会同时影响「\(works)」。请取消该目录改名，再确认剩余操作。")
            }

            var pending = [folder]
            var visited: Set<String> = [folder]
            var scoped: [String: [CloudEntry]] = [:]
            while let id = pending.popLast() {
                guard let entries = inventory[id] else { throw unknown }
                scoped[id] = entries
                var uncovered: [String] = []
                for entry in entries {
                    guard visited.insert(entry.fileId).inserted,
                          parents[entry.fileId] == nil || parents[entry.fileId] == id else { throw unknown }
                    if entry.isDir {
                        pending.append(entry.fileId)
                    } else if covered[action.groupId]?.contains(entry.fileId) != true {
                        uncovered.append(entry.fileName)
                    }
                }
                if !uncovered.isEmpty {
                    let names = uncovered.sorted().prefix(3).joined(separator: "、")
                    throw DriveError.invalidInput("改名目录「\(label)」会影响未纳入执行的文件「\(names)」。请勾选对应改名项，或取消该目录改名。")
                }
            }
            proofs[action.id] = Folder(label: label, listings: scoped)
        }
        return proofs
    }
}
