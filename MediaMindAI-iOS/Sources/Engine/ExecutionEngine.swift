import Foundation
import CryptoKit
import Observation

/// 1:1 复刻 Android `ExecPhases`：严格五阶段执行序号与中文标签。
public enum ExecPhases {
    public static let rename = 1
    public static let mkdir = 2
    public static let move = 3
    public static let artwork = 4
    public static let delete = 5
    public static let count = 5

    public static func of(_ op: String) -> Int {
        switch op {
        case "rename": return rename
        case "mkdir": return mkdir
        case "move": return move
        case "artwork": return artwork
        case "delete", "trash": return delete
        default: return count
        }
    }

    public static func label(_ phase: Int) -> String {
        switch phase {
        case rename: return "重命名"
        case mkdir: return "新建文件夹"
        case move: return "移动归位"
        case artwork: return "写入海报与 NFO"
        case delete: return "清理多余目录"
        default: return "整理中"
        }
    }
}

/// 自适应并发闸门（1:1 复刻 Android `AdaptiveConcurrencyGate.kt`：按网盘画像起步并发，命中真实风控只降不升）。
public actor AdaptiveConcurrencyGate {
    public static let defaultLevels = [6, 3, 1]

    private let levels: [Int]
    private var levelIndex = 0
    private var active = 0
    public private(set) var peakActive = 0
    private var backoffUntilNs: UInt64 = 0
    private var lastStepDownNs: UInt64 = 0

    public init(levels: [Int] = AdaptiveConcurrencyGate.defaultLevels) {
        self.levels = levels.isEmpty ? Self.defaultLevels : levels
    }

    public var currentLimit: Int { levels[levelIndex] }

    public func acquire(skipBackoff: Bool = false) async throws {
        while true {
            try Task.checkCancellation()
            if !skipBackoff {
                let now = DispatchTime.now().uptimeNanoseconds
                if backoffUntilNs > now {
                    let wait = min(backoffUntilNs - now, 250_000_000)
                    do {
                        defer { ExecutionMetrics.current?.record(.writeBackoff, since: now) }
                        try await Task.sleep(nanoseconds: wait)
                    }
                    continue
                }
            }
            if active < levels[levelIndex] {
                active += 1
                if active > peakActive { peakActive = active }
                return
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
    }

    public func release() {
        active = max(0, active - 1)
    }

    public func withPermit<T>(isolation: isolated (any Actor)? = #isolation, skipBackoff: Bool = false, _ op: () async throws -> T) async throws -> T {
        try await acquire(skipBackoff: skipBackoff)
        do {
            let result = try await op()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    public func onSuccess() {
        // 策略：命中真实风控后只降不升，成功不主动回升避免二次触发频控。
    }

    /// 与写请求共用冷却时间；自动核实也等待此窗口，避免再次触发限流。
    public func postpone(backoffMs: UInt64) {
        backoffUntilNs = max(backoffUntilNs, DispatchTime.now().uptimeNanoseconds &+ backoffMs * 1_000_000)
    }

    @discardableResult
    public func onRateLimited(backoffMs: UInt64 = 1500, minStepDownGapNs: UInt64 = 1_500_000_000) -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        if lastStepDownNs == 0 || (now - lastStepDownNs) >= minStepDownGapNs {
            if levelIndex + 1 < levels.count {
                levelIndex += 1
                lastStepDownNs = now
            }
        }
        backoffUntilNs = max(backoffUntilNs, now &+ backoffMs * 1_000_000)
        return levels[levelIndex]
    }
}

/// 删除前安全扫描结果（1:1 对标 Android `ExecutionEngine.VideoScan`）。
public struct VideoScanResult: Equatable, Sendable {
    public let videos: Int
    public let complete: Bool

    public init(videos: Int, complete: Bool) {
        self.videos = videos
        self.complete = complete
    }
}

/// 1:1 逐行复刻自 Android `ExecutionEngine.kt`（981 行 / 60.3 KB）：
/// 五阶段严格排序（`executionOrder`）+ 启动 WAL 未收口拦截 + 100 项 `moveBatch` 打包与单条回退 +
/// 首项探针并发波次（`AdaptiveConcurrencyGate` 6→3→1 降档与重试）+ 可挂起冲突连带挂起（`ConflictPolicy`）+
/// 连续失败熔断（5 次自动暂停）+ 重复保留区强哈希复核 + 删除前有界 BFS 视频扫描（`countVideosBounded`）+
/// `IdRemap` WebDAV 路径重映射 + `PlanStore` / `HistoryStore` / `TaskQueue` 全链路闭环。
@MainActor
@Observable
public final class ExecutionEngine {
    public static let shared = ExecutionEngine()

    public nonisolated static let execOps: Set<String> = ["rename", "mkdir", "move", "artwork", "delete", "trash"]
    public nonisolated static let maxConsecutiveFails = 5
    public nonisolated static let settleDelayNs: UInt64 = 1_200_000_000
    public nonisolated static let uploadRetryDelaysNs: [UInt64] = [2_000_000_000, 5_000_000_000]
    public nonisolated static let recoveryRetryDelaysMs: [UInt64] = [2_000, 5_000]
    public nonisolated static let deleteTooBigMessage = "文件夹太大，未检查完，已跳过删除"

    private nonisolated static let sequentialMoveKinds: Set<String> = [
        "folder", "disc_folder", "cleanup",
        LibraryDestination.kind,
        AdaptiveDirectoryPlanner.kindAdaptiveMove,
        DuplicateRetentionPlanner.kindRetentionDuplicate,
    ]

    public private(set) var currentRun: TaskRun?
    public private(set) var isRunning = false
    public private(set) var currentPhase: Int? = nil
    public var isPaused = false
    public private(set) var isRollingBack = false
    public private(set) var rollbackMessage: String?
    public private(set) var lastPeakConcurrency: Int = 0
    public private(set) var lastConcurrencyLimit: Int = 0

    private var activeTask: Task<Void, Never>?
    private var stopRequested = false
    public private(set) var lastStartError: String?
    public var driveResolver: (@MainActor (String) -> (any CloudDrive)?)?

    private init() {}

    public func pause() {
        isPaused = true
    }

    public func resume() {
        isPaused = false
    }

    public func stop() {
        stopRequested = true
        isPaused = false
    }

    /// 发出温和停止信号并等待在途单步云端写入自然落盘退出（不强杀在途网络请求，避免 WAL 变 uncertain 阻塞撤销）。
    public func stopAndWait() async {
        stopRequested = true
        isPaused = false
        if let task = activeTask {
            await task.value
            if activeTask == nil {
                isRunning = false
                isPaused = false
                BackgroundTaskManager.shared.end()
            }
        }
    }

    /// Wait for a specific attempt to release its in-flight writes before manual verification.
    func waitForAttemptToFinish(_ taskId: String) async {
        guard currentRun?.id == taskId, let task = activeTask else { return }
        await task.value
    }

    /// 若当前已有任务运行，则自动加入 TaskQueue 排队等待；否则立即开始执行。
    public nonisolated static func executableActionIds(plan: ScrapePlan, requested: [String]? = nil) -> [String] {
        let byId = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let awaitingReview = Set(plan.groups.filter(\.needsManualMatchReview).map(\.id))
        var seen = Set<String>()
        return (requested ?? plan.actions.filter { $0.selected && !(plan.submittedActionIds ?? []).contains($0.id) }.map(\.id)).filter { id in
            guard seen.insert(id).inserted, let action = byId[id] else { return false }
            return !awaitingReview.contains(action.groupId) && PlanSelection.executable(action) && execOps.contains(action.op)
        }
    }

    nonisolated static func reusableDirectoryIds(plan: ScrapePlan, runIds: Set<String>, wal: ReversibleWalStore = .shared) -> Set<String> {
        // 新计划不能查询整个账号：分类 mkdir 的 ID 可能在不同计划中相同。
        guard !runIds.isEmpty else { return [] }
        let scannedHistory = Set(plan.scanPriorRunIds ?? [])
        let rows = wal.appliedRecords(accountId: plan.accountId, actionIds: Set(plan.actions.map(\.id)), taskIds: runIds)
            .filter { !scannedHistory.contains($0.taskId) }
        return reusableDirectoryIds(in: rows)
    }

    private nonisolated static func reusableDirectoryIds(in rows: [ReversibleWalRecord]) -> Set<String> {
        Set(rows.compactMap { reusableDirectory($0, in: rows) == nil ? nil : $0.actionId })
    }

    private nonisolated static func reusableDirectory(_ row: ReversibleWalRecord,
                                                       in rows: [ReversibleWalRecord]) -> RemoteSnapshot? {
        guard row.operation == "mkdir", let directory = row.after, !directory.id.isEmpty,
              directory.directory, row.state == "applied" || row.state == "skipped" else { return nil }
        guard row.state != "skipped", directory.name.hasPrefix(".PanScraper.New-") else { return directory }
        // 不同尝试可能复用动作 ID。临时目录只认同一次尝试中已确认的最终改名。
        return rows.first {
            $0.taskId == row.taskId && $0.accountId == row.accountId &&
            $0.actionId == row.actionId + ":finalize" && $0.state == "applied" &&
            $0.before?.id == directory.id && $0.after?.directory == true && $0.after?.id.isEmpty == false
        }?.after
    }

    /// 仅补齐所选动作的 mkdir 前置步骤；未生效的历史目录可重建，历史影片操作不扩大。
    nonisolated static func preparedExecution(plan: ScrapePlan, actionIds: [String], appliedDirectoryIds: Set<String>,
                                              renameOnlyGroupIds: Set<String>? = nil, alreadyApprovedRenames: [PlanAction] = []) throws
        -> (plan: ScrapePlan, actionIds: [String], scopeIds: Set<String>, renameFolders: [String: RenameOnlyScope.Folder]) {
        var byId = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var visiting = Set<String>(), visited = Set<String>(), ordered: [String] = []
        func visit(_ id: String) throws {
            guard !visited.contains(id) else { return }
            guard var action = byId[id] else { throw DriveError.invalidInput("目录依赖已变化，请重新扫描确认") }
            if AdaptiveDirectoryPlanner.isManagedArchiveAction(action), action.archiveTargetAccountId != plan.accountId {
                throw DriveError.invalidInput(AdaptiveDirectoryPlanner.unverifiedTargetMessage)
            }
            if action.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove,
               let group = plan.groups.first(where: { $0.id == action.groupId }),
               let season = group.standaloneSeason, action.season != season {
                throw DriveError.invalidInput("旧计划的单季归档缺少作品目录，请重新扫描后再执行")
            }
            if action.op == "mkdir" && appliedDirectoryIds.contains(id) { visited.insert(id); return }
            guard visiting.insert(id).inserted else { throw DriveError.invalidInput("目录依赖循环，请重新扫描确认") }
            guard action.enabled && action.blocked == nil else { throw DriveError.invalidInput("所选操作依赖的目录已禁用或待确认，请检查策略") }
            if let dependency = PlanSelection.dependencyOf(action, all: plan.actions) {
                try visit(dependency.id)
                // 旧计划的唯一同组目录在执行前固定成引用。后续批处理、回放和重试都只认这个目录。
                if action.destRef == nil {
                    action.destRef = dependency.id
                    byId[id] = action
                }
            } else if action.destRef != nil && action.destParentId == nil {
                throw DriveError.invalidInput("缺少目录依赖，请重新扫描确认")
            }
            visiting.remove(id)
            visited.insert(id)
            if action.op == "mkdir" {
                // 撤销后 done 可能仍为 true，以当前已生效 WAL 为准。
                action.done = false
                action.selected = true
                byId[id] = action
            }
            ordered.append(id)
        }
        for id in actionIds { try visit(id) }
        for id in ordered {
            guard let action = byId[id], let video = action.archiveVideoId, action.kind != "file",
                  action.op == "move" || action.op == "artwork" else { continue }
            guard plan.actions.contains(where: {
                $0.groupId == action.groupId && $0.archiveVideoId == video && $0.kind == "file"
                    && $0.op == "move" && (visited.contains($0.id) || $0.done || (plan.submittedActionIds ?? []).contains($0.id))
            }) else {
                throw DriveError.invalidInput("请将增量归档的字幕、分集素材与对应视频一起提交")
            }
        }
        var prepared = plan
        prepared.actions = plan.actions.map { byId[$0.id] ?? $0 }
        let renameFolders = try RenameOnlyScope.validate(plan: prepared, actions: ordered.compactMap { byId[$0] },
            groupIds: renameOnlyGroupIds, alreadyApprovedRenames: alreadyApprovedRenames)
        return (prepared, ordered, visited, renameFolders)
    }

    private struct ApprovedScope: Encodable {
        let planId: String
        let accountId: String
        let provider: String
        let driveBinding: String
        let roots: [PlanRoot]
        let requestedIds: [String]
        let writeIds: [String]
        let actions: [PlanAction]
        let groups: [PlanGroup]
        let priorRecords: [ReversibleWalRecord]
    }

    nonisolated static func queueScopeDigest(plan: ScrapePlan, requestedIds: [String], writeIds: [String],
                                             scopeIds: Set<String>, driveBinding: String,
                                             priorRecords: [ReversibleWalRecord] = []) throws -> String {
        var allIds = scopeIds
        for action in plan.actions where scopeIds.contains(action.id) {
            allIds.formUnion(PlanSelection.deleteNeeds(action, all: plan.actions).map(\.id))
        }
        let scoped = plan.executionSnapshot(actionIds: allIds.sorted())
        let actionsById = Dictionary(scoped.actions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let locations = Set(scoped.actions.flatMap { action -> [String] in
            let primary = action.duplicateEvidence?.primary
            return [action.fileId, action.parentId, action.destParentId, primary?.fileId, primary?.parentFileId].compactMap { $0 }
        } + scoped.groups.compactMap(\.folderId))
        func affectsLocation(_ id: String?) -> Bool {
            guard let id, !id.isEmpty else { return false }
            return locations.contains(id) || (id.hasPrefix("/") && locations.contains {
                $0.hasPrefix(id + "/")
            })
        }
        let records = priorRecords.filter { record in
            let suffix = [":finalize", ":backup"].first(where: { record.actionId.hasSuffix($0) })
            let baseId = suffix.map { String(record.actionId.dropLast($0.count)) } ?? record.actionId
            return allIds.contains(record.actionId) || allIds.contains(baseId)
                || affectsLocation(record.before?.id) || affectsLocation(record.after?.id)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let scope = ApprovedScope(planId: plan.id, accountId: plan.accountId, provider: plan.provider,
            driveBinding: driveBinding, roots: plan.roots, requestedIds: requestedIds, writeIds: writeIds,
            actions: allIds.sorted().compactMap { actionsById[$0] }, groups: scoped.groups,
            priorRecords: records)
        return SHA256.hash(data: try encoder.encode(scope)).map { String(format: "%02x", $0) }.joined()
    }

    // The live action can contribute completion state. The original attempt supplies its artwork output.
    nonisolated static func retryPlan(_ plan: ScrapePlan, captured: ScrapePlan, actionIds: [String]) throws -> ScrapePlan {
        guard captured.id == plan.id, captured.accountId == plan.accountId, captured.provider == plan.provider,
              captured.scanBinding == plan.scanBinding else {
            throw DriveError.invalidInput("重试的计划或账号已变化，请重新扫描确认")
        }
        let approved = Dictionary(captured.actions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let intended = Set(actionIds)
        let liveGroups = Dictionary(plan.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let originalGroups = Dictionary(captured.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard intended.isSubset(of: Set(plan.actions.map(\.id))) else {
            throw DriveError.invalidInput("重试的源动作已变化，请重新扫描确认")
        }
        var copy = plan
        for index in copy.actions.indices where intended.contains(copy.actions[index].id) {
            let live = copy.actions[index]
            let liveGroup = liveGroups[live.groupId]
            let originalGroup = originalGroups[live.groupId]
            let sameWork = liveGroup?.folderId == originalGroup?.folderId && liveGroup?.kind == originalGroup?.kind
                && liveGroup?.tmdbId == originalGroup?.tmdbId
            guard let original = approved[live.id], live.op == "mkdir" || sameWork,
                  approvedAction(live) == approvedAction(original) else {
                throw DriveError.invalidInput("重试动作「\(live.newName)」或目标已变化，请重新扫描确认")
            }
            copy.actions[index].artworkUrl = original.artworkUrl
            copy.actions[index].artworkUrlQuality = original.artworkUrlQuality
            copy.actions[index].artworkRenderConfig = original.artworkRenderConfig
        }
        return copy
    }

    private nonisolated static func approvedAction(_ action: PlanAction) -> PlanAction {
        var copy = action
        copy.selected = true
        copy.done = false
        copy.error = nil
        copy.note = nil
        copy.artworkUrl = nil
        copy.artworkUrlQuality = nil
        copy.artworkRenderConfig = nil
        return copy
    }

    private struct Submission {
        let plan: ScrapePlan
        let originalIds: [String]
        let requestedIds: [String]
        let scopeIds: Set<String>
        let priorRecords: [ReversibleWalRecord]
        let renameFolders: [String: RenameOnlyScope.Folder]
        let renameOnlyGroupIds: Set<String>

        func approval(driveBinding: String) throws -> QueuedExecutionApproval {
            let digest = try ExecutionEngine.queueScopeDigest(plan: plan, requestedIds: originalIds,
                writeIds: requestedIds, scopeIds: scopeIds, driveBinding: driveBinding, priorRecords: priorRecords)
            return QueuedExecutionApproval(scopeDigest: digest, policySnapshot: plan.policySnapshot)
        }
    }

    private func prepareSubmission(plan: ScrapePlan, requested: [String]?, retryOfRunId: String?,
                                   approved: QueuedExecutionApproval? = nil) throws -> Submission {
        let history = PlanAndTaskStore.shared.tasks
        let reserved = PlanAndTaskStore.shared.reservedActionIds(planId: plan.id)
        let initialIds = Self.executableActionIds(plan: plan, requested: requested).filter {
            retryOfRunId != nil || !reserved.contains($0)
        }
        guard !initialIds.isEmpty else {
            throw DriveError.invalidInput("没有可执行的操作，请在预览中检查勾选、策略和待手动识别项")
        }
        if approved != nil && retryOfRunId == nil {
            let selected = Set(plan.actions.filter(\.selected).map(\.id))
            guard Set(initialIds).isSubset(of: selected) else {
                throw DriveError.invalidInput("原排队勾选状态已变化")
            }
        }
        var source = retryOfRunId == nil
            ? plan.withPolicySnapshot(approved?.policySnapshot ?? .capture(accountId: plan.accountId))
            : plan
        let priorRunIds = Set(history.filter { $0.planId == plan.id && $0.accountId == plan.accountId }.map(\.id))
            .union(plan.executionRunIds ?? [])
        let excluded = Set(plan.scanPriorRunIds ?? [])
        let rows = priorRunIds.isEmpty ? [] : ReversibleWalStore.shared.appliedRecords(accountId: plan.accountId,
            actionIds: Set(plan.actions.map(\.id)), taskIds: priorRunIds).filter { !excluded.contains($0.taskId) }
        let applied = Self.reusableDirectoryIds(in: rows)
        var needed = initialIds
        var parentAttempt: TaskRun?
        if let retryOfRunId {
            guard requested != nil else { throw DriveError.invalidInput("缺少重试动作范围，请重新确认") }
            if let parent = history.first(where: { $0.id == retryOfRunId }) {
                guard let captured = parent.executionSnapshot else {
                    throw DriveError.invalidInput("旧任务缺少原执行范围，请重新扫描确认")
                }
                source = try Self.retryPlan(source, captured: captured, actionIds: initialIds)
                parentAttempt = parent
                // An interrupted attempt can have terminal WAL entries ahead of its saved UI state.
                let completed = Set(rows.filter {
                    $0.taskId == retryOfRunId && $0.operation != "mkdir" && $0.after != nil
                }.map(\.actionId))
                needed.removeAll { completed.contains($0) }
            } else if approved == nil {
                throw DriveError.invalidInput("找不到原执行记录，请重新扫描确认")
            }
        }
        let priorSnapshot = parentAttempt?.executionSnapshot
        let renameOnlyGroups = priorSnapshot?.renameOnlyGroupIds ?? source.renameOnlyGroupIds
        let appliedRenameIds = Set(rows.filter { $0.operation == "rename" && $0.state == "applied" }.map(\.actionId))
        let approvedRenames = priorSnapshot?.actions.filter { appliedRenameIds.contains($0.id) } ?? []
        let prepared = try Self.preparedExecution(plan: source, actionIds: needed, appliedDirectoryIds: applied,
            renameOnlyGroupIds: renameOnlyGroups, alreadyApprovedRenames: approvedRenames)
        if retryOfRunId == nil,
           source.usesClearedArchiveTarget(AppSettings.shared.archiveTargets[source.accountId], scope: prepared.scopeIds) {
            throw DriveError.invalidInput("此账号的归档目录设置已清除，请重新扫描后执行归档相关操作")
        }
        guard !prepared.actionIds.isEmpty else { throw DriveError.invalidInput("所选操作已完成，没有新的可执行操作") }
        var frozen = prepared.plan
        if let parent = parentAttempt, var captured = parent.executionSnapshot {
            captured.actions += parent.reusedDirectoryActions ?? []
            // Validate and preserve the earlier target and reused mkdir definitions after expanding dependencies.
            frozen = try Self.retryPlan(frozen, captured: captured, actionIds: prepared.scopeIds.sorted())
        } else if retryOfRunId == nil {
            frozen = frozen.freezingArtwork(actionIds: prepared.actionIds)
        }
        return Submission(plan: frozen, originalIds: initialIds, requestedIds: prepared.actionIds,
            scopeIds: prepared.scopeIds, priorRecords: rows, renameFolders: prepared.renameFolders,
            renameOnlyGroupIds: renameOnlyGroups)
    }

    func previewChanges(in plan: ScrapePlan) throws -> ExecutionChangeSummary {
        let submission = try prepareSubmission(plan: plan, requested: nil, retryOfRunId: nil)
        return ExecutionChangeSummary(plan: submission.plan, writeIds: submission.requestedIds)
    }

    @discardableResult
    public func enqueueOrStart(plan: ScrapePlan, drive: any CloudDrive, actionIds: [String]? = nil, retryOfRunId: String? = nil) -> Bool {
        guard !isRollingBack else {
            lastStartError = "正在撤销任务，请等待完成后执行"
            return false
        }
        guard plan.accountId == drive.accountId else {
            lastStartError = "当前网盘账号与计划不匹配，请重新打开预览"
            return false
        }
        if let binding = plan.scanBinding, !binding.isEmpty && binding != drive.approvalBinding {
            lastStartError = "账号凭据或端点已变化，请重新扫描确认后执行"
            return false
        }
        guard !Self.executableActionIds(plan: plan, requested: actionIds).isEmpty else {
            lastStartError = "没有可执行的操作，请在预览中检查勾选、策略和待手动识别项"
            return false
        }
        lastStartError = nil
        let history = PlanAndTaskStore.shared.tasks
        let parent = history.first { $0.id == retryOfRunId && $0.accountId == plan.accountId && $0.planId == plan.id }
        if let parent, TaskQueue.shared.items.contains(where: { $0.isRetry(of: parent, in: history) }) {
            lastStartError = "该任务已有排队中的重试，请先等待执行或移出队列"
            return false
        }
        if isRunning {
            if let parent, let current = currentRun, current.accountId == parent.accountId && current.planId == parent.planId,
               TaskRunHistory.rootId(of: current, in: history) == TaskRunHistory.rootId(of: parent, in: history) {
                lastStartError = "该任务正在执行，请等待当前尝试结束后重试"
                return false
            }
            do {
                let prepared = try prepareSubmission(plan: plan, requested: actionIds, retryOfRunId: retryOfRunId)
                let approval = try prepared.approval(driveBinding: drive.approvalBinding)
                try TaskQueue.shared.enqueueApproved(plan: prepared.plan, actionIds: prepared.originalIds, approval: approval,
                    retryOfRunId: retryOfRunId, retryRootRunId: parent.map { TaskRunHistory.rootId(of: $0, in: history) })
                return true
            } catch {
                lastStartError = "无法保存排队任务：\(error.localizedDescription)"
                return false
            }
        }
        return start(plan: plan, drive: drive, actionIds: actionIds, retryOfRunId: retryOfRunId)
    }

    /// 汇总实际 WAL 终态；中途暂停也保留已撤销项，不把暂存辅助目录算作业务操作。
    public nonisolated static func rollbackSummary(
        runId: String, errors: [String] = [], missingBackups: [MissingBackup] = [], unverifiedAssets: [UnverifiedAsset] = []
    ) -> RollbackSummary {
        let ignored: Set<String> = ["skipped", "not_applied", "substitution_output"]
        let rows = ReversibleWalStore.shared.rows(taskId: runId).filter { $0.operation != "undo_stash" && !ignored.contains($0.state) }
        let terminal: Set<String> = ["reverted", "substituted", "preserved"]
        let undone = rows.filter { terminal.contains($0.state) }.count
        let needsChoice = !missingBackups.isEmpty || !unverifiedAssets.isEmpty
        return RollbackSummary(total: rows.count, undone: undone,
            failed: needsChoice ? 0 : (errors.isEmpty ? 0 : max(1, rows.filter { ["conflict", "uncertain", "undo_prepared", "prepared"].contains($0.state) }.count)), errors: errors,
            missingBackups: missingBackups, unverifiedAssets: unverifiedAssets,
            preservedAssets: rows.filter { $0.state == "preserved" }.count)
    }

    public func rollback(
        runId: String, drive: any CloudDrive, substitutionActions: [String: PlanAction] = [:],
        acceptedSubstitutions: Set<String> = [], acceptedUnverifiedAssets: Set<String> = [],
        journal: OperationJournal? = nil
    ) async -> RollbackSummary {
        let journal = journal ?? .shared
        guard !isRollingBack,
              !isRunning || currentRun?.id == runId else {
            return RollbackSummary(total: 0, undone: 0, failed: 1, errors: ["其他任务正在执行或撤销，请等待其停止后重试"])
        }
        // 在等待正向任务结束之前占用逆向锁，阻止重入和队列启动。
        isRollingBack = true
        defer { isRollingBack = false }
        if currentRun?.id == runId { await stopAndWait() }
        rollbackMessage = "正在按逆序回滚网盘操作…"
        let walRows = ReversibleWalStore.shared.rows(taskId: runId)
        if !walRows.isEmpty {
            let tx = ReversibleTransaction(taskId: runId, drive: drive)
            // Only the recorded attempt can prove how the original material was rendered.
            let captured = PlanAndTaskStore.shared.tasks.first(where: {
                $0.id == runId && $0.accountId == drive.accountId
            })?.executionSnapshot?.actions ?? []
            let subActions = Dictionary(captured.compactMap { action -> (String, PlanAction)? in
                guard substitutionActions.isEmpty || substitutionActions[action.id] != nil else { return nil }
                return (action.id, action)
            }, uniquingKeysWith: { _, last in last })
            var messages: [String] = []
            var missing: [MissingBackup] = []
            var unverified: [UnverifiedAsset] = []
            do {
                try await tx.undo(substitutionActions: subActions, acceptedSubstitutions: acceptedSubstitutions,
                    acceptedUnverifiedAssets: acceptedUnverifiedAssets) { done, total in
                    Task { @MainActor in self.rollbackMessage = "正在逆序回滚 \(done)/\(total)…" }
                }
            } catch let choice as MissingBackupsError {
                missing = choice.files; messages = [choice.localizedDescription]
            } catch let choice as UnverifiedAssetsError {
                unverified = choice.files; messages = [choice.localizedDescription]
            } catch { messages = [error.localizedDescription] }
            let terminal: Set<String> = ["reverted", "substituted", "preserved"]
            let actual = ReversibleWalStore.shared.rows(taskId: runId)
            for row in journal.rows(forRunId: runId) where row.status == .applied {
                let related = actual.filter { $0.actionId == row.actionId || $0.actionId.hasPrefix(row.actionId + ":") }
                    .filter { $0.operation != "undo_stash" && !["skipped", "not_applied", "substitution_output"].contains($0.state) }
                if !related.isEmpty && related.allSatisfy({ terminal.contains($0.state) }) {
                    journal.markStatus(rowId: row.id, status: .undone)
                }
            }
            let summary = Self.rollbackSummary(runId: runId, errors: messages, missingBackups: missing, unverifiedAssets: unverified)
            rollbackMessage = messages.first ?? "回滚完成：已撤销 \(summary.undone) 项，其中转存保留 \(summary.preservedAssets) 项"
            return summary
        }
        let summary = await ReversibleOperations.rollback(runId: runId, drive: drive, journal: journal) { msg in
            Task { @MainActor in self.rollbackMessage = msg }
        }
        rollbackMessage = "回滚完成：已撤销 \(summary.undone) 项，失败 \(summary.failed) 项"
        return summary
    }

    // MARK: - 1. 严格五阶段执行顺序（1:1 对标 ExecutionEngine.executionOrder）

    /// ① 重命名（先目录后文件，浅层目录先于深层目录）→ ② 新建文件夹 → ③ 移动 → ④ 上传海报与 NFO → ⑤ 删除多余目录。
    public nonisolated static func executionOrder(ids: [String], actions: [String: PlanAction]) -> [String] {
        func rank(_ id: String) -> Int {
            guard let a = actions[id] else { return 99 }
            let p = ExecPhases.of(a.op)
            return p * 2 + (a.op == "rename" && a.kind != "folder" ? 1 : 0)
        }
        func depth(_ id: String) -> Int {
            guard let a = actions[id], a.op == "rename", a.kind == "folder" else { return 0 }
            return (a.fileId ?? "").filter { $0 == "/" }.count
        }
        return ids.enumerated().sorted { lhs, rhs in
            let r1 = rank(lhs.element), r2 = rank(rhs.element)
            if r1 != r2 { return r1 < r2 }
            let d1 = depth(lhs.element), d2 = depth(rhs.element)
            if d1 != d2 { return d1 < d2 }
            return lhs.offset < rhs.offset
        }.map { $0.element }
    }

    public nonisolated static func canRunConcurrently(_ action: PlanAction?) -> Bool {
        guard let a = action else { return false }
        if a.archiveVideoId != nil && a.op == "move" && a.kind != "file" { return false }
        return (a.op == "rename" || a.op == "move" || a.op == "artwork") && !sequentialMoveKinds.contains(a.kind)
    }

    public nonisolated static func labelOf(_ a: PlanAction) -> String {
        switch a.op {
        case "rename": return "改名 \(a.oldName) → \(a.newName)"
        case "mkdir": return "新建 \(a.newName)"
        case "move": return "移动 \(a.oldName) → \(a.destLabel ?? a.destParentId ?? "")"
        case "artwork": return "上传 \(a.newName)"
        case "delete", "trash": return "删除 \(a.oldName)"
        default: return a.op
        }
    }

    nonisolated public static func resolveDest(action: PlanAction, refs: [String: String]) -> String? {
        if let dp = action.destParentId, !dp.isEmpty { return dp }
        guard let ref = action.destRef, !ref.isEmpty, let hit = refs["action:\(ref)"], !hit.isEmpty else { return nil }
        return hit
    }

    nonisolated static func unresolvedMoves(_ actions: [PlanAction], refs: [String: String]) -> Set<String> {
        Set(actions.compactMap { action in
            guard action.op == "move", !action.done, action.enabled,
                  action.kind != DuplicateRetentionPlanner.kindRetentionDuplicate,
                  resolveDest(action: action, refs: refs) == nil else { return nil }
            return action.id
        })
    }

    /// 删除前有界 BFS 视频计数（1:1 对标 Android `countVideosBounded`：超过层级/条目/目录上限立即返回 complete=false 拒绝删除）。
    public nonisolated static func countVideosBounded(
        drive: any CloudDrive,
        folderId: String,
        maxDepth: Int = 8,
        maxEntries: Int = 5_000,
        maxDirs: Int = 300
    ) async throws -> VideoScanResult {
        var videos = 0
        var entries = 0
        var dirs = 0
        var frontier: [String] = [folderId]
        var depth = 0
        while !frontier.isEmpty {
            if depth > maxDepth { return VideoScanResult(videos: videos, complete: false) }
            var next: [String] = []
            for dir in frontier {
                dirs += 1
                if dirs > maxDirs { return VideoScanResult(videos: videos, complete: false) }
                let kids = try await drive.list(folderId: dir)
                entries += kids.count
                if entries > maxEntries { return VideoScanResult(videos: videos, complete: false) }
                for k in kids {
                    if k.isDir {
                        next.append(k.fileId)
                    } else if MediaParser.isVideo(k.fileName) {
                        videos += 1
                    }
                }
            }
            frontier = next
            depth += 1
        }
        return VideoScanResult(videos: videos, complete: true)
    }

    /// 在创建尝试、预留动作或收口旧暂停记录之前完成同步启动检查。
    private func startBlockReason(plan: ScrapePlan, drive: any CloudDrive) -> String? {
        guard plan.accountId == drive.accountId else { return "当前网盘账号与计划不匹配，请重新打开预览" }
        if !drive.approvalBinding.isEmpty,
           AccountStore.shared.approvalBinding(for: drive.accountId) != drive.approvalBinding {
            return "账号凭据或服务器地址已变更，为防止误操作已中止执行，请重新扫描确认"
        }
        if ReversibleWalStore.shared.hasStorageCorruption {
            return ReversibleWalStore.shared.lastStorageError ?? "可逆日志已损坏，已阻止写入以保护历史记录"
        }
        let accountRuns = Set(PlanAndTaskStore.shared.tasks.filter { $0.accountId == plan.accountId }.map(\.id))
        let journalRows = OperationJournal.shared.uncertainRows().filter { accountRuns.contains($0.runId) }
        let walRows = ReversibleWalStore.shared.uncertainRecords().filter { $0.accountId.isEmpty || $0.accountId == plan.accountId }
        if !journalRows.isEmpty || !walRows.isEmpty {
            if journalRows.contains(where: { $0.status == .undoPrepared }) || walRows.contains(where: { $0.state == "undo_prepared" }) {
                return "存在撤销中断的操作，请先在任务中心核实日志后再继续"
            }
            let count = JournalReconciler.pendingActionCount(journal: journalRows, wal: walRows)
            return "存在 \(count) 条待核实的云盘操作，已拦截写入"
        }
        return nil
    }

    @discardableResult
    func startQueued(_ item: QueuedTaskItem, plan: ScrapePlan, drive: any CloudDrive) -> Bool {
        guard !isRunning && !isRollingBack else { return false }
        if PlanAndTaskStore.shared.tasks.contains(where: {
            $0.queuedItemId == item.id && $0.planId == item.planId && $0.accountId == item.accountId
        }) {
            // The attempt has already been persisted. A crash before queue cleanup must not run it again.
            TaskQueue.shared.remove(id: item.id)
            lastStartError = nil
            return true
        }
        guard item.planId == plan.id, item.accountId == plan.accountId, item.provider == plan.provider,
              item.actionIds != nil, item.approval != nil else {
            lastStartError = "此排队任务缺少可核验的确认记录，请移出队列后重新预览提交"
            return false
        }
        guard start(plan: plan, drive: drive, actionIds: item.actionIds, retryOfRunId: item.retryOfRunId,
                    retryRootRunId: item.retryRootRunId, queuedItem: item) else { return false }
        TaskQueue.shared.remove(id: item.id)
        return true
    }

    // MARK: - 2. 完整五阶段批处理状态机（1:1 对标 ExecutionEngine.run）

    @discardableResult
    public func start(
        plan: ScrapePlan,
        drive: any CloudDrive,
        actionIds: [String]? = nil,
        skipDelaysForTest: Bool = false,
        retryOfRunId: String? = nil,
        retryRootRunId: String? = nil,
        queuedItem: QueuedTaskItem? = nil
    ) -> Bool {
        guard !isRunning else { return false }
        guard !isRollingBack else {
            lastStartError = "正在撤销任务，请等待完成后执行"
            return false
        }
        if let binding = plan.scanBinding, !binding.isEmpty && binding != drive.approvalBinding {
            lastStartError = "账号凭据或端点已变化，请重新扫描确认后执行"
            return false
        }
        if let reason = startBlockReason(plan: plan, drive: drive) {
            lastStartError = reason
            return false
        }
        let prepared: Submission
        do {
            prepared = try prepareSubmission(plan: plan, requested: actionIds,
                retryOfRunId: retryOfRunId, approved: queuedItem?.approval)
            if let queuedItem {
                guard let saved = queuedItem.approval,
                      try prepared.approval(driveBinding: drive.approvalBinding) == saved else {
                    throw DriveError.invalidInput("确认后的动作、目标或目录依赖已变化")
                }
            }
        } catch {
            lastStartError = queuedItem == nil ? error.localizedDescription
                : "排队范围无法核验，请移出队列后重新确认。\(error.localizedDescription)"
            return false
        }
        lastStartError = nil
        let runId = String(UUID().uuidString.prefix(8).lowercased())
        let requestedIds = prepared.requestedIds
        let preparedPlan = prepared.plan
        var run = TaskRun(
            id: runId,
            planId: preparedPlan.id,
            accountId: preparedPlan.accountId,
            provider: preparedPlan.provider,
            sourceLabel: preparedPlan.roots.map(\.name).joined(separator: "、"),
            status: "running",
            total: requestedIds.count,
            completed: 0,
            succeeded: 0,
            failed: 0,
            message: "正在准备执行…",
            startedAt: Date(),
            finishedAt: nil,
            errors: []
        )
        var executionSnapshot = preparedPlan.executionSnapshot(actionIds: requestedIds)
        for index in executionSnapshot.groups.indices {
            let group = executionSnapshot.groups[index]
            var policy = group.policyOverride ?? PolicyOverride()
            policy.renameOnly = prepared.renameOnlyGroupIds.contains(group.id) ? true : nil
            executionSnapshot.groups[index].policyOverride = policy == PolicyOverride() ? nil : policy
        }
        run.executionSnapshot = executionSnapshot
        let reusedIds = prepared.scopeIds.subtracting(requestedIds)
        run.reusedDirectoryActions = preparedPlan.actions.filter { reusedIds.contains($0.id) }
        if let parent = PlanAndTaskStore.shared.tasks.first(where: {
            $0.id == retryOfRunId && $0.accountId == preparedPlan.accountId && $0.planId == preparedPlan.id
        }) {
            run.retryOfRunId = parent.id
            run.retryRootRunId = TaskRunHistory.rootId(of: parent, in: PlanAndTaskStore.shared.tasks)
        } else if let parentId = retryOfRunId, let root = retryRootRunId,
                  !PlanAndTaskStore.shared.tasks.contains(where: { $0.id == parentId }) {
            // 队列已在提交时核对账号及计划；父记录删除后仍保留明确链路。
            run.retryOfRunId = parentId
            run.retryRootRunId = root
        }
        run.queuedItemId = queuedItem?.id
        let plan: ScrapePlan
        do {
            plan = try PlanAndTaskStore.shared.registerExecution(run, plan: preparedPlan, requested: requestedIds)
        } catch {
            lastStartError = "执行快照无法保存，任务未启动：\(error.localizedDescription)"
            return false
        }
        isRunning = true
        currentPhase = nil
        isPaused = false
        stopRequested = false
        BackgroundTaskManager.shared.begin()
        if run.retryOfRunId != nil {
            let pausedAttempts = TaskRunHistory.attempts(for: run, in: PlanAndTaskStore.shared.tasks).filter {
                $0.id != run.id && ($0.status == "paused" || $0.status == "running")
            }
            for var previous in pausedAttempts {
                previous.status = "stopped"
                previous.finishedAt = Date()
                previous.message = "已发起新的重试尝试，未完成项仍保留在本次历史记录中"
                PlanAndTaskStore.shared.saveTask(previous)
            }
        }
        currentRun = run

        let metrics = ExecutionMetrics()
        activeTask = ExecutionMetrics.$current.withValue(metrics) { Task {
            let profile = DriveRateProfile.forDrive(drive)
            let gate = AdaptiveConcurrencyGate(levels: profile.writeConcurrencyLevels)
            let journal = OperationJournal.shared

            var updatedPlan = plan
            var planActions = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            let planGroups = Dictionary(plan.groups.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            let ordered = Self.executionOrder(ids: requestedIds, actions: planActions)

            // 启动前检查全部通过后，清理本轮待执行项的旧错误并从历史已生效 WAL 重建 mkdirRefs 与 idRemap（保证失败子集重试可找到前置目录与改名后路径）
            for rid in ordered {
                if var a = planActions[rid], !a.done {
                    a.error = nil
                    planActions[rid] = a
                    if let idx = updatedPlan.actions.firstIndex(where: { $0.id == rid }) {
                        updatedPlan.actions[idx].error = nil
                    }
                }
            }
            var mkdirRefs: [String: String] = [:]
            let idRemap = IdRemap(pathMode: drive.kind.idsArePaths)
            let priorApplied = prepared.priorRecords
            // 先建路径映射，再按已确认的建目录动作重建目标，不能复用未完成改名的临时目录。
            for rec in priorApplied where rec.operation == "rename" || rec.operation == "move" || rec.operation == "quarantine" || rec.operation == "backup" {
                if let oldId = rec.before?.id, let newId = rec.after?.id, !oldId.isEmpty, !newId.isEmpty {
                    idRemap.record(old: oldId, new: newId)
                }
            }
            for rec in priorApplied where rec.operation == "mkdir" {
                if let directory = Self.reusableDirectory(rec, in: priorApplied) {
                    mkdirRefs["action:\(rec.actionId)"] = idRemap.resolveOrSelf(directory.id)
                }
            }
            var newlyOkIds: [String] = []
            let priorBackups = Dictionary(priorApplied.filter { $0.operation == "backup" && $0.state == "applied" }
                .map { ($0.actionId, $0) }, uniquingKeysWith: { _, newer in newer })
            let relatedTaskIds = Set(PlanAndTaskStore.shared.tasks.filter {
                $0.planId == plan.id && $0.accountId == plan.accountId
            }.map(\.id)).union(plan.executionRunIds ?? [])
            let matchingArtwork = run.matchingArtworkRetention(relatedTaskIds: relatedTaskIds)
            let tx = ReversibleTransaction(taskId: runId, drive: drive, priorBackups: priorBackups,
                                           cancellationCheck: { Task.isCancelled })
            var settled = !ordered.contains { planActions[$0]?.op != "artwork" }
            var deferredConflicts = Set<String>()
            var deferredByDep: [String: String] = [:]
            var batchConsumed = Set<String>()
            var streak = 0
            var stoppedOnFails = false
            var stoppedEarly = false
            var recoveryPauseReason: String?

            @MainActor func syncPlanAction(_ id: String, done: Bool, error: String?, note: String? = nil, recordInHistory: Bool = true) {
                if var a = planActions[id] {
                    if done && !a.done && recordInHistory { newlyOkIds.append(id) }
                    a.done = done
                    a.error = error
                    if let note { a.note = note }
                    planActions[id] = a
                }
                if let idx = updatedPlan.actions.firstIndex(where: { $0.id == id }) {
                    updatedPlan.actions[idx].done = done
                    updatedPlan.actions[idx].error = error
                    if let note { updatedPlan.actions[idx].note = note }
                    if let snapshotIndex = run.executionSnapshot?.actions.firstIndex(where: { $0.id == id }) {
                        var captured = updatedPlan.actions[idx]
                        captured.selected = true
                        run.executionSnapshot?.actions[snapshotIndex] = captured
                    }
                }
            }

            @MainActor func recordOutcome(actionId: String, ok: Bool, skipped: Bool = false, noopNote: String? = nil, markDone: Bool = true, err: String?) {
                run.completed += 1
                if let noopNote {
                    // 禁用项 / 非执行 op / TMDB 暂无素材：不计入 newlyOkIds、不覆盖为「已存在，未覆盖」
                    streak = 0
                    if !noopNote.isEmpty {
                        syncPlanAction(actionId, done: markDone ? true : (planActions[actionId]?.done ?? false), error: nil, note: noopNote, recordInHistory: false)
                    }
                } else if ok || skipped {
                    run.succeeded += 1
                    streak = 0
                    syncPlanAction(actionId, done: markDone, error: nil, note: skipped ? "已存在，未覆盖" : nil, recordInHistory: ok && !skipped)
                } else {
                    run.failed += 1
                    if let err { run.errors.append(err) }
                    syncPlanAction(actionId, done: false, error: err, recordInHistory: false)
                    if let failed = planActions[actionId], failed.archiveVideoId != nil && (failed.op == "rename" || failed.op == "move") {
                        for dep in ConflictPolicy.dependentActionIds(conflictAction: failed, allActions: Array(planActions.values)) {
                            deferredByDep[dep] = "增量归档的前置操作未完成，已保留关联文件"
                        }
                    }
                }
                currentRun = run
            }

            @MainActor func waitIfPaused() async -> Bool {
                while isPaused && !stopRequested && !Task.isCancelled {
                    run.status = "paused"
                    run.message = "已暂停"
                    currentRun = run
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                if stopRequested || Task.isCancelled {
                    stoppedEarly = true
                    return false
                }
                if run.status == "paused" {
                    streak = 0
                    run.status = "running"
                    run.message = "继续执行…"
                    currentRun = run
                }
                return true
            }

            @MainActor func executeOne(_ act: PlanAction) async throws -> (resultId: String?, note: String?) {
                switch act.op {
                case "rename":
                    guard let rawFid = act.fileId else { throw DriveError.invalidInput("缺少 fileId") }
                    let fid = ((try? idRemap.resolve(rawFid)) ?? rawFid)
                    let resolvedParent: String?
                    if let rawParent = act.parentId ?? plan.scanParents?[rawFid] ?? plan.roots.first(where: { $0.folderId == rawFid })?.parentId {
                        resolvedParent = idRemap.resolveOrSelf(rawParent)
                    } else if drive.kind.idsArePaths {
                        resolvedParent = DrivePaths.parentOf(fid)
                    } else {
                        resolvedParent = try await drive.parentIdOf(fileId: fid)
                    }
                    guard let safeParent = resolvedParent else {
                        throw DriveError.invalidInput("缺少原父目录，无法记录可撤销重命名操作")
                    }
                    if let folder = prepared.renameFolders[act.id] {
                        try await folder.verify(drive: drive) { idRemap.resolveOrSelf($0) }
                    }
                    let newId = try await tx.rename(action: act.id, id: fid, parent: safeParent, name: act.newName)
                    idRemap.record(old: fid, new: newId)
                    idRemap.record(old: rawFid, new: newId)
                    return (newId, nil)

                case "mkdir":
                    if act.destRef != nil && Self.resolveDest(action: act, refs: mkdirRefs) == nil {
                        throw DriveError.invalidInput("上级文件夹还没建好")
                    }
                    let resolvedParent = Self.resolveDest(action: act, refs: mkdirRefs) ?? act.parentId ?? drive.rootId
                    let parent = idRemap.resolveOrSelf(resolvedParent)
                    let createdId = try await tx.mkdir(action: act.id, parent: parent, name: act.newName)
                    mkdirRefs["action:\(act.id)"] = createdId
                    return (createdId, nil)

                case "move":
                    guard let rawFid = act.fileId else { throw DriveError.invalidInput("缺少 fileId") }
                    let fid = ((try? idRemap.resolve(rawFid)) ?? rawFid)
                    let parent = act.parentId.map { idRemap.resolveOrSelf($0) }
                    let resolvedMoveParent: String?
                    if let safeParent = parent {
                        resolvedMoveParent = safeParent
                    } else if drive.kind.idsArePaths {
                        resolvedMoveParent = DrivePaths.parentOf(fid)
                    } else {
                        resolvedMoveParent = try await drive.parentIdOf(fileId: fid)
                    }
                    if act.kind == DuplicateRetentionPlanner.kindRetentionDuplicate {
                        let group = planGroups[act.groupId]
                        let title = (group?.title.isEmpty == false ? group?.title : group?.folderName) ?? act.oldName
                        let rec = try await DuplicateRetentionPlanner.moveVerifiedCopy(
                            action: act, workTitle: title, ops: tx, remap: idRemap, prior: priorApplied)
                        idRemap.record(old: rec.originalFileId, new: rec.retentionFileId)
                        idRemap.record(old: rawFid, new: rec.retentionFileId)
                        return (rec.retentionFileId, "已移入重复保留区")
                    }
                    guard let rawDest = Self.resolveDest(action: act, refs: mkdirRefs) else {
                        throw DriveError.invalidInput("目标文件夹还没建好")
                    }
                    let dest = idRemap.resolveOrSelf(rawDest)
                    guard let safeParent = resolvedMoveParent else {
                        throw DriveError.invalidInput("缺少原父目录，无法记录可撤销移动操作")
                    }
                    let newId = try await tx.move(action: act.id, id: fid, parent: safeParent, dest: dest,
                        validateDestination: { try TVArchiveMerger.verifyMove(act, entries: $0) })
                    idRemap.record(old: fid, new: newId)
                    idRemap.record(old: rawFid, new: newId)
                    return (newId, nil)

                case "artwork":
                    let rawDest: String?
                    if let ref = act.destRef {
                        rawDest = mkdirRefs["action:\(ref)"]
                    } else {
                        rawDest = act.destParentId ?? act.parentId
                    }
                    guard let rawDest else {
                        throw DriveError.invalidInput("目标文件夹 \(act.destLabel ?? "") 还没建好")
                    }
                    let dest = idRemap.resolveOrSelf(rawDest)
                    let grp = planGroups[act.groupId]
                    let kind = act.mediaKind ?? (grp?.kind == "tv" || grp?.kind == "movie" ? grp?.kind : nil) ?? "tv"
                    let title = grp?.kind == "collection" ? (act.destLabel ?? "电影") : ((grp?.title.isEmpty == false ? grp?.title : nil) ?? "影视作品")
                    let root = grp?.kind == "collection" ? dest : (grp?.folderId.map { idRemap.resolveOrSelf($0) } ?? dest)
                    let yrPart = (grp?.year.isEmpty == false) ? " (\(grp!.year))" : ""
                    let tid = act.tmdbId ?? grp?.tmdbId
                    let scope = AssetBackupScope(
                        rootId: root,
                        workKey: tid.map { "\(kind):\($0)" } ?? "\(kind):\(act.groupId)",
                        workLabel: "\(String(title.prefix(48)))\(yrPart) [\(kind)-tmdb-\(tid ?? 0)]",
                        locationLabel: dest == root ? "根目录" : (act.destLabel ?? (act.season.map { String(format: "Season %02d", $0) } ?? "子目录-\(String(dest.suffix(8)))"))
                    )
                    let created = try await tx.upload(
                        action: act.id,
                        parent: dest,
                        name: act.newName,
                        replaceExisting: act.replaceExisting,
                        backupScope: scope
                    ) {
                        try await ArtworkFetcher.shared.contentFor(action: act, config: act.artworkRenderConfig)
                    }
                    return (nil, created ? nil : "已存在")

                case "delete", "trash":
                    if let blocked = act.blocked { throw DriveError.invalidInput(blocked) }
                    guard let rawFid = act.fileId else { throw DriveError.invalidInput("缺少 fileId") }
                    let fid = ((try? idRemap.resolve(rawFid)) ?? rawFid)
                    if act.kind != "file" {
                        let unmet = PlanSelection.deleteNeeds(act, all: Array(planActions.values)).filter { !$0.done || $0.error != nil }
                        if !unmet.isEmpty {
                            throw DriveError.invalidInput("仍有 \(unmet.count) 个视频或字幕未移出，为安全起见未删除")
                        }
                        let scan = try await Self.countVideosBounded(drive: drive, folderId: fid)
                        if !scan.complete { throw DriveError.invalidInput(Self.deleteTooBigMessage) }
                        if scan.videos > 0 {
                            throw DriveError.invalidInput("文件夹里还有 \(scan.videos) 个视频（可能移动没成功），为安全起见未删除")
                        }
                    }
                    let resolvedDelParent: String?
                    if let rawParent = act.parentId {
                        resolvedDelParent = idRemap.resolveOrSelf(rawParent)
                    } else if drive.kind.idsArePaths {
                        resolvedDelParent = DrivePaths.parentOf(fid)
                    } else {
                        resolvedDelParent = try await drive.parentIdOf(fileId: fid)
                    }
                    guard let safeParent = resolvedDelParent else {
                        throw DriveError.invalidInput("缺少原父目录，无法移入可恢复暂存目录")
                    }
                    let moved = try await tx.quarantine(action: act.id, id: fid, parent: safeParent)
                    idRemap.record(old: fid, new: moved)
                    return (moved, "已移入可恢复暂存目录")

                default:
                    return (nil, "跳过")
                }
            }

            // 已确认完整终态只补本地映射／登记；停止或其他项暂停后也不能漏计真实成功。
            @MainActor func confirmedOutcome(_ act: PlanAction) -> (resultId: String?, note: String?)? {
                guard let row = ReversibleWalStore.shared.find(taskId: runId, actionId: act.id),
                      row.accountId == drive.accountId, ["applied", "skipped"].contains(row.state), var after = row.after else { return nil }
                if act.op == "artwork", row.state == "skipped" { return (nil, "已存在") }
                if act.op == "mkdir", row.state != "skipped" {
                    guard let finalized = ReversibleWalStore.shared.find(taskId: runId, actionId: act.id + ":finalize"),
                          finalized.state == "applied", let final = finalized.after else { return nil }
                    after = final
                }
                guard !after.id.isEmpty else { return nil }
                if act.kind == DuplicateRetentionPlanner.kindRetentionDuplicate {
                    do { _ = try RetentionZoneEngine.shared.confirmAppliedMove(taskId: runId, actionId: act.id, accountId: drive.accountId) }
                    catch {
                        recoveryPauseReason = "云端移动已确认，保留区登记尚未完成，任务已暂停：" + error.localizedDescription
                        return nil
                    }
                }
                if act.op == "mkdir" {
                    mkdirRefs["action:\(act.id)"] = after.id
                } else if act.op != "artwork" {
                    if let before = row.before { idRemap.record(old: before.id, new: after.id) }
                    if let original = act.fileId { idRemap.record(old: original, new: after.id) }
                }
                return (act.op == "artwork" ? nil : after.id, row.state == "skipped" ? "已存在" : nil)
            }

            // 只在单项退出或整个波次已收齐后进入；此时本 run 没有在途写请求。
            @MainActor func recover<T>(initial: Result<T, Error>, label: String, requiresIntent: String? = nil,
                                        operation: @MainActor () async throws -> T) async -> Result<T, Error> {
                var outcome = initial
                func recoverable(_ error: Error) -> Bool {
                    if error is CancellationError || error is ArtworkUnavailableError { return false }
                    if RateLimitDetector.isRateLimitError(error) || ReversibleWalStore.shared.hasUncertain(taskId: runId) { return true }
                    if case DriveError.network = error { return true }
                    return (error as NSError).domain == NSURLErrorDomain
                }
                // 保留区旧目录准备会直接调用网盘：尚无可逆意图时不能猜测重发整个组合操作。
                if case .failure(let error) = outcome, recoverable(error), let id = requiresIntent,
                   ReversibleWalStore.shared.find(taskId: runId, actionId: id) == nil {
                    recoveryPauseReason = "保留区目录准备结果尚无法核实，任务已暂停，请检查日志后继续"
                    return outcome
                }
                for (index, delay) in Self.recoveryRetryDelaysMs.enumerated() {
                    guard case .failure(let error) = outcome, recoverable(error),
                          !stopRequested && !Task.isCancelled && recoveryPauseReason == nil else { return outcome }
                    let delayMs = skipDelaysForTest ? 0 : delay
                    if RateLimitDetector.isRateLimitError(error) {
                        let limit = await gate.onRateLimited(backoffMs: delayMs)
                        run.message = "云盘限流，已降至 \(limit) 并发，等待后恢复（\(index + 1)/2）· \(label)"
                    } else {
                        await gate.postpone(backoffMs: delayMs)
                        run.message = "等待后自动核实云端状态（\(index + 1)/2）· \(label)"
                    }
                    currentRun = run
                    do {
                        if ReversibleWalStore.shared.hasUncertain(taskId: runId) {
                            _ = try await gate.withPermit(skipBackoff: skipDelaysForTest) {
                                guard !self.stopRequested && !Task.isCancelled, await waitIfPaused() else { throw CancellationError() }
                                return await JournalReconciler.reconcileForwardAutomatically(taskId: runId, drive: drive, matchingArtwork: matchingArtwork)
                            }
                            guard !stopRequested && !Task.isCancelled else { return .failure(CancellationError()) }
                            if ReversibleWalStore.shared.hasUncertain(taskId: runId) { continue }
                        }
                        guard !stopRequested && !Task.isCancelled else { return .failure(CancellationError()) }
                        run.message = "正在恢复操作（\(index + 1)/2）· \(label)"
                        currentRun = run
                        // 完整入口回放已生效子步骤，补齐 mkdirRefs / idRemap；仅未生效步骤会重新写入。
                        let result = try await gate.withPermit(skipBackoff: skipDelaysForTest) {
                            guard !self.stopRequested && !Task.isCancelled, await waitIfPaused() else { throw CancellationError() }
                            return try await operation()
                        }
                        return .success(result)
                    } catch { outcome = .failure(error) }
                }
                if case .failure(let error) = outcome, recoverable(error), !stopRequested && !Task.isCancelled {
                    recoveryPauseReason = ReversibleWalStore.shared.hasUncertain(taskId: runId)
                        ? "自动核实两次后仍无法确认云端状态，任务已暂停，请检查相关日志"
                        : "等待并重试两次后仍未恢复，任务已暂停，可稍后继续"
                }
                return outcome
            }

            @MainActor func runSingleAction(_ id: String) async {
                guard !stopRequested && !Task.isCancelled else { return }
                guard let act = planActions[id] else {
                    recordOutcome(actionId: id, ok: false, noopNote: "", err: nil)
                    return
                }
                if act.done || !act.enabled || !Self.execOps.contains(act.op) {
                    recordOutcome(actionId: id, ok: false, noopNote: "", err: nil)
                    return
                }
                if let depReason = deferredByDep[id] {
                    recordOutcome(actionId: id, ok: false, err: depReason)
                    run.message = "已挂起依赖项：\(Self.labelOf(act))"
                    currentRun = run
                    return
                }

                let phase = ExecPhases.of(act.op)
                run.message = "\(ExecPhases.label(phase)) · \(Self.labelOf(act))"
                currentRun = run

                let resolvedDest = Self.resolveDest(action: act, refs: mkdirRefs).map { idRemap.resolveOrSelf($0) }
                let row = journal.prepare(
                    runId: runId, actionId: act.id, op: act.op, kind: act.kind,
                    fileId: act.fileId.map { idRemap.resolveOrSelf($0) },
                    parentId: act.parentId.map { idRemap.resolveOrSelf($0) },
                    destParentId: resolvedDest,
                    oldName: act.oldName, newName: act.newName
                )

                var outcome: Result<(resultId: String?, note: String?), Error>
                do {
                    let r = try await gate.withPermit(skipBackoff: skipDelaysForTest) {
                        try await executeOne(act)
                    }
                    outcome = .success(r)
                } catch {
                    outcome = .failure(error)
                }

                if case .failure = outcome, let confirmed = confirmedOutcome(act) { outcome = .success(confirmed) }
                outcome = await recover(initial: outcome, label: Self.labelOf(act),
                    requiresIntent: act.kind == DuplicateRetentionPlanner.kindRetentionDuplicate ? act.id : nil) {
                    try await executeOne(act)
                }
                if case .failure = outcome, let confirmed = confirmedOutcome(act) { outcome = .success(confirmed) }

                // 数据源确实无此素材（如 TMDB 暂无单集剧照）：记为跳过，标已完成但不计入历史、不重试、不计失败
                if case .failure(let err) = outcome, err is ArtworkUnavailableError {
                    await gate.onSuccess()
                    journal.markSkipped(rowId: row.id, error: err.localizedDescription)
                    recordOutcome(actionId: act.id, ok: false, noopNote: err.localizedDescription, markDone: true, err: nil)
                    return
                }

                // 海报 / NFO 上传失败退避重试（2s -> 5s）；若 WAL 已存在 uncertain/prepared 行则严禁重试
                if case .failure = outcome, act.op == "artwork", !stopRequested, recoveryPauseReason == nil,
                   !ReversibleWalStore.shared.hasUncertain(taskId: runId) {
                    for (idx, waitNs) in Self.uploadRetryDelaysNs.enumerated() {
                        if stopRequested || Task.isCancelled || ReversibleWalStore.shared.hasUncertain(taskId: runId) { break }
                        run.message = "上传 \(act.newName) 失败，稍后第 \(idx + 1)/\(Self.uploadRetryDelaysNs.count) 次重试"
                        currentRun = run
                        if !skipDelaysForTest { try? await Task.sleep(nanoseconds: waitNs) }
                        do {
                            let r = try await gate.withPermit(skipBackoff: skipDelaysForTest) {
                                guard !self.stopRequested && !Task.isCancelled, await waitIfPaused() else { throw CancellationError() }
                                return try await executeOne(act)
                            }
                            outcome = .success(r)
                            break
                        } catch {
                            outcome = .failure(error)
                        }
                    }
                }

                switch outcome {
                case .success(let res):
                    await gate.onSuccess()
                    let existed = res.note == "已存在"
                    if existed {
                        journal.markSkipped(rowId: row.id, error: "已存在")
                    } else {
                        journal.markApplied(rowId: row.id, createdId: res.resultId)
                    }
                    recordOutcome(actionId: act.id, ok: !existed, skipped: existed, err: nil)

                case .failure(let error):
                    let errStr = "\(Self.labelOf(act))：\(error.localizedDescription)"
                    let isUncertain = (error as NSError).domain == NSURLErrorDomain
                        || ReversibleWalStore.shared.hasUncertain(taskId: runId)
                    if isUncertain {
                        journal.markUncertain(rowId: row.id, error: errStr)
                        recoveryPauseReason = recoveryPauseReason ?? "云盘操作结果待核实，任务已暂停"
                        run.message = recoveryPauseReason ?? "云盘操作结果待核实"
                        recordOutcome(actionId: act.id, ok: false, err: errStr)
                        return
                    }
                    journal.markSkipped(rowId: row.id, error: errStr)

                    // 可挂起冲突：挂起本项及所有下游依赖项，继续处理其它独立作品
                    if ConflictPolicy.isDeferrableConflict(error.localizedDescription) {
                        deferredConflicts.insert(act.id)
                        let deps = ConflictPolicy.dependentActionIds(conflictAction: act, allActions: Array(planActions.values))
                        for depId in deps where deferredByDep[depId] == nil {
                            deferredByDep[depId] = "前置冲突已挂起（\(Self.labelOf(act))）：\(error.localizedDescription)"
                        }
                        run.message = "冲突已挂起（\(deferredConflicts.count) 项），继续处理其他独立项…"
                        recordOutcome(actionId: act.id, ok: false, err: errStr)
                        return
                    }

                    streak += 1
                    recordOutcome(actionId: act.id, ok: false, err: errStr)
                    if streak >= Self.maxConsecutiveFails && !stopRequested && recoveryPauseReason == nil {
                        stoppedOnFails = true
                        isPaused = true
                        run.status = "paused"
                        run.message = "连续失败 \(Self.maxConsecutiveFails) 次，已自动暂停"
                        currentRun = run
                    }
                }
            }

            // MARK: 主游标状态机循环
            var cursor = 0
            var phaseStarted = DispatchTime.now().uptimeNanoseconds
            while cursor < ordered.count {
                if let ctrl = TaskCancellation.shared.controls[runId], ctrl.state != "completed" {
                    stopRequested = true
                }
                if stopRequested || Task.isCancelled { stoppedEarly = true; break }
                if recoveryPauseReason != nil { break }
                if !(await waitIfPaused()) { break }

                let id = ordered[cursor]
                if batchConsumed.contains(id) { cursor += 1; continue }
                let action = planActions[id]
                let nextPhase = action.map { ExecPhases.of($0.op) }
                if nextPhase != currentPhase {
                    if let currentPhase {
                        metrics.record(currentPhase == ExecPhases.artwork ? .artwork : .organize, since: phaseStarted)
                    }
                    phaseStarted = DispatchTime.now().uptimeNanoseconds
                    currentPhase = nextPhase
                    if nextPhase == ExecPhases.move {
                        // 建目录阶段已结束。串行、并发和批量入口共用挂起清单。
                        let actions = ordered.compactMap { planActions[$0] }
                        let missing = Self.unresolvedMoves(actions, refs: mkdirRefs)
                        for moveId in missing where deferredByDep[moveId] == nil {
                            deferredByDep[moveId] = "目标目录未确认或存在歧义，文件保留在原处，请核实后重试"
                        }
                        if !missing.isEmpty {
                            for deletion in actions where deletion.op == "delete" {
                                if PlanSelection.deleteNeeds(deletion, all: actions).contains(where: { missing.contains($0.id) }) {
                                    deferredByDep[deletion.id] = "前置移动已挂起，原目录保留"
                                }
                            }
                        }
                    }
                }

                // 上传阶段前统一等待一次网盘后台落盘
                if action?.op == "artwork" && !settled {
                    settled = true
                    if !skipDelaysForTest {
                        run.message = "等待网盘处理改名 / 新建文件夹…"
                        currentRun = run
                        try? await Task.sleep(nanoseconds: Self.settleDelayNs)
                    }
                }

                // 等待后台落盘期间也可能收到暂停／停止，派发新请求前重新校验。
                if !(await waitIfPaused()) { break }

                // 稳定 ID 云盘（123 / 光鸭）：连续 2..100 条同目标 move 打包为一次 moveBatch
                if let action, action.op == "move",
                   !Self.sequentialMoveKinds.contains(action.kind),
                   !action.done, action.enabled, deferredByDep[id] == nil,
                   !drive.kind.idsArePaths,
                   let rawFirstDest = Self.resolveDest(action: action, refs: mkdirRefs) {
                    let firstDest = idRemap.resolveOrSelf(rawFirstDest)
                    var batch: [PlanAction] = [action]
                    var look = cursor + 1
                    while look < ordered.count && batch.count < 100 {
                        let nextId = ordered[look]
                        guard let next = planActions[nextId],
                              next.op == "move",
                              !Self.sequentialMoveKinds.contains(next.kind),
                              !next.done, next.enabled,
                              deferredByDep[nextId] == nil,
                              !batchConsumed.contains(nextId),
                              let rawNextDest = Self.resolveDest(action: next, refs: mkdirRefs),
                              idRemap.resolveOrSelf(rawNextDest) == firstDest else { break }
                        batch.append(next)
                        look += 1
                    }

                    if batch.count >= 2 {
                        for b in batch where b.id != id { batchConsumed.insert(b.id) }
                        run.message = "批量移动 \(batch.count) 项 → \(action.destLabel ?? firstDest)"
                        currentRun = run

                        let rows = batch.map { b in
                            journal.prepare(
                                runId: runId, actionId: b.id, op: "move", kind: b.kind,
                                fileId: b.fileId.map { idRemap.resolveOrSelf($0) },
                                parentId: b.parentId.map { idRemap.resolveOrSelf($0) },
                                destParentId: firstDest, oldName: b.oldName, newName: b.newName
                            )
                        }
                        do {
                            var batchItems: [BatchMoveItem] = []
                            for b in batch {
                                guard let fid = b.fileId else { throw DriveError.invalidInput("缺少 fileId") }
                                let resolvedFid = idRemap.resolveOrSelf(fid)
                                let resolvedParent: String
                                if let rawParent = b.parentId {
                                    resolvedParent = idRemap.resolveOrSelf(rawParent)
                                } else if drive.kind.idsArePaths {
                                    resolvedParent = DrivePaths.parentOf(resolvedFid)
                                } else if let p = try await drive.parentIdOf(fileId: resolvedFid) {
                                    resolvedParent = p
                                } else {
                                    throw DriveError.invalidInput("缺少原父目录，无法记录批量移动操作")
                                }
                                batchItems.append(BatchMoveItem(action: b.id, id: resolvedFid, parent: resolvedParent))
                            }
                            let check = TVArchiveMerger.batchValidator(for: batch)
                            let initial: Result<[String: String], Error>
                            do {
                                initial = .success(try await gate.withPermit(skipBackoff: skipDelaysForTest) {
                                    try await tx.moveBatch(items: batchItems, dest: firstDest, validateDestination: check)
                                })
                            } catch { initial = .failure(error) }
                            let recovered = await recover(initial: initial, label: "批量移动 \(batchItems.count) 项") {
                                try await tx.moveBatch(items: batchItems, dest: firstDest, validateDestination: check)
                            }
                            let movedByAction = try recovered.get()
                            await gate.onSuccess()
                            for (idx, b) in batch.enumerated() {
                                let fid = batchItems[idx].id
                                let newId = movedByAction[b.id] ?? fid
                                idRemap.record(old: fid, new: newId)
                                if let orig = b.fileId { idRemap.record(old: orig, new: newId) }
                                journal.markApplied(rowId: rows[idx].id, createdId: newId)
                                recordOutcome(actionId: b.id, ok: true, err: nil)
                            }
                            cursor = look
                            continue
                        } catch {
                            let isUncertain = ReversibleWalStore.shared.hasUncertain(taskId: runId)
                            if isUncertain || recoveryPauseReason != nil || stopRequested || Task.isCancelled {
                                for (index, b) in batch.enumerated() {
                                    let saved = ReversibleWalStore.shared.find(taskId: runId, actionId: b.id)
                                    if saved?.state == "applied", let after = saved?.after {
                                        if let original = b.fileId { idRemap.record(old: original, new: after.id) }
                                        journal.markApplied(rowId: rows[index].id, createdId: after.id)
                                        recordOutcome(actionId: b.id, ok: true, err: nil)
                                    } else {
                                        if isUncertain { journal.markUncertain(rowId: rows[index].id, error: error.localizedDescription) }
                                        else { journal.markSkipped(rowId: rows[index].id, error: error.localizedDescription) }
                                        if stopRequested || Task.isCancelled {
                                            syncPlanAction(b.id, done: false, error: error.localizedDescription)
                                        } else { recordOutcome(actionId: b.id, ok: false, err: error.localizedDescription) }
                                    }
                                }
                                if !stopRequested && !Task.isCancelled {
                                    recoveryPauseReason = recoveryPauseReason ?? "批量移动结果待核实，任务已暂停"
                                }
                                break
                            } else {
                                // 无不确定 WAL 行：退回逐条执行精确定位失败项
                                for r in rows { journal.markSkipped(rowId: r.id, error: "批量移动回退逐条执行") }
                                for b in batch where b.id != id { batchConsumed.remove(b.id) }
                                await runSingleAction(id)
                                cursor += 1
                                continue
                            }
                        }
                    }
                }

                // 同阶段无冲突波次：首项探针串行 + 其余按 gate.currentLimit 并发执行
                if let action, prepared.renameFolders[action.id] == nil, Self.canRunConcurrently(action) {
                    let waveOp = action.op
                    var waveIds: [String] = []
                    var seenFileIds = Set<String>()
                    var look = cursor
                    while look < ordered.count {
                        let wid = ordered[look]
                        if batchConsumed.contains(wid) { look += 1; continue }
                        guard let wa = planActions[wid], wa.op == waveOp, prepared.renameFolders[wid] == nil,
                              Self.canRunConcurrently(wa) else { break }
                        // 稳定 ID 云盘上若遇到连续 2+ 同目标 move，交回外层 moveBatch 打包
                        if waveOp == "move" && !drive.kind.idsArePaths && !waveIds.isEmpty,
                           let d0 = Self.resolveDest(action: wa, refs: mkdirRefs).map({ idRemap.resolveOrSelf($0) }),
                           look + 1 < ordered.count,
                           let nextAct = planActions[ordered[look + 1]],
                           nextAct.op == "move", Self.canRunConcurrently(nextAct),
                           let d1 = Self.resolveDest(action: nextAct, refs: mkdirRefs).map({ idRemap.resolveOrSelf($0) }),
                           d0 == d1 {
                            break
                        }
                        if let fid = wa.fileId, !fid.isEmpty, !seenFileIds.insert(fid).inserted { break }
                        waveIds.append(wid)
                        look += 1
                    }

                    if waveIds.count >= 2 {
                        // 首项探针：先串行执行第 1 项
                        await runSingleAction(waveIds[0])
                        var processed = 1
                        let rest = Array(waveIds.dropFirst())
                        if !stopRequested && !Task.isCancelled && recoveryPauseReason == nil && !rest.isEmpty {
                            if await waitIfPaused() {
                                var idx = 0
                                while idx < rest.count {
                                    if stopRequested || Task.isCancelled { stoppedEarly = true; break }
                                    if recoveryPauseReason != nil { break }
                                    if isPaused, !(await waitIfPaused()) { break }
                                    let width = max(1, await gate.currentLimit)
                                    let end = min(idx + width, rest.count)
                                    let slice = Array(rest[idx..<end])
                                    // 仅将纯云端 IO 放入 TaskGroup 并发执行，所有状态/日志记账集中回到 @MainActor 避免捕获可变局部变量
                                    var prepared: [(act: PlanAction, row: JournalRow)] = []
                                    for wid in slice {
                                        guard let act = planActions[wid] else {
                                            recordOutcome(actionId: wid, ok: false, noopNote: "", err: nil)
                                            continue
                                        }
                                        if act.done || !act.enabled || !Self.execOps.contains(act.op) {
                                            recordOutcome(actionId: wid, ok: false, noopNote: "", err: nil)
                                            continue
                                        }
                                        if let depReason = deferredByDep[wid] {
                                            recordOutcome(actionId: wid, ok: false, err: depReason)
                                            continue
                                        }
                                        let dest = Self.resolveDest(action: act, refs: mkdirRefs).map { idRemap.resolveOrSelf($0) }
                                        let row = journal.prepare(
                                            runId: runId, actionId: act.id, op: act.op, kind: act.kind,
                                            fileId: act.fileId.map { idRemap.resolveOrSelf($0) },
                                            parentId: act.parentId.map { idRemap.resolveOrSelf($0) },
                                            destParentId: dest, oldName: act.oldName, newName: act.newName
                                        )
                                        prepared.append((act, row))
                                    }
                                    let refsSnapshot = mkdirRefs
                                    typealias WaveResult = (PlanAction, JournalRow, Result<(String?, String?), Error>)
                                    let results = await withTaskGroup(of: WaveResult.self) { tg in
                                        for item in prepared {
                                            let act = item.act
                                            let row = item.row
                                            tg.addTask {
                                                do {
                                                    let res = try await gate.withPermit(skipBackoff: skipDelaysForTest) {
                                                        try await Self.executeWaveIo(
                                                            act: act, drive: drive, tx: tx,
                                                            idRemap: idRemap, mkdirRefs: refsSnapshot,
                                                            planGroups: planGroups
                                                        )
                                                    }
                                                    return (act, row, .success(res))
                                                } catch {
                                                    return (act, row, .failure(error))
                                                }
                                            }
                                        }
                                        var collected: [WaveResult] = []
                                        for await r in tg { collected.append(r) }
                                        return collected
                                    }
                                    let successes = results.filter { if case .success = $0.2 { return true }; return false }
                                    let failures = results.filter { if case .failure = $0.2 { return true }; return false }
                                    for (act, row, initial) in successes + failures {
                                        var res: Result<(String?, String?), Error>
                                        if case .failure = initial, let confirmed = confirmedOutcome(act) {
                                            res = .success((confirmed.resultId, confirmed.note))
                                        } else if case .failure = initial {
                                            res = await recover(initial: initial, label: Self.labelOf(act)) {
                                                let pair = try await executeOne(act)
                                                return (pair.resultId, pair.note)
                                            }
                                        } else { res = initial }
                                        if case .failure = res, let confirmed = confirmedOutcome(act) {
                                            res = .success((confirmed.resultId, confirmed.note))
                                        }
                                        switch res {
                                        case .success(let pair):
                                            await gate.onSuccess()
                                            let existed = pair.1 == "已存在"
                                            if existed {
                                                journal.markSkipped(rowId: row.id, error: "已存在")
                                            } else {
                                                journal.markApplied(rowId: row.id, createdId: pair.0)
                                            }
                                            recordOutcome(actionId: act.id, ok: !existed, skipped: existed, err: nil)
                                        case .failure(let error):
                                            if error is ArtworkUnavailableError {
                                                await gate.onSuccess()
                                                journal.markSkipped(rowId: row.id, error: error.localizedDescription)
                                                recordOutcome(actionId: act.id, ok: false, noopNote: error.localizedDescription, markDone: true, err: nil)
                                                continue
                                            }
                                            if RateLimitDetector.isRateLimitError(error) {
                                                _ = await gate.onRateLimited(backoffMs: skipDelaysForTest ? 0 : 1500)
                                            }
                                            let errStr = "\(Self.labelOf(act))：\(error.localizedDescription)"
                                            let actWalState = ReversibleWalStore.shared.find(taskId: runId, actionId: act.id)?.state
                                            let isUncertain = (error as NSError).domain == NSURLErrorDomain
                                                || actWalState == "prepared" || actWalState == "uncertain" || actWalState == "undo_prepared" 
                                            if isUncertain {
                                                journal.markUncertain(rowId: row.id, error: errStr)
                                                recoveryPauseReason = recoveryPauseReason ?? "云盘操作结果待核实，任务已暂停"
                                                recordOutcome(actionId: act.id, ok: false, err: errStr)
                                            } else {
                                                journal.markSkipped(rowId: row.id, error: errStr)
                                                if ConflictPolicy.isDeferrableConflict(error.localizedDescription) {
                                                    deferredConflicts.insert(act.id)
                                                    let deps = ConflictPolicy.dependentActionIds(conflictAction: act, allActions: Array(planActions.values))
                                                    for depId in deps where deferredByDep[depId] == nil {
                                                        deferredByDep[depId] = "前置冲突已挂起（\(Self.labelOf(act))）：\(error.localizedDescription)"
                                                    }
                                                    recordOutcome(actionId: act.id, ok: false, err: errStr)
                                                } else {
                                                    streak += 1
                                                    recordOutcome(actionId: act.id, ok: false, err: errStr)
                                                    if streak >= Self.maxConsecutiveFails && !stopRequested && recoveryPauseReason == nil {
                                                        stoppedOnFails = true
                                                        isPaused = true
                                                        run.status = "paused"
                                                        run.message = "连续失败 \(Self.maxConsecutiveFails) 次，已自动暂停"
                                                        currentRun = run
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    processed += slice.count
                                    idx = end
                                }
                            }
                        }
                        cursor = stopRequested ? (cursor + processed) : look
                        continue
                    }
                }

                // 串行项（目录改名、mkdir、清理/目标库移动、delete、单个项）
                await runSingleAction(id)
                cursor += 1
            }

            if let currentPhase {
                metrics.record(currentPhase == ExecPhases.artwork ? .artwork : .organize, since: phaseStarted)
            }
            lastPeakConcurrency = await gate.peakActive
            lastConcurrencyLimit = await gate.currentLimit

            let pausedForConflicts = !stoppedEarly && !stopRequested && !Task.isCancelled && !deferredConflicts.isEmpty
            let pausedForRecovery = recoveryPauseReason != nil && !stopRequested && !Task.isCancelled
            if pausedForRecovery {
                run.status = "paused"
                run.finishedAt = nil
                run.message = recoveryPauseReason ?? "任务已暂停，等待恢复"
                isPaused = true
            } else if pausedForConflicts {
                run.status = "paused"
                run.finishedAt = nil
                let depPart = deferredByDep.isEmpty ? "" : "（连带 \(deferredByDep.count) 项）"
                run.message = "独立项已完成（成功 \(run.succeeded)），另有 \(deferredConflicts.count) 项冲突已挂起\(depPart)，请在失败明细中修正或跳过后继续"
            } else if stopRequested || Task.isCancelled {
                run.status = "stopped"
                run.finishedAt = Date()
                run.message = "已停止（成功 \(run.succeeded) · 失败 \(run.failed)）"
            } else {
                run.status = run.failed > 0 ? "failed" : (run.total > 0 && run.completed == run.total && run.succeeded > 0 ? "done" : "no_changes")
                run.finishedAt = Date()
                let extra = stoppedOnFails ? "（曾因连续失败暂停）" : ""
                run.message = "完成：成功 \(run.succeeded) 项，失败 \(run.failed) 项\(extra)"
            }

            currentRun = run
            PlanAndTaskStore.shared.savePlan(updatedPlan)
            _ = try? PlanStore.shared.save(updatedPlan)
            PlanAndTaskStore.shared.saveTask(run)

            if AppSettings.shared.rememberHistory && !newlyOkIds.isEmpty {
                let newlyOkSet = Set(newlyOkIds)
                let actionMap = Dictionary(updatedPlan.actions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                let fullyDoneGroups = updatedPlan.groups.filter { g in
                    let gActs = g.actionIds.compactMap { actionMap[$0] }.filter { Self.execOps.contains($0.op) && $0.enabled && $0.blocked == nil }
                    return !gActs.isEmpty && gActs.allSatisfy(\.done) && gActs.contains(where: { newlyOkSet.contains($0.id) })
                }
                let doneFolders = fullyDoneGroups.compactMap { $0.folderId.map { idRemap.resolveOrSelf($0) } }
                if !doneFolders.isEmpty {
                    PlanAndTaskStore.shared.markFoldersOrganized(accountId: plan.accountId, folderIds: doneFolders)
                }
                _ = HistoryStore.shared.recordRun(
                    plan: updatedPlan,
                    actions: actionMap,
                    okIds: newlyOkIds,
                    idRemap: idRemap.snapshot(),
                    pathIds: drive.kind.idsArePaths
                )
                for g in fullyDoneGroups {
                    guard let rawFid = g.folderId, !rawFid.isEmpty else { continue }
                    let mappedFid = idRemap.resolveOrSelf(rawFid)
                    HistoryStore.shared.record(
                        accountId: plan.accountId,
                        provider: plan.provider,
                        folderId: mappedFid,
                        folderName: g.folderNewName ?? g.folderName,
                        matchedTitle: g.title.isEmpty ? g.folderName : g.title,
                        actionCount: g.actionIds.count
                    )
                }
            }

            await NetLog.shared.line("执行性能", "任务 \(runId) · \(metrics.summary())")
            activeTask = nil
            isRunning = false
            if !pausedForConflicts && !pausedForRecovery { isPaused = false }
            BackgroundTaskManager.shared.end()

            // 队列记录仅在对应尝试持久化后移除。暂时不可用或批准范围变化的队首等待人工处理。
            if !Task.isCancelled && !stopRequested && !pausedForConflicts && !pausedForRecovery,
               let resolver = driveResolver {
                while let candidate = TaskQueue.shared.peekNext() {
                    guard let nextPlan = PlanAndTaskStore.shared.plans.first(where: {
                        $0.id == candidate.planId && $0.accountId == candidate.accountId
                    }), let nextDrive = resolver(candidate.accountId) else {
                        lastStartError = "排队任务的计划或账号不可用，请移出队列后重新扫描"
                        break
                    }
                    guard startQueued(candidate, plan: nextPlan, drive: nextDrive) else { break }
                    if isRunning || TaskQueue.shared.peekNext()?.id == candidate.id { break }
                }
            }
        } }
        return true
    }

    /// 纯云端并发 IO 辅助（nonisolated，全程经由 ReversibleTransaction 落盘 WAL 与覆盖前备份）。
    nonisolated private static func executeWaveIo(
        act: PlanAction,
        drive: any CloudDrive,
        tx: ReversibleTransaction,
        idRemap: IdRemap,
        mkdirRefs: [String: String],
        planGroups: [String: PlanGroup]
    ) async throws -> (String?, String?) {
        switch act.op {
        case "rename":
            guard let rawFid = act.fileId else { throw DriveError.invalidInput("缺少 fileId") }
            let fid = idRemap.resolveOrSelf(rawFid)
            let resolvedParent: String?
            if let rawParent = act.parentId {
                resolvedParent = idRemap.resolveOrSelf(rawParent)
            } else if drive.kind.idsArePaths {
                resolvedParent = DrivePaths.parentOf(fid)
            } else {
                resolvedParent = try await drive.parentIdOf(fileId: fid)
            }
            guard let safeParent = resolvedParent else {
                throw DriveError.invalidInput("缺少原父目录，无法记录可撤销重命名操作")
            }
            let newId = try await tx.rename(action: act.id, id: fid, parent: safeParent, name: act.newName)
            idRemap.record(old: fid, new: newId)
            idRemap.record(old: rawFid, new: newId)
            return (newId, nil)
        case "move":
            guard let rawFid = act.fileId else { throw DriveError.invalidInput("缺少 fileId") }
            let fid = idRemap.resolveOrSelf(rawFid)
            guard let rawDest = Self.resolveDest(action: act, refs: mkdirRefs) else {
                throw DriveError.invalidInput("目标文件夹还没建好")
            }
            let dest = idRemap.resolveOrSelf(rawDest)
            let resolvedMoveParent: String?
            if let rawParent = act.parentId {
                resolvedMoveParent = idRemap.resolveOrSelf(rawParent)
            } else if drive.kind.idsArePaths {
                resolvedMoveParent = DrivePaths.parentOf(fid)
            } else {
                resolvedMoveParent = try await drive.parentIdOf(fileId: fid)
            }
            guard let safeParent = resolvedMoveParent else {
                throw DriveError.invalidInput("缺少原父目录，无法记录可撤销移动操作")
            }
            let newId = try await tx.move(action: act.id, id: fid, parent: safeParent, dest: dest,
                validateDestination: { try TVArchiveMerger.verifyMove(act, entries: $0) })
            idRemap.record(old: fid, new: newId)
            idRemap.record(old: rawFid, new: newId)
            return (newId, nil)
        case "artwork":
            let rawDest: String?
            if let ref = act.destRef {
                rawDest = mkdirRefs["action:\(ref)"]
            } else {
                rawDest = act.destParentId ?? act.parentId
            }
            guard let rawDest else {
                throw DriveError.invalidInput("目标文件夹 \(act.destLabel ?? "") 还没建好")
            }
            let dest = idRemap.resolveOrSelf(rawDest)
            let grp = planGroups[act.groupId]
            let kind = act.mediaKind ?? (grp?.kind == "tv" || grp?.kind == "movie" ? grp?.kind : nil) ?? "tv"
            let title = grp?.kind == "collection" ? (act.destLabel ?? "电影") : ((grp?.title.isEmpty == false ? grp?.title : nil) ?? "影视作品")
            let root = grp?.kind == "collection" ? dest : (grp?.folderId.map { idRemap.resolveOrSelf($0) } ?? dest)
            let yrPart = (grp?.year.isEmpty == false) ? " (\(grp!.year))" : ""
            let tid = act.tmdbId ?? grp?.tmdbId
            let scope = AssetBackupScope(
                rootId: root,
                workKey: tid.map { "\(kind):\($0)" } ?? "\(kind):\(act.groupId)",
                workLabel: "\(String(title.prefix(48)))\(yrPart) [\(kind)-tmdb-\(tid ?? 0)]",
                locationLabel: dest == root ? "根目录" : (act.destLabel ?? (act.season.map { String(format: "Season %02d", $0) } ?? "子目录-\(String(dest.suffix(8)))"))
            )
            let created = try await tx.upload(
                action: act.id,
                parent: dest,
                name: act.newName,
                replaceExisting: act.replaceExisting,
                backupScope: scope
            ) {
                try await ArtworkFetcher.shared.contentFor(action: act, config: act.artworkRenderConfig)
            }
            return (nil, created ? nil : "已存在")
        default:
            return (nil, "跳过")
        }
    }
}

struct ExecutionChangeSummary: Identifiable {
    struct Work: Identifiable {
        let id: String?
        let title: String
        let archivePaths: [String]
        let actions: [PlanAction]
    }

    let id = UUID()
    let works: [Work]
    let conflicts: [ConflictDetector.Conflict]
    let conflictingIds: Set<String>
    let operationCount: Int
    let directoryNames: [String: String]

    init(plan: ScrapePlan, writeIds: [String]) {
        let byId = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let actions = writeIds.compactMap { byId[$0] }
        directoryNames = byId.filter { $0.value.op == "mkdir" }.mapValues(\.newName)
        operationCount = actions.count
        let byGroup = Dictionary(plan.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func workId(_ action: PlanAction) -> String? {
            action.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir || byGroup[action.groupId] == nil ? nil : action.groupId
        }
        let buckets = Dictionary(grouping: actions, by: workId)
        var seen = Set<String?>()
        works = actions.compactMap { action in
            let key = workId(action)
            guard seen.insert(key).inserted, let rows = buckets[key] else { return nil }
            guard let key, let group = byGroup[key] else {
                return Work(id: nil, title: "其他计划操作", archivePaths: [], actions: rows)
            }
            let paths = LibraryDestination.verifiedPreviewDestinations(for: group, actions: rows, accountId: plan.accountId)
            return Work(id: key, title: group.title, archivePaths: paths.filter(\.selected).map(\.path), actions: rows)
        }
        let occupied = plan.actions.filter { $0.op == "skip" }
        conflicts = ConflictDetector.detect(in: actions + occupied).sorted {
            ($0.targetName, $0.parentId) < ($1.targetName, $1.parentId)
        }
        conflictingIds = Set(conflicts.flatMap(\.actionIds))
    }
}
