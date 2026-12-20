import Foundation

/// 1:1 逐行复刻自 Android `JournalReconciler.kt`（137 行）：
/// 针对崩溃/断网残留的 `uncertain` / `prepared` / `undo_prepared` 日志行执行只读云端目录对账：
/// - 正向中断（prepared / uncertain）：目标态存在且原态消失 → `applied`；目标态不存在且原态仍在 → `skipped`（未生效）；双态并存或多同名 → 保持 `uncertain` 绝不猜测。
/// - 撤销中断（undo_prepared，M-6）：逆向判定——原态恢复且目标态消失 → `undone`（已撤销）；目标态仍在且原态缺失 → 恢复为 `applied` 供继续撤销；双态不明 → 保持 `uncertain`。
public enum JournalReconciler {
    private struct ActionKey: Hashable {
        let taskId: String
        let actionId: String
    }

    struct PendingTask: Identifiable, Equatable {
        let id: String
        let actionCount: Int
    }

    private static func pendingActionKeys(journal: [JournalRow], wal: [ReversibleWalRecord]) -> Set<ActionKey> {
        Set(journal.map { ActionKey(taskId: $0.runId, actionId: $0.actionId) })
            .union(wal.map { ActionKey(taskId: $0.taskId, actionId: $0.actionId) })
    }

    static func pendingActionCount(journal: [JournalRow], wal: [ReversibleWalRecord]) -> Int {
        pendingActionKeys(journal: journal, wal: wal).count
    }

    static func pendingTasks(journal: [JournalRow], wal: [ReversibleWalRecord]) -> [PendingTask] {
        Dictionary(grouping: pendingActionKeys(journal: journal, wal: wal), by: \.taskId)
            .map { PendingTask(id: $0.key, actionCount: $0.value.count) }
            .sorted { $0.id < $1.id }
    }

    @MainActor private static func manualCheckBlocked(taskId: String, drive: any CloudDrive) -> Bool {
        ExecutionEngine.shared.isExecuting(accountId: drive.accountId)
            || PlanAndTaskStore.shared.tasks.first(where: { $0.id == taskId }).map { !$0.matchesExecutionDrive(drive) } == true
    }

    /// Authorization captured from the original task's missing-only artwork actions.
    public struct MatchingArtworkRetention: Sendable {
        let taskId: String
        let artworkNames: [String: String]
        let relatedTaskIds: Set<String>
    }

    private static func retainMatchingArtwork(
        _ entry: CloudEntry, row: ReversibleWalRecord, drive: any CloudDrive,
        approval: MatchingArtworkRetention?, wal: ReversibleWalStore
    ) throws -> Bool {
        guard drive.kind == .p123, !Task.isCancelled, let approval, approval.taskId == row.taskId,
              let target = row.pendingUploadTarget, approval.artworkNames[row.actionId] == target.name,
              entry.fileId != target.id, target.matchesArtworkContent(entry) else { return false }
        return try wal.retainExistingUploadIfPending(row, relatedTaskIds: approval.relatedTaskIds)
    }

    public struct ReconcileEntry: Identifiable, Hashable, Sendable {
        public let id: String
        public let actionId: String
        public let operation: String
        public let outcome: String // "applied" | "not_applied" | "reverted" | "skipped" | "uncertain"
        public let detail: String

        public init(id: String, actionId: String, operation: String, outcome: String, detail: String) {
            self.id = id
            self.actionId = actionId
            self.operation = operation
            self.outcome = outcome
            self.detail = detail
        }
    }

    public struct ReconcileReport: Hashable, Sendable {
        public let confirmedApplied: Int
        public let confirmedNotApplied: Int
        public let confirmedReverted: Int
        public let stillUncertain: Int
        public let entries: [ReconcileEntry]
        public var confirmedRetained: Int { entries.filter { $0.outcome == "skipped" }.count }

        public init(confirmedApplied: Int, confirmedNotApplied: Int, confirmedReverted: Int, stillUncertain: Int, entries: [ReconcileEntry]) {
            self.confirmedApplied = confirmedApplied
            self.confirmedNotApplied = confirmedNotApplied
            self.confirmedReverted = confirmedReverted
            self.stillUncertain = stillUncertain
            self.entries = entries
        }
    }

    @MainActor
    public static func uncertainRows(runId: String, journal: OperationJournal? = nil) -> [JournalRow] {
        guard !runId.isEmpty else { return [] }
        return (journal ?? .shared).rows(forRunId: runId).filter {
            $0.status == .uncertain || $0.status == .prepared || $0.status == .undoPrepared
        }
    }

    /// nil 仅表示名称确实空闲。同名对象的类型、身份或数量不符时不得据此推断另一端已消失。
    private static func namedEntry(in listing: [CloudEntry], name: String,
                                   matches: (CloudEntry) -> Bool) throws -> CloudEntry? {
        let named = listing.filter { $0.fileName.caseInsensitiveCompare(name) == .orderedSame }
        guard let entry = named.first else { return nil }
        guard named.count == 1, matches(entry) else {
            throw DriveError.invalidInput("「\(name)」存在同名冲突或与日志快照不符，保留待核实")
        }
        return entry
    }

    public static func reconcile(
        runId: String,
        drive: any CloudDrive,
        journal: OperationJournal? = nil,
        wal: ReversibleWalStore = .shared
    ) async -> ReconcileReport {
        await reconcileJournal(runId: runId, drive: drive, journal: journal, wal: wal, includeUndo: true)
    }

    static func reconcileJournal(runId: String, drive: any CloudDrive, journal: OperationJournal?,
                                 wal: ReversibleWalStore, includeUndo: Bool) async -> ReconcileReport {
        let store = await MainActor.run { journal ?? OperationJournal.shared }
        let pending = await MainActor.run {
            uncertainRows(runId: runId, journal: store).filter { includeUndo || $0.status != .undoPrepared }
        }
        if await manualCheckBlocked(taskId: runId, drive: drive) {
            return ReconcileReport(confirmedApplied: 0, confirmedNotApplied: 0, confirmedReverted: 0,
                stillUncertain: pending.count, entries: pending.map { row in
                    ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op, outcome: "uncertain", detail: "任务仍在执行／撤销，未核实在途请求")
                })
        }
        guard !pending.isEmpty else {
            return ReconcileReport(confirmedApplied: 0, confirmedNotApplied: 0, confirmedReverted: 0, stillUncertain: 0, entries: [])
        }

        var cache: [String: [CloudEntry]] = [:]
        func listCached(_ parent: String) async -> [CloudEntry]? {
            if let hit = cache[parent] { return hit }
            guard let list = try? await drive.list(folderId: parent) else { return nil }
            cache[parent] = list
            return list
        }

        var entries: [ReconcileEntry] = []
        var applied = 0
        var notApplied = 0
        var reverted = 0
        var stillUncertain = 0

        @MainActor
        func commit(_ row: JournalRow, status: JournalRowStatus, createdId: String? = nil,
                    error: String? = nil, upload: ReversibleWalRecord? = nil) -> Bool {
            let write = { store.reconcileIfPending(row, status: status, createdId: createdId, error: error) }
            if (row.op == "artwork" || row.op == "upload") && row.status != .undoPrepared {
                return wal.withMatchingUploadRecord(taskId: row.runId, actionId: row.actionId, observed: upload, commit: write)
            }
            return write()
        }

        for row in pending {
            if (row.op == "artwork" || row.op == "upload"), row.status != .undoPrepared,
               let transaction = wal.find(taskId: runId, actionId: row.actionId), transaction.operation == "upload" {
                let state = transaction.accountId == drive.accountId ? transaction.state : ""
                let report: (outcome: String, detail: String)
                switch state {
                case "applied":
                    // Upload undo remains backed solely by the WAL, never by the legacy journal.
                    guard await commit(row, status: .applied, upload: transaction) else { continue }
                    applied += 1
                    report = ("applied", "可逆日志已确认生效")
                case "skipped", "not_applied":
                    let note = transaction.error ?? (state == "skipped" ? "已存在，未覆盖" : "核实确认远端未写入")
                    guard await commit(row, status: .skipped, error: note, upload: transaction) else { continue }
                    if state == "not_applied" { notApplied += 1 }
                    report = (state, note)
                case "reverted", "preserved", "substituted":
                    guard await commit(row, status: .undone, upload: transaction) else { continue }
                    reverted += 1
                    report = ("reverted", "可逆日志已确认撤销收口")
                default:
                    stillUncertain += 1
                    report = ("uncertain", transaction.error ?? "可逆日志结果尚未确认")
                }
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op,
                    outcome: report.outcome, detail: report.detail))
                continue
            }
            let movingObject = row.op == "rename" || row.op == "move"
            if movingObject, row.kind != DuplicateRetentionPlanner.kindRetentionDuplicate, row.kind != "surplus_episode", row.status != .undoPrepared,
               let receipt = wal.find(taskId: runId, actionId: row.actionId),
               receipt.accountId != drive.accountId || receipt.operation != row.op || needsForwardProof(receipt) {
                stillUncertain += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op,
                    outcome: "uncertain", detail: "文件身份或位置尚未核实"))
                continue
            }
            guard let afterParent = row.destParentId ?? row.parentId else {
                stillUncertain += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op, outcome: "uncertain", detail: "日志缺少预期目标目录快照，需手动核实"))
                continue
            }
            guard let afterList = await listCached(afterParent) else {
                stillUncertain += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op, outcome: "uncertain", detail: "无法读取目标目录，请检查网络或权限"))
                continue
            }
            let expectDir = (
                row.op == "mkdir"
                || row.kind == "folder"
                || row.kind == "disc_folder"
                || row.kind == "leftover"
                || row.kind == LibraryDestination.kind
                || row.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove
            )
            let expectedId = drive.kind.idsArePaths ? DrivePaths.join(parent: afterParent, name: row.newName) : row.fileId
            let afterId = row.createdId ?? (movingObject ? expectedId : nil)
            let hasBefore = !row.oldName.isEmpty && row.parentId != nil
            let exactBefore: CloudEntry?
            let exactAfter: CloudEntry?
            do {
                if movingObject && (!hasBefore || (!drive.kind.idsArePaths && row.fileId?.isEmpty != false)) {
                    throw DriveError.invalidInput("日志缺少原位置或文件 ID，保留待核实")
                }
                exactAfter = try namedEntry(in: afterList, name: row.newName) {
                    $0.isDir == expectDir && (afterId == nil || $0.fileId == afterId)
                        && (!movingObject || $0.parentFileId == nil || $0.parentFileId == afterParent)
                }
                if hasBefore, let parent = row.parentId {
                    guard let list = await listCached(parent) else {
                        throw DriveError.invalidInput("核实失败：源目录读取失败，请检查网络后重试")
                    }
                    exactBefore = try namedEntry(in: list, name: row.oldName) {
                        $0.isDir == expectDir && (row.fileId == nil || $0.fileId == row.fileId)
                            && (!movingObject || $0.parentFileId == nil || $0.parentFileId == parent)
                    }
                } else {
                    exactBefore = nil
                }
            } catch {
                stillUncertain += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op,
                                              outcome: "uncertain", detail: error.localizedDescription))
                continue
            }

            // 1. 撤销中断核实（M-6：undo_prepared 逆向判定）
            if row.status == .undoPrepared {
                if (hasBefore && exactBefore != nil && exactAfter == nil) || (!hasBefore && exactAfter == nil) {
                    guard await commit(row, status: .undone, error: nil) else { continue }
                    reverted += 1
                    entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op, outcome: "reverted", detail: hasBefore ? "已确认撤销生效：对象已回到原位置" : "已确认新建对象已撤销移除"))
                } else if exactAfter != nil && exactBefore == nil {
                    guard await commit(row, status: .applied, createdId: exactAfter?.fileId) else { continue }
                    applied += 1
                    entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op, outcome: "applied", detail: "已确认撤销未生效：对象仍在新位置，已恢复为 applied 可重试撤销"))
                } else {
                    stillUncertain += 1
                    entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op, outcome: "uncertain", detail: "撤销状态无法自动判定，请手动核实网盘"))
                }
                continue
            }

            // 2. 正向中断核实（prepared / uncertain）
            if lacksUploadCreationProof(operation: row.op, drive: drive),
               afterList.contains(where: { $0.fileName.caseInsensitiveCompare(row.newName) == .orderedSame }) {
                stillUncertain += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op,
                    outcome: "uncertain", detail: "缺少本次上传的创建回执，保留待核实"))
                continue
            }
            if let hit = exactAfter, exactBefore == nil {
                guard await commit(row, status: .applied, createdId: hit.fileId) else { continue }
                applied += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op, outcome: "applied", detail: "已确认远端生效：\(hit.fileName)"))
            } else if exactAfter == nil && (!hasBefore || exactBefore != nil) {
                guard await commit(row, status: .skipped, error: "核实确认远端未写入") else { continue }
                notApplied += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op, outcome: "not_applied", detail: "已确认远端未生效，可安全重跑"))
            } else {
                stillUncertain += 1
                let why: String
                if exactAfter != nil && exactBefore != nil { why = "源对象与目标对象同时存在，需手动核实" }
                else { why = "远端状态与预期前后快照不完全匹配，保留暂停" }
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op, outcome: "uncertain", detail: why))
            }
        }

        if entries.count < pending.count {
            let uncommitted = Set(pending.map(\.id)).subtracting(entries.map(\.id))
            let current = await MainActor.run { uncertainRows(runId: runId, journal: store) }
            for row in current where uncommitted.contains(row.id) && (includeUndo || row.status != .undoPrepared) {
                stillUncertain += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.op,
                                              outcome: "uncertain", detail: "本次核实结果未写入，请按当前日志重新核实"))
            }
        }
        return ReconcileReport(
            confirmedApplied: applied,
            confirmedNotApplied: notApplied,
            confirmedReverted: reverted,
            stillUncertain: stillUncertain,
            entries: entries
        )
    }

    /// Explicitly skip the upload and leave the visible file untouched, regardless of its ownership.
    static func keepExistingUpload(
        _ record: ReversibleWalRecord, drive: any CloudDrive, relatedTaskIds: Set<String>,
        journal: OperationJournal? = nil, wal: ReversibleWalStore = .shared
    ) async throws {
        guard drive.kind == .p123, record.accountId == drive.accountId,
              let expected = record.pendingUploadTarget,
              !(await manualCheckBlocked(taskId: record.taskId, drive: drive)) else {
            throw DriveError.invalidInput("此上传仍不具备保留现有文件的条件")
        }
        guard let file = try await drive.uniqueEntry(parentId: expected.parent, name: expected.name),
              file.fileName.caseInsensitiveCompare(expected.name) == .orderedSame, !file.isDir else {
            throw DriveError.invalidInput("目标目录中没有唯一的同名文件，保留待核实")
        }
        try await MainActor.run {
            guard !Task.isCancelled, !manualCheckBlocked(taskId: record.taskId, drive: drive) else {
                throw DriveError.invalidInput("任务状态已变化，请重新核实")
            }
            let store = journal ?? OperationJournal.shared
            let displayRows = store.rows(forRunId: record.taskId).filter {
                $0.actionId == record.actionId && ($0.op == "artwork" || $0.op == "upload")
            }
            guard !displayRows.contains(where: { $0.status == .undoPrepared || $0.status == .undone }) else {
                throw DriveError.invalidInput("该素材有撤销记录，请先核实撤销状态")
            }
            guard try wal.retainExistingUploadIfPending(record, relatedTaskIds: relatedTaskIds) else {
                throw DriveError.invalidInput("上传记录已变化，请重新核实")
            }
            for row in displayRows {
                store.markSkipped(rowId: row.id, error: "已存在，未覆盖")
            }
        }
    }

    /// 核实可逆操作后，再同步对应的展示日志。每个待核实动作只计一次。
    public static func reconcileTask(
        taskId: String, drive: any CloudDrive,
        journal: OperationJournal? = nil, wal: ReversibleWalStore = .shared,
        matchingArtwork: MatchingArtworkRetention? = nil
    ) async -> ReconcileReport {
        let pendingUploads = Dictionary(uniqueKeysWithValues: wal.uncertainRecords().filter {
            $0.taskId == taskId && $0.accountId == drive.accountId && $0.operation == "upload" && $0.state != "undo_prepared"
        }.map { ($0.id, $0) })
        let transaction = await reconcileReversibleWal(taskId: taskId, drive: drive, wal: wal, matchingArtwork: matchingArtwork)
        if !(await manualCheckBlocked(taskId: taskId, drive: drive)) {
            for result in transaction.entries where result.outcome == "uncertain" {
                guard let row = pendingUploads[result.id] else { continue }
                try? wal.notePendingUploadCheck(row, reason: result.detail)
            }
        }
        let display = await reconcile(runId: taskId, drive: drive, journal: journal, wal: wal)
        let reportedActions = Set(transaction.entries.map(\.actionId))
        let transactionPending = Set(transaction.entries.filter { $0.outcome == "uncertain" }.map(\.actionId))
        let displayPending = display.entries.filter { $0.outcome == "uncertain" && !transactionPending.contains($0.actionId) }
        let stillPending = Set(displayPending.map(\.actionId))
        let entries = transaction.entries.filter { !stillPending.contains($0.actionId) }
            + displayPending + display.entries.filter { $0.outcome != "uncertain" && !reportedActions.contains($0.actionId) }
        return ReconcileReport(
            confirmedApplied: entries.filter { $0.outcome == "applied" }.count,
            confirmedNotApplied: entries.filter { $0.outcome == "not_applied" }.count,
            confirmedReverted: entries.filter { $0.outcome == "reverted" }.count,
            stillUncertain: entries.filter { $0.outcome == "uncertain" }.count,
            entries: entries
        )
    }

    /// 同步核实 `ReversibleWalStore` 中处于 `prepared` / `uncertain` / `undo_prepared` 的可逆事务行。
    // A path and matching bytes do not identify the writer after an interrupted upload.
    private static func lacksUploadCreationProof(operation: String, drive: any CloudDrive) -> Bool {
        drive.kind.idsArePaths && (operation == "upload" || operation == "artwork")
    }

    // 手动核实不能用同名或等大覆盖自动核实保留的身份冲突。
    private static func needsForwardProof(_ row: ReversibleWalRecord) -> Bool {
        (row.state == "prepared" || row.state == "uncertain")
            && (row.mayStillComplete == true || row.operation == "rename" || row.operation == "move")
    }

    public static func reconcileReversibleWal(
        taskId: String,
        drive: any CloudDrive,
        wal: ReversibleWalStore = .shared,
        matchingArtwork: MatchingArtworkRetention? = nil
    ) async -> ReconcileReport {
        if await manualCheckBlocked(taskId: taskId, drive: drive) {
            let pending = wal.uncertainRecords().filter { $0.taskId == taskId }
            return ReconcileReport(confirmedApplied: 0, confirmedNotApplied: 0, confirmedReverted: 0,
                stillUncertain: pending.count, entries: pending.map { row in
                    ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "uncertain", detail: "任务仍在执行／撤销，未核实在途请求")
                })
        }
        let forward = wal.uncertainRecords().filter { $0.taskId == taskId && needsForwardProof($0) }
        let preliminary = await reconcileForward(forward, drive: drive, wal: wal, matchingArtwork: matchingArtwork) {
            !manualCheckBlocked(taskId: taskId, drive: drive)
        }
        let pending = wal.uncertainRecords().filter { $0.taskId == taskId }
        guard !pending.isEmpty else { return preliminary }
        var applied = preliminary.confirmedApplied, notApplied = preliminary.confirmedNotApplied, reverted = 0, still = 0
        var entries = preliminary.entries.filter { $0.outcome != "uncertain" }
        var superseded = Set<String>()
        let forwardDetails = Dictionary(preliminary.entries.filter { $0.outcome == "uncertain" }.map { ($0.id, $0) },
                                        uniquingKeysWith: { first, _ in first })
        for row in pending {
            guard row.accountId == drive.accountId else {
                still += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "uncertain", detail: "日志账号与当前网盘不匹配，跳过核实"))
                continue
            }
            if needsForwardProof(row) {
                still += 1
                if let pendingResult = forwardDetails[row.id] {
                    entries.append(pendingResult)
                } else {
                    entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                        outcome: "uncertain", detail: "操作结果尚未确认，保留待核实状态"))
                }
                continue
            }
            guard let after = row.after else {
                still += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                                              outcome: "uncertain", detail: "缺少目标快照，保留待核实"))
                continue
            }
            guard let afterList = try? await drive.list(folderId: after.parent) else {
                still += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                                              outcome: "uncertain", detail: "目标目录读取失败，保留待核实"))
                continue
            }
            if row.state != "undo_prepared", lacksUploadCreationProof(operation: row.operation, drive: drive),
               afterList.contains(where: { $0.fileName.caseInsensitiveCompare(after.name) == .orderedSame }) {
                still += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                    outcome: "uncertain", detail: "缺少本次上传的创建回执，保留待核实"))
                continue
            }
            if row.operation == "upload", row.state != "undo_prepared", drive.kind == .p123 {
                let named = afterList.filter { $0.fileName.caseInsensitiveCompare(after.name) == .orderedSame }
                if named.count == 1, let target = named.first {
                    do {
                        if try retainMatchingArtwork(target, row: row, drive: drive, approval: matchingArtwork, wal: wal) {
                            entries.append(retainedArtworkEntry(row))
                            continue
                        }
                    } catch {
                        still += 1
                        entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                                                      outcome: "uncertain", detail: "核实结果写盘失败，未继续执行"))
                        continue
                    }
                }
                if let target = named.first,
                   named.count != 1 || target.isDir || target.fileId.isEmpty || target.fileId != after.id {
                    still += 1
                    let detail = named.count > 1 ? "目标目录有多个同名对象，保留待核实"
                        : "目标名称已被占用，日志无法确认是本次创建的文件"
                    entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                                                  outcome: "uncertain", detail: detail))
                    continue
                }
            }
            // 上传后发现同名但大小不同的文件时，不得把它核实为成功或未写入。
            if row.operation == "upload",
               afterList.contains(where: { !$0.isDir && $0.fileName.caseInsensitiveCompare(after.name) == .orderedSame && $0.size != after.size }) {
                still += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "uncertain", detail: "上传文件大小与日志不符，请人工核实"))
                continue
            }
            if row.operation == "upload",
               let expected = ContentDigest.parseMd5OrNull(after.contentMD5)?.digest,
               afterList.contains(where: { entry in
                   guard !entry.isDir, entry.fileName.caseInsensitiveCompare(after.name) == .orderedSame,
                         let actual = ContentDigest.normalize(algorithm: entry.hashAlgorithm, hash: entry.contentHash),
                         actual.algorithm == "MD5" else { return false }
                   return actual.digest != expected
               }) {
                still += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "uncertain", detail: "上传内容 MD5 与日志不符，请人工核实"))
                continue
            }
            func reconciledSnapshot(_ entry: CloudEntry, intended: RemoteSnapshot) -> RemoteSnapshot {
                // 列表可能不提供 MD5；恢复状态不能抹掉上传前落盘的本地摘要。
                let actual = RemoteSnapshot.from(entry, parent: intended.parent, workLabel: intended.workLabel)
                return row.operation == "upload" ? actual.with(contentMD5: intended.contentMD5) : actual
            }
            func matchesSnapshot(_ entry: CloudEntry, _ snap: RemoteSnapshot) -> Bool {
                guard entry.isDir == snap.directory else { return false }
                if !snap.id.isEmpty && !drive.kind.idsArePaths {
                    return entry.fileId == snap.id
                }
                if !snap.directory && snap.size > 0 && entry.size > 0 {
                    return entry.size == snap.size
                }
                return true
            }
            do {
                let exactAfter = try namedEntry(in: afterList, name: after.name) { matchesSnapshot($0, after) }
                let exactBefore: CloudEntry?
                if let before = row.before {
                    let listing = before.parent == after.parent ? afterList : try await drive.list(folderId: before.parent)
                    exactBefore = try namedEntry(in: listing, name: before.name) { matchesSnapshot($0, before) }
                } else {
                    exactBefore = nil
                }
                if row.state == "undo_prepared" {
                    if row.before == nil, let destination = row.undoResult {
                        guard let targetList = try? await drive.list(folderId: destination.parent) else {
                            still += 1
                            entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "uncertain", detail: "无法读取撤销保留区，转存状态仍待核实"))
                            continue
                        }
                        let targetCandidates = targetList.filter {
                            $0.fileId == destination.id || $0.fileName.caseInsensitiveCompare(destination.name) == .orderedSame
                        }
                        let targetMatches = targetCandidates.filter { entry in
                            guard entry.fileId == destination.id && entry.fileName == destination.name
                                && entry.isDir == destination.directory
                                && (destination.directory || entry.size == destination.size)
                                && (destination.directory || destination.etag?.isEmpty != false || entry.etag == destination.etag) else { return false }
                            if !destination.directory, let expected = destination.contentMD5,
                               let actual = ContentDigest.normalize(algorithm: entry.hashAlgorithm, hash: entry.contentHash), actual.algorithm == "MD5" {
                                return actual.digest == expected
                            }
                            return true
                        }
                        let sourceOccupied = afterList.contains {
                            $0.fileId == after.id || $0.fileName.caseInsensitiveCompare(after.name) == .orderedSame
                        }
                        if !sourceOccupied, targetCandidates.count == 1, targetMatches.count == 1 {
                            let restored = RemoteSnapshot.from(targetMatches[0], parent: destination.parent, workLabel: destination.workLabel)
                            let preserved = row.preserveUnverifiedAsset == true
                            guard try wal.reconcileUndoIfPending(row, outcome: .reverted(restored, preserved: preserved)) else {
                                superseded.insert(row.actionId)
                                continue
                            }
                            reverted += 1
                            entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "reverted", detail: preserved ? "核实确认当前素材已转存保留" : "核实确认新建对象已转存撤销区"))
                        } else if let exactAfter, targetCandidates.isEmpty {
                            guard try wal.reconcileUndoIfPending(row, outcome: .stillApplied(reconciledSnapshot(exactAfter, intended: after))) else {
                                superseded.insert(row.actionId)
                                continue
                            }
                            applied += 1
                            entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "applied", detail: "转存未落地，已恢复为可重试撤销状态"))
                        } else {
                            still += 1
                            entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "uncertain", detail: "撤销转存存在双态或目标快照不符，需人工核实"))
                        }
                        continue
                    }
                    if let before = row.before, let exactBefore, exactAfter == nil {
                        guard try wal.reconcileUndoIfPending(row, outcome: .reverted(RemoteSnapshot.from(exactBefore, parent: before.parent))) else {
                            superseded.insert(row.actionId)
                            continue
                        }
                        if row.operation == "retention_move" {
                            RetentionZoneEngine.shared.markRestored(taskId: row.taskId, actionId: row.actionId)
                        }
                        reverted += 1
                        entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "reverted", detail: "核实确认撤销已生效"))
                    } else if row.before == nil, exactAfter == nil {
                        guard try wal.reconcileUndoIfPending(row, outcome: .reverted(nil)) else {
                            superseded.insert(row.actionId)
                            continue
                        }
                        reverted += 1
                        entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "reverted", detail: "核实确认新建对象已撤销移除"))
                    } else if let exactAfter, exactBefore == nil {
                        guard try wal.reconcileUndoIfPending(row, outcome: .stillApplied(reconciledSnapshot(exactAfter, intended: after))) else {
                            superseded.insert(row.actionId)
                            continue
                        }
                        applied += 1
                        entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "applied", detail: "撤销尚未落地，已恢复为可重试撤销状态"))
                    } else {
                        still += 1
                        entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "uncertain", detail: "撤销状态仍待人工核实"))
                    }
                } else {
                    if let exactAfter, exactBefore == nil {
                        guard try wal.reconcileForwardIfPending(row, state: "applied", after: reconciledSnapshot(exactAfter, intended: after)) else {
                            superseded.insert(row.actionId)
                            continue
                        }
                        applied += 1
                        entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "applied", detail: "核实确认远端操作已生效"))
                    } else if exactAfter == nil && (row.before == nil || exactBefore != nil) && row.mayStillComplete != true {
                        guard try wal.reconcileForwardIfPending(row, state: "not_applied", error: "核实确认远端未发生变化") else {
                            superseded.insert(row.actionId)
                            continue
                        }
                        notApplied += 1
                        entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "not_applied", detail: "核实确认远端未发生变化"))
                    } else {
                        still += 1
                        entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "uncertain", detail: "无法自动确认远端状态"))
                    }
                }
            } catch {
                still += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation, outcome: "uncertain", detail: "核实未完成：\(error.localizedDescription)"))
            }
        }
        if !superseded.isEmpty {
            for row in wal.uncertainRecords() where row.taskId == taskId && superseded.contains(row.actionId) {
                still += 1
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                                              outcome: "uncertain", detail: "日志已更新，请按当前记录重新核实"))
            }
        }
        return ReconcileReport(confirmedApplied: applied, confirmedNotApplied: notApplied, confirmedReverted: reverted, stillUncertain: still, entries: entries)
    }

    private static func retainedArtworkEntry(_ row: ReversibleWalRecord) -> ReconcileEntry {
        ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                       outcome: "skipped", detail: "云盘已有内容一致的素材，已保留")
    }

    /// 自动恢复仅核实本次正向事务；不猜测路径身份，不触碰撤销日志，也不执行云端写入。
    public static func reconcileForwardAutomatically(
        taskId: String,
        drive: any CloudDrive,
        wal: ReversibleWalStore = .shared,
        matchingArtwork: MatchingArtworkRetention? = nil,
        authorization: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> ReconcileReport {
        let pending = wal.uncertainRecords().filter {
            $0.taskId == taskId && ($0.state == "prepared" || $0.state == "uncertain")
        }
        return await reconcileForward(pending, drive: drive, wal: wal, matchingArtwork: matchingArtwork, authorization: authorization)
    }

    private static func reconcileForward(
        _ pending: [ReversibleWalRecord], drive: any CloudDrive, wal: ReversibleWalStore,
        matchingArtwork: MatchingArtworkRetention?, authorization: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> ReconcileReport {
        func authorized() async -> Bool {
            guard !Task.isCancelled else { return false }
            if let authorization { return await authorization() }
            return true
        }

        // An automatic end-of-attempt read lives under a scoped lease. Recheck the original
        // binding synchronously with each local ledger commit, not just before the request.
        func commit(_ action: @Sendable () throws -> Bool) async throws -> Bool {
            if let authorization {
                return try await MainActor.run {
                    guard !Task.isCancelled, authorization() else { return false }
                    return try action()
                }
            }
            return try action()
        }
        var applied = 0, notApplied = 0, still = 0
        var entries: [ReconcileEntry] = []
        var listings: [String: [CloudEntry]] = [:]
        var unreadable = Set<String>()
        var digests: [String: String] = [:]
        var digestRequested = Set<String>()

        var backgroundStates: [String: PendingOperationState] = [:]
        func jobKey(_ row: ReversibleWalRecord) -> String? {
            guard let id = row.backgroundTaskId, !id.isEmpty, let operation = row.backgroundOperation,
                  operation == "move" || operation == "upload" else { return nil }
            return operation + "\u{0}" + id
        }
        // 先获得后台终态，再读取目录，避免用后台结束前的旧目录快照判定未生效。
        for row in pending where row.accountId == drive.accountId && row.mayStillComplete == true {
            guard await authorized() else { break }
            guard let key = jobKey(row), backgroundStates[key] == nil,
                  let id = row.backgroundTaskId, let operation = row.backgroundOperation else { continue }
            do { backgroundStates[key] = try await drive.pendingOperationState(taskId: id, operation: operation) }
            catch { backgroundStates[key] = .processing }
        }

        func list(_ parent: String) async -> [CloudEntry]? {
            if let cached = listings[parent] { return cached }
            guard !unreadable.contains(parent), await authorized() else { return nil }
            do {
                let result = try await drive.list(folderId: parent)
                listings[parent] = result
                return result
            } catch {
                unreadable.insert(parent)
                return nil
            }
        }
        func md5(_ entry: CloudEntry, parent: String) async -> String? {
            if let known = ContentDigest.normalize(algorithm: entry.hashAlgorithm, hash: entry.contentHash), known.algorithm == "MD5" {
                return known.digest
            }
            let key = parent + "\u{0}" + entry.fileId
            if digestRequested.contains(key) { return digests[key] }
            guard await authorized() else { return nil }
            digestRequested.insert(key)
            guard let value = try? await drive.assetMD5(fileId: entry.fileId, parentId: parent, expectedSize: entry.size),
                  let normalized = ContentDigest.parseMd5OrNull(value)?.digest else { return nil }
            digests[key] = normalized
            return normalized
        }
        func strongEtag(_ value: String?) -> Bool {
            guard let value, !value.isEmpty else { return false }
            return !value.lowercased().hasPrefix("w/")
        }
        func matches(_ entry: CloudEntry, snapshot: RemoteSnapshot, expectedId: String) async -> Bool {
            guard entry.fileName == snapshot.name, entry.isDir == snapshot.directory,
                  !expectedId.isEmpty, entry.fileId == expectedId,
                  entry.parentFileId == nil || entry.parentFileId == snapshot.parent else { return false }
            if !snapshot.directory {
                guard entry.size == snapshot.size else { return false }
                if let etag = snapshot.etag, !etag.isEmpty, entry.etag != etag { return false }
                if let expected = snapshot.contentMD5 {
                    guard let actual = await md5(entry, parent: snapshot.parent), actual == expected else { return false }
                }
            }
            return true
        }
        func unresolved(_ row: ReversibleWalRecord, _ reason: String) {
            still += 1
            entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                outcome: "uncertain", detail: reason))
        }

        let supported: Set<String> = ["rename", "move", "backup", "quarantine", "retention_move", "mkdir", "upload"]
        for row in pending {
            guard await authorized() else { unresolved(row, "核实范围或登录已变化，未改写日志"); continue }
            guard row.accountId == drive.accountId else { unresolved(row, "任务账号与当前网盘不匹配，未自动核实"); continue }
            guard supported.contains(row.operation), let after = row.after else {
                unresolved(row, "缺少可安全自动核实的正向快照"); continue
            }
            guard let destination = await list(after.parent) else {
                unresolved(row, "目标目录读取失败，保留待核实状态"); continue
            }
            var source: [CloudEntry] = []
            if let before = row.before {
                guard let result = await list(before.parent) else {
                    unresolved(row, "源目录读取失败，保留待核实状态"); continue
                }
                source = result.filter { $0.fileName.caseInsensitiveCompare(before.name) == .orderedSame }
            }
            let target = destination.filter { $0.fileName.caseInsensitiveCompare(after.name) == .orderedSame }
            guard target.count <= 1, source.count <= 1 else {
                unresolved(row, "源或目标存在同名歧义，未自动判定"); continue
            }
            if let entry = target.first, source.isEmpty {
                do {
                    if try await commit({ try retainMatchingArtwork(entry, row: row, drive: drive, approval: matchingArtwork, wal: wal) }) {
                        entries.append(retainedArtworkEntry(row))
                        continue
                    }
                } catch {
                    unresolved(row, "核实结果写盘失败，未继续执行")
                    continue
                }
            }
            if !target.isEmpty, lacksUploadCreationProof(operation: row.operation, drive: drive) {
                unresolved(row, "缺少本次上传的创建回执，保留待核实")
                continue
            }
            let targetId = drive.kind.idsArePaths ? DrivePaths.join(parent: after.parent, name: after.name) : after.id
            if row.operation == "upload", drive.kind == .p123, targetId.isEmpty, !target.isEmpty {
                unresolved(row, "123 上传缺少可核对的文件 ID，现有文件的归属仍待确认")
                continue
            }
            var outcome: String?
            var confirmed: RemoteSnapshot?
            if let entry = target.first, source.isEmpty {
                var proven = false
                var verifiedEntry = entry
                if row.operation == "upload", row.before == nil, !after.directory, let expected = after.contentMD5 {
                    // 上传意图尚未获得稳定 ID 时，也必须以本地上传字节摘要证明内容。
                    let identityMatches = targetId.isEmpty || entry.fileId == targetId
                    let etagMatches = after.etag?.isEmpty != false || entry.etag == after.etag
                    if identityMatches && entry.fileName == after.name && !entry.isDir && entry.size == after.size && etagMatches {
                        if !targetId.isEmpty && drive.capabilities.supportsUploadedEntryLookup {
                            do {
                                guard await authorized() else {
                                    unresolved(row, "核实范围或登录已变化，未读取上传详情")
                                    continue
                                }
                                if let detail = try await drive.uploadedEntry(fileId: targetId, parentId: after.parent, name: after.name) {
                                    verifiedEntry = detail
                                }
                            } catch {
                                unresolved(row, "无法确认回执指向的上传文件，保留待核实状态")
                                continue
                            }
                        }
                        if verifiedEntry.fileId == entry.fileId && verifiedEntry.fileName == after.name
                            && !verifiedEntry.isDir && verifiedEntry.size == after.size,
                           let actual = await md5(verifiedEntry, parent: after.parent), actual == expected {
                            proven = true
                        }
                    }
                } else if row.before == nil, row.operation == "mkdir", after.directory,
                          after.name.hasPrefix(".PanScraper.New-"),
                          UUID(uuidString: String(after.name.dropFirst(".PanScraper.New-".count))) != nil {
                    proven = entry.fileName == after.name && entry.isDir && (targetId.isEmpty || entry.fileId == targetId)
                } else if let before = row.before {
                    proven = await matches(entry, snapshot: after, expectedId: targetId)
                    if proven && drive.kind.idsArePaths {
                        let etagProof = strongEtag(before.etag) && entry.etag == before.etag
                        let digestProof: Bool
                        if let expected = before.contentMD5, !entry.isDir {
                            digestProof = await md5(entry, parent: after.parent) == expected
                        } else { digestProof = false }
                        proven = etagProof || digestProof
                    }
                }
                if proven {
                    outcome = "applied"
                    confirmed = RemoteSnapshot.from(verifiedEntry, parent: after.parent, workLabel: after.workLabel)
                        .with(contentMD5: after.contentMD5)
                }
            } else if target.isEmpty {
                if let before = row.before, let entry = source.first {
                    var unchanged = await matches(entry, snapshot: before, expectedId: before.id)
                    if unchanged && drive.kind.idsArePaths {
                        let etagProof = strongEtag(before.etag) && entry.etag == before.etag
                        let digestProof: Bool
                        if let expected = before.contentMD5, !entry.isDir {
                            digestProof = await md5(entry, parent: before.parent) == expected
                        } else { digestProof = false }
                        unchanged = etagProof || digestProof
                    }
                    if unchanged { outcome = "not_applied" }
                } else if row.before == nil {
                    // 获得过对象 ID 时，改名后出现于同一父目录不等于“从未写入”。
                    let idStillPresent = !after.id.isEmpty && destination.contains { $0.fileId == after.id }
                    if !idStillPresent && (row.operation == "upload" || row.operation == "mkdir") { outcome = "not_applied" }
                }
            }
            let backgroundFailed = jobKey(row).map { backgroundStates[$0] == .failed } ?? false
            if outcome == "not_applied", drive.kind == .guangya, row.operation == "move",
               row.state == "prepared" || row.mayStillComplete == true, row.backgroundTaskId?.isEmpty != false {
                // 可能在服务端受理后、轮询结束前退出。源位置暂时不变仍不足以允许重发。
                unresolved(row, "缺少后台移动任务号，暂时无法确认是否已受理，请核实后再继续")
                continue
            }
            if outcome == "not_applied", row.mayStillComplete == true && !backgroundFailed { outcome = nil }
            guard await authorized() else { unresolved(row, "核实范围或登录已变化，未改写日志"); continue }
            guard let outcome else {
                if row.operation == "upload" {
                    if target.isEmpty {
                        unresolved(row, "上传尚未核实，目标目录暂未看到该文件")
                    } else if !targetId.isEmpty && target.first?.fileId != targetId {
                        unresolved(row, "目标目录的同名文件 ID 与上传回执不同")
                    } else if let entry = target.first, entry.fileName != after.name || entry.isDir {
                        unresolved(row, "云盘目标的文件名或类型与预期不符")
                    } else if let entry = target.first, entry.size != after.size {
                        unresolved(row, "云盘文件大小为 \(entry.size) 字节，预期 \(after.size) 字节")
                    } else if let entry = target.first, let expected = after.contentMD5,
                              let actual = await md5(entry, parent: after.parent), actual != expected {
                        unresolved(row, "云盘文件 MD5 与上传内容不一致")
                    } else if targetId.isEmpty {
                        unresolved(row, "日志缺少可核对的上传回执 ID，现有文件的归属仍待确认")
                    } else {
                        unresolved(row, "文件 ID 已匹配，仍缺少可核验的内容摘要或版本信息")
                    }
                } else {
                    unresolved(row, "身份、内容或位置证据不足／存在冲突，保留待核实状态")
                }
                continue
            }
            do {
                // 读取期间若其他收口已更改该行，绝不覆盖其终态。
                let verifiedAfter = confirmed
                guard try await commit({
                    try wal.reconcileForwardIfPending(row, state: outcome, after: verifiedAfter,
                        error: outcome == "not_applied" ? "自动核实确认未生效" : nil, backgroundTaskFailed: backgroundFailed)
                }) else {
                    if let current = wal.find(taskId: row.taskId, actionId: row.actionId),
                       ["prepared", "uncertain", "undo_prepared"].contains(current.state) {
                        unresolved(current, "日志已更新，请按当前记录重新核实")
                    }
                    continue
                }
                if outcome == "applied" { applied += 1 } else { notApplied += 1 }
                entries.append(ReconcileEntry(id: row.id, actionId: row.actionId, operation: row.operation,
                    outcome: outcome, detail: outcome == "applied" ? "自动核实确认已生效" : "自动核实确认未生效，可安全重试"))
            } catch { unresolved(row, "核实结果写盘失败，未继续执行") }
        }
        return ReconcileReport(confirmedApplied: applied, confirmedNotApplied: notApplied, confirmedReverted: 0, stillUncertain: still, entries: entries)
    }

}
