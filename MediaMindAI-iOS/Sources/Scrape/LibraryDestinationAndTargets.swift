import Foundation
import Observation

/// 1:1 逐行复刻自 Android `LibraryDestination.kt`（24 行）：为单部影视分组指定独立目标输出目录（不触碰远端云盘）。
public enum LibraryDestination {
    public static let kind = "library_folder_move"

    struct PreviewDestination: Identifiable, Equatable {
        let path: String
        var selected: Bool
        var id: String { path }
    }

    /// 作品目录已在上方目录树显示，详情页只展示其父目录。保留原始路径供执行和核实。
    static func detailArchiveParent(_ path: String, tv: Bool) -> String {
        let parent = DrivePaths.parentOf(path)
        if tv && ScannerTreeEngine.seasonOfDir(DrivePaths.nameOf(path)) != nil {
            return DrivePaths.parentOf(parent)
        }
        return parent
    }

    struct CardPreview {
        let paths: [String]
        let status: String?
    }

    static func cardPreview(for group: PlanGroup, actions: [PlanAction], plan: ScrapePlan,
                            showManagedArchive: Bool, currentArchiveConfigured: Bool) -> CardPreview {
        guard group.kind != "unmatched", group.policyOverride?.renameOnly != true else {
            return CardPreview(paths: [], status: nil)
        }
        let destinations = verifiedPreviewDestinations(for: group, actions: actions, accountId: plan.accountId,
                                                       showManagedArchive: showManagedArchive)
        let selected = destinations.filter(\.selected).map(\.path)
        if !selected.isEmpty {
            let status: String?
            if showManagedArchive, case .skipped(let reason) = group.archiveScanStatus { status = reason }
            else { status = nil }
            return CardPreview(paths: selected, status: status)
        }
        guard showManagedArchive else { return CardPreview(paths: [], status: nil) }
        if let existing = existingArchivePath(for: group, actions: actions, plan: plan) {
            return CardPreview(paths: [existing], status: nil)
        }

        let status: String?
        if !destinations.isEmpty {
            status = "归档未勾选"
        } else if plan.hasConfiguredArchiveTarget {
            if case .skipped(let reason) = group.archiveScanStatus {
                status = reason
            } else {
                status = "本次未安排归档"
            }
        } else if currentArchiveConfigured && plan.taskPolicy?.adaptiveDirectory != false
                    && plan.policySnapshot?.defaults.applying(plan.taskPolicy).organizeEnabled != false {
            status = "归档目录待重扫"
        } else {
            status = nil
        }
        return CardPreview(paths: [], status: status)
    }

    static func cardSummaryPath(_ paths: [String]) -> String? {
        guard let first = paths.first else { return nil }
        guard paths.count > 1 else { return first }
        var shared = DrivePaths.parentOf(first).split(separator: "/")
        for path in paths.dropFirst() {
            let parent = DrivePaths.parentOf(path).split(separator: "/")
            shared = zip(shared, parent).prefix { $0.0 == $0.1 }.map(\.0)
            if shared.isEmpty { return first }
        }
        return shared.isEmpty ? first : "/" + shared.joined(separator: "/")
    }

    struct FilmArchivePreview {
        var destinations: [PreviewDestination] = []
        var issues: [String] = []
    }

    struct CollectionArchivePreview {
        var byMovie: [Int: FilmArchivePreview] = [:]
        var unassignedDestinations: [PreviewDestination] = []
        var wholeCollectionPaths = Set<String>()
        var unassignedIssues: [String] = []
        var incrementalChanges = (additions: 0, skipped: 0)
        var requiresGroupConfirmation = false
        var hasUnverifiedTargets = false
        var pendingPaths = Set<String>()

        var needsReview: Bool { requiresGroupConfirmation || hasUnverifiedTargets || !pendingPaths.isEmpty }

        var hasDestinations: Bool {
            !unassignedDestinations.isEmpty || byMovie.values.contains { !$0.destinations.isEmpty }
        }

        var showsUnselected: Bool {
            hasDestinations && !needsReview && !unassignedDestinations.contains(where: \.selected)
                && !byMovie.values.contains { $0.destinations.contains(where: \.selected) }
        }

        var plannedMovieCount: Int {
            guard !requiresGroupConfirmation else { return 0 }
            return byMovie.values.lazy.filter { $0.destinations.contains(where: \.selected) }.count
        }
    }

    private enum ArchivePreviewOwner: Equatable {
        case movie(Int)
        case unassigned
    }

    static func collectionArchivePreview(for group: PlanGroup, actions: [PlanAction], accountId: String?,
                                         showManagedArchive: Bool, movieIDs: Set<Int>) -> CollectionArchivePreview? {
        guard group.kind == "collection", group.policyOverride?.renameOnly != true else { return nil }
        let verifiedAccount = accountId?.isEmpty == false ? accountId : nil
        let groupActions = actions.filter { $0.groupId == group.id }
        func lacksIncrementalBinding(_ action: PlanAction) -> Bool {
            action.op == "move" && action.kind == "file" && action.archiveVideoId != nil
                && (verifiedAccount == nil || action.archiveTargetAccountId != verifiedAccount)
        }
        let verified = verifiedArchiveActions(groupActions, accountId: verifiedAccount, showManagedArchive: showManagedArchive)
        // Clearing the managed target also hides legacy incremental moves that predate account binding.
        let scoped = showManagedArchive ? verified : verified.filter { !lacksIncrementalBinding($0) }
        func movieID(for action: PlanAction) -> Int? {
            // Manual moves are created for the entire group; legacy records can retain an old source ID.
            if action.op == "move" {
                guard action.kind != kind, let source = action.fileId, !source.isEmpty,
                      !lacksIncrementalBinding(action) else { return nil }
                // 跨目录合卡会沿用第一部的目录 ID。只在目录标记和直属片源都能证实时归给该部。
                if source == group.folderId {
                    guard action.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove,
                          let tag = MediaParser.tmdbHint(action.oldName), tag.kind != "tv",
                          tag.id == action.tmdbId, group.tmdbId == tag.id, group.collectionId != nil,
                          groupActions.contains(where: {
                              $0.kind == "file" && $0.mediaKind == "movie" && $0.parentId == source
                                  && $0.tmdbId == tag.id && ($0.op == "skip" || $0.op == "rename")
                          }) else { return nil }
                }
            }
            guard action.mediaKind == "movie", let id = action.tmdbId, id > 0, movieIDs.contains(id) else { return nil }
            return id
        }

        var result = CollectionArchivePreview()
        result.requiresGroupConfirmation = ManualConfirmation.isPendingConfirmation(group, actions: groupActions)
        result.hasUnverifiedTargets = showManagedArchive && groupActions.contains {
            !$0.done && (lacksIncrementalBinding($0) || (AdaptiveDirectoryPlanner.isManagedArchiveAction($0)
                && (verifiedAccount == nil || $0.archiveTargetAccountId != verifiedAccount)))
        }
        var owners: [String: ArchivePreviewOwner] = [:]
        let directories = Set(scoped.lazy.filter { $0.op == "mkdir" && $0.mediaKind == "collection" && $0.enabled }.map(\.id))
        let destinations = previewDestinations(for: group, actions: scoped) { path, action in
            if action.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove, action.mediaKind == "collection",
               let directory = action.sourceDirectoryRef, directories.contains(directory) {
                result.wholeCollectionPaths.insert(path)
            }
            if lacksIncrementalBinding(action) { result.pendingPaths.insert(path) }
            let owner = movieID(for: action).map(ArchivePreviewOwner.movie) ?? .unassigned
            // Identical paths with competing or unproven origins stay in the collection overview.
            owners[path] = owners[path].map { $0 == owner ? owner : .unassigned } ?? owner
        }

        for destination in destinations {
            if case .movie(let id)? = owners[destination.path] {
                result.byMovie[id, default: FilmArchivePreview()].destinations.append(destination)
            } else {
                result.unassignedDestinations.append(destination)
            }
        }
        for action in scoped where !action.done {
            let incremental = action.kind == "file" && action.archiveVideoId != nil && (action.op == "move" || action.op == "skip")
            if showManagedArchive && incremental {
                if action.op == "move", action.selected, PlanSelection.executable(action),
                   let source = action.fileId, !source.isEmpty, source != group.folderId,
                   !result.requiresGroupConfirmation, !lacksIncrementalBinding(action) {
                    result.incrementalChanges.additions += 1
                }
                if action.op == "skip", action.blocked != nil { result.incrementalChanges.skipped += 1 }
            }
            guard let issue = action.blocked, !issue.isEmpty else { continue }
            let archiveMove = action.op == "move" && (action.kind == kind || action.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove)
            let movieDirectory = action.op == "mkdir" && action.kind == "folder" && action.mediaKind == "movie"
                && action.note?.hasPrefix("自适应目录：") == true
            guard archiveMove || movieDirectory || incremental else { continue }
            if let id = movieID(for: action) {
                if result.byMovie[id]?.issues.contains(issue) != true {
                    result.byMovie[id, default: FilmArchivePreview()].issues.append(issue)
                }
            } else if !result.unassignedIssues.contains(issue) {
                result.unassignedIssues.append(issue)
            }
        }
        return result
    }

    static func existingArchivePath(for group: PlanGroup, actions: [PlanAction], plan: ScrapePlan) -> String? {
        guard let defaults = plan.policySnapshot?.defaults.applying(plan.taskPolicy),
              defaults.hasArchiveTarget(for: plan.accountId) else { return nil }
        if (group.kind == "collection" || (group.kind == "movie" && group.tmdbId == nil)),
           case .alreadyInLibrary(let category) = group.archiveScanStatus {
            return "/" + category.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        guard group.kind == "movie" || group.kind == "tv", let folderId = group.folderId else { return nil }
        let parentPath: String
        if case .alreadyInLibrary(let path) = group.archiveScanStatus {
            parentPath = path
        } else {
            // Older plans can prove placement from scanned directory IDs or actual WebDAV paths.
            guard group.archiveScanStatus == nil, !defaults.adaptiveTargetDirPath.isEmpty else { return nil }
            let sourceName = PreviewSectionGrouping.source(plan: plan, group: group)?.name ?? ""
            let preferred = AdaptiveDirectoryPlanner.categoryDir(for: group, sourceName: sourceName)
            let categories = group.kind == "tv" && preferred != "剧集" ? [preferred, "剧集"] : [preferred]
            let rootId = defaults.adaptiveTargetDirId
            let category: String?
            if ProviderKind(rawValue: plan.provider)?.idsArePaths == true {
                category = categories.first { DrivePaths.parentOf(folderId) == DrivePaths.join(parent: rootId, name: $0) }
            } else {
                let parentId = plan.scanParents?[folderId]
                    ?? actions.first { $0.fileId == folderId && ($0.parentId?.isEmpty == false) }?.parentId
                let entries = plan.scanListings?[rootId] ?? []
                category = categories.first { name in
                    let matches = entries.filter { $0.fileName.caseInsensitiveCompare(name) == .orderedSame }
                    return matches.count == 1 && matches[0].isDir && matches[0].fileId == parentId
                }
            }
            guard let category else { return nil }
            parentPath = DrivePaths.join(parent: defaults.adaptiveTargetDirPath, name: category)
        }
        let rename = selectedFolderRename(for: group, actions: actions)
        let name = rename?.newName ?? group.folderName
        return name.isEmpty ? nil : DrivePaths.join(parent: parentPath, name: name)
    }

    static func selectedFolderRename(for group: PlanGroup, actions: [PlanAction]) -> PlanAction? {
        guard let folderId = group.folderId else { return nil }
        return actions.first {
            $0.groupId == group.id && $0.op == "rename" && $0.kind == "folder" && $0.selected
                && $0.fileId == folderId && PlanSelection.executable($0)
        }
    }

    static func verifiedPreviewDestinations(for group: PlanGroup, actions: [PlanAction],
                                            accountId: String?, showManagedArchive: Bool = true) -> [PreviewDestination] {
        previewDestinations(for: group, actions: verifiedArchiveActions(actions, accountId: accountId,
                                                                        showManagedArchive: showManagedArchive))
    }

    private static func verifiedArchiveActions(_ actions: [PlanAction], accountId: String?,
                                               showManagedArchive: Bool) -> [PlanAction] {
        actions.filter {
            !AdaptiveDirectoryPlanner.isManagedArchiveAction($0)
                || (showManagedArchive && $0.archiveTargetAccountId != nil && $0.archiveTargetAccountId == accountId)
        }
    }

    static func previewDestinations(for group: PlanGroup, actions: [PlanAction]) -> [PreviewDestination] {
        previewDestinations(for: group, actions: actions, recordOrigin: nil)
    }

    private static func previewDestinations(for group: PlanGroup, actions: [PlanAction],
                                            recordOrigin: ((String, PlanAction) -> Void)?) -> [PreviewDestination] {
        let pending = actions.filter { $0.groupId == group.id && PlanSelection.executable($0) }
        let folderRename = selectedFolderRename(for: group, actions: pending)
        var paths: [PreviewDestination] = []
        for action in pending {
            if action.op == "move", action.kind == "file", action.archiveVideoId != nil,
               let label = action.destLabel, !label.isEmpty {
                let path = "/" + label.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                recordOrigin?(path, action)
                if let idx = paths.firstIndex(where: { $0.path == path }) {
                    paths[idx].selected = paths[idx].selected || action.selected
                } else {
                    paths.append(PreviewDestination(path: path, selected: action.selected))
                }
                continue
            }
            let name: String
            if action.op == "move" && (action.kind == kind || action.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove) {
                name = action.fileId != nil && action.fileId == group.folderId
                    ? (folderRename?.newName ?? (group.folderName.isEmpty ? action.newName : group.folderName))
                    : action.newName
            } else if action.op == "mkdir", action.kind == "folder", action.mediaKind == "movie",
                      action.note?.hasPrefix("自适应目录：") == true {
                name = action.newName
            } else {
                continue
            }
            var destination = action.destLabel
            let legacyPrefix = AdaptiveDirectoryPlanner.legacyMoveNotePrefix
            if (destination ?? "").isEmpty, action.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove,
               let note = action.note, note.hasPrefix(legacyPrefix) {
                destination = String(note.dropFirst(legacyPrefix.count))
            }
            guard let label = destination, !label.isEmpty, !name.isEmpty else { continue }
            let path = "/" + [label.trimmingCharacters(in: CharacterSet(charactersIn: "/")), name]
                .filter { !$0.isEmpty }.joined(separator: "/")
            recordOrigin?(path, action)
            if let index = paths.firstIndex(where: { $0.path == path }) {
                paths[index].selected = paths[index].selected || action.selected
            } else {
                paths.append(PreviewDestination(path: path, selected: action.selected))
            }
        }
        return paths
    }

    public static func set(plan: ScrapePlan, groupId: String, targetId: String, targetPath: String) throws -> ScrapePlan {
        guard let group = plan.groups.first(where: { $0.id == groupId }) else {
            throw DriveError.invalidInput("影片已不在当前计划中")
        }
        guard !plan.actions.contains(where: { $0.groupId == groupId && $0.protectsSourceTree }) else {
            throw DriveError.invalidInput("该作品含互补后多余的文件，请使用按文件归档，不能移动整个目录")
        }
        guard let folder = group.folderId, !folder.isEmpty else {
            throw DriveError.invalidInput("散文件请先按影视文件夹重新扫描")
        }
        guard !plan.actions.contains(where: { $0.groupId == groupId && $0.done }) else {
            throw DriveError.invalidInput("该影片已有完成的操作，请重新扫描")
        }
        let normPrefix = "/" + folder.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
        guard folder != targetId && !(folder.hasPrefix("/") && targetId.hasPrefix(normPrefix)) else {
            throw DriveError.invalidInput("不能移入自身或子目录")
        }
        let oldMove = plan.actions.first(where: { $0.groupId == groupId && $0.kind == kind })
        let parent = oldMove?.parentId
            ?? plan.actions.first(where: { $0.groupId == groupId && $0.fileId == folder && $0.kind == "folder" && !($0.parentId ?? "").isEmpty })?.parentId
            ?? (folder.hasPrefix("/") && folder != "/" ? DrivePaths.parentOf(folder) : nil)
        guard let parent, !parent.isEmpty else {
            throw DriveError.invalidInput("缺少来源上级目录信息，请重新扫描")
        }
        let name = group.folderNewName ?? group.folderName
        let kept = plan.actions.filter { !($0.groupId == groupId && $0.kind == kind) }
        var actions = kept
        if parent != targetId {
            actions.append(PlanAction(
                id: oldMove?.id ?? "destination-\(UUID().uuidString.prefix(8).lowercased())",
                op: "move",
                groupId: groupId,
                fileId: folder,
                parentId: parent,
                oldName: name,
                newName: name,
                destParentId: targetId,
                destRef: nil,
                destLabel: targetPath,
                kind: kind,
                mediaKind: group.kind,
                tmdbId: group.tmdbId,
                season: nil,
                episode: nil,
                artworkUrl: nil,
                selected: true,
                done: false,
                error: nil,
                note: "影视文件夹移至 \(targetPath)"
            ))
        }
        var out = plan
        out.actions = actions
        for i in out.groups.indices where out.groups[i].id == groupId {
            out.groups[i].actionIds = actions.filter { $0.groupId == groupId }.map(\.id)
        }
        return out
    }
}

/// 1:1 逐行复刻自 Android `LibraryTargets.kt`（48 行）：跨账号待扫描目标目录持久化选择与包含重叠冲突检测。
public struct LibraryTarget: Identifiable, Codable, Hashable, Sendable {
    public let accountId: String
    public let folderId: String
    public let path: String
    public let parentId: String?
    public let ancestors: [String]

    public var id: String { "\(accountId)|\(folderId)" }

    public init(accountId: String, folderId: String, path: String, parentId: String? = nil, ancestors: [String] = []) {
        self.accountId = accountId
        self.folderId = folderId
        self.path = path
        self.parentId = parentId
        self.ancestors = ancestors
    }
}

@MainActor
@Observable
public final class LibraryTargets {
    public static let shared = LibraryTargets()
    public private(set) var items: [LibraryTarget] = []
    private let key = "library.targets.v1"

    public init(initial: [LibraryTarget]? = nil) {
        if let initial {
            self.items = initial
        } else if let data = UserDefaults.standard.data(forKey: key),
                  let decoded = try? JSONDecoder().decode([LibraryTarget].self, from: data) {
            self.items = decoded
        }
    }

    public func toggle(_ target: LibraryTarget) {
        if items.contains(where: { $0.accountId == target.accountId && $0.folderId == target.folderId }) {
            items.removeAll { $0.accountId == target.accountId && $0.folderId == target.folderId }
        } else {
            items.append(target)
        }
        persist()
    }

    public func clear(accountId: String) {
        items.removeAll { $0.accountId == accountId }
        persist()
    }

    public func consume(plan: ScrapePlan) {
        let ids = Set(plan.roots.map(\.folderId))
        items.removeAll { $0.accountId == plan.accountId && ids.contains($0.folderId) }
        persist()
    }

    public nonisolated static func overlap(_ targets: [LibraryTarget]) -> Bool {
        for a in targets {
            let aPrefix = "/" + a.folderId.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
            for b in targets where a != b && a.accountId == b.accountId {
                if b.ancestors.contains(a.folderId) { return true }
                if a.folderId.hasPrefix("/") && b.folderId.hasPrefix(aPrefix) { return true }
            }
        }
        return false
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// 1:1 逐行复刻自 Android `EpisodeAssets.kt`（40 行）：动态开关剧集单集 NFO 与单集剧照（保留已有 companion 侧车文件）。
public enum EpisodeAssets {
    static func isSidecar(_ a: PlanAction) -> Bool {
        a.kind == "episode_nfo" || (a.kind == "image" && a.episode != nil && a.newName.hasSuffix("-thumb.jpg"))
    }

    public static func configure(plan: ScrapePlan, groupId: String, nfo: Bool, thumbnails: Bool, fullScrape: Bool = false) throws -> ScrapePlan {
        guard let group = plan.groups.first(where: { $0.id == groupId }) else {
            throw DriveError.invalidInput("影片已不在计划中")
        }
        let positions = plan.actions.indices.filter { plan.actions[$0].groupId == groupId }
        let edit = try changes(group: group, actions: positions.map { plan.actions[$0] },
                               reserved: Set(plan.submittedActionIds ?? []), nfo: nfo,
                               thumbnails: thumbnails, fullScrape: fullScrape)
        var result = plan
        let removed = Set(edit.replaced.map { positions[$0] })
        result.actions = plan.actions.indices.compactMap { removed.contains($0) ? nil : plan.actions[$0] } + edit.added
        for i in result.groups.indices where result.groups[i].id == groupId {
            result.groups[i].actionIds = edit.ids
        }
        return result
    }

    private struct Edit {
        let replaced: [Int]
        let added: [PlanAction]
        let ids: [String]
    }

    private static func changes(group: PlanGroup, actions groupActions: [PlanAction], reserved: Set<String>,
                                nfo: Bool, thumbnails: Bool, fullScrape: Bool) throws -> Edit {
        guard group.kind == "tv", let tmdbId = group.tmdbId else {
            throw DriveError.invalidInput("请先匹配剧集信息")
        }
        let groupId = group.id
        func sourceMove(_ file: PlanAction, includeHistory: Bool = false) -> PlanAction? {
            groupActions.first {
                $0.fileId == file.fileId && $0.op == "move" && $0.kind == "file"
                    && (($0.enabled && $0.selected && $0.blocked == nil && !$0.done && !reserved.contains($0.id))
                        || (includeHistory && ($0.done || reserved.contains($0.id))))
            }
        }
        func sameSource(_ asset: PlanAction, _ file: PlanAction) -> Bool {
            guard asset.season == file.season && asset.episode == file.episode else { return false }
            if asset.id == "episode-\(file.id)-nfo" || asset.id == "episode-\(file.id)-thumb" { return true }
            // 新身份已有来源关联，不能再凭同名套到另一目录／版本。
            if asset.id.hasSuffix("-nfo") || asset.id.hasSuffix("-thumb") { return false }
            let move = sourceMove(file, includeHistory: true)
            let parent = move?.destParentId ?? (move?.destRef == nil ? file.parentId : nil)
            guard asset.parentId == parent && asset.destRef == move?.destRef else { return false }
            return [file.oldName, file.newName].contains { name in
                let stem = MediaParser.splitNameExt(name).0
                return asset.newName == stem + ".nfo" || asset.newName == stem + "-thumb.jpg"
            }
        }
        let retainedSources = Set(groupActions.filter {
            $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate && $0.enabled && $0.selected
        }.compactMap(\.fileId))
        let frozenFiles = groupActions.filter { $0.kind == "file" && ($0.done || reserved.contains($0.id)) }
        var frozenSources = Set(frozenFiles.compactMap(\.fileId))
        let frozenAssets = groupActions.filter { isSidecar($0) && ($0.done || reserved.contains($0.id)) }
        for file in groupActions where file.kind == "file" {
            if frozenAssets.contains(where: { sameSource($0, file) }), let id = file.fileId { frozenSources.insert(id) }
        }
        func frozen(_ action: PlanAction) -> Bool {
            if action.done || reserved.contains(action.id) { return true }
            guard !frozenSources.isEmpty else { return false }
            // 分集素材没有 fileId，按源文件两个已知名字识别其历史侧车，不能重新规划已提交范围。
            return groupActions.contains { file in
                guard file.kind == "file", file.fileId.map({ frozenSources.contains($0) }) == true else { return false }
                return sameSource(action, file)
            }
        }
        var replaced: [Int] = []
        var preserved: [PlanAction] = []
        var ids: [String] = []
        for (index, action) in groupActions.enumerated() {
            if isSidecar(action) {
                if !frozen(action) { replaced.append(index); continue }
                preserved.append(action)
            }
            ids.append(action.id)
        }
        let existing = replaced.map { groupActions[$0] }
        let fileActs = groupActions.filter {
            $0.kind == "file" && $0.fileId != nil && !frozenSources.contains($0.fileId ?? "") && !retainedSources.contains($0.fileId ?? "")
                && !$0.done && !reserved.contains($0.id) && ["rename", "skip", "move"].contains($0.op)
                && $0.season != nil && ($0.episode ?? 0) > 0
        }
        let actionsByFile = Dictionary(grouping: fileActs, by: \.fileId)
        var seenFiles = Set<String>()
        let candidates = fileActs.compactMap { action -> PlanAction? in
            guard let id = action.fileId, seenFiles.insert(id).inserted else { return nil }
            let sameFile = actionsByFile[id] ?? []
            return sameFile.first(where: { $0.op == "rename" }) ?? sameFile.first(where: { $0.op == "skip" }) ?? action
        }
        guard !candidates.isEmpty || (!nfo && !thumbnails) || !retainedSources.isEmpty else {
            throw DriveError.invalidInput("没有可识别的未提交单集，请先纠错或重新扫描")
        }

        var added: [PlanAction] = []
        var usedExisting = Set<String>()
        for file in candidates {
            let move = sourceMove(file)
            if file.archiveVideoId != nil && move == nil { continue }
            let parent = move?.destParentId ?? (move?.destRef == nil ? file.parentId : nil)
            let name = MediaParser.splitNameExt((file.op == "rename" && file.enabled && file.selected && file.blocked == nil) ? file.newName : file.oldName).0
            let specs: [(Bool, String, String)] = [(nfo, ".nfo", "episode_nfo"), (thumbnails, "-thumb.jpg", "image")]
            for (enabled, suffix, kind) in specs {
                let targetName = name + suffix
                if file.archiveVideoId != nil && groupActions.contains(where: {
                    $0.archiveVideoId == file.archiveVideoId && $0.op == "move" && $0.kind == "companion"
                        && $0.newName.caseInsensitiveCompare(targetName) == .orderedSame
                }) { continue }
                let stableId = "episode-\(file.id)-\(kind == "episode_nfo" ? "nfo" : "thumb")"
                let matching = existing.filter { !usedExisting.contains($0.id) && $0.kind == kind && $0.season == file.season && $0.episode == file.episode }
                let old = matching.first(where: { $0.id == stableId })
                    ?? matching.first(where: { $0.newName == targetName && $0.parentId == parent && $0.destRef == move?.destRef })
                    ?? (matching.count == 1 && candidates.filter { $0.season == file.season && $0.episode == file.episode }.count == 1 ? matching.first : nil)
                if let old { usedExisting.insert(old.id) }
                if !enabled && old == nil { continue }
                // 同名的多版本视频共用同一路径的侧车，不生成两条互相覆盖的上传。
                func matches(_ a: PlanAction) -> Bool {
                    a.parentId == parent && a.destRef == move?.destRef && a.newName.caseInsensitiveCompare(targetName) == .orderedSame
                }
                if preserved.contains(where: matches) || added.contains(where: matches) { continue }
                let sourceSelected = (file.op == "skip" || !file.enabled || file.selected) && (move?.selected ?? true)
                added.append(PlanAction(
                    id: old?.id ?? stableId,
                    op: "artwork",
                    groupId: groupId,
                    fileId: nil,
                    parentId: parent,
                    oldName: "",
                    newName: targetName,
                    destParentId: parent,
                    destRef: move?.destRef,
                    destLabel: move?.destLabel,
                    kind: kind,
                    mediaKind: "tv",
                    tmdbId: tmdbId,
                    season: file.season,
                    episode: file.episode,
                    artworkUrl: nil,
                    selected: enabled && !group.confirmRequired && sourceSelected && (old?.enabled == true ? (old?.selected ?? true) : true),
                    enabled: enabled,
                    blocked: file.blocked ?? move?.blocked,
                    done: false,
                    error: nil,
                    note: kind == "episode_nfo" ? "写入单集 NFO" : "下载单集剧照",
                    metadataSeason: file.metadataSeason,
                    metadataEpisode: file.metadataEpisode,
                    replaceExisting: file.archiveVideoId == nil && fullScrape,
                    archiveTargetAccountId: move?.archiveTargetAccountId, archiveVideoId: file.archiveVideoId
                ))
            }
        }
        return Edit(replaced: replaced, added: added, ids: ids + added.map(\.id))
    }

    /// 各作品只查看自己的操作。保留项保持原顺序，新增项按作品顺序追加，与逐部 configure 一致。
    public static func applyingPolicies(to plan: ScrapePlan, global: DefaultPolicies, groupIds: Set<String>? = nil) -> ScrapePlan {
        let eligible = plan.groups.indices.filter { index in
            let group = plan.groups[index]
            return group.kind == "tv" && group.tmdbId != nil && group.episodeResolution?.onlyLabel == nil &&
                (groupIds?.contains(group.id) ?? true)
        }
        guard !eligible.isEmpty else { return plan }
        let indices = Dictionary(grouping: plan.actions.indices, by: { plan.actions[$0].groupId })
        let reserved = Set(plan.submittedActionIds ?? [])
        var result = plan
        var removed = Set<Int>()
        var added: [PlanAction] = []
        for index in eligible {
            let group = plan.groups[index]
            let positions = indices[group.id] ?? []
            let effective = PolicyResolver.resolve(isTv: true, global: global, task: plan.taskPolicy, film: group.policyOverride)
            guard let edit = try? changes(group: group, actions: positions.map { plan.actions[$0] }, reserved: reserved,
                nfo: effective.scrapeEnabled && effective.episodeNfo,
                thumbnails: effective.scrapeEnabled && effective.downloadEpisodeThumb, fullScrape: effective.fullScrape) else { continue }
            removed.formUnion(edit.replaced.map { positions[$0] })
            added.append(contentsOf: edit.added)
            result.groups[index].actionIds = edit.ids
        }
        if !removed.isEmpty {
            result.actions = plan.actions.indices.compactMap { removed.contains($0) ? nil : plan.actions[$0] }
        }
        result.actions.append(contentsOf: added)
        return result
    }

}


/// 1:1 复刻 Android `LibraryScan.kt`：管理多目标库后台扫描任务，支持 `cancel()` 与 `awaitCompletion()`。
@MainActor
public final class LibraryScanRunner {
    public static let shared = LibraryScanRunner()
    private var currentTask: Task<ScrapePlan, Error>?

    public var isRunning: Bool { currentTask != nil }

    private var activeToken = UUID()

    public func start(
        roots: [PlanRoot],
        drive: any CloudDrive,
        fullDrive: Bool = false,
        preflightTmdb: Bool = false,
        onProgress: Scanner.ProgressHandler? = nil
    ) -> Task<ScrapePlan, Error> {
        currentTask?.cancel()
        let runToken = UUID()
        activeToken = runToken
        let t = Task {
            defer {
                Task { @MainActor in
                    if self.activeToken == runToken {
                        self.currentTask = nil
                    }
                }
            }
            return try await Scanner.scan(
                roots: roots,
                drive: drive,
                fullDrive: fullDrive,
                preflightTmdb: preflightTmdb,
                onProgress: onProgress
            )
        }
        currentTask = t
        return t
    }

    public func cancel() {
        currentTask?.cancel()
        currentTask = nil
    }

    public func awaitCompletion() async throws -> ScrapePlan? {
        guard let t = currentTask else { return nil }
        return try await t.value
    }
}
