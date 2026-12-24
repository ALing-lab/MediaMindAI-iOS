import Foundation
import CryptoKit

/// 1:1 逐行复刻自 Android `ReversibleOperations.kt`（422 行 / 29.4 KB）：
/// 先落盘 WAL 意图再执行云端写操作；支持单条/批量移动前置全量核对与异常核实、两阶段防复用 `mkdir`、
/// 覆盖上传前分层备份（`.PanScraper.Backup-<task>`）、暂存隔离（`.PanScraper.Trash-<task>`）、
/// 单条保留区恢复（`revertSingle`）、缺失备份审计与替换（`auditBackups`/`substituteNewFile`）以及严格逆序安全回滚（`undo`）。

public struct RemoteSnapshot: Codable, Hashable, Sendable {
    public let id: String
    public let parent: String
    public let name: String
    public let directory: Bool
    public let size: Int64
    public let etag: String?
    public let workLabel: String?
    /// 本地上传字节或服务器明确提供的 MD5；旧日志缺省为 nil。
    public let contentMD5: String?

    public init(
        id: String,
        parent: String,
        name: String,
        directory: Bool,
        size: Int64 = 0,
        etag: String? = nil,
        workLabel: String? = nil,
        contentMD5: String? = nil
    ) {
        self.id = id
        self.parent = parent
        self.name = name
        self.directory = directory
        self.size = size
        self.etag = etag
        self.workLabel = workLabel
        self.contentMD5 = ContentDigest.parseMd5OrNull(contentMD5)?.digest
    }

    public static func from(_ entry: CloudEntry, parent: String, workLabel: String? = nil) -> RemoteSnapshot {
        RemoteSnapshot(
            id: entry.fileId,
            parent: parent,
            name: entry.fileName,
            directory: entry.isDir,
            size: entry.size,
            etag: entry.etag,
            workLabel: workLabel,
            contentMD5: ContentDigest.normalize(algorithm: entry.hashAlgorithm, hash: entry.contentHash).flatMap { $0.algorithm == "MD5" ? $0.digest : nil }
        )
    }

    /// Matching bytes satisfy a missing-only upload without proving that this task created the file.
    func matchesArtworkContent(_ entry: CloudEntry) -> Bool {
        guard !directory, !entry.isDir, !entry.fileId.isEmpty, entry.fileName == name, entry.size == size,
              entry.parentFileId == nil || entry.parentFileId == parent,
              let expected = contentMD5,
              let actual = ContentDigest.normalize(algorithm: entry.hashAlgorithm, hash: entry.contentHash) else { return false }
        return actual.algorithm == "MD5" && actual.digest == expected
    }

    public func with(
        id: String? = nil,
        parent: String? = nil,
        name: String? = nil,
        size: Int64? = nil,
        etag: String? = nil,
        workLabel: String? = nil,
        contentMD5: String? = nil
    ) -> RemoteSnapshot {
        RemoteSnapshot(
            id: id ?? self.id,
            parent: parent ?? self.parent,
            name: name ?? self.name,
            directory: self.directory,
            size: size ?? self.size,
            etag: etag ?? self.etag,
            workLabel: workLabel ?? self.workLabel,
            contentMD5: contentMD5 ?? self.contentMD5
        )
    }
}

public struct MissingBackup: Identifiable, Codable, Hashable, Sendable {
    public let actionId: String
    public let work: String
    public let fileName: String
    public var id: String { actionId }

    public init(actionId: String, work: String, fileName: String) {
        self.actionId = actionId
        self.work = work
        self.fileName = fileName
    }
}

public struct MissingBackupsError: LocalizedError, Sendable {
    public let files: [MissingBackup]

    public init(files: [MissingBackup]) {
        self.files = files
    }

    public var errorDescription: String? {
        "有 \(files.count) 个原备份缺失，当前文件保留，请选择处理方式"
    }
}

public struct UnverifiedAsset: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let actionId: String
    public let fileName: String
}

public struct UnverifiedAssetsError: LocalizedError, Sendable {
    public let files: [UnverifiedAsset]
    public var errorDescription: String? {
        "有 \(files.count) 项素材缺少可核验的内容信息，需要确认是否转存当前素材到撤销保留区后继续"
    }
}

public struct AssetBackupScope: Hashable, Sendable {
    public let rootId: String
    public let workKey: String
    public let workLabel: String
    public let locationLabel: String

    public init(rootId: String, workKey: String, workLabel: String, locationLabel: String) {
        self.rootId = rootId
        self.workKey = workKey
        self.workLabel = workLabel
        self.locationLabel = locationLabel
    }
}

public struct BatchMoveItem: Hashable, Sendable {
    public let action: String
    public let id: String
    public let parent: String
    public let operation: String
    public let workLabel: String?

    public init(action: String, id: String, parent: String, operation: String = "move", workLabel: String? = nil) {
        self.action = action
        self.id = id
        self.parent = parent
        self.operation = operation
        self.workLabel = workLabel
    }
}

public struct ReversibleWalRecord: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let taskId: String
    public let accountId: String
    public let actionId: String
    public let operation: String
    public let sequence: Int
    var participatesInUndo: Bool {
        operation != "undo_stash" && !(operation == DuplicateRetentionPlanner.reviewedDelete && state == "applied")
    }

    public var state: String // "prepared" | "applied" | "skipped" | "not_applied" | "uncertain" | "undo_prepared" | "reverted" | "preserved" | "substituted" | "substitution_output" | "conflict"
    public var before: RemoteSnapshot?
    public var after: RemoteSnapshot?
    public var undoResult: RemoteSnapshot?
    public var updatedAt: Date? = nil
    /// 撤销前落盘的旧素材转存意图，供移动成功但终态未落盘时核实。
    public var preserveUnverifiedAsset: Bool? = nil
    /// 服务端已受理的后台操作仍可能稍后落地；不能凭目标暂时为空自动重发。
    public var mayStillComplete: Bool? = nil
    public var backgroundTaskId: String? = nil
    public var backgroundOperation: String? = nil
    public var error: String?

    var pendingUploadTarget: RemoteSnapshot? {
        guard operation == "upload", state == "prepared" || state == "uncertain", before == nil,
              backgroundTaskId == nil, let after, !after.directory,
              !after.parent.isEmpty, !after.name.isEmpty else { return nil }
        return after
    }

    public init(
        id: String = UUID().uuidString,
        taskId: String,
        accountId: String,
        actionId: String,
        operation: String,
        sequence: Int,
        state: String = "prepared",
        before: RemoteSnapshot? = nil,
        after: RemoteSnapshot? = nil,
        undoResult: RemoteSnapshot? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.taskId = taskId
        self.accountId = accountId
        self.actionId = actionId
        self.operation = operation
        self.sequence = sequence
        self.state = state
        self.before = before
        self.after = after
        self.undoResult = undoResult
        self.error = error
    }
}

/// 线程安全的可逆 WAL 事务存储（与 `ReversibleTransaction` 配套，支持单测注入独立临时路径）。
public final class ReversibleWalStore: @unchecked Sendable {
    public static let shared = ReversibleWalStore()

    private let lock = NSRecursiveLock()
    private let storageURL: URL
    private var records: [ReversibleWalRecord] = []

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = base.appendingPathComponent("MediaMindAI", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.storageURL = dir.appendingPathComponent("reversible_wal.json")
        }
        load()
    }

    private var _lastStorageError: String?
    private var _isCorrupt: Bool = false

    public var lastStorageError: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastStorageError
    }

    public var hasStorageCorruption: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isCorrupt
    }

    private func load() {
        lock.lock(); defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let data = try Data(contentsOf: storageURL)
            guard !data.isEmpty else {
                throw DriveError.invalidInput("可逆日志文件为空，需核实后恢复")
            }
            records = try JSONDecoder().decode([ReversibleWalRecord].self, from: data)
            _lastStorageError = nil
            _isCorrupt = false
        } catch {
            // 保护损坏的 WAL 文件不被空数组覆盖销毁：备份为 .corrupt 文件并锁定写路径（fail-closed）
            let ts = Int(Date().timeIntervalSince1970)
            let backup = storageURL.deletingPathExtension().appendingPathExtension("corrupt.\(ts).json")
            try? FileManager.default.copyItem(at: storageURL, to: backup)
            _isCorrupt = true
            _lastStorageError = "可逆日志读取损坏（已备份至 \(backup.lastPathComponent)），已阻止写入以防覆盖历史日志：\(error.localizedDescription)"
        }
    }

    private func persistLocked() {
        guard !_isCorrupt && _lastStorageError == nil else { return }
        do {
            let data = try JSONEncoder().encode(records)
            try data.write(to: storageURL, options: .atomic)
            _lastStorageError = nil
        } catch {
            _lastStorageError = "可逆日志写盘失败：\(error.localizedDescription)"
        }
    }

    public func find(taskId: String, actionId: String) -> ReversibleWalRecord? {
        lock.lock(); defer { lock.unlock() }
        return records.last { $0.taskId == taskId && $0.actionId == actionId }
    }

    public func uncertainRecords() -> [ReversibleWalRecord] {
        lock.lock(); defer { lock.unlock() }
        let states: Set<String> = ["prepared", "uncertain", "undo_prepared"]
        return records.filter { states.contains($0.state) }.sorted { $0.sequence < $1.sequence }
    }

    public func hasUncertain(taskId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let states: Set<String> = ["prepared", "uncertain", "undo_prepared"]
        return records.contains { $0.taskId == taskId && states.contains($0.state) }
    }

    /// 仅供历史列表显示可撤销标记，不为每张卡重复复制并排序整个日志。
    func rollbackableTaskIDs() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        var ids = Set<String>()
        for row in records where row.state == "applied" && row.participatesInUndo {
            ids.insert(row.taskId)
        }
        return ids
    }

    public func rows(taskId: String) -> [ReversibleWalRecord] {
        lock.lock(); defer { lock.unlock() }
        return records.filter { $0.taskId == taskId }.sorted { $0.sequence > $1.sequence }
    }

    // 仅从原执行快照已关联的尝试取得路径和复用目录，保持 WAL 的写入顺序。
    func recoveryRows(for run: TaskRun) -> [ReversibleWalRecord] {
        let plan = run.executionSnapshot
        let prior = Set(plan?.executionRunIds ?? []).subtracting(plan?.scanPriorRunIds ?? [])
        guard !prior.isEmpty, ProviderKind.ofOrNull(run.provider)?.idsArePaths == true ||
                run.reusedDirectoryActions?.isEmpty == false else { return rows(taskId: run.id) }
        lock.lock(); defer { lock.unlock() }
        return records.filter {
            $0.taskId == run.id || (prior.contains($0.taskId) && $0.accountId == run.accountId &&
                ($0.state == "applied" || $0.state == "skipped"))
        }
    }

    public func appliedRecords(
        accountId: String,
        actionIds: Set<String>,
        taskIds: Set<String>? = nil
    ) -> [ReversibleWalRecord] {
        lock.lock(); defer { lock.unlock() }
        return records.filter { rec in
            guard rec.accountId == accountId && (rec.state == "applied" || rec.state == "skipped") else { return false }
            if let taskIds, !taskIds.isEmpty, !taskIds.contains(rec.taskId) { return false }
            if actionIds.contains(rec.actionId) { return true }
            if rec.actionId.hasSuffix(":finalize") {
                let base = String(rec.actionId.dropLast(":finalize".count))
                return actionIds.contains(base)
            }
            if rec.actionId.hasSuffix(":backup") {
                let base = String(rec.actionId.dropLast(":backup".count))
                return actionIds.contains(base)
            }
            return false
        }
    }

    public func prepare(
        taskId: String,
        accountId: String,
        actionId: String,
        operation: String,
        before: RemoteSnapshot?,
        after: RemoteSnapshot?
    ) throws -> ReversibleWalRecord {
        lock.lock(); defer { lock.unlock() }
        if let error = _lastStorageError { throw DriveError.invalidInput(error) }
        // 若存在已核实未生效的旧行，先删除再写入新行
        records.removeAll { $0.taskId == taskId && $0.actionId == actionId && $0.state == "not_applied" }
        // 严禁对同一 (taskId, actionId) 并发重入或覆盖任何非 not_applied 活跃/终态行（1:1 对标 Android UNIQUE(taskId, actionId)）
        if let existing = records.last(where: { $0.taskId == taskId && $0.actionId == actionId }) {
            throw DriveError.invalidInput("操作记录已存在（\(existing.state)），已停止以避免重复写入")
        }
        let nextSeq = (records.filter { $0.taskId == taskId }.map(\.sequence).max() ?? 0) + 1
        let rec = ReversibleWalRecord(
            taskId: taskId,
            accountId: accountId,
            actionId: actionId,
            operation: operation,
            sequence: nextSeq,
            state: "prepared",
            before: before,
            after: after
        )
        var dated = rec
        dated.updatedAt = Date()
        records.append(dated)
        persistLocked()
        if let err = _lastStorageError {
            records.removeAll { $0.id == rec.id }
            throw DriveError.invalidInput(err)
        }
        return dated
    }

    /// 提交失败时保留原内存状态；调用方必须停止，不得把未落盘状态当作成功。
    private func update(_ rec: ReversibleWalRecord, mutate: (inout ReversibleWalRecord) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        if let error = _lastStorageError { throw DriveError.invalidInput(error) }
        guard let idx = records.lastIndex(where: { $0.id == rec.id }) else {
            throw DriveError.invalidInput("可逆日志记录不存在")
        }
        let previous = records[idx]
        mutate(&records[idx])
        records[idx].updatedAt = Date()
        persistLocked()
        if let error = _lastStorageError {
            records[idx] = previous
            throw DriveError.invalidInput(error)
        }
    }

    /// 每个云端批次只写一次，避免强退后只有部分成员能查到任务号。
    fileprivate func recordAcceptedMove(_ job: String, rows: [ReversibleWalRecord]) throws {
        lock.lock(); defer { lock.unlock() }
        if let error = _lastStorageError { throw DriveError.invalidInput(error) }
        let ids = Set(rows.map(\.id))
        let indices = records.indices.filter { ids.contains(records[$0].id) }
        guard !job.isEmpty, !rows.isEmpty, indices.count == rows.count,
              Set(indices.map { records[$0] }) == Set(rows),
              rows.allSatisfy({ $0.state == "prepared" && $0.backgroundTaskId == nil }) else {
            throw DriveError.invalidInput("移动记录已变化，需核实后台任务")
        }
        let previous = indices.map { records[$0] }
        let now = Date()
        for i in indices {
            records[i].backgroundTaskId = job
            records[i].backgroundOperation = "move"
            records[i].mayStillComplete = true
            records[i].updatedAt = now
        }
        persistLocked()
        if let error = _lastStorageError {
            for (i, row) in zip(indices, previous) { records[i] = row }
            throw DriveError.invalidInput(error)
        }
    }

    public func change(_ rec: ReversibleWalRecord, state: String, after: RemoteSnapshot? = nil, error: String? = nil, mayStillComplete: Bool? = nil, backgroundTaskId: String? = nil, backgroundOperation: String? = nil) throws {
        try update(rec) {
            $0.state = state
            if let after { $0.after = after }
            $0.error = error
            if state == "applied", $0.backgroundOperation == "move" { $0.mayStillComplete = false }
            else if let mayStillComplete { $0.mayStillComplete = mayStillComplete }
            if let backgroundTaskId { $0.backgroundTaskId = backgroundTaskId }
            if let backgroundOperation { $0.backgroundOperation = backgroundOperation }
        }
    }

    /// 自动只读核实的条件提交：核对与落盘在同一锁内，不能覆盖人工核实／撤销的新状态。
    @discardableResult
    public func reconcileForwardIfPending(_ observed: ReversibleWalRecord, state: String, after: RemoteSnapshot? = nil, error: String? = nil, backgroundTaskFailed: Bool = false) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == "applied" || state == "not_applied",
              let current = records.first(where: { $0.id == observed.id }),
              current == observed,
              current.state == "prepared" || current.state == "uncertain",
              !(state == "not_applied" && current.mayStillComplete == true
                  && !(backgroundTaskFailed && current.backgroundTaskId?.isEmpty == false)) else { return false }
        try update(current) {
            $0.state = state
            if let after { $0.after = after }
            $0.error = error
            $0.mayStillComplete = false
        }
        return true
    }

    /// An upload's display log can only adopt the WAL evidence used to make the decision.
    func withMatchingUploadRecord(taskId: String, actionId: String, observed: ReversibleWalRecord?,
                                  commit: () -> Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let current = records.last { $0.taskId == taskId && $0.actionId == actionId && $0.operation == "upload" }
        guard current == observed else { return false }
        return commit()
    }

    enum UndoCheck {
        case stillApplied(RemoteSnapshot)
        case reverted(RemoteSnapshot?, preserved: Bool = false)
    }

    func reconcileUndoIfPending(_ observed: ReversibleWalRecord, outcome: UndoCheck) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard observed.state == "undo_prepared", records.contains(observed) else { return false }
        switch outcome {
        case .stillApplied(let after):
            try change(observed, state: "applied", after: after)
        case .reverted(let restored, let preserved):
            try reverted(observed, undoResult: restored, preserved: preserved)
        }
        return true
    }

    /// Preserve the last manual check reason without changing any upload evidence or state.
    func notePendingUploadCheck(_ observed: ReversibleWalRecord, reason: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let current = records.first(where: { $0.id == observed.id }), current == observed,
              current.operation == "upload", ["prepared", "uncertain"].contains(current.state),
              current.error != reason else { return }
        try update(current) { $0.error = reason }
    }

    func existingUploadCandidate(taskId: String, accountId: String, artworkNames: [String: String],
                                 relatedTaskIds: Set<String>) -> ReversibleWalRecord? {
        lock.lock(); defer { lock.unlock() }
        return records.reversed().first { row in
            guard row.taskId == taskId, row.accountId == accountId, let target = row.pendingUploadTarget,
                  artworkNames[row.actionId] == target.name else { return false }
            return !hasUploadBackup(row, relatedTaskIds: relatedTaskIds)
        }
    }

    private func hasUploadBackup(_ row: ReversibleWalRecord, relatedTaskIds: Set<String>) -> Bool {
        records.contains { backup in
            backup.actionId == row.actionId + ":backup"
                && (backup.taskId == row.taskId || relatedTaskIds.contains(backup.taskId))
        }
    }

    /// Record that the existing file stays in place without acquiring undo ownership.
    func retainExistingUploadIfPending(_ observed: ReversibleWalRecord, relatedTaskIds: Set<String>) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let current = records.first(where: { $0.id == observed.id }), current == observed,
              current.pendingUploadTarget != nil, !hasUploadBackup(current, relatedTaskIds: relatedTaskIds) else { return false }
        try update(current) {
            $0.state = "skipped"
            $0.error = "已存在，未覆盖"
            $0.mayStillComplete = false
        }
        return true
    }

    public func prepareUndo(_ rec: ReversibleWalRecord, destination: RemoteSnapshot, preserving: Bool) throws {
        try update(rec) {
            $0.state = "undo_prepared"
            $0.undoResult = destination
            $0.preserveUnverifiedAsset = preserving
            $0.error = nil
        }
    }

    public func reverted(_ rec: ReversibleWalRecord, undoResult: RemoteSnapshot?, substituted: Bool = false, preserved: Bool = false) throws {
        try update(rec) {
            $0.state = preserved ? "preserved" : (substituted ? "substituted" : "reverted")
            $0.undoResult = undoResult
            $0.error = nil
        }
    }

    public func clear(taskId: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard _lastStorageError == nil else { return }
        if let taskId {
            records.removeAll { $0.taskId == taskId }
        } else {
            records.removeAll()
        }
        persistLocked()
    }
}

/// 1:1 复刻 Android `ReversibleOperations` 核心事务执行器。
private actor BackupDirCoalescer {
    private var inFlight: [String: Task<String, Error>] = [:]

    func run(key: String, create: @escaping @Sendable () async throws -> String) async throws -> String {
        if let existing = inFlight[key] {
            return try await existing.value
        }
        let task = Task<String, Error> {
            try await create()
        }
        inFlight[key] = task
        defer { inFlight.removeValue(forKey: key) }
        return try await task.value
    }
}

public final class ReversibleTransaction: @unchecked Sendable {
    public let taskId: String
    public let drive: any CloudDrive
    public let wal: ReversibleWalStore
    public let cancellationCheck: @Sendable () -> Bool
    private let backupDirCoalescer = BackupDirCoalescer()
    private let priorBackups: [String: ReversibleWalRecord]

    public init(
        taskId: String,
        drive: any CloudDrive,
        wal: ReversibleWalStore = .shared,
        priorBackups: [String: ReversibleWalRecord] = [:],
        cancellationCheck: @escaping @Sendable () -> Bool = { false }
    ) {
        self.taskId = taskId
        self.drive = drive
        self.wal = wal
        self.priorBackups = priorBackups
        self.cancellationCheck = cancellationCheck
    }

    private func isStrongEtag(_ etag: String?) -> Bool {
        guard let e = etag, !e.isEmpty else { return false }
        return !e.lowercased().hasPrefix("w/")
    }

    private func shortKey(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func snapshot(id: String, parent: String) async throws -> RemoteSnapshot {
        try snapshot(id: id, parent: parent, entries: await drive.list(folderId: parent))
    }

    private func snapshot(id: String, parent: String, entries: [CloudEntry]) throws -> RemoteSnapshot {
        let matches = entries.filter { $0.fileId == id }
        guard matches.count == 1 else {
            throw DriveError.invalidInput("找不到待操作对象，未写入云盘")
        }
        return RemoteSnapshot.from(matches[0], parent: parent)
    }

    @discardableResult
    private func verify(_ expected: RemoteSnapshot, contentMismatchMessage: String? = nil) async throws -> RemoteSnapshot {
        let current = try await snapshot(id: expected.id, parent: expected.parent)
        if let contentMismatchMessage, !expected.directory, !current.directory,
           let expectedDigest = expected.contentMD5, let currentDigest = current.contentMD5,
           expectedDigest != currentDigest {
            throw DriveError.invalidInput(contentMismatchMessage)
        }
        guard matchesSnapshotContents(expected, current) else {
            throw DriveError.invalidInput("对象已被修改，请核实后再处理")
        }
        return current
    }

    private func known(action: String) throws -> ReversibleWalRecord? {
        guard let row = wal.find(taskId: taskId, actionId: action) else { return nil }
        guard row.accountId == drive.accountId else {
            throw DriveError.invalidInput("操作日志账号不匹配")
        }
        if row.state == "not_applied" { return nil }
        guard row.state == "applied" || row.state == "skipped" else {
            throw DriveError.invalidInput("操作结果待核实，已停止以避免重复写入（\(row.state)）")
        }
        return row
    }

    private func replay(_ row: ReversibleWalRecord) async throws -> String {
        guard let after = row.after else {
            throw DriveError.invalidInput("日志缺少执行结果")
        }
        _ = try await verify(after)
        return after.id
    }

    private func write(_ row: ReversibleWalRecord, block: () async throws -> String) async throws -> String {
        let result = try await writeVerified(row, operation: block) { id in
            guard let parent = row.after?.parent else { throw DriveError.invalidInput("日志缺少预期状态") }
            return try await snapshot(id: id, parent: parent)
        }
        guard let result else { throw DriveError.invalidInput("网盘拒绝写入") }
        return result
    }

    private func writeVerified<Receipt>(
        _ row: ReversibleWalRecord,
        skipIfOccupied: Bool = false,
        operation: () async throws -> Receipt,
        stableFileId: (Receipt) -> String? = { _ in nil },
        readBack: (Receipt) async throws -> RemoteSnapshot?
    ) async throws -> String? {
        if cancellationCheck() {
            try wal.change(row, state: "not_applied", error: "任务已取消，未发送写请求")
            throw DriveError.invalidInput("任务已取消，未发送写请求")
        }
        var blockReturned = false
        var receiptSnapshot: RemoteSnapshot?
        do {
            let receipt = try await operation()
            blockReturned = true
            guard let intended = row.after else { throw DriveError.invalidInput("日志缺少预期状态") }
            if !drive.kind.idsArePaths, let id = stableFileId(receipt), !id.isEmpty {
                receiptSnapshot = intended.with(id: id)
            }
            guard let observed = try await readBack(receipt) else {
                let note = skipIfOccupied ? "已存在，未覆盖" : "上传位置已被占用，未覆盖"
                try wal.change(row, state: skipIfOccupied ? "skipped" : "not_applied", error: note)
                return nil
            }
            var after = observed.with(workLabel: intended.workLabel)
            guard after.name == intended.name && after.directory == intended.directory
                && (row.operation != "upload" || after.size == intended.size) else {
                throw DriveError.invalidInput("网盘操作尚未生效，请稍后核实")
            }
            if row.operation == "upload", let expected = intended.contentMD5 {
                if let actual = after.contentMD5, actual != expected {
                    throw DriveError.invalidInput("上传结果内容校验不一致，请核实云端状态")
                }
                after = after.with(contentMD5: expected)
            }
            try wal.change(row, state: "applied", after: after)
            return after.id
        } catch let refusal as Pan123UploadRequestRefused where !blockReturned && row.operation == "upload" && drive.kind == .p123 {
            try wal.change(row, state: "not_applied", error: refusal.cause.localizedDescription)
            throw refusal.cause
        } catch let pending as Pan123UploadCompletionUnconfirmed where row.operation == "upload" && drive.kind == .p123 {
            try wal.change(row, state: "uncertain", error: pending.cause.localizedDescription, mayStillComplete: true)
            throw pending.cause
        } catch is CancellationError {
            try? wal.change(row, state: "uncertain", after: receiptSnapshot,
                error: "请求中断，需核实远端状态", mayStillComplete: blockReturned ? true : nil)
            throw CancellationError()
        } catch {
            // 只有光鸭单次改名 API 的明确 127 拒绝可直接确认未生效；写后查询限流仍需核实。
            let explicitlyRefused: Bool
            if !blockReturned, row.operation == "rename", drive.kind == .guangya,
               case DriveError.rateLimited(code: 127, message: _) = error {
                explicitlyRefused = true
            } else { explicitlyRefused = false }
            try? wal.change(row, state: explicitlyRefused ? "not_applied" : "uncertain", after: receiptSnapshot, error: error.localizedDescription,
                mayStillComplete: (blockReturned || error is GuangyaPendingOperationError) ? true : nil,
                backgroundTaskId: (error as? GuangyaPendingOperationError)?.taskId,
                backgroundOperation: (error as? GuangyaPendingOperationError)?.operation)
            throw error
        }
    }

    /// 身份之外的对象快照约束；目录不比较不稳定的大小／内容标记。
    private func matchesSnapshotContents(_ expected: RemoteSnapshot, _ current: RemoteSnapshot) -> Bool {
        expected.name == current.name && expected.directory == current.directory
            && (expected.directory || expected.size == current.size)
            && (expected.directory || expected.etag?.isEmpty != false || expected.etag == current.etag)
            && (expected.directory || expected.contentMD5 == nil || current.contentMD5 == nil || expected.contentMD5 == current.contentMD5)
    }

    /// 重试未生效记录时仍约束原源对象；等待期间发生的外部改动不能被当作新的执行起点。
    private func retrySourceSnapshot(action: String, current: RemoteSnapshot) throws -> RemoteSnapshot {
        guard let previous = wal.find(taskId: taskId, actionId: action), previous.state == "not_applied",
              let before = previous.before else { return current }
        let unchanged = before.id == current.id && before.parent == current.parent && matchesSnapshotContents(before, current)
        guard unchanged else { throw DriveError.invalidInput("等待重试期间源对象已被修改，请核实后再处理") }
        return before.with(workLabel: current.workLabel)
    }

    // MARK: - 1. rename / move / moveBatch / mkdir / upload / quarantine

    public func rename(action: String, id: String, parent: String, name: String, operation: String = "rename") async throws -> String {
        if let existing = try known(action: action) { return try await replay(existing) }
        let siblings = try await drive.list(folderId: parent)
        let current = try snapshot(id: id, parent: parent, entries: siblings)
        let before = try retrySourceSnapshot(action: action, current: current)
        guard !siblings.contains(where: { $0.fileId != id && $0.fileName.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw DriveError.invalidInput("目标名称已存在，未覆盖")
        }
        let row = try wal.prepare(taskId: taskId, accountId: drive.accountId, actionId: action, operation: operation, before: before, after: before.with(name: name))
        return try await write(row) {
            try await self.drive.rename(fileId: id, newName: name)
        }
    }

    public func move(action: String, id: String, parent: String, dest: String, operation: String = "move", workLabel: String? = nil,
                     expectedSource: RemoteSnapshot? = nil,
                     validateDestination: (@Sendable ([CloudEntry]) throws -> Void)? = nil,
                     verifyBeforeMove: (@Sendable () async throws -> Void)? = nil) async throws -> String {
        if let existing = try known(action: action) { return try await replay(existing) }
        let current = try await snapshot(id: id, parent: parent).with(workLabel: workLabel)
        if let expectedSource, !matchesSnapshotContents(expectedSource, current) {
            throw DriveError.invalidInput("准备备份期间原文件已被修改，未移动")
        }
        let before = try retrySourceSnapshot(action: action, current: current)
        let destList = try await drive.list(folderId: dest)
        try validateDestination?(destList)
        guard !destList.contains(where: { $0.fileId != id && $0.fileName.caseInsensitiveCompare(before.name) == .orderedSame }) else {
            throw DriveError.invalidInput("目标目录已有同名对象，未覆盖")
        }
        // 保留区准备目录可能耗时。把双端复验放在最后一次目录查询之后、写移动意图之前。
        try await verifyBeforeMove?()
        try Task.checkCancellation()
        let row = try wal.prepare(taskId: taskId, accountId: drive.accountId, actionId: action, operation: operation, before: before, after: before.with(parent: dest))
        return try await write(row) {
            guard self.drive.kind == .guangya, self.drive is any BackgroundMoveReporting else {
                return try await self.drive.move(fileId: id, destParentId: dest)
            }
            let moved = try await self.dispatchMove([(id, row)], dest: dest)
            return moved[id] ?? id
        }
    }

    private func dispatchMove(_ items: [(String, ReversibleWalRecord)], dest: String) async throws -> [String: String] {
        let ids = items.map(\.0)
        if let reporter = drive as? any BackgroundMoveReporting {
            return try await reporter.moveBatch(fileIds: ids, destParentId: dest) { [wal] job, chunk in
                let members = Set(chunk)
                let rows = items.compactMap { members.contains($0.0) ? $0.1 : nil }
                guard rows.count == members.count else { throw DriveError.invalidInput("后台移动批次不匹配") }
                try wal.recordAcceptedMove(job, rows: rows)
            }
        }
        return try await drive.moveBatch(fileIds: ids, destParentId: dest)
    }

    /// 1:1 复刻 `ReversibleOperations.moveBatch`：先全量核对再统一写 WAL，异常后逐项核实已到达目标的项。
    public func moveBatch(items: [BatchMoveItem], dest: String,
                          validateDestination: (@Sendable ([CloudEntry], Set<String>) throws -> Void)? = nil) async throws -> [String: String] {
        if items.count <= 1 {
            guard let one = items.first else { return [:] }
            let movedId = try await move(action: one.action, id: one.id, parent: one.parent, dest: dest, operation: one.operation, workLabel: one.workLabel,
                validateDestination: { try validateDestination?($0, [one.action]) })
            return [one.action: movedId]
        }

        var out: [String: String] = [:]
        var pending: [BatchMoveItem] = []
        for item in items {
            if let prev = try known(action: item.action) {
                out[item.action] = try await replay(prev)
            } else {
                pending.append(item)
            }
        }
        if pending.isEmpty { return out }

        var parentLists: [String: [CloudEntry]] = [:]
        for p in Set(pending.map(\.parent)) {
            parentLists[p] = try await drive.list(folderId: p)
        }
        let destList = try await drive.list(folderId: dest)
        // 复用同名冲突检查已经取得的目录快照，只核对本次真正要写入的项。
        try validateDestination?(destList, Set(pending.map(\.action)))
        let pendingIds = Set(pending.map(\.id))
        var destNames = Set(destList.filter { !pendingIds.contains($0.fileId) }.map { $0.fileName.lowercased() })

        // 先全量核对、再统一写 WAL（任一项核对失败时不留下任何 prepared 行）
        var befores: [(BatchMoveItem, RemoteSnapshot)] = []
        for item in pending {
            let matches = (parentLists[item.parent] ?? []).filter { $0.fileId == item.id }
            guard matches.count == 1 else {
                throw DriveError.invalidInput("找不到待操作对象，未写入云盘")
            }
            let current = RemoteSnapshot.from(matches[0], parent: item.parent, workLabel: item.workLabel)
            let before = try retrySourceSnapshot(action: item.action, current: current)
            let clash = destList.contains { $0.fileId != item.id && $0.fileName.caseInsensitiveCompare(before.name) == .orderedSame }
            guard !clash && destNames.insert(before.name.lowercased()).inserted else {
                throw DriveError.invalidInput("目标目录已有同名对象，未覆盖")
            }
            befores.append((item, before))
        }

        var prepared: [(BatchMoveItem, ReversibleWalRecord)] = []
        do {
            for (item, before) in befores {
                let row = try wal.prepare(taskId: taskId, accountId: drive.accountId, actionId: item.action, operation: item.operation, before: before, after: before.with(parent: dest))
                prepared.append((item, row))
            }
        } catch {
            // 任一项落盘失败时回滚本批次已写 prepared 行，保证未发请求时不留孤儿 WAL
            for (_, row) in prepared {
                try? wal.change(row, state: "not_applied", error: "批次准备失败，未发送写请求")
            }
            throw error
        }

        if cancellationCheck() {
            for (_, row) in prepared { try wal.change(row, state: "not_applied", error: "任务已取消，未发送写请求") }
            throw DriveError.invalidInput("任务已取消，未发送写请求")
        }

        var batchReturned = false
        do {
            let moved = try await dispatchMove(prepared.map { ($0.0.id, $0.1) }, dest: dest)
            batchReturned = true
            let afterEntries = Dictionary(try await drive.list(folderId: dest).map { ($0.fileId, $0) }, uniquingKeysWith: { first, _ in first })
            for (item, row) in prepared {
                let newId = moved[item.id] ?? item.id
                guard let intended = row.after, let e = afterEntries[newId] else {
                    throw DriveError.invalidInput("网盘批量移动尚未生效，请稍后核实")
                }
                let after = RemoteSnapshot.from(e, parent: dest, workLabel: intended.workLabel)
                guard matchesSnapshotContents(intended, after) else {
                    throw DriveError.invalidInput("批量移动结果与原对象快照不符，请稍后核实")
                }
                try wal.change(row, state: "applied", after: after)
                out[item.action] = newId
            }
            return out
        } catch is CancellationError {
            if batchReturned {
                for (_, row) in prepared {
                    let current = wal.find(taskId: taskId, actionId: row.actionId) ?? row
                    try? wal.change(current, state: current.state, mayStillComplete: true)
                }
            }
            await Task { [prepared] in await self.reconcileBatch(prepared: prepared, dest: dest, errorMsg: "请求中断，需核实远端状态") }.value
            throw CancellationError()
        } catch {
            // 已逐批落盘的任务号不能被后一个批次的异常覆盖。
            let pendingMove = error as? GuangyaPendingOperationError
            if batchReturned || (pendingMove != nil && (pendingMove?.taskId == nil || !(drive is any BackgroundMoveReporting))) {
                for (_, row) in prepared {
                    let current = wal.find(taskId: taskId, actionId: row.actionId) ?? row
                    try? wal.change(current, state: current.state == "applied" ? "applied" : "uncertain", error: error.localizedDescription, mayStillComplete: true,
                        backgroundTaskId: pendingMove?.taskId, backgroundOperation: pendingMove?.operation)
                }
            }
            await reconcileBatch(prepared: prepared, dest: dest, errorMsg: error.localizedDescription)
            throw error
        }
    }

    private func reconcileBatch(prepared: [(BatchMoveItem, ReversibleWalRecord)], dest: String, errorMsg: String) async {
        do {
            let destNow = Dictionary(try await drive.list(folderId: dest).map { ($0.fileId, $0) }, uniquingKeysWith: { first, _ in first })
            for (item, row) in prepared {
                if wal.find(taskId: taskId, actionId: row.actionId)?.state == "applied" { continue }
                if let intended = row.after, let inDest = destNow[item.id],
                   matchesSnapshotContents(intended, RemoteSnapshot.from(inDest, parent: dest, workLabel: intended.workLabel)) {
                    try? wal.change(row, state: "applied", after: RemoteSnapshot.from(inDest, parent: dest, workLabel: intended.workLabel))
                } else {
                    try? wal.change(row, state: "uncertain", error: errorMsg)
                }
            }
        } catch {
            for (_, row) in prepared {
                if wal.find(taskId: taskId, actionId: row.actionId)?.state == "applied" { continue }
                try? wal.change(row, state: "uncertain", error: errorMsg)
            }
        }
    }

    /// 两阶段 `mkdir`：先创建 `.PanScraper.New-<UUID>` 私有临时目录，再改名为目标名，防止云盘静默复用已有同名目录。
    public func mkdir(action: String, parent: String, name: String, operation: String = "mkdir", requireNew: Bool = false) async throws -> String {
        let finalAction = "\(action):finalize"
        if let existing = try known(action: action) {
            if existing.state == "skipped" {
                guard !requireNew else { throw DriveError.invalidInput("季目录已存在，无法确认来源，请重新扫描") }
                return try await replay(existing)
            }
            if let finalized = try known(action: finalAction) { return try await replay(finalized) }
            guard let temp = existing.after else { throw DriveError.invalidInput("新目录日志缺失") }
            _ = try await verify(temp)
            return try await rename(action: finalAction, id: temp.id, parent: parent, name: name, operation: operation == "undo_stash" ? "undo_stash" : "rename")
        }
        if let found = try await drive.uniqueEntry(parentId: parent, name: name) {
            guard found.isDir else { throw DriveError.invalidInput("目录名称已被文件占用") }
            guard !requireNew else { throw DriveError.invalidInput("源目录已有同名季目录，未合并，请重新扫描") }
            guard operation != "undo_stash" else { throw DriveError.invalidInput("撤销暂存位置已被占用") }
            let s = RemoteSnapshot.from(found, parent: parent)
            let row = try wal.prepare(taskId: taskId, accountId: drive.accountId, actionId: action, operation: operation, before: s, after: s)
            try wal.change(row, state: "skipped", after: s)
            return found.fileId
        }
        let temporary = ".PanScraper.New-\(UUID().uuidString.lowercased())"
        let siblings = try await drive.list(folderId: parent)
        guard !siblings.contains(where: { $0.fileName.caseInsensitiveCompare(temporary) == .orderedSame }) else {
            throw DriveError.invalidInput("临时名称冲突")
        }
        let row = try wal.prepare(
            taskId: taskId, accountId: drive.accountId, actionId: action, operation: operation,
            before: nil, after: RemoteSnapshot(id: "", parent: parent, name: temporary, directory: true)
        )
        let id = try await write(row) {
            try await self.drive.mkdir(parentId: parent, name: temporary)
        }
        return try await rename(action: finalAction, id: id, parent: parent, name: name, operation: operation == "undo_stash" ? "undo_stash" : "rename")
    }

    /// 1:1 复刻 `ReversibleOperations.upload`：先下载字节，复核目标未变，覆盖前分层移入 `.PanScraper.Backup-<task>` 再上传。
    @discardableResult
    public func upload(
        action: String,
        parent: String,
        name: String,
        replaceExisting: Bool = false,
        backupScope: AssetBackupScope? = nil,
        bytes: () async throws -> Data
    ) async throws -> Bool {
        let timing = ExecutionMetrics.startArtwork()
        var result: ExecutionMetrics.ArtworkResult = .failed
        defer { timing?.finish(result) }
        do {
            let completion = try await uploadOnce(action: action, parent: parent, name: name,
                replaceExisting: replaceExisting, backupScope: backupScope, bytes: bytes)
            switch completion {
            case .created: result = .written
            case .skipped: result = .occupied
            case .replayed: result = .replayed
            }
            return completion != .skipped
        } catch {
            if error is CancellationError || Task.isCancelled {
                result = .cancelled
            } else if error is ArtworkUnavailableError {
                result = .noAsset
            }
            throw error
        }
    }

    private enum UploadCompletion { case created, skipped, replayed }

    private func uploadOnce(
        action: String, parent: String, name: String, replaceExisting: Bool,
        backupScope: AssetBackupScope?, bytes: () async throws -> Data
    ) async throws -> UploadCompletion {
        func targetEntry() async throws -> CloudEntry? {
            try await ExecutionMetrics.measureArtwork(.prewrite) {
                try await drive.uniqueEntry(parentId: parent, name: name)
            }
        }
        if let existing = try known(action: action) {
            if existing.state == "skipped" { return .skipped }
            _ = try await replay(existing)
            return .replayed
        }
        let backupAction = "\(action):backup"
        let priorBackup = try known(action: backupAction) ?? priorBackups[backupAction]
        if let priorBackup {
            guard priorBackup.accountId == drive.accountId, priorBackup.state == "applied",
                  priorBackup.before?.parent == parent, priorBackup.before?.name == name else {
                throw DriveError.invalidInput("原素材备份与当前上传目标不一致，请核实后重试")
            }
            _ = try await replay(priorBackup)
        }

        let found = try await targetEntry()
        guard found?.isDir != true else { throw DriveError.invalidInput("素材目标被目录占用，未覆盖") }
        if let found, !replaceExisting {
            let s = RemoteSnapshot.from(found, parent: parent)
            let row = try wal.prepare(taskId: taskId, accountId: drive.accountId, actionId: action, operation: "upload", before: s, after: s)
            try wal.change(row, state: "skipped", after: s)
            return .skipped
        }
        if priorBackup != nil, found != nil {
            throw DriveError.invalidInput("原素材备份已保留，上传目标被其他文件占用")
        }
        let approved = found.map { RemoteSnapshot.from($0, parent: parent) }
        let content = try await ExecutionMetrics.measureArtwork(.preparation, bytes)
        let current = try await targetEntry()
        if let approved {
            guard let current, current.fileId == approved.id,
                  matchesSnapshotContents(approved, RemoteSnapshot.from(current, parent: parent)) else {
                throw DriveError.invalidInput("下载期间原文件已被替换或修改，未覆盖")
            }
        } else {
            guard current == nil else { throw DriveError.invalidInput("下载期间目标位置出现新文件，未覆盖") }
        }
        if let found {
            let scope = backupScope ?? AssetBackupScope(rootId: parent, workKey: action, workLabel: "未命名作品-\(String(action.prefix(40)))", locationLabel: "根目录")
            let key = shortKey("\(scope.rootId)|\(scope.workKey)")
            let rootAction = "backup-root:\(scope.rootId)"
            let root = try await backupDirCoalescer.run(key: rootAction) {
                try await self.mkdir(action: rootAction, parent: scope.rootId, name: ".PanScraper.Backup-\(self.taskId)")
            }
            let workAction = "backup-work:\(key)"
            let work = try await backupDirCoalescer.run(key: workAction) {
                try await self.mkdir(action: workAction, parent: root, name: StandardNaming.cleanTitle(scope.workLabel))
            }
            let locAction = "backup-location:\(key):\(shortKey(parent))"
            let backup = try await backupDirCoalescer.run(key: locAction) {
                try await self.mkdir(action: locAction, parent: work, name: StandardNaming.cleanTitle(scope.locationLabel))
            }
            _ = try await move(action: backupAction, id: found.fileId, parent: parent, dest: backup,
                               operation: "backup", workLabel: scope.workLabel, expectedSource: approved)
            guard try await targetEntry() == nil else {
                throw DriveError.invalidInput("上传位置已被占用，未覆盖")
            }
        }
        let row = try wal.prepare(
            taskId: taskId, accountId: drive.accountId, actionId: action, operation: "upload",
            before: nil, after: RemoteSnapshot(id: "", parent: parent, name: name, directory: false, size: Int64(content.count),
                contentMD5: Insecure.MD5.hash(data: content).map { String(format: "%02x", $0) }.joined())
        )
        let created = try await writeVerified(row, skipIfOccupied: !replaceExisting, operation: {
            try await ExecutionMetrics.measureArtwork(.upload) {
                try await self.drive.upload(parentId: parent, name: name, data: content)
            }
        }, stableFileId: { receipt in
            guard case let .created(id, _) = receipt else { return nil }
            return id
        }, readBack: { receipt in
            guard case let .created(fileId, _) = receipt else { return nil }
            return try await ExecutionMetrics.measureArtwork(.postwrite) {
                var observed: CloudEntry?
                if let fileId, drive.capabilities.supportsUploadedEntryLookup {
                    observed = try await drive.uploadedEntry(fileId: fileId, parentId: parent, name: name)
                }
                if observed == nil {
                    observed = try await drive.uniqueEntry(parentId: parent, name: name)
                }
                guard let entry = observed else {
                    throw DriveError.invalidInput("上传已返回，但目标目录暂未找到该文件，保留待核实")
                }
                guard entry.fileName == name, !entry.isDir else {
                    throw DriveError.invalidInput("上传后的文件名称或类型与计划不符，保留待核实")
                }
                if drive.kind == .p123, fileId?.isEmpty != false || entry.fileId != fileId {
                    if !replaceExisting, priorBackup == nil, row.after?.matchesArtworkContent(entry) == true {
                        return nil
                    }
                    if fileId?.isEmpty != false {
                        throw DriveError.invalidInput("123 尚未返回可核对的文件 ID，保留待核实")
                    }
                }
                guard fileId == nil || entry.fileId == fileId else {
                    throw DriveError.invalidInput("目标目录的同名文件 ID 与上传回执不同，保留待核实")
                }
                return RemoteSnapshot.from(entry, parent: parent)
            }
        })
        if created == nil {
            guard !replaceExisting else { throw DriveError.invalidInput("上传位置已被占用，未覆盖") }
            return .skipped
        }
        return .created
    }

    public func quarantine(action: String, id: String, parent: String) async throws -> String {
        let dir = try await mkdir(action: "\(action):trash-dir", parent: parent, name: ".PanScraper.Trash-\(taskId)")
        return try await move(action: action, id: id, parent: parent, dest: dir, operation: "quarantine")
    }

    // MARK: - 2. 单行保留区恢复（1:1 对标 revertSingle）

    public func revertSingle(actionId: String) async throws -> String {
        guard let row = wal.find(taskId: taskId, actionId: actionId) else {
            throw DriveError.invalidInput("找不到该保留操作的日志记录")
        }
        guard row.accountId == drive.accountId else { throw DriveError.invalidInput("操作日志账号不匹配") }
        guard row.operation == "retention_move" else { throw DriveError.invalidInput("该日志不是保留区移入操作") }
        if row.state == "reverted" || row.state == "substituted" {
            guard let id = row.undoResult?.id else { throw DriveError.invalidInput("恢复日志不完整") }
            return id
        }
        guard row.state == "applied" || row.state == "conflict" else {
            throw DriveError.invalidInput("该保留操作结果待核实，请先核实日志（\(row.state)）")
        }
        guard let before = row.before, let after = row.after else {
            throw DriveError.invalidInput("日志缺少原始或保留区位置记录")
        }
        do {
            _ = try await verify(after)
            let origSiblings = try await drive.list(folderId: before.parent)
            guard !origSiblings.contains(where: { $0.fileId != after.id && $0.fileName.caseInsensitiveCompare(before.name) == .orderedSame }) else {
                throw DriveError.invalidInput("原位置已被其他对象占用")
            }
            try wal.change(row, state: "undo_prepared")
            if let err = wal.lastStorageError { throw DriveError.invalidInput(err) }
            let restored = try await drive.move(fileId: after.id, destParentId: before.parent)
            RetentionZoneEngine.shared.markRestored(taskId: taskId, actionId: row.actionId)
            try wal.reverted(row, undoResult: after.with(id: restored, parent: before.parent, name: before.name))
            return restored
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let current = wal.find(taskId: taskId, actionId: row.actionId) ?? row
            if current.state != "undo_prepared" {
                try? wal.change(current, state: "conflict", error: error.localizedDescription)
            }
            throw error
        }
    }

    // MARK: - 3. 缺失备份审计、用户确认补齐与严格逆序回滚（1:1 对标 auditBackups / substituteNewFile / undo）

    public func auditBackups(
        substitutionActions: [String: PlanAction] = [:],
        acceptedSubstitutions: Set<String> = []
    ) async throws {
        var missing: [MissingBackup] = []
        var substitutes: [ReversibleWalRecord] = []

        let skipStates: Set<String> = ["reverted", "substituted", "skipped", "not_applied"]
        for row in wal.rows(taskId: taskId) where row.operation == "backup" && !skipStates.contains(row.state) {
            guard row.accountId == drive.accountId else { throw DriveError.invalidInput("备份账号不匹配") }
            guard let saved = row.after, let original = row.before else { throw DriveError.invalidInput("备份日志不完整") }
            let label = saved.workLabel ?? original.workLabel ?? "当前作品"
            let entries = try await drive.list(folderId: saved.parent)

            if entries.filter({ $0.fileId == saved.id }).count == 1 {
                do {
                    _ = try await verify(saved)
                } catch {
                    throw DriveError.invalidInput("「\(label)」的备份 \(saved.name) 已变更，保留当前文件，未继续撤销")
                }
                continue
            }

            let strong = isStrongEtag(saved.etag)
            let recovered = entries.filter { !$0.isDir && $0.fileName == saved.name && $0.size == saved.size && strong && $0.etag == saved.etag }
            if recovered.count == 1 && (row.state == "applied" || row.state == "conflict") {
                try wal.change(row, state: "applied", after: RemoteSnapshot.from(recovered[0], parent: saved.parent, workLabel: label), error: "已核验找回的原备份")
                continue
            }

            let primaryId = row.actionId.hasSuffix(":backup") ? String(row.actionId.dropLast(7)) : row.actionId
            let uploadRow = wal.find(taskId: taskId, actionId: primaryId)
            if uploadRow?.state == "reverted" && isStrongEtag(original.etag) {
                let origEntries = try await drive.list(folderId: original.parent)
                let restored = origEntries.filter {
                    $0.fileName == original.name && !$0.isDir && $0.size == original.size && $0.etag == original.etag &&
                    (drive.kind == .webdav || $0.fileId == original.id)
                }
                if restored.count == 1 {
                    try wal.reverted(row, undoResult: RemoteSnapshot.from(restored[0], parent: original.parent, workLabel: label))
                    continue
                }
            }

            if acceptedSubstitutions.contains(row.actionId) {
                substitutes.append(row)
            } else {
                missing.append(MissingBackup(actionId: row.actionId, work: label, fileName: saved.name))
            }
        }

        if !missing.isEmpty {
            throw MissingBackupsError(files: missing)
        }
        for row in substitutes {
            try await substituteNewFile(row: row, actions: substitutionActions)
        }
    }

    private func substituteNewFile(row: ReversibleWalRecord, actions: [String: PlanAction]) async throws {
        guard let original = row.before else { throw DriveError.invalidInput("缺少原文件位置") }
        let primaryId = row.actionId.hasSuffix(":backup") ? String(row.actionId.dropLast(7)) : row.actionId
        let primary = wal.find(taskId: taskId, actionId: primaryId)
        let outputId = "substitution:\(primaryId)"
        let output = wal.find(taskId: taskId, actionId: outputId)
        let adjustmentId = "substitution-name:\(primaryId)"
        let adjustment = wal.find(taskId: taskId, actionId: adjustmentId)
        let expected = adjustment?.after ?? output?.after ?? primary?.after

        let entries = try await drive.list(folderId: original.parent)
        let existing = entries.filter { $0.fileName.caseInsensitiveCompare(original.name) == .orderedSame }
        var replacement: RemoteSnapshot
        if !existing.isEmpty {
            guard existing.count == 1, let expected else {
                throw DriveError.invalidInput("目标已有无法核验的文件，未采用或覆盖，请手动检查")
            }
            replacement = try await verify(expected).with(workLabel: original.workLabel)
        } else {
            guard output == nil else { throw DriveError.invalidInput("补齐请求已有结果待核实，未重复生成") }
            guard let action = actions[primaryId], action.op == "artwork", action.tmdbId != nil else {
                throw DriveError.invalidInput("这种原文件不能通过刮削重建")
            }
            guard let config = action.artworkRenderConfig else {
                throw DriveError.invalidInput("旧任务缺少原素材生成设置。请先恢复「\(original.name)」的原备份，再重新撤销。")
            }
            _ = try await upload(action: outputId, parent: original.parent, name: original.name) {
                try await ArtworkFetcher.shared.contentFor(action: action, config: config)
            }
            guard let generated = wal.find(taskId: taskId, actionId: outputId), let genAfter = generated.after else {
                throw DriveError.invalidInput("补齐日志未提交")
            }
            replacement = genAfter.with(workLabel: original.workLabel)
        }

        if replacement.name != original.name {
            let renamed = try await rename(action: adjustmentId, id: replacement.id, parent: original.parent, name: original.name, operation: "substitution_adjustment")
            replacement = try await snapshot(id: renamed, parent: original.parent).with(workLabel: original.workLabel)
        }
        if let adj = wal.find(taskId: taskId, actionId: adjustmentId) {
            try wal.change(adj, state: "substitution_output", after: replacement, error: "补齐文件采用原文件名")
        }
        if let gen = wal.find(taskId: taskId, actionId: outputId) {
            guard gen.state == "applied" || gen.state == "substitution_output" else {
                throw DriveError.invalidInput("补齐结果待核实")
            }
            try wal.change(gen, state: "substitution_output", after: replacement, error: "用户确认以新文件补齐，非原备份")
        }
        if let primary { try wal.reverted(primary, undoResult: replacement, substituted: true) }
        try wal.reverted(row, undoResult: replacement, substituted: true)
    }

    /// 严格逆序安全回滚：绝不覆盖或永久删除用户数据，新建目录/上传文件均移入 `.PanScraper.Undo-<task>/<seq>` 暂存。
    public func undo(
        substitutionActions: [String: PlanAction] = [:],
        acceptedSubstitutions: Set<String> = [],
        acceptedUnverifiedAssets: Set<String> = [],
        onProgress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws {
        try await auditBackups(substitutionActions: substitutionActions, acceptedSubstitutions: acceptedSubstitutions)
        let ignoreStates: Set<String> = ["skipped", "not_applied", "substitution_output"]
        let rows = wal.rows(taskId: taskId).filter { $0.participatesInUndo && !ignoreStates.contains($0.state) }
        guard rows.allSatisfy({ $0.accountId == drive.accountId }) else {
            throw DriveError.invalidInput("撤销账号不匹配")
        }
        let unverified = rows.compactMap { row -> UnverifiedAsset? in
            guard row.operation == "upload", ["applied", "conflict"].contains(row.state),
                  let after = row.after, !isStrongEtag(after.etag), after.contentMD5 == nil,
                  !acceptedUnverifiedAssets.contains(row.id) else { return nil }
            return UnverifiedAsset(id: row.id, actionId: row.actionId, fileName: after.name)
        }
        if !unverified.isEmpty { throw UnverifiedAssetsError(files: unverified) }

        let remap = IdRemap(pathMode: drive.kind == .webdav)
        var substitutions: [String: RemoteSnapshot] = [:]

        func resolved(_ s: RemoteSnapshot) throws -> RemoteSnapshot {
            let rid = (try remap.resolve(s.id)) ?? s.id
            let rparent = (try remap.resolve(s.parent)) ?? s.parent
            let sub = substitutions[rid]
            return RemoteSnapshot(id: rid, parent: rparent, name: s.name, directory: s.directory, size: sub?.size ?? s.size,
                etag: sub != nil ? sub?.etag : s.etag, workLabel: s.workLabel, contentMD5: sub != nil ? sub?.contentMD5 : s.contentMD5)
        }

        for (index, row) in rows.enumerated() {
            onProgress(index, rows.count)
            let before = try row.before.map(resolved)
            guard let after = try row.after.map(resolved) else {
                throw DriveError.invalidInput("撤销日志不完整")
            }
            if row.state == "reverted" || row.state == "substituted" || row.state == "preserved" {
                if let res = row.undoResult {
                    if row.operation == "backup" {
                        remap.rebind(res.id)
                        if let oldBefore = row.before { remap.record(old: oldBefore.id, new: res.id) }
                        if row.state == "substituted" { substitutions[res.id] = res }
                    } else if substitutions.removeValue(forKey: after.id) != nil {
                        substitutions[res.id] = res
                    }
                    remap.record(old: after.id, new: res.id)
                }
                continue
            }
            guard row.state == "applied" || row.state == "conflict" else {
                throw DriveError.invalidInput("存在结果不确定的操作，需先核实，未继续撤销")
            }

            do {
                let changedAsset = "素材内容已变化，未撤销：\(after.name)"
                _ = try await verify(after, contentMismatchMessage: row.operation == "upload" ? changedAsset : nil)
                var preserveCurrentAsset = false
                if row.operation == "upload" {
                    if !isStrongEtag(after.etag) {
                        if let expected = after.contentMD5,
                           let actual = try await drive.assetMD5(fileId: after.id, parentId: after.parent, expectedSize: after.size) {
                            guard actual == expected else { throw DriveError.invalidInput(changedAsset) }
                        } else if acceptedUnverifiedAssets.contains(row.id) {
                            preserveCurrentAsset = true
                        } else {
                            throw UnverifiedAssetsError(files: [UnverifiedAsset(id: row.id, actionId: row.actionId, fileName: after.name)])
                        }
                    }
                }
                if let before {
                    let origList = try await drive.list(folderId: before.parent)
                    guard !origList.contains(where: { $0.fileId != after.id && $0.fileName.caseInsensitiveCompare(before.name) == .orderedSame }) else {
                        throw DriveError.invalidInput("原位置已被其他对象占用")
                    }
                }
                let finalizingNewFolder = row.operation == "rename" && row.actionId.hasSuffix(":finalize")
                if row.operation == "mkdir" || finalizingNewFolder {
                    let kids = try await drive.list(folderId: after.id)
                    guard kids.isEmpty else {
                        throw DriveError.invalidInput("本任务新目录已有其他文件，未撤销该目录")
                    }
                }

                var stashDestination: String?
                if row.operation == "mkdir" || row.operation == "upload" {
                    guard before == nil else { throw DriveError.invalidInput("不是本任务创建的对象，拒绝移除") }
                    let root = try await mkdir(action: "undo-root", parent: drive.rootId, name: ".PanScraper.Undo-\(taskId)", operation: "undo_stash")
                    let stash = try await mkdir(action: "undo-stash:\(row.sequence)", parent: root, name: "\(row.sequence)", operation: "undo_stash")
                    let stashItems = try await drive.list(folderId: stash)
                    guard !stashItems.contains(where: { $0.fileName.caseInsensitiveCompare(after.name) == .orderedSame }) else {
                        throw DriveError.invalidInput("撤销暂存目录已有同名对象")
                    }
                    stashDestination = stash
                    let expectedId = drive.kind.idsArePaths ? DrivePaths.join(parent: stash, name: after.name) : after.id
                    try wal.prepareUndo(row, destination: after.with(id: expectedId, parent: stash), preserving: preserveCurrentAsset)
                } else {
                    try wal.change(row, state: "undo_prepared")
                }
                if let err = wal.lastStorageError { throw DriveError.invalidInput(err) }
                let restored: String
                var restoredParent = before?.parent ?? after.parent
                let restoredName = before?.name ?? after.name
                switch row.operation {
                case "rename":
                    guard let before else { throw DriveError.invalidInput("缺少改名前记录") }
                    restored = try await drive.rename(fileId: after.id, newName: before.name)
                case "move", "quarantine", "backup", "retention_move":
                    guard let before else { throw DriveError.invalidInput("缺少移动前记录") }
                    restored = try await drive.move(fileId: after.id, destParentId: before.parent)
                case "mkdir", "upload":
                    guard let stash = stashDestination else { throw DriveError.invalidInput("缺少撤销暂存位置") }
                    restored = try await drive.move(fileId: after.id, destParentId: stash)
                    restoredParent = stash
                default:
                    throw DriveError.invalidInput("不支持此操作的撤销")
                }

                if row.operation == "backup" {
                    remap.rebind(restored)
                    if let oldBefore = row.before { remap.record(old: oldBefore.id, new: restored) }
                }
                if substitutions.removeValue(forKey: after.id) != nil {
                    substitutions[restored] = after.with(id: restored, parent: before?.parent ?? after.parent, name: before?.name ?? after.name)
                }
                remap.record(old: after.id, new: restored)
                if row.operation == "retention_move" {
                    RetentionZoneEngine.shared.markRestored(taskId: taskId, actionId: row.actionId)
                }
                let undoSnapshot = try await snapshot(id: restored, parent: restoredParent).with(workLabel: after.workLabel)
                guard undoSnapshot.name == restoredName && undoSnapshot.directory == after.directory
                    && (after.directory || undoSnapshot.size == after.size) else {
                    throw DriveError.invalidInput("逆序操作结果待核实，已停止继续撤销")
                }
                try wal.reverted(row, undoResult: undoSnapshot, preserved: preserveCurrentAsset)
            } catch let choice as UnverifiedAssetsError {
                throw choice
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let current = wal.find(taskId: taskId, actionId: row.actionId) ?? row
                if current.state != "undo_prepared" {
                    try? wal.change(current, state: "conflict", error: error.localizedDescription)
                }
                throw error
            }
        }
        onProgress(rows.count, rows.count)
    }
}
