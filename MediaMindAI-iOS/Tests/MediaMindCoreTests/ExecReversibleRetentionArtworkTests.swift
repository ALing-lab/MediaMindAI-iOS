import XCTest
import CryptoKit
#if canImport(MediaMindCore)
@testable import MediaMindCore
#else
@testable import MediaMindAI
#endif

/// 第 5.3 批单元测试套件：
/// 覆盖 ExecutionEngine（五阶段排序/并发判定/有界视频计数）、AdaptiveConcurrencyGate、
/// ConflictPolicy / ExistingAssets / LooseSeriesGrouping、ReversibleWalStore & ReversibleTransaction、
/// RetentionZoneEngine 全生命周期以及 ArtworkFetcher / MovieNfo / NfoFields。
final class ExecReversibleRetentionArtworkTests: XCTestCase {

    // MARK: - 内存虚拟网盘（支持 rename / mkdir / move / moveBatch / upload / trash）

    private final class InMemoryCloudDrive: CloudDrive, @unchecked Sendable {
        struct Node {
            var id: String
            var parentId: String
            var name: String
            var isDir: Bool
            var size: Int64
            var etag: String?
            var contentHash: String?
            var hashAlgorithm: String?
            var data: Data?
        }

        let kind: ProviderKind
        let accountId: String
        let rootId: String
        let trashSupport: TrashSupport

        private let lock = NSLock()
        private var seq: Int = 100
        private var nodes: [String: Node] = [:]
        var trashedIds: [String] = []
        var truncateUploadsForTest = false
        var uploadRaceForTest = false
        var mismatchedUploadReceiptForTest = false
        private var listCallCount = 0
        var listCalls: Int { lock.withLock { listCallCount } }
        var renameErrorBeforeWriteForTest: Error?
        var listErrorAfterRenameForTest: Error?
        var moveMutationForTest: ((inout Node) -> Void)?
        var unreadableFolderForTest: String?
        var removeDuringMkdirForTest: String?
        private var pendingListErrorForTest: Error?
        private var renameCallCountForTest = 0
        private var moveCallCountForTest = 0

        var renameCallsForTest: Int { lock.withLock { renameCallCountForTest } }
        var moveCallsForTest: Int { lock.withLock { moveCallCountForTest } }

        func mutateNodeForTest(id: String, update: (inout Node) -> Void) {
            lock.withLock {
                guard var node = nodes[id] else { return }
                update(&node)
                nodes[id] = node
            }
        }

        init(
            kind: ProviderKind = .p123,
            accountId: String = "acc-test",
            rootId: String = "0",
            trashSupport: TrashSupport = .recycle
        ) {
            self.kind = kind
            self.accountId = accountId
            self.rootId = rootId
            self.trashSupport = trashSupport
            self.nodes[rootId] = Node(id: rootId, parentId: "", name: "", isDir: true, size: 0)
        }

        @discardableResult
        func seedDir(id: String? = nil, parentId: String, name: String) -> String {
            lock.lock(); defer { lock.unlock() }
            let nid = id ?? nextIdLocked(prefix: "d")
            nodes[nid] = Node(id: nid, parentId: parentId, name: name, isDir: true, size: 0)
            return nid
        }

        @discardableResult
        func seedFile(
            id: String? = nil,
            parentId: String,
            name: String,
            size: Int64 = 1024,
            etag: String? = nil,
            contentHash: String? = nil,
            hashAlgorithm: String? = nil,
            data: Data = Data("dummy".utf8)
        ) -> String {
            lock.lock(); defer { lock.unlock() }
            let nid = id ?? nextIdLocked(prefix: "f")
            nodes[nid] = Node(
                id: nid,
                parentId: parentId,
                name: name,
                isDir: false,
                size: size,
                etag: etag ?? "\"etag-\(nid)\"",
                contentHash: contentHash,
                hashAlgorithm: hashAlgorithm,
                data: data
            )
            return nid
        }

        func node(id: String) -> Node? {
            lock.lock(); defer { lock.unlock() }
            return nodes[id]
        }

        func removeSilently(id: String) {
            lock.lock(); defer { lock.unlock() }
            nodes.removeValue(forKey: id)
        }

        func mutateSize(id: String, newSize: Int64) {
            lock.lock(); defer { lock.unlock() }
            nodes[id]?.size = newSize
        }

        private func nextIdLocked(prefix: String) -> String {
            seq += 1
            return "\(prefix)\(seq)"
        }

        func list(folderId: String) async throws -> [CloudEntry] {
            try lock.withLock {
                listCallCount += 1
                if unreadableFolderForTest == folderId { throw DriveError.network("目录不可读") }
                if let failure = pendingListErrorForTest {
                    pendingListErrorForTest = nil
                    throw failure
                }
                return nodes.values
                    .filter { $0.parentId == folderId && $0.id != folderId }
                    .sorted { $0.name < $1.name }
                    .map {
                        CloudEntry(
                            fileId: $0.id,
                            fileName: $0.name,
                            isDir: $0.isDir,
                            size: $0.size,
                            parentFileId: $0.parentId,
                            etag: $0.etag,
                            contentHash: $0.contentHash,
                            hashAlgorithm: $0.hashAlgorithm
                        )
                    }
            }
        }

        func rename(fileId: String, newName: String) async throws -> String {
            try lock.withLock {
                renameCallCountForTest += 1
                if let failure = renameErrorBeforeWriteForTest { throw failure }
                guard var n = nodes[fileId] else { throw DriveError.invalidInput("not found: \(fileId)") }
                let conflict = nodes.values.contains { $0.parentId == n.parentId && $0.id != fileId && $0.name.caseInsensitiveCompare(newName) == .orderedSame }
                if conflict { throw DriveError.api(code: 409, message: "目标目录已有同名对象") }
                n.name = newName
                nodes[fileId] = n
                pendingListErrorForTest = listErrorAfterRenameForTest
                return fileId
            }
        }

        func mkdir(parentId: String, name: String) async throws -> String {
            lock.withLock {
                if let id = removeDuringMkdirForTest { nodes.removeValue(forKey: id) }
                if let existing = nodes.values.first(where: { $0.parentId == parentId && $0.isDir && $0.name == name }) {
                    return existing.id
                }
                let nid = nextIdLocked(prefix: "d")
                nodes[nid] = Node(id: nid, parentId: parentId, name: name, isDir: true, size: 0)
                return nid
            }
        }

        func move(fileId: String, destParentId: String) async throws -> String {
            try lock.withLock {
                moveCallCountForTest += 1
                guard var n = nodes[fileId] else { throw DriveError.invalidInput("not found: \(fileId)") }
                let conflict = nodes.values.contains { $0.parentId == destParentId && $0.id != fileId && $0.name.caseInsensitiveCompare(n.name) == .orderedSame }
                if conflict { throw DriveError.api(code: 409, message: "目标目录已有同名对象") }
                n.parentId = destParentId
                moveMutationForTest?(&n)
                nodes[fileId] = n
                return fileId
            }
        }

        func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt {
            lock.withLock {
                if uploadRaceForTest {
                    let id = DrivePaths.join(parent: parentId, name: name)
                    nodes[id] = Node(id: id, parentId: parentId, name: name, isDir: false, size: Int64(data.count), data: data)
                    return .alreadyExists
                }
                if let existing = nodes.values.first(where: { $0.parentId == parentId && $0.name == name }) {
                    var updated = existing
                    updated.size = Int64(data.count)
                    updated.data = data
                    updated.etag = "\"etag-u-\(seq + 1)\""
                    seq += 1
                    nodes[existing.id] = updated
                    return .created(fileId: existing.id)
                }
                let nid = nextIdLocked(prefix: "u")
                nodes[nid] = Node(id: nid, parentId: parentId, name: name, isDir: false, size: Int64(data.count) - (truncateUploadsForTest ? 1 : 0), etag: "\"etag-\(nid)\"", data: data)
                if mismatchedUploadReceiptForTest {
                    nodes[nid]?.contentHash = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    nodes[nid]?.hashAlgorithm = "MD5"
                    return .created(fileId: "receipt-\(nid)")
                }
                return .created(fileId: nid)
            }
        }

        func trash(fileId: String) async throws -> String {
            try lock.withLock {
                guard nodes[fileId] != nil else { throw DriveError.invalidInput("not found") }
                nodes.removeValue(forKey: fileId)
                trashedIds.append(fileId)
                return fileId
            }
        }

        func parentIdOf(fileId: String) async throws -> String? {
            lock.withLock {
                nodes[fileId]?.parentId
            }
        }
    }

    // MARK: - Helper: PlanAction 完整必填参数工厂

    private func makeAction(
        id: String,
        op: String,
        groupId: String = "g1",
        fileId: String? = nil,
        parentId: String? = nil,
        oldName: String = "",
        newName: String = "",
        destParentId: String? = nil,
        destRef: String? = nil,
        destLabel: String? = nil,
        kind: String = "video",
        mediaKind: String? = "movie",
        tmdbId: Int? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        artworkUrl: String? = nil,
        selected: Bool = true,
        done: Bool = false
    ) -> PlanAction {
        PlanAction(
            id: id,
            op: op,
            groupId: groupId,
            fileId: fileId,
            parentId: parentId,
            oldName: oldName,
            newName: newName,
            destParentId: destParentId,
            destRef: destRef,
            destLabel: destLabel,
            kind: kind,
            mediaKind: mediaKind,
            tmdbId: tmdbId,
            season: season,
            episode: episode,
            artworkUrl: artworkUrl,
            selected: selected,
            done: done,
            error: nil,
            note: nil
        )
    }

    // MARK: - 1. ExecPhases & ExecutionEngine 排序 / 并发判定 / 目标解析 / 有界视频扫描

    @MainActor
    func testStoppedTaskUndoRestoresExactEpisodeNameAndParentAfterRestart() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let drive = InMemoryCloudDrive(kind: .p123, accountId: "undo-episode", rootId: "0")
        let src = drive.seedDir(parentId: "0", name: "原目录")
        let dst = drive.seedDir(parentId: "0", name: "Season 01")
        let raw = "Eight.Hundred.S01E01.2160p.HDR.DDP2.0.mkv"
        let file = drive.seedFile(parentId: src, name: raw, size: 2048)
        let task = UUID().uuidString
        let tx = ReversibleTransaction(taskId: task, drive: drive, wal: ReversibleWalStore(storageURL: url))
        let renamed = try await tx.rename(action: "rename", id: file, parent: src, name: "方圆八百米 - S01E01.mkv")
        _ = try await tx.move(action: "move", id: renamed, parent: src, dest: dst)
        XCTAssertEqual(drive.node(id: file)?.parentId, dst)
        let restored = ReversibleTransaction(taskId: task, drive: drive, wal: ReversibleWalStore(storageURL: url))
        try await restored.undo()
        XCTAssertEqual(drive.node(id: file)?.parentId, src)
        XCTAssertEqual(drive.node(id: file)?.name, raw)
        XCTAssertTrue(drive.trashedIds.isEmpty)
    }

    @MainActor
    func testMovieSeriesOrdersLocalWorkBeforeCollectionAndArchiveWithRollback() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let resolver = engine.driveResolver
        engine.driveResolver = nil
        defer { engine.driveResolver = resolver }
        for merge in [false, true] {
            for archive in [false, true] {
                let drive = InMemoryCloudDrive(accountId: UUID().uuidString)
                let library = drive.seedDir(parentId: drive.rootId, name: "媒体库")
                let target = archive ? ArchiveTargetDirectory(folderId: library, displayPath: "/媒体库") : nil
                AppSettings.shared.setArchiveTarget(target, for: drive.accountId)
                defer { AppSettings.shared.setArchiveTarget(nil, for: drive.accountId) }
                var policy = DefaultPolicies().withArchiveTarget(target, accountId: drive.accountId)
                policy.mergeMovieSeries = merge
                var groups: [PlanGroup] = []
                var actions: [PlanAction] = []
                for n in [2,1] {
                    let parent = drive.seedDir(id: "p\(n)", parentId: drive.rootId, name: "来源\(n)")
                    let folder = drive.seedDir(id: "m\(n)", parentId: parent, name: "原目录\(n)")
                    let video = drive.seedFile(id: "v\(n)", parentId: folder, name: "片源.mkv")
                    let name = "电影\(n)"
                    let rename = makeAction(id: "rename\(n)", op: "rename", groupId: folder, fileId: folder, parentId: parent,
                        oldName: "原目录\(n)", newName: name, kind: "folder", tmdbId: n)
                    let file = makeAction(id: "file\(n)", op: "rename", groupId: folder, fileId: video, parentId: folder,
                        oldName: "片源.mkv", newName: name + ".mkv", kind: "file", tmdbId: n)
                    groups.append(PlanGroup(id: folder, kind: "movie", tmdbId: n, collectionId: 50, collectionName: "电影系列",
                        title: name, year: "202\(n)", posterPath: nil, folderId: folder, folderName: "原目录\(n)",
                        folderNewName: name, rating: nil, confidence: "高", note: nil, warn: nil, actionIds: [rename.id,file.id]))
                    actions += [rename,file]
                }
                var input = ScrapePlan(id: UUID().uuidString, accountId: drive.accountId, provider: drive.kind.rawValue,
                                       createdAt: Date(), roots: [], groups: groups, actions: actions, flags: [])
                input.policySnapshot = .capture(defaults: policy, accountId: drive.accountId)
                let merged = SeriesMerger.mergeIfEnabled(input, enabled: true, appendTag: false, mergeMovies: merge)
                let plan = await AdaptiveDirectoryPlanner.apply(plan: merged, policies: policy, drive: drive)
                XCTAssertEqual(PreviewWorkspaceScope.cards(in: [plan]).count, merge ? 1 : 2)
                XCTAssertEqual(plan.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }.count,
                               archive ? (merge ? 1 : 2) : 0)
                let store = PlanAndTaskStore.shared
                store.savePlan(plan)
                defer {
                    for run in store.tasks where run.planId == plan.id {
                        ReversibleWalStore.shared.clear(taskId: run.id)
                        store.deleteTask(id: run.id, allowPaused: true)
                    }
                    store.deletePlan(id: plan.id)
                }
                guard engine.start(plan: plan, drive: drive, skipDelaysForTest: true) else { return XCTFail("未启动") }
                let runID = try XCTUnwrap(engine.currentRun?.id)
                await engine.waitForAttemptToFinish(runID)
                let run = try XCTUnwrap(store.tasks.first { $0.id == runID })
                XCTAssertEqual(run.failed, 0, run.errors.joined())
                let category = try await drive.list(folderId: library).first { $0.fileName == "电影" }
                XCTAssertEqual(category != nil, archive)
                var series: String?
                if merge {
                    let mk = try XCTUnwrap(plan.actions.first { $0.mediaKind == "collection" && $0.op == "mkdir" })
                    XCTAssertEqual(mk.parentId, "p1")
                    let children = try await drive.list(folderId: category?.fileId ?? "p1")
                    series = try XCTUnwrap(children.first { $0.fileName == "电影系列" }?.fileId)
                    let moves = ReversibleWalStore.shared.rows(taskId: runID).filter { $0.operation == "move" }.sorted { $0.sequence < $1.sequence }
                    if archive { XCTAssertEqual(moves.last?.before?.id, series) }
                } else {
                    XCTAssertFalse(plan.actions.contains { $0.mediaKind == "collection" || $0.isMovieCollectionMemberMove })
                }
                for n in 1...2 {
                    XCTAssertEqual(drive.node(id: "v\(n)")?.name, "电影\(n).mkv")
                    XCTAssertEqual(drive.node(id: "m\(n)")?.name, "电影\(n)")
                    XCTAssertEqual(drive.node(id: "m\(n)")?.parentId, series ?? category?.fileId ?? "p\(n)")
                }
                let rollback = await engine.rollback(runId: runID, drive: drive)
                XCTAssertEqual(rollback.failed, 0, rollback.errors.joined())
                for n in 1...2 {
                    XCTAssertEqual(drive.node(id: "m\(n)")?.parentId, "p\(n)")
                    XCTAssertEqual(drive.node(id: "m\(n)")?.name, "原目录\(n)")
                }
            }
        }
    }

    @MainActor
    func testSeasonFolderMoveUsesCreatedDirectoryThenArchivesAndUndoes() async throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning && !engine.isRollingBack else { throw XCTSkip("another engine test is active") }
        let resolver = engine.driveResolver
        engine.driveResolver = nil
        defer { engine.driveResolver = resolver }
        for seasons in [[3], [3, 2]] {
            let drive = InMemoryCloudDrive(accountId: UUID().uuidString)
            let library = drive.seedDir(parentId: drive.rootId, name: "媒体库")
            AppSettings.shared.setArchiveTarget(.init(folderId: library, displayPath: "/媒体库"), for: drive.accountId)
            defer { AppSettings.shared.setArchiveTarget(nil, for: drive.accountId) }
            var groups: [PlanGroup] = []
            var actions: [PlanAction] = []
            for number in seasons {
                let root = drive.seedDir(id: "s\(number)", parentId: drive.rootId, name: "剧名 第\(number)季")
                let label = StandardNaming.seasonDirName(number)
                let name = "S0\(number)E01.mkv"
                let video = drive.seedFile(id: "v\(number)", parentId: root, name: name)
                let mk = makeAction(id: "mk\(number)", op: "mkdir", groupId: root, parentId: root,
                                    newName: label, kind: "folder", mediaKind: "tv", season: number)
                let move = makeAction(id: "move\(number)", op: "move", groupId: root, fileId: video, parentId: root,
                                      oldName: name, newName: name, destRef: mk.id, destLabel: label, kind: "file",
                                      mediaKind: "tv", tmdbId: 42, season: number, episode: 1)
                groups.append(PlanGroup(id: root, kind: "tv", tmdbId: 42, title: "剧名", year: "2022", posterPath: nil,
                    folderId: root, folderName: "剧名 第\(number)季", folderNewName: nil, rating: nil,
                    confidence: "高", note: nil, warn: nil, actionIds: [mk.id, move.id]))
                actions += [mk, move]
            }
            let main = seasons.count == 1 ? "s3" : "s2"
            let roots = groups.map { PlanRoot(folderId: $0.id, name: $0.folderName, parentId: drive.rootId) }
            let input = ScrapePlan(id: UUID().uuidString, accountId: drive.accountId, provider: drive.kind.rawValue,
                                   createdAt: Date(), roots: roots, groups: groups, actions: actions, flags: [])
            var plan = SeriesMerger.mergeIfEnabled(input, enabled: true, appendTag: false)
            XCTAssertEqual(plan.groups.count, 1)
            XCTAssertEqual(plan.groups.first?.folderId, main)
            let seasonMoves = plan.actions.filter { $0.sourceDirectoryRef != nil }
            XCTAssertEqual(seasonMoves.count, seasons.count - 1)
            if let transfer = seasonMoves.first {
                XCTAssertEqual(transfer.sourceDirectoryRef, "mk3")
                XCTAssertEqual(transfer.destParentId, "s2")
                let off = PlanSelection.set(plan: plan, ids: ["mk3"], on: false)
                XCTAssertEqual(off.actions.first { $0.id == transfer.id }?.selected, false)
                var missing = plan
                missing.actions.removeAll { $0.id == "mk3" }
                XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: missing, actionIds: [transfer.id], appliedDirectoryIds: []))
            }
            var archive = makeAction(id: "archive", op: "move", groupId: main, fileId: main, parentId: drive.rootId,
                                     oldName: plan.groups[0].folderName, newName: plan.groups[0].folderName,
                                     destParentId: library, kind: AdaptiveDirectoryPlanner.kindAdaptiveMove, mediaKind: "tv", tmdbId: 42)
            archive.archiveTargetAccountId = drive.accountId
            plan.actions.insert(archive, at: 0)
            plan.groups[0].actionIds.append(archive.id)
            let store = PlanAndTaskStore.shared
            store.savePlan(plan)
            defer {
                for run in store.tasks where run.planId == plan.id {
                    ReversibleWalStore.shared.clear(taskId: run.id)
                    store.deleteTask(id: run.id, allowPaused: true)
                }
                store.deletePlan(id: plan.id)
            }
            guard engine.start(plan: plan, drive: drive, skipDelaysForTest: true) else { return XCTFail("未启动") }
            let runID = try XCTUnwrap(engine.currentRun?.id)
            await engine.waitForAttemptToFinish(runID)
            let run = try XCTUnwrap(store.tasks.first { $0.id == runID })
            XCTAssertEqual(run.failed, 0, run.errors.joined())
            XCTAssertEqual(drive.node(id: main)?.parentId, library)
            let dirs = try await drive.list(folderId: main)
            XCTAssertEqual(Set(dirs.map(\.fileName)), Set(seasons.map { StandardNaming.seasonDirName($0) }))
            for number in seasons {
                let folder = try XCTUnwrap(dirs.first { $0.fileName == StandardNaming.seasonDirName(number) })
                XCTAssertEqual(drive.node(id: "v\(number)")?.parentId, folder.fileId)
            }
            let moved = ReversibleWalStore.shared.rows(taskId: runID).filter { $0.operation == "move" }.sorted { $0.sequence < $1.sequence }
            XCTAssertEqual(moved.last?.actionId, archive.id)
            if let transfer = seasonMoves.first { XCTAssertEqual(moved.dropLast().last?.actionId, transfer.id) }
            let rollback = await engine.rollback(runId: runID, drive: drive)
            XCTAssertEqual(rollback.failed, 0, rollback.errors.joined())
            for number in seasons {
                XCTAssertEqual(drive.node(id: "v\(number)")?.parentId, "s\(number)")
                XCTAssertEqual(drive.node(id: "s\(number)")?.parentId, drive.rootId)
            }
        }
    }

    func testHistoryRollbackMarkersTrackOnlyAppliedOperations() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let after = RemoteSnapshot(id: "f", parent: "0", name: "video.mkv", directory: false, size: 5)
        let row = try wal.prepare(taskId: "visible", accountId: "a", actionId: "one", operation: "rename",
                                  before: nil, after: after)
        let stash = try wal.prepare(taskId: "stash", accountId: "a", actionId: "two", operation: "undo_stash",
                                    before: nil, after: after)
        try wal.change(stash, state: "applied")
        XCTAssertTrue(wal.rollbackableTaskIDs().isEmpty)
        try wal.change(row, state: "applied")
        XCTAssertEqual(wal.rollbackableTaskIDs(), ["visible"])
        try wal.change(row, state: "reverted")
        XCTAssertTrue(wal.rollbackableTaskIDs().isEmpty)
    }

    func testExecPhasesAndExecutionOrder() {
        XCTAssertEqual(ExecPhases.of("rename"), ExecPhases.rename)
        XCTAssertEqual(ExecPhases.of("mkdir"), ExecPhases.mkdir)
        XCTAssertEqual(ExecPhases.of("move"), ExecPhases.move)
        XCTAssertEqual(ExecPhases.of("artwork"), ExecPhases.artwork)
        XCTAssertEqual(ExecPhases.of("delete"), ExecPhases.delete)
        XCTAssertEqual(ExecPhases.of("trash"), ExecPhases.delete)
        XCTAssertEqual(ExecPhases.label(ExecPhases.artwork), "写入海报与 NFO")

        let aDel = makeAction(id: "del", op: "delete", fileId: "/a/empty", oldName: "empty", kind: "folder")
        let aArt = makeAction(id: "art", op: "artwork", newName: "poster.jpg", kind: "image")
        let aMove = makeAction(id: "mov", op: "move", fileId: "/a/f.mkv", oldName: "f.mkv", destParentId: "/dst")
        let aMkdir = makeAction(id: "mk", op: "mkdir", parentId: "/", newName: "Movies", kind: "folder")
        let aRenFile = makeAction(id: "rf", op: "rename", fileId: "/a/f.mkv", oldName: "f.mkv", newName: "Film.mkv", kind: "video")
        let aRenDeepDir = makeAction(id: "rd2", op: "rename", fileId: "/a/b/c", oldName: "c", newName: "Season 01", kind: "folder")
        let aRenShallowDir = makeAction(id: "rd1", op: "rename", fileId: "/a/b", oldName: "b", newName: "Show", kind: "folder")

        let actions = Dictionary(uniqueKeysWithValues: [aDel, aArt, aMove, aMkdir, aRenFile, aRenDeepDir, aRenShallowDir].map { ($0.id, $0) })
        let ordered = ExecutionEngine.executionOrder(
            ids: ["del", "art", "mov", "mk", "rf", "rd2", "rd1"],
            actions: actions
        )
        XCTAssertEqual(ordered, ["rd1", "rd2", "rf", "mk", "mov", "art", "del"])
    }

    func testExecutionEngineConcurrencyAndResolveDest() {
        let ren = makeAction(id: "1", op: "rename", kind: "video")
        let mov = makeAction(id: "2", op: "move", kind: "video")
        let movDisc = makeAction(id: "3", op: "move", kind: "disc_folder")
        let mk = makeAction(id: "4", op: "mkdir", kind: "folder")
        let del = makeAction(id: "5", op: "delete", kind: "folder")

        XCTAssertTrue(ExecutionEngine.canRunConcurrently(ren))
        XCTAssertTrue(ExecutionEngine.canRunConcurrently(mov))
        XCTAssertFalse(ExecutionEngine.canRunConcurrently(movDisc))
        XCTAssertFalse(ExecutionEngine.canRunConcurrently(mk))
        XCTAssertFalse(ExecutionEngine.canRunConcurrently(del))
        XCTAssertFalse(ExecutionEngine.canRunConcurrently(nil))

        let refs = ["action:mk1": "dir-100", "root:Movies": "dir-200"]
        let byRef = makeAction(id: "m1", op: "move", destRef: "mk1")
        let byLabel = makeAction(id: "m2", op: "move", parentId: "root", destLabel: "Movies")
        let byDirect = makeAction(id: "m3", op: "move", destParentId: "dir-direct", destRef: "mk1")

        XCTAssertEqual(ExecutionEngine.resolveDest(action: byRef, refs: refs), "dir-100")
        XCTAssertNil(ExecutionEngine.resolveDest(action: byLabel, refs: refs))
        XCTAssertEqual(ExecutionEngine.resolveDest(action: byDirect, refs: refs), "dir-direct")
    }

    func testSeasonMovesNeverBorrowAnotherWorksDirectory() async throws {
        let season = "Season 01"
        let mkdirA = makeAction(id: "mk-a", op: "mkdir", groupId: "A", parentId: "root", newName: season)
        let mkdirB = makeAction(id: "mk-b", op: "mkdir", groupId: "B", parentId: "root", newName: season)
        let legacy = makeAction(id: "old", op: "move", groupId: "B", fileId: "f1", parentId: "root", destLabel: season)
        let explicit = makeAction(id: "new", op: "move", groupId: "B", fileId: "f2", parentId: "root",
                                  destRef: mkdirB.id, destLabel: season)
        let otherParent = makeAction(id: "third", op: "mkdir", groupId: "B", parentId: "elsewhere", newName: season)
        XCTAssertNil(PlanSelection.dependencyOf(legacy, all: [mkdirA, otherParent]))
        XCTAssertNil(PlanSelection.dependencyOf(legacy, all: [mkdirB, mkdirB.withId("other")]))
        XCTAssertNil(PlanSelection.dependencyOf(explicit, all: [mkdirA, mkdirB.withId("other")]))
        let plan = ScrapePlan(id: "seasons", accountId: "acc-test", provider: "123", createdAt: Date(),
                              roots: [], groups: [], actions: [mkdirA, mkdirB, legacy, explicit], flags: [])
        let ids = [legacy.id, explicit.id]
        let prepared = try ExecutionEngine.preparedExecution(plan: plan, actionIds: ids, appliedDirectoryIds: [])
        XCTAssertEqual(prepared.actionIds, [mkdirB.id] + ids)
        let moves = prepared.plan.actions.filter { $0.op == "move" }
        XCTAssertEqual(moves.compactMap(\.destRef), ["mk-b", "mk-b"])
        var refs = ["action:mk-a": "dir-a", "root:Season 01": "dir-a", "another:Season 01": "dir-a"]
        XCTAssertEqual(ExecutionEngine.unresolvedMoves(moves, refs: refs), Set(ids))
        let drive = InMemoryCloudDrive()
        for id in ["f1", "f2"] { drive.seedFile(id: id, parentId: "root", name: id + ".mkv") }
        let walURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: walURL) }
        let tx = ReversibleTransaction(taskId: "seasons", drive: drive, wal: ReversibleWalStore(storageURL: walURL))
        func dispatch(_ actions: [PlanAction], refs: [String: String]) async throws {
            let grouped = Dictionary(grouping: actions) { ExecutionEngine.resolveDest(action: $0, refs: refs) }
            for (destination, group) in grouped {
                guard let destination else { continue }
                let items = group.map { BatchMoveItem(action: $0.id, id: $0.fileId!, parent: "root") }
                _ = try await tx.moveBatch(items: items, dest: destination)
            }
        }
        try await dispatch(moves, refs: refs)
        XCTAssertEqual(drive.moveCallsForTest, 0)
        XCTAssertEqual(drive.node(id: "f1")?.parentId, "root")
        let retry = try ExecutionEngine.preparedExecution(plan: prepared.plan, actionIds: ids, appliedDirectoryIds: [mkdirB.id])
        XCTAssertEqual(retry.actionIds, ids)
        refs["action:mk-b"] = "dir-b"
        XCTAssertTrue(ExecutionEngine.unresolvedMoves(moves, refs: refs).isEmpty)
        try await dispatch(retry.plan.actions.filter { ids.contains($0.id) }, refs: refs)
        XCTAssertEqual(drive.moveCallsForTest, 2)
        for id in ["f1", "f2"] { XCTAssertEqual(drive.node(id: id)?.parentId, "dir-b") }
    }

    func testCountVideosBoundedCompleteAndLimitGuards() async throws {
        let drive = InMemoryCloudDrive()
        let top = drive.seedDir(parentId: "0", name: "Show")
        let s1 = drive.seedDir(parentId: top, name: "Season 01")
        drive.seedFile(parentId: s1, name: "E01.mkv")
        drive.seedFile(parentId: s1, name: "E02.mp4")
        drive.seedFile(parentId: s1, name: "poster.jpg")

        let ok = try await ExecutionEngine.countVideosBounded(drive: drive, folderId: top, maxDepth: 4, maxEntries: 50, maxDirs: 10)
        XCTAssertTrue(ok.complete)
        XCTAssertEqual(ok.videos, 2)

        let tooDeep = try await ExecutionEngine.countVideosBounded(drive: drive, folderId: top, maxDepth: 0, maxEntries: 50, maxDirs: 10)
        XCTAssertFalse(tooDeep.complete)

        let tooManyEntries = try await ExecutionEngine.countVideosBounded(drive: drive, folderId: top, maxDepth: 4, maxEntries: 2, maxDirs: 10)
        XCTAssertFalse(tooManyEntries.complete)

        let tooManyDirs = try await ExecutionEngine.countVideosBounded(drive: drive, folderId: top, maxDepth: 4, maxEntries: 50, maxDirs: 1)
        XCTAssertFalse(tooManyDirs.complete)
    }

    // MARK: - 2. AdaptiveConcurrencyGate 只降不升与许可释放

    func testAdaptiveConcurrencyGateDemotionOnlyAndPermitRelease() async throws {
        let gate = AdaptiveConcurrencyGate(levels: [6, 3, 1])
        let initial = await gate.currentLimit
        XCTAssertEqual(initial, 6)

        let afterFirst = await gate.onRateLimited(backoffMs: 1)
        XCTAssertEqual(afterFirst, 3)
        await gate.onSuccess()
        let stillDemoted = await gate.currentLimit
        XCTAssertEqual(stillDemoted, 3, "命中真实风控后只降不升")

        let afterSecond = await gate.onRateLimited(backoffMs: 1, minStepDownGapNs: 0)
        XCTAssertEqual(afterSecond, 1)
        let afterThird = await gate.onRateLimited(backoffMs: 1, minStepDownGapNs: 0)
        XCTAssertEqual(afterThird, 1)

        let value = try await gate.withPermit(skipBackoff: true) { 42 }
        XCTAssertEqual(value, 42)

        do {
            let _: Int = try await gate.withPermit(skipBackoff: true) {
                throw DriveError.network("boom")
            }
            XCTFail("应透传内部异常")
        } catch {
            let recovered = try await gate.withPermit(skipBackoff: true) { 99 }
            XCTAssertEqual(recovered, 99)
        }
    }

    // MARK: - 3. ConflictPolicy / ExistingAssets / LooseSeriesGrouping

    func testConflictPolicyAndExistingAssetsAndLooseGrouping() {
        XCTAssertTrue(ConflictPolicy.isDeferrableConflict("目标目录已有同名对象"))
        XCTAssertTrue(ConflictPolicy.isDeferrableConflict("HTTP 409 conflict: already exists"))
        XCTAssertFalse(ConflictPolicy.isDeferrableConflict("网络超时 timeout"))
        XCTAssertFalse(ConflictPolicy.isDeferrableConflict(nil))

        let conflict = makeAction(id: "a1", op: "rename", groupId: "g1", fileId: "f1", parentId: "p1", oldName: "a.mkv", newName: "b.mkv")
        let sameParentMove = makeAction(id: "a2", op: "move", groupId: "g1", fileId: "f1", parentId: "p1", oldName: "a.mkv", destParentId: "p2")
        let unrelated = makeAction(id: "a3", op: "rename", groupId: "g2", fileId: "f9", parentId: "p9", oldName: "x.mkv", newName: "y.mkv")
        let deps = ConflictPolicy.dependentActionIds(conflictAction: conflict, allActions: [conflict, sameParentMove, unrelated])
        XCTAssertTrue(deps.contains("a2"))
        XCTAssertFalse(deps.contains("a3"))

        XCTAssertEqual(ExistingAssets.imageRole(of: "poster.jpg"), "poster")
        XCTAssertEqual(ExistingAssets.imageRole(of: "fanart.png"), "background")
        XCTAssertEqual(ExistingAssets.imageRole(of: "clearlogo.png"), "logo")
        let entries = [CloudEntry(fileId: "1", fileName: "poster.png", isDir: false, size: 100)]
        XCTAssertTrue(ExistingAssets.hasExistingAsset(in: entries, kind: "image", targetName: "poster.jpg"))
        XCTAssertFalse(ExistingAssets.hasExistingAsset(in: entries, kind: "image", targetName: "fanart.jpg"))

        let looseA = makeAction(id: "l1", op: "rename", groupId: "g", fileId: "f1", parentId: "p", oldName: "Show.S01E01.1080p.mkv")
        let looseB = makeAction(id: "l2", op: "rename", groupId: "g", fileId: "f2", parentId: "p", oldName: "Show.S01E02.1080p.mkv")
        let looseC = makeAction(id: "l3", op: "rename", groupId: "g", fileId: "f3", parentId: "p", oldName: "Random.Movie.2024.mkv")
        let groups = LooseSeriesGrouping.candidates(from: [looseA, looseB, looseC])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.files.count, 2)
    }

    func testEmptyWalIsCorruptAndCannotBeOverwritten() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("empty-wal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data().write(to: url)
        let wal = ReversibleWalStore(storageURL: url)
        XCTAssertTrue(wal.hasStorageCorruption)
        XCTAssertThrowsError(try wal.prepare(taskId: "t", accountId: "a", actionId: "x", operation: "upload", before: nil, after: nil))
        XCTAssertEqual(try Data(contentsOf: url).count, 0)
        let backups = try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(url.deletingPathExtension().lastPathComponent + ".corrupt.") }
        for backup in backups { try? FileManager.default.removeItem(at: backup) }
    }

    func testWalCommitFailureKeepsPreviousStateAndBlocksFurtherWrites() throws {
        for reverting in [false, true] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wal-failure-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("wal.json")
            let wal = ReversibleWalStore(storageURL: url)
            let row = try wal.prepare(taskId: "t", accountId: "a", actionId: "x", operation: "rename", before: nil, after: nil)
            if reverting { try wal.change(row, state: "undo_prepared") }
            let previous = wal.find(taskId: "t", actionId: "x")
            // 用普通文件占据父目录，稳定模拟写盘失败（不依赖 chmod 或运行用户权限）。
            try FileManager.default.removeItem(at: dir)
            try Data("blocked".utf8).write(to: dir)
            if reverting {
                XCTAssertThrowsError(try wal.reverted(row, undoResult: nil))
            } else {
                XCTAssertThrowsError(try wal.change(row, state: "applied"))
            }
            XCTAssertEqual(wal.find(taskId: "t", actionId: "x"), previous)
            XCTAssertNotNil(wal.lastStorageError)
            XCTAssertThrowsError(try wal.prepare(taskId: "t", accountId: "a", actionId: "y", operation: "move", before: nil, after: nil))
        }
    }

    func testWriteFailureRemainsUncertainUntilReadOnlyReconciliation() async throws {
        let cases: [(before: Error?, after: Error?, landed: Bool)] = [
            (DriveError.api(code: 127, message: "操作过于频繁"), nil, false),
            (nil, DriveError.api(code: 127, message: "操作过于频繁"), true),
            (nil, URLError(.networkConnectionLost), true),
        ]
        for scenario in cases {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("write-state-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let wal = ReversibleWalStore(storageURL: url)
            let drive = InMemoryCloudDrive()
            let fileId = drive.seedFile(id: "video", parentId: "0", name: "original.mkv", size: 100)
            drive.renameErrorBeforeWriteForTest = scenario.before
            drive.listErrorAfterRenameForTest = scenario.after
            let tx = ReversibleTransaction(taskId: "write-state", drive: drive, wal: wal)
            do {
                _ = try await tx.rename(action: "rename", id: fileId, parent: "0", name: "renamed.mkv")
                XCTFail("模拟的写入／读取异常应继续上报")
            } catch { }
            let row = try XCTUnwrap(wal.find(taskId: "write-state", actionId: "rename"))
            XCTAssertEqual(row.state, "uncertain", "即使是127，也不能仅凭错误认定未写入")
            XCTAssertEqual(row.mayStillComplete == true, scenario.landed, "写请求已返回成功后，查询失败不能允许仅凭暂时不可见重发")
            XCTAssertEqual(row.before?.name, "original.mkv")
            XCTAssertEqual(row.before?.id, fileId)
            XCTAssertEqual(row.after?.name, "renamed.mkv")
            XCTAssertEqual(drive.node(id: fileId)?.name, scenario.landed ? "renamed.mkv" : "original.mkv")
            XCTAssertEqual(drive.renameCallsForTest, 1)
            let reloaded = ReversibleWalStore(storageURL: url)
            XCTAssertEqual(reloaded.find(taskId: "write-state", actionId: "rename"), row)
            do {
                _ = try await tx.rename(action: "rename", id: fileId, parent: "0", name: "renamed.mkv")
                XCTFail("未核实日志不能直接重新写入")
            } catch { }
            XCTAssertEqual(drive.renameCallsForTest, 1)
            XCTAssertEqual(wal.rows(taskId: "write-state").count, 1)
        }
    }

    func testOnlyExplicitGuangyaRenameRefusalCanBeRetriedWithoutReconciliation() async throws {
        for afterWrite in [false, true] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("explicit-refusal-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let wal = ReversibleWalStore(storageURL: url)
            let drive = InMemoryCloudDrive(kind: .guangya, rootId: "")
            let fileId = drive.seedFile(id: "video", parentId: "", name: "original.mkv", size: 100)
            let refused = DriveError.rateLimited(code: 127, message: "操作过于频繁")
            if afterWrite { drive.listErrorAfterRenameForTest = refused }
            else { drive.renameErrorBeforeWriteForTest = refused }
            let tx = ReversibleTransaction(taskId: "refusal", drive: drive, wal: wal)
            do {
                _ = try await tx.rename(action: "rename", id: fileId, parent: "", name: "renamed.mkv")
                XCTFail("模拟限流应上报")
            } catch { }
            XCTAssertEqual(wal.find(taskId: "refusal", actionId: "rename")?.state, afterWrite ? "uncertain" : "not_applied")
            XCTAssertEqual(wal.find(taskId: "refusal", actionId: "rename")?.before?.name, "original.mkv")
            XCTAssertEqual(drive.renameCallsForTest, 1)
            drive.renameErrorBeforeWriteForTest = nil
            drive.listErrorAfterRenameForTest = nil
            if afterWrite {
                do {
                    _ = try await tx.rename(action: "rename", id: fileId, parent: "", name: "renamed.mkv")
                    XCTFail("写后限流仍应等待核实")
                } catch { }
                XCTAssertEqual(drive.renameCallsForTest, 1)
            } else {
                _ = try await tx.rename(action: "rename", id: fileId, parent: "", name: "renamed.mkv")
                XCTAssertEqual(drive.renameCallsForTest, 2)
                XCTAssertEqual(wal.find(taskId: "refusal", actionId: "rename")?.before?.name, "original.mkv")
                XCTAssertEqual(wal.find(taskId: "refusal", actionId: "rename")?.state, "applied")
            }
        }
    }

    func testRetryDoesNotReplaceOriginalSourceSnapshotAfterExternalModification() async throws {
        for operation in ["rename", "move", "batch"] {
            for changedField in ["name", "size", "etag", "md5"] {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("retry-source-\(UUID().uuidString).json")
                defer { try? FileManager.default.removeItem(at: url) }
                let wal = ReversibleWalStore(storageURL: url)
                let drive = InMemoryCloudDrive()
                let dest = drive.seedDir(id: "dest", parentId: "0", name: "Dest")
                let fileId = drive.seedFile(id: "video", parentId: "0", name: "original.mkv", size: 100,
                    contentHash: String(repeating: "a", count: 32), hashAlgorithm: "MD5")
                let companion = drive.seedFile(id: "other", parentId: "0", name: "other.mkv", size: 200)
                let listing = try await drive.list(folderId: "0")
                let original = RemoteSnapshot.from(try XCTUnwrap(listing.first { $0.fileId == fileId }), parent: "0")
                let row = try wal.prepare(taskId: "retry-source", accountId: drive.accountId, actionId: "one", operation: operation == "rename" ? "rename" : "move",
                    before: original, after: operation == "rename" ? original.with(name: "renamed.mkv") : original.with(parent: dest))
                try wal.change(row, state: "not_applied")
                if operation == "batch" {
                    let other = RemoteSnapshot.from(try XCTUnwrap(listing.first { $0.fileId == companion }), parent: "0")
                    let otherRow = try wal.prepare(taskId: "retry-source", accountId: drive.accountId, actionId: "two", operation: "move", before: other, after: other.with(parent: dest))
                    try wal.change(otherRow, state: "not_applied")
                }
                drive.mutateNodeForTest(id: fileId) { node in
                    switch changedField {
                    case "name": node.name = "externally-renamed.mkv"
                    case "size": node.size = 101
                    case "etag": node.etag = "changed-etag"
                    default: node.contentHash = String(repeating: "b", count: 32)
                    }
                }
                let tx = ReversibleTransaction(taskId: "retry-source", drive: drive, wal: wal)
                do {
                    switch operation {
                    case "rename": _ = try await tx.rename(action: "one", id: fileId, parent: "0", name: "renamed.mkv")
                    case "move": _ = try await tx.move(action: "one", id: fileId, parent: "0", dest: dest)
                    default: _ = try await tx.moveBatch(items: [BatchMoveItem(action: "one", id: fileId, parent: "0"), BatchMoveItem(action: "two", id: companion, parent: "0")], dest: dest)
                    }
                    XCTFail("等待重试期间改动了\(changedField)，必须在发送请求前拒绝")
                } catch { }
                XCTAssertEqual(drive.renameCallsForTest, 0)
                XCTAssertEqual(drive.moveCallsForTest, 0)
                XCTAssertEqual(drive.node(id: fileId)?.parentId, "0")
                XCTAssertEqual(drive.node(id: companion)?.parentId, "0")
                XCTAssertEqual(wal.find(taskId: "retry-source", actionId: "one")?.before, original)
                XCTAssertEqual(wal.find(taskId: "retry-source", actionId: "one")?.state, "not_applied")
            }
        }
    }

    func testBatchMoveDoesNotConfirmAnObjectThatChangedDuringWrite() async throws {
        let changes: [(inout InMemoryCloudDrive.Node) -> Void] = [
            { $0.size += 1 },
            { $0.isDir = true },
            { $0.etag = "changed-after-move" },
            { $0.contentHash = String(repeating: "b", count: 32) },
        ]
        for change in changes {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("batch-changed-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let wal = ReversibleWalStore(storageURL: url)
            let drive = InMemoryCloudDrive()
            let dest = drive.seedDir(id: "dest", parentId: "0", name: "Dest")
            let one = drive.seedFile(id: "one", parentId: "0", name: "one.mkv", size: 100, contentHash: String(repeating: "a", count: 32), hashAlgorithm: "MD5")
            let two = drive.seedFile(id: "two", parentId: "0", name: "two.mkv", size: 200, contentHash: String(repeating: "a", count: 32), hashAlgorithm: "MD5")
            drive.moveMutationForTest = change
            let tx = ReversibleTransaction(taskId: "batch-changed", drive: drive, wal: wal)
            do {
                _ = try await tx.moveBatch(items: [BatchMoveItem(action: "one", id: one, parent: "0"), BatchMoveItem(action: "two", id: two, parent: "0")], dest: dest)
                XCTFail("已变更的移动结果不能标为成功")
            } catch { }
            XCTAssertEqual(wal.find(taskId: "batch-changed", actionId: "one")?.state, "uncertain")
            XCTAssertEqual(wal.find(taskId: "batch-changed", actionId: "two")?.state, "uncertain")
            XCTAssertEqual(wal.find(taskId: "batch-changed", actionId: "one")?.before?.size, 100)
            XCTAssertEqual(wal.find(taskId: "batch-changed", actionId: "two")?.before?.size, 200)
            XCTAssertEqual(drive.moveCallsForTest, 2, "事务层不自动重发移动")
        }
    }

    func testCancellationBeforeWriteKeepsNotAppliedWithoutSendingRequest() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cancel-before-write-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive()
        let fileId = drive.seedFile(id: "video", parentId: "0", name: "original.mkv", size: 100)
        let tx = ReversibleTransaction(taskId: "cancel-before-write", drive: drive, wal: wal, cancellationCheck: { true })
        do {
            _ = try await tx.rename(action: "rename", id: fileId, parent: "0", name: "renamed.mkv")
            XCTFail("发送前取消应阻止写请求")
        } catch { }
        XCTAssertEqual(wal.find(taskId: "cancel-before-write", actionId: "rename")?.state, "not_applied")
        XCTAssertEqual(drive.node(id: fileId)?.name, "original.mkv")
        XCTAssertEqual(drive.renameCallsForTest, 0)
    }

    private final class ArtworkTestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var ticks: UInt64 = 0

        func now() -> UInt64 { lock.withLock { ticks } }

        func advance(ms: UInt64) { lock.withLock { ticks += ms * 1_000_000 } }
    }

    private actor TimedArtworkDrive: CloudDrive {
        enum Scenario: Sendable { case alreadyThere, directoryFallback, truncated, refused, uploadFailed }

        nonisolated let kind: ProviderKind = .guangya
        nonisolated let accountId = "test-private-account"
        nonisolated let capabilities = DriveCapabilities(supportsUploadedEntryLookup: true)
        private let clock: ArtworkTestClock
        private let scenarios: [String: Scenario]
        private var entries: [String: CloudEntry] = [:]
        private(set) var calls: [String] = []

        init(clock: ArtworkTestClock, scenarios: [String: Scenario]) {
            self.clock = clock
            self.scenarios = scenarios
        }

        func list(folderId: String) async throws -> [CloudEntry] {
            calls.append("list")
            clock.advance(ms: 13)
            return entries.values.filter { $0.parentFileId == folderId }
        }

        func uniqueEntry(parentId: String, name: String) async throws -> CloudEntry? {
            calls.append("target")
            clock.advance(ms: 3)
            if scenarios[name] == .alreadyThere {
                return CloudEntry(fileId: "test-existing", fileName: name, isDir: false, size: 3, parentFileId: parentId)
            }
            return entries[name]
        }

        func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt {
            calls.append("upload")
            clock.advance(ms: 7)
            if scenarios[name] == .refused { return .alreadyExists }
            if scenarios[name] == .uploadFailed { throw DriveError.network("test upload interrupted") }
            let size = Int64(data.count) - (scenarios[name] == .truncated ? 1 : 0)
            let id = "test-file-\(entries.count)"
            let entry = CloudEntry(fileId: id, fileName: name, isDir: false, size: size, parentFileId: parentId)
            entries[name] = entry
            return .created(fileId: id)
        }

        func uploadedEntry(fileId: String, parentId: String, name: String) async throws -> CloudEntry? {
            calls.append("receipt")
            clock.advance(ms: 11)
            return scenarios[name] == .directoryFallback ? nil : entries[name]
        }

        func rename(fileId: String, newName: String) async throws -> String { throw DriveError.unsupported("unexpected rename") }
        func mkdir(parentId: String, name: String) async throws -> String { throw DriveError.unsupported("unexpected mkdir") }
        func move(fileId: String, destParentId: String) async throws -> String { throw DriveError.unsupported("unexpected move") }
    }

    private func timedArtworkUpload(_ action: PlanAction, tx: ReversibleTransaction, bytes: () async throws -> Data) async throws -> Bool {
        try await ExecutionMetrics.$artworkKind.withValue(.init(action: action)) {
            try await tx.upload(action: action.id, parent: "test-private-folder", name: action.newName, bytes: bytes)
        }
    }

    func testScrapeMetricsSeparateNfoAndThumbnailTimingsAndDoNotCountReplayAsNewWrite() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let clock = ArtworkTestClock()
        let metrics = ExecutionMetrics(now: { clock.now() })
        let nfo = makeAction(id: "nfo", op: "artwork", newName: "test-private-title.nfo", kind: "episode_nfo", episode: 1)
        let thumb = makeAction(id: "thumb", op: "artwork", newName: "test-private-title-thumb.jpg", kind: "image", episode: 1)
        let metadata = makeAction(id: "meta", op: "artwork", newName: "poster.jpg", kind: "image", episode: 1)
        XCTAssertEqual(ExecutionMetrics.ArtworkKind(action: metadata), .other)
        let drive = TimedArtworkDrive(clock: clock, scenarios: [thumb.newName: .directoryFallback])
        let wal = ReversibleWalStore(storageURL: url)
        let tx = ReversibleTransaction(taskId: "test-attempt", drive: drive, wal: wal)
        try await ExecutionMetrics.$current.withValue(metrics) {
            for action in [nfo, thumb] {
                let created = try await timedArtworkUpload(action, tx: tx) {
                    clock.advance(ms: 5)
                    return Data("abc".utf8)
                }
                XCTAssertTrue(created)
            }
            let replay = try await timedArtworkUpload(nfo, tx: tx) {
                XCTFail("已核实的 WAL 回放不重新准备或上传")
                return Data()
            }
            XCTAssertTrue(replay)
        }
        metrics.record(.artwork, since: 0)
        let message = metrics.summary()
        XCTAssertTrue(message.contains("刮削 74ms · 总耗时 74ms"), message)
        XCTAssertTrue(message.contains("单集 NFO〔事务 2 次/42ms（确认新写 1、已存在 0、沿用回执 1"), message)
        XCTAssertTrue(message.contains("写前查目录 2 次/6ms，素材准备 1 次/5ms，上传调用 1 次/7ms，写后回读核验 1 次/11ms"), message)
        XCTAssertTrue(message.contains("单集缩略图〔事务 1 次/32ms（确认新写 1"), message)
        XCTAssertTrue(message.contains("写后回读核验 1 次/14ms"), message)
        XCTAssertFalse(message.contains("test-private"), message)
        let calls = await drive.calls
        XCTAssertEqual(calls, ["target", "target", "upload", "receipt", "target", "target", "upload", "receipt", "target", "list"])
        XCTAssertEqual(wal.rows(taskId: tx.taskId).map(\.state), ["applied", "applied"])
    }

    func testScrapeMetricsCountSkippedCancelledAndUnverifiedWithoutInflatingUploads() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let clock = ArtworkTestClock()
        let metrics = ExecutionMetrics(now: { clock.now() })
        let wal = ReversibleWalStore(storageURL: url)
        let drive = TimedArtworkDrive(clock: clock, scenarios: [
            "existing.nfo": .alreadyThere, "short-thumb.jpg": .truncated,
            "race-thumb.jpg": .refused, "lost-thumb.jpg": .uploadFailed
        ])
        let tx = ReversibleTransaction(taskId: "test-outcomes", drive: drive, wal: wal)
        try await ExecutionMetrics.$current.withValue(metrics) {
            let existing = makeAction(id: "existing", op: "artwork", newName: "existing.nfo", kind: "episode_nfo", episode: 1)
            let skipped = try await timedArtworkUpload(existing, tx: tx) {
                XCTFail("已有文件不准备素材"); return Data()
            }
            XCTAssertFalse(skipped)

            for (file, error) in [("missing", ArtworkUnavailableError("test missing") as Error), ("cancel", CancellationError() as Error)] {
                let action = makeAction(id: file, op: "artwork", newName: file + ".nfo", kind: "episode_nfo", episode: 1)
                do {
                    _ = try await timedArtworkUpload(action, tx: tx) {
                        clock.advance(ms: 5)
                        throw error
                    }
                    XCTFail("应保留原异常")
                } catch {
                    XCTAssertEqual(error is CancellationError, file == "cancel")
                    XCTAssertEqual(error is ArtworkUnavailableError, file == "missing")
                }
                XCTAssertNil(wal.find(taskId: tx.taskId, actionId: file))
            }

            for file in ["short", "race", "lost"] {
                let action = makeAction(id: file, op: "artwork", newName: file + "-thumb.jpg", kind: "image", episode: 1)
                do {
                    let created = try await timedArtworkUpload(action, tx: tx) {
                        clock.advance(ms: 5)
                        return Data("abc".utf8)
                    }
                    XCTAssertEqual(file, "race")
                    XCTAssertFalse(created)
                } catch { XCTAssertNotEqual(file, "race") }
                XCTAssertEqual(wal.find(taskId: tx.taskId, actionId: file)?.state, file == "race" ? "skipped" : "uncertain")
            }
        }
        let message = metrics.summary()
        XCTAssertTrue(message.contains("单集 NFO〔事务 3 次/19ms（确认新写 0、已存在 1、沿用回执 0、无素材 1、异常或待核实 0、已取消 1）"), message)
        XCTAssertTrue(message.contains("写前查目录 3 次/9ms，素材准备 2 次/10ms，上传调用 0 次/0ms，写后回读核验 0 次/0ms"), message)
        XCTAssertTrue(message.contains("单集缩略图〔事务 3 次/65ms（确认新写 0、已存在 1、沿用回执 0、无素材 0、异常或待核实 2、已取消 0）"), message)
        XCTAssertTrue(message.contains("写前查目录 6 次/18ms，素材准备 3 次/15ms，上传调用 3 次/21ms，写后回读核验 1 次/11ms"), message)
    }

    func testScrapeMetricsKeepOverlapDistinctFromWallTimeAndIsolateAttempts() async {
        let clock = ArtworkTestClock()
        let first = ExecutionMetrics(now: { clock.now() })
        let second = ExecutionMetrics(now: { clock.now() })
        let idle = ExecutionMetrics(now: { clock.now() })
        await ExecutionMetrics.$current.withValue(first) {
            await ExecutionMetrics.$artworkKind.withValue(.episodeNfo) {
                let overlapping = ExecutionMetrics.startArtwork()
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        XCTAssertTrue(ExecutionMetrics.current === first)
                        let child = ExecutionMetrics.startArtwork()
                        ExecutionMetrics.$current.withValue(second) {
                            ExecutionMetrics.$artworkKind.withValue(.episodeThumbnail) {
                                let separate = ExecutionMetrics.startArtwork()
                                clock.advance(ms: 6)
                                separate?.finish(.preparation)
                                separate?.finish(.noAsset)
                            }
                        }
                        clock.advance(ms: 4)
                        child?.finish(.preparation)
                        child?.finish(.written)
                    }
                }
                overlapping?.finish(.preparation)
                overlapping?.finish(.written)
            }
        }
        first.record(.artwork, since: 0)
        let a = first.summary(), b = second.summary()
        XCTAssertTrue(a.contains("刮削 10ms · 总耗时 10ms"), a)
        XCTAssertTrue(a.contains("各次累计可重叠"), a)
        XCTAssertTrue(a.contains("单集 NFO〔事务 2 次/20ms"), a)
        XCTAssertTrue(a.contains("素材准备 2 次/20ms"), a)
        XCTAssertFalse(a.contains("单集缩略图"), a)
        XCTAssertTrue(b.contains("单集缩略图〔事务 1 次/6ms"), b)
        XCTAssertFalse(b.contains("单集 NFO"), b)
        XCTAssertNil(ExecutionMetrics.startArtwork())
        XCTAssertFalse(idle.summary().contains("刮削分段"))
    }

    func testSameNamedCloudArtworkIsCheckedBeforeAnyWrite() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive()
        let tx = ReversibleTransaction(taskId: "artwork-check", drive: drive, wal: wal)
        for name in ["poster.jpg", "season02-poster.jpg", "fanart.jpg", "clearlogo.png", "Show.S01E02.nfo"] {
            let first = drive.seedFile(parentId: "0", name: name)
            let written = try await tx.upload(action: "keep-" + name, parent: "0", name: name) {
                XCTFail("已有素材应直接保留"); return Data()
            }
            XCTAssertFalse(written)
            let second = drive.seedFile(parentId: "0", name: name)
            for replace in [false, true] {
                do {
                    _ = try await tx.upload(action: "\(name)-\(replace)", parent: "0", name: name, replaceExisting: replace) {
                        XCTFail("同名对象不唯一时不能准备写入"); return Data()
                    }
                    XCTFail("应拒绝歧义目标")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("多个同名"), error.localizedDescription)
                }
            }
            XCTAssertEqual(drive.node(id: first)?.parentId, "0")
            XCTAssertEqual(drive.node(id: second)?.parentId, "0")
        }
    }

    func testFullScrapeBacksUpSingleExistingPosterBeforeUpdatingIt() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive()
        let original = drive.seedFile(parentId: "0", name: "poster.jpg", size: 3, data: Data("old".utf8))
        let tx = ReversibleTransaction(taskId: "poster-update", drive: drive, wal: wal)
        let written = try await tx.upload(action: "poster", parent: "0", name: "poster.jpg", replaceExisting: true) {
            Data("new".utf8)
        }
        XCTAssertTrue(written)
        let backup = try XCTUnwrap(wal.find(taskId: "poster-update", actionId: "poster:backup"))
        XCTAssertEqual(backup.state, "applied")
        XCTAssertEqual(drive.node(id: original)?.parentId, backup.after?.parent)
        XCTAssertEqual(drive.node(id: original)?.data, Data("old".utf8))
        let current = try await drive.uniqueEntry(parentId: "0", name: "poster.jpg")
        XCTAssertEqual(drive.node(id: try XCTUnwrap(current?.fileId))?.data, Data("new".utf8))
    }

    func testOrdinaryUploadAndRenameUseThreeAndTwoDirectoryReads() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive()
        let tx = ReversibleTransaction(taskId: "reads", drive: drive, wal: wal)
        let uploaded = try await tx.upload(action: "asset", parent: "0", name: "asset.nfo") { Data("asset".utf8) }
        XCTAssertTrue(uploaded)
        XCTAssertEqual(drive.listCalls, 3)
        let fileId = drive.seedFile(parentId: "0", name: "old.mkv")
        _ = try await tx.rename(action: "rename", id: fileId, parent: "0", name: "new.mkv")
        XCTAssertEqual(drive.listCalls, 5)
    }

    func testWebDAVUploadRefusalNeverRecordsAnotherClientsFileAsCreated() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive(kind: .webdav, rootId: "/")
        drive.uploadRaceForTest = true
        let tx = ReversibleTransaction(taskId: "collision", drive: drive, wal: wal)
        let content = Data("identical NFO".utf8)
        let uploaded = try await tx.upload(action: "asset", parent: "/", name: "asset.nfo") { content }
        XCTAssertFalse(uploaded)
        XCTAssertEqual(wal.find(taskId: "collision", actionId: "asset")?.state, "skipped")
        _ = try await tx.undo()
        XCTAssertEqual(drive.node(id: "/asset.nfo")?.data, content)
    }

    func testUploadConflictAfterBackupPreservesBackupOnRetry() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive(kind: .webdav, rootId: "/")
        let originalId = drive.seedFile(id: "original", parentId: "/", name: "asset.nfo")
        drive.uploadRaceForTest = true
        let tx = ReversibleTransaction(taskId: "replace", drive: drive, wal: wal)
        do {
            _ = try await tx.upload(action: "asset", parent: "/", name: "asset.nfo", replaceExisting: true) { Data("new".utf8) }
            XCTFail("替换遇到同名拒绝应报告冲突")
        } catch { }
        let backup = try XCTUnwrap(wal.find(taskId: "replace", actionId: "asset:backup"))
        XCTAssertEqual(backup.state, "applied")
        XCTAssertEqual(wal.find(taskId: "replace", actionId: "asset")?.state, "not_applied")

        let retry = ReversibleTransaction(taskId: "replacement-retry", drive: drive, wal: wal, priorBackups: [backup.actionId: backup])
        do {
            _ = try await retry.upload(action: "asset", parent: "/", name: "asset.nfo", replaceExisting: true) { Data("new".utf8) }
            XCTFail("已有备份时不能再次把其他客户端的文件移走")
        } catch { }
        XCTAssertEqual(drive.node(id: originalId)?.parentId, backup.after?.parent)
        XCTAssertNotNil(drive.node(id: "/asset.nfo"))
        XCTAssertTrue(wal.rows(taskId: "replacement-retry").isEmpty)
    }

    func testInterruptedWebDAVUploadWithMatchingDigestRemainsUncertainInBothChecks() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let originalWal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive(kind: .webdav, rootId: "/")
        let content = Data("abc".utf8)
        let digest = "900150983cd24fb0d6963f7d28e17f72"
        drive.seedFile(id: "/asset.nfo", parentId: "/", name: "asset.nfo", size: Int64(content.count),
                       contentHash: digest, hashAlgorithm: "MD5", data: content)
        _ = try originalWal.prepare(taskId: "interrupted", accountId: drive.accountId, actionId: "asset", operation: "upload",
            before: nil, after: RemoteSnapshot(id: "", parent: "/", name: "asset.nfo", directory: false,
                                                size: Int64(content.count), contentMD5: digest))
        let wal = ReversibleWalStore(storageURL: url)
        let automatic = await JournalReconciler.reconcileForwardAutomatically(taskId: "interrupted", drive: drive, wal: wal)
        let manual = await JournalReconciler.reconcileReversibleWal(taskId: "interrupted", drive: drive, wal: wal)
        XCTAssertEqual(automatic.stillUncertain, 1)
        XCTAssertEqual(manual.stillUncertain, 1)
        XCTAssertTrue(wal.hasUncertain(taskId: "interrupted"))
    }

    @MainActor
    func testPendingPosterCanBeKeptWithoutClaimingItForUndo() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let journalURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: journalURL)
        }
        let wal = ReversibleWalStore(storageURL: url)
        let journal = OperationJournal(storageURL: journalURL)
        let drive = InMemoryCloudDrive()
        let data = Data("abc".utf8)
        let digest = "900150983cd24fb0d6963f7d28e17f72"
        let fileId = drive.seedFile(id: "foreign", parentId: "0", name: "poster.jpg", size: 3,
                                  contentHash: digest, hashAlgorithm: "MD5", data: data)
        let row = try wal.prepare(taskId: "poster-resume", accountId: drive.accountId, actionId: "poster", operation: "upload",
            before: nil, after: RemoteSnapshot(id: "receipt", parent: "0", name: "poster.jpg", directory: false,
                                               size: 3, contentMD5: digest))
        try wal.change(row, state: "uncertain", mayStillComplete: true)
        let display = journal.prepare(runId: row.taskId, actionId: row.actionId, op: "artwork", fileId: nil,
                                     parentId: "0", destParentId: "0", oldName: "", newName: "poster.jpg")
        journal.markUncertain(rowId: display.id, error: "上传结果待核实")
        XCTAssertEqual(JournalReconciler.pendingActionCount(journal: journal.uncertainRows(), wal: wal.uncertainRecords()), 1)
        let other = JournalRow(runId: "another-attempt", actionId: row.actionId, op: "artwork", fileId: nil,
                               parentId: "0", destParentId: "0", oldName: "", newName: "poster.jpg")
        XCTAssertEqual(JournalReconciler.pendingActionCount(journal: [display, other], wal: wal.uncertainRecords()), 2)

        let report = await JournalReconciler.reconcileTask(taskId: row.taskId, drive: drive, journal: journal, wal: wal)
        XCTAssertEqual(report.confirmedApplied, 0)
        XCTAssertEqual(report.stillUncertain, 1)
        XCTAssertTrue(report.entries.first?.detail.contains("ID 与上传回执不同") == true)
        XCTAssertEqual(journal.rows(forRunId: row.taskId).first?.status, .uncertain)
        let reloadedRecord = ReversibleWalStore(storageURL: url).find(taskId: row.taskId, actionId: row.actionId)
        XCTAssertEqual(reloadedRecord?.error, report.entries.first?.detail)
        XCTAssertEqual(reloadedRecord?.after?.id, "receipt")
        XCTAssertEqual(reloadedRecord?.state, "uncertain")

        let pending = try XCTUnwrap(wal.find(taskId: row.taskId, actionId: row.actionId))
        drive.mutateNodeForTest(id: fileId) { $0.contentHash = String(repeating: "f", count: 32) }
        try await JournalReconciler.keepExistingUpload(pending, drive: drive, relatedTaskIds: [], journal: journal, wal: wal)
        XCTAssertFalse(wal.hasUncertain(taskId: row.taskId))
        XCTAssertEqual(wal.find(taskId: row.taskId, actionId: row.actionId)?.state, "skipped")
        XCTAssertEqual(journal.rows(forRunId: row.taskId).first?.status, .skipped)
        try await ReversibleTransaction(taskId: row.taskId, drive: drive, wal: wal).undo()
        XCTAssertEqual(drive.node(id: fileId)?.data, data)
        XCTAssertEqual(drive.moveCallsForTest, 0)
        XCTAssertTrue(drive.trashedIds.isEmpty)
    }

    @MainActor
    func testManualVerificationLeavesAnotherTaskWithTheSameActionIdUntouched() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wal = ReversibleWalStore(storageURL: dir.appendingPathComponent("wal.json"))
        let journal = OperationJournal(storageURL: dir.appendingPathComponent("journal.json"))
        let first = InMemoryCloudDrive(accountId: "first-account")
        let second = InMemoryCloudDrive(accountId: "second-account")
        for (taskId, drive) in [("current", first), ("paused", second)] {
            let file = drive.seedFile(id: "shared-file-id", parentId: "0", name: "renamed.mkv")
            let target = RemoteSnapshot(id: file, parent: "0", name: "renamed.mkv", directory: false, size: 1024)
            let row = try wal.prepare(taskId: taskId, accountId: drive.accountId, actionId: "shared-action", operation: "rename",
                                      before: target.with(name: "old.mkv"), after: target)
            try wal.change(row, state: "uncertain")
            _ = journal.prepare(runId: taskId, actionId: row.actionId, op: "rename", fileId: file,
                                parentId: "0", destParentId: "0", oldName: "old.mkv", newName: "renamed.mkv")
        }
        let pending = JournalReconciler.pendingTasks(journal: journal.uncertainRows(), wal: wal.uncertainRecords())
        XCTAssertEqual(pending, [.init(id: "current", actionCount: 1), .init(id: "paused", actionCount: 1)])

        let report = await JournalReconciler.reconcileTask(taskId: "current", drive: first, journal: journal, wal: wal)
        XCTAssertEqual(report.confirmedApplied, 1)
        XCTAssertFalse(wal.hasUncertain(taskId: "current"))
        XCTAssertTrue(wal.hasUncertain(taskId: "paused"))
        XCTAssertEqual(journal.rows(forRunId: "paused").first?.status, .prepared)
        XCTAssertEqual(second.listCalls, 0)
        XCTAssertEqual(JournalReconciler.pendingTasks(journal: journal.uncertainRows(), wal: wal.uncertainRecords()),
                       [.init(id: "paused", actionCount: 1)])
    }

    @MainActor
    func testReloaded123UploadWithoutReceiptCanBeSkippedAndKeepsBackupGuard() async throws {
        for state in ["prepared", "uncertain", "prior-backup"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("wal.json")
            let journalURL = dir.appendingPathComponent("journal.json")
            let original = ReversibleWalStore(storageURL: url)
            let drive = InMemoryCloudDrive()
            let bytes = Data("existing poster".utf8)
            let fileId = drive.seedFile(id: "existing", parentId: "0", name: "poster.jpg", size: Int64(bytes.count), data: bytes)
            let desired = RemoteSnapshot(id: "", parent: "0", name: "poster.jpg", directory: false, size: 3)
            let row = try original.prepare(taskId: "legacy", accountId: drive.accountId, actionId: "poster", operation: "upload",
                                           before: nil, after: desired)
            if state != "prepared" { try original.change(row, state: "uncertain") }
            if state == "prior-backup" {
                let backup = try original.prepare(taskId: "previous", accountId: drive.accountId, actionId: "poster:backup", operation: "backup",
                                                  before: desired, after: desired.with(parent: "backup"))
                try original.change(backup, state: "applied")
            }
            let journal = OperationJournal(storageURL: journalURL)
            _ = journal.prepare(runId: row.taskId, actionId: row.actionId, op: "artwork", fileId: nil, parentId: "0",
                                destParentId: "0", oldName: "", newName: "poster.jpg")
            let reloaded = ReversibleWalStore(storageURL: url)
            let report = await JournalReconciler.reconcileTask(taskId: row.taskId, drive: drive, journal: journal, wal: reloaded)
            XCTAssertEqual(report.stillUncertain, 1)
            XCTAssertEqual(report.confirmedApplied, 0)
            XCTAssertEqual(report.confirmedNotApplied, 0)

            let names = [row.actionId: "poster.jpg"]
            let related: Set<String> = ["previous"]
            let candidate = reloaded.existingUploadCandidate(taskId: row.taskId, accountId: drive.accountId,
                                                            artworkNames: names, relatedTaskIds: related)
            if state == "prior-backup" {
                XCTAssertNil(candidate)
                let pending = try XCTUnwrap(reloaded.find(taskId: row.taskId, actionId: row.actionId))
                do {
                    try await JournalReconciler.keepExistingUpload(pending, drive: drive, relatedTaskIds: related, journal: journal, wal: reloaded)
                    XCTFail("旧尝试中的覆盖备份仍应拦截跳过")
                } catch { XCTAssertTrue(reloaded.hasUncertain(taskId: row.taskId)) }
                continue
            }
            let pending = try XCTUnwrap(candidate)
            XCTAssertNil(pending.mayStillComplete)
            XCTAssertNil(reloaded.existingUploadCandidate(taskId: row.taskId, accountId: "other", artworkNames: names, relatedTaskIds: related))
            try await JournalReconciler.keepExistingUpload(pending, drive: drive, relatedTaskIds: related, journal: journal, wal: reloaded)
            let afterRestart = ReversibleWalStore(storageURL: url)
            XCTAssertFalse(afterRestart.hasUncertain(taskId: row.taskId))
            XCTAssertEqual(afterRestart.find(taskId: row.taskId, actionId: row.actionId)?.state, "skipped")
            XCTAssertEqual(OperationJournal(storageURL: journalURL).rows(forRunId: row.taskId).first?.status, .skipped)
            try await ReversibleTransaction(taskId: row.taskId, drive: drive, wal: afterRestart).undo()
            XCTAssertEqual(drive.node(id: fileId)?.data, bytes)
            XCTAssertEqual(drive.moveCallsForTest, 0)
        }
    }

    func testMissingOnly123ContinuesAcross77MatchingFilesWithWrongReceiptIds() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive()
        drive.mismatchedUploadReceiptForTest = true
        let tx = ReversibleTransaction(taskId: "series", drive: drive, wal: wal)
        let names = ["fanart.jpg"] + (1...38).flatMap { ["episode-\($0).nfo", "episode-\($0)-thumb.jpg"] }
        for name in names {
            let created = try await tx.upload(action: name, parent: "0", name: name) { Data(name.utf8) }
            XCTAssertFalse(created, name)
        }
        XCTAssertEqual(drive.listCalls, 77 * 3)
        let reloaded = ReversibleWalStore(storageURL: url)
        XCTAssertFalse(reloaded.hasUncertain(taskId: "series"))
        let rows = reloaded.rows(taskId: "series")
        XCTAssertEqual(rows.count, 77)
        XCTAssertTrue(rows.allSatisfy { $0.state == "skipped" && $0.after?.id == "" })
        try await ReversibleTransaction(taskId: "series", drive: drive, wal: reloaded).undo()
        XCTAssertEqual(drive.moveCallsForTest, 0)
        let present = try await drive.list(folderId: "0")
        XCTAssertEqual(Set(present.map(\.fileName)), Set(names))
    }

    @MainActor
    func test123ReconciliationRetainsMatchingArtworkOnlyWithOriginalApprovalAndNoBackup() async throws {
        let digest = "900150983cd24fb0d6963f7d28e17f72"
        for scenario in ["after-upload", "legacy", "missing-digest", "changed", "duplicate", "overwrite", "prior-backup"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("wal.json")
            let wal = ReversibleWalStore(storageURL: url)
            let journal = OperationJournal(storageURL: dir.appendingPathComponent("journal.json"))
            let drive = InMemoryCloudDrive()
            let remoteDigest = scenario == "changed" ? String(repeating: "f", count: 32) : digest
            drive.seedFile(id: "other-id", parentId: "0", name: "fanart.jpg", size: 3,
                           contentHash: scenario == "missing-digest" ? nil : remoteDigest, hashAlgorithm: "MD5")
            if scenario == "duplicate" { drive.seedFile(parentId: "0", name: "FANART.jpg", size: 3, contentHash: digest, hashAlgorithm: "MD5") }
            let target = RemoteSnapshot(id: "old-receipt", parent: "0", name: "fanart.jpg", directory: false, size: 3, contentMD5: digest)
            let row = try wal.prepare(taskId: "run", accountId: drive.accountId, actionId: "fanart", operation: "upload", before: nil, after: target)
            try wal.change(row, state: "uncertain", mayStillComplete: scenario == "legacy" ? nil : true)
            if scenario == "prior-backup" {
                let backup = try wal.prepare(taskId: "previous", accountId: drive.accountId, actionId: "fanart:backup", operation: "backup",
                                             before: target, after: target.with(parent: "backup"))
                try wal.change(backup, state: "applied")
            }
            _ = journal.prepare(runId: "run", actionId: "fanart", op: "artwork", fileId: nil, parentId: "0",
                                destParentId: "0", oldName: "", newName: "fanart.jpg")
            let approval: JournalReconciler.MatchingArtworkRetention? = scenario == "overwrite" ? nil
                : .init(taskId: "run", artworkNames: ["fanart": "fanart.jpg"], relatedTaskIds: ["previous"])
            let report = await JournalReconciler.reconcileTask(taskId: "run", drive: drive, journal: journal,
                                                               wal: wal, matchingArtwork: approval)
            let shouldRetain = scenario == "after-upload" || scenario == "legacy"
            XCTAssertEqual(report.confirmedApplied, 0, scenario)
            XCTAssertEqual(report.confirmedRetained, shouldRetain ? 1 : 0, scenario)
            XCTAssertEqual(report.stillUncertain, shouldRetain ? 0 : 1, scenario)
            XCTAssertEqual(ReversibleWalStore(storageURL: url).find(taskId: "run", actionId: "fanart")?.state,
                           shouldRetain ? "skipped" : "uncertain", scenario)
            XCTAssertEqual(journal.rows(forRunId: "run").first?.status, shouldRetain ? .skipped : .prepared, scenario)
        }
    }

    func testTruncatedUploadRemainsUncertain() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("upload-wal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive()
        drive.truncateUploadsForTest = true
        let tx = ReversibleTransaction(taskId: "truncated", drive: drive, wal: wal)
        do {
            _ = try await tx.upload(action: "poster", parent: "0", name: "poster.jpg") { Data("image".utf8) }
            XCTFail("截断上传不能标记为成功")
        } catch {
            XCTAssertEqual(wal.find(taskId: "truncated", actionId: "poster")?.state, "uncertain")
            XCTAssertEqual(wal.find(taskId: "truncated", actionId: "poster")?.mayStillComplete, true)
        }
        let report = await JournalReconciler.reconcileReversibleWal(taskId: "truncated", drive: drive, wal: wal)
        XCTAssertEqual(report.stillUncertain, 1)
        XCTAssertEqual(wal.find(taskId: "truncated", actionId: "poster")?.state, "uncertain")
    }

    // MARK: - 4. ReversibleWalStore & ReversibleTransaction 全链路事务与逆序回滚

    func testUndoWithoutAssetChecksumStopsWithoutMovingUnverifiedFiles() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("undo-no-checksum-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive(accountId: "no-checksum")
        let video = drive.seedFile(id: "video", parentId: "0", name: "renamed.mkv")
        let poster = drive.seedFile(id: "poster", parentId: "0", name: "poster.jpg", size: 100, etag: "")
        let entries = try await drive.list(folderId: "0")
        let videoAfter = RemoteSnapshot.from(try XCTUnwrap(entries.first { $0.fileId == video }), parent: "0")
        let rename = try wal.prepare(taskId: "undo", accountId: drive.accountId, actionId: "rename", operation: "rename",
            before: videoAfter.with(name: "original.mkv"), after: videoAfter)
        try wal.change(rename, state: "applied")
        let upload = try wal.prepare(taskId: "undo", accountId: drive.accountId, actionId: "poster", operation: "upload", before: nil,
            after: RemoteSnapshot.from(try XCTUnwrap(entries.first { $0.fileId == poster }), parent: "0"))
        try wal.change(upload, state: "applied")
        let tx = ReversibleTransaction(taskId: "undo", drive: drive, wal: wal)
        do { try await tx.undo(); XCTFail("不能绕过缺失的素材校验信息") }
        catch let choice as UnverifiedAssetsError { XCTAssertEqual(choice.files.map(\.id), [upload.id]) }
        XCTAssertEqual(drive.node(id: poster)?.parentId, "0")
        XCTAssertEqual(drive.node(id: video)?.name, "renamed.mkv")
        XCTAssertEqual(wal.find(taskId: "undo", actionId: "poster")?.state, "applied")
        XCTAssertEqual(wal.find(taskId: "undo", actionId: "rename")?.state, "applied")
        XCTAssertTrue(drive.trashedIds.isEmpty)
    }

    func testRollbackSummaryCountsDurablePartialResultsAndExcludesStash() throws {
        let task = "summary-\(UUID().uuidString)"
        let wal = ReversibleWalStore.shared
        defer { wal.clear(taskId: task) }
        let snapshot = RemoteSnapshot(id: "f", parent: "0", name: "poster.jpg", directory: false, size: 5)
        for (action, operation, state) in [("one", "rename", "reverted"), ("two", "upload", "preserved"),
                                           ("three", "move", "conflict"), ("four", "move", "applied"),
                                           ("stash", "undo_stash", "applied"), ("skip", "upload", "skipped")] {
            let row = try wal.prepare(taskId: task, accountId: "a", actionId: action, operation: operation, before: nil, after: snapshot)
            try wal.change(row, state: state)
        }
        let summary = ExecutionEngine.rollbackSummary(runId: task, errors: ["conflict"])
        XCTAssertEqual(summary.total, 4)
        XCTAssertEqual(summary.undone, 2)
        XCTAssertEqual(summary.preservedAssets, 1)
        XCTAssertEqual(summary.failed, 1)
        let choice = ExecutionEngine.rollbackSummary(runId: task, unverifiedAssets: [UnverifiedAsset(id: "old", actionId: "a", fileName: "poster")])
        XCTAssertEqual(choice.undone, 2)
        XCTAssertEqual(choice.failed, 0)
        XCTAssertEqual(choice.unverifiedAssets.count, 1)
    }

    func testOldRemoteSnapshotDecodesWithoutDigest() throws {
        let old = Data(#"{"id":"f","parent":"0","name":"poster.jpg","directory":false,"size":5}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteSnapshot.self, from: old)
        XCTAssertNil(decoded.contentMD5)
        let next = decoded.with(contentMD5: String(repeating: "a", count: 32)).with(id: "renamed")
        XCTAssertEqual(next.contentMD5, String(repeating: "a", count: 32))
    }

    func testExplicitUnverifiedAssetChoicePreservesAndResumesAfterReload() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("undo-choice-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive(accountId: "asset-choice")
        let poster = drive.seedFile(parentId: "0", name: "poster.jpg", size: 5, etag: "", data: Data("later".utf8))
        let entries = try await drive.list(folderId: "0")
        let entry = try XCTUnwrap(entries.first { $0.fileId == poster })
        let upload = try wal.prepare(taskId: "choice", accountId: drive.accountId, actionId: "poster", operation: "upload", before: nil,
            after: RemoteSnapshot.from(entry, parent: "0"))
        try wal.change(upload, state: "applied")
        let tx = ReversibleTransaction(taskId: "choice", drive: drive, wal: wal)
        try await tx.undo(acceptedUnverifiedAssets: [upload.id])
        let saved = try XCTUnwrap(wal.find(taskId: "choice", actionId: "poster"))
        XCTAssertEqual(saved.state, "preserved")
        XCTAssertNotEqual(saved.undoResult?.parent, "0")
        XCTAssertEqual(drive.node(id: poster)?.parentId, saved.undoResult?.parent)
        XCTAssertEqual(drive.node(id: poster)?.data, Data("later".utf8))
        let count = wal.rows(taskId: "choice").count
        let reloaded = ReversibleWalStore(storageURL: url)
        try await ReversibleTransaction(taskId: "choice", drive: drive, wal: reloaded).undo()
        XCTAssertEqual(reloaded.rows(taskId: "choice").count, count)
        XCTAssertTrue(drive.trashedIds.isEmpty)
    }

    func testUploadPersistsDigestAndMismatchCannotBeApprovedAway() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("undo-hash-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let drive = InMemoryCloudDrive(accountId: "hash-check")
        let tx = ReversibleTransaction(taskId: "hash", drive: drive, wal: wal)
        _ = try await tx.upload(action: "new", parent: "0", name: "new.nfo") { Data("image".utf8) }
        XCTAssertEqual(wal.find(taskId: "hash", actionId: "new")?.after?.contentMD5,
            Insecure.MD5.hash(data: Data("image".utf8)).map { String(format: "%02x", $0) }.joined())
        let bad = drive.seedFile(parentId: "0", name: "poster.jpg", size: 5, etag: "",
            contentHash: String(repeating: "b", count: 32), hashAlgorithm: "MD5")
        let entries = try await drive.list(folderId: "0")
        let entry = try XCTUnwrap(entries.first { $0.fileId == bad })
        let row = try wal.prepare(taskId: "mismatch", accountId: drive.accountId, actionId: "bad", operation: "upload", before: nil,
            after: RemoteSnapshot.from(entry, parent: "0").with(contentMD5: String(repeating: "a", count: 32)))
        try wal.change(row, state: "applied")
        do {
            try await ReversibleTransaction(taskId: "mismatch", drive: drive, wal: wal).undo(acceptedUnverifiedAssets: [row.id])
            XCTFail("已知摘要不一致不能以转存确认绕过")
        } catch let DriveError.invalidInput(message) {
            XCTAssertEqual(message, "素材内容已变化，未撤销：poster.jpg")
        } catch {
            XCTFail("摘要不符应报告明确的素材冲突：\(error)")
        }
        XCTAssertEqual(wal.find(taskId: "mismatch", actionId: "bad")?.state, "conflict")
        XCTAssertEqual(drive.moveCallsForTest, 0)
        XCTAssertEqual(drive.node(id: bad)?.parentId, "0")
        XCTAssertTrue(drive.trashedIds.isEmpty)
    }

    func testReversibleTransactionForwardAndSafeUndoWithBackup() async throws {
        let walURL = FileManager.default.temporaryDirectory.appendingPathComponent("wal_\(UUID().uuidString).json")
        let wal = ReversibleWalStore(storageURL: walURL)
        let drive = InMemoryCloudDrive(kind: .p123, accountId: "acc-rev", rootId: "0")

        let srcDir = drive.seedDir(id: "d_src", parentId: "0", name: "Inbox")
        let videoId = drive.seedFile(id: "f_vid", parentId: srcDir, name: "raw.mkv", size: 2048)
        let oldPosterId = drive.seedFile(id: "f_old_poster", parentId: srcDir, name: "poster.jpg", size: 500, data: Data("OLD_POSTER".utf8))

        let tx = ReversibleTransaction(taskId: "task-rev-1", drive: drive, wal: wal)

        let renamedId = try await tx.rename(action: "act-ren", id: videoId, parent: srcDir, name: "Inception (2010).mkv")
        XCTAssertEqual(drive.node(id: renamedId)?.name, "Inception (2010).mkv")

        let dstDir = try await tx.mkdir(action: "act-mk", parent: "0", name: "Movies")
        XCTAssertNotNil(drive.node(id: dstDir))

        let movedId = try await tx.move(action: "act-mov", id: renamedId, parent: srcDir, dest: dstDir)
        XCTAssertEqual(drive.node(id: movedId)?.parentId, dstDir)

        let uploaded = try await tx.upload(
            action: "act-art",
            parent: srcDir,
            name: "poster.jpg",
            replaceExisting: true,
            backupScope: AssetBackupScope(rootId: "0", workKey: "g1", workLabel: "盗梦空间", locationLabel: "Inbox")
        ) {
            Data("NEW_POSTER_BYTES".utf8)
        }
        XCTAssertTrue(uploaded)
        let srcEntriesAfterUpload = try await drive.list(folderId: srcDir)
        XCTAssertEqual(srcEntriesAfterUpload.first(where: { $0.fileName == "poster.jpg" })?.size, Int64("NEW_POSTER_BYTES".utf8.count))

        let reloadedWal = ReversibleWalStore(storageURL: walURL)
        XCTAssertGreaterThanOrEqual(reloadedWal.rows(taskId: "task-rev-1").count, 4)

        try await tx.undo()

        XCTAssertEqual(drive.node(id: videoId)?.parentId, srcDir)
        XCTAssertEqual(drive.node(id: videoId)?.name, "raw.mkv")
        XCTAssertEqual(drive.node(id: oldPosterId)?.parentId, srcDir)
        XCTAssertEqual(drive.node(id: oldPosterId)?.name, "poster.jpg")
        XCTAssertTrue(drive.trashedIds.isEmpty)
        let rootNames = try await drive.list(folderId: "0").map(\.fileName)
        XCTAssertTrue(rootNames.contains { $0.hasPrefix(".PanScraper.Undo-") })
    }

    func testReversibleTransactionAuditBackupsThrowsWhenBackupMissing() async throws {
        let walURL = FileManager.default.temporaryDirectory.appendingPathComponent("wal_missing_\(UUID().uuidString).json")
        let wal = ReversibleWalStore(storageURL: walURL)
        let drive = InMemoryCloudDrive(kind: .p123, accountId: "acc-rev2", rootId: "0")

        let srcDir = drive.seedDir(id: "d_src", parentId: "0", name: "Show")
        let oldNfo = drive.seedFile(id: "f_nfo", parentId: srcDir, name: "movie.nfo", size: 120)

        let tx = ReversibleTransaction(taskId: "task-miss", drive: drive, wal: wal)
        _ = try await tx.upload(
            action: "act-nfo",
            parent: srcDir,
            name: "movie.nfo",
            replaceExisting: true,
            backupScope: AssetBackupScope(rootId: "0", workKey: "g1", workLabel: "测试电影", locationLabel: "Show")
        ) {
            Data("<movie><title>New</title></movie>".utf8)
        }

        drive.removeSilently(id: oldNfo)

        do {
            try await tx.auditBackups()
            XCTFail("备份缺失时 auditBackups 必须抛出 MissingBackupsError")
        } catch let err as MissingBackupsError {
            XCTAssertEqual(err.files.count, 1)
            XCTAssertEqual(err.files.first?.fileName, "movie.nfo")
        }
    }

    // MARK: - 5. RetentionZoneEngine 保留区移入、恢复、保护期与清理核验

    func testConfirmedRetentionMoveCompletesLocalIntentWithoutAnotherCloudOperation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("retention-confirm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wal = ReversibleWalStore(storageURL: folder.appendingPathComponent("wal.json"))
        let before = RemoteSnapshot(id: "file", parent: "source", name: "video.mkv", directory: false, size: 10)
        let row = try wal.prepare(taskId: "run", accountId: "a", actionId: "move", operation: "retention_move", before: before, after: before.with(parent: "slot"))
        try wal.change(row, state: "applied")
        let intent = RetentionZoneEngine.Record(recordId: "run:move", accountId: "a", provider: "guangya", taskId: "run", actionId: "move",
            workTitle: "Show", category: RetentionZoneEngine.catConfirmed, reason: "duplicate", originalFileId: "file",
            originalParentId: "source", originalPath: "/source/video.mkv", originalName: "video.mkv", size: 10,
            retentionFileId: "", retentionParentId: "slot", retentionPath: "/retention/video.mkv")
        let records = try JSONSerialization.jsonObject(with: JSONEncoder().encode([intent]))
        let registryURL = folder.appendingPathComponent("registry.json")
        try JSONSerialization.data(withJSONObject: ["version": 1, "records": records]).write(to: registryURL)
        let retention = RetentionZoneEngine(registryURL: registryURL, wal: wal)
        let confirmed = try retention.confirmAppliedMove(taskId: "run", actionId: "move", accountId: "a")
        XCTAssertEqual(confirmed.retentionFileId, "file")
        XCTAssertEqual(confirmed.originalParentId, "source")
        XCTAssertEqual(RetentionZoneEngine(registryURL: registryURL, wal: wal).allRecords().first?.retentionFileId, "file")
        XCTAssertEqual(wal.rows(taskId: "run").count, 1)
        XCTAssertThrowsError(try retention.confirmAppliedMove(taskId: "run", actionId: "move", accountId: "another-account"))
    }

    @MainActor
    func testSurplusMoveVerifiesSourceAndCanBeRestored() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let wal = ReversibleWalStore(storageURL: tmp.appendingPathComponent("wal.json"))
        let engine = RetentionZoneEngine(registryURL: tmp.appendingPathComponent("registry.json"), wal: wal)
        let drive = InMemoryCloudDrive()
        let parent = drive.seedDir(id: "source", parentId: "0", name: "Season 01")
        let id = drive.seedFile(id: "v", parentId: parent, name: "S01E08.mkv", size: 2048)
        let saved = try await drive.list(folderId: parent).first!
        let action = PlanAction(id: "surplus", op: "move", groupId: "g", fileId: id, parentId: parent,
            oldName: saved.fileName, newName: saved.fileName, destParentId: nil, destRef: nil, kind: "surplus_episode",
            mediaKind: "tv", tmdbId: 273119, season: 1, episode: 8, artworkUrl: nil, selected: true, done: false,
            error: nil, note: nil, surplusSource: saved)
        let tx = ReversibleTransaction(taskId: "test-surplus", drive: drive, wal: wal)
        drive.mutateSize(id: id, newSize: 4096)
        do {
            _ = try await DuplicateRetentionPlanner.moveSurplus(action: action, workTitle: "人鱼", ops: tx, engine: engine)
            XCTFail("已变化的文件不应移动")
        } catch { XCTAssertEqual(drive.node(id: id)?.parentId, parent) }
        drive.mutateSize(id: id, newSize: saved.size)
        let rec = try await DuplicateRetentionPlanner.moveSurplus(action: action, workTitle: "人鱼", ops: tx, engine: engine)
        XCTAssertEqual(rec.category, RetentionZoneEngine.catSurplus)
        XCTAssertNotEqual(drive.node(id: id)?.parentId, parent)
        _ = try await engine.restoreRecord(recordId: rec.recordId, drive: drive)
        XCTAssertEqual(drive.node(id: id)?.parentId, parent)
        XCTAssertTrue(drive.trashedIds.isEmpty)
    }

    @MainActor
    func testSurplusBatchResumesAfterPartialFailureAndRestoresEachSource() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let wal = ReversibleWalStore(storageURL: tmp.appendingPathComponent("wal.json"))
        let engine = RetentionZoneEngine(registryURL: tmp.appendingPathComponent("registry.json"), wal: wal)
        let drive = InMemoryCloudDrive()
        let parent = drive.seedDir(id: "source", parentId: "0", name: "Season 01")
        for i in 1...3 { _ = drive.seedFile(id: "v\(i)", parentId: parent, name: "S01E0\(i).mkv", size: 2048) }
        let files = try await drive.list(folderId: parent).map {
            SurplusFile(fileId: $0.fileId, name: $0.fileName, parent: parent, path: nil, season: 1, evidence: $0)
        }
        let action = PlanAction.surplusSummary(groupId: "g", tmdbId: 273119, files: files, retain: true)
        let first = ReversibleTransaction(taskId: "first", drive: drive, wal: wal)
        drive.mutateSize(id: "v2", newSize: 4096)
        do {
            try await DuplicateRetentionPlanner.moveSurplusBatch(action: action, workTitle: "人鱼", ops: first, prior: [], engine: engine)
            XCTFail("已变化的文件不应移动")
        } catch { XCTAssertEqual(drive.node(id: "v2")?.parentId, parent) }
        XCTAssertEqual(engine.retainedRecords().count, 1)
        drive.mutateSize(id: "v2", newSize: 2048)
        let retry = ReversibleTransaction(taskId: "retry", drive: drive, wal: wal)
        for _ in 0..<2 {
            try await DuplicateRetentionPlanner.moveSurplusBatch(action: action, workTitle: "人鱼", ops: retry,
                prior: wal.rows(taskId: "first"), engine: engine)
        }
        XCTAssertEqual(engine.retainedRecords().count, 3)
        XCTAssertEqual(drive.moveCallsForTest, 3)
        for row in engine.retainedRecords() {
            _ = try await engine.restoreRecord(recordId: row.recordId, drive: drive)
            XCTAssertEqual(drive.node(id: row.originalFileId)?.parentId, parent)
        }
        XCTAssertTrue(drive.trashedIds.isEmpty)
    }

    @MainActor
    func testVacatedDirectoryRetentionChecksEmptinessAndRestores() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let wal = ReversibleWalStore(storageURL: tmp.appendingPathComponent("wal.json"))
        let engine = RetentionZoneEngine(registryURL: tmp.appendingPathComponent("registry.json"), wal: wal)
        let drive = InMemoryCloudDrive()
        let id = drive.seedDir(id: "season", parentId: "0", name: "S1")
        let row = try await drive.list(folderId: "0").first!
        let item = SurplusFile(fileId: id, name: row.fileName, parent: "0", path: nil, season: nil, evidence: row)
        let action = PlanAction.surplusSummary(groupId: "g", tmdbId: 12345, files: [item], retain: true)
        let tx = ReversibleTransaction(taskId: "empty", drive: drive, wal: wal)
        try await DuplicateRetentionPlanner.moveSurplusBatch(action: action, workTitle: "G剧", ops: tx, prior: [], engine: engine)
        let record = try XCTUnwrap(engine.retainedRecords().first)
        XCTAssertEqual(record.isDirectory, true)
        XCTAssertNotEqual(drive.node(id: id)?.parentId, "0")
        _ = try await engine.restoreRecord(recordId: record.recordId, drive: drive)
        XCTAssertEqual(drive.node(id: id)?.parentId, "0")
        _ = drive.seedFile(id: "new", parentId: id, name: "new.mkv", size: 200)
        let retry = ReversibleTransaction(taskId: "nonempty", drive: drive, wal: wal)
        try await DuplicateRetentionPlanner.moveSurplusBatch(action: action, workTitle: "G剧", ops: retry, prior: [], engine: engine)
        XCTAssertEqual(drive.node(id: id)?.parentId, "0")
        XCTAssertEqual(drive.node(id: "new")?.parentId, id)
        XCTAssertTrue(engine.retainedRecords().isEmpty)
        XCTAssertTrue(drive.trashedIds.isEmpty)
    }

    @MainActor
    func testRetentionZoneMoveRestoreProtectAndCleanup() async throws {
        let tmp = FileManager.default.temporaryDirectory
        let wal = ReversibleWalStore(storageURL: tmp.appendingPathComponent("ret_wal_\(UUID().uuidString).json"))
        let engine = RetentionZoneEngine(
            registryURL: tmp.appendingPathComponent("ret_reg_\(UUID().uuidString).json"),
            wal: wal
        )
        let drive = InMemoryCloudDrive(kind: .p123, accountId: "acc-ret", rootId: "0", trashSupport: .recycle)

        XCTAssertTrue(RetentionZoneEngine.isProtectedPath(".PanScraper.Undo-t1/a.mkv"))
        XCTAssertTrue(RetentionZoneEngine.isProtectedPath(".PanScraper.Backup-t1/poster.jpg"))
        XCTAssertTrue(RetentionZoneEngine.isProtectedPath("Movies/Inception.mkv"))
        XCTAssertFalse(RetentionZoneEngine.isProtectedPath("\(RetentionZoneEngine.rootDir)/确定重复/t1/w/k/a.mkv"))

        let srcDir = drive.seedDir(id: "d_inbox", parentId: "0", name: "Inbox")
        let dupId = drive.seedFile(id: "f_dup", parentId: srcDir, name: "Dup.mkv", size: 4096,
                                   contentHash: String(repeating: "a", count: 32), hashAlgorithm: "md5")
        let dupEntry = try await drive.list(folderId: srcDir).first { $0.fileId == dupId }!

        let tx = ReversibleTransaction(taskId: "t-ret-1", drive: drive, wal: wal)
        let rec = try await engine.moveToRetention(
            ops: tx,
            drive: drive,
            taskId: "t-ret-1",
            actionId: "act-dup-1",
            entry: dupEntry,
            originalParentId: srcDir,
            originalPath: "/Inbox/Dup.mkv",
            workTitle: "测试作品",
            confirmedDuplicate: true,
            reason: "MD5 完全一致"
        )
        XCTAssertEqual(rec.status, RetentionZoneEngine.statusRetained)
        XCTAssertEqual(rec.category, RetentionZoneEngine.catConfirmed)
        XCTAssertNotEqual(drive.node(id: dupId)?.parentId, srcDir)

        let protectedRunning = engine.cleanupProtectedTaskIds(records: [rec], activeTaskStatuses: ["t-ret-1": "running"])
        XCTAssertTrue(protectedRunning.contains("t-ret-1"))

        drive.mutateSize(id: dupId, newSize: 9999)
        let badChecks = await engine.verifyForCleanup(records: [rec], drive: drive, activeTaskIds: [])
        XCTAssertEqual(badChecks.count, 1)
        XCTAssertFalse(badChecks[0].verified)

        drive.mutateSize(id: dupId, newSize: 4096)
        let goodChecks = await engine.verifyForCleanup(records: [rec], drive: drive, activeTaskIds: [])
        XCTAssertEqual(goodChecks.count, 1)
        XCTAssertTrue(goodChecks[0].verified)

        let outcome = try await engine.cleanupVerified(checks: goodChecks, drive: drive)
        XCTAssertEqual(outcome.cleaned, 1)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertTrue(drive.trashedIds.contains(dupId))

        let dup2Id = drive.seedFile(id: "f_dup2", parentId: srcDir, name: "Dup2.mkv", size: 2048)
        let dup2Entry = try await drive.list(folderId: srcDir).first { $0.fileId == dup2Id }!
        let rec2 = try await engine.moveToRetention(
            ops: tx,
            drive: drive,
            taskId: "t-ret-1",
            actionId: "act-dup-2",
            entry: dup2Entry,
            originalParentId: srcDir,
            originalPath: "/Inbox/Dup2.mkv",
            workTitle: "测试作品",
            confirmedDuplicate: false,
            reason: "疑似重复"
        )
        let restored = try await engine.restoreRecord(recordId: rec2.recordId, drive: drive)
        XCTAssertEqual(restored.status, RetentionZoneEngine.statusRestored)
        XCTAssertEqual(drive.node(id: dup2Id)?.parentId, srcDir)
    }

    @MainActor
    func testManualStableIDOutsideRetentionIsNeverTrashed() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = RetentionZoneStore(fileURL: url)
        let drive = InMemoryCloudDrive()
        let file = drive.seedFile(parentId: "0", name: "dup.mkv")
        let item = try await CloudRetentionZone.parkToCloud(fileId: file, fileName: "dup.mkv",
            originalParentId: "0", reason: "测试", drive: drive, store: store)
        let folder = try XCTUnwrap(item.retainedEntry?.parentFileId)
        _ = try await drive.move(fileId: file, destParentId: "0")
        drive.seedFile(parentId: folder, name: "dup.mkv")
        do {
            try await CloudRetentionZone.deleteFromCloud(item: item, drive: drive, store: store)
            XCTFail("原文件已离开保留区")
        } catch { XCTAssertTrue(error.localizedDescription.contains("核实")) }
        XCTAssertEqual(store.items, [item])
        XCTAssertTrue(drive.trashedIds.isEmpty)
        XCTAssertEqual(drive.node(id: file)?.parentId, "0")
    }

    @MainActor
    func testRetentionBothChecksRequireEveryRecordedSignalAndKeepProcessing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("registry.json")
        let wal = ReversibleWalStore(storageURL: dir.appendingPathComponent("wal.json"))
        let engine = RetentionZoneEngine(registryURL: url, wal: wal)
        let drive = InMemoryCloudDrive()
        let hash = String(repeating: "a", count: 32)
        let scenarios = ["missingHash", "missingAlgorithm", "missingTag", "wrongHash", "wrongTag", "readError", "ok"]
        let records = scenarios.map { id -> RetentionZoneEngine.Record in
            let slot = "slot-\(id)"
            drive.seedFile(id: id, parentId: slot, name: "video.mkv", size: 12, etag: "vA",
                           contentHash: hash.uppercased(), hashAlgorithm: "md5")
            return RetentionZoneEngine.Record(recordId: id, accountId: drive.accountId, provider: drive.kind.rawValue,
                taskId: dir.lastPathComponent, actionId: id, workTitle: "保留区", category: RetentionZoneEngine.catConfirmed,
                reason: "重复", originalFileId: id, originalParentId: "in", originalPath: "in/video.mkv",
                originalName: "video.mkv", size: 12, contentHash: hash, hashAlgorithm: "MD5", etag: "vA",
                retentionFileId: id, retentionParentId: slot, retentionPath: "重复保留区/确定重复/t/w/\(id)/video.mkv")
        }
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(records))
        try JSONSerialization.data(withJSONObject: ["version": 1, "records": json]).write(to: url)
        let approved = await engine.verifyForCleanup(records: records, drive: drive)
        XCTAssertTrue(approved.allSatisfy(\.verified))
        drive.mutateNodeForTest(id: "missingHash") { $0.contentHash = nil }
        drive.mutateNodeForTest(id: "missingAlgorithm") { $0.hashAlgorithm = nil }
        drive.mutateNodeForTest(id: "missingTag") { $0.etag = nil }
        drive.mutateNodeForTest(id: "wrongHash") { $0.contentHash = String(repeating: "b", count: 32) }
        drive.mutateNodeForTest(id: "wrongTag") { $0.etag = "va" }
        drive.unreadableFolderForTest = "slot-readError"
        let changed = await engine.verifyForCleanup(records: records, drive: drive)
        XCTAssertEqual(changed.filter(\.verified).map(\.id), ["ok"])
        XCTAssertTrue(changed.dropLast().allSatisfy { !$0.detail.isEmpty })
        let outcome = try await engine.cleanupVerified(checks: approved, drive: drive)
        XCTAssertEqual(outcome.skipped, 6)
        XCTAssertEqual(outcome.cleaned, 1)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertEqual(drive.trashedIds, ["ok"])
        XCTAssertEqual(Set(engine.retainedRecords().map(\.id)), Set(scenarios.dropLast()))
        let repeated = try await engine.cleanupVerified(checks: approved, drive: drive)
        XCTAssertEqual(repeated.skipped, records.count)
        XCTAssertEqual(drive.trashedIds, ["ok"])
    }

    func testDuplicateMoveRequiresOriginalPairThroughFinalWriteCheck() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let md5 = String(repeating: "a", count: 32)
        let changed = String(repeating: "b", count: 32)
        for scenario in ["removed", "replaced", "changed", "bothChanged", "lostHash", "lostCopyHash",
                         "size", "duringMkdir", "oldPlan", "renamedAndMoved", "ok"] {
            let drive = InMemoryCloudDrive()
            let wal = ReversibleWalStore(storageURL: dir.appendingPathComponent(scenario + ".wal"))
            let engine = RetentionZoneEngine(registryURL: dir.appendingPathComponent(scenario + ".json"), wal: wal)
            let tx = ReversibleTransaction(taskId: scenario, drive: drive, wal: wal)
            let group = PlanGroup(id: "g1", kind: "movie", tmdbId: 42, title: "Movie", year: "2024", posterPath: nil,
                                  folderId: "source", folderName: "Movie", folderNewName: nil, rating: nil,
                                  confidence: nil, note: nil, warn: nil, actionIds: ["main", "copy"])
            let actions = [("main", "Movie.mkv"), ("copy", "Other.mkv")].map { id, name in
                drive.seedFile(id: id, parentId: "source", name: name, size: 100, contentHash: md5, hashAlgorithm: "MD5")
                return makeAction(id: id, op: "rename", fileId: id, parentId: "source", oldName: name,
                                  newName: "Movie.mkv", kind: "file", tmdbId: 42)
            }
            let plan = ScrapePlan(id: "p", accountId: drive.accountId, provider: drive.kind.rawValue,
                                  createdAt: Date(), roots: [], groups: [group], actions: actions, flags: [])
            var policies = DefaultPolicies()
            policies.autoMoveConfirmedDuplicates = true
            let updated = await DuplicateRetentionPlanner.apply(plan: plan, policies: policies, drive: drive)
            let planned = try XCTUnwrap(updated.actions.first { $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate })
            var action = try JSONDecoder().decode(PlanAction.self, from: JSONEncoder().encode(planned))
            XCTAssertEqual(action.duplicateEvidence?.primary.fileId, "main")
            XCTAssertEqual(action.withId("new-id").duplicateEvidence?.candidate.fileId, "copy")
            switch scenario {
            case "removed": drive.removeSilently(id: "main")
            case "replaced": drive.mutateNodeForTest(id: "copy") { $0.contentHash = changed }
            case "changed": drive.mutateNodeForTest(id: "main") { $0.contentHash = changed }
            case "bothChanged":
                for id in ["main", "copy"] { drive.mutateNodeForTest(id: id) { $0.contentHash = changed } }
            case "lostHash": drive.mutateNodeForTest(id: "main") { $0.contentHash = nil }
            case "lostCopyHash": drive.mutateNodeForTest(id: "copy") { $0.contentHash = nil }
            case "size": drive.mutateSize(id: "copy", newSize: 101)
            case "duringMkdir": drive.removeDuringMkdirForTest = "main"
            case "oldPlan": action.duplicateEvidence = nil
            case "renamedAndMoved":
                _ = try await tx.rename(action: "rename", id: "main", parent: "source", name: "New.mkv")
                _ = try await tx.move(action: "move", id: "main", parent: "source", dest: "library")
            default: break
            }
            let count = drive.moveCallsForTest
            let valid = scenario == "ok" || scenario == "renamedAndMoved"
            do {
                let rec = try await DuplicateRetentionPlanner.moveVerifiedCopy(action: action, workTitle: "Movie",
                    ops: tx, remap: IdRemap(pathMode: false), prior: [], engine: engine)
                XCTAssertTrue(valid, scenario)
                XCTAssertEqual(rec.originalFileId, "copy")
                XCTAssertEqual(drive.node(id: "copy")?.parentId, rec.retentionParentId)
                XCTAssertEqual(drive.node(id: "main")?.parentId, scenario == "ok" ? "source" : "library")
            } catch {
                XCTAssertFalse(valid, "\(scenario) \(error)")
                XCTAssertEqual(drive.node(id: "copy")?.parentId, "source")
                XCTAssertNil(wal.find(taskId: scenario, actionId: action.id))
                XCTAssertTrue(engine.retainedRecords().isEmpty)
            }
            XCTAssertEqual(drive.moveCallsForTest - count, valid ? 1 : 0, scenario)
        }
    }

    func testDuplicateEvidenceFollowsConfirmedWebDAVFolderRename() async throws {
        let drive = InMemoryCloudDrive(kind: .webdav, rootId: "/")
        let hash = String(repeating: "b", count: 64)
        func snapshot(_ name: String) -> CloudEntry {
            CloudEntry(fileId: "/Old/" + name, fileName: name, isDir: false, size: 128,
                       parentFileId: "/Old", contentHash: hash, hashAlgorithm: "SHA-256")
        }
        let proof = DuplicateRetentionPlanner.Evidence(accountId: drive.accountId,
            primary: snapshot("main.mkv"), candidate: snapshot("copy.mkv"))
        let remap = IdRemap(pathMode: true)
        remap.record(old: "/Old", new: "/New")
        remap.record(old: "/New/main.mkv", new: "/Library/renamed.mkv")
        drive.seedFile(id: "/Library/renamed.mkv", parentId: "/Library", name: "renamed.mkv", size: 128,
                       contentHash: hash, hashAlgorithm: "SHA256")
        drive.seedFile(id: "/New/copy.mkv", parentId: "/New", name: "copy.mkv", size: 128,
                       contentHash: hash, hashAlgorithm: "SHA256")
        let moved = try proof.located(drive: drive, remap: remap, history: [])
        let entry = try await moved.verifiedCopy(drive: drive)
        XCTAssertEqual(entry.fileId, "/New/copy.mkv")
        drive.removeSilently(id: "/Library/renamed.mkv")
        drive.seedFile(id: "/Old/main.mkv", parentId: "/Old", name: "main.mkv", size: 128,
                       contentHash: hash, hashAlgorithm: "SHA256")
        do {
            _ = try await moved.verifiedCopy(drive: drive)
            XCTFail("不能退回到已经复用的旧路径")
        } catch { XCTAssertTrue(error.localizedDescription.contains("核实")) }
    }

    // MARK: - 6. ArtworkFetcher 分辨率/多语言优选 + MovieNfo 构建 + NfoFields 过滤

    func testArtworkFetcherImageSizeAndPickPath() {
        XCTAssertEqual(ArtworkFetcher.imageSize(slot: "poster", quality: "original"), "original")
        XCTAssertEqual(ArtworkFetcher.imageSize(slot: "backdrop", quality: "compact"), "w780")
        XCTAssertEqual(ArtworkFetcher.imageSize(slot: "poster", quality: "compact"), "w500")
        XCTAssertEqual(ArtworkFetcher.imageSize(slot: "logo", quality: nil), "original")
        XCTAssertEqual(ArtworkFetcher.imageSize(slot: "backdrop", quality: nil), "w1280")
        XCTAssertEqual(ArtworkFetcher.imageSize(slot: "poster", quality: nil), "w780")

        let json = """
        {
          "posters": [
            {"iso_639_1": "en", "vote_average": 9.5, "width": 2000, "file_path": "/en_best.jpg"},
            {"iso_639_1": "zh", "vote_average": 6.0, "width": 1000, "file_path": "/zh_low.jpg"},
            {"iso_639_1": "zh", "vote_average": 8.0, "width": 1500, "file_path": "/zh_high.jpg"},
            {"iso_639_1": null, "vote_average": 7.5, "width": 1800, "file_path": "/clean.jpg"}
          ]
        }
        """
        let data = Data(json.utf8)

        XCTAssertEqual(ArtworkFetcher.pickPath(jsonData: data, key: "posters", langs: ["zh", "en", nil]), "/zh_high.jpg")
        XCTAssertEqual(ArtworkFetcher.pickPath(jsonData: data, key: "posters", langs: [nil, "zh"]), "/clean.jpg")
        XCTAssertNil(ArtworkFetcher.pickPath(jsonData: data, key: "posters", langs: ["ja"]))
    }

    func testMovieNfoBuildAndNfoFieldsFilter() {
        let detailJson = """
        {
          "title": "Inception",
          "original_title": "Inception",
          "overview": "A thief who steals corporate secrets.\\nLine 2.",
          "tagline": "Your mind is the scene of the crime.",
          "runtime": 148,
          "release_date": "2010-07-16",
          "vote_average": 8.36,
          "imdb_id": "tt1375666",
          "genres": [{"name": "科幻"}, {"name": "动作"}],
          "production_countries": [{"name": "United States of America"}],
          "production_companies": [{"name": "Syncopy"}],
          "belongs_to_collection": {"name": "Dream Collection"}
        }
        """
        let creditsJson = """
        {
          "crew": [
            {"id": 525, "job": "Director", "name": "Christopher Nolan"},
            {"id": 525, "job": "Director", "name": "Christopher Nolan"},
            {"id": 525, "job": "Writer", "name": "Christopher Nolan"}
          ],
          "cast": [
            {"id": 6193, "name": "Leonardo DiCaprio", "character": "Cobb"}
          ]
        }
        """
        let xml = MovieNfo.build(
            mid: 27205,
            detailData: Data(detailJson.utf8),
            creditsData: Data(creditsJson.utf8),
            zhTitle: "盗梦空间"
        )
        XCTAssertTrue(xml.contains("<title>盗梦空间</title>"))
        XCTAssertTrue(xml.contains("<originaltitle>Inception</originaltitle>"))
        XCTAssertTrue(xml.contains("<year>2010</year>"))
        XCTAssertTrue(xml.contains("<rating>8.4</rating>"))
        XCTAssertTrue(xml.contains("<uniqueid type=\"imdb\" default=\"true\">tt1375666</uniqueid>"))
        XCTAssertTrue(xml.contains("<uniqueid type=\"tmdb\" default=\"false\">27205</uniqueid>"))
        XCTAssertTrue(xml.contains("<name>Dream Collection</name>"))
        XCTAssertEqual(xml.components(separatedBy: "<director ").count - 1, 1)

        var sel = NfoFieldSelection()
        sel.rating = false
        sel.plot = false
        sel.aired = false
        let filtered = NfoFields.filter(xml: xml, selection: sel)
        XCTAssertFalse(filtered.contains("<rating>"))
        XCTAssertFalse(filtered.contains("<plot>"))
        XCTAssertFalse(filtered.contains("<premiered>"))
        XCTAssertTrue(filtered.contains("<title>盗梦空间</title>"))
        XCTAssertTrue(filtered.contains("<tmdbid>27205</tmdbid>"))
    }

    func testGuangyaWholeMovieFolderMoveUsesOriginalParentForUndo() async throws {
        let walURL = FileManager.default.temporaryDirectory.appendingPathComponent("wal_g_archive_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: walURL) }
        let wal = ReversibleWalStore(storageURL: walURL)
        let drive = InMemoryCloudDrive(kind: .guangya, accountId: "archive-fixture", rootId: "")
        let wrapper = drive.seedDir(parentId: "", name: "系列")
        let library = drive.seedDir(parentId: "", name: "归档目录")
        let movies = drive.seedDir(parentId: library, name: "电影")
        let rootMovie = drive.seedDir(parentId: "", name: "甲片 (2020) {tmdb-1}")
        let child = drive.seedDir(parentId: wrapper, name: "乙片 (2020) {tmdb-2}")
        let video = drive.seedFile(parentId: child, name: "乙片.mkv")
        let unrelated = drive.seedDir(parentId: wrapper, name: "旁支")
        let conflict = drive.seedDir(parentId: movies, name: "乙片 (2020) {tmdb-2}")
        let tx = ReversibleTransaction(taskId: "archive-test", drive: drive, wal: wal)
        do {
            _ = try await tx.move(action: "child", id: child, parent: wrapper, dest: movies)
            XCTFail("同名不能覆盖")
        } catch {
            XCTAssertEqual(drive.moveCallsForTest, 0)
            XCTAssertEqual(drive.node(id: conflict)?.parentId, movies)
            XCTAssertEqual(drive.node(id: child)?.parentId, wrapper)
        }
        drive.removeSilently(id: conflict)
        _ = try await tx.move(action: "root", id: rootMovie, parent: "", dest: movies)
        _ = try await tx.move(action: "child", id: child, parent: wrapper, dest: movies)
        XCTAssertEqual(wal.find(taskId: "archive-test", actionId: "root")?.before?.parent, "")
        XCTAssertEqual(drive.node(id: rootMovie)?.parentId, movies)
        XCTAssertEqual(drive.node(id: child)?.parentId, movies)
        XCTAssertEqual(drive.node(id: video)?.parentId, child)
        XCTAssertEqual(drive.node(id: unrelated)?.parentId, wrapper)
        XCTAssertEqual(drive.node(id: wrapper)?.parentId, "")
        try await tx.undo()
        XCTAssertEqual(drive.node(id: rootMovie)?.parentId, "")
        XCTAssertEqual(drive.node(id: child)?.parentId, wrapper)
        XCTAssertEqual(drive.node(id: video)?.parentId, child)
        XCTAssertEqual(drive.node(id: unrelated)?.parentId, wrapper)
    }

    func testReversibleTransactionMoveBatchAndUndo() async throws {
        let walURL = FileManager.default.temporaryDirectory.appendingPathComponent("wal_batch_\(UUID().uuidString).json")
        let wal = ReversibleWalStore(storageURL: walURL)
        let drive = InMemoryCloudDrive(kind: .p123, accountId: "acc-batch", rootId: "0")
        let src = drive.seedDir(id: "d_s", parentId: "0", name: "Src")
        let dst = drive.seedDir(id: "d_d", parentId: "0", name: "Dst")
        let f1 = drive.seedFile(id: "f_b1", parentId: src, name: "E01.mkv", size: 1000)
        let f2 = drive.seedFile(id: "f_b2", parentId: src, name: "E02.mkv", size: 1000)
        let tx = ReversibleTransaction(taskId: "t-batch-1", drive: drive, wal: wal)
        let moved = try await tx.moveBatch(items: [
            BatchMoveItem(action: "m1", id: f1, parent: src),
            BatchMoveItem(action: "m2", id: f2, parent: src),
        ], dest: dst)
        XCTAssertEqual(moved.count, 2)
        try await tx.undo()
        XCTAssertEqual(drive.node(id: f1)?.parentId, src)
        XCTAssertEqual(drive.node(id: f2)?.parentId, src)
    }

    func testSeriesMergerMergeSplitTvSeasons() {
        let g1 = PlanGroup(id: "g1", kind: "tv", tmdbId: 1396, title: "绝命毒师", year: "2008", posterPath: nil, folderId: "d1", folderName: "Breaking.Bad.S01", folderNewName: "绝命毒师 (2008)", rating: 9.0, confidence: "high", note: nil, warn: nil, actionIds: ["a1"])
        let g2 = PlanGroup(id: "g2", kind: "tv", tmdbId: 1396, title: "绝命毒师", year: "2008", posterPath: nil, folderId: "d2", folderName: "Breaking.Bad.S02", folderNewName: "绝命毒师 (2008)", rating: 9.0, confidence: "high", note: nil, warn: nil, actionIds: ["a2"])
        let a1 = makeAction(id: "a1", op: "rename", groupId: "g1", fileId: "f1", parentId: "d1", oldName: "S01E01.mkv", newName: "绝命毒师 S01E01.mkv", mediaKind: "tv", tmdbId: 1396, season: 1, episode: 1)
        let a2 = makeAction(id: "a2", op: "rename", groupId: "g2", fileId: "f2", parentId: "d2", oldName: "S02E01.mkv", newName: "绝命毒师 S02E01.mkv", mediaKind: "tv", tmdbId: 1396, season: 2, episode: 1)
        let plan = ScrapePlan(id: "p-merge", accountId: "a", provider: "123", createdAt: Date(), roots: [], groups: [g1, g2], actions: [a1, a2], flags: [])
        let merged = SeriesMerger.mergeSplitTvSeasons(plan)
        XCTAssertEqual(merged.groups.count, 1)
        XCTAssertEqual(Set(merged.actions.map(\.groupId)), Set(["g1"]))
    }

    func testFailedRetryDependencyClosureAndTaskDeletion() {
        let mk = makeAction(id: "mk1", op: "mkdir", fileId: nil, parentId: "0", oldName: "", newName: "盗梦空间 (2010)")
        let mv = makeAction(id: "mv1", op: "move", fileId: "f1", parentId: "0", oldName: "dm.mkv", newName: "dm.mkv", destRef: "mk1")
        let plan = ScrapePlan(
            id: "plan-retry-test",
            accountId: "acc-test",
            provider: "123",
            createdAt: Date(),
            roots: [],
            groups: [],
            actions: [mk, mv],
            flags: []
        )

        // 1. 勾选失败的 move 时自动连带勾选失败的上游 mkdir
        let failedBoth: Set<String> = ["mk1", "mv1"]
        let selOn = FailedRetry.toggle(selected: [], ids: ["mv1"], on: true, failed: failedBoth, plan: plan)
        XCTAssertEqual(selOn, ["mk1", "mv1"])

        // 2. 取消勾选 mkdir 时自动连带取消依赖它的下游 move
        let selOff = FailedRetry.toggle(selected: selOn, ids: ["mk1"], on: false, failed: failedBoth, plan: plan)
        XCTAssertTrue(selOff.isEmpty)

        // 3. 即使 mkdir 不在 failed 集合里，只要未完成（done == false），retryIds 仍会将其前置加入执行列表
        let idsToRun = FailedRetry.retryIds(selected: ["mv1"], plan: plan)
        XCTAssertEqual(idsToRun, ["mk1", "mv1"])
    }
}
