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
        DuplicateRetentionPlanner.kindRetentionDuplicate, DuplicateRetentionPlanner.reviewedMove, "surplus_episode",
    ]

    @MainActor @Observable
    fileprivate final class Lane {
        let namespace: String
        var run: TaskRun
        var phase: Int?
        var paused = false
        var stopRequested = false
        var stoppedActionId: String?
        var actionIds: [String] = []
        var automaticallyVerifying = false
        @ObservationIgnored var task: Task<Void, Never>?

        init(run: TaskRun, namespace: String) { self.run = run; self.namespace = namespace }
    }

    private var lanes: [Lane] = []
    private var lastRun: TaskRun?
    private var lastPhase: Int?
    private var pauseRequested = false
    private var dispatchSessionId: String?
    private var undoSessionId: String?
    private var sessionUndoRunId: String?
    public private(set) var resultSessionId: String?
    public private(set) var isCancellingSession = false
    private(set) var manuallyVerifyingRunIds: Set<String> = []

    func beginManualVerification(_ id: String) -> Bool {
        guard !isCancellingSession, !isRollingBack, undoSessionId == nil, liveRun(id: id) == nil else { return false }
        return manuallyVerifyingRunIds.insert(id).inserted
    }

    func endManualVerification(_ id: String) {
        manuallyVerifyingRunIds.remove(id)
    }

    public private(set) var blockingQueueMessage: String?
    public private(set) var isRollingBack = false
    public private(set) var rollbackMessage: String?
    public private(set) var lastPeakConcurrency: Int = 0
    public private(set) var lastConcurrencyLimit: Int = 0
    public private(set) var lastStartError: String?
    public var driveResolver: (@MainActor (String) -> (any CloudDrive)?)?

    private init() {}

    private func ownsAttempt(_ run: TaskRun, lane: Lane) -> Bool {
        guard lanes.contains(where: { $0 === lane }),
              let saved = PlanAndTaskStore.shared.tasks.first(where: { $0.id == run.id }) else { return false }
        return saved.executionSessionId == run.executionSessionId && saved.planId == run.planId
            && saved.accountId == run.accountId && saved.provider == run.provider && saved.startedAt == run.startedAt
            && saved.executionDriveBinding == run.executionDriveBinding && saved.queuedItemId == run.queuedItemId
            && (saved.status == "running" || saved.status == "paused")
    }

    private func retire(_ lane: Lane, recording run: TaskRun? = nil) {
        lane.task = nil
        if let run { lastRun = run; lastPhase = lane.phase }
        lanes.removeAll { $0 === lane }
        if lanes.isEmpty { BackgroundTaskManager.shared.end() }
    }

    public var currentRuns: [TaskRun] { lanes.map(\.run) }
    public var currentRun: TaskRun? { lanes.first?.run ?? lastRun }
    public var currentPhase: Int? { lanes.first?.phase ?? lastPhase }
    public var isRunning: Bool { !lanes.isEmpty }
    public var automaticallyVerifyingRunIds: Set<String> { Set(lanes.lazy.filter(\.automaticallyVerifying).map { $0.run.id }) }

    public func isAutomaticallyVerifying(runId: String) -> Bool {
        lanes.contains { $0.run.id == runId && $0.automaticallyVerifying }
    }

    // Two write lanes. A settled lane checking receipts blocks its namespace, not a write slot.
    // The total cap also bounds read-only checks when many independent accounts fail together.
    private var canStartLane: Bool { lanes.count < 4 && lanes.lazy.filter { !$0.automaticallyVerifying }.count < 2 }

    public var isPaused: Bool {
        get {
            if pauseRequested || lanes.contains(where: \.paused) { return true }
            guard lanes.isEmpty, let run = lastRun, run.status == "paused" else { return false }
            return PlanAndTaskStore.shared.tasks.contains { $0.id == run.id && $0.status == "paused" }
        }
        set { if newValue { pause() } else { resume() } }
    }

    public func liveRun(id: String) -> TaskRun? { lanes.first { $0.run.id == id }?.run }
    public func activeActionIds(runId: String) -> [String] { lanes.first { $0.run.id == runId }?.actionIds ?? [] }

    private var pendingQueue: [QueuedTaskItem] {
        let started = Set(PlanAndTaskStore.shared.tasks.compactMap(\.queuedItemId))
        return TaskQueue.shared.items.filter { !started.contains($0.id) }
    }

    public var activeSessionId: String? {
        if let live = lanes.compactMap({ $0.run.executionSessionId }).first { return live }
        let unresolved = Set(PlanAndTaskStore.shared.tasks.filter { $0.status == "paused" }.compactMap(\.executionSessionId))
        if let id = dispatchSessionId, unresolved.contains(id) || pendingQueue.contains(where: { $0.executionSessionId == id }) { return id }
        return pendingQueue.compactMap(\.executionSessionId).first
            ?? PlanAndTaskStore.shared.tasks.first(where: { $0.status == "paused" && $0.executionSessionId != nil })?.executionSessionId
    }

    // A known alias shares a lane. Without a stable provider identity, prefer serialization.
    // These keys do not authorize access: original account ID and credential binding are checked separately.
    static func namespace(_ id: String) -> String {
        guard let account = AccountStore.shared.get(id: id) else { return "local:" + id }
        switch account.provider {
        case .p123:
            return "p123"
        case .guangya:
            if let secret = AccountStore.shared.secretOf(id: id),
               let subject = GuangyaDrive.decodeCreds(secret)?.sub, !subject.isEmpty {
                return "guangya:" + subject
            }
            return "guangya"
        case .webdav:
            let address = account.extra["baseUrl"] ?? account.extra["url"] ?? ""
            let host = URL(string: address)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host.map { "webdav:" + $0 } ?? "webdav"
        }
    }

    static func namespacesOverlap(_ first: String, _ second: String) -> Bool {
        first == second || ["guangya", "webdav"].contains { key in
            (first == key && second.hasPrefix(key + ":")) || (second == key && first.hasPrefix(key + ":"))
        }
    }

    public static func sameLane(_ first: String, _ second: String) -> Bool {
        first == second || namespacesOverlap(namespace(first), namespace(second))
    }

    public func isExecuting(accountId: String) -> Bool {
        isRollingBack || undoSessionId != nil || lanes.contains {
            $0.run.accountId == accountId || Self.namespacesOverlap($0.namespace, Self.namespace(accountId))
        }
    }

    public func pause() {
        pauseRequested = true
        for lane in lanes { lane.paused = true }
        checkpointProgress()
    }

    func checkpointProgress() {
        guard !lanes.isEmpty else { return }
        do {
            try PlanAndTaskStore.shared.checkpointExecutions(currentRuns)
        } catch {
            blockingQueueMessage = "进度保存失败，请在退出前核实任务。\(error.localizedDescription)"
        }
    }

    public func resume() {
        pauseRequested = false
        for lane in lanes { lane.paused = false }
        drainExecutionQueue()
    }

    public func pauseSession(id: String) {
        guard activeSessionId == id, !isCancellingSession, undoSessionId == nil else { return }
        pause()
    }

    public func resumeSession(id: String) {
        guard activeSessionId == id, !isCancellingSession, undoSessionId == nil else { return }
        dispatchSessionId = id
        resume()
        if !isRunning, PlanAndTaskStore.shared.tasks.contains(where: { $0.executionSessionId == id && $0.status == "paused" }) {
            blockingQueueMessage = "有中断或冲突的操作，请在任务详情中核实后重试"
        }
    }

    public func dismissSessionResult(id: String) {
        if resultSessionId == id { resultSessionId = nil }
    }

    public func stop(runId: String? = nil) {
        for lane in lanes where runId == nil || lane.run.id == runId {
            if !lane.stopRequested { lane.stoppedActionId = lane.actionIds.first }
            lane.stopRequested = true
            lane.paused = false
        }
    }

    /// Let in-flight writes finish and journal their outcome, without cancelling the request.
    public func stopAndWait(runId: String? = nil) async {
        let tasks = lanes.filter { runId == nil || $0.run.id == runId }.compactMap(\.task)
        stop(runId: runId)
        for task in tasks { await task.value }
    }

    func waitForAttemptToFinish(_ taskId: String) async {
        if let task = lanes.first(where: { $0.run.id == taskId })?.task { await task.value }
    }

    /// 若当前已有任务运行，则自动加入 TaskQueue 排队等待；否则立即开始执行。
    public nonisolated static func executableActionIds(plan: ScrapePlan, requested: [String]? = nil) -> [String] {
        let byId = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let awaitingReview = Set(plan.groups.filter(\.needsManualMatchReview).map(\.id))
        var seen = Set<String>()
        let submitted = Set(plan.submittedActionIds ?? [])
        let held = requested == nil ? plan.versionHeldActionIDs() : []
        let eligible = (requested ?? plan.actions.filter { $0.selected && !submitted.contains($0.id) }.map(\.id)).filter { id in
            guard !held.contains(id), seen.insert(id).inserted, let action = byId[id] else { return false }
            return !awaitingReview.contains(action.groupId) && PlanSelection.executable(action) && execOps.contains(action.op)
        }
        guard eligible.contains(where: { byId[$0]?.isSurplusEpisode == true }) else { return eligible }
        // 隐藏的保留区动作不能在取消本季文件或只选部分版本时单独执行。
        let ids = Set(eligible)
        let files = Dictionary(grouping: plan.actions.filter { $0.kind == "file" }, by: \.groupId)
        return eligible.filter { id in
            guard let action = byId[id], action.isSurplusEpisode else { return true }
            let local = files[action.groupId] ?? []
            let seasons = Set(action.surplusMembers.filter { $0.evidence?.isDir != true }.map(\.season))
            if seasons.isEmpty {
                return plan.actions.contains { $0.groupId == action.groupId && $0.op == "move" && !$0.isSurplusEpisode && ids.contains($0.id) }
            }
            return seasons.allSatisfy { number in
                let season = action.requiredVideos(in: local, season: number)
                return season.allSatisfy {
                    $0.blocked == nil && ($0.op == "skip" || $0.done || !$0.enabled || ids.contains($0.id))
                } && season.contains { $0.done || ids.contains($0.id) }
            }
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

    private nonisolated static func priorLocations(_ priorApplied: [ReversibleWalRecord], paths: Bool)
        -> (IdRemap, [String: RemoteSnapshot]) {
        let idRemap = IdRemap(pathMode: paths)
        // 先建路径映射，再按已确认的建目录动作重建目标，不能复用未完成改名的临时目录。
        for rec in priorApplied where rec.operation == "rename" || rec.operation == "move" || rec.operation == "quarantine" || rec.operation == "backup" {
            if let oldId = rec.before?.id, let newId = rec.after?.id, !oldId.isEmpty, !newId.isEmpty {
                idRemap.record(old: oldId, new: newId)
            }
        }
        var priorDirectories: [String: RemoteSnapshot] = [:]
        for rec in priorApplied.reversed() where rec.operation == "mkdir" && priorDirectories[rec.actionId] == nil {
            priorDirectories[rec.actionId] = Self.reusableDirectory(rec, in: priorApplied)
        }
        return (idRemap, priorDirectories)
    }

    // 历史尝试只解析位置。动作成功必须有本次尝试的回执，且身份和最终父目录一致。
    private nonisolated static func verifiedFileActions(
        _ run: TaskRun, plan: ScrapePlan, records: [ReversibleWalRecord], history: [ReversibleWalRecord]
    ) -> Set<String> {
        guard !records.isEmpty else { return [] }
        let priorIds = Set(plan.executionRunIds ?? []).subtracting(plan.scanPriorRunIds ?? []).subtracting([run.id])
        let prior = history.filter {
            priorIds.contains($0.taskId) && $0.accountId == run.accountId && ($0.state == "applied" || $0.state == "skipped")
        }
        let paths = ProviderKind.ofOrNull(plan.provider)?.idsArePaths == true
        let (remap, directories) = priorLocations(prior, paths: paths)
        var refs: [String: String] = [:]
        for action in run.reusedDirectoryActions ?? [] {
            if let folder = directories[action.id], folder.name == action.newName {
                refs["action:\(action.id)"] = folder.id
            }
        }
        let actions = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var verified = Set<String>()
        for row in records.sorted(by: { $0.sequence < $1.sequence }) {
            guard row.taskId == run.id, row.accountId == run.accountId,
                  let action = actions[row.actionId], action.op == row.operation else { continue }
            if action.op == "mkdir", let folder = reusableDirectory(row, in: records), folder.name == action.newName {
                refs["action:\(action.id)"] = folder.id
                continue
            }
            guard action.op == "rename" || action.op == "move", row.state == "applied",
                  let id = resolveSource(action: action, refs: refs), !id.isEmpty, let after = row.after, after.name == action.newName,
                  let source = try? remap.resolve(id) else { continue }
            let parent = action.parentId ?? plan.scanParents?[id] ?? plan.roots.first { $0.folderId == id }?.parentId
            let origin = try? remap.resolve(parent)
            guard parent == nil || origin != nil else { continue }
            if let before = row.before {
                guard before.id == source, origin == nil || origin == before.parent,
                      before.directory == after.directory else { continue }
            }
            let destination: String?
            if action.op == "rename" {
                destination = origin ?? (paths ? DrivePaths.parentOf(source) : row.before?.parent)
            } else {
                destination = try? remap.resolve(resolveDest(action: action, refs: refs))
            }
            guard after.parent == destination else { continue }
            let expected = paths ? DrivePaths.join(parent: after.parent, name: action.newName) : id
            guard after.id == expected else { continue }
            verified.insert(action.id)
            if paths { remap.record(old: source, new: after.id) }
        }
        return verified
    }

    /// 旧版任务可能只保存了启动时的快照。恢复与明细使用同一份结果，绝不扩大提交范围。
    nonisolated static func restoredProgress(_ run: TaskRun, journal: [JournalRow], wal: [ReversibleWalRecord]) -> TaskRun {
        guard run.status == "paused", var plan = run.executionSnapshot,
              plan.id == run.planId, plan.accountId == run.accountId, plan.provider == run.provider,
              plan.actions.count == run.total else { return run }
        let records = wal.filter { $0.taskId == run.id }
        let transactions = Dictionary(records.map { ($0.actionId, $0) }, uniquingKeysWith: {
            $0.sequence > $1.sequence ? $0 : $1
        })
        let entries = Dictionary(journal.filter { $0.runId == run.id }.map { ($0.actionId, $0) },
                                 uniquingKeysWith: { _, newest in newest })
        let verified = verifiedFileActions(run, plan: plan, records: Array(transactions.values), history: wal)
        var failures: [Int: String] = [:]
        var successes = Set<Int>()
        for i in plan.actions.indices where !plan.actions[i].done {
            let action = plan.actions[i]
            let entry = entries[action.id]
            let row = transactions[action.id]
            guard entry != nil || row != nil, !action.isRetentionMove else { continue }
            if action.kind == DuplicateRetentionPlanner.reviewedDelete {
                guard let row, row.operation == action.kind, row.accountId == run.accountId,
                      row.before?.id == action.fileId, row.before?.parent == action.parentId,
                      row.before?.name == action.oldName, row.before?.directory == false,
                      row.state == "applied" else { continue }
                successes.insert(i)
                continue
            }
            if let row {
                let operation = action.op == "artwork" ? "upload" : action.op
                guard row.accountId == run.accountId, row.operation == operation else { continue }
            } else if let entry {
                // 兼容只有操作日志的原尝试，核对完整动作，绝不凭文件名跨任务推断。
                guard entry.op == action.op, entry.kind == action.kind, entry.oldName == action.oldName,
                      entry.newName == action.newName, entry.fileId == action.fileId else { continue }
                if action.op == "rename" || action.op == "move" {
                    let target = action.op == "move" ? action.destParentId : action.parentId
                    guard action.parentId == entry.parentId, let id = action.fileId, !id.isEmpty, let target,
                          (entry.destParentId ?? entry.parentId) == target else { continue }
                    let expected = ProviderKind.ofOrNull(run.provider)?.idsArePaths == true
                        ? DrivePaths.join(parent: target, name: action.newName) : id
                    guard entry.createdId == nil || entry.createdId == expected else { continue }
                }
            }
            let status = TaskLogStatus(journalState: entry?.status.rawValue, journalError: entry?.error,
                                       walState: row?.state, walError: row?.error)
            if status.state == "not_applied" || (status.state == "skipped" && status.tone == .failure) {
                failures[i] = status.error ?? status.note ?? "核实确认远端未写入"
                continue
            }
            let skipped = status.state == "skipped" && row?.operation == "upload"
            guard status.state == "applied" || skipped || (row?.operation == "mkdir" && status.state == "skipped") else { continue }
            if let row {
                if action.op == "rename" || action.op == "move" {
                    guard verified.contains(action.id) else { continue }
                } else if action.op == "mkdir" {
                    guard reusableDirectory(row, in: records)?.name == action.newName else { continue }
                } else {
                    guard let after = row.after, after.name == action.newName,
                          !after.id.isEmpty || action.op == "artwork" else { continue }
                }
            }
            successes.insert(i)
            if skipped { plan.actions[i].note = "已存在，未覆盖" }
        }
        guard !successes.isEmpty || !failures.isEmpty else { return run }
        var updated = run
        var counted = run.failedActionIds ?? []
        if run.failedActionIds == nil, run.failed > 0 {
            // 旧重试快照可能混有上次错误。先为本次失败和未决动作保留计数，
            // 再分配给已核实成功的动作。每条原始错误至多使用一次。
            var remaining = run.errors.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
            func reserveFailure(_ i: Int) {
                let action = plan.actions[i]
                guard !action.done, let error = action.error, remaining[error, default: 0] > 0 else { return }
                remaining[error, default: 0] -= 1
                counted.insert(action.id)
            }
            for i in plan.actions.indices where counted.count < run.failed && failures[i] != nil { reserveFailure(i) }
            for i in plan.actions.indices where counted.count < run.failed && failures[i] == nil && !successes.contains(i) {
                reserveFailure(i)
            }
            for i in plan.actions.indices where counted.count < run.failed && successes.contains(i) { reserveFailure(i) }
        }
        for i in plan.actions.indices {
            let action = plan.actions[i]
            if let error = failures[i] {
                guard counted.insert(action.id).inserted else { continue }
                plan.actions[i].error = error
                updated.errors.append(error)
                updated.failed += 1
            } else if successes.contains(i) {
                updated.succeeded += 1
                plan.actions[i].done = true
                plan.actions[i].error = nil
                if counted.remove(action.id) != nil {
                    if let error = action.error, let index = updated.errors.firstIndex(of: error) {
                        updated.errors.remove(at: index)
                    }
                    updated.failed = max(0, updated.failed - 1)
                    continue
                }
            } else { continue }
            updated.completed = min(updated.total, updated.completed + 1)
        }
        updated.failedActionIds = counted
        updated.executionSnapshot = plan
        return updated
    }

    /// 仅补齐所选动作的 mkdir 前置步骤；未生效的历史目录可重建，历史影片操作不扩大。
    nonisolated static func preparedExecution(plan: ScrapePlan, actionIds: [String], appliedDirectoryIds: Set<String>,
                                              renameOnlyGroupIds: Set<String>? = nil, alreadyApprovedRenames: [PlanAction] = []) throws
        -> (plan: ScrapePlan, actionIds: [String], scopeIds: Set<String>, renameFolders: [String: RenameOnlyScope.Folder]) {
        var byId = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let protected = Set(plan.actions.filter(\.protectsSourceTree).map(\.groupId))
        let heldByVersion = plan.versionHeldActionIDs()
        var visiting = Set<String>(), visited = Set<String>(), ordered: [String] = []
        func visit(_ id: String) throws {
            guard !visited.contains(id) else { return }
            guard var action = byId[id] else { throw DriveError.invalidInput("目录依赖已变化，请重新扫描确认") }
            if heldByVersion.contains(id) {
                throw DriveError.invalidInput("操作包含未选版本或会移动其目录，请重新核对版本选择")
            }
            if protected.contains(action.groupId), action.affectsSourceFolder {
                throw DriveError.invalidInput("互补后仍有文件占用源目录，请重新扫描后逐个归档")
            }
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
            let dependencies = PlanSelection.dependencies(action, all: plan.actions)
            if let dependency = dependencies.first {
                for directory in dependencies { try visit(directory.id) }
                // 旧计划的唯一同组目录在执行前固定成引用。后续批处理、回放和重试都只认这个目录。
                if action.destRef == nil && action.sourceDirectoryRef == nil {
                    action.destRef = dependency.id
                    byId[id] = action
                }
            } else if action.sourceDirectoryRef != nil || (action.destRef != nil && action.destParentId == nil) {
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
                                             priorRecords: [ReversibleWalRecord] = [], scopeVersion: Int? = nil) throws -> String {
        var allIds = scopeIds
        var dependencyIds = Set<String>()
        var approvedPlan = plan
        if scopeVersion == 2 {
            // An earlier approved submission can satisfy the same directory dependency.
            // Bind its definition and full parent chain instead of binding redundant mkdir writes.
            let byId = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var todo = requestedIds
            var seen = Set<String>()
            while let id = todo.popLast() {
                guard seen.insert(id).inserted, let action = byId[id] else { continue }
                if action.op == "mkdir" { dependencyIds.insert(id) }
                for parent in PlanSelection.dependencies(action, all: plan.actions) {
                    todo.append(parent.id)
                    if action.sourceDirectoryRef == nil, let i = approvedPlan.actions.firstIndex(where: { $0.id == id }) {
                        approvedPlan.actions[i].destRef = parent.id
                    }
                }
            }
            allIds.formUnion(dependencyIds)
            for i in approvedPlan.actions.indices where dependencyIds.contains(approvedPlan.actions[i].id) {
                let def = approvedPlan.actions[i]
                approvedPlan.actions[i] = approvedAction(def)
            }
        }
        for action in plan.actions where scopeIds.contains(action.id) {
            allIds.formUnion(PlanSelection.deleteNeeds(action, all: plan.actions).map(\.id))
        }
        let scoped = approvedPlan.executionSnapshot(actionIds: allIds.sorted())
        let actionsById = Dictionary(scoped.actions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let locations = Set(scoped.actions.flatMap { action -> [String] in
            let primary = action.duplicateEvidence?.primary
            let extra = action.surplusMembers.flatMap { [$0.fileId, $0.parent].compactMap { $0 } }
            return extra + [action.fileId, action.parentId, action.destParentId, primary?.fileId, primary?.parentFileId].compactMap { $0 }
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
            if dependencyIds.contains(baseId), record.operation == "mkdir" || suffix == ":finalize" {
                return false
            }
            return allIds.contains(record.actionId) || allIds.contains(baseId)
                || affectsLocation(record.before?.id) || affectsLocation(record.after?.id)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let normalizedWrites = scopeVersion == 2 ? Set(writeIds).union(dependencyIds).sorted() : writeIds
        let scope = ApprovedScope(planId: plan.id, accountId: plan.accountId, provider: plan.provider,
            driveBinding: driveBinding, roots: plan.roots, requestedIds: requestedIds, writeIds: normalizedWrites,
            actions: allIds.sorted().compactMap { actionsById[$0] },
            groups: scopeVersion == 2 ? scoped.groups.sorted { $0.id < $1.id } : scoped.groups, priorRecords: records)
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

        func approval(driveBinding: String, scopeVersion: Int? = 2, allowedWriteIds: [String]? = nil) throws -> QueuedExecutionApproval {
            let digest = try ExecutionEngine.queueScopeDigest(plan: plan, requestedIds: originalIds,
                writeIds: requestedIds, scopeIds: scopeIds, driveBinding: driveBinding, priorRecords: priorRecords,
                scopeVersion: scopeVersion)
            return QueuedExecutionApproval(scopeDigest: digest, policySnapshot: plan.policySnapshot, scopeVersion: scopeVersion,
                allowedWriteIds: scopeVersion == 2 ? allowedWriteIds ?? requestedIds.sorted() : nil)
        }
    }

    private func prepareSubmission(plan: ScrapePlan, requested: [String]?, retryOfRunId: String?,
                                   approved: QueuedExecutionApproval? = nil, queuedItemId: String? = nil) throws -> Submission {
        if let retryOfRunId, TaskCancellation.shared.hasUndoRequest(for: retryOfRunId) {
            throw DriveError.invalidInput("该任务已请求回滚，请重新扫描后再整理")
        }
        let history = PlanAndTaskStore.shared.tasks
        let reserved = PlanAndTaskStore.shared.reservedActionIds(planId: plan.id, excludingQueuedItemId: queuedItemId)
        let initialIds = Self.executableActionIds(plan: plan, requested: requested).filter {
            retryOfRunId != nil || !reserved.contains($0)
        }
        guard !initialIds.isEmpty else {
            throw DriveError.invalidInput("没有可执行的操作，请在「识别结果」检查勾选、策略和待手动识别项")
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
        var receiptIDs = Set(plan.actions.map(\.id))
        for action in plan.actions where action.isRetentionMove {
            if let files = action.surplusFiles { receiptIDs.formUnion(files.indices.map(action.retentionKey)) }
        }
        let rows = priorRunIds.isEmpty ? [] : ReversibleWalStore.shared.appliedRecords(accountId: plan.accountId,
            actionIds: receiptIDs, taskIds: priorRunIds).filter { !excluded.contains($0.taskId) }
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
                    $0.taskId == retryOfRunId && $0.operation != "mkdir" &&
                        ($0.after != nil || ($0.operation == DuplicateRetentionPlanner.reviewedDelete && $0.state == "applied"))
                }.map(\.actionId))
                let requestedFiles = Set(captured.actions.filter {
                    ($0.op == "rename" || $0.op == "move") && !$0.isRetentionMove
                }.map(\.id)).intersection(needed)
                if !requestedFiles.isEmpty {
                    let evidence = ReversibleWalStore.shared.recoveryRows(for: parent)
                    let attempt = evidence.filter { $0.taskId == parent.id }
                    let terminal = Set(attempt.filter { $0.state == "applied" || $0.state == "skipped" }.map(\.actionId))
                    let logged = OperationJournal.shared.rows(forRunId: parent.id).filter { $0.status == .applied }.map(\.actionId)
                    let claimed = requestedFiles.intersection(terminal.union(logged))
                    let verified = Self.verifiedFileActions(parent, plan: captured, records: attempt, history: evidence)
                    guard claimed.isSubset(of: verified), claimed.isSubset(of: completed) else {
                        throw DriveError.invalidInput("文件回执与原动作或目标目录不符，已停止重试，请核实后重新扫描")
                    }
                }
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
        if approved?.scopeVersion == 2 {
            let reused = prepared.scopeIds.subtracting(prepared.actionIds)
            let runsById = Dictionary(history.filter { $0.planId == plan.id && $0.accountId == plan.accountId }.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first })
            for id in reused {
                guard let definition = prepared.plan.actions.first(where: { $0.id == id && $0.op == "mkdir" }),
                      let record = rows.last(where: { $0.actionId == id && Self.reusableDirectory($0, in: rows) != nil }),
                      let original = runsById[record.taskId]?.executionSnapshot?.actions.first(where: { $0.id == id }),
                      Self.approvedAction(definition) == Self.approvedAction(original) else {
                    throw DriveError.invalidInput("前置目录的原执行记录无法核验，请重新预览确认")
                }
            }
        }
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

    func previewChanges(in plan: ScrapePlan, actionIds: [String]? = nil) throws -> ExecutionChangeSummary {
        let submission = try prepareSubmission(plan: plan, requested: actionIds, retryOfRunId: nil)
        return ExecutionChangeSummary(plan: submission.plan, writeIds: submission.requestedIds)
    }

    /// Read-only scope for the confirmation dialog. Reuse the submission checks so
    /// reused directories and writes already proven by the WAL are not counted again.
    func previewRetry(plan: ScrapePlan, actionIds: [String], attemptId: String) throws -> [PlanAction] {
        let submission = try prepareSubmission(plan: plan, requested: actionIds, retryOfRunId: attemptId)
        let ids = Set(submission.requestedIds)
        return submission.plan.actions.filter { ids.contains($0.id) }
    }

    /// 用户点击执行才创建一轮任务。扫描草稿只保留各自的依赖、快照和回滚边界。
    nonisolated static func reviewedActionIds(plan: ScrapePlan, included: Set<PreviewWorkspaceScope.Work.ID>) -> [String] {
        var scoped = plan
        for i in scoped.actions.indices {
            let action = scoped.actions[i]
            if action.kind != AdaptiveDirectoryPlanner.kindCategoryMkdir &&
                !included.contains(.init(plan: plan.id, group: action.groupId)) {
                scoped.actions[i].selected = false
            }
        }
        scoped.actions = PlanSelection.selectingReferencedCategories(in: scoped.actions, reserved: Set(plan.submittedActionIds ?? []))
        return executableActionIds(plan: scoped)
    }

    func submitSelection(from drafts: [ScrapePlan], drive: any CloudDrive,
                         included: Set<PreviewWorkspaceScope.Work.ID>? = nil) -> Bool {
        if let message = PreviewWorkspaceScope.emptyVersionSelection(in: drafts, included: included) {
            lastStartError = message
            return false
        }
        let selected = drafts.compactMap { draft -> (ScrapePlan, [String])? in
            let ids = included.map { Self.reviewedActionIds(plan: draft, included: $0) } ?? Self.executableActionIds(plan: draft)
            return ids.isEmpty ? nil : (draft, ids)
        }
        guard let (first, _) = selected.first else {
            lastStartError = "请先勾选可整理的作品"
            return false
        }
        if selected.count == 1 { return enqueueOrStart(plan: first, drive: drive, actionIds: selected[0].1) }
        guard !isRollingBack, undoSessionId == nil, !isCancellingSession else {
            lastStartError = "正在停止或撤销任务，请等待后再执行"
            return false
        }
        let store = PlanAndTaskStore.shared
        var seen = Set<String>()
        var sources = Set<String>()
        do {
            let batch = try selected.map { draft, ids in
                guard seen.insert(draft.id).inserted, draft.accountId == drive.accountId, draft.provider == drive.kind.rawValue,
                      draft.scanBinding?.isEmpty != false || draft.scanBinding == drive.approvalBinding,
                      store.pendingPlan(id: draft.id) == draft,
                      let raw = store.plans.first(where: { $0.id == draft.id }),
                      !historyBindingMismatch(raw, drive: drive) else {
                    throw DriveError.invalidInput("预览或账号已变化，请重新核对已勾选的作品")
                }
                let prepared = try prepareSubmission(plan: raw, requested: ids, retryOfRunId: nil)
                let files = Set(prepared.plan.actions.filter { action in
                    (action.kind == "file" || action.isSurplusEpisode) && prepared.scopeIds.contains(action.id)
                }.flatMap(\.sourceIDs))
                guard sources.isDisjoint(with: files) else {
                    throw DriveError.invalidInput("不同扫描结果包含相同的源文件，请重新扫描共同目录后再执行")
                }
                sources.formUnion(files)
                return (prepared.plan, prepared.originalIds, try prepared.approval(driveBinding: drive.approvalBinding))
            }
            let current = activeSessionId
            let session = current ?? UUID().uuidString
            try TaskQueue.shared.enqueueBatch(batch, sessionId: session)
            if current == nil { pauseRequested = false }
            lastStartError = nil
            resultSessionId = nil
            dispatchSessionId = session
            drainExecutionQueue()
            return true
        } catch {
            lastStartError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func enqueueOrStart(plan: ScrapePlan, drive: any CloudDrive, actionIds: [String]? = nil, retryOfRunId: String? = nil) -> Bool {
        guard !isRollingBack, undoSessionId == nil, !isCancellingSession else {
            lastStartError = "正在停止或撤销任务，请等待后再执行"
            return false
        }
        guard plan.accountId == drive.accountId, plan.provider == drive.kind.rawValue else {
            lastStartError = "当前网盘账号与计划不匹配，请重新打开预览"
            return false
        }
        guard !retryDriveMismatch(retryOfRunId, plan: plan, drive: drive) else {
            lastStartError = "原任务所属网盘账号或服务器已变化，未重试"
            return false
        }
        if let binding = plan.scanBinding, !binding.isEmpty && binding != drive.approvalBinding {
            lastStartError = "账号凭据或端点已变化，请重新扫描确认后执行"
            return false
        }
        if retryOfRunId == nil {
            guard let current = PlanAndTaskStore.shared.pendingPlan(id: plan.id), current == plan else {
                lastStartError = "预览已变化，请重新核对作品后执行"
                return false
            }
            let eligible = Set(Self.executableActionIds(plan: current))
            if let actionIds, !Set(actionIds).isSubset(of: eligible) {
                lastStartError = "勾选范围已变化，请重新核对作品后执行"
                return false
            }
        }
        lastStartError = nil
        let history = PlanAndTaskStore.shared.tasks
        let parent = history.first { $0.id == retryOfRunId && $0.accountId == plan.accountId && $0.planId == plan.id }
        if let parent {
            let rootId = TaskRunHistory.rootId(of: parent, in: history)
            if pendingQueue.contains(where: { $0.isRetry(of: parent, in: history) }) {
                lastStartError = "该任务已有排队中的重试，请先等待执行或移出队列"
                return false
            }
            if currentRuns.contains(where: {
                $0.accountId == parent.accountId && $0.planId == parent.planId
                    && TaskRunHistory.rootId(of: $0, in: history) == rootId
            }) {
                lastStartError = "该任务正在执行，请等待当前尝试结束后重试"
                return false
            }
        }
        let sessionId = parent?.executionSessionId ?? activeSessionId ?? UUID().uuidString
        if let activeSessionId, activeSessionId != sessionId {
            lastStartError = "请先完成或取消当前整理，再重试这段历史"
            return false
        }
        let earlierInLane = retryOfRunId == nil && pendingQueue.contains {
            $0.executionSessionId == sessionId && Self.sameLane($0.accountId, plan.accountId)
        }
        guard let raw = PlanAndTaskStore.shared.plans.first(where: { $0.id == plan.id && $0.accountId == plan.accountId }) else {
            lastStartError = "原计划已移除，请重新扫描确认"
            return false
        }
        guard !historyBindingMismatch(raw, drive: drive) else {
            lastStartError = "原计划包含其他账号凭据下的执行记录，请重新扫描确认"
            return false
        }
        let requested = actionIds ?? (retryOfRunId == nil ? Self.executableActionIds(plan: plan) : nil)
        if (pauseRequested && activeSessionId != nil) || !canStartLane || isExecuting(accountId: plan.accountId)
            || ScanPlanUpdater.isAccountScanning(plan.accountId) || earlierInLane
            || hasPausedPredecessor(accountId: plan.accountId, sessionId: sessionId, retry: parent) {
            do {
                let prepared = try prepareSubmission(plan: raw, requested: requested, retryOfRunId: retryOfRunId)
                let approval = try prepared.approval(driveBinding: drive.approvalBinding)
                try TaskQueue.shared.enqueueApproved(plan: prepared.plan, actionIds: prepared.originalIds, approval: approval,
                    retryOfRunId: retryOfRunId, retryRootRunId: parent.map { TaskRunHistory.rootId(of: $0, in: history) },
                    executionSessionId: sessionId)
                resultSessionId = nil
                dispatchSessionId = sessionId
                return true
            } catch {
                lastStartError = "无法保存排队任务：\(error.localizedDescription)"
                return false
            }
        }
        return start(plan: raw, drive: drive, actionIds: requested, retryOfRunId: retryOfRunId, executionSessionId: sessionId)
    }

    private func hasPausedPredecessor(accountId: String, sessionId: String, retry: TaskRun?) -> Bool {
        let history = PlanAndTaskStore.shared.tasks
        return history.contains { run in
            guard run.executionSessionId == sessionId, run.status == "paused", Self.sameLane(run.accountId, accountId) else { return false }
            guard let retry, run.planId == retry.planId, run.accountId == retry.accountId else { return true }
            return TaskRunHistory.rootId(of: run, in: history) != TaskRunHistory.rootId(of: retry, in: history)
        }
    }

    public func drainExecutionQueue() { drainExecutionQueue(allowLegacy: false) }

    private func drainExecutionQueue(allowLegacy: Bool) {
        guard !pauseRequested, !isCancellingSession, !isRollingBack, undoSessionId == nil, canStartLane else { return }
        let session = dispatchSessionId
        let store = PlanAndTaskStore.shared
        let eligible = pendingQueue.filter { item in
            item.executionSessionId.map { $0 == session } ?? allowLegacy
        }
        let paused = store.tasks.filter { $0.status == "paused" && $0.executionSessionId == session }
        let recoveries = eligible.filter { item in paused.contains { item.isRetry(of: $0, in: store.tasks) } }
        let queued = Set(recoveries.map(\.id))
        // Let an explicitly authorized retry settle the predecessor that blocks its lane.
        let queue = recoveries + eligible.filter { !queued.contains($0.id) }
        var blockedAccounts: [String] = []
        var firstError: String?
        for item in queue {
            guard canStartLane else { break }
            guard !isExecuting(accountId: item.accountId),
                  !blockedAccounts.contains(where: { Self.sameLane($0, item.accountId) }) else { continue }
            if ScanPlanUpdater.isAccountScanning(item.accountId) {
                blockedAccounts.append(item.accountId)
                firstError = firstError ?? "原账号仍在扫描，扫描结束后继续整理"
                continue
            }
            if let session = item.executionSessionId, hasPausedPredecessor(accountId: item.accountId, sessionId: session,
                    retry: store.tasks.first(where: { $0.id == item.retryOfRunId })) {
                blockedAccounts.append(item.accountId)
                firstError = firstError ?? "原账号有待核实的操作，请在任务详情核实后重试"
                continue
            }
            guard let plan = store.plans.first(where: { $0.id == item.planId && $0.accountId == item.accountId }),
                  let drive = driveResolver?(item.accountId) else {
                blockedAccounts.append(item.accountId)
                firstError = firstError ?? "排队任务的原计划或账号不可用，请核对后重试"
                continue
            }
            if !startQueued(item, plan: plan, drive: drive) {
                blockedAccounts.append(item.accountId)
                firstError = firstError ?? lastStartError ?? "排队任务尚未开始，请核对原账号和计划"
            }
        }
        if session != nil { blockingQueueMessage = firstError }
    }

    func finishSessionIfDrained(_ id: String?) {
        guard let id, id == dispatchSessionId, !isCancellingSession, undoSessionId == nil,
              !lanes.contains(where: { $0.run.executionSessionId == id }),
              !pendingQueue.contains(where: { $0.executionSessionId == id }) else { return }
        let completed = PlanAndTaskStore.shared.tasks.filter { $0.executionSessionId == id }
        guard !completed.contains(where: { $0.status == "paused" || $0.status == "running" }) else { return }
        resultSessionId = completed.isEmpty ? nil : id
        dispatchSessionId = nil
        pauseRequested = false
        blockingQueueMessage = nil
    }

    public func withdrawQueuedWork(id: String) {
        guard let item = TaskQueue.shared.items.first(where: { $0.id == id }), !isCancellingSession, undoSessionId == nil else { return }
        do {
            try TaskQueue.shared.withdraw(id: id)
        } catch {
            pauseRequested = true
            blockingQueueMessage = "排队记录未移出，已暂停派发，请检查存储后重试"
            lastStartError = blockingQueueMessage
            return
        }
        drainExecutionQueue()
        finishSessionIfDrained(item.executionSessionId)
    }

    @discardableResult
    public func cancelSession(id: String) async -> Bool {
        guard activeSessionId == id, !isCancellingSession, !isRollingBack, undoSessionId == nil else { return false }
        isCancellingSession = true
        defer { isCancellingSession = false }
        return await stopSessionWork(id: id)
    }

    private func stopSessionWork(id: String) async -> Bool {
        let hadQueuedWork = pendingQueue.contains { $0.executionSessionId == id }
        do {
            try TaskQueue.shared.removeSession(id: id)
        } catch {
            pauseRequested = true
            blockingQueueMessage = "无法移出排队作品，已暂停派发：\(error.localizedDescription)"
            lastStartError = blockingQueueMessage
            return false
        }
        let workers = lanes.filter { $0.run.executionSessionId == id }
        for lane in workers { stop(runId: lane.run.id) }
        for lane in workers { if let task = lane.task { await task.value } }
        // Interrupted attempts keep their approval and WAL, even if a user closes this session.
        let store = PlanAndTaskStore.shared
        for var run in store.tasks where run.executionSessionId == id && run.status == "paused" {
            run.status = "stopped"
            run.finishedAt = Date()
            run.message = "已停止，保留已确认写入；待核实操作仍保留在详情"
            store.saveTask(run)
        }
        if hadQueuedWork, var last = store.tasks.first(where: { $0.executionSessionId == id }),
           !store.tasks.contains(where: { $0.executionSessionId == id && $0.status == "stopped" }) {
            last.status = "stopped"
            last.message = "已停止，未执行的排队作品已退回预览"
            store.saveTask(last)
        }
        pauseRequested = false
        dispatchSessionId = nil
        resultSessionId = store.tasks.contains(where: { $0.executionSessionId == id }) ? id : nil
        blockingQueueMessage = nil
        return true
    }

    /// 确认框只授权当时这一轮的执行尝试和排队项。在途回执可能改变进度，不改变身份。
    struct PausedRollbackTarget: Equatable {
        struct Attempt: Hashable {
            let id: String
            let accountId: String
            let planId: String
            let startedAt: Date
            let binding: String?

            init(_ run: TaskRun) {
                id = run.id
                accountId = run.accountId
                planId = run.planId
                startedAt = run.startedAt
                binding = run.executionDriveBinding
            }
        }

        let id: String
        fileprivate let attempts: Set<Attempt>
        fileprivate let queuedIDs: Set<String>
    }

    static func hasRollbackableOperations(runId: String) -> Bool {
        OperationJournal.shared.hasRollbackableRows(runId: runId)
            || ReversibleWalStore.shared.rows(taskId: runId).contains {
                $0.state == "applied" && $0.participatesInUndo
            }
    }

    func pausedRollbackTarget(id: String) -> PausedRollbackTarget? {
        guard !id.isEmpty, !isCancellingSession, !isRollingBack, undoSessionId == nil,
              activeSessionId == id, lanes.allSatisfy({
                  $0.run.executionSessionId == id && $0.paused && !$0.stopRequested && !$0.automaticallyVerifying
              }) else { return nil }
        let runs = PlanAndTaskStore.shared.tasks.filter { $0.executionSessionId == id }
        guard !lanes.isEmpty || runs.contains(where: { $0.status == "paused" }),
              !runs.contains(where: { manuallyVerifyingRunIds.contains($0.id) }),
              runs.contains(where: { Self.hasRollbackableOperations(runId: $0.id) }) else { return nil }
        return PausedRollbackTarget(id: id, attempts: Set(runs.map(PausedRollbackTarget.Attempt.init)),
            queuedIDs: Set(pendingQueue.filter { $0.executionSessionId == id }.map(\.id)))
    }

    func stopAndRollbackSession(_ target: PausedRollbackTarget) async -> RollbackSummary {
        let id = target.id
        guard !Task.isCancelled, pausedRollbackTarget(id: id) == target else {
            return .blocked("任务状态或本轮范围已变化，请重新确认")
        }
        // 停止派发并等待在途写入。只读核实期间仍锁住派发，不能提前取得会阻止核实的回滚锁。
        do {
            isCancellingSession = true
            defer { isCancellingSession = false }
            guard await stopSessionWork(id: id) else {
                return .blocked(lastStartError ?? "未能停止本轮任务，未回滚")
            }
            let store = PlanAndTaskStore.shared
            let runs = store.tasks.filter { $0.executionSessionId == id }
            guard activeSessionId == nil, resultSessionId == id,
                  Set(runs.map(PausedRollbackTarget.Attempt.init)) == target.attempts,
                  !runs.contains(where: { $0.status == "running" || $0.status == "paused" }) else {
                return .blocked("任务状态已变化，请核对本轮记录，未回滚")
            }
            do {
                try store.validateTaskArchive()
            } catch {
                return .blocked("停止状态未能核实，未回滚。请检查本地存储和任务记录。")
            }
            // 所有账号先核实，再逆序撤销，避免较早的写入仍未决时先撤销其他账号。
            for run in runs where Self.needsReconciliation(run.id) {
                guard !Task.isCancelled, !ScanPlanUpdater.isAccountScanning(run.accountId),
                      let drive = driveResolver?(run.accountId) else {
                    return .blocked("本轮已停止，无法核实原网盘账号，未回滚")
                }
                if let error = rollbackIdentityError(runId: run.id, drive: drive) { return .blocked(error) }
                let report = await JournalReconciler.reconcileTask(taskId: run.id, drive: drive)
                guard report.stillUncertain == 0, !Self.needsReconciliation(run.id) else {
                    return .blocked("本轮已停止，任务 \(run.id) 仍有操作待核实，未回滚。请核实后重试。")
                }
            }
            guard !Task.isCancelled, store.tasks.filter({ $0.executionSessionId == id }) == runs else {
                return .blocked("本轮已停止，核实中断或任务已变化，未回滚")
            }
        }
        return await rollbackSession(id: id)
    }

    static func needsReconciliation(_ runId: String) -> Bool {
        ReversibleWalStore.shared.hasUncertain(taskId: runId)
            || OperationJournal.shared.uncertainRows().contains { $0.runId == runId }
    }

    private func rollbackIdentityError(runId: String, drive: any CloudDrive) -> String? {
        let run = PlanAndTaskStore.shared.tasks.first(where: { $0.id == runId })
        let rows = ReversibleWalStore.shared.rows(taskId: runId)
        guard rows.allSatisfy({ $0.accountId.isEmpty || $0.accountId == drive.accountId }),
              run.map({ $0.matchesExecutionDrive(drive) })
                ?? (!rows.isEmpty && rows.allSatisfy { $0.accountId == drive.accountId }) else {
            return "记录与原网盘账号不匹配，未撤销"
        }
        if !drive.approvalBinding.isEmpty,
           AccountStore.shared.approvalBinding(for: drive.accountId) != drive.approvalBinding {
            return "原账号登录已变化，未撤销"
        }
        return nil
    }

    private func hasNewerRollbackableWrite(than run: TaskRun, in runs: [TaskRun], excludingSession: String? = nil) -> Bool {
        runs.contains { later in
            guard later.startedAt > run.startedAt || (later.startedAt == run.startedAt && later.id > run.id),
                  excludingSession == nil || later.executionSessionId != excludingSession,
                  Self.sameLane(later.accountId, run.accountId) else { return false }
            let summary = Self.rollbackSummary(runId: later.id)
            return summary.total > summary.undone
                || OperationJournal.shared.rows(forRunId: later.id).contains { $0.status == .applied || $0.status == .undoPrepared }
        }
    }

    public func rollbackSession(id: String) async -> RollbackSummary {
        guard !isRunning, !isCancellingSession, !isRollingBack, undoSessionId == nil, activeSessionId == nil else {
            return .blocked("整理还未结束，请先停止整理并核对待处理操作")
        }
        let allRuns = PlanAndTaskStore.shared.tasks
        let runs = allRuns.filter { $0.executionSessionId == id }.sorted {
            $0.startedAt == $1.startedAt ? $0.id > $1.id : $0.startedAt > $1.startedAt
        }
        guard !runs.isEmpty else { return .blocked("找不到原整理记录，未撤销") }
        guard !runs.contains(where: { manuallyVerifyingRunIds.contains($0.id) || Self.needsReconciliation($0.id) }) else {
            return .blocked("本轮仍有操作待核实，请核实后再回滚")
        }
        var eligible: [(TaskRun, any CloudDrive)] = []
        for run in runs {
            let summary = Self.rollbackSummary(runId: run.id)
            let journal = OperationJournal.shared.rows(forRunId: run.id)
            guard summary.total > summary.undone || journal.contains(where: { $0.status == .applied || $0.status == .undoPrepared })
                else { continue }
            if hasNewerRollbackableWrite(than: run, in: allRuns, excludingSession: id) {
                return .blocked("原账号有更新的整理写入，请先在已完成任务中回滚更新的记录")
            }
            guard !ScanPlanUpdater.isAccountScanning(run.accountId),
                  let drive = driveResolver?(run.accountId) else { return .blocked("原网盘账号正在扫描或不可用，未撤销") }
            if let message = rollbackIdentityError(runId: run.id, drive: drive) { return .blocked(message) }
            eligible.append((run, drive))
        }
        undoSessionId = id
        defer { undoSessionId = nil; sessionUndoRunId = nil }
        var undone = 0, total = 0, preserved = 0
        for (run, drive) in eligible {
            sessionUndoRunId = run.id
            let cancellation = TaskCancellation.shared
            let request: TaskControl
            do {
                if let current = cancellation.controls[run.id], current.mode == "undo", ["requested", "undoing"].contains(current.state) {
                    request = current
                } else {
                    request = try cancellation.request(taskId: run.id, accountId: run.accountId, undo: true)
                }
            } catch {
                return RollbackSummary(total: total, undone: undone, failed: 1, errors: [error.localizedDescription], preservedAssets: preserved)
            }
            let control = await cancellation.apply(control: request, drive: drive)
            let counts = Self.rollbackSummary(runId: run.id)
            total += counts.total
            undone += counts.undone
            preserved += counts.preservedAssets
            guard control.state == "completed" else {
                return RollbackSummary(total: total, undone: undone, failed: 1,
                    errors: [PlanAndTaskStore.shared.tasks.first(where: { $0.id == run.id })?.message
                        ?? "撤销暂停，请打开任务详情核对原账号的备份或待核实操作"], preservedAssets: preserved)
            }
        }
        dismissSessionResult(id: id)
        return RollbackSummary(total: total, undone: undone, failed: 0, errors: [], preservedAssets: preserved)
    }

    /// 汇总实际 WAL 终态；中途暂停也保留已撤销项，不把暂存辅助目录算作业务操作。
    public nonisolated static func rollbackSummary(
        runId: String, errors: [String] = [], missingBackups: [MissingBackup] = [], unverifiedAssets: [UnverifiedAsset] = []
    ) -> RollbackSummary {
        let ignored: Set<String> = ["skipped", "not_applied", "substitution_output"]
        let rows = ReversibleWalStore.shared.rows(taskId: runId).filter { $0.participatesInUndo && !ignored.contains($0.state) }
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
        guard !isRollingBack, !isCancellingSession, lanes.allSatisfy({ $0.run.id == runId }),
              (undoSessionId == nil || sessionUndoRunId == runId),
              !ScanPlanUpdater.isAccountScanning(drive.accountId) else {
            return RollbackSummary(total: 0, undone: 0, failed: 1, errors: ["其他任务正在执行或撤销，请等待其停止后重试"])
        }
        if let error = rollbackIdentityError(runId: runId, drive: drive) {
            return RollbackSummary(total: 0, undone: 0, failed: 1, errors: [error])
        }
        let history = PlanAndTaskStore.shared.tasks
        if let run = history.first(where: { $0.id == runId }), hasNewerRollbackableWrite(than: run, in: history) {
            return RollbackSummary(total: 0, undone: 0, failed: 1, errors: ["原账号存在更新的整理操作，请先回滚后执行的批次"])
        }
        // 在等待正向任务结束之前占用逆向锁，阻止重入和队列启动。
        isRollingBack = true
        defer { isRollingBack = false }
        await stopAndWait(runId: runId)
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
                    .filter { $0.participatesInUndo && !["skipped", "not_applied", "substitution_output"].contains($0.state) }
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
            // 先移动分集与字幕，再归并季目录，最后移动整剧。不能依赖用户勾选顺序。
            let base = p * 5
            if a.op == "mkdir", a.mediaKind == "collection" { return ExecPhases.move * 5 + 1 }
            if a.op == "move", a.kind == "folder", a.mediaKind == "movie" { return base + 2 }
            if a.isVersionArchiveFolderMove, a.mediaKind == "collection" { return base + 3 }
            if a.isSurplusEpisode { return base + 4 }
            if a.isVersionArchiveFolderMove, a.mediaKind == "tv", a.season == nil { return base + 2 }
            if a.op == "move", a.kind == "folder", a.season != nil { return base + 1 }
            return base + (a.op == "rename" && a.kind != "folder" ? 1 : 0)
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
        if a.isSurplusEpisode { return "多余文件 · " + a.surplusDisposition }
        switch a.op {
        case "rename": return "改名 \(a.oldName) → \(a.newName)"
        case "mkdir": return "新建 \(a.newName)"
        case "move": return "移动 \(a.oldName) → \(a.destLabel ?? a.destParentId ?? "")"
        case "artwork": return "上传 \(a.newName)"
        case "delete", "trash": return "删除 \(a.oldName)"
        default: return a.op
        }
    }

    nonisolated static func resolveSource(action: PlanAction, refs: [String: String]) -> String? {
        guard let ref = action.sourceDirectoryRef else { return action.fileId }
        return refs["action:\(ref)"]
    }

    nonisolated public static func resolveDest(action: PlanAction, refs: [String: String]) -> String? {
        if let dp = action.destParentId, !dp.isEmpty { return dp }
        guard let ref = action.destRef, !ref.isEmpty, let hit = refs["action:\(ref)"], !hit.isEmpty else { return nil }
        return hit
    }

    nonisolated static func unresolvedMoves(_ actions: [PlanAction], refs: [String: String]) -> Set<String> {
        Set(actions.compactMap { action in
            guard action.op == "move", !action.done, action.enabled,
                  !action.isRetentionMove,
                  resolveDest(action: action, refs: refs) == nil ||
                    (action.sourceDirectoryRef != nil && resolveSource(action: action, refs: refs) == nil) else { return nil }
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

    private func retryDriveMismatch(_ runId: String?, plan: ScrapePlan, drive: any CloudDrive) -> Bool {
        guard let runId, let run = PlanAndTaskStore.shared.tasks.first(where: { $0.id == runId }) else { return false }
        return run.planId != plan.id || !run.matchesExecutionDrive(drive)
    }

    private func historyBindingMismatch(_ plan: ScrapePlan, drive: any CloudDrive) -> Bool {
        guard plan.scanBinding?.isEmpty != false else { return false }
        let linked = Set(plan.executionRunIds ?? [])
        let priorScans = Set(plan.scanPriorRunIds ?? [])
        return PlanAndTaskStore.shared.tasks.contains {
            $0.accountId == plan.accountId && ($0.planId == plan.id || linked.contains($0.id))
                && !priorScans.contains($0.id) && !$0.matchesExecutionDrive(drive)
        }
    }

    /// 在创建尝试、预留动作或收口旧暂停记录之前完成同步启动检查。
    private func startBlockReason(plan: ScrapePlan, drive: any CloudDrive) -> String? {
        guard plan.accountId == drive.accountId, plan.provider == drive.kind.rawValue else {
            return "当前网盘账号与计划不匹配，请重新打开预览"
        }
        if !drive.approvalBinding.isEmpty,
           AccountStore.shared.approvalBinding(for: drive.accountId) != drive.approvalBinding {
            return "账号凭据或服务器地址已变更，为防止误操作已中止执行，请重新扫描确认"
        }
        if ReversibleWalStore.shared.hasStorageCorruption {
            return ReversibleWalStore.shared.lastStorageError ?? "可逆日志已损坏，已阻止写入以保护历史记录"
        }
        let accountRuns = Set(PlanAndTaskStore.shared.tasks.filter { Self.sameLane($0.accountId, plan.accountId) }.map(\.id))
        let journalRows = OperationJournal.shared.uncertainRows().filter { accountRuns.contains($0.runId) }
        let walRows = ReversibleWalStore.shared.uncertainRecords().filter { $0.accountId.isEmpty || Self.sameLane($0.accountId, plan.accountId) }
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
        guard canStartLane, !isExecuting(accountId: item.accountId), !isCancellingSession,
              !pauseRequested, !ScanPlanUpdater.isAccountScanning(item.accountId) else { return false }
        if PlanAndTaskStore.shared.tasks.contains(where: {
            $0.queuedItemId == item.id && $0.planId == item.planId && $0.accountId == item.accountId
        }) {
            // The attempt has already been persisted. A crash before queue cleanup must not run it again.
            TaskQueue.shared.remove(id: item.id)
            lastStartError = nil
            return true
        }
        guard TaskQueue.shared.items.contains(item), item.planId == plan.id, item.accountId == plan.accountId,
              item.provider == plan.provider, item.actionIds != nil, item.approval != nil else {
            lastStartError = "此排队任务缺少可核验的确认记录，请移出队列后重新预览提交"
            return false
        }
        do { try TaskQueue.shared.validateArchive() }
        catch {
            lastStartError = "排队存档无法核验，请重新打开应用后核对"
            return false
        }
        if item.executionSessionId == nil, isRunning || activeSessionId != nil {
            lastStartError = "请先完成现有整理，再启动这条旧队列"
            return false
        }
        if let session = item.executionSessionId {
            let other = activeSessionId
            guard other == nil || other == session,
                  !hasPausedPredecessor(accountId: item.accountId, sessionId: session,
                    retry: PlanAndTaskStore.shared.tasks.first(where: { $0.id == item.retryOfRunId })) else {
                lastStartError = "有未完成的整理或待核实操作，请先在详情中处理"
                return false
            }
        }
        guard start(plan: plan, drive: drive, actionIds: item.actionIds, retryOfRunId: item.retryOfRunId,
                    retryRootRunId: item.retryRootRunId, queuedItem: item,
                    executionSessionId: item.executionSessionId ?? UUID().uuidString) else { return false }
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
        queuedItem: QueuedTaskItem? = nil,
        executionSessionId: String? = nil
    ) -> Bool {
        guard !isRollingBack, undoSessionId == nil, !isCancellingSession else {
            lastStartError = "正在撤销任务，请等待完成后执行"
            return false
        }
        guard !retryDriveMismatch(retryOfRunId, plan: plan, drive: drive) else {
            lastStartError = "原任务所属网盘账号或服务器已变化，未重试"
            return false
        }
        if let binding = plan.scanBinding, !binding.isEmpty && binding != drive.approvalBinding {
            lastStartError = "账号凭据或端点已变化，请重新扫描确认后执行"
            return false
        }
        guard canStartLane, !isExecuting(accountId: plan.accountId),
              !ScanPlanUpdater.isAccountScanning(plan.accountId) else {
            lastStartError = "原账号正在扫描或执行，请等待当前操作结束"
            return false
        }
        guard !historyBindingMismatch(plan, drive: drive) else {
            lastStartError = "原计划包含其他账号凭据下的执行记录，请重新扫描确认"
            return false
        }
        if let reason = startBlockReason(plan: plan, drive: drive) {
            lastStartError = reason
            return false
        }
        let prepared: Submission
        do {
            prepared = try prepareSubmission(plan: plan, requested: actionIds,
                retryOfRunId: retryOfRunId, approved: queuedItem?.approval, queuedItemId: queuedItem?.id)
            if let queuedItem {
                guard let saved = queuedItem.approval, saved.scopeVersion == nil || saved.scopeVersion == 2,
                      saved.scopeVersion == nil || (saved.allowedWriteIds.map { Set(prepared.requestedIds).isSubset(of: Set($0)) } == true),
                      try prepared.approval(driveBinding: drive.approvalBinding, scopeVersion: saved.scopeVersion,
                        allowedWriteIds: saved.allowedWriteIds) == saved else {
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
        var preparedPlan = prepared.plan
        if preparedPlan.scanBinding?.isEmpty != false, !drive.approvalBinding.isEmpty {
            preparedPlan.scanBinding = drive.approvalBinding
        }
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
        run.failedActionIds = []
        var executionSnapshot = preparedPlan.executionSnapshot(actionIds: requestedIds)
        for index in executionSnapshot.actions.indices { executionSnapshot.actions[index].error = nil }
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
        run.executionSessionId = executionSessionId
        run.executionDriveBinding = drive.approvalBinding
        let plan: ScrapePlan
        do {
            plan = try PlanAndTaskStore.shared.registerExecution(run, plan: preparedPlan, requested: requestedIds)
        } catch {
            lastStartError = "执行快照无法保存，任务未启动：\(error.localizedDescription)"
            return false
        }
        if lanes.isEmpty {
            pauseRequested = false
            BackgroundTaskManager.shared.begin()
        }
        let lane = Lane(run: run, namespace: Self.namespace(plan.accountId))
        lanes.append(lane)
        if let executionSessionId {
            dispatchSessionId = executionSessionId
            resultSessionId = nil
            blockingQueueMessage = nil
        }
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
        let metrics = ExecutionMetrics()
        lane.task = ExecutionMetrics.$current.withValue(metrics) { Task { [self] in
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
            let movingDirectories = Set(ordered.compactMap { planActions[$0]?.sourceDirectoryRef })
                .union(ordered.filter { planActions[$0]?.op == "mkdir" && planActions[$0]?.mediaKind == "collection" })
            var mkdirRefs: [String: String] = [:]
            let priorApplied = prepared.priorRecords
            let (idRemap, priorDirectories) = Self.priorLocations(priorApplied, paths: drive.kind.idsArePaths)
            let reusedDependencies = prepared.scopeIds.subtracting(requestedIds)
            var checkedDependencies = Set<String>()
            @MainActor func verifyReusedDirectory(_ id: String) async -> String? {
                let reference = "action:\(id)"
                if let known = mkdirRefs[reference] { return known }
                guard checkedDependencies.insert(id).inserted, !Task.isCancelled, !lane.stopRequested,
                      let directory = priorDirectories[id], let action = planActions[id] else { return nil }
                if movingDirectories.contains(id),
                   priorApplied.last(where: { $0.actionId == id && $0.operation == "mkdir" })?.state != "applied" { return nil }
                let parent = idRemap.resolveOrSelf(directory.parent)
                if let ancestor = action.destRef, !ancestor.isEmpty {
                    guard await verifyReusedDirectory(ancestor) == parent else { return nil }
                }
                let expected = idRemap.resolveOrSelf(directory.id)
                // A stable ID alone does not prove the folder is still at the approved location.
                guard let found = try? await drive.uniqueEntry(parentId: parent, name: directory.name),
                      !Task.isCancelled, !lane.stopRequested,
                      found.isDir, found.fileId == expected, found.fileName == directory.name else { return nil }
                mkdirRefs[reference] = expected
                return expected
            }
            for id in reusedDependencies.sorted() { _ = await verifyReusedDirectory(id) }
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
                    run.failedActionIds?.insert(actionId)
                    if let err { run.errors.append(err) }
                    syncPlanAction(actionId, done: false, error: err, recordInHistory: false)
                    if let failed = planActions[actionId], failed.archiveVideoId != nil && (failed.op == "rename" || failed.op == "move") {
                        for dep in ConflictPolicy.dependentActionIds(conflictAction: failed, allActions: Array(planActions.values)) {
                            deferredByDep[dep] = "增量归档的前置操作未完成，已保留关联文件"
                        }
                    }
                }
                lane.actionIds.removeAll { $0 == actionId }
                lane.run = run
            }

            @MainActor func interrupt(_ reason: TaskResult.Interruption, actionId: String? = nil) {
                guard !lane.stopRequested, !Task.isCancelled else { return }
                if run.interruption == nil {
                    run.interruption = reason
                    run.interruptionActionId = actionId
                }
                recoveryPauseReason = recoveryPauseReason ?? "遇到错误，任务已自动停止"
            }

            @MainActor func recordFailure(_ error: Error, actionId: String, message: String) {
                streak += 1
                recordOutcome(actionId: actionId, ok: false, err: message)
                if let reason = TaskResult.Interruption.from(error, provider: drive.kind) {
                    interrupt(reason, actionId: actionId)
                } else if streak >= Self.maxConsecutiveFails {
                    interrupt(.consecutiveFailures)
                }
            }

            @MainActor func waitIfPaused() async -> Bool {
                // 暂停请求发出后，仍可能有一批在途回执到达。进入等待时再保存一次，不在轮询中写盘。
                if lane.paused { self.checkpointProgress() }
                while lane.paused && !lane.stopRequested && !Task.isCancelled {
                    if run.status != "paused" {
                        run.status = "paused"
                        run.message = "已暂停"
                        lane.run = run
                    }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                if lane.stopRequested || Task.isCancelled {
                    stoppedEarly = true
                    return false
                }
                if run.status == "paused" {
                    streak = 0
                    run.status = "running"
                    run.message = "继续执行…"
                    lane.run = run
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
                    let createdId = try await tx.mkdir(action: act.id, parent: parent, name: act.newName,
                                                       requireNew: movingDirectories.contains(act.id) || act.mediaKind == "collection")
                    mkdirRefs["action:\(act.id)"] = createdId
                    return (createdId, nil)

                case "move":
                    if act.isSurplusEpisode, let members = act.surplusFiles {
                        let files = updatedPlan.actions.filter { $0.groupId == act.groupId && $0.kind == "file" }
                        for number in Set(members.filter { $0.evidence?.isDir != true }.map(\.season)) {
                            let season = act.requiredVideos(in: files, season: number)
                            guard !season.isEmpty, season.allSatisfy({
                                $0.blocked == nil && ($0.op == "skip" || $0.done || !$0.enabled)
                            }) else { throw DriveError.invalidInput("该季尚未整理完成，多余文件已留在原地") }
                        }
                        let title = planGroups[act.groupId]?.title ?? act.oldName
                        try await DuplicateRetentionPlanner.moveSurplusBatch(action: act, workTitle: title, ops: tx,
                            prior: priorApplied, canContinue: {
                                guard !lane.stopRequested else { return false }
                                return await waitIfPaused()
                            })
                        return (nil, "多余文件已移入保留区")
                    }
                    guard let rawFid = Self.resolveSource(action: act, refs: mkdirRefs) else {
                        throw DriveError.invalidInput("缺少移动源或季目录创建回执")
                    }
                    if act.isMovieCollectionMemberMove, act.sourceDirectoryRef == nil {
                        // 不把中途加入的影片、未选版本或整理失败的目录一并移入合集。
                        let rows = updatedPlan.actions.filter { $0.groupId == act.groupId }
                        let files = rows.filter { $0.kind == "file" && $0.parentId == rawFid }
                        let expected = Set(files.compactMap(\.fileId).map(idRemap.resolveOrSelf))
                        let contents = try await drive.list(folderId: idRemap.resolveOrSelf(rawFid))
                        guard !expected.isEmpty, !contents.contains(where: \.isDir),
                              Set(contents.filter(ScannerTreeEngine.isVideo).map(\.fileId)) == expected,
                              files.allSatisfy({ $0.op == "skip" || !$0.enabled || $0.done }),
                              !rows.contains(where: { $0.op == "rename" && $0.enabled && $0.selected && !$0.done }) else {
                            throw DriveError.invalidInput("电影目录内容已变化或尚未整理完成，请核对后重新扫描")
                        }
                    }
                    if let ref = act.sourceDirectoryRef {
                        let collection = act.mediaKind == "collection"
                        let members = updatedPlan.actions.filter {
                            $0.op == "move" && $0.destRef == ref && (collection ? $0.isMovieCollectionMemberMove : $0.groupId == act.groupId)
                        }
                        let required = collection ? "folder" : "file"
                        guard members.contains(where: { $0.kind == required && $0.done }),
                              members.allSatisfy({ $0.done || (!collection && (!$0.enabled || !$0.selected)) }) else {
                            throw DriveError.invalidInput("目录内的文件或电影尚未全部移入，已暂停移动目录")
                        }
                        // 只允许搬运本次任务写入的内容，避免将其他客户端的文件带走。
                        let completed = members.filter(\.done)
                        let expected = Set(completed.compactMap {
                            Self.resolveSource(action: $0, refs: mkdirRefs).map(idRemap.resolveOrSelf)
                        })
                        let contents = try await drive.list(folderId: rawFid)
                        guard !expected.isEmpty, expected.count == completed.count,
                              expected == Set(contents.map(\.fileId)) else {
                            throw DriveError.invalidInput("目录内容已变化，未移动，请重新扫描")
                        }
                    }
                    if act.isVersionArchiveFolderMove, act.season == nil, planGroups[act.groupId]?.mergedTVRoots != nil,
                       updatedPlan.actions.contains(where: {
                           $0.groupId == act.groupId && $0.op == "move" && $0.season != nil &&
                           $0.enabled && $0.selected && !$0.done && !$0.isRetentionMove
                       }) {
                        throw DriveError.invalidInput("分集或季目录尚未归并完成，暂停整剧归档")
                    }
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
                    if act.isRetentionMove {
                        let group = planGroups[act.groupId]
                        let title = (group?.title.isEmpty == false ? group?.title : group?.folderName) ?? act.oldName
                        let rec: RetentionZoneEngine.Record
                        if act.isSurplusEpisode {
                            let files = updatedPlan.actions.filter {
                                $0.groupId == act.groupId && $0.season == act.season && $0.kind == "file"
                            }
                            guard !files.isEmpty, files.allSatisfy({ file in
                                file.blocked == nil && (file.op == "skip" || file.done || !file.enabled)
                            }) else { throw DriveError.invalidInput("该季尚未整理完成，多余文件已留在原地") }
                            rec = try await DuplicateRetentionPlanner.moveSurplus(action: act, workTitle: title, ops: tx)
                        } else {
                            rec = try await DuplicateRetentionPlanner.moveVerifiedCopy(
                                action: act, workTitle: title, ops: tx, remap: idRemap, prior: priorApplied)
                        }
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
                    let created = try await Self.executeArtworkUpload(act, dest: dest, scope: scope, using: tx)
                    return (nil, created ? nil : "已存在")

                case "delete", "trash":
                    if act.kind == DuplicateRetentionPlanner.reviewedDelete {
                        try await DuplicateRetentionPlanner.deleteVerifiedCopy(action: act, ops: tx, remap: idRemap, prior: priorApplied)
                        return (nil, "已复核并删除副本，整理回滚不恢复该文件")
                    }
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
                if act.isRetentionMove {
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
                    let reason = TaskResult.Interruption.from(error, provider: drive.kind)
                    if reason == .authorization || reason == .storageFull { return false }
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
                          !lane.stopRequested && !Task.isCancelled && recoveryPauseReason == nil else { return outcome }
                    let delayMs = skipDelaysForTest ? 0 : delay
                    if RateLimitDetector.isRateLimitError(error) {
                        let limit = await gate.onRateLimited(backoffMs: delayMs)
                        run.message = "云盘限流，已降至 \(limit) 并发，等待后恢复（\(index + 1)/2）· \(label)"
                    } else {
                        await gate.postpone(backoffMs: delayMs)
                        run.message = "等待后自动核实云端状态（\(index + 1)/2）· \(label)"
                    }
                    lane.run = run
                    do {
                        if ReversibleWalStore.shared.hasUncertain(taskId: runId) {
                            _ = try await gate.withPermit(skipBackoff: skipDelaysForTest) {
                                guard !lane.stopRequested && !Task.isCancelled, await waitIfPaused() else { throw CancellationError() }
                                return await JournalReconciler.reconcileForwardAutomatically(taskId: runId, drive: drive, matchingArtwork: matchingArtwork)
                            }
                            guard !lane.stopRequested && !Task.isCancelled else { return .failure(CancellationError()) }
                            if ReversibleWalStore.shared.hasUncertain(taskId: runId) { continue }
                        }
                        guard !lane.stopRequested && !Task.isCancelled else { return .failure(CancellationError()) }
                        run.message = "正在恢复操作（\(index + 1)/2）· \(label)"
                        lane.run = run
                        // 完整入口回放已生效子步骤，补齐 mkdirRefs / idRemap；仅未生效步骤会重新写入。
                        let result = try await gate.withPermit(skipBackoff: skipDelaysForTest) {
                            guard !lane.stopRequested && !Task.isCancelled, await waitIfPaused() else { throw CancellationError() }
                            return try await operation()
                        }
                        return .success(result)
                    } catch { outcome = .failure(error) }
                }
                if case .failure(let error) = outcome, recoverable(error), !lane.stopRequested && !Task.isCancelled {
                    recoveryPauseReason = ReversibleWalStore.shared.hasUncertain(taskId: runId)
                        ? "自动核实两次后仍无法确认云端状态，任务已暂停，请检查相关日志"
                        : "等待并重试两次后仍未恢复，任务已暂停，可稍后继续"
                }
                return outcome
            }

            @MainActor func runSingleAction(_ id: String) async {
                guard !lane.stopRequested && !Task.isCancelled else { return }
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
                    lane.run = run
                    return
                }

                lane.actionIds = [id]
                let phase = ExecPhases.of(act.op)
                run.message = "\(ExecPhases.label(phase)) · \(Self.labelOf(act))"
                lane.run = run

                let resolvedDest = Self.resolveDest(action: act, refs: mkdirRefs).map { idRemap.resolveOrSelf($0) }
                // 汇总项没有单一文件或目标目录。真实移动由每个原件的可逆日志跟踪。
                let row = act.surplusFiles != nil ? nil : journal.prepare(
                    runId: runId, actionId: act.id, op: act.op, kind: act.kind,
                    fileId: Self.resolveSource(action: act, refs: mkdirRefs).map { idRemap.resolveOrSelf($0) },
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
                    requiresIntent: act.isRetentionMove ? act.id : nil) {
                    try await executeOne(act)
                }
                if case .failure = outcome, let confirmed = confirmedOutcome(act) { outcome = .success(confirmed) }

                // 数据源确实无此素材（如 TMDB 暂无单集剧照）：记为跳过，标已完成但不计入历史、不重试、不计失败
                if case .failure(let err) = outcome, err is ArtworkUnavailableError {
                    await gate.onSuccess()
                    if let row { journal.markSkipped(rowId: row.id, error: err.localizedDescription) }
                    recordOutcome(actionId: act.id, ok: false, noopNote: err.localizedDescription, markDone: true, err: nil)
                    return
                }

                // 海报 / NFO 上传失败退避重试（2s -> 5s）；若 WAL 已存在 uncertain/prepared 行则严禁重试
                if case .failure(let error) = outcome, act.op == "artwork", !lane.stopRequested, recoveryPauseReason == nil,
                   TaskResult.Interruption.from(error, provider: drive.kind) == nil,
                   !ReversibleWalStore.shared.hasUncertain(taskId: runId) {
                    for (idx, waitNs) in Self.uploadRetryDelaysNs.enumerated() {
                        if lane.stopRequested || Task.isCancelled || ReversibleWalStore.shared.hasUncertain(taskId: runId) { break }
                        run.message = "上传 \(act.newName) 失败，稍后第 \(idx + 1)/\(Self.uploadRetryDelaysNs.count) 次重试"
                        lane.run = run
                        if !skipDelaysForTest { try? await Task.sleep(nanoseconds: waitNs) }
                        do {
                            let r = try await gate.withPermit(skipBackoff: skipDelaysForTest) {
                                guard !lane.stopRequested && !Task.isCancelled, await waitIfPaused() else { throw CancellationError() }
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
                        if let row { journal.markSkipped(rowId: row.id, error: "已存在") }
                    } else {
                        if let row { journal.markApplied(rowId: row.id, createdId: res.resultId) }
                    }
                    recordOutcome(actionId: act.id, ok: !existed, skipped: existed, err: nil)

                case .failure(let error):
                    let errStr = "\(Self.labelOf(act))：\(error.localizedDescription)"
                    let isUncertain = (error as NSError).domain == NSURLErrorDomain
                        || ReversibleWalStore.shared.hasUncertain(taskId: runId)
                    if isUncertain {
                        if let row { journal.markUncertain(rowId: row.id, error: errStr) }
                        recoveryPauseReason = recoveryPauseReason ?? "云盘操作结果待核实，任务已暂停"
                        interrupt(TaskResult.Interruption.from(error, provider: drive.kind) ?? .recovery, actionId: act.id)
                        run.message = recoveryPauseReason ?? "云盘操作结果待核实"
                        recordOutcome(actionId: act.id, ok: false, err: errStr)
                        return
                    }
                    if let row { journal.markSkipped(rowId: row.id, error: errStr) }

                    // 可挂起冲突：挂起本项及所有下游依赖项，继续处理其它独立作品
                    if TaskResult.Interruption.from(error, provider: drive.kind) == nil,
                       ConflictPolicy.isDeferrableConflict(error.localizedDescription) {
                        deferredConflicts.insert(act.id)
                        let deps = ConflictPolicy.dependentActionIds(conflictAction: act, allActions: Array(planActions.values))
                        for depId in deps where deferredByDep[depId] == nil {
                            deferredByDep[depId] = "前置冲突已挂起（\(Self.labelOf(act))）：\(error.localizedDescription)"
                        }
                        run.message = "冲突已挂起（\(deferredConflicts.count) 项），继续处理其他独立项…"
                        recordOutcome(actionId: act.id, ok: false, err: errStr)
                        return
                    }

                    recordFailure(error, actionId: act.id, message: errStr)
                }
            }

            // MARK: 主游标状态机循环
            var cursor = 0
            var phaseStarted = DispatchTime.now().uptimeNanoseconds
            while cursor < ordered.count {
                if let ctrl = TaskCancellation.shared.controls[runId], ctrl.state != "completed" {
                    lane.stopRequested = true
                }
                if lane.stopRequested || Task.isCancelled { stoppedEarly = true; break }
                if recoveryPauseReason != nil { break }
                if !(await waitIfPaused()) { break }

                let id = ordered[cursor]
                if batchConsumed.contains(id) { cursor += 1; continue }
                let action = planActions[id]
                let nextPhase = action.map { ExecPhases.of($0.op) }
                if nextPhase != lane.phase {
                    if let phase = lane.phase {
                        metrics.record(phase == ExecPhases.artwork ? .artwork : .organize, since: phaseStarted)
                    }
                    phaseStarted = DispatchTime.now().uptimeNanoseconds
                    lane.phase = nextPhase
                    if nextPhase == ExecPhases.move {
                        // 建目录阶段已结束。串行、并发和批量入口共用挂起清单。
                        let actions = ordered.compactMap { planActions[$0] }
                        // 合集在各部原地整理后才创建。首轮仅核对不依赖后续建目录的移动。
                        let later = Set(ordered[cursor...].filter { planActions[$0]?.op == "mkdir" })
                        let ready = actions.filter {
                            !later.contains($0.destRef ?? "") && !later.contains($0.sourceDirectoryRef ?? "")
                        }
                        let missing = Self.unresolvedMoves(ready, refs: mkdirRefs)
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
                        lane.run = run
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
                        lane.actionIds = batch.map(\.id)
                        for b in batch where b.id != id { batchConsumed.insert(b.id) }
                        run.message = "批量移动 \(batch.count) 项 → \(action.destLabel ?? firstDest)"
                        lane.run = run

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
                            if isUncertain || recoveryPauseReason != nil || lane.stopRequested || Task.isCancelled {
                                for (index, b) in batch.enumerated() {
                                    let saved = ReversibleWalStore.shared.find(taskId: runId, actionId: b.id)
                                    if saved?.state == "applied", let after = saved?.after {
                                        if let original = b.fileId { idRemap.record(old: original, new: after.id) }
                                        journal.markApplied(rowId: rows[index].id, createdId: after.id)
                                        recordOutcome(actionId: b.id, ok: true, err: nil)
                                    } else {
                                        if isUncertain { journal.markUncertain(rowId: rows[index].id, error: error.localizedDescription) }
                                        else { journal.markSkipped(rowId: rows[index].id, error: error.localizedDescription) }
                                        if lane.stopRequested || Task.isCancelled {
                                            syncPlanAction(b.id, done: false, error: error.localizedDescription)
                                        } else { recordOutcome(actionId: b.id, ok: false, err: error.localizedDescription) }
                                    }
                                }
                                if !lane.stopRequested && !Task.isCancelled {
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
                        if !lane.stopRequested && !Task.isCancelled && recoveryPauseReason == nil && !rest.isEmpty {
                            if await waitIfPaused() {
                                var idx = 0
                                while idx < rest.count {
                                    if lane.stopRequested || Task.isCancelled { stoppedEarly = true; break }
                                    if recoveryPauseReason != nil { break }
                                    if lane.paused, !(await waitIfPaused()) { break }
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
                                    lane.actionIds = prepared.map { $0.act.id }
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
                                                interrupt(TaskResult.Interruption.from(error, provider: drive.kind) ?? .recovery, actionId: act.id)
                                                recordOutcome(actionId: act.id, ok: false, err: errStr)
                                            } else {
                                                journal.markSkipped(rowId: row.id, error: errStr)
                                                if TaskResult.Interruption.from(error, provider: drive.kind) == nil,
                                                   ConflictPolicy.isDeferrableConflict(error.localizedDescription) {
                                                    deferredConflicts.insert(act.id)
                                                    let deps = ConflictPolicy.dependentActionIds(conflictAction: act, allActions: Array(planActions.values))
                                                    for depId in deps where deferredByDep[depId] == nil {
                                                        deferredByDep[depId] = "前置冲突已挂起（\(Self.labelOf(act))）：\(error.localizedDescription)"
                                                    }
                                                    recordOutcome(actionId: act.id, ok: false, err: errStr)
                                                } else {
                                                    recordFailure(error, actionId: act.id, message: errStr)
                                                }
                                            }
                                        }
                                    }
                                    processed += slice.count
                                    idx = end
                                }
                            }
                        }
                        cursor = lane.stopRequested ? (cursor + processed) : look
                        continue
                    }
                }

                // 串行项（目录改名、mkdir、清理/目标库移动、delete、单个项）
                await runSingleAction(id)
                cursor += 1
            }

            if let phase = lane.phase {
                metrics.record(phase == ExecPhases.artwork ? .artwork : .organize, since: phaseStarted)
            }
            lastPeakConcurrency = await gate.peakActive
            lastConcurrencyLimit = await gate.currentLimit

            // The forward loop has returned and all of its in-flight writes have settled.
            // Hold only this original namespace while checking receipts once; no operation is replayed.
            let wal = ReversibleWalStore.shared
            let pendingJournal = JournalReconciler.uncertainRows(runId: runId, journal: journal).filter { $0.status != .undoPrepared }
            if !Task.isCancelled, wal.hasUncertain(taskId: runId) || !pendingJournal.isEmpty {
                let original = run
                let authorized: @MainActor @Sendable () -> Bool = { [weak self] in
                    guard let self, self.ownsAttempt(original, lane: lane), original.matchesExecutionDrive(drive) else { return false }
                    if drive.approvalBinding.isEmpty { return AccountStore.shared.get(id: original.accountId) == nil }
                    return AccountStore.shared.approvalBinding(for: original.accountId) == drive.approvalBinding
                }

                if authorized() {
                    lane.automaticallyVerifying = true
                    lane.actionIds = []
                    lane.run.message = "正在核实网盘回执，未补写任何操作"
                    if !lane.stopRequested { drainExecutionQueue(allowLegacy: false) }
                    let report = await JournalReconciler.reconcileForwardAutomatically(taskId: runId, drive: drive,
                        matchingArtwork: matchingArtwork, authorization: authorized)
                    if !Task.isCancelled, authorized() {
                        let unresolved = Set(wal.rows(taskId: runId).filter {
                            ["prepared", "uncertain", "undo_prepared"].contains($0.state)
                        }.map(\.actionId))
                        let pendingById = Dictionary(grouping: pendingJournal, by: \.actionId)
                        let affected = Set(report.entries.map(\.actionId)).union(pendingById.keys)
                        for id in ordered where affected.contains(id) || affected.contains(id + ":finalize") || affected.contains(id + ":backup") {
                            guard !unresolved.contains(id), !unresolved.contains(id + ":finalize"), !unresolved.contains(id + ":backup"),
                                  let act = planActions[id] else { continue }
                            if let proof = confirmedOutcome(act) {
                                let skipped = proof.note == "已存在"
                                for row in pendingById[id] ?? [] {
                                    _ = journal.reconcileIfPending(row, status: skipped ? .skipped : .applied,
                                        createdId: proof.resultId, error: skipped ? "已存在" : nil)
                                }
                                if !act.done {
                                    if let error = act.error {
                                        if let index = run.errors.firstIndex(of: error) { run.errors.remove(at: index) }
                                        run.failed = max(0, run.failed - 1)
                                    } else {
                                        run.completed = min(run.total, run.completed + 1)
                                    }
                                    run.succeeded += 1
                                    syncPlanAction(id, done: true, error: nil, note: skipped ? "已存在，未覆盖" : nil, recordInHistory: !skipped)
                                }
                            } else if wal.find(taskId: runId, actionId: id)?.state == "not_applied" {
                                for row in pendingById[id] ?? [] {
                                    _ = journal.reconcileIfPending(row, status: .skipped, error: "核实确认该操作未生效")
                                }
                            }
                        }
                        let stillUnresolved = wal.hasUncertain(taskId: runId)
                            || !JournalReconciler.uncertainRows(runId: runId, journal: journal).isEmpty
                        if stillUnresolved {
                            recoveryPauseReason = "自动核实后仍有待确认的网盘回执，请在任务详情核实"
                        } else if run.completed == run.total && run.failed == 0 {
                            recoveryPauseReason = nil
                        } else {
                            recoveryPauseReason = "网盘回执已核实；尚有未完成的操作，未自动补写"
                        }
                    } else {
                        recoveryPauseReason = "原账号或执行范围已变化，回执等待核实"
                    }
                } else {
                    recoveryPauseReason = "原账号或执行范围已变化，回执等待核实"
                }
            }

            let pausedForConflicts = !stoppedEarly && !lane.stopRequested && !Task.isCancelled && !deferredConflicts.isEmpty
            let pausedForRecovery = (recoveryPauseReason != nil || (run.interruption != nil && run.completed < run.total)) && !lane.stopRequested && !Task.isCancelled
            if pausedForRecovery {
                run.status = "paused"
                if run.interruption == nil { run.interruption = .recovery }
                run.interruptedAt = Date()
                run.finishedAt = nil
                run.message = recoveryPauseReason ?? "任务已暂停，等待恢复"
                lane.paused = true
            } else if pausedForConflicts {
                run.status = "paused"
                run.finishedAt = nil
                let depPart = deferredByDep.isEmpty ? "" : "（连带 \(deferredByDep.count) 项）"
                run.message = "独立项已完成（成功 \(run.succeeded)），另有 \(deferredConflicts.count) 项冲突已挂起\(depPart)，请在失败明细中修正或跳过后继续"
            } else if lane.stopRequested || Task.isCancelled {
                run.status = "stopped"
                run.interruption = nil
                run.interruptionActionId = nil
                run.stoppedActionId = lane.stoppedActionId ?? ordered.first {
                    planActions[$0]?.done == false && planActions[$0]?.error == nil
                }
                run.finishedAt = Date()
                run.message = "已停止（成功 \(run.succeeded) · 失败 \(run.failed)）"
            } else {
                run.status = run.failed > 0 ? "failed" : (run.total > 0 && run.completed == run.total && run.succeeded > 0 ? "done" : "no_changes")
                run.finishedAt = Date()
                run.message = "完成：成功 \(run.succeeded) 项，失败 \(run.failed) 项"
            }

            guard ownsAttempt(run, lane: lane) else {
                retire(lane)
                finishSessionIfDrained(run.executionSessionId)
                return
            }
            lane.run = run
            let latest = PlanAndTaskStore.shared.applyExecutionProgress(updatedPlan, actionIds: requestedIds)
            _ = try? PlanStore.shared.save(latest)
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
            retire(lane, recording: run)

            if !Task.isCancelled && !lane.stopRequested {
                drainExecutionQueue(allowLegacy: run.executionSessionId == nil && !pausedForRecovery && !pausedForConflicts)
            }
            finishSessionIfDrained(run.executionSessionId)
        } }
        return true
    }

    nonisolated private static func executeArtworkUpload(
        _ action: PlanAction, dest: String, scope: AssetBackupScope, using tx: ReversibleTransaction
    ) async throws -> Bool {
        try await ExecutionMetrics.$artworkKind.withValue(.init(action: action)) {
            try await tx.upload(action: action.id, parent: dest, name: action.newName,
                                replaceExisting: action.replaceExisting, backupScope: scope) {
                try await ArtworkFetcher.shared.contentFor(action: action, config: action.artworkRenderConfig)
            }
        }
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
            let created = try await Self.executeArtworkUpload(act, dest: dest, scope: scope, using: tx)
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

private extension RollbackSummary {
    static func blocked(_ message: String) -> Self {
        Self(total: 0, undone: 0, failed: 1, errors: [message])
    }
}

private extension PlanAction {
    /// 仅所选互补版完整执行后才能清理其余片，同季未参与的版本不构成依赖。
    func requiredVideos(in files: [PlanAction], season: Int?) -> [PlanAction] {
        let local = files.filter { $0.season == season }
        let required = Set(local.filter { $0.complemented == true }.compactMap(\.fileId))
        return required.isEmpty ? local : local.filter { required.contains($0.fileId ?? "") }
    }
}
