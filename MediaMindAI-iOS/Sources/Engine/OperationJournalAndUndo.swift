import Foundation
import Observation

/// WAL 操作日志状态（1:1 对标 Android OperationJournal.kt）。
public enum JournalRowStatus: String, Codable, Sendable {
    case prepared
    case applied
    case skipped
    case uncertain
    case undoPrepared = "undo_prepared"
    case undone
}

/// 使用当次快照关联作品日志；无法归属的任务级辅助日志不混入单部作品。
public struct TaskLogScope: Sendable {
    private let actionIds: Set<String>
    private let allActionIds: Set<String>

    public init(plan: ScrapePlan?, groupId: String) {
        let actions = plan?.actions ?? []
        allActionIds = Set(actions.map(\.id))
        var queue = actions.filter { $0.groupId == groupId }
        var ids = Set(queue.map(\.id))
        while let action = queue.popLast() {
            for dependency in PlanSelection.dependencies(action, all: actions) where ids.insert(dependency.id).inserted {
                queue.append(dependency)
            }
        }
        actionIds = ids
    }

    /// Only the fallback summary requests an unfiltered log. A missing work snapshot
    /// must never widen the selection to the whole attempt.
    static func records(for run: TaskRun, groupId: String?, journal: [JournalRow], wal: [ReversibleWalRecord])
        -> (journal: [JournalRow], wal: [ReversibleWalRecord]) {
        let plan = run.executionSnapshot
        if groupId != nil, plan?.id != run.planId || plan?.accountId != run.accountId || plan?.provider != run.provider {
            return ([], [])
        }
        let scope = groupId.map { TaskLogScope(plan: plan, groupId: $0) }
        return (
            journal.filter { $0.runId == run.id && (scope?.contains(actionId: $0.actionId) ?? true) },
            wal.filter { $0.taskId == run.id && $0.accountId == run.accountId && (scope?.contains(actionId: $0.actionId) ?? true) }
        )
    }

    public func contains(actionId: String) -> Bool {
        // 先认完整动作 ID，避免一个作品的 ID 恰好是另一作品 ID 的前缀。
        if allActionIds.contains(actionId) { return actionIds.contains(actionId) }
        var base = actionId
        for prefix in ["substitution-name:", "substitution:"] where base.hasPrefix(prefix) {
            base = String(base.dropFirst(prefix.count))
            break
        }
        if allActionIds.contains(base) { return actionIds.contains(base) }
        while let suffix = [":finalize", ":backup"].first(where: { base.hasSuffix($0) }) {
            base = String(base.dropLast(suffix.count))
            if allActionIds.contains(base) { return actionIds.contains(base) }
        }
        return actionIds.contains(base)
    }
}

/// 纯展示合并：保留说明与真实错误，WAL 状态优先于较早的 Journal。
public struct TaskLogStatus: Sendable {
    public enum Tone: Sendable, Equatable { case success, neutral, warning, failure }
    public let state: String
    public let label: String
    public let tone: Tone
    public let error: String?
    public let note: String?

    public init(journalState: String? = nil, journalError: String? = nil, walState: String? = nil, walError: String? = nil) {
        var resolved = walState ?? journalState ?? "uncertain"
        // 兼容旧回滚仅在 Journal 落盘的记录；冲突/撤销中等 WAL 保护态仍优先。
        if journalState == "undone", ["applied", "skipped", "not_applied", "prepared"].contains(resolved) { resolved = "undone" }
        state = resolved
        let messages = [walError, journalError].compactMap { value -> String? in
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }.reduce(into: [String]()) { result, text in if !result.contains(text) { result.append(text) } }
        let skipReason = (walState != nil ? walError : journalError)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let benignSkip = skipReason.isEmpty
            || ["已存在", "已存在，未覆盖", "批量移动回退逐条执行"].contains(skipReason)
            || skipReason.hasPrefix("没有可用的图片 URL：") || skipReason == "TMDB 暂无该集剧照，已跳过"
        switch resolved {
        case "applied": label = "成功"; tone = .success
        case "undone", "reverted": label = "已回滚"; tone = .neutral
        case "preserved": label = "已转存保留"; tone = .neutral
        case "substituted": label = "已替代恢复"; tone = .neutral
        case "substitution_output": label = "补齐文件已生成"; tone = .neutral
        case "not_applied": label = "未生效"; tone = .neutral
        case "skipped": label = benignSkip ? "跳过" : "失败"; tone = benignSkip ? .neutral : .failure
        case "prepared", "uncertain": label = "待核实"; tone = .warning
        case "undo_prepared": label = "撤销待核实"; tone = .warning
        case "conflict": label = "冲突"; tone = .failure
        case "failed": label = "失败"; tone = .failure
        default: label = resolved; tone = .neutral
        }
        let text = messages.isEmpty ? nil : messages.joined(separator: "；")
        switch tone {
        case .failure, .warning: error = text; note = nil
        case .success, .neutral: error = nil; note = text
        }
    }
}

/// 日志保留独立的原名和新名，文件名本身也可能含箭头或换行。
enum TaskLogNames: Equatable, Sendable {
    case single(String)
    case changed(original: String, new: String)

    var primary: String {
        switch self {
        case .single(let name), .changed(_, let name): return name
        }
    }

    var original: String? {
        if case .changed(let old, _) = self { return old }
        return nil
    }

    init(oldName: String?, newName: String?, fallback: String = "") {
        let old = oldName ?? ""
        let new = newName ?? ""
        if !old.isEmpty, !new.isEmpty, old != new {
            self = .changed(original: old, new: new)
        } else {
            self = .single(!new.isEmpty ? new : (old.isEmpty ? fallback : old))
        }
    }
}

public struct JournalRow: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let runId: String
    public let actionId: String
    public let op: String // "mkdir" | "rename" | "move" | "artwork" | "trash"
    public let kind: String // "file" | "folder" | "subtitle" | "image" | ...
    public let fileId: String?
    public let parentId: String?
    public let destParentId: String?
    public let oldName: String
    public let newName: String
    public var createdId: String? // 新建对象 ID，或 WebDAV 改名/移动后的最新路径 ID
    public var status: JournalRowStatus
    public let timestamp: Date
    public var error: String?

    public init(
        id: String = String(UUID().uuidString.prefix(10).lowercased()),
        runId: String,
        actionId: String,
        op: String,
        kind: String = "file",
        fileId: String?,
        parentId: String?,
        destParentId: String?,
        oldName: String,
        newName: String,
        createdId: String? = nil,
        status: JournalRowStatus = .prepared,
        timestamp: Date = Date(),
        error: String? = nil
    ) {
        self.id = id
        self.runId = runId
        self.actionId = actionId
        self.op = op
        self.kind = kind
        self.fileId = fileId
        self.parentId = parentId
        self.destParentId = destParentId
        self.oldName = oldName
        self.newName = newName
        self.createdId = createdId
        self.status = status
        self.timestamp = timestamp
        self.error = error
    }

    public var isReversible: Bool {
        guard status == .applied else { return false }
        switch op {
        case "rename": return (createdId != nil || fileId != nil) && !oldName.isEmpty
        case "move": return (createdId != nil || fileId != nil) && parentId != nil
        case "mkdir", "artwork":
            guard let cid = createdId, !cid.isEmpty, cid != "ok", cid != "秒传" else { return false }
            return true
        default: return false
        }
    }
}

/// 预写操作日志（Write-Ahead Log）：每条网盘写操作先落盘 `prepared`，成功转 `applied`，断网/崩溃遗留为 `uncertain` 供核实与撤销回滚。
@MainActor
@Observable
public final class OperationJournal {
    public static let shared = OperationJournal()

    public private(set) var rows: [JournalRow] = []
    private let fileUrl: URL
    private let maxRows = 3000

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.fileUrl = storageURL
        } else {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let folder = dir.appendingPathComponent("MediaMindAI", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.fileUrl = folder.appendingPathComponent("operation_journal.json")
        }
        if let data = try? Data(contentsOf: fileUrl), let list = try? JSONDecoder().decode([JournalRow].self, from: data) {
            self.rows = list
        }
    }

    @discardableResult
    public func prepare(
        runId: String,
        actionId: String,
        op: String,
        kind: String = "file",
        fileId: String?,
        parentId: String?,
        destParentId: String?,
        oldName: String,
        newName: String
    ) -> JournalRow {
        let row = JournalRow(
            runId: runId,
            actionId: actionId,
            op: op,
            kind: kind,
            fileId: fileId,
            parentId: parentId,
            destParentId: destParentId,
            oldName: oldName,
            newName: newName,
            status: .prepared
        )
        rows.append(row)
        if rows.count > maxRows {
            rows = Array(rows.suffix(maxRows))
        }
        persist()
        return row
    }

    public func markApplied(rowId: String, createdId: String? = nil) {
        guard let idx = rows.firstIndex(where: { $0.id == rowId }) else { return }
        rows[idx].status = .applied
        if let createdId, !createdId.isEmpty { rows[idx].createdId = createdId }
        rows[idx].error = nil
        persist()
    }

    public func markSkipped(rowId: String, error: String) {
        guard let idx = rows.firstIndex(where: { $0.id == rowId }) else { return }
        rows[idx].status = .skipped
        rows[idx].error = error
        persist()
    }

    public func markUncertain(rowId: String, error: String) {
        guard let idx = rows.firstIndex(where: { $0.id == rowId }) else { return }
        rows[idx].status = .uncertain
        rows[idx].error = error
        persist()
    }

    public func markStatus(rowId: String, status: JournalRowStatus, error: String? = nil) {
        guard let idx = rows.firstIndex(where: { $0.id == rowId }) else { return }
        rows[idx].status = status
        rows[idx].error = error
        persist()
    }

    /// Called on the main actor after a directory read. The comparison and mutation cannot interleave.
    func reconcileIfPending(_ observed: JournalRow, status: JournalRowStatus, createdId: String? = nil,
                            error: String? = nil) -> Bool {
        guard let idx = rows.firstIndex(of: observed),
              [.prepared, .uncertain, .undoPrepared].contains(observed.status) else { return false }
        rows[idx].status = status
        if let createdId, !createdId.isEmpty { rows[idx].createdId = createdId }
        rows[idx].error = error
        guard persist() else {
            rows[idx] = observed
            return false
        }
        return true
    }

    public func rows(forRunId runId: String) -> [JournalRow] {
        rows.filter { $0.runId == runId }
    }

    public func uncertainRows() -> [JournalRow] {
        rows.filter { $0.status == .uncertain || $0.status == .prepared || $0.status == .undoPrepared }
    }

    public func hasRollbackableRows(runId: String) -> Bool {
        rows.contains { $0.runId == runId && $0.isReversible }
    }

    public func clear() {
        rows.removeAll()
        try? FileManager.default.removeItem(at: fileUrl)
    }

    @discardableResult
    private func persist() -> Bool {
        do {
            try JSONEncoder().encode(rows).write(to: fileUrl, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

public struct RollbackSummary: Sendable {
    public let total: Int
    public let undone: Int
    public let failed: Int
    public let errors: [String]
    public let missingBackups: [MissingBackup]
    public let unverifiedAssets: [UnverifiedAsset]
    public let preservedAssets: Int

    public init(total: Int, undone: Int, failed: Int, errors: [String], missingBackups: [MissingBackup] = [],
                unverifiedAssets: [UnverifiedAsset] = [], preservedAssets: Int = 0) {
        self.total = total
        self.undone = undone
        self.failed = failed
        self.errors = errors
        self.missingBackups = missingBackups
        self.unverifiedAssets = unverifiedAssets
        self.preservedAssets = preservedAssets
    }
}

/// 可逆操作与崩溃核实引擎（1:1 移植自 Android ReversibleOperations.kt，完整兼容 WebDAV 路径变更与 ID 型网盘）。
public enum ReversibleOperations {
    /// 核实崩溃/断网残留的 `prepared` / `uncertain` 日志行，检查云端真实状态并收口。
    public static func reconcileUncertain(
        drive: any CloudDrive,
        journal: OperationJournal? = nil
    ) async -> Int {
        let store = await MainActor.run { journal ?? OperationJournal.shared }
        let runIds = await MainActor.run {
            Set(store.uncertainRows().filter { $0.status != .undoPrepared }.map(\.runId))
        }
        var resolved = 0
        for id in runIds {
            let report = await JournalReconciler.reconcileJournal(runId: id, drive: drive, journal: store,
                                                                  wal: .shared, includeUndo: false)
            resolved += report.entries.filter { $0.outcome != "uncertain" }.count
        }
        return resolved
    }

    /// 按安全逆序一键撤销某次整理任务中所有已落地的可逆操作：
    /// 0. 先还原目录改名（确保 WebDAV 路径恢复到原目录名）；
    /// 1. 回收本次上传的 NFO/海报素材；
    /// 2. 还原文件/字幕改名；
    /// 3. 将移动过的文件移回原始父目录；
    /// 4. 最后回收本次新建的空目录。
    public static func rollback(
        runId: String,
        drive: any CloudDrive,
        journal: OperationJournal? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async -> RollbackSummary {
        let store = await MainActor.run { journal ?? OperationJournal.shared }
        let reversible = await MainActor.run {
            store.rows(forRunId: runId).filter(\.isReversible).reversed()
        }
        func priority(of row: JournalRow) -> Int {
            if row.op == "rename" && row.kind == "folder" { return 0 }
            switch row.op {
            case "artwork": return 1
            case "rename": return 2
            case "move": return 3
            case "mkdir": return 4
            default: return 9
            }
        }
        let sorted = reversible.sorted { priority(of: $0) < priority(of: $1) }

        var undone = 0
        var failed = 0
        var errors: [String] = []

        for row in sorted {
            await MainActor.run { store.markStatus(rowId: row.id, status: .undoPrepared) }
            onProgress?("正在撤销：\(row.newName.isEmpty ? row.oldName : row.newName)")
            do {
                let effectiveId = (row.createdId?.isEmpty == false ? row.createdId : row.fileId)
                switch row.op {
                case "rename":
                    guard let fid = effectiveId else { throw DriveError.invalidInput("缺少 fileId") }
                    _ = try await drive.rename(fileId: fid, newName: row.oldName)
                case "move":
                    guard let fid = effectiveId, let origParent = row.parentId else {
                        throw DriveError.invalidInput("缺少原始目录信息")
                    }
                    _ = try await drive.move(fileId: fid, destParentId: origParent)
                case "mkdir", "artwork":
                    guard let cid = row.createdId, !cid.isEmpty else {
                        throw DriveError.invalidInput("缺少新建对象 ID")
                    }
                    _ = try await drive.trash(fileId: cid)
                default:
                    continue
                }
                await MainActor.run { store.markStatus(rowId: row.id, status: .undone) }
                undone += 1
            } catch {
                let msg = "撤销 \(row.newName.isEmpty ? row.oldName : row.newName) 失败：\(error.localizedDescription)"
                errors.append(msg)
                failed += 1
                await MainActor.run { store.markStatus(rowId: row.id, status: .applied, error: msg) }
            }
        }
        return RollbackSummary(total: sorted.count, undone: undone, failed: failed, errors: errors)
    }
}

/// 排队等待执行的整理任务项（1:1 移植自 Android TaskQueue.kt）。
struct QueuedExecutionApproval: Codable, Hashable, Sendable {
    let scopeDigest: String
    let policySnapshot: PlanPolicySnapshot?
    var scopeVersion: Int? = nil
    var allowedWriteIds: [String]? = nil
}

public struct QueuedTaskItem: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let planId: String
    public let accountId: String
    public let provider: String
    public let sourceLabel: String
    public let actionCount: Int
    public let actionIds: [String]?
    public let enqueuedAt: Date
    public var retryOfRunId: String? = nil
    public var retryRootRunId: String? = nil
    var approval: QueuedExecutionApproval? = nil
    public var executionSessionId: String? = nil

    public init(id: String = String(UUID().uuidString.prefix(8).lowercased()), planId: String, accountId: String, provider: String, sourceLabel: String, actionCount: Int, actionIds: [String]? = nil, enqueuedAt: Date = Date(), retryOfRunId: String? = nil, retryRootRunId: String? = nil) {
        self.id = id
        self.planId = planId
        self.accountId = accountId
        self.provider = provider
        self.sourceLabel = sourceLabel
        self.actionCount = actionCount
        self.actionIds = actionIds
        self.enqueuedAt = enqueuedAt
        self.retryOfRunId = retryOfRunId
        self.retryRootRunId = retryRootRunId
    }

    public func isRetry(of run: TaskRun, in runs: [TaskRun]) -> Bool {
        guard accountId == run.accountId && planId == run.planId else { return false }
        let root: String?
        if let stored = retryRootRunId, !stored.isEmpty {
            root = stored
        } else if let parent = runs.first(where: { $0.id == retryOfRunId && $0.accountId == accountId && $0.planId == planId }) {
            root = TaskRunHistory.rootId(of: parent, in: runs)
        } else {
            root = nil
        }
        guard let root else { return false }
        return root == TaskRunHistory.rootId(of: run, in: runs)
    }
}

@MainActor
@Observable
public final class TaskQueue {
    public static let shared = TaskQueue()

    public private(set) var items: [QueuedTaskItem] = []
    private let fileUrl: URL

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.fileUrl = storageURL
        } else {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let folder = dir.appendingPathComponent("MediaMindAI", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.fileUrl = folder.appendingPathComponent("task_queue.json")
        }
        if let data = try? Data(contentsOf: fileUrl), let list = try? JSONDecoder().decode([QueuedTaskItem].self, from: data) {
            self.items = list
        }
    }

    @discardableResult
    public func enqueue(plan: ScrapePlan, actionIds: [String]? = nil, retryOfRunId: String? = nil, retryRootRunId: String? = nil) -> QueuedTaskItem {
        let accepted = ExecutionEngine.executableActionIds(plan: plan, requested: actionIds)
        let item = queueItem(plan: plan, actionIds: accepted, retryOfRunId: retryOfRunId, retryRootRunId: retryRootRunId)
        return (try? insert(item)) ?? item
    }

    func enqueueApproved(plan: ScrapePlan, actionIds: [String], approval: QueuedExecutionApproval,
                         retryOfRunId: String?, retryRootRunId: String?, executionSessionId: String? = nil) throws {
        var item = queueItem(plan: plan, actionIds: actionIds, retryOfRunId: retryOfRunId, retryRootRunId: retryRootRunId)
        item.approval = approval
        item.executionSessionId = executionSessionId
        _ = try insert(item)
    }

    /// 同一次勾选涉及多个扫描来源时，所有授权一起落盘后才允许调度。
    func enqueueBatch(_ batch: [(plan: ScrapePlan, ids: [String], approval: QueuedExecutionApproval)],
                      sessionId: String) throws {
        try verifyArchive(items, at: fileUrl)
        let additions = batch.map { entry in
            var item = queueItem(plan: entry.plan, actionIds: entry.ids, retryOfRunId: nil, retryRootRunId: nil)
            item.approval = entry.approval
            item.executionSessionId = sessionId
            return item
        }
        try write(items + additions)
    }

    private func queueItem(plan: ScrapePlan, actionIds: [String], retryOfRunId: String?, retryRootRunId: String?) -> QueuedTaskItem {
        QueuedTaskItem(planId: plan.id, accountId: plan.accountId, provider: plan.provider,
            sourceLabel: plan.roots.map(\.name).joined(separator: "、"), actionCount: actionIds.count,
            actionIds: actionIds, retryOfRunId: retryOfRunId, retryRootRunId: retryRootRunId)
    }

    private func insert(_ item: QueuedTaskItem) throws -> QueuedTaskItem {
        try verifyArchive(items, at: fileUrl)
        if let existing = items.first(where: {
            $0.accountId == item.accountId && $0.planId == item.planId && $0.retryOfRunId == item.retryOfRunId
                && $0.executionSessionId == item.executionSessionId
                && $0.approval == item.approval && Set($0.actionIds ?? []) == Set(item.actionIds ?? [])
        }) { return existing }
        try write(items + [item])
        return item
    }

    public func remove(id: String) {
        try? write(items.filter { $0.id != id })
    }

    func validateArchive() throws { try verifyArchive(items, at: fileUrl) }

    func withdraw(id: String) throws {
        try verifyArchive(items, at: fileUrl)
        let rest = items.filter { $0.id != id }
        if rest != items { try write(rest) }
    }

    /// Drop only this session's unstarted work, before signalling workers to stop issuing writes.
    func removeSession(id: String) throws {
        try verifyArchive(items, at: fileUrl)
        let rest = items.filter { $0.executionSessionId != id }
        if rest != items { try write(rest) }
    }

    private func write(_ items: [QueuedTaskItem]) throws {
        try JSONEncoder().encode(items).write(to: fileUrl, options: .atomic)
        self.items = items
    }

    public func peekNext() -> QueuedTaskItem? {
        items.first
    }

    public func popNext() -> QueuedTaskItem? {
        guard !items.isEmpty else { return nil }
        let first = items[0]
        do { try write(Array(items.dropFirst())) }
        catch { return nil }
        return first
    }

    public func clear() { try? clearPending {} }

    /// 先停队列，计划保存失败时恢复队列，避免重启后执行已清掉的计划。
    func clearPending(commit: () throws -> Void) throws {
        try verifyArchive(items, at: fileUrl)
        guard !items.isEmpty else { return try commit() }
        let previous = items
        try write([])
        do { try commit() }
        catch {
            do { try write(previous) }
            catch { throw DriveError.invalidInput("计划仍保留，队列未能恢复，请检查存储空间后重新排队") }
            throw error
        }
    }
}

/// Matches the undo engine's choice of WAL or legacy journal. Current uploads
/// are moved to a recoverable location. Only legacy, proven newly created
/// objects go through the drive's trash operation.
struct TaskUndoImpact: Equatable {
    private let ids: Set<String>
    let restored: Int
    let stashed: Int
    let deleted: Int
    let renamedFiles: Int
    let nfo: Int
    let images: Int
    let example: String?

    var total: Int { ids.count }

    init(wal: [ReversibleWalRecord], journal: [JournalRow]) {
        if !wal.isEmpty {
            let rows = wal.filter { ["applied", "conflict"].contains($0.state) && $0.after != nil }
            let moves = rows.filter {
                ["rename", "move", "backup", "quarantine", "retention_move"].contains($0.operation) && $0.before != nil
            }
            let additions = rows.filter { ($0.operation == "upload" || $0.operation == "mkdir") && $0.before == nil }
            ids = Set((moves + additions).map(\.id))
            restored = moves.count
            renamedFiles = moves.filter { $0.operation == "rename" && $0.before?.directory == false }.count
            let uploads = additions.filter { $0.operation == "upload" }
            nfo = uploads.filter { $0.after?.name.lowercased().hasSuffix(".nfo") == true }.count
            images = uploads.count - nfo
            stashed = additions.count
            deleted = 0
            example = (moves.first { $0.operation == "rename" && $0.before?.directory == false } ?? moves.first { $0.operation == "rename" }).flatMap { row in
                guard let after = row.after, let before = row.before else { return nil }
                return "\(after.name) → \(before.name)"
            }
        } else {
            let rows = journal.filter(\.isReversible)
            let moves = rows.filter { $0.op == "move" || $0.op == "rename" }
            let additions = rows.filter { $0.op == "artwork" || $0.op == "mkdir" }
            ids = Set((moves + additions).map(\.id))
            restored = moves.count
            stashed = 0
            renamedFiles = moves.filter { $0.op == "rename" && $0.kind != "folder" }.count
            let uploads = additions.filter { $0.op == "artwork" }
            nfo = uploads.filter { $0.newName.lowercased().hasSuffix(".nfo") }.count
            images = uploads.count - nfo
            deleted = additions.count
            example = moves.first(where: { $0.op == "rename" }).map { "\($0.newName) → \($0.oldName)" }
        }
    }
}
