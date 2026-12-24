import Foundation
import Observation

public struct PlanRoot: Codable, Hashable, Sendable {
    public let folderId: String
    public let name: String
    public let parentId: String?

    public init(folderId: String, name: String, parentId: String? = nil) {
        self.folderId = folderId
        self.name = name
        self.parentId = parentId
    }
}

public struct PlanStats: Codable, Hashable, Sendable {
    public let totalGroups: Int
    public let matchedGroups: Int
    public let unmatchedGroups: Int
    public let confirmGroups: Int
    public let totalActions: Int
    public let selectedActions: Int
    public let doneActions: Int

    public init(totalGroups: Int = 0, matchedGroups: Int = 0, unmatchedGroups: Int = 0, confirmGroups: Int = 0, totalActions: Int = 0, selectedActions: Int = 0, doneActions: Int = 0) {
        self.totalGroups = totalGroups
        self.matchedGroups = matchedGroups
        self.unmatchedGroups = unmatchedGroups
        self.confirmGroups = confirmGroups
        self.totalActions = totalActions
        self.selectedActions = selectedActions
        self.doneActions = doneActions
    }

    public static func compute(groups: [PlanGroup], actions: [PlanAction]) -> PlanStats {
        let matched = groups.filter { $0.kind != "unmatched" }.count
        let unmatched = groups.filter { $0.kind == "unmatched" }.count
        let confirm = groups.filter { $0.confirmRequired }.count
        let selected = actions.filter { $0.selected && $0.enabled && $0.blocked == nil && !$0.done }.count
        let done = actions.filter { $0.done }.count
        return PlanStats(
            totalGroups: groups.count,
            matchedGroups: matched,
            unmatchedGroups: unmatched,
            confirmGroups: confirm,
            totalActions: actions.count,
            selectedActions: selected,
            doneActions: done
        )
    }
}

enum ArchiveScanStatus: Codable, Hashable, Sendable {
    case alreadyInLibrary(parentPath: String)
    case skipped(String)
}

public struct PlanGroup: Identifiable, Codable, Hashable, Sendable {
    public private(set) var id: String
    public var kind: String // "movie" | "tv" | "collection" | "unmatched"
    public var tmdbId: Int?
    public var collectionId: Int?
    public var collectionName: String?
    public var title: String
    public var year: String
    public var posterPath: String?
    public var folderId: String?
    public var folderName: String
    public var folderNewName: String?
    public var rating: Double?
    public var confidence: String?
    public var note: String?
    public var warn: String?
    public var actionIds: [String]
    public var policyOverride: PolicyOverride?
    public var sourceRootId: String?
    public var confirmRequired: Bool
    public var confirmReasons: [String]
    public var episodeStrategy: String
    public var episodeGroupId: String?
    public var episodeGroupName: String?
    public var folderPath: String?
    public var genreIds: [Int]
    public var originalTitle: String?
    public var originalLanguage: String?
    public var titleTranslations: [String: String]?
    var archiveScanStatus: ArchiveScanStatus? = nil
    /// 仅供整理计划展示，来自核实过的归档作品目录。旧计划没有此快照。
    var archivedSeasonFolders: [Int: String]?
    /// 多季共用的只读来源。folderId 留空，禁止对共用父目录安排整目录操作。
    var sharedSeasonRootId: String?

    func seasonPart(_ number: Int, actions: [PlanAction], keepingID: String? = nil) -> PlanGroup {
        var part = self
        part.id = keepingID ?? "season-\(number)-\(id)"
        part.sharedSeasonRootId = folderId ?? sharedSeasonRootId
        part.folderId = nil
        part.folderNewName = nil
        part.actionIds = actions.map(\.id)
        if part.matchedSeason?.number != number { part.matchedSeason = nil }
        return part
    }

    var episodeResolution: EpisodeConflictReview.Resolution? = nil
    var versionSuspendedActions: [String]? = nil
    var versionExcludedVideos: [String]? = nil
    // 仅记录确认时的版本摘要，实际选择仍由整理操作决定。
    var confirmedVersionPages: [String: String]?
    // 只控制整张卡是否参与本次整理，不改变各版本绑定的文件和素材。
    var versionWorkDeselected: Bool?
    var mergedTVRoots: [PlanRoot]?
    // 主卡的置信度属于主目录，重扫时仅向已确认的副目录回放手动匹配。
    var manuallyMatchedTVFolders: [String]?
    // 仅限外层目录，不能改变作品标题或分集文件名。
    var folderInstallment: Int?
    // 整剧年份用于命名，来源季的 TMDB 数据独立用于识别校验。
    var matchedSeason: ManualSeason?
    var verifiedSeasonDirectory: Int?

    /// 仅完整季名代表独立季目录。「剧名 第三季」仍是作品目录。
    var standaloneSeason: Int? {
        guard kind == "tv", folderId != nil else { return nil }
        return verifiedSeasonDirectory ?? ScannerTreeEngine.seasonOfDir(folderName)
    }

    public init(
        id: String,
        kind: String,
        tmdbId: Int?,
        collectionId: Int? = nil,
        collectionName: String? = nil,
        title: String,
        year: String,
        posterPath: String?,
        folderId: String?,
        folderName: String,
        folderNewName: String?,
        rating: Double?,
        confidence: String?,
        note: String?,
        warn: String?,
        actionIds: [String],
        policyOverride: PolicyOverride? = nil,
        sourceRootId: String? = nil,
        confirmRequired: Bool = false,
        confirmReasons: [String] = [],
        episodeStrategy: String = "original",
        episodeGroupId: String? = nil,
        episodeGroupName: String? = nil,
        folderPath: String? = nil,
        genreIds: [Int] = [],
        originalTitle: String? = nil,
        originalLanguage: String? = nil,
        titleTranslations: [String: String]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.tmdbId = tmdbId
        self.collectionId = collectionId
        self.collectionName = collectionName
        self.title = title
        self.year = year
        self.posterPath = posterPath
        self.folderId = folderId
        self.folderName = folderName
        self.folderNewName = folderNewName
        self.rating = rating
        self.confidence = confidence
        self.note = note
        self.warn = warn
        self.actionIds = actionIds
        self.policyOverride = policyOverride
        self.sourceRootId = sourceRootId
        self.confirmRequired = confirmRequired
        self.confirmReasons = confirmReasons
        self.episodeStrategy = episodeStrategy
        self.episodeGroupId = episodeGroupId
        self.episodeGroupName = episodeGroupName
        self.folderPath = folderPath
        self.genreIds = genreIds
        self.originalTitle = originalTitle
        self.originalLanguage = originalLanguage
        self.titleTranslations = titleTranslations
    }
    private enum CodingKeys: String, CodingKey {
        case id, kind, tmdbId, collectionId, collectionName, title, year, posterPath
        case folderId, folderName, folderNewName, rating, confidence, note, warn, actionIds
        case policyOverride, sourceRootId, confirmRequired, confirmReasons
        case episodeStrategy, episodeGroupId, episodeGroupName, folderPath, genreIds, originalTitle, originalLanguage, titleTranslations
        case archiveScanStatus, archivedSeasonFolders, sharedSeasonRootId, episodeResolution, mergedTVRoots, manuallyMatchedTVFolders, folderInstallment
        case versionExcludedVideos, versionSuspendedActions, confirmedVersionPages, versionWorkDeselected
        case matchedSeason, verifiedSeasonDirectory
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.kind = try c.decode(String.self, forKey: .kind)
        self.tmdbId = try c.decodeIfPresent(Int.self, forKey: .tmdbId)
        self.collectionId = try c.decodeIfPresent(Int.self, forKey: .collectionId)
        self.collectionName = try c.decodeIfPresent(String.self, forKey: .collectionName)
        self.title = try c.decode(String.self, forKey: .title)
        self.year = try c.decodeIfPresent(String.self, forKey: .year) ?? ""
        self.posterPath = try c.decodeIfPresent(String.self, forKey: .posterPath)
        self.folderId = try c.decodeIfPresent(String.self, forKey: .folderId)
        self.folderName = try c.decodeIfPresent(String.self, forKey: .folderName) ?? ""
        self.folderNewName = try c.decodeIfPresent(String.self, forKey: .folderNewName)
        self.rating = try c.decodeIfPresent(Double.self, forKey: .rating)
        self.confidence = try c.decodeIfPresent(String.self, forKey: .confidence)
        self.note = try c.decodeIfPresent(String.self, forKey: .note)
        self.warn = try c.decodeIfPresent(String.self, forKey: .warn)
        self.actionIds = try c.decodeIfPresent([String].self, forKey: .actionIds) ?? []
        self.policyOverride = try c.decodeIfPresent(PolicyOverride.self, forKey: .policyOverride)
        self.sourceRootId = try c.decodeIfPresent(String.self, forKey: .sourceRootId)
        self.confirmRequired = try c.decodeIfPresent(Bool.self, forKey: .confirmRequired) ?? false
        self.confirmReasons = try c.decodeIfPresent([String].self, forKey: .confirmReasons) ?? []
        self.episodeStrategy = try c.decodeIfPresent(String.self, forKey: .episodeStrategy) ?? "original"
        self.episodeGroupId = try c.decodeIfPresent(String.self, forKey: .episodeGroupId)
        self.episodeGroupName = try c.decodeIfPresent(String.self, forKey: .episodeGroupName)
        self.folderPath = try c.decodeIfPresent(String.self, forKey: .folderPath)
        self.genreIds = try c.decodeIfPresent([Int].self, forKey: .genreIds) ?? []
        self.originalTitle = try c.decodeIfPresent(String.self, forKey: .originalTitle)
        self.originalLanguage = try c.decodeIfPresent(String.self, forKey: .originalLanguage)
        self.titleTranslations = try c.decodeIfPresent([String: String].self, forKey: .titleTranslations)
        self.folderInstallment = try c.decodeIfPresent(Int.self, forKey: .folderInstallment)
        self.matchedSeason = try c.decodeIfPresent(ManualSeason.self, forKey: .matchedSeason)
        self.verifiedSeasonDirectory = try c.decodeIfPresent(Int.self, forKey: .verifiedSeasonDirectory)
        self.manuallyMatchedTVFolders = try c.decodeIfPresent([String].self, forKey: .manuallyMatchedTVFolders)
        self.mergedTVRoots = try c.decodeIfPresent([PlanRoot].self, forKey: .mergedTVRoots)
        self.versionWorkDeselected = try c.decodeIfPresent(Bool.self, forKey: .versionWorkDeselected)
        self.confirmedVersionPages = try c.decodeIfPresent([String: String].self, forKey: .confirmedVersionPages)
        self.versionExcludedVideos = try c.decodeIfPresent([String].self, forKey: .versionExcludedVideos)
        self.versionSuspendedActions = try c.decodeIfPresent([String].self, forKey: .versionSuspendedActions)
        self.sharedSeasonRootId = try c.decodeIfPresent(String.self, forKey: .sharedSeasonRootId)
        self.archivedSeasonFolders = try c.decodeIfPresent([Int: String].self, forKey: .archivedSeasonFolders)
        self.archiveScanStatus = try c.decodeIfPresent(ArchiveScanStatus.self, forKey: .archiveScanStatus)
        self.episodeResolution = try c.decodeIfPresent(EpisodeConflictReview.Resolution.self, forKey: .episodeResolution)
    }

}

public struct ArtworkScanState: Codable, Hashable, Sendable {
    public let alreadyPresent: Bool
    var selectionBeforeSkipping: Bool?
}

/// 互补后留下的原件清单，仅供核验、归档和撤销使用，不作为独立计划操作。
public struct SurplusFile: Hashable, Codable, Sendable {
    let fileId: String
    let name: String
    let parent: String?
    let path: String?
    let season: Int?
    let evidence: CloudEntry?
}

public struct PlanAction: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let op: String // "mkdir" | "rename" | "move" | "artwork" | "trash" | "delete" | "skip" | "unmatched"
    public internal(set) var groupId: String
    public let fileId: String?
    public let parentId: String?
    public let oldName: String
    public var newName: String
    public var destParentId: String?
    /// 来源目录在本次任务中新建，移动时必须用该 mkdir 的真实回执。
    var sourceDirectoryRef: String?
    public var destRef: String?
    public var destLabel: String?
    public let kind: String // "file" | "folder" | "subtitle" | "image" | "clearlogo" | "movie_nfo" | "tvshow_nfo" | "season_nfo" | "episode_nfo" | "cleanup" | ...
    public let mediaKind: String?
    public let tmdbId: Int?
    public let season: Int?
    public let episode: Int?
    public var artworkUrl: String?
    public var artworkUrlQuality: ImageQualityOption?
    public var artworkScanState: ArtworkScanState?
    public var artworkRenderConfig: ArtworkRenderConfig?
    public var selected: Bool
    public var enabled: Bool
    public var blocked: String?
    public var done: Bool
    public var error: String?
    public var note: String?
    public let metadataSeason: Int?
    public let metadataEpisode: Int?
    public internal(set) var replaceExisting: Bool
    public var folderPath: String?
    public var archiveTargetAccountId: String?
    public var surplusSource: CloudEntry? // 兼容已提交的逐文件旧计划
    var complemented: Bool?
    public var surplusFiles: [SurplusFile]?
    var surplusMembers: [SurplusFile] {
        guard isSurplusEpisode else { return [] }
        if let surplusFiles { return surplusFiles }
        guard let fileId else { return [] }
        return [SurplusFile(fileId: fileId, name: oldName, parent: parentId, path: folderPath,
                             season: season, evidence: surplusSource)]
    }
    var sourceIDs: [String] {
        if isSurplusEpisode { return surplusMembers.map(\.fileId) }
        return fileId.map { [$0] } ?? []
    }
    var surplusDisposition: String { op == "move" && enabled ? "移入保留区" : "留在原地" }
    func retentionKey(_ index: Int) -> String { "\(id):surplus:\(index)" }

    static func surplusSummary(groupId: String, tmdbId: Int?, files: [SurplusFile], retain: Bool,
                               id: String = UUID().uuidString) -> PlanAction {
        let items = files.sorted { $0.fileId < $1.fileId }
        let move = retain && !items.isEmpty && items.allSatisfy { $0.evidence != nil && $0.parent != nil }
        let disposition = move ? "移入保留区" : "留在原地"
        return PlanAction(id: id, op: move ? "move" : "skip", groupId: groupId, fileId: nil, parentId: nil,
            oldName: "多余文件", newName: disposition, destParentId: nil, destRef: nil,
            kind: "surplus_episode", mediaKind: "tv", tmdbId: tmdbId, season: nil, episode: nil, artworkUrl: nil,
            selected: move, enabled: move, done: false, error: nil, note: "多余文件 · " + disposition, surplusFiles: items)
    }
    public var isSurplusEpisode: Bool { kind == "surplus_episode" }
    var protectsSourceTree: Bool { isSurplusEpisode && surplusMembers.contains { $0.evidence?.isDir != true } }
    var affectsSourceFolder: Bool {
        op == "delete" || op == "trash" || kind == "cleanup" || (kind == "folder" && ["rename", "move"].contains(op)) ||
            kind == AdaptiveDirectoryPlanner.kindAdaptiveMove || kind == LibraryDestination.kind
    }
    var isRetentionMove: Bool { op == "move" && (isSurplusEpisode || kind == DuplicateRetentionPlanner.kindRetentionDuplicate || kind == DuplicateRetentionPlanner.reviewedMove) }
    /// 增量归档绑定的源视频。字幕、分集素材、跳过项均使用同一标识，旧计划为 nil。
    public var archiveVideoId: String?
    public var duplicateEvidence: DuplicateRetentionPlanner.Evidence?

    public init(
        id: String,
        op: String,
        groupId: String,
        fileId: String?,
        parentId: String?,
        oldName: String,
        newName: String,
        destParentId: String?,
        destRef: String?,
        destLabel: String? = nil,
        kind: String,
        mediaKind: String?,
        tmdbId: Int?,
        season: Int?,
        episode: Int?,
        artworkUrl: String?,
        selected: Bool,
        enabled: Bool = true,
        blocked: String? = nil,
        done: Bool,
        error: String?,
        note: String?,
        metadataSeason: Int? = nil,
        metadataEpisode: Int? = nil,
        replaceExisting: Bool = false,
        folderPath: String? = nil,
        artworkUrlQuality: ImageQualityOption? = nil,
        artworkRenderConfig: ArtworkRenderConfig? = nil,
        artworkScanState: ArtworkScanState? = nil,
        archiveTargetAccountId: String? = nil,
        surplusSource: CloudEntry? = nil,
        surplusFiles: [SurplusFile]? = nil,
        archiveVideoId: String? = nil,
        duplicateEvidence: DuplicateRetentionPlanner.Evidence? = nil
    ) {
        self.id = id
        self.op = op
        self.groupId = groupId
        self.fileId = fileId
        self.parentId = parentId
        self.oldName = oldName
        self.newName = newName
        self.destParentId = destParentId
        self.destRef = destRef
        self.destLabel = destLabel
        self.kind = kind
        self.mediaKind = mediaKind
        self.tmdbId = tmdbId
        self.season = season
        self.episode = episode
        self.artworkUrl = artworkUrl
        self.artworkUrlQuality = artworkUrlQuality
        self.artworkScanState = artworkScanState
        self.archiveVideoId = archiveVideoId
        self.archiveTargetAccountId = archiveTargetAccountId
        self.surplusSource = surplusSource
        self.surplusFiles = surplusFiles
        self.duplicateEvidence = duplicateEvidence
        self.artworkRenderConfig = artworkRenderConfig
        self.selected = selected
        self.enabled = enabled
        self.blocked = blocked
        self.done = done
        self.error = error
        self.note = note
        self.metadataSeason = metadataSeason
        self.metadataEpisode = metadataEpisode
        self.replaceExisting = replaceExisting
        self.folderPath = folderPath
    }
    private enum CodingKeys: String, CodingKey {
        case id, op, groupId, fileId, parentId, oldName, newName, destParentId, destRef, destLabel
        case kind, mediaKind, tmdbId, season, episode, artworkUrl, selected, enabled, blocked, done, error, note
        case metadataSeason, metadataEpisode, replaceExisting, folderPath, artworkUrlQuality, artworkRenderConfig, artworkScanState, archiveTargetAccountId, surplusSource, surplusFiles
        case duplicateEvidence, archiveVideoId, complemented, sourceDirectoryRef
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.op = try c.decode(String.self, forKey: .op)
        self.groupId = try c.decode(String.self, forKey: .groupId)
        self.fileId = try c.decodeIfPresent(String.self, forKey: .fileId)
        self.parentId = try c.decodeIfPresent(String.self, forKey: .parentId)
        self.oldName = try c.decodeIfPresent(String.self, forKey: .oldName) ?? ""
        self.newName = try c.decodeIfPresent(String.self, forKey: .newName) ?? ""
        self.destParentId = try c.decodeIfPresent(String.self, forKey: .destParentId)
        self.sourceDirectoryRef = try c.decodeIfPresent(String.self, forKey: .sourceDirectoryRef)
        self.destRef = try c.decodeIfPresent(String.self, forKey: .destRef)
        self.destLabel = try c.decodeIfPresent(String.self, forKey: .destLabel)
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "file"
        self.mediaKind = try c.decodeIfPresent(String.self, forKey: .mediaKind)
        self.tmdbId = try c.decodeIfPresent(Int.self, forKey: .tmdbId)
        self.season = try c.decodeIfPresent(Int.self, forKey: .season)
        self.episode = try c.decodeIfPresent(Int.self, forKey: .episode)
        self.artworkUrl = try c.decodeIfPresent(String.self, forKey: .artworkUrl)
        self.artworkUrlQuality = try c.decodeIfPresent(ImageQualityOption.self, forKey: .artworkUrlQuality)
        self.artworkScanState = try c.decodeIfPresent(ArtworkScanState.self, forKey: .artworkScanState)
        self.archiveVideoId = try c.decodeIfPresent(String.self, forKey: .archiveVideoId)
        self.complemented = try c.decodeIfPresent(Bool.self, forKey: .complemented)
        self.surplusFiles = try c.decodeIfPresent([SurplusFile].self, forKey: .surplusFiles)
        self.surplusSource = try c.decodeIfPresent(CloudEntry.self, forKey: .surplusSource)
        self.archiveTargetAccountId = try c.decodeIfPresent(String.self, forKey: .archiveTargetAccountId)
        self.duplicateEvidence = try c.decodeIfPresent(DuplicateRetentionPlanner.Evidence.self, forKey: .duplicateEvidence)
        self.artworkRenderConfig = try c.decodeIfPresent(ArtworkRenderConfig.self, forKey: .artworkRenderConfig)
        self.selected = try c.decodeIfPresent(Bool.self, forKey: .selected) ?? true
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.blocked = try c.decodeIfPresent(String.self, forKey: .blocked)
        self.done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.note = try c.decodeIfPresent(String.self, forKey: .note)
        self.metadataSeason = try c.decodeIfPresent(Int.self, forKey: .metadataSeason)
        self.metadataEpisode = try c.decodeIfPresent(Int.self, forKey: .metadataEpisode)
        self.replaceExisting = try c.decodeIfPresent(Bool.self, forKey: .replaceExisting) ?? false
        self.folderPath = try c.decodeIfPresent(String.self, forKey: .folderPath)
    }

}

/// Defaults captured before scanning or explicitly editing an older plan.
public struct PlanPolicySnapshot: Codable, Hashable, Sendable {
    public let defaults: DefaultPolicies
    public let nfoFields: NfoFieldSelection
    /// Older snapshots omitted this value and used fixed separators around the version section.
    public let fullFileSeparator: Bool?

    public init(defaults: DefaultPolicies, nfoFields: NfoFieldSelection, fullFileSeparator: Bool? = true) {
        self.defaults = defaults
        self.nfoFields = nfoFields
        self.fullFileSeparator = fullFileSeparator
    }

    public static func capture(defaults: DefaultPolicies? = nil, accountId: String? = nil) -> Self {
        let settings = AppSettings.shared
        return Self(defaults: defaults ?? accountId.map { settings.policies(for: $0) } ?? settings.policies,
                    nfoFields: settings.nfoFields)
    }

    func applying(_ legacyTaskPolicy: PolicyOverride?) -> Self {
        Self(defaults: defaults.applying(legacyTaskPolicy), nfoFields: nfoFields, fullFileSeparator: fullFileSeparator)
    }
}

public struct ArtworkRenderConfig: Codable, Hashable, Sendable {
    public let imageQuality: ImageQualityOption
    public let nfoFields: NfoFieldSelection

    public init(imageQuality: ImageQualityOption, nfoFields: NfoFieldSelection) {
        self.imageQuality = imageQuality
        self.nfoFields = nfoFields
    }
}

struct UnsubmittedActionSelection: Codable, Hashable, Sendable {
    let enabled: Bool
    let selected: Bool
}

public struct ScrapePlan: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let accountId: String
    public let provider: String
    public let createdAt: Date
    public let roots: [PlanRoot]
    public var groups: [PlanGroup]
    public var actions: [PlanAction]
    public var flags: [String]
    public var taskPolicy: PolicyOverride?
    public var policySnapshot: PlanPolicySnapshot? = nil
    /// nil 为旧版计划；新扫描明确记为 pending，执行/取消后分别为 started/cancelled。
    public var reviewDisposition: String? = nil
    /// 完整只读扫描的目录快照；旧版本缺少快照时不可静默继承人工设置。
    public var scanListings: [String: [CloudEntry]]? = nil
    public var scanParents: [String: String]? = nil
    public var scanBinding: String? = nil
    public var submittedActionIds: [String]? = nil
    public var executionRunIds: [String]? = nil
    public var scanPriorRunIds: [String]? = nil
    var renameOnlySelections: [String: UnsubmittedActionSelection]? = nil

    var hasConfiguredArchiveTarget: Bool {
        guard let defaults = policySnapshot?.defaults.applying(taskPolicy) else { return false }
        return defaults.hasArchiveTarget(for: accountId)
    }

    /// 切换归档目录只影响新计划。已经选定的目录以扫描快照为准。
    func previousArchiveTarget(ifDifferentFrom current: ArchiveTargetDirectory?) -> ArchiveTargetDirectory? {
        guard let current, let defaults = policySnapshot?.defaults.applying(taskPolicy),
              defaults.hasArchiveTarget(for: accountId), defaults.adaptiveTargetDirId != current.folderId else { return nil }
        return ArchiveTargetDirectory(folderId: defaults.adaptiveTargetDirId, displayPath: defaults.adaptiveTargetDirPath)
    }

    func archiveTargetWasCleared(_ currentTarget: ArchiveTargetDirectory?) -> Bool {
        currentTarget == nil && (hasConfiguredArchiveTarget || actions.contains {
            !$0.done && $0.archiveTargetAccountId == accountId
        })
    }

    func usesClearedArchiveTarget(_ currentTarget: ArchiveTargetDirectory?, scope: Set<String>) -> Bool {
        archiveTargetWasCleared(currentTarget) && actions.contains {
            scope.contains($0.id) && AdaptiveDirectoryPlanner.isManagedArchiveAction($0)
        }
    }

    var hasUnverifiedArchiveActions: Bool {
        actions.contains { !$0.done && AdaptiveDirectoryPlanner.isManagedArchiveAction($0) && $0.archiveTargetAccountId != accountId }
    }

    /// 历史范围仍保留在计划中供依赖与日志使用，不能作为新的手动识别目标。
    public var submittedSourceIds: Set<String> {
        let submitted = Set(submittedActionIds ?? [])
        return Set(actions.filter { submitted.contains($0.id) }.flatMap(\.sourceIDs))
    }

    public func manualMatchActions(groupId: String) -> [PlanAction] {
        let submitted = Set(submittedActionIds ?? [])
        let sources = submittedSourceIds
        var seen = Set<String>()
        return actions.filter { action in
            guard action.groupId == groupId, !action.done,
                  action.kind == "file" || action.op == "unmatched",
                  !submitted.contains(action.id),
                  action.fileId.map({ !sources.contains($0) }) ?? true else { return false }
            return seen.insert(action.fileId ?? action.id).inserted
        }
    }

    public var uniqueMediaCount: Int {
        var keys = Set<String>()
        for group in groups {
            if group.kind == "collection" {
                let members = actions.filter { $0.groupId == group.id && $0.kind == "file" && $0.tmdbId != nil }
                if !members.isEmpty {
                    for member in members { keys.insert("movie-\(member.tmdbId!)") }
                    continue
                }
            }
            keys.insert(group.tmdbId.map { "\(group.kind)-\($0)" } ?? "folder-\(group.folderId ?? group.id)")
        }
        return keys.count
    }

    public func withPolicySnapshot(_ fallback: @autoclosure () -> PlanPolicySnapshot) -> Self {
        guard policySnapshot == nil else { return self }
        var copy = self
        copy.policySnapshot = fallback()
        return copy
    }

    func consolidatingLegacyTaskPolicy() -> Self {
        guard let snapshot = policySnapshot, let taskPolicy else { return self }
        var copy = self
        copy.policySnapshot = snapshot.applying(taskPolicy)
        copy.taskPolicy = nil
        return copy
    }

    func editingFilmPolicy(groupId: String, override: PolicyOverride?, fallback: PlanPolicySnapshot) -> Self {
        editingFilmPolicies([groupId: override], fallback: fallback)
    }

    fileprivate func editingFilmPolicies(_ overrides: [String: PolicyOverride?], fallback: PlanPolicySnapshot) -> Self {
        let original = restoringRenameOnlySelections()
        var edited = original.withPolicySnapshot(fallback).consolidatingLegacyTaskPolicy()
        guard let snapshot = edited.policySnapshot else { return self }
        var editedGroups = Set<String>()
        var organizationGroups = Set<String>()
        var replacementModes: [String: Bool] = [:]

        for index in edited.groups.indices {
            let group = edited.groups[index]
            guard let override = overrides[group.id], group.policyOverride != override else { continue }
            let oldPolicy = PolicyResolver.resolve(isTv: group.kind == "tv", global: snapshot.defaults, film: group.policyOverride)
            let newPolicy = PolicyResolver.resolve(isTv: group.kind == "tv", global: snapshot.defaults, film: override)
            if oldPolicy.naming != newPolicy.naming || oldPolicy.organizeEnabled != newPolicy.organizeEnabled
                || oldPolicy.renameFiles != newPolicy.renameFiles || oldPolicy.renameFolders != newPolicy.renameFolders
                || oldPolicy.seasonFolders != newPolicy.seasonFolders {
                organizationGroups.insert(group.id)
            }
            if oldPolicy.fullScrape != newPolicy.fullScrape {
                replacementModes[group.id] = newPolicy.fullScrape
            }
            edited.groups[index].policyOverride = override
            editedGroups.insert(group.id)
        }
        guard !editedGroups.isEmpty else { return self }

        let reserved = Set(submittedActionIds ?? [])
        let originals = Dictionary(original.actions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let previouslySelected = Set(original.selectedFilmActions.map(\.groupId))
        let awaitingConfirmation = Set(groups.filter(\.confirmRequired).map(\.id))
        let artworkGroups = editedGroups.subtracting(organizationGroups)
        if !organizationGroups.isEmpty {
            edited = PolicyResolver.applyOverrides(to: edited, global: snapshot.defaults, groupIds: organizationGroups)
        }
        if !artworkGroups.isEmpty {
            edited = PolicyResolver.applyOverrides(to: edited, global: snapshot.defaults, groupIds: artworkGroups, replanOrganization: false)
        }

        for i in edited.actions.indices {
            let action = edited.actions[i]
            let previous = originals[action.id]
            if let previous,
               !editedGroups.contains(previous.groupId) || previous.done || reserved.contains(previous.id)
                    || (!organizationGroups.contains(previous.groupId) && action.op != "artwork") {
                edited.actions[i] = previous
            } else if editedGroups.contains(action.groupId) {
                if !previouslySelected.contains(action.groupId) || awaitingConfirmation.contains(action.groupId)
                    || previous.map({ $0.enabled && !$0.selected }) == true {
                    edited.actions[i].selected = false
                }
                if action.op == "artwork", let replace = replacementModes[action.groupId], action.artworkRenderConfig == nil {
                    edited.actions[i].replaceExisting = action.archiveVideoId == nil && replace
                }
            }
        }
        // Deselect dependents as well when their directory is no longer selected.
        let deselectedDirectories = edited.actions.filter {
            editedGroups.contains($0.groupId) && $0.op == "mkdir" && !$0.selected && !$0.done && !reserved.contains($0.id)
        }.map(\.id)
        if !deselectedDirectories.isEmpty {
            let reconciled = PlanSelection.set(plan: edited, ids: deselectedDirectories, on: false)
            for i in edited.actions.indices where editedGroups.contains(edited.actions[i].groupId)
                && !edited.actions[i].done && !reserved.contains(edited.actions[i].id)
                && (organizationGroups.contains(edited.actions[i].groupId) || edited.actions[i].op == "artwork") {
                edited.actions[i].selected = reconciled.actions[i].selected
            }
        }
        return edited.applyingRenameOnly()
    }

    fileprivate var selectedFilmActions: [PlanAction] {
        let reserved = Set(submittedActionIds ?? [])
        return actions.filter {
            $0.selected && $0.op != "delete" && $0.kind != "cleanup"
                && PlanSelection.executable($0) && !reserved.contains($0.id)
        }
    }

    var hasSelectedWorksForBatchScrape: Bool {
        let selected = Set(selectedFilmActions.map(\.groupId))
        return groups.contains { BatchScrapeEdit.supports($0) && selected.contains($0.id) }
    }

    func artworkConfig(for action: PlanAction, group: PlanGroup?, snapshot: PlanPolicySnapshot) -> ArtworkRenderConfig {
        if let frozen = action.artworkRenderConfig { return frozen }
        let effective = PolicyResolver.resolve(isTv: (action.mediaKind ?? group?.kind) == "tv",
            global: snapshot.defaults, task: taskPolicy, film: group?.policyOverride)
        return ArtworkRenderConfig(imageQuality: effective.imageQuality, nfoFields: snapshot.nfoFields)
    }

    func freezingArtwork(actionIds: [String]) -> Self {
        guard let snapshot = policySnapshot else { return self }
        let selected = Set(actionIds)
        let groupById = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var copy = self
        for index in copy.actions.indices {
            var action = copy.actions[index]
            guard selected.contains(action.id), action.op == "artwork", action.artworkRenderConfig == nil else { continue }
            let config = artworkConfig(for: action, group: groupById[action.groupId], snapshot: snapshot)
            if action.pendingArtworkURL(quality: config.imageQuality) == nil {
                action.artworkUrl = nil
                action.artworkUrlQuality = nil
            }
            action.artworkRenderConfig = config
            copy.actions[index] = action
        }
        return copy
    }

    /// 固定当次执行范围；后续重新识别或勾选不会改变历史记录。
    public func executionSnapshot(actionIds: [String]) -> ScrapePlan {
        let ids = Set(actionIds)
        var copy = self
        copy.renameOnlySelections = nil
        copy.actions = actions.filter { ids.contains($0.id) }.map {
            var action = $0
            action.selected = true
            return action
        }
        let groupIds = Set(copy.actions.map(\.groupId))
        copy.groups = groups.filter { groupIds.contains($0.id) }.map {
            var group = $0
            group.actionIds = group.actionIds.filter { ids.contains($0) }
            return group
        }
        return copy
    }

    public init(
        id: String,
        accountId: String,
        provider: String,
        createdAt: Date,
        roots: [PlanRoot],
        groups: [PlanGroup],
        actions: [PlanAction],
        flags: [String],
        taskPolicy: PolicyOverride? = nil
    ) {
        self.id = id
        self.accountId = accountId
        self.provider = provider
        self.createdAt = createdAt
        self.roots = roots
        self.groups = groups
        self.actions = actions
        self.flags = flags
        self.taskPolicy = taskPolicy
    }
}

struct BatchScrapeEdit: Identifiable {
    enum Mode: CaseIterable, Hashable {
        case disabled, missingOnly, renameOnly

        var title: String {
            switch self {
            case .disabled: return "关闭刮削"
            case .missingOnly: return "只补缺失素材"
            case .renameOnly: return "仅重命名"
            }
        }
    }

    struct Change: Identifiable {
        let group: PlanGroup
        let override: PolicyOverride?
        let conflicts: [String]

        var id: String { group.id }
    }

    let id = UUID()
    let original: ScrapePlan
    let mode: Mode
    let changes: [Change]
    private let fallback: PlanPolicySnapshot

    static func supports(_ group: PlanGroup) -> Bool {
        !group.confirmRequired && ["movie", "tv", "collection"].contains(group.kind)
    }

    init(plan: ScrapePlan, mode: Mode, fallback: PlanPolicySnapshot, included: Set<String>? = nil) {
        original = plan
        self.mode = mode
        self.fallback = fallback
        let baseline = (plan.policySnapshot ?? fallback).defaults.applying(plan.taskPolicy)
        let selectedByGroup = Dictionary(grouping: plan.selectedFilmActions, by: \.groupId)
        let enableScraping = mode == .missingOnly
        let selectedWrites = Dictionary(grouping: plan.actions.filter {
            $0.selected && PlanSelection.executable($0) && !(plan.submittedActionIds ?? []).contains($0.id)
        }, by: \.groupId)
        changes = plan.groups.compactMap { group in
            guard included?.contains(group.id) != false, Self.supports(group), let selected = selectedByGroup[group.id] else { return nil }
            let prior = group.policyOverride ?? PolicyOverride()
            let current = baseline.applying(prior)
            var patch = prior
            var conflicts: [String] = []
            if mode == .renameOnly {
                guard prior.renameOnly != true else { return nil }
                patch.renameOnly = true
                let count = selectedWrites[group.id, default: []].filter { $0.op != "rename" }.count
                if count > 0 { conflicts.append("停用 \(count) 项已勾选的非重命名操作") }
                return Change(group: group, override: patch, conflicts: conflicts)
            }
            guard prior.renameOnly != true else { return nil }
            if current.scrapeEnabled != enableScraping {
                patch.scrapeEnabled = baseline.scrapeEnabled == enableScraping ? nil : enableScraping
                if prior.scrapeEnabled != nil { conflicts.append("覆盖此作品的刮削开关") }
                if !enableScraping {
                    let count = selected.filter { $0.op == "artwork" }.count
                    if count > 0 { conflicts.append("取消 \(count) 项已勾选素材") }
                }
            }
            if mode == .missingOnly && current.fullScrape {
                patch.fullScrape = baseline.fullScrape ? false : nil
                if prior.fullScrape == true { conflicts.append("覆盖此作品的完整刮削设置") }
                let skipped = selected.filter { $0.op == "artwork" && $0.artworkScanState?.alreadyPresent == true }.count
                if skipped > 0 { conflicts.append("跳过已存在的 \(skipped) 项已勾选素材") }
            }
            guard patch != prior else { return nil }
            return Change(group: group, override: patch == PolicyOverride() ? nil : patch, conflicts: conflicts)
        }
    }

    var conflicts: [Change] { changes.filter { !$0.conflicts.isEmpty } }

    func applying(includingConflicts: Bool) -> ScrapePlan? {
        let accepted = changes.filter { includingConflicts || $0.conflicts.isEmpty }
        guard !accepted.isEmpty else { return nil }
        let overrides = Dictionary(accepted.map { ($0.id, $0.override) }, uniquingKeysWith: { first, _ in first })
        return original.editingFilmPolicies(overrides, fallback: fallback)
    }
}

public struct TaskRun: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let planId: String
    public let accountId: String
    public let provider: String
    public let sourceLabel: String
    public var status: String // "running" | "paused" | "done" | "failed" | "stopped"
    public var total: Int
    public var completed: Int
    public var succeeded: Int
    public var failed: Int
    public var message: String
    public let startedAt: Date
    public var finishedAt: Date?
    public var errors: [String]
    /// 本次已计入失败的动作。旧存档缺失时以已有计数和逐项回执迁移。
    var failedActionIds: Set<String>? = nil
    var interruption: TaskResult.Interruption? = nil
    var interruptionActionId: String? = nil
    var interruptedAt: Date? = nil
    var stoppedActionId: String? = nil
    public var executionSnapshot: ScrapePlan? = nil
    /// 仅显式重试关联；每次尝试仍保留独立 ID、快照和可逆日志。
    public var retryOfRunId: String? = nil
    public var retryRootRunId: String? = nil
    /// Allows a consumed queue entry to be discarded after restart without repeating its writes.
    public var queuedItemId: String? = nil
    /// A user-visible execution, independently of plan or retry lineage.
    public var executionSessionId: String? = nil
    var executionDriveBinding: String? = nil
    /// Directory definitions referenced by this attempt without issuing a new mkdir.
    var reusedDirectoryActions: [PlanAction]? = nil

    func matchesExecutionDrive(_ drive: any CloudDrive) -> Bool {
        guard accountId == drive.accountId, provider == drive.kind.rawValue else { return false }
        let expected = [executionDriveBinding, executionSnapshot?.scanBinding]
            .compactMap { $0 }.first { !$0.isEmpty }
        return expected.map { $0 == drive.approvalBinding } ?? true
    }

    public var isSuccessful: Bool {
        status == "done" && total > 0 && completed == total && succeeded > 0 && failed == 0
    }

    public var hasNoEffectiveOperations: Bool {
        (status == "done" || status == "no_changes") && failed == 0 && succeeded == 0
    }

    func matchingArtworkRetention(relatedTaskIds: Set<String>) -> JournalReconciler.MatchingArtworkRetention? {
        guard let snapshot = executionSnapshot, snapshot.id == planId, snapshot.accountId == accountId else { return nil }
        let artwork = snapshot.actions.filter {
            $0.op == "artwork" && $0.selected && $0.enabled && !$0.done && $0.blocked == nil && !$0.replaceExisting
        }
        guard !artwork.isEmpty else { return nil }
        return .init(taskId: id,
                     artworkNames: Dictionary(artwork.map { ($0.id, $0.newName) }, uniquingKeysWith: { first, _ in first }),
                     relatedTaskIds: relatedTaskIds)
    }

    public init(id: String, planId: String, accountId: String, provider: String, sourceLabel: String, status: String, total: Int, completed: Int, succeeded: Int, failed: Int, message: String, startedAt: Date, finishedAt: Date?, errors: [String]) {
        self.id = id
        self.planId = planId
        self.accountId = accountId
        self.provider = provider
        self.sourceLabel = sourceLabel
        self.status = status
        self.total = total
        self.completed = completed
        self.succeeded = succeeded
        self.failed = failed
        self.message = message
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.errors = errors
    }
}

public enum TaskRunHistory {
    /// 只把当前轮次中有完整快照的暂停尝试放回主卡。其他轮次及旧任务保留各自的恢复入口。
    static func interruptedWork(session: String?, paused: [TaskRun], live: [TaskRun]) -> TaskRun? {
        guard let session, !live.contains(where: { $0.executionSessionId == session }) else { return nil }
        return paused.first { run in
            guard run.executionSessionId == session, run.status == "paused", let plan = run.executionSnapshot else { return false }
            return plan.id == run.planId && plan.accountId == run.accountId && plan.provider == run.provider
                && plan.actions.count == run.total && !plan.groups.isEmpty
        }
    }

    public static func sessionRuns(for run: TaskRun, in runs: [TaskRun]) -> [TaskRun] {
        guard let id = run.executionSessionId else { return attempts(for: run, in: runs) }
        return runs.filter { $0.executionSessionId == id }
            .sorted { $0.startedAt == $1.startedAt ? $0.id > $1.id : $0.startedAt > $1.startedAt }
    }

    public static func sessionRepresentatives(in runs: [TaskRun]) -> [TaskRun] {
        var seen = Set<String>()
        return representatives(in: runs).filter { run in
            run.executionSessionId.map { seen.insert($0).inserted } ?? true
        }
    }

    private struct LineageKey: Hashable {
        let accountId: String
        let planId: String
        let rootId: String
    }
    public static func rootId(of run: TaskRun, in runs: [TaskRun]) -> String {
        if let root = run.retryRootRunId, !root.isEmpty { return root }
        var current = run
        var seen: Set<String> = [run.id]
        while let parentId = current.retryOfRunId,
              let parent = runs.first(where: { $0.id == parentId && $0.accountId == run.accountId && $0.planId == run.planId }),
              seen.insert(parent.id).inserted {
            if let root = parent.retryRootRunId, !root.isEmpty { return root }
            current = parent
        }
        return current.id
    }

    public static func attempts(for run: TaskRun, in runs: [TaskRun]) -> [TaskRun] {
        let root = rootId(of: run, in: runs)
        return runs.filter { $0.accountId == run.accountId && $0.planId == run.planId && rootId(of: $0, in: runs) == root }
            .sorted { $0.startedAt == $1.startedAt ? $0.id > $1.id : $0.startedAt > $1.startedAt }
    }

    /// 已完成列表按一次快照建立会话和重试索引。旧任务只展示本次记录，次数仍统计完整重试链。
    struct CompletedIndex {
        private var sessions: [String: [TaskRun]] = [:]
        private var counts: [LineageKey: Int] = [:]
        private let runs: [TaskRun]

        init(_ runs: [TaskRun]) {
            self.runs = runs
            for run in runs {
                if let session = run.executionSessionId { sessions[session, default: []].append(run) }
                let key = LineageKey(accountId: run.accountId, planId: run.planId, rootId: rootId(of: run, in: runs))
                counts[key, default: 0] += 1
            }
        }

        func members(of run: TaskRun) -> [TaskRun] {
            guard let session = run.executionSessionId else { return [run] }
            return (sessions[session] ?? []).sorted { $0.startedAt == $1.startedAt ? $0.id > $1.id : $0.startedAt > $1.startedAt }
        }

        func attemptCount(of run: TaskRun) -> Int {
            let key = LineageKey(accountId: run.accountId, planId: run.planId, rootId: rootId(of: run, in: runs))
            return counts[key] ?? 0
        }
    }

    public static func representatives(in runs: [TaskRun]) -> [TaskRun] {
        var seen = Set<LineageKey>()
        return runs.sorted { $0.startedAt == $1.startedAt ? $0.id > $1.id : $0.startedAt > $1.startedAt }.filter { run in
            let key = LineageKey(accountId: run.accountId, planId: run.planId, rootId: rootId(of: run, in: runs))
            return seen.insert(key).inserted
        }
    }
}

/// 仅在用户确认清理时核对存档。加载异常时的空列表不能当作首次使用。
func verifyArchive<Item: Decodable & Equatable>(_ items: [Item], at url: URL,
                                                 restore: (inout [Item]) -> Void = { _ in }) throws {
    do {
        var saved = try JSONDecoder().decode([Item].self, from: Data(contentsOf: url))
        restore(&saved)
        guard saved == items else {
            throw DriveError.invalidInput("存档已变化，请重新打开应用后核对")
        }
    } catch CocoaError.fileReadNoSuchFile where items.isEmpty {
        return
    }
}

/// 本地计划、任务与已整理目录历史持久化存储（主线程隔离，避免 SwiftUI 并发数据竞争）。
@MainActor
@Observable
public final class PlanAndTaskStore {
    public static let shared: PlanAndTaskStore = {
        let store = PlanAndTaskStore()
        if store.tasks.contains(where: { $0.status == "paused" }) {
            store.restoreInterruptedProgress(journal: OperationJournal.shared, wal: .shared)
        }
        return store
    }()

    public private(set) var plans: [ScrapePlan] = [] {
        didSet { pendingCache.removeAll() }
    }
    public private(set) var tasks: [TaskRun] = [] {
        didSet { pendingCache.removeAll() }
    }
    // 只缓存当前存档的只读投影。队列是另一个可观察对象，命中时也要读取它。
    @ObservationIgnored private var pendingCache: [String: (original: ScrapePlan, value: ScrapePlan?)] = [:]
    @ObservationIgnored private var projectedQueue: [QueuedTaskItem] = []
    public private(set) var organizedFolderKeys: Set<String> = []

    private let baseDir: URL

    init(storageURL: URL? = nil) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.baseDir = storageURL ?? appSupport.appendingPathComponent("MediaMindAI", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        load()
        Self.pauseInterrupted(&tasks)
    }

    func restoreInterruptedProgress(journal: OperationJournal, wal: ReversibleWalStore) {
        let paused = tasks.indices.filter { tasks[$0].status == "paused" }
        guard !paused.isEmpty else { return }
        var next = tasks
        for index in paused {
            let run = tasks[index]
            next[index] = ExecutionEngine.restoredProgress(run, journal: journal.rows(forRunId: run.id),
                                                           wal: wal.recoveryRows(for: run))
        }
        guard next != tasks else { return }
        // 即使磁盘暂不可写，也保留本次从回执核对的内存结果。下次启动可从原日志重新恢复。
        if let data = try? JSONEncoder().encode(next) { try? data.write(to: tasksFile, options: .atomic) }
        tasks = next
    }

    private static func pauseInterrupted(_ tasks: inout [TaskRun]) {
        // A saved running attempt has no live worker when the store opens after a restart or upgrade.
        for index in tasks.indices where tasks[index].status == "running" {
            tasks[index].status = "paused"
            tasks[index].message = "上次执行中断，核实后可继续"
        }
    }

    private var plansFile: URL { baseDir.appendingPathComponent("plans.json") }
    private var tasksFile: URL { baseDir.appendingPathComponent("tasks.json") }
    private var historyFile: URL { baseDir.appendingPathComponent("organized_history.json") }

    public func load() {
        let dec = JSONDecoder()
        if let d = try? Data(contentsOf: plansFile), let list = try? dec.decode([ScrapePlan].self, from: d) {
            plans = list
        }
        if let d = try? Data(contentsOf: tasksFile), let list = try? dec.decode([TaskRun].self, from: d) {
            tasks = list
        }
        // 旧草稿的逐文件占位在读取时归并。已提交、排队或执行过的计划保留原回执身份。
        for i in plans.indices where plans[i].actions.contains(where: { $0.isSurplusEpisode && $0.surplusFiles == nil }) {
            let draft = plans[i]
            guard (draft.submittedActionIds ?? []).isEmpty, !draft.actions.contains(where: \.done),
                  !tasks.contains(where: { $0.planId == draft.id }),
                  !TaskQueue.shared.items.contains(where: { $0.planId == draft.id }) else { continue }
            plans[i] = draft.protectingSurplusFolders()
        }
        if let d = try? Data(contentsOf: historyFile), let list = try? dec.decode([String].self, from: d) {
            organizedFolderKeys = Set(list)
        }
    }

    public func savePlan(_ plan: ScrapePlan) {
        plans = plansReplacing(plan)
        if let data = try? JSONEncoder().encode(plans) { try? data.write(to: plansFile, options: .atomic) }
    }

    private func plansReplacing(_ plan: ScrapePlan) -> [ScrapePlan] {
        var updated = plans
        if let index = updated.firstIndex(where: { $0.id == plan.id }) {
            updated[index] = preservingReferencedGroups(plan, from: updated[index])
        } else {
            updated.insert(plan, at: 0)
        }
        return updated
    }

    private func preservingReferencedGroups(_ plan: ScrapePlan, from original: ScrapePlan) -> ScrapePlan {
        var plan = plan
        let visible = Set(plan.groups.map(\.id))
        let stillReferenced = Set(plan.actions.map(\.groupId))
        plan.groups += original.groups.filter { !visible.contains($0.id) && stillReferenced.contains($0.id) }
        return plan
    }

    public func deletePlan(id: String) {
        plans.removeAll { $0.id == id }
        if let d = try? JSONEncoder().encode(plans) { try? d.write(to: plansFile, options: .atomic) }
    }

    private func startedActionIds(planId: String) -> Set<String> {
        Set(tasks.filter { $0.planId == planId }.flatMap { $0.executionSnapshot?.actions.map(\.id) ?? [] })
            .union(plans.first(where: { $0.id == planId })?.submittedActionIds ?? [])
    }

    public func reservedActionIds(planId: String, excludingQueuedItemId: String? = nil) -> Set<String> {
        startedActionIds(planId: planId).union(TaskQueue.shared.items.lazy.filter {
            $0.planId == planId && $0.executionSessionId != nil && $0.approval != nil && $0.id != excludingQueuedItemId
        }.flatMap { $0.actionIds ?? [] })
    }

    /// fix8 可能把尚有未识别源的计划标成 started；只有提交范围可核实时才恢复。
    private func legacyUnmatchedGroupIds(in plan: ScrapePlan) -> Set<String> {
        let snapshots = tasks.filter { $0.planId == plan.id && $0.accountId == plan.accountId }
            .compactMap(\.executionSnapshot).filter { $0.id == plan.id && $0.accountId == plan.accountId }
        let submitted = Set(plan.submittedActionIds ?? []).union(snapshots.flatMap { $0.actions.map(\.id) })
        let currentIds = Set(plan.actions.map(\.id))
        guard !submitted.intersection(currentIds).isEmpty || snapshots.contains(where: { !$0.actions.isEmpty }) else { return [] }
        let submittedSources = Set(plan.actions.filter { submitted.contains($0.id) }.flatMap(\.sourceIDs))
            .union(snapshots.flatMap { $0.actions.compactMap(\.fileId) })
        let remaining = Set(plan.actions.filter { action in
            guard action.op == "unmatched", !action.done, !submitted.contains(action.id),
                  let file = action.fileId, !file.isEmpty else { return false }
            return !submittedSources.contains(file)
        }.map(\.groupId))
        return Set(plan.groups.filter { remaining.contains($0.id) }.map(\.id))
    }

    private func remainingGroupIds(in plan: ScrapePlan, reserved: Set<String>) -> Set<String> {
        if plan.reviewDisposition == "started" { return legacyUnmatchedGroupIds(in: plan) }
        let submittedActions = plan.actions.filter { reserved.contains($0.id) }
        let submittedGroups = Set(submittedActions.map(\.groupId))
        let submittedSources = Set(submittedActions.flatMap(\.sourceIDs))
        let pending = Set(plan.actions.filter { action in
            guard !action.isSurplusEpisode && !action.done && !reserved.contains(action.id) else { return false }
            let untouchedSource = action.fileId.map { !submittedSources.contains($0) } ?? false
            if action.op == "unmatched" { return action.fileId == nil || untouchedSource }
            // 尚未提交的作品允许调整策略；已提交作品的禁用残留不能生成空卡片。
            return ExecutionEngine.execOps.contains(action.op)
                && (action.enabled || !submittedGroups.contains(action.groupId) || (action.kind == "file" && untouchedSource))
        }.map(\.groupId))
        return Set(plan.groups.filter { pending.contains($0.id) || $0.kind == "unmatched" }.map(\.id))
    }

    public func pendingProjection(_ plan: ScrapePlan) -> ScrapePlan {
        var copy = plan
        let reserved = reservedActionIds(planId: plan.id)
        copy.submittedActionIds = reserved.sorted()
        let pending = remainingGroupIds(in: plan, reserved: reserved)
        if pending.count != plan.groups.count { copy.groups = plan.groups.filter { pending.contains($0.id) } }
        // 第一次明确编辑／执行恢复后的计划会持久化 pending，避免识别成功后再次消失。
        if plan.reviewDisposition == "started", !pending.isEmpty { copy.reviewDisposition = "pending" }
        if !reserved.isEmpty {
            for index in copy.actions.indices where copy.actions[index].selected && reserved.contains(copy.actions[index].id) {
                copy.actions[index].selected = false
            }
        }
        return copy
    }

    public func saveEditedPlan(_ edited: ScrapePlan, original: ScrapePlan) throws {
        try saveEdits([(original, edited)])
    }

    /// 一次批量修改只发布一次，任何来源过期时都不覆盖新结果。
    func saveEdits(_ edits: [(original: ScrapePlan, edited: ScrapePlan)]) throws {
        guard let first = edits.first else { return }
        let indices = Dictionary(uniqueKeysWithValues: plans.indices.map { (plans[$0].id, $0) })
        var next = plans
        var seen = Set<String>()
        for (original, edited) in edits {
            guard edited.id == original.id, edited.accountId == first.original.accountId, edited.provider == first.original.provider,
                  original.accountId == edited.accountId, original.provider == edited.provider,
                  let index = indices[original.id], seen.insert(original.id).inserted,
                  let pending = pendingEntry(plans[index]) else {
                throw DriveError.invalidInput("计划已被合并或开始执行，请重新打开预览")
            }
            guard pending == original else { throw DriveError.invalidInput("计划已更新，本次旧识别结果未覆盖新计划，请重新打开预览") }
            let current = plans[index]
            guard !reintroducesSubmittedSource(edited, current: current) else {
                throw DriveError.invalidInput("识别结果包含已提交的源文件，请从历史任务重试该文件，或重新打开预览识别剩余文件")
            }
            next[index] = preservingReferencedGroups(mergingPendingPlan(edited.consolidatingLegacyTaskPolicy(), into: current), from: current)
        }
        try JSONEncoder().encode(next).write(to: plansFile, options: .atomic)
        plans = next
    }

    private func reintroducesSubmittedSource(_ edited: ScrapePlan, current: ScrapePlan) -> Bool {
        let reserved = reservedActionIds(planId: current.id)
        let sources = Set(current.actions.filter { reserved.contains($0.id) }.flatMap(\.sourceIDs))
        let existingIds = Set(current.actions.map(\.id))
        return edited.actions.contains { action in
            !existingIds.contains(action.id) && !sources.isDisjoint(with: action.sourceIDs)
        }
    }

    public func savePendingPlan(_ edited: ScrapePlan) {
        guard let current = plans.first(where: { $0.id == edited.id }), pendingEntry(current) != nil else { return }
        guard !reintroducesSubmittedSource(edited, current: current) else { return }
        savePlan(mergingPendingPlan(edited, into: current))
    }

    private func mergingPendingPlan(_ edited: ScrapePlan, into current: ScrapePlan) -> ScrapePlan {
        let reserved = reservedActionIds(planId: edited.id)
        var next = edited
        // Preserve ordering so editing one group does not invalidate unrelated approvals.
        let currentById = Dictionary(current.actions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let editedIds = Set(edited.actions.map(\.id))
        next.actions = edited.actions.map { reserved.contains($0.id) ? currentById[$0.id] ?? $0 : $0 }
            + current.actions.filter { reserved.contains($0.id) && !editedIds.contains($0.id) }
        next.submittedActionIds = startedActionIds(planId: current.id).sorted()
        next.executionRunIds = current.executionRunIds
        next.scanPriorRunIds = current.scanPriorRunIds
        if edited.taskPolicy == nil, let snapshot = edited.policySnapshot {
            // Keep the original snapshot authoritative, including the old task's stored defaults.
            next.policySnapshot = current.consolidatingLegacyTaskPolicy().policySnapshot ?? snapshot
        } else {
            next.policySnapshot = current.policySnapshot ?? edited.policySnapshot
            if next.taskPolicy == nil { next.taskPolicy = current.taskPolicy }
        }
        next.scanListings = current.scanListings; next.scanParents = current.scanParents; next.scanBinding = current.scanBinding
        return next.applyingRenameOnly()
    }

    private func pendingEntry(_ plan: ScrapePlan) -> ScrapePlan? {
        let runs = tasks
        let queue = TaskQueue.shared.items
        if projectedQueue != queue {
            pendingCache.removeAll()
            projectedQueue = queue
        }
        if let cached = pendingCache[plan.id], cached.original == plan { return cached.value }
        let value = projectEntry(plan, runs: runs, queue: queue)
        pendingCache[plan.id] = (plan, value)
        return value
    }

    private func projectEntry(_ plan: ScrapePlan, runs: [TaskRun], queue: [QueuedTaskItem]) -> ScrapePlan? {
        guard plan.reviewDisposition != "cancelled",
              !queue.contains(where: { $0.planId == plan.id && $0.executionSessionId == nil }) else { return nil }
        for task in runs where task.planId == plan.id && task.executionSessionId == nil {
            if task.status == "running" || task.status == "paused" { return nil }
            if plan.reviewDisposition == nil && !task.hasNoEffectiveOperations { return nil }
        }
        let projected = pendingProjection(plan)
        return projected.groups.isEmpty ? nil : projected
    }

    func discardPreviewCache() {
        pendingCache.removeAll()
        projectedQueue.removeAll()
    }

    public var pendingPlans: [ScrapePlan] { plans.compactMap(pendingEntry) }

    func pendingPlan(id: String) -> ScrapePlan? {
        plans.first { $0.id == id }.flatMap(pendingEntry)
    }

    func pendingPlans(accountId: String) -> [ScrapePlan] {
        plans.compactMap { $0.accountId == accountId ? pendingEntry($0) : nil }
    }

    func pendingDrafts(accountKey: String) -> [ScrapePlan] {
        plans.compactMap {
            PreviewWorkspaceScope.accountKey(provider: $0.provider, accountID: $0.accountId) == accountKey ? pendingEntry($0) : nil
        }
    }

    public func markExecutionStarted(_ plan: ScrapePlan, requested: [String], runId: String) -> ScrapePlan {
        let plan = planStartingExecution(plan, requested: requested, runId: runId)
        savePlan(plan)
        return plan
    }

    /// Commit the attempt snapshot before making any cloud writes.
    func registerExecution(_ run: TaskRun, plan: ScrapePlan, requested: [String]) throws -> ScrapePlan {
        let plan = planStartingExecution(plan, requested: requested, runId: run.id)
        let nextPlans = plansReplacing(plan)
        let nextTasks = [run] + tasks
        let encoder = JSONEncoder()
        let planData = try encoder.encode(nextPlans)
        let taskData = try encoder.encode(nextTasks)
        let originalTaskData = try encoder.encode(tasks)
        try taskData.write(to: tasksFile, options: .atomic)
        do {
            try planData.write(to: plansFile, options: .atomic)
        } catch {
            // If both writes cannot be completed, leave any remaining durable attempt for recovery.
            let planWriteError = error
            do {
                try originalTaskData.write(to: tasksFile, options: .atomic)
            } catch {
                tasks = nextTasks
            }
            throw planWriteError
        }
        tasks = nextTasks
        plans = nextPlans
        return plan
    }

    private func planStartingExecution(_ plan: ScrapePlan, requested: [String], runId: String) -> ScrapePlan {
        var copy = plan
        let reserved = startedActionIds(planId: plan.id).union(requested)
        let remaining = !remainingGroupIds(in: plan, reserved: reserved).isEmpty
        copy.reviewDisposition = remaining ? "pending" : "started"
        copy.submittedActionIds = reserved.sorted()
        copy.executionRunIds = Array(Set(plan.executionRunIds ?? []).union([runId])).sorted()
        return copy
    }

    /// Keep newer recognition, selections and edits of unsubmitted works. The worker only owns
    /// outcome fields for the action IDs frozen when this attempt started.
    func applyExecutionProgress(_ finished: ScrapePlan, actionIds: [String]) -> ScrapePlan {
        guard var current = plans.first(where: { $0.id == finished.id && $0.accountId == finished.accountId }) else { return finished }
        let acted = Set(actionIds)
        let updates = Dictionary(finished.actions.filter { acted.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        for i in current.actions.indices {
            guard let value = updates[current.actions[i].id] else { continue }
            current.actions[i].done = value.done
            current.actions[i].error = value.error
            current.actions[i].note = value.note
        }
        savePlan(current)
        return current
    }

    /// 持久化成功后才发布一次合并结果，失败时不丢失旧卡片。
    public func commitScan(_ plan: ScrapePlan, replacing ids: Set<String>) throws {
        guard !plans.contains(where: { ($0.id == plan.id || ids.contains($0.id)) && $0.accountId != plan.accountId }) else {
            throw DriveError.invalidInput("计划标识或替换范围与其他账号冲突，旧数据未更新")
        }
        var next = plans.filter { !ids.contains($0.id) && $0.id != plan.id }
        next.insert(plan, at: 0)
        try JSONEncoder().encode(next).write(to: plansFile, options: .atomic)
        plans = next
    }

    public func scanRevision(accountId: String) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(plans.filter { $0.accountId == accountId })
    }

    public func cancelPendingPlan(id: String) {
        guard let expected = pendingPlan(id: id) else { return }
        try? removePendingPreview(expected: expected)
    }

    func removePendingPreview(expected: ScrapePlan) throws {
        guard pendingPlan(id: expected.id) == expected else {
            throw DriveError.invalidInput("预览已变化，请核对后再移出")
        }
        try cancelPreviews(ids: [expected.id])
    }

    /// 先核对确认框中的整组快照。任何新增、替换、编辑或提交都不能造成部分移出。
    func removeAccountPreviews(expected: [ScrapePlan]) throws {
        guard let first = expected.first else { throw DriveError.invalidInput("没有待移出的预览") }
        let current = pendingPlans(accountId: first.accountId).filter { $0.provider == first.provider }
        let ids = Set(expected.map(\.id))
        guard ids.count == expected.count, current.sorted(by: { $0.id < $1.id }) == expected.sorted(by: { $0.id < $1.id }) else {
            throw DriveError.invalidInput("预览已变化，请核对后再移出")
        }
        try cancelPreviews(ids: ids)
    }

    private func cancelPreviews(ids: Set<String>) throws {
        let indices = plans.indices.filter { ids.contains(plans[$0].id) }
        guard indices.count == ids.count, !TaskQueue.shared.items.contains(where: { ids.contains($0.planId) }) else {
            throw DriveError.invalidInput("预览已变化或已有排队操作，请核对后再移出")
        }
        try verifyArchive(plans, at: plansFile)
        var next = plans
        for index in indices { next[index].reviewDisposition = "cancelled" }
        try JSONEncoder().encode(next).write(to: plansFile, options: .atomic)
        plans = next
    }

    /// 只保存同一执行尝试中新收到的进度。存活的 worker 仍按 running 管理，重启时统一转为暂停。
    func checkpointExecutions(_ runs: [TaskRun]) throws {
        var next = tasks
        var changed = false
        for run in runs {
            guard let index = next.firstIndex(where: { $0.id == run.id }) else { continue }
            let saved = next[index]
            guard saved.status == "running", run.status == "running" || run.status == "paused",
                  saved.executionSessionId == run.executionSessionId, saved.startedAt == run.startedAt,
                  saved.planId == run.planId, saved.accountId == run.accountId, saved.provider == run.provider,
                  saved.executionDriveBinding == run.executionDriveBinding, saved.queuedItemId == run.queuedItemId,
                  run.total == saved.total, run.completed > saved.completed, run.completed <= run.total,
                  let snapshot = run.executionSnapshot, snapshot.id == run.planId, snapshot.accountId == run.accountId,
                  snapshot.actions.count == run.total,
                  saved.executionSnapshot?.actions.map(\.id) == snapshot.actions.map(\.id) else { continue }
            next[index].completed = run.completed
            next[index].succeeded = run.succeeded
            next[index].failed = run.failed
            next[index].errors = run.errors
            next[index].executionSnapshot = snapshot
            changed = true
        }
        guard changed else { return }
        try JSONEncoder().encode(next).write(to: tasksFile, options: .atomic)
        tasks = next
    }

    public func saveTask(_ run: TaskRun) {
        if let idx = tasks.firstIndex(where: { $0.id == run.id }) {
            tasks[idx] = run
        } else {
            tasks.insert(run, at: 0)
        }
        if let d = try? JSONEncoder().encode(tasks) { try? d.write(to: tasksFile, options: .atomic) }
    }

    public func deleteTask(id: String, allowPaused: Bool = false) {
        guard let target = tasks.first(where: { $0.id == id }),
              target.status != "running",
              (allowPaused || target.status != "paused") else { return }
        tasks.removeAll { $0.id == id }
        if let d = try? JSONEncoder().encode(tasks) { try? d.write(to: tasksFile, options: .atomic) }
    }

    public func historyKey(accountId: String, folderId: String) -> String { "\(accountId)|\(folderId)" }

    public func isFolderOrganized(accountId: String, folderId: String) -> Bool {
        organizedFolderKeys.contains(historyKey(accountId: accountId, folderId: folderId))
    }

    public func markFoldersOrganized(accountId: String, folderIds: [String]) {
        guard !folderIds.isEmpty else { return }
        for fid in folderIds where !fid.isEmpty {
            organizedFolderKeys.insert(historyKey(accountId: accountId, folderId: fid))
        }
        if let d = try? JSONEncoder().encode(Array(organizedFolderKeys)) {
            try? d.write(to: historyFile, options: .atomic)
        }
    }

    public func clearOrganizedFolders() {
        organizedFolderKeys.removeAll()
        try? FileManager.default.removeItem(at: historyFile)
    }

    func validateTaskArchive() throws {
        try verifyArchive(tasks, at: tasksFile, restore: Self.pauseInterrupted)
    }

    /// 只清待办。历史、暂停恢复和撤销依赖的计划必须保留。
    func clearPendingWork(queue: TaskQueue) throws {
        try verifyArchive(plans, at: plansFile)
        try validateTaskArchive()
        let protected = Set(tasks.map(\.planId))
        let suspended = Set(tasks.lazy.filter { $0.status == "paused" || $0.status == "running" }.map(\.planId))
        let kept = plans.compactMap { plan -> ScrapePlan? in
            if suspended.contains(plan.id) { return plan }
            guard protected.contains(plan.id) || plan.executionRunIds?.isEmpty == false
                    || plan.submittedActionIds?.isEmpty == false || plan.actions.contains(where: \.done) else { return nil }
            // 部分执行过的计划还有未提交作品时，只关闭待办入口。
            guard plan.reviewDisposition != "cancelled", !pendingProjection(plan).groups.isEmpty else { return plan }
            var copy = plan
            copy.reviewDisposition = "cancelled"
            return copy
        }
        let data = try JSONEncoder().encode(kept)
        try queue.clearPending {
            try data.write(to: plansFile, options: .atomic)
        }
        plans = kept
    }
}

/// 失败项勾选依赖闭包计算器（1:1 复刻自 Android `TaskModels.kt` 的 `FailedRetry`）：
/// 勾选失败的 move/artwork 时自动连带勾选未完成的上游 mkdir；取消勾选 mkdir 时自动连带取消依赖它的下游项。
public enum FailedRetry {
    private static func deps(id: String, plan: ScrapePlan) -> [String] {
        guard let a = plan.actions.first(where: { $0.id == id }) else { return [] }
        return PlanSelection.dependencies(a, all: plan.actions).filter { !$0.done }.map(\.id)
    }

    private static func dependents(id: String, plan: ScrapePlan) -> [String] {
        plan.actions
            .filter { PlanSelection.dependencies($0, all: plan.actions).contains { $0.id == id } }
            .map(\.id)
    }

    public static func toggle(
        selected: Set<String>,
        ids: [String],
        on: Bool,
        failed: Set<String>,
        plan: ScrapePlan?
    ) -> Set<String> {
        var out = selected
        if on {
            for id in ids { out.insert(id) }
            if let plan {
                for id in ids {
                    for depId in deps(id: id, plan: plan) where failed.contains(depId) {
                        out.insert(depId)
                    }
                }
            }
        } else {
            for id in ids { out.remove(id) }
            if let plan {
                for id in ids {
                    for depId in dependents(id: id, plan: plan) {
                        out.remove(depId)
                    }
                }
            }
        }
        return out.intersection(failed)
    }

    /// 实际要执行的 actionId 列表：包含所选项及它们依赖的、尚未完成的前置新建文件夹（即使不在失败列表里）。
    public static func retryIds(selected: [String], plan: ScrapePlan?) -> [String] {
        guard let plan else { return selected }
        var seen = Set<String>()
        var ordered: [String] = []
        for id in selected {
            for depId in deps(id: id, plan: plan) {
                if seen.insert(depId).inserted { ordered.append(depId) }
            }
        }
        for id in selected {
            if seen.insert(id).inserted { ordered.append(id) }
        }
        return ordered
    }
}

extension PlanAction {
    func pendingArtworkURL(quality: ImageQualityOption) -> String? {
        guard let artworkUrl, !artworkUrl.isEmpty else { return nil }
        if artworkRenderConfig != nil { return artworkUrl }
        if let artworkUrlQuality { return artworkUrlQuality == quality ? artworkUrl : nil }
        // Older pending plans embedded a TMDB size in generated work posters but did not record it.
        if kind == "image", newName.lowercased() == "poster.jpg", tmdbId != nil,
           URL(string: artworkUrl)?.host?.lowercased() == "image.tmdb.org" { return nil }
        return artworkUrl
    }
}

public extension PlanAction {
    func withId(_ id: String) -> PlanAction {
        var copy = PlanAction(id: id, op: op, groupId: groupId, fileId: fileId, parentId: parentId, oldName: oldName,
            newName: newName, destParentId: destParentId, destRef: destRef, destLabel: destLabel, kind: kind,
            mediaKind: mediaKind, tmdbId: tmdbId, season: season, episode: episode, artworkUrl: artworkUrl,
            selected: selected, enabled: enabled, blocked: blocked, done: done, error: error, note: note,
            metadataSeason: metadataSeason, metadataEpisode: metadataEpisode, replaceExisting: replaceExisting,
            folderPath: folderPath, artworkUrlQuality: artworkUrlQuality, artworkRenderConfig: artworkRenderConfig,
            artworkScanState: artworkScanState, archiveTargetAccountId: archiveTargetAccountId, surplusSource: surplusSource, surplusFiles: surplusFiles,
            archiveVideoId: archiveVideoId, duplicateEvidence: duplicateEvidence)
        copy.sourceDirectoryRef = sourceDirectoryRef
        copy.complemented = complemented
        return copy
    }
}

// Presentation of a single execution attempt. The persisted counts stay authoritative
// for older records, which may have no operation snapshot.
struct TaskResult {
    enum State: Equatable {
        case running, stopped, interrupted, failed(stopped: Bool), succeeded, finishedWithSkips, noChanges
    }

    enum Stage: Equatable {
        case notStarted, running, succeeded, failed(Int), stopped, interrupted
    }

    struct Counts: Equatable {
        let total: Int
        let success: Int
        let failed: Int

        var notRun: Int { max(0, total - success - failed) }
        var remaining: Int { failed + notRun }

        init(total: Int, success: Int, failed: Int) {
            self.total = total
            self.success = success
            self.failed = failed
        }

        init(_ actions: [PlanAction]) {
            var succeeded = 0
            var failures = 0
            for action in actions {
                if TaskResult.actionSucceeded(action) { succeeded += 1 }
                if action.error != nil && !action.done { failures += 1 }
            }
            self.init(total: actions.count, success: succeeded, failed: failures)
        }
    }

    // 一项操作只计一次。同一文件的改名、移动各有独立回执。
    enum Category: String, CaseIterable {
        case video = "视频", subtitle = "字幕", nfo = "NFO", image = "海报", other = "其他操作"

        init(_ action: PlanAction) {
            if action.op == "artwork" {
                self = action.kind.hasSuffix("nfo") || action.newName.lowercased().hasSuffix(".nfo") ? .nfo : .image
            } else if action.kind == "subtitle" {
                self = .subtitle
            } else if action.kind == "file" || action.kind == "video", action.op == "rename" || action.op == "move" {
                self = .video
            } else {
                self = .other
            }
        }
    }

    enum ActionSection: String, CaseIterable, Identifiable {
        case video = "视频", subtitle = "字幕", artwork = "NFO 与海报", other = "其他操作"
        var id: Self { self }

        init(_ action: PlanAction) {
            switch Category(action) {
            case .video: self = .video
            case .subtitle: self = .subtitle
            case .nfo, .image: self = .artwork
            case .other: self = .other
            }
        }
    }

    struct Work: Identifiable {
        let group: PlanGroup
        let actions: [PlanAction]
        var id: String { group.id }
        var title: String { group.title.isEmpty ? group.folderName : group.title }
    }

    // 展开、收起和查看日志共享最近一次分组，操作或作品有变化立即从新快照取值。
    final class WorkOrder {
        private var scope: [String] = []
        private var actionIDs: [String] = []
        private var order: [(group: String, indices: [Int])] = []
        private var last: (groups: [PlanGroup], actions: [PlanAction], works: [Work])?

        func works(for run: TaskRun) -> [Work] {
            guard let plan = run.executionSnapshot, plan.accountId == run.accountId,
                  plan.id == run.planId, plan.provider == run.provider else { return [] }
            let key = [run.accountId, run.planId, run.id]
            if let last, scope == key, last.actions == plan.actions, last.groups == plan.groups {
                return last.works
            }
            if key != scope || !plan.actions.lazy.map(\.id).elementsEqual(actionIDs)
                || last?.actions.lazy.map(\.groupId).elementsEqual(plan.actions.lazy.map(\.groupId)) != true {
                scope = key
                actionIDs = plan.actions.map(\.id)
                let actions = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let indices = Dictionary(actionIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
                let sorted = ExecutionEngine.executionOrder(ids: actionIDs, actions: actions)
                var positions: [String: Int] = [:]
                order.removeAll(keepingCapacity: true)
                for id in sorted {
                    guard let index = indices[id] else { continue }
                    let group = plan.actions[index].groupId
                    if let pos = positions[group] { order[pos].indices.append(index) }
                    else {
                        positions[group] = order.count
                        order.append((group, [index]))
                    }
                }
            }
            let groups = Dictionary(plan.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let works: [Work] = order.compactMap { entry in
                guard let group = groups[entry.group], group.kind != "unmatched" else { return nil }
                return Work(group: group, actions: entry.indices.map { plan.actions[$0] })
            }
            last = (plan.groups, plan.actions, works)
            return works
        }
    }

    static func sessionCounts(runs: [TaskRun], waiting: [QueuedTaskItem]) -> Counts {
        let started = Set(runs.compactMap(\.queuedItemId))
        var seen = Set<String>()
        var total = runs.reduce(0) { $0 + $1.total }
        for item in waiting where !started.contains(item.id) && seen.insert(item.id).inserted {
            let ids = item.approval?.allowedWriteIds ?? item.actionIds
            let covered = runs.first { item.isRetry(of: $0, in: runs) }?.executionSnapshot?.actions
            if let ids, let covered {
                total += Set(ids).subtracting(covered.map(\.id)).count
            } else {
                total += ids?.count ?? item.actionCount
            }
        }
        return Counts(total: total, success: runs.reduce(0) { $0 + $1.succeeded },
                      failed: runs.reduce(0) { $0 + $1.failed })
    }

    enum Interruption: String, Codable {
        case authorization, storageFull, network, consecutiveFailures, recovery

        static func from(_ error: Error, provider: ProviderKind) -> Self? {
            if let error = error as? DriveError {
                switch error {
                case .unauthorized: return .authorization
                case .network: return .network
                case .api(let code, _) where provider == .p123 && code == 5055: return .storageFull
                case .api(let code, _) where provider == .webdav && code == 507: return .storageFull
                default: break
                }
            }
            let underlying = error as NSError
            return underlying.domain == NSURLErrorDomain && underlying.code != NSURLErrorCancelled ? .network : nil
        }
    }

    let state: State
    let counts: Counts
    let undoCompleted: Bool
    let canOfferRetry: Bool

    init(_ run: TaskRun, control: TaskControl? = nil) {
        counts = Counts(total: run.total, success: run.succeeded, failed: run.failed)
        switch run.status {
        case "running": state = .running
        case "stopped": state = counts.failed > 0 ? .failed(stopped: true) : .stopped
        case "paused" where run.interruption != nil: state = .interrupted
        case "paused" where run.message.hasPrefix("已暂停"):
            state = counts.failed > 0 ? .failed(stopped: true) : .stopped
        case "paused" where run.message.hasPrefix("独立项已完成") && counts.failed > 0:
            state = .failed(stopped: false)
        case "paused": state = .interrupted
        case "failed" where run.interruption != nil: state = .interrupted
        case "failed" where counts.failed > 0: state = .failed(stopped: false)
        case "failed": state = .interrupted
        case "done" where counts.failed > 0: state = .failed(stopped: false)
        case "done" where run.isSuccessful && counts.success == counts.total: state = .succeeded
        case "done" where counts.success > 0: state = .finishedWithSkips
        default: state = .noChanges
        }

        // 撤销后仍保留原始操作计数供日志查看，未执行项不再代表可重试。
        let undo = control?.taskId == run.id && control?.accountId == run.accountId && control?.mode == "undo"
        undoCompleted = undo && control?.state == "completed"
        switch state {
        case .stopped, .interrupted, .failed: canOfferRetry = !undo && counts.remaining > 0
        default: canOfferRetry = false
        }
    }

    func canOfferUndo(hasReversibleChanges: Bool) -> Bool {
        !undoCompleted && state != .running && counts.success > 0 && hasReversibleChanges
    }

    func stage(_ actions: [PlanAction], active: Set<String> = [], interruptedAction: String? = nil,
               stoppedAction: String? = nil) -> Stage {
        guard !actions.isEmpty else { return .notStarted }
        let stageCounts = Counts(actions)
        if stageCounts.failed > 0 { return .failed(stageCounts.failed) }
        if stageCounts.success == stageCounts.total { return .succeeded }
        if actions.contains(where: { active.contains($0.id) }) { return .running }
        if state == .interrupted, stageCounts.success > 0 || actions.contains(where: { $0.id == interruptedAction }) {
            return .interrupted
        }
        if state == .stopped || state == .failed(stopped: true),
           stageCounts.success > 0 || actions.contains(where: { $0.id == stoppedAction }) {
            return .stopped
        }
        return .notStarted
    }

    static func actionSucceeded(_ action: PlanAction) -> Bool {
        guard action.done, action.error == nil else { return false }
        // The executor counts existing assets as satisfied, but unavailable TMDB assets have no success receipt.
        return action.note?.hasPrefix("没有可用的图片 URL") != true
            && action.note != "TMDB 暂无该集剧照，已跳过"
    }

    static func retryActions(in plan: ScrapePlan) -> [PlanAction] {
        let pending = plan.actions.filter {
            $0.selected && $0.enabled && !$0.done && $0.blocked == nil && $0.op != "unmatched" && $0.op != "skip"
        }
        let ids = Set(FailedRetry.retryIds(selected: pending.map(\.id), plan: plan))
        return plan.actions.filter { ids.contains($0.id) && $0.enabled && !$0.done && $0.blocked == nil }
    }
}

extension ScrapePlan {
    /// 保留区移动也可能失败，两种策略都不能先把原季目录、作品目录一起搬走。
    func protectingSurplusFolders() -> ScrapePlan {
        let protected = Set(actions.filter(\.protectsSourceTree).map(\.groupId))
        guard !protected.isEmpty else { return self }
        let reserved = Set(submittedActionIds ?? [])
        var result = self
        let dropped = Set(actions.filter { action in
            guard protected.contains(action.groupId), !action.done, !reserved.contains(action.id) else { return false }
            return action.affectsSourceFolder
        }.map(\.id))
        result.actions.removeAll { dropped.contains($0.id) }
        // 不同来源在同剧归并后共用一项。历史回执和已提交的清单保持原身份。
        let batches = Dictionary(grouping: result.actions.filter(\.isSurplusEpisode), by: \.groupId)
        for i in result.groups.indices where protected.contains(result.groups[i].id) {
            result.groups[i].folderNewName = nil
            let gid = result.groups[i].id
            if let rows = batches[gid], let first = rows.first, rows.count > 1 || first.surplusFiles == nil,
               rows.allSatisfy({ !$0.done && !reserved.contains($0.id) && $0.error == nil }) {
                var summary = PlanAction.surplusSummary(groupId: gid, tmdbId: first.tmdbId,
                    files: rows.flatMap(\.surplusMembers), retain: rows.allSatisfy(\.isRetentionMove), id: first.id)
                summary.enabled = summary.enabled && rows.allSatisfy(\.enabled)
                summary.selected = summary.enabled && rows.allSatisfy(\.selected)
                result.actions.removeAll { $0.groupId == gid && $0.isSurplusEpisode }
                result.actions.append(summary)
            }
            result.groups[i].actionIds = result.actions.filter { $0.groupId == gid }.map(\.id)
        }
        return result
    }
}
