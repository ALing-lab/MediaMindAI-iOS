import XCTest
#if canImport(MediaMindCore)
@testable import MediaMindCore
#else
@testable import MediaMindAI
#endif

/// 第 2 批（data/exec/ 1:1 逐行直译）独立单元测试套件：
/// 覆盖 NfoXml、ImageBytes、JournalReconciler（正向与 undo_prepared 逆向核实）与 TaskCancellation。
final class Batch2ExecTests: XCTestCase {

    private func changeAction(_ id: String, _ op: String, old: String = "", target: String,
                              selected: Bool = true, dependency: String? = nil) -> PlanAction {
        PlanAction(id: id, op: op, groupId: "work", fileId: id, parentId: "source",
            oldName: old, newName: target, destParentId: nil, destRef: dependency,
            kind: op == "mkdir" ? "folder" : "file", mediaKind: "movie", tmdbId: nil, season: nil, episode: nil,
            artworkUrl: nil, selected: selected, done: false, error: nil, note: nil)
    }

    @MainActor
    func testPreviewChangesIncludesDirectoryDependencyAndExcludesSubmittedAndUnselected() throws {
        let folder = changeAction("folder", "mkdir", target: "Season 01", selected: false)
        let move = changeAction("move", "move", old: "01.mkv", target: "01.mkv", dependency: folder.id)
        let earlier = changeAction("earlier", "rename", old: "02", target: "02.mkv")
        let off = changeAction("off", "rename", old: "03", target: "03.mkv", selected: false)
        var plan = ScrapePlan(id: UUID().uuidString, accountId: "test", provider: "webdav", createdAt: Date(),
            roots: [], groups: [], actions: [move, earlier, off, folder], flags: [])
        plan.submittedActionIds = [earlier.id]
        let summary = try ExecutionEngine.shared.previewChanges(in: plan)
        XCTAssertEqual(summary.works.flatMap(\.actions).map(\.id), [folder.id, move.id])
        XCTAssertEqual(summary.operationCount, 2)
        XCTAssertEqual(summary.directoryNames[folder.id], "Season 01")
        XCTAssertFalse(plan.actions.last!.selected)
        plan.actions.removeLast()
        XCTAssertThrowsError(try ExecutionEngine.shared.previewChanges(in: plan))
    }

    @MainActor
    func testPreviewChangesCountsOccupiedNameOnlyWhenSelectedOperationClaimsIt() throws {
        let occupied = changeAction("existing", "skip", old: "A.mkv", target: "A.mkv")
        let rename = changeAction("new", "rename", old: "B.mkv", target: "A.mkv")
        let off = changeAction("off", "rename", old: "C.mkv", target: "A.mkv", selected: false)
        let plan = ScrapePlan(id: UUID().uuidString, accountId: "test", provider: "webdav", createdAt: Date(),
            roots: [], groups: [], actions: [occupied, rename, off], flags: [])
        let summary = try ExecutionEngine.shared.previewChanges(in: plan)
        XCTAssertEqual(summary.operationCount, 1)
        XCTAssertEqual(summary.conflicts.count, 1)
        XCTAssertEqual(Set(summary.conflicts.first?.actionIds ?? []), Set([occupied.id, rename.id]))
        XCTAssertTrue(ExecutionChangeSummary(plan: plan, writeIds: []).conflicts.isEmpty)
    }

    private func historyRun(_ id: String, date: TimeInterval, parent: String? = nil, root: String? = nil,
                            account: String = "history-account", plan: String = "history-plan", status: String = "failed",
                            provider: String = "webdav") -> TaskRun {
        var run = TaskRun(id: id, planId: plan, accountId: account, provider: provider, sourceLabel: "same source",
            status: status, total: 2, completed: 2, succeeded: 1, failed: 1, message: "", startedAt: Date(timeIntervalSince1970: date), finishedAt: nil, errors: [])
        run.retryOfRunId = parent; run.retryRootRunId = root
        return run
    }

    private func interruptedRun(_ count: Int = 81) -> TaskRun {
        var run = historyRun("paused-rename", date: 5, status: "running", provider: "guangya")
        run.executionSessionId = "session"
        run.total = count
        run.completed = 0
        run.failed = 0
        run.succeeded = 0
        let actions = (1...count).map { changeAction("item-\($0)", "rename", old: "raw-\($0)", target: "episode-\($0)") }
        let group = PlanGroup(id: "work", kind: "tv", tmdbId: 252774, title: "白色橄榄树", year: "2025",
                              posterPath: "/poster.jpg", folderId: "folder", folderName: "source", folderNewName: nil,
                              rating: nil, confidence: nil, note: nil, warn: nil, actionIds: actions.map(\.id))
        run.executionSnapshot = ScrapePlan(id: run.planId, accountId: run.accountId, provider: run.provider,
            createdAt: run.startedAt, roots: [], groups: [group], actions: actions, flags: [])
        return run
    }

    @MainActor
    func testManualPauseAndRestartKeepsCheckpointWithoutResumingOrExpandingScope() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let initial = interruptedRun()
        store.saveTask(initial)
        var live = initial
        live.status = "paused"
        live.completed = 2
        live.succeeded = 2
        live.executionSnapshot?.actions[0].done = true
        live.executionSnapshot?.actions[1].done = true
        try store.checkpointExecutions([live])
        try store.checkpointExecutions([initial])
        var other = live
        other.executionSessionId = "other"
        other.completed = 3
        try store.checkpointExecutions([other])
        XCTAssertEqual(store.tasks.first?.status, "running")
        let restored = PlanAndTaskStore(storageURL: dir)
        let run = try XCTUnwrap(restored.tasks.first)
        XCTAssertEqual(run.status, "paused")
        XCTAssertEqual(run.completed, 2)
        XCTAssertEqual(run.succeeded, 2)
        XCTAssertEqual(run.total, 81)
        XCTAssertEqual(run.executionSnapshot?.actions.filter { !$0.done }.count, 79)
        XCTAssertEqual(run.executionSnapshot?.groups.first?.title, "白色橄榄树")
        XCTAssertEqual(run.executionSnapshot?.groups.first?.posterPath, "/poster.jpg")
        XCTAssertEqual(TaskRunHistory.interruptedWork(session: "session", paused: [run], live: [])?.id, initial.id)
        XCTAssertNil(TaskRunHistory.interruptedWork(session: "session", paused: [run], live: [initial]))
        XCTAssertNil(TaskRunHistory.interruptedWork(session: "other", paused: [run], live: []))
        XCTAssertNil(TaskRunHistory.interruptedWork(session: nil, paused: [run], live: []))
    }

    @MainActor
    func testColdStartRecoversPartialSuccessAndConfirmedFailureFromOriginalJournal() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let run = interruptedRun()
        store.saveTask(run)
        let journal = OperationJournal(storageURL: dir.appendingPathComponent("journal.json"))
        let wal = ReversibleWalStore(storageURL: dir.appendingPathComponent("wal.json"))
        let actions = try XCTUnwrap(run.executionSnapshot?.actions)
        for action in actions.prefix(10) {
            let row = journal.prepare(runId: run.id, actionId: action.id, op: action.op, kind: action.kind, fileId: action.fileId,
                                      parentId: action.parentId, destParentId: nil, oldName: action.oldName, newName: action.newName)
            if action.id == "item-6" {
                journal.markSkipped(rowId: row.id, error: "核实确认远端未写入")
            } else if action.id != "item-10" {
                journal.markApplied(rowId: row.id, createdId: action.fileId)
            }
        }
        let restarted = PlanAndTaskStore(storageURL: dir)
        restarted.restoreInterruptedProgress(journal: journal, wal: wal)
        restarted.restoreInterruptedProgress(journal: journal, wal: wal)
        let recovered = try XCTUnwrap(restarted.tasks.first)
        let snapshot = try XCTUnwrap(recovered.executionSnapshot)
        XCTAssertEqual(recovered.status, "paused")
        XCTAssertEqual(recovered.completed, 9)
        XCTAssertEqual(recovered.succeeded, 8)
        XCTAssertEqual(recovered.failed, 1)
        XCTAssertEqual(snapshot.actions.filter(\.done).count, 8)
        XCTAssertEqual(snapshot.actions.filter { $0.error != nil }.map(\.id), ["item-6"])
        XCTAssertFalse(snapshot.actions[9].done)
        XCTAssertNil(snapshot.actions[9].error)
        XCTAssertEqual(snapshot.actions.filter { !$0.done }.count, 73)
        XCTAssertEqual(PlanAndTaskStore(storageURL: dir).tasks.first, recovered)
    }

    func testRecoveryIsScopedToAttemptAndFinalDestinationAndHonorsUncertainReceipts() throws {
        var run = interruptedRun(8)
        run.status = "paused"
        func receipt(_ index: Int, account: String? = nil, attempt: String? = nil, state: String = "applied",
                     target: String? = nil, sequence: Int = 1, fileId: String? = nil, parent: String = "source") -> ReversibleWalRecord {
            ReversibleWalRecord(taskId: attempt ?? run.id, accountId: account ?? run.accountId,
                actionId: "item-\(index)", operation: "rename", sequence: sequence, state: state,
                after: RemoteSnapshot(id: fileId ?? "item-\(index)", parent: parent, name: target ?? "episode-\(index)", directory: false))
        }
        let rows = [receipt(1), receipt(2, account: "other"), receipt(3, attempt: "other"), receipt(4, target: "wrong"),
                    receipt(5), receipt(5, state: "uncertain", sequence: 2), receipt(6, state: "not_applied"),
                    receipt(7, fileId: "foreign"), receipt(8, parent: "other"), receipt(1)]
        let journal = JournalRow(runId: run.id, actionId: "item-5", op: "rename", fileId: "item-5", parentId: "source",
                                 destParentId: nil, oldName: "raw-5", newName: "episode-5", status: .applied)
        let recovered = ExecutionEngine.restoredProgress(run, journal: [journal], wal: rows)
        XCTAssertEqual(recovered.succeeded, 1)
        XCTAssertEqual(recovered.failed, 1)
        XCTAssertEqual(recovered.completed, 2)
        XCTAssertEqual(recovered.executionSnapshot?.actions.filter(\.done).map(\.id), ["item-1"])
        XCTAssertEqual(recovered.executionSnapshot?.actions.filter { $0.error != nil }.map(\.id), ["item-6"])
        XCTAssertEqual(ExecutionEngine.restoredProgress(recovered, journal: [journal], wal: rows), recovered)
    }

    func testWebDAVRecoveryFollowsRenameBeforeMoveAndCountsOnlyThisAttempt() throws {
        var run = historyRun("retry", date: 2, parent: "first", status: "paused")
        run.completed = 0
        run.succeeded = 0
        run.failed = 0
        let source = RemoteSnapshot(id: "/m/raw", parent: "/m", name: "raw", directory: false)
        let renamed = source.with(id: "/m/new", name: "new")
        let moved = renamed.with(id: "/dest/new", parent: "/dest")
        let actions = ["rename", "move"].map { op in
            PlanAction(id: op, op: op, groupId: "work", fileId: source.id, parentId: source.parent,
                oldName: source.name, newName: renamed.name, destParentId: op == "move" ? moved.parent : nil,
                destRef: nil, kind: "file", mediaKind: "movie", tmdbId: nil, season: nil, episode: nil,
                artworkUrl: nil, selected: true, done: false, error: op == "rename" ? "旧尝试失败" : nil, note: nil)
        }
        run.executionSnapshot = ScrapePlan(id: run.planId, accountId: run.accountId, provider: run.provider,
            createdAt: run.startedAt, roots: [], groups: [], actions: actions, flags: [])
        let rename = ReversibleWalRecord(taskId: run.id, accountId: run.accountId, actionId: "rename",
            operation: "rename", sequence: 1, state: "applied", before: source, after: renamed)
        var move = ReversibleWalRecord(taskId: run.id, accountId: run.accountId, actionId: "move",
            operation: "move", sequence: 2, state: "applied", before: renamed, after: moved)
        let result = ExecutionEngine.restoredProgress(run, journal: [], wal: [move, rename])
        XCTAssertEqual(result.succeeded, 2)
        XCTAssertEqual(result.completed, 2)
        XCTAssertEqual(result.failed, 0)
        var later = run
        later.total = 1
        later.executionSnapshot?.actions = [actions[1]]
        later.executionSnapshot?.executionRunIds = ["first"]
        let previous = ReversibleWalRecord(taskId: "first", accountId: run.accountId, actionId: "rename",
            operation: "rename", sequence: 1, state: "applied", before: source, after: renamed)
        let resumed = ExecutionEngine.restoredProgress(later, journal: [], wal: [previous, move])
        XCTAssertEqual(resumed.completed, 1)
        XCTAssertEqual(resumed.executionSnapshot?.actions.filter(\.done).map(\.id), ["move"])
        move.after = moved.with(id: "/other/new")
        let partial = ExecutionEngine.restoredProgress(run, journal: [], wal: [move, rename])
        XCTAssertEqual(partial.executionSnapshot?.actions.filter(\.done).map(\.id), ["rename"])
        XCTAssertEqual(partial.completed, 1)
    }

    @MainActor
    func testManualCheckKeepsChangedOrMisplacedWebDAVFilePendingAfterRestart() async throws {
        let drive = MockExecDrive()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let journal = OperationJournal(storageURL: url.appendingPathComponent("journal.json"))
        let walURL = url.appendingPathComponent("wal.json")
        let before = RemoteSnapshot(id: "/m/old", parent: "/m", name: "old", directory: false, size: 3, etag: "original")
        let row = try ReversibleWalStore(storageURL: walURL).prepare(taskId: UUID().uuidString, accountId: drive.accountId,
            actionId: "rename", operation: "rename", before: before, after: before.with(name: "new"))
        let entry = journal.prepare(runId: row.taskId, actionId: row.actionId, op: row.operation, fileId: before.id,
            parentId: before.parent, destParentId: nil, oldName: before.name, newName: "new")
        let wal = ReversibleWalStore(storageURL: walURL)
        for (path, tag) in [("/m/new", "changed"), ("/other/new", "original"), ("/m/new", "original")] {
            drive.listings["/m"] = [CloudEntry(fileId: path, fileName: "new", isDir: false, size: 3, etag: tag)]
            let report = await JournalReconciler.reconcileTask(taskId: row.taskId, drive: drive, journal: journal, wal: wal)
            let confirmed = path == "/m/new" && tag == "original"
            XCTAssertEqual(report.confirmedApplied, confirmed ? 1 : 0)
            XCTAssertEqual(report.stillUncertain, confirmed ? 0 : 1)
            XCTAssertEqual(wal.hasUncertain(taskId: row.taskId), !confirmed)
            XCTAssertEqual(journal.rows.first { $0.id == entry.id }?.status, confirmed ? .applied : .prepared)
            XCTAssertTrue(drive.renamed.isEmpty)
        }
    }

    func testInterruptedGuangyaMoveWaitsForEvidenceBeforeAllowingRetry() async throws {
        let drive = RecoveryDrive(count: 1)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try await drive.list(folderId: "source")
        let before = RemoteSnapshot.from(try XCTUnwrap(source.first), parent: "source")
        let row = try ReversibleWalStore(storageURL: url).prepare(taskId: UUID().uuidString, accountId: drive.accountId,
            actionId: "move", operation: "move", before: before, after: before.with(parent: "dest"))
        let wal = ReversibleWalStore(storageURL: url)
        let pending = await JournalReconciler.reconcileReversibleWal(taskId: row.taskId, drive: drive, wal: wal)
        XCTAssertEqual(pending.confirmedNotApplied, 0)
        XCTAssertEqual(pending.stillUncertain, 1)
        XCTAssertTrue(wal.hasUncertain(taskId: row.taskId))
        XCTAssertEqual(drive.moveCount(before.id), 0)
        // 模拟先前的后台请求稍后落地。
        _ = try await drive.move(fileId: before.id, destParentId: "dest")
        let landed = await JournalReconciler.reconcileReversibleWal(taskId: row.taskId, drive: drive, wal: wal)
        XCTAssertEqual(landed.confirmedApplied, 1)
        XCTAssertEqual(drive.moveCount(before.id), 1)
    }

    @MainActor
    func testWrongMoveDestinationBlocksRetryBeforeSkippingOrRedispatching() async throws {
        let drive = RecoveryDrive(count: 2)
        let plan = recoveryPlan(drive: drive, count: 2, operation: "move")
        let engine = ExecutionEngine.shared
        var run = TaskRun(id: UUID().uuidString, planId: plan.id, accountId: plan.accountId, provider: plan.provider,
            sourceLabel: "test", status: "paused", total: 2, completed: 0, succeeded: 0, failed: 0, message: "",
            startedAt: Date(), finishedAt: nil, errors: [])
        run.executionSnapshot = plan
        PlanAndTaskStore.shared.savePlan(plan)
        PlanAndTaskStore.shared.saveTask(run)
        defer { cleanRecoveryPlan(plan) }
        let before = RemoteSnapshot(id: "file-1", parent: "source", name: "old-1.mkv", directory: false)
        let wal = ReversibleWalStore.shared
        let row = try wal.prepare(taskId: run.id, accountId: run.accountId, actionId: "action-1",
            operation: "move", before: before, after: before.with(parent: "other"))
        try wal.change(row, state: "applied")
        XCTAssertEqual(ExecutionEngine.restoredProgress(run, journal: [], wal: wal.rows(taskId: run.id)), run)
        let started = engine.start(plan: plan, drive: drive, actionIds: plan.actions.map(\.id),
            skipDelaysForTest: true, retryOfRunId: run.id)
        if started { await engine.stopAndWait() }
        XCTAssertFalse(started)
        XCTAssertTrue(engine.lastStartError?.contains("回执") == true)
        XCTAssertEqual(PlanAndTaskStore.shared.tasks.filter { $0.planId == plan.id }, [run])
        XCTAssertEqual(drive.moveCount("file-1") + drive.moveCount("file-2"), 0)
    }

    func testRetryLineageUsesLatestRepresentativeWithoutMergingUnrelatedRuns() {
        let first = historyRun("first", date: 1)
        let retry = historyRun("retry", date: 2, parent: first.id, root: first.id, status: "running")
        let latest = historyRun("latest", date: 3, parent: retry.id, root: first.id, status: "done")
        let unrelated = historyRun("unrelated", date: 4)
        let runs = [first, retry, latest, unrelated]
        XCTAssertEqual(TaskRunHistory.representatives(in: runs).map(\.id), ["unrelated", "latest"])
        XCTAssertEqual(TaskRunHistory.attempts(for: latest, in: runs).map(\.id), ["latest", "retry", "first"])
        XCTAssertEqual(runs.count, 4)
        XCTAssertEqual(TaskRunHistory.representatives(in: runs).last?.succeeded, latest.succeeded)
    }

    func testRetryLineageIsScopedByAccountAndPlanAndSurvivesMissingParent() {
        let first = historyRun("first", date: 1)
        let retry = historyRun("retry", date: 2, parent: first.id, root: first.id)
        let latest = historyRun("latest", date: 3, parent: retry.id, root: first.id)
        let otherAccount = historyRun("account", date: 4, parent: first.id, root: first.id, account: "other")
        let otherPlan = historyRun("plan", date: 5, parent: first.id, root: first.id, plan: "other")
        XCTAssertEqual(TaskRunHistory.representatives(in: [retry, latest, otherAccount, otherPlan]).count, 3)
        XCTAssertEqual(TaskRunHistory.attempts(for: latest, in: [retry, latest, otherAccount, otherPlan]).map(\.id), ["latest", "retry"])
        let linkedWithoutRoot = historyRun("linked", date: 6, parent: first.id)
        XCTAssertEqual(TaskRunHistory.rootId(of: linkedWithoutRoot, in: [first, linkedWithoutRoot]), first.id)
    }

    func testOldRunAndQueueDecodeWithoutRetryMetadata() throws {
        let data = try JSONEncoder().encode(historyRun("legacy", date: 1))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "retryOfRunId"); object.removeValue(forKey: "retryRootRunId")
        let decoded = try JSONDecoder().decode(TaskRun.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.retryOfRunId); XCTAssertNil(decoded.retryRootRunId)
        let item = QueuedTaskItem(planId: "plan", accountId: "account", provider: "webdav", sourceLabel: "", actionCount: 1)
        let decodedItem = try JSONDecoder().decode(QueuedTaskItem.self, from: JSONEncoder().encode(item))
        XCTAssertNil(decodedItem.retryOfRunId); XCTAssertNil(decodedItem.retryRootRunId)
    }

    func testQueuedRetrySuppressesOnlyItsHistoryAndSurvivesMissingParent() {
        let root = historyRun("root", date: 1)
        let retry = historyRun("retry", date: 2, parent: root.id, root: root.id)
        let unrelated = historyRun("unrelated", date: 3)
        let otherAccount = historyRun("other", date: 4, parent: root.id, root: root.id, account: "different")
        let item = QueuedTaskItem(planId: root.planId, accountId: root.accountId, provider: root.provider, sourceLabel: "", actionCount: 1,
            retryOfRunId: retry.id, retryRootRunId: root.id)
        XCTAssertTrue(item.isRetry(of: retry, in: [retry]))
        XCTAssertTrue(item.isRetry(of: root, in: [root]))
        XCTAssertFalse(item.isRetry(of: unrelated, in: [root, retry, unrelated]))
        XCTAssertFalse(item.isRetry(of: otherAccount, in: [root, retry, otherAccount]))
        let visible = TaskRunHistory.representatives(in: [root, retry, unrelated]).filter { !item.isRetry(of: $0, in: [root, retry, unrelated]) }
        XCTAssertEqual(visible.map(\.id), [unrelated.id])
        XCTAssertEqual(TaskRunHistory.representatives(in: [root, unrelated]).map(\.id), [unrelated.id, root.id], "删除最新一次后较早尝试应仍保留")
    }

    @MainActor
    func testRetryQueuePersistsScopeAndLineageAndStoreRetainsAllAttempts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let action = PlanAction(id: "action", op: "rename", groupId: "group", fileId: "video", parentId: "source",
            oldName: "old.mkv", newName: "new.mkv", destParentId: nil, destRef: nil, kind: "file", mediaKind: "movie", tmdbId: 1,
            season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        let plan = ScrapePlan(id: "plan", accountId: "account", provider: "webdav", createdAt: Date(), roots: [], groups: [], actions: [action], flags: [])
        let url = dir.appendingPathComponent("queue.json")
        let queue = TaskQueue(storageURL: url)
        let item = queue.enqueue(plan: plan, actionIds: [action.id], retryOfRunId: "previous", retryRootRunId: "root")
        let restored = try XCTUnwrap(TaskQueue(storageURL: url).peekNext())
        XCTAssertEqual(restored.id, item.id)
        XCTAssertEqual(restored.actionIds, [action.id])
        XCTAssertEqual(restored.retryOfRunId, "previous"); XCTAssertEqual(restored.retryRootRunId, "root")
        let store = PlanAndTaskStore(storageURL: dir.appendingPathComponent("store"))
        for index in 0..<55 { store.saveTask(historyRun("attempt-\(index)", date: Double(index), parent: index == 0 ? nil : "attempt-\(index - 1)", root: index == 0 ? nil : "attempt-0")) }
        let reloaded = PlanAndTaskStore(storageURL: dir.appendingPathComponent("store"))
        XCTAssertEqual(reloaded.tasks.count, 55)
        XCTAssertEqual(TaskRunHistory.representatives(in: reloaded.tasks).map(\.id), ["attempt-54"])
    }

    private final class MockExecDrive: CloudDrive, @unchecked Sendable {
        let kind: ProviderKind = .webdav
        let accountId: String = "acc-exec"
        let rootId: String = "/"
        var listings: [String: [CloudEntry]] = [:]
        var renamed: [(String, String)] = []

        func list(folderId: String) async throws -> [CloudEntry] { listings[folderId] ?? [] }
        func rename(fileId: String, newName: String) async throws -> String {
            renamed.append((fileId, newName))
            return DrivePaths.join(parent: DrivePaths.parentOf(fileId), name: newName)
        }
        func mkdir(parentId: String, name: String) async throws -> String { DrivePaths.join(parent: parentId, name: name) }
        func move(fileId: String, destParentId: String) async throws -> String { fileId }
        func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt { .created(fileId: DrivePaths.join(parent: parentId, name: name)) }
        func trash(fileId: String) async throws -> String { fileId }
    }

    @MainActor
    func testRetryStartKeepsIndependentRunAndClosesOnlyItsPausedLineage() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning else { throw XCTSkip("另一执行测试仍在运行") }
        let store = PlanAndTaskStore.shared
        for retryFromAncestor in [false, true] {
        let planId = "retry-lineage-\(UUID().uuidString)"
        let action = PlanAction(id: "retry-action", op: "rename", groupId: "group", fileId: "/source/old.mkv", parentId: "/source",
            oldName: "old.mkv", newName: "new.mkv", destParentId: nil, destRef: nil, kind: "file", mediaKind: "movie", tmdbId: 1,
            season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        let plan = ScrapePlan(id: planId, accountId: "acc-exec", provider: "webdav", createdAt: Date(), roots: [], groups: [], actions: [action], flags: [])
        var parent = historyRun("parent-\(UUID().uuidString)", date: 1, account: plan.accountId, plan: planId, status: retryFromAncestor ? "failed" : "paused")
        parent.executionSnapshot = plan.executionSnapshot(actionIds: [action.id])
        store.savePlan(plan); store.saveTask(parent)
        var pausedDescendant: TaskRun?
        if retryFromAncestor {
            var descendant = historyRun("descendant-\(UUID().uuidString)", date: 2, parent: parent.id, root: parent.id,
                account: plan.accountId, plan: planId, status: "paused")
            descendant.executionSnapshot = parent.executionSnapshot
            pausedDescendant = descendant; store.saveTask(descendant)
        }
        var unrelated = historyRun("independent-\(UUID().uuidString)", date: 3, account: plan.accountId, plan: planId, status: "paused")
        unrelated.executionSnapshot = plan.executionSnapshot(actionIds: [action.id])
        store.saveTask(unrelated)
        defer {
            for item in TaskQueue.shared.items where item.planId == planId { TaskQueue.shared.remove(id: item.id) }
            for run in store.tasks where run.planId == planId { store.deleteTask(id: run.id, allowPaused: true) }
            store.deletePlan(id: planId)
        }
        guard engine.start(plan: plan, drive: MockExecDrive(), actionIds: [action.id], skipDelaysForTest: true, retryOfRunId: parent.id) else {
            XCTFail("有效重试应能创建独立尝试"); return
        }
        let child = engine.currentRun
        XCTAssertNotEqual(child?.id, parent.id)
        XCTAssertEqual(child?.retryOfRunId, parent.id)
        XCTAssertEqual(child?.retryRootRunId, parent.id)
        XCTAssertEqual(store.tasks.first { $0.id == parent.id }?.status, retryFromAncestor ? "failed" : "stopped")
        if let descendant = pausedDescendant { XCTAssertEqual(store.tasks.first { $0.id == descendant.id }?.status, "stopped") }
        XCTAssertEqual(store.tasks.first { $0.id == unrelated.id }?.status, "paused")
        XCTAssertEqual(store.tasks.first { $0.id == parent.id }?.executionSnapshot?.actions.map(\.id), [action.id])
        XCTAssertEqual(TaskRunHistory.representatives(in: store.tasks.filter { $0.planId == planId }).map(\.id), child.map { [$0.id, unrelated.id] } ?? [])
        XCTAssertFalse(engine.enqueueOrStart(plan: plan, drive: MockExecDrive(), actionIds: [action.id], retryOfRunId: parent.id), "运行中的同链不能给自己排重试")
        XCTAssertTrue(engine.enqueueOrStart(plan: plan, drive: MockExecDrive(), actionIds: [action.id], retryOfRunId: unrelated.id))
        XCTAssertFalse(engine.enqueueOrStart(plan: plan, drive: MockExecDrive(), actionIds: [action.id], retryOfRunId: unrelated.id), "同一链只能排一个重试")
        XCTAssertTrue(engine.lastStartError?.contains("已有排队") == true)
        for item in TaskQueue.shared.items where item.planId == planId { TaskQueue.shared.remove(id: item.id) }
        await engine.stopAndWait()
        XCTAssertEqual(store.tasks.filter { $0.planId == planId }.count, retryFromAncestor ? 4 : 3)
        }
    }

    @MainActor
    func testExecutionSnapshotIsDurableBeforePublishingAndRollsBackOnDiskFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let config = ArtworkRenderConfig(imageQuality: .original, nfoFields: NfoFieldSelection())
        let artwork = PlanAction(id: "artwork-a", op: "artwork", groupId: "", fileId: nil, parentId: "/movie",
            oldName: "", newName: "movie.nfo", destParentId: "/movie", destRef: nil, kind: "movie_nfo",
            mediaKind: "movie", tmdbId: 1, season: nil, episode: nil, artworkUrl: nil, selected: true,
            done: false, error: nil, note: nil, artworkRenderConfig: config)
        let plan = ScrapePlan(id: "durable-plan", accountId: "acct", provider: "webdav", createdAt: Date(),
            roots: [], groups: [], actions: [artwork], flags: [])
        store.savePlan(plan)
        var run = historyRun("durable-run", date: 1, account: plan.accountId, plan: plan.id, status: "running")
        run.executionSnapshot = plan.executionSnapshot(actionIds: [artwork.id])
        run.queuedItemId = "queued"
        _ = try store.registerExecution(run, plan: plan, requested: ["artwork-a"])

        let reloaded = PlanAndTaskStore(storageURL: dir)
        XCTAssertEqual(reloaded.tasks.first?.queuedItemId, "queued")
        XCTAssertEqual(reloaded.tasks.first?.status, "paused", "重启后遗留的 running 必须可核实、可续跑")
        XCTAssertEqual(reloaded.tasks.first?.executionSnapshot?.id, plan.id)
        XCTAssertEqual(reloaded.tasks.first?.executionSnapshot?.actions.first?.artworkRenderConfig, config)
        XCTAssertEqual(reloaded.plans.first?.submittedActionIds, ["artwork-a"])

        let plansFile = dir.appendingPathComponent("plans.json")
        try FileManager.default.removeItem(at: plansFile)
        try FileManager.default.createDirectory(at: plansFile, withIntermediateDirectories: false)
        try Data("blocked".utf8).write(to: plansFile.appendingPathComponent("marker"))
        let second = historyRun("uncommitted-run", date: 2, account: plan.accountId, plan: plan.id, status: "running")
        XCTAssertThrowsError(try store.registerExecution(second, plan: plan, requested: ["artwork-b"]))
        let afterFailure = PlanAndTaskStore(storageURL: dir)
        XCTAssertEqual(afterFailure.tasks.map(\.id), [run.id])
        XCTAssertEqual(store.plans.first?.submittedActionIds, ["artwork-a"])
    }

    @MainActor
    func testLegacyAndChangedQueueEntriesStayQueuedWithoutWriting() throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning else { throw XCTSkip("另一执行测试仍在运行") }
        let drive = MockExecDrive()
        let store = PlanAndTaskStore.shared
        let action = PlanAction(id: "action", op: "rename", groupId: "", fileId: "/old.mkv", parentId: "/",
            oldName: "old.mkv", newName: "first.mkv", destParentId: nil, destRef: nil, kind: "file",
            mediaKind: nil, tmdbId: nil, season: nil, episode: nil, artworkUrl: nil, selected: true,
            done: false, error: nil, note: nil)
        var plan = ScrapePlan(id: UUID().uuidString, accountId: drive.accountId, provider: drive.kind.rawValue,
            createdAt: Date(), roots: [], groups: [], actions: [action], flags: [])
        let snapshot = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: NfoFieldSelection())
        plan.policySnapshot = snapshot
        store.savePlan(plan)
        let queue = TaskQueue.shared
        defer {
            for item in queue.items where item.planId == plan.id { queue.remove(id: item.id) }
            store.deletePlan(id: plan.id)
        }

        let legacy = queue.enqueue(plan: plan)
        XCTAssertFalse(engine.startQueued(legacy, plan: plan, drive: drive))
        XCTAssertNil(legacy.approval)
        XCTAssertTrue(queue.items.contains { $0.id == legacy.id })

        let ids = [action.id]
        let digest = try ExecutionEngine.queueScopeDigest(plan: plan, requestedIds: ids, writeIds: ids,
            scopeIds: Set(ids), driveBinding: drive.approvalBinding)
        let approval = QueuedExecutionApproval(scopeDigest: digest, policySnapshot: snapshot)
        try queue.enqueueApproved(plan: plan, actionIds: ids, approval: approval, retryOfRunId: nil, retryRootRunId: nil)
        let queued = try XCTUnwrap(queue.items.first { $0.planId == plan.id && $0.approval != nil })
        plan.actions[0].newName = "second.mkv"
        store.savePlan(plan)
        XCTAssertFalse(engine.startQueued(queued, plan: plan, drive: drive))
        XCTAssertTrue(queue.items.contains { $0.id == queued.id })
        XCTAssertFalse(store.tasks.contains { $0.planId == plan.id })
    }

    @MainActor
    func testRetryBlockedBeforeCreatingAttemptOrClosingPausedHistory() throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning else { throw XCTSkip("另一执行测试仍在运行") }
        let store = PlanAndTaskStore.shared
        let planId = "blocked-retry-\(UUID().uuidString)"
        let action = PlanAction(id: "retry-action", op: "rename", groupId: "group", fileId: "/old.mkv", parentId: "/",
            oldName: "old.mkv", newName: "new.mkv", destParentId: nil, destRef: nil, kind: "file", mediaKind: "movie", tmdbId: 1,
            season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        let plan = ScrapePlan(id: planId, accountId: "acc-exec", provider: "webdav", createdAt: Date(), roots: [], groups: [], actions: [action], flags: [])
        let parent = historyRun("paused-\(UUID().uuidString)", date: 1, account: plan.accountId, plan: planId, status: "paused")
        store.savePlan(plan); store.saveTask(parent)
        let otherTask = "uncertain-\(UUID().uuidString)"
        let row = try ReversibleWalStore.shared.prepare(taskId: otherTask, accountId: plan.accountId, actionId: "unknown", operation: "rename", before: nil, after: nil)
        try ReversibleWalStore.shared.change(row, state: "uncertain")
        defer {
            ReversibleWalStore.shared.clear(taskId: otherTask)
            store.deleteTask(id: parent.id, allowPaused: true); store.deletePlan(id: planId)
        }
        let beforeTasks = Set(store.tasks.map(\.id))
        XCTAssertFalse(engine.start(plan: plan, drive: MockExecDrive(), actionIds: [action.id], retryOfRunId: parent.id))
        XCTAssertEqual(Set(store.tasks.map(\.id)), beforeTasks)
        XCTAssertEqual(store.tasks.first { $0.id == parent.id }?.status, "paused")
        XCTAssertNil(store.plans.first { $0.id == planId }?.submittedActionIds)
        XCTAssertTrue(engine.lastStartError?.contains("待核实") == true)
        ReversibleWalStore.shared.clear(taskId: otherTask)
        let queued = TaskQueue.shared.enqueue(plan: plan, actionIds: [action.id], retryOfRunId: parent.id, retryRootRunId: parent.id)
        defer { TaskQueue.shared.remove(id: queued.id) }
        XCTAssertFalse(engine.enqueueOrStart(plan: plan, drive: MockExecDrive(), actionIds: [action.id], retryOfRunId: parent.id), "空闲时也不能绕过已存在的同链队列")
        XCTAssertTrue(engine.lastStartError?.contains("已有排队") == true)
        XCTAssertTrue(TaskQueue.shared.items.contains { $0.id == queued.id })
        XCTAssertEqual(Set(store.tasks.map(\.id)), beforeTasks)
    }

    private actor RecoveryGate {
        private var open = false
        private var entered = false
        private var waiter: CheckedContinuation<Void, Never>?
        var isEntered: Bool { entered }
        func wait() async {
            guard !open else { return }
            entered = true
            await withCheckedContinuation { waiter = $0 }
        }
        func release() {
            open = true
            waiter?.resume(); waiter = nil
        }
    }

    private class RecoveryDrive: CloudDrive, @unchecked Sendable {
        enum RenameFault { case rejectOnce, landThenTimeout, alwaysReject, ambiguousDestination, unauthorized }
        struct Node {
            var id: String
            var parent: String
            var name: String
            var directory: Bool = false
            var size: Int64 = 100
            var etag: String { "\"etag-\(id)\"" }
        }
        let kind: ProviderKind = .guangya
        let accountId = "recovery-\(UUID().uuidString)"
        let rootId = "0"
        private let lock = NSLock()
        private var nodes: [String: Node] = [:]
        private let faults: [String: RenameFault]
        private let partialBatch: Bool
        private let directoryRenameTimeout: Bool
        private let verificationGate: RecoveryGate?
        private let blockVerificationRead: Int
        private let heldRenameFile: String?
        private let renameGate: RecoveryGate?
        private let pendingBatch: Bool
        private var renameCalls: [String: Int] = [:]
        private var moveCalls: [String: Int] = [:]
        private var batchCalls = 0
        private var faultHasOccurred = false
        private var readsAfterFault = 0

        init(count: Int, faults: [String: RenameFault] = [:], partialBatch: Bool = false, directoryRenameTimeout: Bool = false,
             verificationGate: RecoveryGate? = nil, blockVerificationRead: Int = 1,
             heldRenameFile: String? = nil, renameGate: RecoveryGate? = nil, pendingBatch: Bool = false) {
            self.faults = faults; self.partialBatch = partialBatch; self.directoryRenameTimeout = directoryRenameTimeout
            self.verificationGate = verificationGate; self.blockVerificationRead = blockVerificationRead
            self.heldRenameFile = heldRenameFile; self.renameGate = renameGate; self.pendingBatch = pendingBatch
            for index in 1...count {
                let id = "file-\(index)"
                nodes[id] = Node(id: id, parent: "source", name: "old-\(index).mkv")
            }
        }
        func renameCount(_ id: String) -> Int { lock.withLock { renameCalls[id] ?? 0 } }
        func moveCount(_ id: String) -> Int { lock.withLock { moveCalls[id] ?? 0 } }
        var batchCount: Int { lock.withLock { batchCalls } }
        var directoryIds: [String] { lock.withLock { nodes.values.filter(\.directory).map(\.id) } }
        var verificationReads: Int { lock.withLock { readsAfterFault } }
        func node(_ id: String) -> Node? { lock.withLock { nodes[id] } }

        // Model a remote effect becoming visible after the response was lost, without counting a new write.
        func revealLandedRename(_ id: String, name: String) {
            lock.withLock {
                nodes.removeValue(forKey: "foreign-" + id)
                if var node = nodes[id] { node.name = name; nodes[id] = node }
            }
        }

        func list(folderId: String) async throws -> [CloudEntry] {
            let shouldHold = lock.withLock {
                guard faultHasOccurred else { return false }
                readsAfterFault += 1
                return readsAfterFault == blockVerificationRead
            }
            if shouldHold, let verificationGate { await verificationGate.wait() }
            return lock.withLock {
                nodes.values.filter { $0.parent == folderId }.sorted { $0.id < $1.id }.map {
                    CloudEntry(fileId: $0.id, fileName: $0.name, isDir: $0.directory, size: $0.size,
                               parentFileId: $0.parent, etag: $0.etag)
                }
            }
        }
        func rename(fileId: String, newName: String) async throws -> String {
            if fileId == heldRenameFile, let renameGate { await renameGate.wait() }
            return try lock.withLock {
                guard var node = nodes[fileId] else { throw DriveError.invalidInput("missing test source") }
                renameCalls[fileId, default: 0] += 1
                let attempt = renameCalls[fileId] ?? 0
                if directoryRenameTimeout && node.directory && attempt == 1 {
                    node.name = newName; nodes[fileId] = node; faultHasOccurred = true
                    throw DriveError.network("response lost after finalizing a private directory")
                }
                if let fault = faults[fileId] {
                    switch fault {
                    case .rejectOnce:
                        if attempt == 1 {
                            faultHasOccurred = true
                            throw DriveError.api(code: 127, message: "操作过于频繁，请稍后重试")
                        }
                    case .unauthorized:
                        throw DriveError.unauthorized("test authentication rejection")
                    case .alwaysReject:
                        faultHasOccurred = true
                        throw DriveError.api(code: 127, message: "操作过于频繁，请稍后重试")
                    case .landThenTimeout where attempt == 1:
                        node.name = newName; nodes[fileId] = node; faultHasOccurred = true
                        throw DriveError.network("response lost after rename")
                    case .ambiguousDestination where attempt == 1:
                        let foreign = "foreign-\(fileId)"
                        nodes[foreign] = Node(id: foreign, parent: node.parent, name: newName)
                        faultHasOccurred = true
                        throw DriveError.network("uncertain rename with conflicting destination")
                    default: break
                    }
                }
                node.name = newName; nodes[fileId] = node
                return fileId
            }
        }
        func move(fileId: String, destParentId: String) async throws -> String {
            try lock.withLock {
                guard var node = nodes[fileId] else { throw DriveError.invalidInput("missing test move source") }
                node.parent = destParentId; nodes[fileId] = node
                moveCalls[fileId, default: 0] += 1
                return fileId
            }
        }
        func moveBatch(fileIds: [String], destParentId: String) async throws -> [String: String] {
            try lock.withLock {
                batchCalls += 1
                if pendingBatch {
                    faultHasOccurred = true
                    throw GuangyaPendingOperationError(DriveError.network("background move accepted; status response lost"))
                }
                var output: [String: String] = [:]
                for (index, id) in fileIds.enumerated() {
                    if partialBatch && batchCalls == 1 && index == 1 {
                        faultHasOccurred = true
                        throw DriveError.network("batch response lost after the first item")
                    }
                    guard var node = nodes[id] else { throw DriveError.invalidInput("missing batch source") }
                    node.parent = destParentId; nodes[id] = node
                    moveCalls[id, default: 0] += 1; output[id] = id
                }
                return output
            }
        }
        func mkdir(parentId: String, name: String) async throws -> String {
            lock.withLock {
                let id = "directory-\(UUID().uuidString)"
                nodes[id] = Node(id: id, parent: parentId, name: name, directory: true, size: 0)
                return id
            }
        }
        func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt {
            lock.withLock {
                let id = "upload-\(UUID().uuidString)"
                nodes[id] = Node(id: id, parent: parentId, name: name, size: Int64(data.count))
                return .created(fileId: id)
            }
        }
        func pendingOperationState(taskId: String, operation: String) async throws -> PendingOperationState { .processing }
        func parentIdOf(fileId: String) async throws -> String? { lock.withLock { nodes[fileId]?.parent } }
    }

    private final class AcceptedMoveDrive: RecoveryDrive, BackgroundMoveReporting, @unchecked Sendable {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var checks = 0
        var jobState = PendingOperationState.processing

        func moveBatch(fileIds: [String], destParentId: String,
                       onAccepted: @Sendable (String, [String]) throws -> Void) async throws -> [String: String] {
            try onAccepted("job", fileIds)
            // 模拟刚收到任务号，还未得到轮询结果就强退。直接从磁盘读取，不使用事务的内存副本。
            let rows = ReversibleWalStore(storageURL: url).uncertainRecords()
            XCTAssertEqual(Set(rows.compactMap { $0.before?.id }), Set(fileIds))
            XCTAssertTrue(rows.allSatisfy {
                $0.state == "prepared" && $0.backgroundTaskId == "job" && $0.backgroundOperation == "move" && $0.mayStillComplete == true
            })
            throw GuangyaPendingOperationError(DriveError.network("poll interrupted"), taskId: "job", operation: "move")
        }

        override func pendingOperationState(taskId: String, operation: String) async throws -> PendingOperationState {
            XCTAssertEqual(taskId, "job")
            XCTAssertEqual(operation, "move")
            checks += 1
            return jobState
        }
    }

    func testGuangyaAcceptedMoveIsDurableBeforePollingAndRequiresTerminalProof() async throws {
        for count in [1, 3] {
            let drive = AcceptedMoveDrive(count: count)
            defer { try? FileManager.default.removeItem(at: drive.url) }
            let tx = ReversibleTransaction(taskId: UUID().uuidString, drive: PacedDrive(delegate: drive), wal: ReversibleWalStore(storageURL: drive.url))
            let items = (1...count).map { BatchMoveItem(action: "move-\($0)", id: "file-\($0)", parent: "source") }
            do {
                _ = try await tx.moveBatch(items: items, dest: "dest")
                XCTFail("Expected interrupted polling")
            } catch is GuangyaPendingOperationError {}
            let wal = ReversibleWalStore(storageURL: drive.url)
            let pending = await JournalReconciler.reconcileReversibleWal(taskId: tx.taskId, drive: drive, wal: wal)
            XCTAssertEqual(pending.stillUncertain, count)
            XCTAssertEqual(drive.checks, 1)
            drive.jobState = .succeeded
            let stale = await JournalReconciler.reconcileReversibleWal(taskId: tx.taskId, drive: drive, wal: wal)
            XCTAssertEqual(stale.stillUncertain, count)
            drive.jobState = .failed
            let failed = await JournalReconciler.reconcileReversibleWal(taskId: tx.taskId, drive: drive, wal: wal)
            XCTAssertEqual(failed.confirmedNotApplied, count)
            XCTAssertEqual(drive.checks, 3)
            XCTAssertFalse(wal.hasUncertain(taskId: tx.taskId))
            XCTAssertEqual(drive.moveCount("file-1"), 0)
        }
    }

    private func recoveryPlan(drive: RecoveryDrive, count: Int, operation: String = "rename") -> ScrapePlan {
        let actions = (1...count).map { index in
            PlanAction(id: "action-\(index)", op: operation, groupId: "group", fileId: "file-\(index)", parentId: "source",
                oldName: "old-\(index).mkv", newName: operation == "move" ? "old-\(index).mkv" : "new-\(index).mkv",
                destParentId: operation == "move" ? "destination" : nil, destRef: nil, kind: "file", mediaKind: "movie", tmdbId: 1,
                season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        }
        return ScrapePlan(id: "recovery-plan-\(UUID().uuidString)", accountId: drive.accountId, provider: drive.kind.rawValue,
                          createdAt: Date(), roots: [], groups: [], actions: actions, flags: [])
    }

    @MainActor
    private func finishRecoveryRun(_ runId: String) async throws -> TaskRun {
        let engine = ExecutionEngine.shared
        for _ in 0..<1_000 {
            if !engine.isRunning {
                return try XCTUnwrap(PlanAndTaskStore.shared.tasks.first { $0.id == runId })
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("automatic recovery must finish or persist a pause within the bounded test wait")
        await engine.stopAndWait()
        return try XCTUnwrap(PlanAndTaskStore.shared.tasks.first { $0.id == runId })
    }

    @MainActor
    private func waitForRecoveryState(_ predicate: @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<1_000 {
            if await predicate() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    @MainActor
    private func cleanRecoveryPlan(_ plan: ScrapePlan) {
        let store = PlanAndTaskStore.shared
        for run in store.tasks where run.planId == plan.id {
            for row in OperationJournal.shared.rows(forRunId: run.id)
                where row.status == .prepared || row.status == .uncertain || row.status == .undoPrepared {
                OperationJournal.shared.markSkipped(rowId: row.id, error: "test fixture cleanup")
            }
            ReversibleWalStore.shared.clear(taskId: run.id)
            store.deleteTask(id: run.id, allowPaused: true)
        }
        for queued in TaskQueue.shared.items where queued.planId == plan.id { TaskQueue.shared.remove(id: queued.id) }
        store.deletePlan(id: plan.id)
        ExecutionEngine.shared.resume()
    }

    private func executionSessionPlan(drive: RecoveryDrive, count: Int, sharedDirectory: Bool = false) -> ScrapePlan {
        var plan = recoveryPlan(drive: drive, count: count)
        plan.reviewDisposition = "pending"
        plan.actions = (1...count).map { i in
            PlanAction(id: "work-\(i)", op: sharedDirectory ? "move" : "rename", groupId: "group-\(i)",
                fileId: "file-\(i)", parentId: "source", oldName: "old-\(i).mkv",
                newName: sharedDirectory ? "old-\(i).mkv" : "new-\(i).mkv", destParentId: nil,
                destRef: sharedDirectory ? "category" : nil, kind: "file", mediaKind: "movie", tmdbId: i,
                season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        }
        plan.groups = plan.actions.map { action in
            PlanGroup(id: action.groupId, kind: "movie", tmdbId: action.tmdbId, title: action.oldName, year: "2025",
                posterPath: nil, folderId: nil, folderName: "Source", folderNewName: nil, rating: nil,
                confidence: nil, note: nil, warn: nil, actionIds: [action.id])
        }
        if sharedDirectory {
            plan.actions.insert(PlanAction(id: "category", op: "mkdir", groupId: "", fileId: nil, parentId: "source",
                oldName: "", newName: "Movies", destParentId: "source", destRef: nil,
                kind: "folder", mediaKind: nil, tmdbId: nil, season: nil, episode: nil, artworkUrl: nil,
                selected: false, done: false, error: nil, note: nil), at: 0)
        }
        return plan
    }

    private func scanDraft(_ drive: RecoveryDrive, files: [Int]) -> ScrapePlan {
        var draft = executionSessionPlan(drive: drive, count: files.max()!)
        draft.groups = draft.groups.filter { files.contains($0.tmdbId!) }
        draft.actions = draft.actions.filter { files.contains($0.tmdbId!) }
        return draft
    }

    @MainActor
    func testMultipleScansSubmitTogetherAppendDuringRunAndStartNewRoundAfterDrain() async throws {
        let engine = ExecutionEngine.shared, store = PlanAndTaskStore.shared
        let gate = RecoveryGate()
        let drive = RecoveryDrive(count: 4, heldRenameFile: "file-1", renameGate: gate)
        var a = scanDraft(drive, files: [1, 3]), b = scanDraft(drive, files: [2, 4])
        a.actions[1].selected = false
        b.actions[1].selected = false
        let key = PreviewWorkspaceScope.accountKey(provider: a.provider, accountID: a.accountId)
        let previous = engine.driveResolver
        engine.driveResolver = { $0 == drive.accountId ? drive : nil }
        defer {
            Task { await gate.release() }
            cleanRecoveryPlan(a); cleanRecoveryPlan(b)
            engine.driveResolver = previous
        }
        try store.commitScan(b, replacing: [])
        try store.commitScan(a, replacing: [])
        XCTAssertFalse(store.tasks.contains { $0.accountId == drive.accountId })
        XCTAssertNil(engine.activeSessionId)
        let initial = store.pendingDrafts(accountKey: key)
        XCTAssertEqual(PreviewWorkspaceScope.Results(initial).selected.count, 2)
        XCTAssertTrue(engine.submitSelection(from: initial, drive: drive), engine.lastStartError ?? "")
        let first = try XCTUnwrap(engine.activeSessionId)
        let entered = await waitForRecoveryState { await gate.isEntered }
        XCTAssertTrue(entered)
        XCTAssertNotNil(ScanPlanUpdater.scanBlockReason(accountId: drive.accountId))
        XCTAssertFalse(engine.submitSelection(from: initial, drive: drive))
        XCTAssertEqual(TaskQueue.shared.items.filter { $0.executionSessionId == first }.count, 1)
        let remainder = store.pendingDrafts(accountKey: key)
        XCTAssertEqual(Set(remainder.flatMap { $0.groups.map(\.id) }), ["group-3", "group-4"])
        let next = try XCTUnwrap(remainder.first { $0.id == a.id })
        try store.saveEditedPlan(PlanSelection.set(plan: next, ids: ["work-3"], on: true), original: next)
        XCTAssertTrue(engine.submitSelection(from: store.pendingDrafts(accountKey: key), drive: drive))
        XCTAssertEqual(TaskQueue.shared.items.filter { $0.executionSessionId == first }.count, 2)
        await gate.release()
        let drained = await waitForRecoveryState { !engine.isRunning && engine.activeSessionId == nil }
        XCTAssertTrue(drained, engine.blockingQueueMessage ?? "")
        XCTAssertNil(ScanPlanUpdater.scanBlockReason(accountId: drive.accountId))
        let runs = store.tasks.filter { $0.executionSessionId == first }
        XCTAssertEqual(runs.count, 3)
        XCTAssertEqual(TaskRunHistory.sessionRepresentatives(in: runs).count, 1)
        XCTAssertTrue(runs.allSatisfy(\.isSuccessful))
        for i in 1...3 { XCTAssertEqual(drive.renameCount("file-\(i)"), 1) }
        XCTAssertEqual(drive.renameCount("file-4"), 0)
        let last = try XCTUnwrap(store.pendingDrafts(accountKey: key).first)
        try store.saveEditedPlan(PlanSelection.set(plan: last, ids: ["work-4"], on: true), original: last)
        XCTAssertTrue(engine.submitSelection(from: store.pendingDrafts(accountKey: key), drive: drive))
        let second = try XCTUnwrap(engine.activeSessionId)
        XCTAssertNotEqual(first, second)
        let finished = await waitForRecoveryState { !engine.isRunning && engine.activeSessionId == nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(drive.renameCount("file-4"), 1)
        XCTAssertEqual(TaskRunHistory.sessionRepresentatives(in: store.tasks.filter { $0.accountId == drive.accountId }).count, 2)
        XCTAssertTrue(store.pendingDrafts(accountKey: key).isEmpty)
        engine.dismissSessionResult(id: second)
    }

    @MainActor
    func testMultiSourceSubmissionRejectsStaleOrOverlappingDraftBeforeStartingAnyWork() throws {
        let engine = ExecutionEngine.shared, store = PlanAndTaskStore.shared
        let drive = RecoveryDrive(count: 2)
        let a = scanDraft(drive, files: [1]), b = scanDraft(drive, files: [2]), overlap = scanDraft(drive, files: [1])
        for draft in [a, b, overlap] { store.savePlan(draft) }
        defer { cleanRecoveryPlan(a); cleanRecoveryPlan(b); cleanRecoveryPlan(overlap) }
        let first = try XCTUnwrap(store.pendingPlan(id: a.id))
        let stale = try XCTUnwrap(store.pendingPlan(id: b.id))
        var changed = b
        changed.actions[0].newName = "different.mkv"
        store.savePlan(changed)
        XCTAssertFalse(engine.submitSelection(from: [first, stale], drive: drive))
        XCTAssertFalse(engine.submitSelection(from: [first, try XCTUnwrap(store.pendingPlan(id: overlap.id))], drive: drive))
        XCTAssertFalse(store.tasks.contains { $0.accountId == drive.accountId })
        XCTAssertFalse(TaskQueue.shared.items.contains { $0.accountId == drive.accountId })
        XCTAssertEqual(drive.renameCount("file-1"), 0)
    }

    @MainActor
    func testExecutionSessionAppendsScopedPreviewAndRunsIndependentAccounts() async throws {
        let engine = ExecutionEngine.shared, store = PlanAndTaskStore.shared
        let gate = RecoveryGate(), otherGate = RecoveryGate()
        let a = RecoveryDrive(count: 3, heldRenameFile: "file-1", renameGate: gate)
        let b = RecoveryDrive(count: 1, heldRenameFile: "file-1", renameGate: otherGate)
        let plan = executionSessionPlan(drive: a, count: 3)
        let other = executionSessionPlan(drive: b, count: 1)
        let previousResolver = engine.driveResolver
        engine.driveResolver = { id in id == a.accountId ? a : (id == b.accountId ? b : nil) }
        store.savePlan(plan); store.savePlan(other)
        defer {
            Task { await gate.release(); await otherGate.release() }
            cleanRecoveryPlan(plan); cleanRecoveryPlan(other)
            engine.driveResolver = previousResolver
        }
        XCTAssertTrue(engine.enqueueOrStart(plan: try XCTUnwrap(store.pendingPlan(id: plan.id)), drive: a, actionIds: ["work-1"]))
        let first = engine.activeSessionId
        XCTAssertNotNil(first)
        var preview = try XCTUnwrap(store.pendingPlan(id: plan.id))
        XCTAssertEqual(preview.groups.map(\.id), ["group-2", "group-3"])
        XCTAssertTrue(engine.enqueueOrStart(plan: preview, drive: a, actionIds: ["work-2"]))
        XCTAssertFalse(engine.enqueueOrStart(plan: preview, drive: a, actionIds: ["work-2"]), "stale submission cannot duplicate a reservation")
        preview = try XCTUnwrap(store.pendingPlan(id: plan.id))
        XCTAssertEqual(preview.groups.map(\.id), ["group-3"])
        let queue = try XCTUnwrap(TaskQueue.shared.items.first { $0.planId == plan.id })
        XCTAssertEqual(queue.executionSessionId, first)
        XCTAssertEqual(queue.actionIds, ["work-2"])
        XCTAssertTrue(engine.enqueueOrStart(plan: try XCTUnwrap(store.pendingPlan(id: other.id)), drive: b, actionIds: ["work-1"]))
        XCTAssertEqual(Set(engine.currentRuns.map(\.accountId)), [a.accountId, b.accountId])
        let trulyParallel = await waitForRecoveryState {
            let aReady = await gate.isEntered, bReady = await otherGate.isEntered
            return aReady && bReady
        }
        XCTAssertTrue(trulyParallel, "both accounts reach their respective requests before either gate opens")
        var revised = preview
        revised.actions[try XCTUnwrap(revised.actions.firstIndex { $0.id == "work-3" })].newName = "edited.mkv"
        try store.saveEditedPlan(revised, original: preview)
        await gate.release(); await otherGate.release()
        let firstFinished = await waitForRecoveryState { !engine.isRunning && engine.activeSessionId == nil }
        XCTAssertTrue(firstFinished, engine.blockingQueueMessage ?? "")
        let runGroup = store.tasks.filter { $0.executionSessionId == first && ($0.planId == plan.id || $0.planId == other.id) }
        XCTAssertEqual(runGroup.count, 3)
        XCTAssertEqual(TaskRunHistory.sessionRepresentatives(in: runGroup).count, 1)
        XCTAssertTrue(runGroup.allSatisfy(\.isSuccessful))
        XCTAssertEqual(a.renameCount("file-1"), 1); XCTAssertEqual(a.renameCount("file-2"), 1)
        XCTAssertEqual(a.renameCount("file-3"), 0); XCTAssertEqual(b.renameCount("file-1"), 1)
        XCTAssertEqual(engine.resultSessionId, first)
        let next = try XCTUnwrap(store.pendingPlan(id: plan.id))
        XCTAssertEqual(next.actions.first(where: { $0.id == "work-3" })?.newName, "edited.mkv")
        XCTAssertTrue(engine.enqueueOrStart(plan: next, drive: a, actionIds: ["work-3"]))
        let second = engine.activeSessionId
        XCTAssertNotEqual(second, first)
        if let first { engine.dismissSessionResult(id: first) }
        let secondFinished = await waitForRecoveryState { !engine.isRunning && engine.activeSessionId == nil }
        XCTAssertTrue(secondFinished)
        XCTAssertEqual(engine.resultSessionId, second, "old UI dismissal must not clear a new result")
        XCTAssertEqual(a.node("file-3")?.name, "edited.mkv")
        if let second { engine.dismissSessionResult(id: second) }
    }

    @MainActor
    func testQueuedSiblingReusesVerifiedSharedDirectoryWithoutRepeatingMkdir() async throws {
        let engine = ExecutionEngine.shared, store = PlanAndTaskStore.shared
        let drive = RecoveryDrive(count: 2)
        let plan = executionSessionPlan(drive: drive, count: 2, sharedDirectory: true)
        let previousResolver = engine.driveResolver
        engine.driveResolver = { $0 == drive.accountId ? drive : nil }
        store.savePlan(plan)
        defer { cleanRecoveryPlan(plan); engine.driveResolver = previousResolver }
        XCTAssertTrue(engine.enqueueOrStart(plan: try XCTUnwrap(store.pendingPlan(id: plan.id)), drive: drive, actionIds: ["work-1"]))
        let session = engine.activeSessionId
        // Sync admission reserves the second work while the first worker still owns the directory creation.
        XCTAssertTrue(engine.enqueueOrStart(plan: try XCTUnwrap(store.pendingPlan(id: plan.id)), drive: drive, actionIds: ["work-2"]))
        let finished = await waitForRecoveryState { !engine.isRunning && engine.activeSessionId == nil }
        XCTAssertTrue(finished, engine.blockingQueueMessage ?? "")
        XCTAssertEqual(drive.directoryIds.count, 1)
        XCTAssertEqual(drive.node("file-1")?.parent, drive.directoryIds.first)
        XCTAssertEqual(drive.node("file-2")?.parent, drive.directoryIds.first)
        XCTAssertEqual(drive.moveCount("file-1"), 1); XCTAssertEqual(drive.moveCount("file-2"), 1)
        let runs = store.tasks.filter { $0.planId == plan.id }
        XCTAssertEqual(runs.count, 2)
        XCTAssertTrue(runs.allSatisfy { $0.isSuccessful && $0.executionSessionId == session })
        if let session { engine.dismissSessionResult(id: session) }
    }

    @MainActor
    func testCancelSessionKeepsIssuedWriteAndReturnsOnlyUnstartedWorkToPreview() async throws {
        let engine = ExecutionEngine.shared, store = PlanAndTaskStore.shared
        let gate = RecoveryGate()
        let drive = RecoveryDrive(count: 2, heldRenameFile: "file-1", renameGate: gate)
        let plan = executionSessionPlan(drive: drive, count: 2)
        store.savePlan(plan)
        defer { Task { await gate.release() }; cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.enqueueOrStart(plan: try XCTUnwrap(store.pendingPlan(id: plan.id)), drive: drive, actionIds: ["work-1"]))
        let session = try XCTUnwrap(engine.activeSessionId)
        XCTAssertTrue(engine.enqueueOrStart(plan: try XCTUnwrap(store.pendingPlan(id: plan.id)), drive: drive, actionIds: ["work-2"]))
        let entered = await waitForRecoveryState { await gate.isEntered }
        XCTAssertTrue(entered)
        let cancelling = Task { await engine.cancelSession(id: session) }
        let releasedQueue = await waitForRecoveryState { !TaskQueue.shared.items.contains { $0.planId == plan.id } }
        XCTAssertTrue(releasedQueue)
        await gate.release()
        let didCancel = await cancelling.value
        XCTAssertTrue(didCancel)
        XCTAssertEqual(drive.renameCount("file-1"), 1); XCTAssertEqual(drive.renameCount("file-2"), 0)
        XCTAssertEqual(store.pendingPlan(id: plan.id)?.groups.map(\.id), ["group-2"])
        XCTAssertEqual(store.tasks.first { $0.planId == plan.id }?.status, "stopped")
        XCTAssertNil(engine.activeSessionId)
        engine.dismissSessionResult(id: session)
    }

    @MainActor
    func testPausedRollbackDrainsIssuedRenameAndReturnsQueuedWorkBeforeUndo() async throws {
        let engine = ExecutionEngine.shared, store = PlanAndTaskStore.shared
        let gate = RecoveryGate()
        let drive = RecoveryDrive(count: 3, heldRenameFile: "file-2", renameGate: gate)
        let plan = executionSessionPlan(drive: drive, count: 3)
        let previous = engine.driveResolver
        engine.driveResolver = { $0 == drive.accountId ? drive : nil }
        store.savePlan(plan)
        defer {
            Task { await gate.release() }
            cleanRecoveryPlan(plan)
            engine.driveResolver = previous
        }
        for index in 1...3 {
            XCTAssertTrue(engine.enqueueOrStart(plan: try XCTUnwrap(store.pendingPlan(id: plan.id)),
                                                 drive: drive, actionIds: ["work-\(index)"]))
        }
        let session = try XCTUnwrap(engine.activeSessionId)
        let waiting = await waitForRecoveryState { await gate.isEntered }
        XCTAssertTrue(waiting)
        XCTAssertEqual(drive.node("file-1")?.name, "new-1.mkv")
        XCTAssertNil(engine.pausedRollbackTarget(id: session), "an executing round must not be stopped by rollback")
        engine.pauseSession(id: session)
        let beforeResume = try XCTUnwrap(engine.pausedRollbackTarget(id: session))
        engine.resumeSession(id: session)
        let stale = await engine.stopAndRollbackSession(beforeResume)
        XCTAssertGreaterThan(stale.failed, 0)
        XCTAssertTrue(TaskQueue.shared.items.contains { $0.planId == plan.id })
        engine.pauseSession(id: session)
        let target = try XCTUnwrap(engine.pausedRollbackTarget(id: session))
        let stopping = Task { await engine.stopAndRollbackSession(target) }
        let released = await waitForRecoveryState { !TaskQueue.shared.items.contains { $0.planId == plan.id } }
        XCTAssertTrue(released)
        XCTAssertNil(engine.pausedRollbackTarget(id: session))
        XCTAssertEqual(drive.renameCount("file-1"), 1, "undo must wait for the issued write")
        await gate.release()
        let summary = await stopping.value
        XCTAssertEqual(summary.failed, 0, summary.errors.joined())
        XCTAssertEqual(summary.undone, 2)
        XCTAssertNil(engine.activeSessionId)
        XCTAssertEqual(store.pendingPlan(id: plan.id)?.groups.map(\.id), ["group-3"])
        XCTAssertEqual(drive.renameCount("file-3"), 0)
        for index in 1...2 {
            XCTAssertEqual(drive.node("file-\(index)")?.name, "old-\(index).mkv")
            XCTAssertEqual(drive.renameCount("file-\(index)"), 2)
        }
        let duplicate = await engine.stopAndRollbackSession(target)
        XCTAssertGreaterThan(duplicate.failed, 0)
    }

    @MainActor
    func testRestoredRollbackChecksLostReceiptBeforeUndoingAnyAccount() async throws {
        let engine = ExecutionEngine.shared, store = PlanAndTaskStore.shared
        for ambiguous in [true, false] {
            let session = UUID().uuidString
            let a = RecoveryDrive(count: 1, faults: ["file-1": ambiguous ? .ambiguousDestination : .landThenTimeout])
            let b = RecoveryDrive(count: 1)
            let planA = executionSessionPlan(drive: a, count: 1)
            let planB = executionSessionPlan(drive: b, count: 1)
            let previous = engine.driveResolver
            engine.driveResolver = { id in id == a.accountId ? a : (id == b.accountId ? b : nil) }
            defer {
                engine.dismissSessionResult(id: session)
                cleanRecoveryPlan(planA)
                cleanRecoveryPlan(planB)
                engine.driveResolver = previous
            }
            // The newest attempt would be undone first. The older account still needs verification.
            func attempt(_ plan: ScrapePlan, pending: Bool) -> TaskRun {
                var run = TaskRun(id: UUID().uuidString, planId: plan.id, accountId: plan.accountId,
                    provider: plan.provider, sourceLabel: "test", status: pending ? "paused" : "done",
                    total: 1, completed: pending ? 0 : 1, succeeded: pending ? 0 : 1, failed: 0, message: "",
                    startedAt: Date(timeIntervalSince1970: pending ? 1 : 2), finishedAt: nil, errors: [])
                run.executionSnapshot = plan
                run.executionSessionId = session
                return run
            }
            let older = attempt(planA, pending: true), newer = attempt(planB, pending: false)
            store.saveTask(older)
            let first = ReversibleTransaction(taskId: older.id, drive: a)
            do {
                _ = try await first.rename(action: "work-1", id: "file-1", parent: "source", name: "new-1.mkv")
                XCTFail("expected lost receipt")
            } catch DriveError.network { }
            XCTAssertTrue(ReversibleWalStore.shared.hasUncertain(taskId: older.id))
            XCTAssertNil(engine.pausedRollbackTarget(id: session), "no confirmed writes")
            store.saveTask(newer)
            let second = ReversibleTransaction(taskId: newer.id, drive: b)
            _ = try await second.rename(action: "work-1", id: "file-1", parent: "source", name: "new-1.mkv")
            let target = try XCTUnwrap(engine.pausedRollbackTarget(id: session))
            XCTAssertTrue(engine.beginManualVerification(older.id))
            XCTAssertNil(engine.pausedRollbackTarget(id: session))
            let blocked = await engine.stopAndRollbackSession(target)
            engine.endManualVerification(older.id)
            XCTAssertGreaterThan(blocked.failed, 0)
            XCTAssertEqual(engine.activeSessionId, session, "the confirmation became stale during manual verification")
            let confirmed = try XCTUnwrap(engine.pausedRollbackTarget(id: session))
            let summary = await engine.stopAndRollbackSession(confirmed)
            XCTAssertNil(engine.activeSessionId)
            XCTAssertEqual(store.tasks.first { $0.id == older.id }?.status, "stopped")
            XCTAssertGreaterThan(a.verificationReads, 0)
            XCTAssertEqual(ReversibleWalStore.shared.hasUncertain(taskId: older.id), ambiguous)
            if ambiguous {
                XCTAssertGreaterThan(summary.failed, 0)
                XCTAssertEqual(summary.undone, 0)
                XCTAssertEqual(b.node("file-1")?.name, "new-1.mkv")
                let retry = await engine.rollbackSession(id: session)
                XCTAssertGreaterThan(retry.failed, 0)
                XCTAssertEqual(retry.undone, 0)
            } else {
                XCTAssertEqual(summary.failed, 0, summary.errors.joined())
                XCTAssertEqual(summary.undone, 2)
                XCTAssertEqual(a.node("file-1")?.name, "old-1.mkv")
                XCTAssertEqual(b.node("file-1")?.name, "old-1.mkv")
                XCTAssertTrue(TaskCancellation.shared.hasUndoRequest(for: older.id))
                XCTAssertFalse(engine.start(plan: planA, drive: a, actionIds: ["work-1"], retryOfRunId: older.id))
            }
            XCTAssertEqual(a.renameCount("file-1"), ambiguous ? 1 : 2)
            XCTAssertEqual(b.renameCount("file-1"), ambiguous ? 1 : 2)
        }
    }

    @MainActor
    func testAutomaticSerialRecoveryRetriesRefusalButDoesNotRepeatLandedRename() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver; engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        for landed in [false, true] {
            let drive = RecoveryDrive(count: 1, faults: ["file-1": landed ? .landThenTimeout : .rejectOnce])
            let plan = recoveryPlan(drive: drive, count: 1)
            PlanAndTaskStore.shared.savePlan(plan)
            defer { cleanRecoveryPlan(plan) }
            XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
            let runId = try XCTUnwrap(engine.currentRun?.id)
            let run = try await finishRecoveryRun(runId)
            XCTAssertEqual(run.status, "done")
            XCTAssertEqual(run.completed, 1); XCTAssertEqual(run.succeeded, 1); XCTAssertEqual(run.failed, 0)
            XCTAssertTrue(run.errors.isEmpty)
            XCTAssertEqual(drive.renameCount("file-1"), landed ? 1 : 2)
            XCTAssertEqual(drive.node("file-1")?.name, "new-1.mkv")
            XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).count, 1)
            XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).first?.status, .applied)
        }
    }

    @MainActor
    func testAuthenticationFailurePersistsInterruptionWithoutDispatchingLaterFiles() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver
        engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        let drive = RecoveryDrive(count: 3, faults: ["file-1": .unauthorized])
        let plan = recoveryPlan(drive: drive, count: 3)
        PlanAndTaskStore.shared.savePlan(plan)
        defer { cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        let stopped = try await finishRecoveryRun(runId)
        XCTAssertEqual(TaskResult(stopped).state, .interrupted)
        XCTAssertEqual(stopped.interruption, .authorization)
        XCTAssertEqual(stopped.interruptionActionId, "action-1")
        XCTAssertEqual(stopped.failed, 1)
        XCTAssertEqual(TaskResult(stopped).counts.notRun, 2)
        XCTAssertEqual(drive.renameCount("file-1"), 1)
        XCTAssertEqual(drive.renameCount("file-2"), 0)
        XCTAssertEqual(drive.renameCount("file-3"), 0)
    }

    @MainActor
    func testAutomaticWaveRecoveryRetainsSiblingSuccessWithoutDuplicateAccounting() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver; engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        let drive = RecoveryDrive(count: 3, faults: ["file-2": .rejectOnce])
        let plan = recoveryPlan(drive: drive, count: 3)
        PlanAndTaskStore.shared.savePlan(plan); defer { cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        let run = try await finishRecoveryRun(runId)
        XCTAssertEqual(run.status, "done")
        XCTAssertEqual(run.completed, 3); XCTAssertEqual(run.succeeded, 3); XCTAssertEqual(run.failed, 0)
        XCTAssertTrue(run.errors.isEmpty)
        XCTAssertEqual(drive.renameCount("file-1"), 1)
        XCTAssertEqual(drive.renameCount("file-2"), 2)
        XCTAssertEqual(drive.renameCount("file-3"), 1)
        XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).count, 3)
        XCTAssertTrue(OperationJournal.shared.rows(forRunId: runId).allSatisfy { $0.status == .applied })
    }

    @MainActor
    func testPersistentRateLimitPausesAndKeepsSuccessfulSiblingAndQueue() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack && TaskQueue.shared.items.isEmpty else {
            throw XCTSkip("another engine or queue fixture is active")
        }
        let previousResolver = engine.driveResolver
        let drive = RecoveryDrive(count: 3, faults: ["file-2": .alwaysReject])
        engine.driveResolver = { accountId in accountId == drive.accountId ? drive : nil }
        defer { engine.driveResolver = previousResolver }
        let plan = recoveryPlan(drive: drive, count: 3)
        let queuedPlan = recoveryPlan(drive: drive, count: 1)
        PlanAndTaskStore.shared.savePlan(plan); PlanAndTaskStore.shared.savePlan(queuedPlan)
        let queued = TaskQueue.shared.enqueue(plan: queuedPlan)
        defer { cleanRecoveryPlan(plan); cleanRecoveryPlan(queuedPlan) }
        XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        let run = try await finishRecoveryRun(runId)
        XCTAssertEqual(run.status, "paused")
        XCTAssertNil(run.finishedAt)
        XCTAssertEqual(run.completed, 3); XCTAssertEqual(run.succeeded, 2); XCTAssertEqual(run.failed, 1)
        XCTAssertEqual(drive.renameCount("file-2"), 3, "initial attempt plus at most two bounded retries")
        XCTAssertEqual(drive.renameCount("file-1"), 1); XCTAssertEqual(drive.renameCount("file-3"), 1)
        XCTAssertTrue(engine.isPaused)
        XCTAssertTrue(TaskQueue.shared.items.contains { $0.id == queued.id })
        XCTAssertFalse(PlanAndTaskStore.shared.tasks.contains { $0.planId == queuedPlan.id })
        let saved = try XCTUnwrap(PlanAndTaskStore.shared.plans.first { $0.id == plan.id })
        XCTAssertTrue(saved.actions.first { $0.id == "action-3" }?.done == true)
        XCTAssertTrue(saved.actions.first { $0.id == "action-2" }?.done == false)
    }

    @MainActor
    func testAmbiguousCloudStateStopsAutomaticWritesAfterTwoReadOnlyChecks() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver; engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        let drive = RecoveryDrive(count: 1, faults: ["file-1": .ambiguousDestination])
        let plan = recoveryPlan(drive: drive, count: 1)
        PlanAndTaskStore.shared.savePlan(plan); defer { cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        let run = try await finishRecoveryRun(runId)
        XCTAssertEqual(run.status, "paused")
        XCTAssertEqual(run.succeeded, 0); XCTAssertEqual(run.failed, 1)
        XCTAssertEqual(drive.renameCount("file-1"), 1)
        XCTAssertEqual(drive.verificationReads, 3, "two inline verification rounds and one final receipt check")
        XCTAssertEqual(drive.node("file-1")?.name, "old-1.mkv")
        XCTAssertEqual(drive.node("foreign-file-1")?.name, "new-1.mkv")
        XCTAssertEqual(ReversibleWalStore.shared.find(taskId: runId, actionId: "action-1")?.state, "uncertain")
        XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).first?.status, .uncertain)
    }

    @MainActor
    func testEndOfAttemptChecksReceiptWithoutReplayAndLeavesIndependentWriteSlotsOpen() async throws {
        let engine = ExecutionEngine.shared, store = PlanAndTaskStore.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let receiptGate = RecoveryGate(), otherGate = RecoveryGate()
        let original = RecoveryDrive(count: 2, faults: ["file-1": .ambiguousDestination],
            verificationGate: receiptGate, blockVerificationRead: 3)
        let other = RecoveryDrive(count: 1, heldRenameFile: "file-1", renameGate: otherGate)
        let third = RecoveryDrive(count: 1)
        let plan = executionSessionPlan(drive: original, count: 2)
        let session = UUID().uuidString
        let priorResolver = engine.driveResolver
        engine.driveResolver = { $0 == original.accountId ? original : nil }
        let otherPlan = recoveryPlan(drive: other, count: 1)
        let thirdPlan = recoveryPlan(drive: third, count: 1)
        for item in [plan, otherPlan, thirdPlan] { store.savePlan(item) }
        defer {
            Task { await receiptGate.release(); await otherGate.release() }
            for item in [plan, otherPlan, thirdPlan] { cleanRecoveryPlan(item) }
            engine.driveResolver = priorResolver
        }

        XCTAssertTrue(engine.start(plan: plan, drive: original, actionIds: ["work-1"],
            skipDelaysForTest: true, executionSessionId: session))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        XCTAssertTrue(engine.start(plan: otherPlan, drive: other, skipDelaysForTest: true))
        let verificationBegan = await waitForRecoveryState { await receiptGate.isEntered }
        XCTAssertTrue(verificationBegan)
        XCTAssertTrue(engine.isAutomaticallyVerifying(runId: runId))
        XCTAssertTrue(engine.isExecuting(accountId: original.accountId))
        XCTAssertTrue(engine.enqueueOrStart(plan: try XCTUnwrap(store.pendingPlan(id: plan.id)), drive: original, actionIds: ["work-2"]))
        XCTAssertEqual(original.renameCount("file-2"), 0)
        XCTAssertEqual(TaskQueue.shared.items.first { $0.planId == plan.id }?.executionSessionId, session)
        XCTAssertFalse(engine.start(plan: plan, drive: original, skipDelaysForTest: true), "a receipt read still owns its namespace")
        XCTAssertTrue(engine.start(plan: thirdPlan, drive: third, skipDelaysForTest: true), "the receipt lane must not occupy a write slot")
        let independentFinished = await waitForRecoveryState { third.renameCount("file-1") == 1 }
        XCTAssertTrue(independentFinished)
        let manualReport = await JournalReconciler.reconcileTask(taskId: runId, drive: original)
        XCTAssertEqual(manualReport.confirmedApplied, 0)
        XCTAssertEqual(original.verificationReads, 3, "manual actions cannot overlap the automatic receipt read")

        original.revealLandedRename("file-1", name: "new-1.mkv")
        await receiptGate.release(); await otherGate.release()
        let run = try await finishRecoveryRun(runId)
        XCTAssertFalse(engine.isAutomaticallyVerifying(runId: runId))
        XCTAssertEqual(original.renameCount("file-1"), 1, "a verified receipt must never replay a write")
        XCTAssertEqual(original.renameCount("file-2"), 1, "an independently approved same-account successor waits for the original check")
        XCTAssertNil(TaskQueue.shared.items.first { $0.planId == plan.id })
        XCTAssertEqual(run.status, "done")
        XCTAssertEqual(run.completed, 1); XCTAssertEqual(run.succeeded, 1); XCTAssertEqual(run.failed, 0)
        XCTAssertTrue(run.errors.isEmpty)
        XCTAssertEqual(run.executionSnapshot?.actions.first?.done, true)
        XCTAssertEqual(ReversibleWalStore.shared.find(taskId: runId, actionId: "work-1")?.state, "applied")
        XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).first?.status, .applied)
        engine.dismissSessionResult(id: session)
    }

    @MainActor
    func testEndOfAttemptDoesNotSettleReplacedScopeAfterItsRead() async throws {
        let engine = ExecutionEngine.shared, store = PlanAndTaskStore.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let gate = RecoveryGate()
        let drive = RecoveryDrive(count: 1, faults: ["file-1": .ambiguousDestination],
            verificationGate: gate, blockVerificationRead: 3)
        let plan = recoveryPlan(drive: drive, count: 1)
        store.savePlan(plan)
        defer { Task { await gate.release() }; cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
        let id = try XCTUnwrap(engine.currentRun?.id)
        let verifying = await waitForRecoveryState { await gate.isEntered }
        XCTAssertTrue(verifying)

        var changed = try XCTUnwrap(store.tasks.first { $0.id == id })
        changed.executionDriveBinding = "rebound after read started"
        changed.status = "paused"
        changed.message = "preserve newer persisted state"
        store.saveTask(changed)
        drive.revealLandedRename("file-1", name: "new-1.mkv")
        await gate.release()
        let result = try await finishRecoveryRun(id)
        XCTAssertEqual(result, changed)
        XCTAssertEqual(drive.renameCount("file-1"), 1)
        XCTAssertEqual(ReversibleWalStore.shared.find(taskId: id, actionId: "action-1")?.state, "uncertain")
        XCTAssertEqual(OperationJournal.shared.rows(forRunId: id).first?.status, .uncertain)
    }

    @MainActor
    func testAutomaticBatchRecoveryMovesOnlyThePreviouslyUnappliedMember() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver; engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        let drive = RecoveryDrive(count: 2, partialBatch: true)
        let plan = recoveryPlan(drive: drive, count: 2, operation: "move")
        PlanAndTaskStore.shared.savePlan(plan); defer { cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        let run = try await finishRecoveryRun(runId)
        XCTAssertEqual(run.status, "done")
        XCTAssertEqual(run.completed, 2); XCTAssertEqual(run.succeeded, 2); XCTAssertEqual(run.failed, 0)
        XCTAssertTrue(run.errors.isEmpty)
        XCTAssertEqual(drive.batchCount, 2)
        for id in ["file-1", "file-2"] {
            XCTAssertEqual(drive.moveCount(id), 1)
            XCTAssertEqual(drive.node(id)?.parent, "destination")
        }
        XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).count, 2)
        XCTAssertTrue(OperationJournal.shared.rows(forRunId: runId).allSatisfy { $0.status == .applied })
    }

    @MainActor
    func testAutomaticDirectoryRecoveryReplaysFinalizationWithoutCreatingAnotherDirectory() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver; engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        let drive = RecoveryDrive(count: 1, directoryRenameTimeout: true)
        let action = PlanAction(id: "directory-action", op: "mkdir", groupId: "group", fileId: nil, parentId: "source",
            oldName: "", newName: "Season 01", destParentId: nil, destRef: nil, kind: "folder", mediaKind: "tv", tmdbId: 1,
            season: 1, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        let plan = ScrapePlan(id: "directory-recovery-\(UUID().uuidString)", accountId: drive.accountId, provider: drive.kind.rawValue,
            createdAt: Date(), roots: [], groups: [], actions: [action], flags: [])
        PlanAndTaskStore.shared.savePlan(plan); defer { cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        let run = try await finishRecoveryRun(runId)
        XCTAssertEqual(run.status, "done")
        XCTAssertEqual(run.completed, 1); XCTAssertEqual(run.succeeded, 1); XCTAssertEqual(run.failed, 0)
        XCTAssertTrue(run.errors.isEmpty)
        XCTAssertEqual(drive.directoryIds.count, 1)
        let directoryId = try XCTUnwrap(drive.directoryIds.first)
        XCTAssertEqual(drive.node(directoryId)?.name, "Season 01")
        XCTAssertEqual(drive.renameCount(directoryId), 1)
        XCTAssertEqual(ReversibleWalStore.shared.find(taskId: runId, actionId: action.id)?.state, "applied")
        XCTAssertEqual(ReversibleWalStore.shared.find(taskId: runId, actionId: action.id + ":finalize")?.state, "applied")
        XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).count, 1)
        XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).first?.status, .applied)
    }

    @MainActor
    func testPausedAmbiguousWaveStillAccountsSiblingConfirmedDuringVerification() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver; engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        let lateSibling = RecoveryGate()
        let drive = RecoveryDrive(count: 3, faults: ["file-2": .ambiguousDestination, "file-3": .landThenTimeout],
                                  heldRenameFile: "file-3", renameGate: lateSibling)
        let plan = recoveryPlan(drive: drive, count: 3)
        PlanAndTaskStore.shared.savePlan(plan); defer { cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        let firstFailed = await waitForRecoveryState {
            let siblingWaiting = await lateSibling.isEntered
            return ReversibleWalStore.shared.find(taskId: runId, actionId: "action-2")?.state == "uncertain" && siblingWaiting
        }
        XCTAssertTrue(firstFailed)
        await lateSibling.release()
        let run = try await finishRecoveryRun(runId)
        XCTAssertEqual(run.status, "paused")
        XCTAssertEqual(run.completed, 3); XCTAssertEqual(run.succeeded, 2); XCTAssertEqual(run.failed, 1)
        XCTAssertEqual(drive.renameCount("file-1"), 1); XCTAssertEqual(drive.renameCount("file-2"), 1)
        XCTAssertEqual(drive.renameCount("file-3"), 1)
        XCTAssertEqual(ReversibleWalStore.shared.find(taskId: runId, actionId: "action-3")?.state, "applied")
        XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).first { $0.actionId == "action-3" }?.status, .applied)
        XCTAssertTrue(run.executionSnapshot?.actions.first { $0.id == "action-3" }?.done == true)
    }

    @MainActor
    func testStoppingDuringAutomaticReadKeepsLandedSuccessAndDoesNotWritePendingBatchMember() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver; engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        for batch in [false, true] {
            let readGate = RecoveryGate()
            let drive = RecoveryDrive(count: batch ? 2 : 1,
                faults: batch ? [:] : ["file-1": .landThenTimeout], partialBatch: batch,
                verificationGate: readGate, blockVerificationRead: batch ? 2 : 1)
            let plan = recoveryPlan(drive: drive, count: batch ? 2 : 1, operation: batch ? "move" : "rename")
            PlanAndTaskStore.shared.savePlan(plan); defer { cleanRecoveryPlan(plan) }
            XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
            let runId = try XCTUnwrap(engine.currentRun?.id)
            let entered = await waitForRecoveryState { await readGate.isEntered }
            XCTAssertTrue(entered, "the verification response must be held before requesting stop")
            await engine.waitForAttemptToFinish("unrelated-paused-attempt")
            var waiterFinished = false
            let waiter = Task { @MainActor in
                await engine.waitForAttemptToFinish(runId)
                waiterFinished = true
            }
            let readsBeforeManualCheck = drive.verificationReads
            let pendingWal = ReversibleWalStore.shared.uncertainRecords().filter { $0.taskId == runId }
            let manualWal = await JournalReconciler.reconcileReversibleWal(taskId: runId, drive: drive)
            let manualJournal = await JournalReconciler.reconcile(runId: runId, drive: drive)
            XCTAssertEqual(manualWal.confirmedApplied, 0)
            XCTAssertEqual(manualWal.confirmedNotApplied, 0)
            XCTAssertEqual(manualWal.stillUncertain, pendingWal.count)
            XCTAssertGreaterThan(manualJournal.stillUncertain, 0)
            XCTAssertEqual(manualJournal.confirmedApplied, 0)
            XCTAssertEqual(manualJournal.confirmedNotApplied, 0)
            XCTAssertEqual(drive.verificationReads, readsBeforeManualCheck, "manual verification cannot inspect an active run's in-flight requests")
            XCTAssertFalse(waiterFinished)
            for row in pendingWal {
                XCTAssertEqual(ReversibleWalStore.shared.find(taskId: runId, actionId: row.actionId)?.state, row.state)
            }
            engine.stop()
            await readGate.release()
            let run = try await finishRecoveryRun(runId)
            await waiter.value
            XCTAssertTrue(waiterFinished)
            XCTAssertEqual(run.status, "stopped")
            XCTAssertEqual(run.completed, 1); XCTAssertEqual(run.succeeded, 1); XCTAssertEqual(run.failed, 0)
            if batch {
                XCTAssertEqual(drive.batchCount, 1)
                XCTAssertEqual(drive.moveCount("file-1"), 1); XCTAssertEqual(drive.moveCount("file-2"), 0)
                XCTAssertEqual(drive.node("file-2")?.parent, "source")
                XCTAssertTrue(run.executionSnapshot?.actions.first { $0.id == "action-2" }?.done == false)
            } else { XCTAssertEqual(drive.renameCount("file-1"), 1) }
            XCTAssertEqual(OperationJournal.shared.rows(forRunId: runId).first { $0.actionId == "action-1" }?.status, .applied)
        }
    }

    @MainActor
    func testUserPauseDuringAutomaticVerificationWaitsForResumeBeforeRetryingWrite() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver; engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        let readGate = RecoveryGate()
        let drive = RecoveryDrive(count: 1, faults: ["file-1": .rejectOnce], verificationGate: readGate)
        let plan = recoveryPlan(drive: drive, count: 1)
        PlanAndTaskStore.shared.savePlan(plan); defer { cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.start(plan: plan, drive: drive, skipDelaysForTest: true))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        let entered = await waitForRecoveryState { await readGate.isEntered }
        XCTAssertTrue(entered)
        engine.pause()
        await readGate.release()
        let waiting = await waitForRecoveryState { engine.currentRun?.id == runId && engine.currentRun?.status == "paused" }
        XCTAssertTrue(waiting, "recovery must enter the explicit user pause before issuing a retry")
        XCTAssertEqual(drive.renameCount("file-1"), 1)
        XCTAssertEqual(drive.node("file-1")?.name, "old-1.mkv")
        engine.resume()
        let run = try await finishRecoveryRun(runId)
        XCTAssertEqual(run.status, "done"); XCTAssertEqual(run.succeeded, 1); XCTAssertEqual(run.failed, 0)
        XCTAssertEqual(drive.renameCount("file-1"), 2)
    }

    @MainActor
    func testAcceptedBackgroundBatchIsNotResubmittedFromTemporarilyUnchangedDirectories() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let previousResolver = engine.driveResolver; engine.driveResolver = nil
        defer { engine.driveResolver = previousResolver }
        let drive = RecoveryDrive(count: 2, pendingBatch: true)
        let plan = recoveryPlan(drive: drive, count: 2, operation: "move")
        PlanAndTaskStore.shared.savePlan(plan); defer { cleanRecoveryPlan(plan) }
        XCTAssertTrue(engine.start(plan: plan, drive: PacedDrive(delegate: drive), skipDelaysForTest: true))
        let runId = try XCTUnwrap(engine.currentRun?.id)
        let run = try await finishRecoveryRun(runId)
        XCTAssertEqual(run.status, "paused")
        XCTAssertEqual(run.succeeded, 0)
        XCTAssertEqual(drive.batchCount, 1, "an accepted background move must never be resubmitted from an early empty target")
        for id in ["file-1", "file-2"] {
            XCTAssertEqual(drive.moveCount(id), 0)
            XCTAssertEqual(drive.node(id)?.parent, "source")
        }
        for action in plan.actions {
            let row = try XCTUnwrap(ReversibleWalStore.shared.find(taskId: runId, actionId: action.id))
            XCTAssertEqual(row.state, "uncertain")
            XCTAssertEqual(row.mayStillComplete, true)
        }
        XCTAssertGreaterThanOrEqual(drive.verificationReads, 1)
        XCTAssertLessThanOrEqual(drive.verificationReads, 7, "an immediate batch check and at most three cached source/target verification rounds")
    }

    func testUnfinishedPrivateDirectoryIsNotReusedBeforeFinalization() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("unfinalized-directory-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let action = PlanAction(id: "mkdir", op: "mkdir", groupId: "group", fileId: nil, parentId: "0", oldName: "", newName: "Season 01",
            destParentId: nil, destRef: nil, kind: "folder", mediaKind: "tv", tmdbId: 1, season: 1, episode: nil,
            artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        let plan = ScrapePlan(id: "directory-plan", accountId: "a", provider: "guangya", createdAt: Date(), roots: [], groups: [], actions: [action], flags: [])
        let temporary = RemoteSnapshot(id: "temp", parent: "0", name: ".PanScraper.New-\(UUID().uuidString)", directory: true)
        let created = try wal.prepare(taskId: "previous", accountId: "a", actionId: action.id, operation: "mkdir", before: nil, after: temporary)
        try wal.change(created, state: "applied")
        XCTAssertTrue(ExecutionEngine.reusableDirectoryIds(plan: plan, runIds: ["previous"], wal: wal).isEmpty)
        let finalize = try wal.prepare(taskId: "previous", accountId: "a", actionId: action.id + ":finalize", operation: "rename", before: temporary, after: temporary.with(name: "Season 01"))
        try wal.change(finalize, state: "applied")
        XCTAssertEqual(ExecutionEngine.reusableDirectoryIds(plan: plan, runIds: ["previous"], wal: wal), [action.id])
    }

    @MainActor
    func testCancellationRetryKeepsPreviouslyAcceptedSubstitutions() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("controls-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let id = UUID().uuidString
        let previous = TaskControl(taskId: id, accountId: "acc", mode: "undo", state: "needs_backup_choice",
                                   missingBackupIds: ["second:backup"], acceptedSubstitutions: ["first:backup"])
        try JSONEncoder().encode([id: previous]).write(to: url)
        let controls = TaskCancellation(storageURL: url)
        let retry = try controls.request(taskId: id, accountId: "acc", undo: true, acceptedSubstitutions: ["second:backup"])
        XCTAssertEqual(Set(retry.acceptedSubstitutions), ["first:backup", "second:backup"])
        let reloaded = TaskCancellation(storageURL: url)
        XCTAssertEqual(reloaded.controls[id]?.acceptedSubstitutions, retry.acceptedSubstitutions)
    }

    func testNfoXmlEscapingCdataSplittingAndImageBytes() {
        XCTAssertEqual(NfoXml.esc("A & B <C> \"D\" 'E'\u{0001}"), "A &amp; B &lt;C&gt; &quot;D&quot; &apos;E&apos;")
        let cd = NfoXml.cdata(name: "plot", value: "hello ]]> world\u{0007}")
        XCTAssertEqual(cd, "  <plot><![CDATA[hello ]]]]><![CDATA[> world]]></plot>")
        XCTAssertEqual(NfoXml.flat("  line1 \r\n  line2  "), "line1line2")

        XCTAssertEqual(ImageBytes.safeExt(url: "https://image.tmdb.org/t/p/w780/a.png?v=1"), "png")
        XCTAssertEqual(ImageBytes.safeExt(url: "https://example.com/file.exe"), "jpg")
        XCTAssertTrue(ImageBytes.looksLikeImage(Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0])))
        XCTAssertFalse(ImageBytes.looksLikeImage(Data("<html>not img</html>".utf8)))
    }

    @MainActor
    func testJournalReconcilerForwardAndUndoPreparedDeadlockRecovery() async {
        let tmp = FileManager.default.temporaryDirectory
        let journal = OperationJournal(storageURL: tmp.appendingPathComponent("test_reconcile_\(UUID().uuidString).json"))

        // 1. 正向中断：目标已存在且原名消失 -> applied
        let r1 = journal.prepare(runId: "r1", actionId: "a1", op: "rename", kind: "file", fileId: "/m/old.mkv", parentId: "/m", destParentId: "/m", oldName: "old.mkv", newName: "new.mkv")
        journal.markUncertain(rowId: r1.id, error: "timeout")

        // 2. 撤销中断（undo_prepared）：原名已恢复且新名消失 -> reverted (.undone)
        let r2 = journal.prepare(runId: "r1", actionId: "a2", op: "rename", kind: "file", fileId: "/m/orig.mkv", parentId: "/m", destParentId: "/m", oldName: "orig.mkv", newName: "renamed.mkv")
        journal.markStatus(rowId: r2.id, status: .undoPrepared)

        let drive = MockExecDrive()
        drive.listings["/m"] = [
            CloudEntry(fileId: "/m/new.mkv", fileName: "new.mkv", isDir: false),
            CloudEntry(fileId: "/m/orig.mkv", fileName: "orig.mkv", isDir: false),
        ]

        let report = await JournalReconciler.reconcile(runId: "r1", drive: drive, journal: journal)
        XCTAssertEqual(report.confirmedApplied, 1)
        XCTAssertEqual(report.confirmedReverted, 1)
        XCTAssertEqual(report.stillUncertain, 0)
        XCTAssertEqual(journal.rows.first(where: { $0.id == r1.id })?.status, .applied)
        XCTAssertEqual(journal.rows.first(where: { $0.id == r2.id })?.status, .undone)
    }

    @MainActor
    func testOlderBatchCannotRollbackAheadOfLaterWriteInSameSession() async throws {
        let drive = MockExecDrive()
        let engine = ExecutionEngine.shared
        let store = PlanAndTaskStore.shared
        let session = UUID().uuidString
        var old = historyRun("old-\(session)", date: 10, account: drive.accountId, plan: session, status: "done")
        var newer = historyRun("new-\(session)", date: 20, account: drive.accountId, plan: session, status: "done")
        old.executionSessionId = session
        newer.executionSessionId = session
        store.saveTask(old)
        store.saveTask(newer)
        let journal = OperationJournal.shared
        let subsequent = journal.prepare(runId: newer.id, actionId: "b", op: "rename", kind: "file",
            fileId: "/m/b.mkv", parentId: "/m", destParentId: "/m", oldName: "b.mkv", newName: "c.mkv")
        journal.markApplied(rowId: subsequent.id, createdId: "/m/c.mkv")
        defer {
            journal.markStatus(rowId: subsequent.id, status: .undone)
            store.deleteTask(id: old.id, allowPaused: true)
            store.deleteTask(id: newer.id, allowPaused: true)
        }
        let blocked = await engine.rollback(runId: old.id, drive: drive)
        XCTAssertEqual(blocked.failed, 1)
        XCTAssertTrue(blocked.errors.first?.contains("更新") == true)
        XCTAssertTrue(drive.renamed.isEmpty)
    }

    @MainActor
    func testRecordedExecutionBindingIsRequiredForRetryEvenForLegacyUnboundPlan() throws {
        let drive = MockExecDrive()
        let engine = ExecutionEngine.shared
        let store = PlanAndTaskStore.shared
        let planId = "bound-retry-\(UUID().uuidString)"
        let action = PlanAction(id: "a", op: "rename", groupId: "g", fileId: "/m/a.mkv", parentId: "/m",
            oldName: "a.mkv", newName: "b.mkv", destParentId: nil, destRef: nil, kind: "file",
            mediaKind: nil, tmdbId: nil, season: nil, episode: nil, artworkUrl: nil, selected: true,
            done: false, error: nil, note: nil)
        let plan = ScrapePlan(id: planId, accountId: drive.accountId, provider: drive.kind.rawValue,
                              createdAt: Date(), roots: [], groups: [], actions: [action], flags: [])
        var prior = historyRun("bound-\(UUID().uuidString)", date: 1, account: drive.accountId, plan: planId, status: "failed")
        prior.executionSnapshot = plan.executionSnapshot(actionIds: [action.id])
        prior.executionDriveBinding = "original-fixture-binding"
        store.savePlan(plan)
        store.saveTask(prior)
        defer { store.deleteTask(id: prior.id, allowPaused: true); store.deletePlan(id: planId) }
        XCTAssertNil(prior.executionSnapshot?.scanBinding)
        XCTAssertFalse(prior.matchesExecutionDrive(drive))
        XCTAssertFalse(engine.enqueueOrStart(plan: plan, drive: drive, actionIds: [action.id], retryOfRunId: prior.id))
        XCTAssertFalse(engine.start(plan: plan, drive: drive, actionIds: [action.id], retryOfRunId: prior.id))
        XCTAssertFalse(engine.start(plan: plan, drive: drive, actionIds: [action.id]))
        XCTAssertTrue(engine.lastStartError?.contains("执行记录") == true)
        XCTAssertTrue(drive.renamed.isEmpty)
        XCTAssertFalse(TaskQueue.shared.items.contains { $0.planId == planId })
    }

    @MainActor
    func testQueueWithdrawalChecksArchiveBeforeDroppingWork() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-withdraw-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = TaskQueue(storageURL: url)
        let plan = ScrapePlan(id: "withdraw-plan", accountId: "withdraw-account", provider: "webdav",
                              createdAt: Date(), roots: [], groups: [], actions: [], flags: [])
        let item = queue.enqueue(plan: plan)
        XCTAssertEqual(queue.items.map(\.id), [item.id])
        let archive = try Data(contentsOf: url)
        try Data("invalid queue file".utf8).write(to: url)
        XCTAssertThrowsError(try queue.withdraw(id: item.id))
        XCTAssertEqual(queue.items.map(\.id), [item.id])
        try archive.write(to: url)
        try queue.withdraw(id: item.id)
        XCTAssertTrue(queue.items.isEmpty)
        XCTAssertTrue(TaskQueue(storageURL: url).items.isEmpty)
    }

    @MainActor
    func testTaskCancellationKeepAndUndoModes() async throws {
        let tmp = FileManager.default.temporaryDirectory
        let cancelStore = TaskCancellation(storageURL: tmp.appendingPathComponent("test_cancel_\(UUID().uuidString).json"))
        let journal = OperationJournal(storageURL: tmp.appendingPathComponent("test_cj_\(UUID().uuidString).json"))
        let drive = MockExecDrive()

        let cKeep = try cancelStore.request(taskId: "t1", accountId: "acc-exec", undo: false)
        let doneKeep = await cancelStore.apply(control: cKeep, drive: drive, journal: journal)
        XCTAssertEqual(doneKeep.state, "completed")

        let runId = "cancel-undo-\(UUID().uuidString)"
        let row = journal.prepare(runId: runId, actionId: "a1", op: "rename", kind: "file", fileId: "/m/a.mkv", parentId: "/m", destParentId: "/m", oldName: "a.mkv", newName: "b.mkv")
        journal.markApplied(rowId: row.id, createdId: "/m/b.mkv")
        let cUnbound = try cancelStore.request(taskId: runId, accountId: drive.accountId, undo: true)
        let unbound = await cancelStore.apply(control: cUnbound, drive: drive, journal: journal)
        XCTAssertEqual(unbound.state, "conflict")
        XCTAssertTrue(drive.renamed.isEmpty, "Undo must not use a journal whose account cannot be verified")

        let store = PlanAndTaskStore.shared
        store.saveTask(TaskRun(id: runId, planId: "cancel-fixture", accountId: drive.accountId,
                               provider: drive.kind.rawValue, sourceLabel: "", status: "done", total: 1,
                               completed: 1, succeeded: 1, failed: 0, message: "", startedAt: Date(),
                               finishedAt: Date(), errors: []))
        defer { store.deleteTask(id: runId, allowPaused: true) }
        let cUndo = try cancelStore.request(taskId: runId, accountId: drive.accountId, undo: true)
        let doneUndo = await cancelStore.apply(control: cUndo, drive: drive, journal: journal)
        XCTAssertEqual(doneUndo.state, "completed")
        XCTAssertEqual(drive.renamed.first?.1, "a.mkv")
    }
}

extension Batch2ExecTests {
    func testPersistedFailureIdentitySurvivesIdenticalErrorTextAndLateSuccess() throws {
        var run = interruptedRun(2)
        run.status = "paused"
        run.failedActionIds = ["item-2"]
        run.completed = 1
        run.failed = 1
        run.errors = ["超时"]
        run.executionSnapshot?.actions[0].error = "超时"
        run.executionSnapshot?.actions[1].error = "超时"
        let saved = try JSONDecoder().decode(TaskRun.self, from: JSONEncoder().encode(run))
        let rows = [1, 2].map { n in
            ReversibleWalRecord(taskId: run.id, accountId: run.accountId, actionId: "item-\(n)",
                operation: "rename", sequence: n, state: "applied",
                after: RemoteSnapshot(id: "item-\(n)", parent: "source", name: "episode-\(n)", directory: false))
        }
        let partial = ExecutionEngine.restoredProgress(saved, journal: [], wal: [rows[0]])
        XCTAssertEqual(partial.completed, 2)
        XCTAssertEqual(partial.failedActionIds, ["item-2"])
        XCTAssertEqual(partial.failed, 1)
        XCTAssertEqual(partial.errors, ["超时"])
        let final = ExecutionEngine.restoredProgress(partial, journal: [], wal: rows)
        XCTAssertEqual(final.completed, 2)
        XCTAssertEqual(final.succeeded, 2)
        XCTAssertEqual(final.failed, 0)
        XCTAssertTrue(final.errors.isEmpty)
        XCTAssertEqual(ExecutionEngine.restoredProgress(final, journal: [], wal: rows), final)
    }

    func testLegacyRetryCountsNegativeReceiptDespiteStaleError() {
        var run = interruptedRun(1)
        run.status = "paused"
        run.retryOfRunId = "first"
        run.executionSnapshot?.actions[0].error = "旧失败"
        let receipt = ReversibleWalRecord(taskId: run.id, accountId: run.accountId,
            actionId: "item-1", operation: "rename", sequence: 1, state: "not_applied",
            after: RemoteSnapshot(id: "item-1", parent: "source", name: "episode-1", directory: false))
        let result = ExecutionEngine.restoredProgress(run, journal: [], wal: [receipt])
        XCTAssertEqual(ExecutionEngine.restoredProgress(result, journal: [], wal: [receipt]), result)
        XCTAssertEqual(result.failedActionIds, ["item-1"])
        XCTAssertEqual(result.completed, 1)
        XCTAssertEqual(result.failed, 1)
    }

    func testLegacyRetryDoesNotRemoveAnotherActionsIdenticalError() {
        var run = interruptedRun(2)
        run.status = "paused"
        run.retryOfRunId = "first"
        run.failed = 1
        run.completed = 1
        run.errors = ["网络超时"]
        run.executionSnapshot?.actions[0].error = "网络超时"
        run.executionSnapshot?.actions[1].error = "网络超时"
        let rows = [1, 2].map { n in
            ReversibleWalRecord(taskId: run.id, accountId: run.accountId,
                actionId: "item-\(n)", operation: "rename", sequence: n,
                state: n == 1 ? "not_applied" : "applied",
                after: RemoteSnapshot(id: "item-\(n)", parent: "source", name: "episode-\(n)", directory: false))
        }
        let result = ExecutionEngine.restoredProgress(run, journal: [], wal: rows)
        XCTAssertEqual(ExecutionEngine.restoredProgress(result, journal: [], wal: rows), result)
        XCTAssertEqual(result.failedActionIds, ["item-1"])
        XCTAssertEqual(result.completed, 2)
        XCTAssertEqual(result.succeeded, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.errors.count, 1)
    }
}

final class TaskResultPresentationTests: XCTestCase {
    private func makeRun(_ status: String, success: Int, failed: Int, total: Int = 6,
                         interruption: TaskResult.Interruption? = nil) -> TaskRun {
        var run = TaskRun(id: "attempt", planId: "plan", accountId: "account", provider: "123",
                          sourceLabel: "", status: status, total: total, completed: success + failed,
                          succeeded: success, failed: failed, message: "", startedAt: Date(), finishedAt: nil, errors: [])
        run.interruption = interruption
        return run
    }

    private func makeAction(_ id: String, _ op: String, done: Bool = false, error: String? = nil,
                            selected: Bool = true, dependency: String? = nil) -> PlanAction {
        PlanAction(id: id, op: op, groupId: "work", fileId: id, parentId: "root",
                   oldName: id, newName: "\(id).mkv", destParentId: nil, destRef: dependency,
                   kind: op == "mkdir" ? "folder" : "file", mediaKind: "tv", tmdbId: nil,
                   season: 1, episode: 2, artworkUrl: nil, selected: selected, done: done, error: error, note: nil)
    }

    func testResultStatePrecedenceAndLegacyFinishedStates() throws {
        XCTAssertEqual(TaskResult(makeRun("paused", success: 0, failed: 0, interruption: .network)).state, .interrupted)
        XCTAssertEqual(TaskResult(makeRun("paused", success: 2, failed: 1, interruption: .storageFull)).state, .interrupted)
        XCTAssertEqual(TaskResult(makeRun("stopped", success: 2, failed: 1)).state, .failed(stopped: true))
        XCTAssertEqual(TaskResult(makeRun("stopped", success: 0, failed: 0)).state, .stopped)
        XCTAssertEqual(TaskResult(makeRun("done", success: 6, failed: 0)).state, .succeeded)
        XCTAssertEqual(TaskResult(makeRun("failed", success: 5, failed: 1)).state, .failed(stopped: false))
        XCTAssertEqual(TaskResult(makeRun("done", success: 5, failed: 1)).state, .failed(stopped: false))
        XCTAssertEqual(TaskResult(makeRun("done", success: 0, failed: 0, total: 0)).state, .noChanges)
        var completedWithSkips = makeRun("done", success: 5, failed: 0)
        completedWithSkips.completed = 6
        XCTAssertEqual(TaskResult(completedWithSkips).state, .finishedWithSkips)

        let original = makeRun("paused", success: 0, failed: 1, interruption: .storageFull)
        let restored = try JSONDecoder().decode(TaskRun.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(restored.interruption, .storageFull)
    }

    func testUndoVisibilityRequiresCompletedOperationAndReversibleEvidence() {
        let states = [makeRun("stopped", success: 1, failed: 0),
                      makeRun("stopped", success: 1, failed: 1),
                      makeRun("paused", success: 1, failed: 1, interruption: .network),
                      makeRun("failed", success: 5, failed: 1),
                      makeRun("done", success: 6, failed: 0)]
        for run in states {
            let state = TaskResult(run)
            XCTAssertTrue(state.canOfferUndo(hasReversibleChanges: true), run.status)
            XCTAssertFalse(state.canOfferUndo(hasReversibleChanges: false), run.status)
        }
        for status in ["stopped", "failed", "paused", "done"] {
            XCTAssertFalse(TaskResult(makeRun(status, success: 0, failed: 0))
                .canOfferUndo(hasReversibleChanges: true), status)
        }
        XCTAssertFalse(TaskResult(makeRun("running", success: 1, failed: 0)).canOfferUndo(hasReversibleChanges: true))
    }

    func testCompletedUndoDoesNotOfferActionsForHistoricalRemainingItems() throws {
        let run = makeRun("stopped", success: 26, failed: 0, total: 1058)
        let undo = TaskControl(taskId: run.id, accountId: run.accountId, mode: "undo", state: "completed")
        let restored = try JSONDecoder().decode(TaskControl.self, from: JSONEncoder().encode(undo))
        for attempt in [run, makeRun("stopped", success: 26, failed: 1, total: 1058)] {
            let result = TaskResult(attempt, control: restored)
            XCTAssertTrue(result.undoCompleted)
            XCTAssertEqual(result.counts.remaining, 1032)
            XCTAssertFalse(result.canOfferRetry)
            XCTAssertFalse(result.canOfferUndo(hasReversibleChanges: true))
        }
        for control in [TaskControl(taskId: run.id, accountId: run.accountId, mode: "keep", state: "completed"),
                        TaskControl(taskId: "other", accountId: run.accountId, mode: "undo", state: "completed"),
                        TaskControl(taskId: run.id, accountId: "other", mode: "undo", state: "completed")] {
            let result = TaskResult(run, control: control)
            XCTAssertFalse(result.undoCompleted)
            XCTAssertTrue(result.canOfferRetry)
        }
        for state in ["requested", "undoing", "needs_asset_choice", "needs_backup_choice", "conflict"] {
            let control = TaskControl(taskId: run.id, accountId: run.accountId, mode: "undo", state: state)
            let result = TaskResult(run, control: control)
            XCTAssertFalse(result.undoCompleted)
            XCTAssertFalse(result.canOfferRetry)
            XCTAssertTrue(result.canOfferUndo(hasReversibleChanges: true))
        }
    }

    func testRemainingIncludesFailuresAndPendingAndAddsOnlyRequiredDependency() {
        let failed = makeAction("failure", "rename", error: "操作失败")
        let pending = makeAction("pending", "artwork", dependency: "directory")
        let directory = makeAction("directory", "mkdir", selected: false)
        let complete = makeAction("complete", "rename", done: true)
        let off = makeAction("off", "move", selected: false)
        let plan = ScrapePlan(id: "plan", accountId: "account", provider: "123", createdAt: Date(),
                              roots: [], groups: [], actions: [failed, pending, directory, complete, off], flags: [])
        let actions = TaskResult.retryActions(in: plan)
        let result = TaskResult(makeRun("stopped", success: 1, failed: 1, total: 4))
        XCTAssertEqual(result.counts.notRun, 2)
        XCTAssertEqual(result.counts.remaining, 3)
        XCTAssertEqual(Set(actions.map(\.id)), ["failure", "pending", "directory"])
        XCTAssertEqual(actions.count, result.counts.remaining)
        XCTAssertEqual(actions.filter { TaskResult.ActionSection($0) == .artwork }.count, 1)
    }

    func testStageUsesOwnReceiptsAndVerifiedStopOrInterruptionScope() {
        let stopped = TaskResult(makeRun("stopped", success: 0, failed: 0))
        let interrupted = TaskResult(makeRun("paused", success: 0, failed: 1, interruption: .storageFull))
        let organize = makeAction("rename", "rename")
        let scrape = makeAction("upload", "artwork")
        let failed = makeAction("failure", "rename", error: "错误")
        XCTAssertEqual(stopped.stage([organize], stoppedAction: organize.id), .stopped)
        XCTAssertEqual(stopped.stage([scrape], stoppedAction: organize.id), .notStarted)
        XCTAssertEqual(interrupted.stage([scrape], interruptedAction: failed.id), .notStarted)
        XCTAssertEqual(interrupted.stage([failed], interruptedAction: failed.id), .failed(1))
        XCTAssertEqual(interrupted.stage([scrape], interruptedAction: scrape.id), .interrupted)
        XCTAssertEqual(stopped.stage([makeAction("complete", "rename", done: true)]), .succeeded)
    }

    func testInterruptionClassificationDistinguishesAccountErrorsFromFileConflicts() {
        XCTAssertEqual(TaskResult.Interruption.from(DriveError.api(code: 5055, message: ""), provider: .p123), .storageFull)
        XCTAssertNil(TaskResult.Interruption.from(DriveError.api(code: 5055, message: ""), provider: .webdav))
        XCTAssertEqual(TaskResult.Interruption.from(DriveError.api(code: 507, message: ""), provider: .webdav), .storageFull)
        XCTAssertNil(TaskResult.Interruption.from(DriveError.api(code: 507, message: ""), provider: .p123))
        XCTAssertNil(TaskResult.Interruption.from(DriveError.api(code: 409, message: ""), provider: .webdav))
        XCTAssertEqual(TaskResult.Interruption.from(DriveError.unauthorized(""), provider: .webdav), .authorization)
        XCTAssertEqual(TaskResult.Interruption.from(URLError(.notConnectedToInternet), provider: .webdav), .network)
        XCTAssertNil(TaskResult.Interruption.from(URLError(.cancelled), provider: .webdav))
    }

    func testTaskWorksKeepExecutionOrderButRefreshLiveReceipts() {
        func group(_ id: String) -> PlanGroup {
            PlanGroup(id: id, kind: "tv", tmdbId: nil, title: id, year: "", posterPath: nil,
                      folderId: nil, folderName: id, folderNewName: nil, rating: nil, confidence: nil,
                      note: nil, warn: nil, actionIds: [])
        }
        var upload = makeAction("upload", "artwork")
        upload.groupId = "last"
        let rename = makeAction("rename", "rename")
        var run = makeRun("running", success: 0, failed: 0, total: 2)
        run.executionSnapshot = ScrapePlan(id: run.planId, accountId: run.accountId, provider: run.provider,
            createdAt: Date(), roots: [], groups: [group("last"), group("work")], actions: [upload, rename], flags: [])
        let order = TaskResult.WorkOrder()
        XCTAssertEqual(order.works(for: run).map(\.id), ["work", "last"])
        run.executionSnapshot?.actions[1].done = true
        run.status = "stopped"
        XCTAssertEqual(order.works(for: run).map(\.id), ["work", "last"])
        XCTAssertEqual(order.works(for: run).first?.actions.first?.done, true)
        run.executionSnapshot?.actions.removeLast()
        XCTAssertEqual(order.works(for: run).map(\.id), ["last"])
        run.executionSnapshot = nil
        XCTAssertTrue(order.works(for: run).isEmpty)
    }

    func testTaskCountsOmitInFlightActionAndIncludeQueuedWorkOnlyOnce() {
        let actions = (0..<66).map { makeAction("file-\($0)", "rename", done: $0 == 0) }
        let run = makeRun("running", success: 1, failed: 0, total: 66)
        XCTAssertEqual(TaskResult(run).stage(actions, active: ["file-1"]), .running)
        XCTAssertEqual(TaskResult.Counts(actions).success, 1)
        let queued = QueuedTaskItem(id: "queued", planId: "next", accountId: "account",
                                    provider: "123", sourceLabel: "另一部", actionCount: 81)
        let counts = TaskResult.sessionCounts(runs: [run], waiting: [queued, queued])
        XCTAssertEqual(counts.total, 147)
        XCTAssertEqual(counts.notRun, 146)
        var started = makeRun("running", success: 0, failed: 0, total: 81)
        started.queuedItemId = queued.id
        XCTAssertEqual(TaskResult.sessionCounts(runs: [run, started], waiting: [queued]), counts)
    }

    func testTaskStopAndErrorExamplesKeepTotalsAndRetryScope() {
        let stopped = TaskResult(makeRun("stopped", success: 0, failed: 0, total: 147))
        XCTAssertEqual(stopped.counts.remaining, 147)
        XCTAssertFalse(stopped.canOfferUndo(hasReversibleChanges: true))
        let failed = TaskResult(makeRun("stopped", success: 84, failed: 2, total: 92))
        XCTAssertEqual(failed.state, .failed(stopped: true))
        XCTAssertEqual(failed.counts.notRun, 6)
        XCTAssertEqual(failed.counts.remaining, 8)
        XCTAssertEqual(failed.counts.success + failed.counts.remaining, failed.counts.total)
        for status in ["paused", "failed"] {
            let interrupted = TaskResult(makeRun(status, success: 84, failed: 2, total: 92, interruption: .storageFull))
            XCTAssertEqual(interrupted.state, .interrupted)
            XCTAssertEqual(interrupted.counts, failed.counts)
        }
    }

    func testTaskSectionsCountOperationsWithoutOverlappingMediaCategories() {
        func action(_ kind: String, _ op: String, _ name: String) -> PlanAction {
            PlanAction(id: name, op: op, groupId: "work", fileId: "same", parentId: "folder",
                       oldName: "", newName: name, destParentId: nil, destRef: nil, kind: kind, mediaKind: "tv",
                       tmdbId: nil, season: nil, episode: nil, artworkUrl: nil, selected: true, done: true, error: nil, note: nil)
        }
        let actions = [action("file", "rename", "片名.mkv"), action("file", "move", "影片"),
                       action("subtitle", "rename", "字幕.srt"), action("episode_nfo", "artwork", "S01E01.nfo"),
                       action("image", "artwork", "poster.jpg"), action("folder", "mkdir", "Season 01")]
        let sections = Dictionary(grouping: actions, by: TaskResult.ActionSection.init)
        XCTAssertEqual(sections.mapValues(\.count), [.video: 2, .subtitle: 1, .artwork: 2, .other: 1])
        let categories = Dictionary(grouping: actions, by: TaskResult.Category.init)
        XCTAssertEqual(categories.mapValues(\.count), [.video: 2, .subtitle: 1, .nfo: 1, .image: 1, .other: 1])
        XCTAssertEqual(categories.values.reduce(0) { $0 + $1.count }, actions.count)
    }

    func testUndoPreviewPreservesFullOriginalNameAndExcludesExistingAssets() {
        let raw = "Eight.Hundred.S01E01.2160p.HDR.DDP2.0.mkv"
        let rows = [
            ReversibleWalRecord(taskId: "a", accountId: "account", actionId: "file", operation: "rename",
                                sequence: 1, state: "applied",
                                before: RemoteSnapshot(id: "f", parent: "p", name: raw, directory: false),
                                after: RemoteSnapshot(id: "f", parent: "p", name: "S01E01.mkv", directory: false)),
            ReversibleWalRecord(taskId: "a", accountId: "account", actionId: "nfo", operation: "upload",
                                sequence: 2, state: "applied",
                                after: RemoteSnapshot(id: "n", parent: "p", name: "S01E01.nfo", directory: false)),
            ReversibleWalRecord(taskId: "a", accountId: "account", actionId: "poster", operation: "upload",
                                sequence: 3, state: "skipped",
                                after: RemoteSnapshot(id: "i", parent: "p", name: "poster.jpg", directory: false))
        ]
        let impact = TaskUndoImpact(wal: rows, journal: [])
        XCTAssertEqual(impact.example, "S01E01.mkv → \(raw)")
        XCTAssertEqual(impact.renamedFiles, 1)
        XCTAssertEqual(impact.nfo, 1)
        XCTAssertEqual(impact.images, 0)
        XCTAssertEqual(impact.stashed, 1)
        XCTAssertEqual(impact.deleted, 0)
    }

    func testUndoImpactDoesNotDescribeExistingAssetsAsDeletions() {
        let original = RemoteSnapshot(id: "original", parent: "folder", name: "old.mkv", directory: false)
        let renamed = RemoteSnapshot(id: "renamed", parent: "folder", name: "new.mkv", directory: false)
        let image = RemoteSnapshot(id: "image", parent: "folder", name: "poster.jpg", directory: false)
        let rows = [
            ReversibleWalRecord(taskId: "attempt", accountId: "account", actionId: "rename", operation: "rename",
                                sequence: 1, state: "applied", before: original, after: renamed),
            ReversibleWalRecord(taskId: "attempt", accountId: "account", actionId: "new", operation: "upload",
                                sequence: 2, state: "applied", after: image),
            ReversibleWalRecord(taskId: "attempt", accountId: "account", actionId: "existing", operation: "upload",
                                sequence: 3, state: "skipped", before: image, after: image),
            ReversibleWalRecord(taskId: "attempt", accountId: "account", actionId: "unverified", operation: "upload",
                                sequence: 4, state: "uncertain", after: image)
        ]
        let legacy = JournalRow(runId: "attempt", actionId: "legacy", op: "artwork", fileId: nil, parentId: "folder",
                                destParentId: "folder", oldName: "", newName: image.name, createdId: image.id, status: .applied)
        let impact = TaskUndoImpact(wal: rows, journal: [legacy])
        XCTAssertEqual(impact.total, 2)
        XCTAssertEqual(impact.restored, 1)
        XCTAssertEqual(impact.stashed, 1)
        XCTAssertEqual(impact.deleted, 0)
        XCTAssertEqual(impact.example, "new.mkv → old.mkv")
        XCTAssertEqual(TaskUndoImpact(wal: [], journal: [legacy]).deleted, 1)
    }
}
