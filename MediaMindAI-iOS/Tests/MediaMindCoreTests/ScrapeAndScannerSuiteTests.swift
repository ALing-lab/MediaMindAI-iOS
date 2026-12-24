import XCTest
#if canImport(MediaMindCore)
@testable import MediaMindCore
#else
@testable import MediaMindAI
#endif

/// 批次 5.2：1:1 迁移 Android Scrape / Scanner 模拟云盘集成单元测试
/// 覆盖：PlanStore / ScannerTypesAndTree (HolderOf M10) / EpisodeStrategy / PlanSelection /
/// PreviewFilter / PreviewGrouping / ManualConfirmation / LibraryDestination / LibraryTargets /
/// Scanner.scan & Scanner.replanGroup 模拟云盘端到端集成测试
final class ScrapeAndScannerSuiteTests: XCTestCase {

    func testHelpWaitsForActualPresentationAndSurvivesRelaunch() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            prefs.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        FirstLaunchHelp.prepare(in: prefs, supportRoot: root)
        XCTAssertTrue(FirstLaunchHelp.isPending(in: prefs))
        // 首次开屏中断，支持目录已创建，下一次仍需展示。
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FirstLaunchHelp.prepare(in: prefs, supportRoot: root)
        XCTAssertTrue(FirstLaunchHelp.isPending(in: prefs))
        FirstLaunchHelp.didAppear(in: prefs)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        FirstLaunchHelp.prepare(in: reopened, supportRoot: root)
        XCTAssertFalse(FirstLaunchHelp.isPending(in: reopened))
    }

    func testUpgradeSkipsFirstLaunchHelp() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let existing = FileManager.default.temporaryDirectory
        FirstLaunchHelp.prepare(in: prefs, supportRoot: existing)
        XCTAssertFalse(FirstLaunchHelp.isPending(in: prefs))
        prefs.removePersistentDomain(forName: suite)
        prefs.set(Data([1]), forKey: "mm_drive_accounts_v1")
        FirstLaunchHelp.prepare(in: prefs, supportRoot: existing.appendingPathComponent(suite))
        XCTAssertFalse(FirstLaunchHelp.isPending(in: prefs))
    }

    @MainActor
    func testEmptyExecutionDoesNotCreateRecordsOrStartEngine() throws {
        let engine = ExecutionEngine.shared
        guard !engine.isRunning else { throw XCTSkip("另一执行测试仍在运行") }
        var plan = makeSamplePlan()
        plan.actions = []
        let taskIds = PlanAndTaskStore.shared.tasks.map(\.id)
        let planIds = PlanAndTaskStore.shared.plans.map(\.id)
        let queueIds = TaskQueue.shared.items.map(\.id)
        let previousRun = engine.currentRun?.id
        XCTAssertFalse(engine.start(plan: plan, drive: MockScrapeDrive(tree: [:]), skipDelaysForTest: true))
        XCTAssertFalse(engine.enqueueOrStart(plan: plan, drive: MockScrapeDrive(tree: [:])))
        XCTAssertEqual(PlanAndTaskStore.shared.tasks.map(\.id), taskIds)
        XCTAssertEqual(PlanAndTaskStore.shared.plans.map(\.id), planIds)
        XCTAssertEqual(TaskQueue.shared.items.map(\.id), queueIds)
        XCTAssertEqual(engine.currentRun?.id, previousRun)
        XCTAssertFalse(engine.isRunning)
        XCTAssertNotNil(engine.lastStartError)
    }

    func testExecutionSelectionRejectsSkipDisabledBlockedAndStaleIds() {
        var plan = makeSamplePlan(fileOperation: "skip")
        plan.actions[1].enabled = false
        XCTAssertTrue(ExecutionEngine.executableActionIds(plan: plan).isEmpty)
        // op 是只读字段：用原始 rename 动作副本恢复，不修改生产模型。
        plan.actions[0] = makeSamplePlan().actions[0]
        plan.actions[0].blocked = "待核实"
        XCTAssertTrue(ExecutionEngine.executableActionIds(plan: plan).isEmpty)
        plan.actions[0].blocked = nil
        plan.actions[0].selected = false
        XCTAssertTrue(ExecutionEngine.executableActionIds(plan: plan).isEmpty)
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: plan, requested: ["missing", "a1", "a1", "a2"]), ["a1"])
    }

    func testExecutionSnapshotDoesNotFollowLaterPlanChanges() throws {
        var plan = makeSamplePlan()
        plan.actions[0].selected = false
        let snapshot = plan.executionSnapshot(actionIds: ["a1"])
        plan.actions[0].newName = "重新识别后的文件名.mkv"
        plan.actions[0].selected = false
        plan.actions[0].done = true
        plan.groups[0].title = "另一部电影"
        XCTAssertEqual(snapshot.actions.map(\.id), ["a1"])
        XCTAssertTrue(snapshot.actions[0].selected, "实际提交的依赖项也属于当次执行范围")
        XCTAssertEqual(snapshot.groups[0].actionIds, ["a1"])
        XCTAssertEqual(snapshot.groups[0].title, "盗梦空间")
        XCTAssertFalse(snapshot.actions[0].done)
        var run = sampleRun(total: 1, completed: 1, succeeded: 1)
        run.executionSnapshot = snapshot
        let loaded = try JSONDecoder().decode(TaskRun.self, from: JSONEncoder().encode(run))
        XCTAssertEqual(loaded.executionSnapshot?.actions[0].newName, snapshot.actions[0].newName)
        XCTAssertEqual(loaded.executionSnapshot?.groups[0].title, "盗梦空间")
    }

    func testLegacyPlanKeepsActionsUntilAnExplicitPolicyEditCapturesDefaults() throws {
        let original = makeSamplePlan()
        let oldJSON = try JSONEncoder().encode(original)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: oldJSON) as? [String: Any])
        XCTAssertNil(json["policySnapshot"])
        let decoded = try JSONDecoder().decode(ScrapePlan.self, from: oldJSON)
        XCTAssertNil(decoded.policySnapshot)
        XCTAssertEqual(decoded.actions, original.actions)

        var fields = NfoFieldSelection()
        fields.plot = false
        let snapshot = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: fields)
        let captured = decoded.withPolicySnapshot(snapshot)
        let reloaded = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(captured))
        XCTAssertEqual(reloaded.policySnapshot, snapshot)
        XCTAssertEqual(reloaded.actions, original.actions)
        XCTAssertEqual(reloaded.withPolicySnapshot(.capture()).policySnapshot, snapshot)
    }

    func testArtworkRenderingFreezesEachSubmittedBatchAndPreservesFixedURLs() throws {
        var plan = makeSamplePlan()
        var defaults = DefaultPolicies()
        defaults.imageQuality = .original
        var fields = NfoFieldSelection()
        fields.plot = false
        plan.policySnapshot = PlanPolicySnapshot(defaults: defaults, nfoFields: fields)
        var generated = PlanAction(id: "artwork-a", op: "artwork", groupId: "g1", fileId: nil, parentId: "/movie",
            oldName: "", newName: "poster.jpg", destParentId: "/movie", destRef: nil, kind: "image", mediaKind: "movie",
            tmdbId: 1, season: nil, episode: nil, artworkUrl: "https://image.tmdb.org/t/p/w780/new.jpg",
            selected: true, done: false, error: nil, note: nil, artworkUrlQuality: .standard)
        var fixed = generated.withId("artwork-b")
        fixed.artworkUrl = "https://example.com/fixed.jpg"
        fixed.artworkUrlQuality = nil
        var legacy = generated.withId("artwork-c")
        legacy.artworkUrlQuality = nil
        plan.actions = [generated, fixed, legacy]
        let first = plan.freezingArtwork(actionIds: [generated.id, legacy.id])
        generated = first.actions[0]
        XCTAssertEqual(generated.artworkRenderConfig?.imageQuality, .original)
        XCTAssertEqual(generated.artworkRenderConfig?.nfoFields.plot, false)
        XCTAssertNil(generated.artworkUrl)
        XCTAssertNil(first.actions[2].artworkUrl)
        XCTAssertNil(first.actions[1].artworkRenderConfig)

        var remainder = first
        remainder.taskPolicy = PolicyOverride(imageQuality: .compact)
        let second = remainder.freezingArtwork(actionIds: [generated.id, fixed.id])
        XCTAssertEqual(second.actions[0].artworkRenderConfig, generated.artworkRenderConfig)
        XCTAssertEqual(second.actions[1].artworkRenderConfig?.imageQuality, .compact)
        XCTAssertEqual(second.actions[1].artworkUrl, fixed.artworkUrl)
        let snapshot = second.executionSnapshot(actionIds: [fixed.id])
        let restored = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(restored.actions, snapshot.actions)
    }

    func testHistoricalRetryKeepsOriginalArtworkAndRejectsChangedTargets() throws {
        var plan = makeSamplePlan()
        plan = plan.withPolicySnapshot(PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: NfoFieldSelection()))
        let artwork = try XCTUnwrap(plan.actions.first { $0.op == "artwork" })
        let original = plan.freezingArtwork(actionIds: [artwork.id]).executionSnapshot(actionIds: [artwork.id])
        let index = try XCTUnwrap(plan.actions.firstIndex { $0.id == artwork.id })
        let originalAction = try XCTUnwrap(original.actions.first)
        plan.actions[index].artworkRenderConfig = ArtworkRenderConfig(imageQuality: .original, nfoFields: NfoFieldSelection())
        plan.actions[index].artworkUrl = "https://example.com/a-different-poster.jpg"
        let retry = try ExecutionEngine.retryPlan(plan, captured: original, actionIds: [artwork.id])
        XCTAssertEqual(retry.actions[index].artworkRenderConfig, originalAction.artworkRenderConfig)
        XCTAssertEqual(retry.actions[index].artworkUrl, originalAction.artworkUrl)
        plan.actions[index].destParentId = "/different"
        XCTAssertThrowsError(try ExecutionEngine.retryPlan(plan, captured: original, actionIds: [artwork.id]))
    }

    func testRetryRequiresOriginalDefinitionForEveryExpandedDirectory() throws {
        let plan = sharedDirectoryPlan()
        let move = try XCTUnwrap(plan.actions.first { $0.destRef == "mkdir-B" })
        let prepared = try ExecutionEngine.preparedExecution(plan: plan, actionIds: [move.id], appliedDirectoryIds: ["category"])
        XCTAssertTrue(prepared.scopeIds.contains("category"))
        let incomplete = plan.executionSnapshot(actionIds: prepared.actionIds)
        XCTAssertThrowsError(try ExecutionEngine.retryPlan(plan, captured: incomplete, actionIds: prepared.scopeIds.sorted()))
        let complete = plan.executionSnapshot(actionIds: prepared.scopeIds.sorted())
        XCTAssertNoThrow(try ExecutionEngine.retryPlan(plan, captured: complete, actionIds: prepared.scopeIds.sorted()))
        var altered = plan
        let index = try XCTUnwrap(altered.actions.firstIndex { $0.id == "category" })
        altered.actions[index].newName = "不同的分类"
        XCTAssertThrowsError(try ExecutionEngine.retryPlan(altered, captured: complete, actionIds: prepared.scopeIds.sorted()))
    }

    func testLegacyNfoWithoutRenderingConfigCannotGenerateNewBytes() async throws {
        let action = PlanAction(id: "legacy-nfo", op: "artwork", groupId: "", fileId: nil, parentId: "/movie",
            oldName: "", newName: "movie.nfo", destParentId: "/movie", destRef: nil, kind: "movie_nfo",
            mediaKind: "movie", tmdbId: 1, season: nil, episode: nil, artworkUrl: nil, selected: true,
            done: false, error: nil, note: nil)
        do {
            _ = try await ArtworkFetcher.shared.contentFor(action: action, config: nil)
            XCTFail("旧任务缺少素材配置时不能生成新 NFO")
        } catch DriveError.invalidInput(let message) {
            XCTAssertTrue(message.contains("原素材生成设置"))
        }
    }

    func testLegacyZeroRunDecodesWithoutSnapshotAndIsNotSuccess() throws {
        let run = sampleRun(total: 0, completed: 0, succeeded: 0)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(run)) as? [String: Any])
        json.removeValue(forKey: "executionSnapshot")
        let loaded = try JSONDecoder().decode(TaskRun.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(loaded.executionSnapshot)
        XCTAssertFalse(loaded.isSuccessful)
        XCTAssertTrue(loaded.hasNoEffectiveOperations)
    }

    func testSuccessRequiresNonEmptyFullyProcessedRun() {
        XCTAssertFalse(sampleRun(total: 0, completed: 0, succeeded: 0).isSuccessful)
        XCTAssertFalse(sampleRun(total: 2, completed: 1, succeeded: 1).isSuccessful)
        XCTAssertFalse(sampleRun(total: 2, completed: 2, succeeded: 0).isSuccessful)
        XCTAssertTrue(sampleRun(total: 2, completed: 2, succeeded: 2).isSuccessful)
        var failed = sampleRun(total: 2, completed: 2, succeeded: 1)
        failed.failed = 1
        XCTAssertFalse(failed.isSuccessful)
    }

    @MainActor
    func testScanPlansPersistAsPendingWithoutFakeTaskRuns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pending-plans-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        for index in 0..<25 {
            let source = makeSamplePlan()
            var plan = ScrapePlan(id: "pending-\(UUID().uuidString)-\(index)", accountId: source.accountId, provider: source.provider,
                createdAt: Date(), roots: source.roots, groups: source.groups, actions: source.actions, flags: [])
            plan.reviewDisposition = "pending"
            store.savePlan(plan)
        }
        XCTAssertEqual(store.pendingPlans.count, 25)
        XCTAssertTrue(store.tasks.isEmpty)
        let cancelled = try XCTUnwrap(store.pendingPlans.first)
        store.cancelPendingPlan(id: cancelled.id)
        let reloaded = PlanAndTaskStore(storageURL: dir)
        XCTAssertEqual(reloaded.pendingPlans.count, 24)
        XCTAssertFalse(reloaded.pendingPlans.contains { $0.id == cancelled.id })
        XCTAssertTrue(reloaded.tasks.isEmpty)
    }

    @MainActor
    func testCleanupKeepsReferencedPlansHistoryAndPausedRecoveryAfterRestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let url = dir.appendingPathComponent("queue.json")
        let queue = TaskQueue(storageURL: url)
        let plan = makeSamplePlan()
        func other(_ id: String) -> ScrapePlan {
            ScrapePlan(id: id, accountId: plan.accountId, provider: plan.provider, createdAt: Date(),
                       roots: plan.roots, groups: plan.groups, actions: plan.actions, flags: [])
        }
        let paused = other("paused")
        let waiting = other("queued")
        for p in [plan, paused, other("unsubmitted"), waiting] { store.savePlan(p) }
        _ = store.markExecutionStarted(plan, requested: ["a1"], runId: "history")
        store.saveTask(sampleRun(total: 1, completed: 1, succeeded: 1))
        var pausedRun = TaskRun(id: "suspended", planId: paused.id, accountId: paused.accountId,
            provider: paused.provider, sourceLabel: "", status: "paused", total: 2, completed: 0,
            succeeded: 0, failed: 0, message: "", startedAt: Date(), finishedAt: nil, errors: [])
        pausedRun.executionSnapshot = paused
        store.saveTask(pausedRun)
        store.markFoldersOrganized(accountId: plan.accountId, folderIds: ["keep"])
        queue.enqueue(plan: waiting)
        XCTAssertEqual(queue.items.count, 1)
        let preserved = ["tasks.json", "organized_history.json"].map { dir.appendingPathComponent($0) }
        let old = try preserved.map { try Data(contentsOf: $0) }
        try store.clearPendingWork(queue: queue)
        let restored = PlanAndTaskStore(storageURL: dir)
        XCTAssertEqual(try preserved.map { try Data(contentsOf: $0) }, old)
        XCTAssertTrue(TaskQueue(storageURL: url).items.isEmpty)
        XCTAssertTrue(restored.pendingPlans.isEmpty)
        XCTAssertEqual(Set(restored.plans.map(\.id)), [plan.id, paused.id])
        XCTAssertEqual(restored.tasks.first?.executionSnapshot?.id, paused.id)
        XCTAssertTrue(restored.isFolderOrganized(accountId: plan.accountId, folderId: "keep"))
        XCTAssertEqual(restored.reservedActionIds(planId: plan.id), ["a1"])
    }

    @MainActor
    func testCleanupRejectsUnreadableStorageAndRestoresQueueOnFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let url = dir.appendingPathComponent("queue.json")
        let queue = TaskQueue(storageURL: url)
        let plan = makeSamplePlan()
        store.savePlan(plan)
        queue.enqueue(plan: plan)
        let before = queue.items
        XCTAssertThrowsError(try queue.clearPending { throw CocoaError(.fileWriteOutOfSpace) })
        XCTAssertEqual(TaskQueue(storageURL: url).items, before)
        XCTAssertEqual(queue.items, before)
        for name in ["tasks.json", "plans.json", "queue.json"] {
            let file = dir.appendingPathComponent(name)
            let original = try? Data(contentsOf: file)
            let damaged = Data("[{".utf8)
            try damaged.write(to: file)
            XCTAssertThrowsError(try PlanAndTaskStore(storageURL: dir).clearPendingWork(queue: TaskQueue(storageURL: url)))
            XCTAssertEqual(try Data(contentsOf: file), damaged)
            if let original { try original.write(to: file) } else { try FileManager.default.removeItem(at: file) }
        }
        var newer = plan
        newer.flags.append("changed-with-same-id")
        let diskPlan = dir.appendingPathComponent("plans.json")
        let changed = try JSONEncoder().encode([newer])
        try changed.write(to: diskPlan)
        XCTAssertThrowsError(try store.clearPendingWork(queue: queue))
        XCTAssertEqual(try Data(contentsOf: diskPlan), changed)
        XCTAssertEqual(TaskQueue(storageURL: url).items, before)
        XCTAssertEqual(PlanAndTaskStore(storageURL: dir).plans.first?.id, plan.id)
    }

    @MainActor
    func testPendingViewRefreshesForQueueAttemptsAndEditsWithSameIDs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let seed = makeSamplePlan()
        var plan = ScrapePlan(id: UUID().uuidString, accountId: seed.accountId, provider: seed.provider, createdAt: Date(),
                              roots: seed.roots, groups: seed.groups, actions: seed.actions, flags: [])
        store.savePlan(plan)
        let original = try XCTUnwrap(store.pendingPlan(id: plan.id))
        XCTAssertEqual(original, store.pendingPlans.first)
        store.discardPreviewCache()
        XCTAssertEqual(original, store.pendingPlans.first)
        let queued = TaskQueue.shared.enqueue(plan: plan)
        defer { TaskQueue.shared.remove(id: queued.id) }
        XCTAssertTrue(store.pendingPlans.isEmpty)
        try TaskQueue.shared.withdraw(id: queued.id)
        XCTAssertEqual(original, store.pendingPlan(id: plan.id))

        plan.actions[0].newName = "新片名.mkv"
        store.savePlan(plan)
        XCTAssertEqual(store.pendingPlans.first?.actions.first?.newName, "新片名.mkv")
        XCTAssertThrowsError(try store.saveEditedPlan(original, original: original))
        var run = TaskRun(id: "running", planId: plan.id, accountId: plan.accountId, provider: plan.provider,
                          sourceLabel: "", status: "running", total: 2, completed: 0, succeeded: 0, failed: 0,
                          message: "", startedAt: Date(), finishedAt: nil, errors: [])
        run.executionSnapshot = plan
        store.saveTask(run)
        XCTAssertNil(store.pendingPlan(id: plan.id))
        let index = TaskResult.WorkOrder()
        let first = index.works(for: run)
        XCTAssertEqual(index.works(for: run).first?.actions, first.first?.actions)
        run.executionSnapshot?.actions[0].done = true
        XCTAssertEqual(index.works(for: run).first?.actions.first { $0.id == plan.actions[0].id }?.done, true)
        run.executionSnapshot?.actions[0].groupId = "other"
        XCTAssertEqual(index.works(for: run).first?.actions.map(\.id), [plan.actions[1].id])
    }

    func testHistoryIndexKeepsSessionOrderAndRetryScope() {
        func run(_ id: String, account: String, session: String?, parent: String? = nil) -> TaskRun {
            var run = TaskRun(id: id, planId: "p", accountId: account, provider: "mock", sourceLabel: "",
                              status: "done", total: 1, completed: 1, succeeded: 1, failed: 0, message: "",
                              startedAt: Date(timeIntervalSince1970: 10), finishedAt: nil, errors: [])
            run.executionSessionId = session
            run.retryOfRunId = parent
            return run
        }
        let history = [run("a", account: "1", session: "s"), run("b", account: "2", session: "s"),
                       run("c", account: "1", session: "next", parent: "a"),
                       run("old", account: "2", session: nil, parent: "b")]
        let index = TaskRunHistory.CompletedIndex(history)
        for task in history {
            let expected = task.executionSessionId == nil ? [task] : TaskRunHistory.sessionRuns(for: task, in: history)
            XCTAssertEqual(index.members(of: task).map(\.id), expected.map(\.id))
            XCTAssertEqual(index.attemptCount(of: task), TaskRunHistory.attempts(for: task, in: history).count)
        }
    }

    func testVisibleSelectionTracksFiltersAndExcludesSubmittedActions() {
        var plan = makeSamplePlan()
        func selection(_ query: String = "") -> PreviewWorkspaceScope.Results.VisibleSelection {
            let result = PreviewWorkspaceScope.Results([plan])
            return result.visibleSelection(in: result.sections(manual: false, category: nil, query: query))
        }
        XCTAssertFalse(selection().canSelect)
        XCTAssertTrue(selection().canClear)
        XCTAssertFalse(selection("不存在的片名").hasActions)
        XCTAssertEqual(selection("不存在的片名").hiddenCount, 1)
        plan.actions[1].selected = false
        XCTAssertTrue(selection().canSelect)
        XCTAssertTrue(selection().canClear)
        plan.submittedActionIds = [plan.actions[0].id]
        XCTAssertTrue(selection().canSelect)
        XCTAssertFalse(selection().canClear)
    }

    func testDetailAssetIndexIgnoresSeasonPostersAndDisabledImages() {
        let seed = makeSamplePlan().actions[1]
        let season = PlanAction(id: "season", op: "artwork", groupId: "g1", fileId: nil, parentId: "f1",
                                oldName: "", newName: "season02-poster.jpg", destParentId: nil, destRef: nil,
                                kind: "image", mediaKind: "tv", tmdbId: 1, season: 2, episode: nil,
                                artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        var disabled = seed
        disabled.enabled = false
        disabled.newName = "backdrop.jpg"
        var fanart = seed
        fanart.newName = "FanArt.jpg"
        let assets = WorkDetailInput.BaseAssets([season, disabled, fanart, seed])
        XCTAssertEqual(assets.poster, seed)
        XCTAssertEqual(assets.fanart, [fanart])
        XCTAssertNil(WorkDetailInput.BaseAssets([season]).poster)
        XCTAssertFalse(WorkDetailInput.BaseAssets([season]).hasMainArtwork)
    }

    func testPreviewSourceIndexPreservesNestedPathsAndExplicitRoots() throws {
        let seed = makeSamplePlan()
        var group = try XCTUnwrap(seed.groups.first)
        let roots = [PlanRoot(folderId: "/影视", name: "电影"), PlanRoot(folderId: "/影视/动漫", name: "动漫")]
        let plan = ScrapePlan(id: "multi", accountId: seed.accountId, provider: seed.provider, createdAt: Date(),
                              roots: roots, groups: [group], actions: seed.actions, flags: [])
        group.folderId = "/影视/动漫/作品"
        XCTAssertEqual(PreviewSectionGrouping.source(plan: plan, group: group), roots.last)
        group.sourceRootId = roots[0].folderId
        XCTAssertEqual(PreviewSectionGrouping.source(plan: plan, group: group), roots.first)
        group.sourceRootId = nil
        group.folderId = "/影视库/作品"
        XCTAssertNil(PreviewSectionGrouping.source(plan: plan, group: group))
        XCTAssertEqual(PreviewSectionGrouping.source(plan: seed, group: group), seed.roots.first)
    }

    @MainActor
    func testSinglePlanAndAccountUseTheSamePendingRulesAsTaskList() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let plan = makeSamplePlan()
        let other = ScrapePlan(id: "other", accountId: "other-account", provider: plan.provider, createdAt: Date(),
                               roots: plan.roots, groups: plan.groups, actions: plan.actions, flags: [])
        store.savePlan(plan)
        store.savePlan(other)
        XCTAssertEqual(store.pendingPlans.count, 2)
        XCTAssertEqual(store.pendingPlans(accountId: plan.accountId).map(\.id), [plan.id])
        XCTAssertEqual(store.pendingPlan(id: plan.id)?.actions, store.pendingPlans.last?.actions)
        store.cancelPendingPlan(id: plan.id)
        XCTAssertNil(store.pendingPlan(id: plan.id))
        XCTAssertNil(store.pendingPlan(id: "missing"))
        XCTAssertTrue(store.pendingPlans(accountId: plan.accountId).isEmpty)
        XCTAssertEqual(store.pendingPlans.map(\.id), [other.id])
    }

    @MainActor
    func testDeviceReorderingPersistsWithoutSwitchingAccounts() async throws {
        let suite = "device-order-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var writes = 0
        let store = AccountStore(defaults: defaults) { _, _ in writes += 1; return true }
        let a = try store.upsert(provider: .guangya, label: "相同名称", secret: "a")
        let b = try store.upsert(provider: .guangya, label: "相同名称", secret: "b")
        let c = try store.upsert(provider: .p123, label: "相同名称", secret: "c")
        let initial = [a.id, b.id, c.id]
        store.moveAccounts(from: IndexSet(integer: 0), to: 3, displayedIDs: initial)
        XCTAssertEqual(store.accounts, [b, c, a])
        let reopened = AccountStore(defaults: defaults)
        XCTAssertEqual(reopened.accounts, [b, c, a])
        XCTAssertEqual(reopened.activeAccountId, c.id)
        let order = [b.id, c.id, a.id]
        store.moveAccounts(from: IndexSet(integer: 1), to: 0, displayedIDs: initial)
        store.moveAccounts(from: IndexSet(integer: 3), to: 0, displayedIDs: order)
        store.moveAccounts(from: IndexSet(integer: 1), to: 4, displayedIDs: order)
        store.moveAccounts(from: IndexSet(integer: 1), to: 2, displayedIDs: order)
        XCTAssertEqual(store.accounts, [b, c, a])
        store.moveAccounts(from: IndexSet(integer: 2), to: 0, displayedIDs: order)
        XCTAssertEqual(store.accounts, [a, b, c])
        XCTAssertEqual(store.activeAccountId, c.id)
        XCTAssertEqual(writes, 3)
    }

    @MainActor
    func testLoginOnlyPublishesAccountAfterSecretCommitAndKeepsRenamedLabel() throws {
        let suite = "login-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var writable = false
        var writes = 0
        let store = AccountStore(defaults: defaults) { _, _ in
            writes += 1
            return writable
        }
        XCTAssertThrowsError(try store.upsert(provider: .guangya, label: "初次", secret: "test"))
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertNil(store.activeAccountId)
        writable = true
        let account = try store.upsert(provider: .guangya, label: "初次", extra: ["sub": "one"], secret: "test")
        store.rename(id: account.id, label: "自定名称")
        let again = try store.upsert(provider: .guangya, label: "再次", secret: "test", dedupeSub: "one")
        XCTAssertEqual(again.id, account.id)
        XCTAssertEqual(again.label, "自定名称")
        writable = false
        XCTAssertThrowsError(try store.upsert(provider: .guangya, label: "旧页", extra: ["sub": "changed"], secret: "test", targetId: account.id))
        XCTAssertThrowsError(try store.upsert(provider: .p123, label: "错盘", secret: "test", targetId: account.id))
        XCTAssertThrowsError(try store.upsert(provider: .webdav, label: "已移除", secret: "test", targetId: "gone"))
        XCTAssertEqual(writes, 4)
        XCTAssertEqual(store.accounts, [again])
        XCTAssertEqual(AccountStore(defaults: defaults).accounts, [again])
    }

    func testStorageTallyReadsOnlyRequestedFilesAndToleratesMissingFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, bytes) in [("plans.json", 23), ("tasks.json", 444), ("task_queue.json", 11)] {
            try Data(repeating: 0, count: bytes).write(to: dir.appendingPathComponent(name))
        }
        XCTAssertEqual(AppDirs.storedSize(in: dir, files: ["plans.json", "task_queue.json"]), 34)
        XCTAssertEqual(AppDirs.storedSize(in: dir, files: ["tasks.json", "organized_history.json"]), 444)
        XCTAssertEqual(AppDirs.storedSize(in: dir, files: ["last_crash.txt"]), 0)
        XCTAssertEqual(AppDirs.directorySize(dir), 478)
    }

    func testMediaFiltersKeepAnimatedMoviesAsFilmsAndExposeThemInAnimation() {
        let movie = makeSamplePlan().groups[0]
        var variety = movie
        variety.kind = "tv"
        variety.genreIds = [10764]
        var tv = movie
        tv.kind = "tv"
        var collection = movie
        collection.kind = "collection"
        var animatedMovie = movie
        animatedMovie.genreIds = [16]
        var animatedShow = tv
        animatedShow.genreIds = [16]
        let groups = [movie, variety, tv, collection, animatedMovie, animatedShow]
        XCTAssertEqual(PreviewFilter.apply(groups: groups, kind: .movie, query: ""), [movie, animatedMovie])
        XCTAssertEqual(PreviewFilter.apply(groups: groups, kind: .tv, query: "").count, 1)
        XCTAssertEqual(PreviewFilter.apply(groups: groups, kind: .variety, query: "").count, 1)
        XCTAssertEqual(PreviewFilter.apply(groups: groups, kind: .animation, query: ""), [animatedMovie, animatedShow])
        XCTAssertEqual(PreviewFilter.apply(groups: groups, kind: .collection, query: "").count, 1)
        XCTAssertEqual(PreviewSectionGrouping.category(plan: makeSamplePlan(), group: collection), "合集")
        XCTAssertEqual(PreviewFilterKind.visibleCases.map(\.rawValue), ["全部", "电影", "剧集", "综艺", "动漫", "合集"])
        XCTAssertEqual(PreviewFilter.mediaKind(tv, sourceName: "番剧"), .animation)
        XCTAssertEqual(AdaptiveDirectoryPlanner.categoryDir(for: animatedMovie), "电影")

        var plan = makeSamplePlan()
        plan.groups = [animatedMovie]
        let result = PreviewWorkspaceScope.Results([plan])
        XCTAssertEqual(result.filters, ["电影", "动漫"])
        XCTAssertEqual(result.sections(manual: false, category: nil, query: "").map(\.title), ["电影"])
        for filter in ["电影", "动漫"] {
            XCTAssertEqual(result.sections(manual: false, category: filter, query: "").flatMap(\.works).map(\.group), [animatedMovie])
        }
    }

    func testMediaCountDeduplicatesVersionsAndCollectionMembership() {
        var plan = makeSamplePlan()
        var sameMovieAnotherVersion = plan.groups[0]
        sameMovieAnotherVersion.folderId = "another-version"
        plan.groups.append(sameMovieAnotherVersion)
        XCTAssertEqual(plan.uniqueMediaCount, 1)
        plan.groups[0].kind = "collection"
        // 同一电影既单独存在又出现在合集里，仍只计一部。
        XCTAssertEqual(plan.uniqueMediaCount, 1)
    }

    func testReviewDispositionDoesNotChangePlanIdentity() {
        var plan = makeSamplePlan()
        let original = PlanStore.shared.key(plan)
        plan.reviewDisposition = "started"
        XCTAssertEqual(PlanStore.shared.key(plan), original)
    }

    @MainActor
    func testQueueFreezesAcceptedIdsInsteadOfExecutingFutureRecognitionResults() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-scope-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = TaskQueue(storageURL: url)
        var plan = makeSamplePlan()
        let accepted = ExecutionEngine.executableActionIds(plan: plan)
        let queued = queue.enqueue(plan: plan)
        plan.actions.removeFirst()
        XCTAssertEqual(queued.actionIds, accepted)
        XCTAssertEqual(queued.actionCount, accepted.count)
        let reloaded = TaskQueue(storageURL: url)
        XCTAssertEqual(reloaded.items.first?.actionIds, accepted)
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: plan, requested: queued.actionIds), ["a2"])
    }

    func testLegacyPlanAndMetadataDecodeWithOptionalWorkflowFields() throws {
        let plan = makeSamplePlan()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        json.removeValue(forKey: "reviewDisposition")
        let loaded = try JSONDecoder().decode(ScrapePlan.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(loaded.reviewDisposition)
        XCTAssertEqual(loaded.actions.count, plan.actions.count)
        let oldMovie = Data("{\"kind\":\"movie\",\"id\":1,\"title\":\"Title\",\"year\":\"2020\",\"overview\":\"\"}".utf8)
        XCTAssertNil(try JSONDecoder().decode(MatchInfo.self, from: oldMovie).genreIds)
    }

    func testDirectoryCoverageUsesAncestryAndPathBoundaries() {
        let graph = ["child": "parent", "parent": "root", "cycle": "cycle"]
        XCTAssertTrue(ScanPlanUpdater.contains("child", root: "root", parents: graph, paths: false))
        XCTAssertFalse(ScanPlanUpdater.contains("cycle", root: "root", parents: graph, paths: false))
        XCTAssertTrue(ScanPlanUpdater.overlap([PlanRoot(folderId: "parent", name: "")], [PlanRoot(folderId: "child", name: "")], parents: graph, paths: false))
        XCTAssertFalse(ScanPlanUpdater.contains("/movies2/file", root: "/movies", parents: [:], paths: true))
        XCTAssertTrue(ScanPlanUpdater.contains("/movies/show/file", root: "/movies", parents: [:], paths: true))
    }

    func testWebDavIdentityRequiresStrongEvidence() {
        let before = CloudEntry(fileId: "/old", fileName: "A.mkv", isDir: false, size: 100, etag: "\"hash\"")
        let renamed = CloudEntry(fileId: "/new", fileName: "B.mkv", isDir: false, size: 100, etag: "\"hash\"")
        let replaced = CloudEntry(fileId: "/old", fileName: "A.mkv", isDir: false, size: 101, etag: "\"other\"")
        XCTAssertTrue(ScanPlanUpdater.sameSource(before, renamed, paths: true))
        XCTAssertFalse(ScanPlanUpdater.sameSource(before, replaced, paths: false))
        let weak = CloudEntry(fileId: "/old", fileName: "A.mkv", isDir: false, size: 100, etag: "W/\"hash\"")
        XCTAssertFalse(ScanPlanUpdater.sameSource(weak, weak, paths: true))
    }

    @MainActor
    func testPartialExecutionKeepsRemainingAndReservationSurvivesHistoryDeletion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var plan = makeSamplePlan(); plan.reviewDisposition = "pending"; store.savePlan(plan)
        let begun = store.markExecutionStarted(plan, requested: ["a1"], runId: "run-A")
        var run = sampleRun(total: 1, completed: 1, succeeded: 1)
        run.executionSnapshot = plan.executionSnapshot(actionIds: ["a1"])
        store.saveTask(run)
        XCTAssertEqual(begun.reviewDisposition, "pending")
        let remaining = try XCTUnwrap(store.pendingPlans.first)
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: remaining), ["a2"])
        XCTAssertFalse(remaining.actions.first { $0.id == "a1" }!.selected)
        store.deleteTask(id: run.id)
        let reloaded = PlanAndTaskStore(storageURL: dir)
        let restored = try XCTUnwrap(reloaded.pendingPlans.first)
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: restored), ["a2"])
        let final = reloaded.markExecutionStarted(restored, requested: ["a2"], runId: "run-B")
        XCTAssertEqual(final.reviewDisposition, "started")
        XCTAssertEqual(Set(final.executionRunIds ?? []), ["run-A", "run-B"])
    }

    func testDefaultExecutionCannotResubmitHistoricalOperations() {
        var plan = makeSamplePlan(); plan.submittedActionIds = ["a1"]
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: plan), ["a2"])
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: plan, requested: ["a1"]), ["a1"])
    }

    func testStoppedWorkLogsStayWithinAttemptAndKeepEmptyWorksEmpty() {
        var plan = makeSamplePlan()
        plan.actions.append(videoAction(id: "a10", fileId: "other", groupId: "g2"))
        plan.actions.append(videoAction(id: "pending", fileId: "pending", groupId: "g3"))
        var run = TaskRun(id: "stop", planId: plan.id, accountId: plan.accountId, provider: plan.provider,
                          sourceLabel: "", status: "stopped", total: 4, completed: 2, succeeded: 2, failed: 0,
                          message: "", startedAt: Date(), finishedAt: nil, errors: [])
        run.executionSnapshot = plan
        func journal(_ id: String, attempt: String = "stop") -> JournalRow {
            JournalRow(runId: attempt, actionId: id, op: "rename", fileId: id, parentId: "root",
                       destParentId: nil, oldName: "same", newName: "same.mkv")
        }
        func receipt(_ id: String, attempt: String = "stop", account: String? = nil) -> ReversibleWalRecord {
            ReversibleWalRecord(taskId: attempt, accountId: account ?? plan.accountId, actionId: id,
                                operation: "upload", sequence: 1)
        }
        let rows = [journal("a1"), journal("a10"), journal("a1", attempt: "previous"), journal("helper")]
        let wal = [receipt("a1"), receipt("a1:backup"), receipt("a10"), receipt("a10:backup"),
                   receipt("a2", attempt: "previous"), receipt("a2", account: "other")]
        func check(_ group: String?, _ expectedJournal: [String], _ expectedWal: [String]) {
            let result = TaskLogScope.records(for: run, groupId: group, journal: rows, wal: wal)
            XCTAssertEqual(result.journal.map(\.actionId), expectedJournal)
            XCTAssertEqual(result.wal.map(\.actionId), expectedWal)
        }
        check("g1", ["a1"], ["a1", "a1:backup"])
        check("g2", ["a10"], ["a10", "a10:backup"])
        check("g3", [], [])
        check(nil, ["a1", "a10", "helper"], ["a1", "a1:backup", "a10", "a10:backup"])
        run.executionSnapshot = nil
        check("g1", [], [])
        check(nil, ["a1", "a10", "helper"], ["a1", "a1:backup", "a10", "a10:backup"])
    }

    func testWorkLogScopeSeparatesSameTitleAndPrefixCollisions() {
        var plan = makeSamplePlan()
        let movie = plan.groups[0]
        plan.groups.append(PlanGroup(id: "g2", kind: movie.kind, tmdbId: movie.tmdbId, title: movie.title, year: movie.year,
            posterPath: movie.posterPath, folderId: "f2", folderName: "Second", folderNewName: nil,
            rating: nil, confidence: nil, note: nil, warn: nil, actionIds: ["a10", "a1:backup"]))
        plan.actions += [videoAction(id: "a10", fileId: "vid2", groupId: "g2"),
                         videoAction(id: "a1:backup", fileId: "vid3", groupId: "g2")]
        let scope = TaskLogScope(plan: plan, groupId: "g1")
        XCTAssertTrue(scope.contains(actionId: "a1"))
        XCTAssertTrue(scope.contains(actionId: "a2"))
        XCTAssertFalse(scope.contains(actionId: "a10"))
        XCTAssertFalse(scope.contains(actionId: "a10:finalize"))
        XCTAssertFalse(scope.contains(actionId: "a1:backup"), "完整动作 ID 的归属优先于后缀推断")
        XCTAssertFalse(scope.contains(actionId: "substitution:a1:backup"))
        XCTAssertTrue(TaskLogScope(plan: plan, groupId: "g2").contains(actionId: "substitution:a1:backup"))
        XCTAssertFalse(scope.contains(actionId: "a1-other"))
    }

    func testWorkLogScopeIncludesOnlyItsDirectoryDependenciesAndDerivedSteps() {
        var plan = sharedDirectoryPlan()
        plan.actions.append(PlanAction(id: "work-B", op: "move", groupId: "g2", fileId: "vid-B", parentId: "f1",
            oldName: "B.mkv", newName: "B.mkv", destParentId: nil, destRef: "mkdir-B", kind: "file", mediaKind: "movie",
            tmdbId: 42, season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil))
        let scope = TaskLogScope(plan: plan, groupId: "g2")
        for id in ["work-B", "mkdir-B", "category", "category:finalize", "work-B:backup", "substitution:work-B", "substitution-name:work-B"] {
            XCTAssertTrue(scope.contains(actionId: id), id)
        }
        for id in ["rename-A", "mkdir-A", "mkdir-A:finalize", "undo-root", "backup-root:0"] {
            XCTAssertFalse(scope.contains(actionId: id), id)
        }
    }

    func testWorkLogScopeStaysOnExecutionSnapshotAndMissingScopeDoesNotShowAll() {
        var plan = makeSamplePlan()
        let snapshot = plan.executionSnapshot(actionIds: ["a1"])
        plan.actions = [videoAction(id: "later", fileId: "new-video")]
        let scope = TaskLogScope(plan: snapshot, groupId: "g1")
        XCTAssertTrue(scope.contains(actionId: "a1"))
        XCTAssertFalse(scope.contains(actionId: "a2"))
        XCTAssertFalse(scope.contains(actionId: "later"))
        XCTAssertFalse(TaskLogScope(plan: nil, groupId: "g1").contains(actionId: "a1"))
        XCTAssertFalse(TaskLogScope(plan: snapshot, groupId: "missing").contains(actionId: "a1"))
    }

    @MainActor
    func testSubmittedWorkWithOnlyDisabledRemainderDoesNotLeaveEmptyCard() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var plan = makeSamplePlan(); plan.actions[1].enabled = false; plan.actions[1].selected = false
        store.savePlan(plan)
        let begun = store.markExecutionStarted(plan, requested: ["a1"], runId: "cancelled-run")
        XCTAssertEqual(begun.reviewDisposition, "started")
        var run = sampleRun(total: 1, completed: 0, succeeded: 0); run.status = "stopped"
        run.executionSnapshot = plan.executionSnapshot(actionIds: ["a1"]); store.saveTask(run)
        XCTAssertTrue(store.pendingPlans.isEmpty)
        XCTAssertTrue(store.pendingProjection(begun).groups.isEmpty)
        XCTAssertEqual(store.tasks.count, 1)
        XCTAssertEqual(store.plans[0].actions.count, 2)
    }

    func testLegacyTaskControlDecodesWithoutUnverifiedAssetFields() throws {
        let previous = TaskControl(taskId: "old", accountId: "acct", mode: "undo", state: "needs_backup_choice", acceptedSubstitutions: ["poster:backup"])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(previous)) as? [String: Any])
        json.removeValue(forKey: "unverifiedAssetIds")
        json.removeValue(forKey: "acceptedUnverifiedAssetIds")
        let loaded = try JSONDecoder().decode(TaskControl.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(loaded.unverifiedAssetIds.isEmpty)
        XCTAssertTrue(loaded.acceptedUnverifiedAssetIds.isEmpty)
        XCTAssertEqual(loaded.acceptedSubstitutions, ["poster:backup"])
    }

    @MainActor
    func testUnverifiedAssetConsentPersistsAndMergesAcrossChoices() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("asset-choice-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let taskId = UUID().uuidString
        let previous = TaskControl(taskId: taskId, accountId: "acct", mode: "undo", state: "needs_asset_choice",
            acceptedSubstitutions: ["poster:backup"], unverifiedAssetIds: ["row-second"], acceptedUnverifiedAssetIds: ["row-first"])
        try JSONEncoder().encode([taskId: previous]).write(to: url)
        let controls = TaskCancellation(storageURL: url)
        let loaded = try XCTUnwrap(controls.controls[taskId])
        XCTAssertEqual(loaded.state, "needs_asset_choice")
        XCTAssertEqual(loaded.unverifiedAssetIds, ["row-second"])
        let requested = try controls.request(taskId: taskId, accountId: "acct", undo: true,
            acceptedUnverifiedAssetIds: ["row-second", "row-first"])
        XCTAssertEqual(requested.state, "requested")
        XCTAssertEqual(requested.acceptedUnverifiedAssetIds, ["row-first", "row-second"])
        XCTAssertEqual(requested.acceptedSubstitutions, ["poster:backup"])
        let reloaded = TaskCancellation(storageURL: url)
        XCTAssertEqual(reloaded.controls[taskId]?.acceptedUnverifiedAssetIds, requested.acceptedUnverifiedAssetIds)
        XCTAssertThrowsError(try reloaded.request(taskId: taskId, accountId: "acct", undo: true), "requested / undoing不可重复提交")
    }

    @MainActor
    func testFix8StartedPlanRecoversUnsubmittedUnmatchedSourceAfterReload() throws {
        for useSnapshot in [false, true] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PlanAndTaskStore(storageURL: dir)
            var plan = makeSamplePlan()
            plan.reviewDisposition = "started"
            plan.groups[0].kind = "tv"
            plan.actions[1].enabled = false
            plan.actions[1].selected = false
            plan.actions.append(videoAction(id: "pending-episode", fileId: "vid2", operation: "unmatched"))
            if useSnapshot {
                var run = sampleRun(total: 1, completed: 1, succeeded: 1)
                run.executionSnapshot = plan.executionSnapshot(actionIds: ["a1"])
                store.saveTask(run)
            } else { plan.submittedActionIds = ["a1"] }
            store.savePlan(plan)
            let reloaded = PlanAndTaskStore(storageURL: dir)
            let recovered = try XCTUnwrap(reloaded.pendingPlans.first)
            XCTAssertEqual(recovered.id, plan.id)
            XCTAssertEqual(recovered.reviewDisposition, "pending")
            XCTAssertEqual(recovered.groups.map(\.id), ["g1"])
            XCTAssertEqual(recovered.manualMatchActions(groupId: "g1").map(\.id), ["pending-episode"])
            XCTAssertTrue(recovered.submittedActionIds?.contains("a1") == true)
            XCTAssertFalse(recovered.actions.first { $0.id == "a1" }!.selected)
            XCTAssertTrue(ExecutionEngine.executableActionIds(plan: recovered).isEmpty)
            var edited = recovered
            edited.actions.removeAll { $0.id == "pending-episode" }
            edited.actions.append(videoAction(id: "recognized-episode", fileId: "vid2"))
            try reloaded.saveEditedPlan(edited, original: recovered)
            let afterEdit = PlanAndTaskStore(storageURL: dir)
            if useSnapshot { afterEdit.deleteTask(id: "history") }
            let ready = try XCTUnwrap(PlanAndTaskStore(storageURL: dir).pendingPlans.first)
            XCTAssertTrue(ready.submittedActionIds?.contains("a1") == true, "迁移后删除旧历史仍保留提交证据")
            XCTAssertEqual(ExecutionEngine.executableActionIds(plan: ready), ["recognized-episode"])
            XCTAssertFalse(ExecutionEngine.executableActionIds(plan: ready).contains("a1"))
            let begun = afterEdit.markExecutionStarted(ready, requested: ["recognized-episode"], runId: "next")
            XCTAssertEqual(begun.reviewDisposition, "started")
            XCTAssertTrue(afterEdit.pendingPlans.isEmpty, "已提交作品的禁用素材残留不能再生成空卡片")
        }
    }

    @MainActor
    func testFix8StartedRecoveryRejectsUntrustedScopeAndSubmittedSources() throws {
        for evidence in ["absent", "empty", "stale", "same-source", "disabled-only", "done-unmatched", "wrong-account"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PlanAndTaskStore(storageURL: dir)
            var plan = makeSamplePlan()
            plan.reviewDisposition = "started"
            plan.actions[1].enabled = false
            plan.actions[1].selected = false
            if !["absent", "empty", "wrong-account"].contains(evidence) { plan.submittedActionIds = evidence == "stale" ? ["not-in-plan"] : ["a1"] }
            if evidence == "empty" { plan.submittedActionIds = [] }
            if evidence != "disabled-only" {
                var unmatched = videoAction(id: "pending", fileId: evidence == "same-source" ? "vid1" : "vid2", operation: "unmatched")
                unmatched.done = evidence == "done-unmatched"
                plan.actions.append(unmatched)
            }
            if evidence == "wrong-account" {
                let source = sampleRun(total: 1, completed: 1, succeeded: 1)
                var run = TaskRun(id: source.id, planId: plan.id, accountId: "different-account", provider: source.provider,
                    sourceLabel: source.sourceLabel, status: source.status, total: 1, completed: 1, succeeded: 1, failed: 0,
                    message: "", startedAt: Date(), finishedAt: Date(), errors: [])
                run.executionSnapshot = plan.executionSnapshot(actionIds: ["a1"])
                store.saveTask(run)
            }
            store.savePlan(plan)
            XCTAssertTrue(PlanAndTaskStore(storageURL: dir).pendingPlans.isEmpty, evidence)
        }
    }

    @MainActor
    func testFix8RecoveryDoesNotExposeCancelledOrActivePlan() throws {
        for status in ["cancelled", "running", "paused", "queued"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PlanAndTaskStore(storageURL: dir)
            var plan = makeSamplePlan()
            plan.reviewDisposition = status == "cancelled" ? "cancelled" : "started"
            plan.submittedActionIds = ["a1"]
            plan.actions.append(videoAction(id: "pending", fileId: "vid2", operation: "unmatched"))
            store.savePlan(plan)
            if status == "queued" {
                let item = TaskQueue.shared.enqueue(plan: plan)
                defer { TaskQueue.shared.remove(id: item.id) }
                XCTAssertTrue(PlanAndTaskStore(storageURL: dir).pendingPlans.isEmpty)
            } else {
                if status != "cancelled" {
                    var run = sampleRun(total: 1, completed: 0, succeeded: 0)
                    run.status = status
                    store.saveTask(run)
                }
                XCTAssertTrue(PlanAndTaskStore(storageURL: dir).pendingPlans.isEmpty, status)
            }
        }
    }

    @MainActor
    func testOldPersistedGhostCardIsHiddenWithoutRemovingHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var plan = makeSamplePlan()
        plan.reviewDisposition = "pending"; plan.submittedActionIds = ["a1"]
        plan.actions[1].enabled = false; plan.actions[1].selected = false
        store.savePlan(plan)
        let reloaded = PlanAndTaskStore(storageURL: dir)
        XCTAssertTrue(reloaded.pendingPlans.isEmpty)
        XCTAssertEqual(reloaded.plans[0].actions.map(\.id), ["a1", "a2"])
        XCTAssertEqual(reloaded.plans[0].submittedActionIds, ["a1"])
    }

    @MainActor
    func testUnselectedRemainderAndUntouchedDisabledWorkStayEditable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var plan = makeSamplePlan(); plan.actions[1].selected = false
        store.savePlan(plan)
        let begun = store.markExecutionStarted(plan, requested: ["a1"], runId: "run")
        XCTAssertEqual(begun.reviewDisposition, "pending")
        XCTAssertEqual(store.pendingPlans.count, 1, "未勾选不等于禁用或取消")
        var untouched = makeSamplePlan()
        for index in untouched.actions.indices { untouched.actions[index].enabled = false; untouched.actions[index].selected = false }
        let untouchedStore = PlanAndTaskStore(storageURL: dir.appendingPathComponent("untouched"))
        untouchedStore.savePlan(untouched)
        XCTAssertEqual(untouchedStore.pendingPlans.count, 1, "尚未提交的作品仍允许在预览调整策略")
    }

    @MainActor
    func testUnsubmittedDisabledVideoInPartiallySubmittedGroupStaysVisible() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var plan = makeSamplePlan(); plan.actions[1].enabled = false
        var otherVideo = videoAction(id: "another-video", fileId: "vid2")
        otherVideo.enabled = false; otherVideo.selected = false
        plan.actions.append(otherVideo); store.savePlan(plan)
        _ = store.markExecutionStarted(plan, requested: ["a1"], runId: "run")
        let remainder = try XCTUnwrap(store.pendingPlans.first)
        XCTAssertEqual(remainder.groups.map(\.id), ["g1"])
        XCTAssertEqual(remainder.manualMatchActions(groupId: "g1").map(\.fileId), ["vid2"])
    }

    @MainActor
    func testSubmittedGroupKeepsUnmatchedFilesForManualRecognition() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var plan = makeSamplePlan(); plan.actions[1].enabled = false
        plan.actions.append(videoAction(id: "unmatched-episode", fileId: "vid2", operation: "unmatched"))
        store.savePlan(plan)
        _ = store.markExecutionStarted(plan, requested: ["a1"], runId: "run")
        let remainder = try XCTUnwrap(store.pendingPlans.first)
        XCTAssertEqual(remainder.groups.map(\.id), ["g1"])
        XCTAssertEqual(remainder.manualMatchActions(groupId: "g1").map(\.id), ["unmatched-episode"])
    }

    @MainActor
    func testCancellingPendingPlanDoesNotLeaveAnEditablePreview() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let plan = makeSamplePlan(); store.savePlan(plan)
        let original = try XCTUnwrap(store.pendingPlans.first)
        store.cancelPendingPlan(id: plan.id)
        XCTAssertNil(store.pendingPlans.first { $0.id == plan.id })
        XCTAssertThrowsError(try store.saveEditedPlan(original, original: original))
        XCTAssertEqual(store.plans.first?.reviewDisposition, "cancelled")
        XCTAssertTrue(store.tasks.isEmpty)
    }

    @MainActor
    func testScanPropagatesDiscoveredRootParentToFolderRename() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let video = CloudEntry(fileId: "episode", fileName: "Show.S01E01.mkv", isDir: false, size: 100, parentFileId: "show")
        let drive = MockScrapeDrive(tree: ["show": [video]], parents: ["show": "parent", "parent": "0"])
        let provider = MockScannerTmdb(movies: [:], shows: ["show": MatchInfo(kind: "tv", id: 777, title: "Show", year: "2020")], seasonCounts: [:])
        let plan = try await ScanPlanUpdater.scan(roots: [PlanRoot(folderId: "show", name: "Raw Show")],
            drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        XCTAssertEqual(plan.roots.first?.parentId, "parent")
        XCTAssertEqual(plan.scanParents?["show"], "parent")
        let rename = try XCTUnwrap(plan.actions.first { $0.op == "rename" && $0.kind == "folder" && $0.fileId == "show" })
        XCTAssertEqual(rename.parentId, "parent")
    }

    func testExplicitEmptyRootParentIsPreservedAndUnknownParentIsNotInvented() async throws {
        let video = CloudEntry(fileId: "episode", fileName: "Show.S01E01.mkv", isDir: false, parentFileId: "show")
        let provider = MockScannerTmdb(movies: [:], shows: ["show": MatchInfo(kind: "tv", id: 777, title: "Show", year: "2020")], seasonCounts: [:])
        let parents: [String?] = ["", nil]
        for parent in parents {
            let plan = try await Scanner.scan(roots: [PlanRoot(folderId: "show", name: "Show", parentId: parent)],
                drive: MockScrapeDrive(tree: ["show": [video]]), tmdbProvider: provider,
                globalPolicies: DefaultPolicies(), persistResult: false)
            let rename = try XCTUnwrap(plan.actions.first { $0.op == "rename" && $0.kind == "folder" && $0.fileId == "show" })
            XCTAssertEqual(rename.parentId, parent)
            XCTAssertEqual(plan.roots[0].parentId, parent)
        }
    }

    @MainActor
    func testStaleAsyncEditCannotOverwriteMergedOrUpdatedPlan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var original = makeSamplePlan(); original.reviewDisposition = "pending"; store.savePlan(original)
        let captured = store.pendingProjection(original)
        var updated = original; updated.groups[0].title = "扫描更新后的标题"
        try store.commitScan(updated, replacing: [original.id])
        XCTAssertThrowsError(try store.saveEditedPlan(captured, original: captured))
        XCTAssertEqual(store.plans.first?.groups.first?.title, "扫描更新后的标题")
        store.deletePlan(id: original.id)
        XCTAssertThrowsError(try store.saveEditedPlan(captured, original: captured))
        XCTAssertTrue(store.plans.isEmpty)
    }

    @MainActor
    func testFailedScanCommitDoesNotPublishOrRemoveOldPlan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let original = makeSamplePlan(); store.savePlan(original)
        try FileManager.default.removeItem(at: dir)
        try Data("not-a-directory".utf8).write(to: dir)
        var replacement = original; replacement.groups[0].title = "不能提交"
        XCTAssertThrowsError(try store.commitScan(replacement, replacing: [original.id]))
        XCTAssertEqual(store.plans.first?.groups.first?.title, original.groups.first?.title)
    }

    @MainActor
    func testRepeatedScanUpdatesOneCardAddsRemovesFilesAndKeepsDeselection() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let root = PlanRoot(folderId: "root", name: "影视", parentId: "0")
        let folder = CloudEntry(fileId: "show", fileName: "Show", isDir: true, parentFileId: "root")
        func episode(_ number: Int) -> CloudEntry {
            CloudEntry(fileId: "e\(number)", fileName: String(format: "Show.S01E%02d.mkv", number), isDir: false, size: 1024,
                       parentFileId: "show", etag: "episode-\(number)")
        }
        let provider = MockScannerTmdb(movies: [:], shows: ["show": MatchInfo(kind: "tv", id: 777, title: "Show", year: "2020")], seasonCounts: [777: [1: 10]])
        var first = try await ScanPlanUpdater.scan(roots: [root], drive: MockScrapeDrive(tree: ["root": [folder], "show": [episode(1), episode(2)]]),
            store: store, tmdbProvider: provider, preflightTmdb: false)
        let scannedSnapshot = try XCTUnwrap(first.policySnapshot)
        var fields = scannedSnapshot.nfoFields
        fields.plot.toggle()
        let savedSnapshot = PlanPolicySnapshot(defaults: scannedSnapshot.defaults, nfoFields: fields)
        first.policySnapshot = savedSnapshot
        for index in first.actions.indices { first.actions[index].selected = false }; store.savePlan(first)
        let second = try await ScanPlanUpdater.scan(roots: [root], drive: MockScrapeDrive(tree: ["root": [folder], "show": [episode(2), episode(3)]]),
            store: store, tmdbProvider: provider, preflightTmdb: false)
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(store.plans.count, 1)
        XCTAssertEqual(second.policySnapshot, savedSnapshot)
        XCTAssertFalse(second.actions.contains { $0.fileId == "e1" })
        XCTAssertTrue(second.actions.contains { $0.fileId == "e3" })
        XCTAssertTrue(second.actions.filter { $0.fileId == "e3" }.allSatisfy { !$0.selected })
        XCTAssertTrue(store.tasks.isEmpty)
    }

    @MainActor
    func testNewScanUsesCurrentFileSeparatorAndRematchUsesOriginalPlanSeparator() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let previous = AppSettings.shared.policies
        defer { AppSettings.shared.policies = previous }

        let roots = ["show-a", "show-b"].map { PlanRoot(folderId: $0, name: "Show", parentId: "0") }
        let drive = MockScrapeDrive(tree: [
            "show-a": [CloudEntry(fileId: "episode-a", fileName: "Show.S01E01.1080p.H.265.25fps.mkv",
                isDir: false, size: 100, parentFileId: "show-a")],
            "show-b": [CloudEntry(fileId: "episode-b", fileName: "Show.S01E02.1080p.H.265.25fps.mkv",
                isDir: false, size: 200, parentFileId: "show-b")],
        ])
        let show = MatchInfo(kind: "tv", id: 777, title: "Show")
        let provider = MockScannerTmdb(movies: [:], shows: ["show": show], seasonCounts: [777: [1: 10]])
        var defaults = DefaultPolicies()
        defaults.tvNaming.fileSeparator = "_"
        AppSettings.shared.policies = defaults
        let first = try await ScanPlanUpdater.scan(roots: [roots[0]], drive: drive, store: store,
            tmdbProvider: provider, preflightTmdb: false)
        let firstEpisode = try XCTUnwrap(first.actions.first { $0.fileId == "episode-a" && $0.op == "rename" })
        XCTAssertEqual(firstEpisode.newName, "Show_S01E01_{tmdb-777}_1080p_25fps.mkv")

        defaults.tvNaming.fileSeparator = "."
        AppSettings.shared.policies = defaults
        let second = try await ScanPlanUpdater.scan(roots: [roots[1]], drive: drive, store: store,
            tmdbProvider: provider, preflightTmdb: false)
        let secondEpisode = try XCTUnwrap(second.actions.first { $0.fileId == "episode-b" && $0.op == "rename" })
        XCTAssertEqual(secondEpisode.newName, "Show.S01E02.{tmdb-777}.1080p.25fps.mkv")
        XCTAssertNotEqual(first.id, second.id)

        let group = try XCTUnwrap(first.groups.first { $0.kind == "tv" })
        let corrected = try await Scanner.replanGroup(plan: first, groupId: group.id, info: show,
            drive: drive, tmdbProvider: provider)
        XCTAssertEqual(corrected.actions.first { $0.fileId == "episode-a" && $0.op == "rename" }?.newName,
            firstEpisode.newName)
    }

    @MainActor
    func testParentAndChildScanMergeWithoutReadingUnchangedSibling() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let show = CloudEntry(fileId: "show", fileName: "Show", isDir: true, parentFileId: "root")
        let other = CloudEntry(fileId: "other", fileName: "Other", isDir: true, parentFileId: "root")
        let a = CloudEntry(fileId: "a", fileName: "Show.S01E01.mkv", isDir: false, size: 100, parentFileId: "show", etag: "a")
        let b = CloudEntry(fileId: "b", fileName: "Other.S01E01.mkv", isDir: false, size: 100, parentFileId: "other", etag: "b")
        let c = CloudEntry(fileId: "c", fileName: "Show.S01E02.mkv", isDir: false, size: 100, parentFileId: "show", etag: "c")
        let provider = MockScannerTmdb(movies: [:], shows: ["show": MatchInfo(kind: "tv", id: 777, title: "Show"), "other": MatchInfo(kind: "tv", id: 778, title: "Other")], seasonCounts: [:])
        let child = PlanRoot(folderId: "show", name: "Show", parentId: "root")
        let parent = PlanRoot(folderId: "root", name: "影视", parentId: "0")
        let initial = try await ScanPlanUpdater.scan(roots: [child], drive: MockScrapeDrive(tree: ["show": [a]]), store: store, tmdbProvider: provider, preflightTmdb: false)
        let merged = try await ScanPlanUpdater.scan(roots: [parent], drive: MockScrapeDrive(tree: ["root": [show, other], "show": [a], "other": [b]]), store: store, tmdbProvider: provider, preflightTmdb: false)
        XCTAssertEqual(initial.id, merged.id); XCTAssertEqual(merged.roots.map(\.folderId), ["root"])
        // 本次服务端未提供 other 的条目，若误读兄弟目录就会丢失 b；应使用旧快照保留它。
        let refreshed = try await ScanPlanUpdater.scan(roots: [child], drive: MockScrapeDrive(tree: ["show": [a, c]]), store: store, tmdbProvider: provider, preflightTmdb: false)
        XCTAssertEqual(store.plans.count, 1)
        XCTAssertTrue(refreshed.actions.contains { $0.fileId == "b" })
        XCTAssertTrue(refreshed.actions.contains { $0.fileId == "c" })
    }

    @MainActor
    func testUnchangedFilesKeepManualMatchAndArchiveOnRescan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let previous = AppSettings.shared.policies
        defer { AppSettings.shared.policies = previous }
        var defaults = DefaultPolicies()
        defaults.renameFiles = false
        AppSettings.shared.policies = defaults

        let root = PlanRoot(folderId: "root", name: "影视", parentId: "0")
        let folder = CloudEntry(fileId: "show", fileName: "Show", isDir: true, parentFileId: "root")
        let file = CloudEntry(fileId: "manual-video", fileName: "Show.S01E01.mkv", isDir: false, size: 100, parentFileId: "show", etag: "unchanged")
        let drive = MockScrapeDrive(tree: ["root": [folder], "show": [file]])
        let previousTarget = AppSettings.shared.archiveTargets[drive.accountId]
        AppSettings.shared.setArchiveTarget(.init(folderId: "library", displayPath: "/测试目标库"), for: drive.accountId)
        defer { AppSettings.shared.setArchiveTarget(previousTarget, for: drive.accountId) }
        let provider = MockScannerTmdb(movies: [:], shows: ["show": MatchInfo(kind: "tv", id: 777, title: "Show")], seasonCounts: [:])
        _ = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let original = try XCTUnwrap(store.pendingPlans.first)
        let originalShow = try XCTUnwrap(original.groups.first { $0.kind == "tv" })
        let first = try await Scanner.replanGroup(plan: original, groupId: originalShow.id,
            info: MatchInfo(kind: "tv", id: 888, title: "Manual Show"), drive: drive, tmdbProvider: provider)
        try store.saveEditedPlan(first, original: original)
        let saved = try XCTUnwrap(store.pendingPlans.first)
        let manualShow = try XCTUnwrap(saved.groups.first { $0.tmdbId == 888 })
        XCTAssertEqual(LibraryDestination.previewDestinations(for: manualShow, actions: saved.actions).first?.path,
                       "/测试目标库/剧集/Manual Show {tmdb-888}")
        let second = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let show = try XCTUnwrap(second.groups.first { $0.tmdbId == 888 && $0.title == "Manual Show" })
        XCTAssertEqual(show.confidence, "手动")
        let archive = try XCTUnwrap(second.actions.first {
            $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && $0.groupId == show.id
        })
        XCTAssertEqual(archive.fileId, "show")
        XCTAssertEqual(archive.parentId, "root")
        XCTAssertEqual(archive.destLabel, "测试目标库/剧集")
        XCTAssertTrue(LibraryDestination.previewDestinations(for: show, actions: second.actions)
            .contains { $0.path == "/测试目标库/剧集/Manual Show {tmdb-888}" })
        let prepared = try ExecutionEngine.preparedExecution(plan: second, actionIds: [archive.id], appliedDirectoryIds: [])
        let dependency = try XCTUnwrap(archive.destRef)
        XCTAssertEqual(prepared.actionIds, [dependency, archive.id])
        XCTAssertEqual(second.actions.first { $0.id == dependency }?.parentId, "library")

        var marked = second
        let artworkIndex = try XCTUnwrap(marked.actions.firstIndex {
            $0.groupId == show.id && $0.kind == "tvshow_nfo" && $0.enabled
        })
        marked.actions[artworkIndex].selected = false
        store.savePlan(marked)
        let rescanned = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let restored = try XCTUnwrap(rescanned.groups.first { $0.folderId == "show" && $0.tmdbId == 888 })
        XCTAssertEqual(restored.confidence, "手动")
        XCTAssertTrue(rescanned.actions.contains { $0.groupId == restored.id && $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        let asset = try XCTUnwrap(rescanned.actions.first { $0.groupId == restored.id && $0.kind == "tvshow_nfo" })
        XCTAssertTrue(asset.enabled)
        XCTAssertFalse(asset.selected)

        let rematched = try await Scanner.replanGroup(plan: rescanned, groupId: restored.id,
            info: MatchInfo(kind: "tv", id: 777, title: "Show"), drive: drive, tmdbProvider: provider)
        let renewed = try XCTUnwrap(rematched.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        XCTAssertEqual(renewed.tmdbId, 777)
        XCTAssertEqual(renewed.destLabel, archive.destLabel)
        XCTAssertEqual(rematched.actions.filter { $0.id == renewed.destRef }.count, 1)
    }

    @MainActor
    func testManualMatchKeepsArchiveWithOnlyThePreviousMoveAsParentEvidence() async throws {
        var defaults = DefaultPolicies()
        defaults.adaptiveDirectory = true
        defaults.adaptiveTargetDirId = "library"
        defaults.adaptiveTargetDirPath = "/目标库"
        defaults.adaptiveTargetAccountId = "acct_1"
        let movie = MatchInfo(kind: "movie", id: 27205, title: "盗梦空间", year: "2010")
        let replacement = MatchInfo(kind: "movie", id: 100, title: "另一部电影", year: "2011")
        let provider = MockScannerTmdb(movies: ["inception": movie], shows: [:], seasonCounts: [:])
        let file = CloudEntry(fileId: "vid1", fileName: "Inception.2010.mkv", isDir: false, parentFileId: "f1")
        let category = CloudEntry(fileId: "movies", fileName: "电影", isDir: true, parentFileId: "library")
        let drive = MockScrapeDrive(tree: ["f1": [file], "library": [category]], accountId: "acct_1")
        var plan = makeSamplePlan()
        plan.policySnapshot = .capture(defaults: defaults)
        plan.scanParents = ["f1": "inbox"]
        plan = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: defaults, drive: drive)
        let previous = try XCTUnwrap(plan.actions.firstIndex { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        plan.actions[previous].selected = false
        plan.scanParents = nil

        let edited = try await Scanner.replanGroup(plan: plan, groupId: plan.groups[0].id,
            info: replacement, drive: drive, tmdbProvider: provider)
        let group = try XCTUnwrap(edited.groups.first { $0.tmdbId == replacement.id })
        let move = try XCTUnwrap(edited.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        XCTAssertEqual(move.fileId, "f1")
        XCTAssertEqual(move.parentId, "inbox")
        XCTAssertEqual(move.destParentId, "movies")
        XCTAssertFalse(move.selected)

        let path = LibraryDestination.previewDestinations(for: group, actions: edited.actions).first
        XCTAssertEqual(path?.path, "/目标库/电影/另一部电影 (2011) {tmdb-100}")
        XCTAssertEqual(path?.selected, false)
    }

    @MainActor
    func testManualMatchOfLooseMovieArchivesWithoutMovingSharedSourceFolder() async throws {
        var defaults = DefaultPolicies()
        defaults.adaptiveDirectory = true
        defaults.adaptiveTargetDirId = "library"
        defaults.adaptiveTargetDirPath = "/目标库"
        defaults.adaptiveTargetAccountId = "acct_1"
        var plan = makeSamplePlan(fileOperation: "unmatched")
        plan.policySnapshot = .capture(defaults: defaults)
        plan.actions.removeLast()
        plan.groups[0].kind = "unmatched"
        plan.groups[0].tmdbId = nil
        plan.groups[0].actionIds = ["a1"]
        let other = CloudEntry(fileId: "other", fileName: "Other.2000.mkv", isDir: false, parentFileId: "f1")
        let file = CloudEntry(fileId: "vid1", fileName: "Inception.2010.mkv", isDir: false, parentFileId: "f1")
        let drive = MockScrapeDrive(tree: ["f1": [file, other]], accountId: "acct_1")
        let match = MatchInfo(kind: "movie", id: 27205, title: "盗梦空间", year: "2010")
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        let target = GroupMatchOverride(key: "g1", actionIds: ["a1"], season: nil, episode: nil, year: "")

        let edited = try await Scanner.replanTargetGroups(plan: plan, targets: [target],
            info: match, drive: drive, tmdbProvider: provider)
        let group = try XCTUnwrap(edited.groups.first { $0.tmdbId == match.id })
        let move = try XCTUnwrap(edited.actions.first { $0.op == "move" && $0.fileId == "vid1" })
        let workFolder = try XCTUnwrap(edited.actions.first { $0.id == move.destRef })
        let category = try XCTUnwrap(edited.actions.first { $0.id == workFolder.destRef })
        XCTAssertEqual(category.parentId, "library")
        XCTAssertEqual(category.newName, "电影")
        XCTAssertFalse(edited.actions.contains { $0.op == "move" && ($0.fileId == "f1" || $0.fileId == "other") })
        XCTAssertEqual(LibraryDestination.previewDestinations(for: group, actions: edited.actions).first?.path,
                       "/目标库/电影/盗梦空间 (2010) {tmdb-27205}")
        let prepared = try ExecutionEngine.preparedExecution(plan: edited, actionIds: [move.id], appliedDirectoryIds: [])
        XCTAssertEqual(prepared.actionIds, [category.id, workFolder.id, move.id])
    }

    @MainActor
    func testArchiveDirectoriesPersistPerAccountAndRejectForeignOrLegacyActions() async throws {
        let suite = "archive-accounts-\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: prefs)
        var legacy = DefaultPolicies()
        legacy.adaptiveDirectory = true
        legacy.adaptiveTargetDirId = "library"
        legacy.adaptiveTargetDirPath = "/旧目标库"
        settings.policies = legacy
        let targetA = ArchiveTargetDirectory(folderId: "library", displayPath: "/A 的媒体库")
        let targetB = ArchiveTargetDirectory(folderId: "library", displayPath: "/B 的媒体库")
        settings.setArchiveTarget(targetA, for: "account-a")
        XCTAssertFalse(AppSettings(defaults: prefs).policies(for: "acct_1").adaptiveDirectory)
        settings.setArchiveTarget(targetB, for: "acct_1")
        let reloaded = AppSettings(defaults: prefs)
        XCTAssertEqual(reloaded.archiveTargets["account-a"], targetA)
        XCTAssertEqual(reloaded.archiveTargets["acct_1"], targetB)
        let policiesA = reloaded.policies(for: "account-a")
        let policiesB = reloaded.policies(for: "acct_1")
        let legacyOverride = PolicyOverride(adaptiveTargetDirId: "library", adaptiveTargetDirPath: "/A 的媒体库")
        XCTAssertFalse(policiesB.applying(legacyOverride).hasArchiveTarget(for: "acct_1"))

        var plan = makeSamplePlan()
        plan.scanParents = ["f1": "inbox"]
        let category = CloudEntry(fileId: "movies", fileName: "电影", isDir: true, parentFileId: "library")
        let driveB = MockScrapeDrive(tree: ["library": [category]], accountId: plan.accountId)
        let rejected = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: policiesA, drive: driveB)
        XCTAssertFalse(rejected.actions.contains(where: AdaptiveDirectoryPlanner.isManagedArchiveAction))
        let rejectedLegacy = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: legacy, drive: driveB)
        XCTAssertFalse(rejectedLegacy.actions.contains(where: AdaptiveDirectoryPlanner.isManagedArchiveAction))

        let archived = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: policiesB, drive: driveB)
        let move = try XCTUnwrap(archived.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        XCTAssertEqual(move.archiveTargetAccountId, driveB.accountId)
        XCTAssertTrue(move.destLabel?.hasPrefix("B 的媒体库/") == true)
        XCTAssertNoThrow(try ExecutionEngine.preparedExecution(plan: archived, actionIds: [move.id], appliedDirectoryIds: []))

        var unsafe = archived
        let index = try XCTUnwrap(unsafe.actions.firstIndex { $0.id == move.id })
        for owner in [nil, "account-a"] as [String?] {
            unsafe.actions[index].archiveTargetAccountId = owner
            XCTAssertTrue(unsafe.hasUnverifiedArchiveActions)
            XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: unsafe, actionIds: [move.id], appliedDirectoryIds: []))
        }
        reloaded.setArchiveTarget(nil, for: "acct_1")
        let afterClear = AppSettings(defaults: prefs)
        XCTAssertFalse(afterClear.policies(for: "acct_1").adaptiveDirectory)
        XCTAssertEqual(afterClear.archiveTargets["account-a"], targetA)
    }

    @MainActor
    func testArchiveTargetRejectsDuplicateRetentionDirectoryAndDescendants() throws {
        let suite = "archive-retention-\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: preferences)
        let valid = ArchiveTargetDirectory(folderId: "library", displayPath: "/重复保留区备份")
        settings.setArchiveTarget(valid, for: "archive-account")

        let reserved = "/" + RetentionZoneEngine.rootDir
        let blocked = [
            ArchiveTargetDirectory(folderId: "retention", displayPath: reserved),
            ArchiveTargetDirectory(folderId: "child", displayPath: reserved + "/确定重复"),
            ArchiveTargetDirectory(folderId: reserved + "/确定重复", displayPath: "/其他目录")
        ]
        for target in blocked {
            settings.setArchiveTarget(target, for: "archive-account")
            XCTAssertEqual(settings.archiveTargets["archive-account"], valid)
            XCTAssertFalse(DefaultPolicies().withArchiveTarget(target, accountId: "archive-account")
                .hasArchiveTarget(for: "archive-account"))
        }
        XCTAssertEqual(AppSettings(defaults: preferences).archiveTargets["archive-account"], valid)
        XCTAssertTrue(settings.policies(for: "archive-account").hasArchiveTarget(for: "archive-account"))

        // Keep the old setting visible so it can be cleared, but exclude it from new archive plans.
        preferences.set(try JSONEncoder().encode(["archive-account": blocked[0]]), forKey: "account_archive_targets_v1")
        let legacy = AppSettings(defaults: preferences)
        XCTAssertEqual(legacy.archiveTargets["archive-account"], blocked[0])
        XCTAssertFalse(legacy.policies(for: "archive-account").hasArchiveTarget(for: "archive-account"))
        legacy.setArchiveTarget(nil, for: "archive-account")
        XCTAssertNil(AppSettings(defaults: preferences).archiveTargets["archive-account"])
    }

    func testRenameOnlyRoundTripRestoresChoicesAndKeepsSubmittedActions() throws {
        var plan = makeSamplePlan()
        let selectedMove = renameScopeAction("move", op: "move", group: "g1", file: "vid1", parent: "f1", name: "video.mkv")
        let oldWrite = renameScopeAction("submitted", op: "artwork", group: "g1", file: nil, parent: "f1", name: "fanart.jpg")
        plan.actions += [selectedMove, oldWrite]
        plan.actions[1].selected = false
        plan.submittedActionIds = [oldWrite.id]
        let baseline = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: NfoFieldSelection())

        let edit = BatchScrapeEdit(plan: plan, mode: .renameOnly, fallback: baseline)
        XCTAssertEqual(edit.conflicts.count, 1)
        XCTAssertNil(edit.applying(includingConflicts: false))
        let restricted = try XCTUnwrap(edit.applying(includingConflicts: true))
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: restricted), ["a1"])
        XCTAssertEqual(restricted.actions.first { $0.id == oldWrite.id }, oldWrite)
        let saved = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(restricted))
        let restored = saved.editingFilmPolicy(groupId: "g1", override: nil, fallback: baseline)
        XCTAssertEqual(restored.actions.first { $0.id == "a2" }?.selected, false)
        XCTAssertEqual(restored.actions.first { $0.id == selectedMove.id }, selectedMove)
        XCTAssertEqual(restored.actions.first { $0.id == oldWrite.id }, oldWrite)
        XCTAssertNil(restored.renameOnlySelections)
    }

    func testRenameOnlyScopeRejectsUncheckedSubtitlesAndAllowsSiblingWork() throws {
        var plan = renameScopePlan()
        plan.actions[2].selected = false
        let selected = ExecutionEngine.executableActionIds(plan: plan)
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: plan, actionIds: selected, appliedDirectoryIds: [])) {
            XCTAssertTrue($0.localizedDescription.contains("episode.srt"))
        }
        let narrowed = PlanSelection.set(plan: plan, ids: ["show"], on: false)
        XCTAssertNoThrow(try ExecutionEngine.preparedExecution(plan: narrowed,
            actionIds: ExecutionEngine.executableActionIds(plan: narrowed), appliedDirectoryIds: []))

        plan.actions[2].selected = true
        let prepared = try ExecutionEngine.preparedExecution(plan: plan, actionIds: ExecutionEngine.executableActionIds(plan: plan),
            appliedDirectoryIds: [])
        XCTAssertEqual(Set(prepared.renameFolders.keys), ["show"])
        XCTAssertEqual(Set(prepared.actionIds), ["show", "video", "subtitle", "sibling"])
        plan.scanListings = nil
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: plan,
            actionIds: ExecutionEngine.executableActionIds(plan: plan), appliedDirectoryIds: [])) {
            XCTAssertTrue($0.localizedDescription.contains("完整范围"))
        }
    }

    func testRenameOnlyScopeRejectsSharedFolderInBothDirections() throws {
        var plan = renameScopePlan()
        plan.groups[1] = PlanGroup(id: "g2", kind: "movie", tmdbId: 2, title: "另一部影片",
            year: "", posterPath: nil, folderId: "show", folderName: "剧集", folderNewName: nil,
            rating: nil, confidence: "high", note: nil, warn: nil, actionIds: [])
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: plan, actionIds: ["show", "video", "subtitle"], appliedDirectoryIds: [])) {
            XCTAssertTrue($0.localizedDescription.contains("另一部影片"))
        }
        plan = renameScopePlan()
        plan.actions.append(renameScopeAction("ancestor", group: "g2", file: "parent", parent: "0", name: "媒体", kind: "folder"))
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: plan, actionIds: ["ancestor"], appliedDirectoryIds: [])) {
            XCTAssertTrue($0.localizedDescription.contains("会同时影响") && $0.localizedDescription.contains("电视剧"))
        }
    }

    func testRenameOnlyScopeRejectsDirectoryDependencyAndLiveSubtreeChanges() async throws {
        var plan = renameScopePlan()
        let prepared = try ExecutionEngine.preparedExecution(plan: plan, actionIds: ["show", "video", "subtitle"], appliedDirectoryIds: [])
        let proof = try XCTUnwrap(prepared.renameFolders["show"])
        let unchanged = try XCTUnwrap(plan.scanListings)
        try await proof.verify(drive: MockScrapeDrive(tree: unchanged), resolveId: { $0 })
        var changed = unchanged
        changed["show", default: []].append(.init(fileId: "new", fileName: "extra.srt", isDir: false))
        do {
            try await proof.verify(drive: MockScrapeDrive(tree: changed), resolveId: { $0 })
            XCTFail("Should reject files added after scanning")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("内容已变化"))
        }
        plan.actions[1].destRef = "mkdir"
        plan.actions.append(renameScopeAction("mkdir", op: "mkdir", group: "g2", file: nil, parent: "0", name: "新目录", kind: "folder"))
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: plan, actionIds: ["video"], appliedDirectoryIds: [])) {
            XCTAssertTrue($0.localizedDescription.contains("非改名"))
        }
    }

    func testRenameOnlyCannotBeMovedByAnotherWorksAction() throws {
        var plan = renameScopePlan()
        plan.actions.append(renameScopeAction("move-show", op: "move", group: "g2", file: "show", parent: "parent", name: "剧集", kind: "folder"))
        plan.actions.append(renameScopeAction("move-sibling", op: "move", group: "g2", file: "movie", parent: "parent", name: "电影", kind: "folder"))
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: plan, actionIds: ["move-show"], appliedDirectoryIds: [])) {
            XCTAssertTrue($0.localizedDescription.contains("仅重命名"))
        }
        XCTAssertNoThrow(try ExecutionEngine.preparedExecution(plan: plan, actionIds: ["move-sibling"], appliedDirectoryIds: []))
    }

    @MainActor
    func testRenameOnlyPersistsThroughManualMatchAndRescan() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlanAndTaskStore(storageURL: directory)
        let root = PlanRoot(folderId: "root", name: "影视", parentId: "0")
        let folder = CloudEntry(fileId: "show", fileName: "Show", isDir: true, parentFileId: "root")
        let file = CloudEntry(fileId: "episode", fileName: "Show.S01E01.mkv", isDir: false, size: 100,
                              parentFileId: "show", etag: "unchanged")
        let drive = MockScrapeDrive(tree: ["root": [folder], "show": [file]], accountId: "rename-only-\(UUID().uuidString)")
        let provider = MockScannerTmdb(movies: [:], shows: ["show": MatchInfo(kind: "tv", id: 777, title: "Show")], seasonCounts: [:])
        let scanned = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let original = try XCTUnwrap(store.pendingPlans.first)
        let groupId = try XCTUnwrap(original.groups.first { $0.kind == "tv" }?.id)
        let policy = try XCTUnwrap(scanned.policySnapshot)
        try store.saveEditedPlan(original.editingFilmPolicy(groupId: groupId, override: .init(renameOnly: true), fallback: policy), original: original)
        let configured = try XCTUnwrap(store.pendingPlans.first)
        let rematched = try await Scanner.replanGroup(plan: configured, groupId: groupId,
            info: MatchInfo(kind: "tv", id: 888, title: "Manual Show"), drive: drive, tmdbProvider: provider)
        try store.saveEditedPlan(rematched, original: configured)

        let rescanned = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let work = try XCTUnwrap(rescanned.groups.first { $0.tmdbId == 888 })
        XCTAssertEqual(work.policyOverride?.renameOnly, true)
        XCTAssertEqual(work.confidence, "手动")
        let actions = rescanned.actions.filter { $0.groupId == work.id && PlanSelection.executable($0) }
        XCTAssertFalse(actions.isEmpty)
        XCTAssertTrue(actions.allSatisfy { $0.op == "rename" })
    }

    private func renameScopePlan() -> ScrapePlan {
        var plan = makeSamplePlan()
        plan.groups = [
            PlanGroup(id: "g1", kind: "tv", tmdbId: 1, title: "电视剧", year: "", posterPath: nil,
                folderId: "show", folderName: "剧集", folderNewName: nil, rating: nil, confidence: "high",
                note: nil, warn: nil, actionIds: ["show", "video", "subtitle"], policyOverride: .init(renameOnly: true)),
            PlanGroup(id: "g2", kind: "movie", tmdbId: 2, title: "电影作品", year: "", posterPath: nil,
                folderId: "movie", folderName: "电影", folderNewName: nil, rating: nil, confidence: "high",
                note: nil, warn: nil, actionIds: ["sibling"])
        ]
        plan.actions = [
            renameScopeAction("show", group: "g1", file: "show", parent: "parent", name: "剧集", kind: "folder"),
            renameScopeAction("video", group: "g1", file: "video", parent: "show", name: "episode.mkv"),
            renameScopeAction("subtitle", group: "g1", file: "subtitle", parent: "show", name: "episode.srt", kind: "subtitle"),
            renameScopeAction("sibling", group: "g2", file: "movie-video", parent: "movie", name: "movie.mkv")
        ]
        plan.scanListings = [
            "parent": [.init(fileId: "show", fileName: "剧集", isDir: true), .init(fileId: "movie", fileName: "电影", isDir: true)],
            "show": [.init(fileId: "video", fileName: "episode.mkv", isDir: false),
                     .init(fileId: "subtitle", fileName: "episode.srt", isDir: false)],
            "movie": [.init(fileId: "movie-video", fileName: "movie.mkv", isDir: false)]
        ]
        return plan
    }

    private func renameScopeAction(_ id: String, op: String = "rename", group: String, file: String?,
                                   parent: String, name: String, kind: String = "file") -> PlanAction {
        PlanAction(id: id, op: op, groupId: group, fileId: file, parentId: parent, oldName: name,
            newName: "new-" + name, destParentId: nil, destRef: nil, kind: kind, mediaKind: nil, tmdbId: nil,
            season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
    }

    func testAlreadyNamedFolderArchiveUsesScannedParentAndShowsLegacyPath() async throws {
        var defaults = DefaultPolicies()
        defaults.adaptiveDirectory = true
        defaults.adaptiveTargetDirId = "library"
        defaults.adaptiveTargetDirPath = "/目标库"
        defaults.adaptiveTargetAccountId = "acct_1"
        var plan = makeSamplePlan()
        plan.actions = []
        plan.groups[0].folderNewName = nil
        plan.scanParents = ["f1": "inbox"]
        let category = CloudEntry(fileId: "category", fileName: "电影", isDir: true, parentFileId: "library")
        let drive = MockScrapeDrive(tree: ["library": [category]], accountId: plan.accountId)
        let archive = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: defaults, drive: drive)
        var move = try XCTUnwrap(archive.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        XCTAssertEqual(move.parentId, "inbox")
        XCTAssertEqual(move.destParentId, "category")
        XCTAssertNil(move.destRef)
        XCTAssertEqual(move.destLabel, "目标库/电影")
        let path = LibraryDestination.previewDestinations(for: archive.groups[0], actions: [move])
        XCTAssertEqual(path.first?.path, "/目标库/电影/Inception.2010")
        move.destLabel = nil
        XCTAssertEqual(LibraryDestination.previewDestinations(for: archive.groups[0], actions: [move]), path)
        XCTAssertEqual(LibraryDestination.verifiedPreviewDestinations(for: archive.groups[0], actions: [move],
            accountId: plan.accountId), path)
        XCTAssertTrue(LibraryDestination.verifiedPreviewDestinations(for: archive.groups[0], actions: [move],
            accountId: "unrelated-account").isEmpty)
        move.archiveTargetAccountId = nil
        XCTAssertTrue(LibraryDestination.verifiedPreviewDestinations(for: archive.groups[0], actions: [move],
            accountId: plan.accountId).isEmpty)
    }

    func testArchiveCardShowsVerifiedExistingLocationWithoutPlanningAMove() async throws {
        var plan = makeSamplePlan()
        plan.groups[0].kind = "tv"
        let rootId = "library"
        let defaults = DefaultPolicies().withArchiveTarget(.init(folderId: rootId, displayPath: "/A1"), accountId: plan.accountId)
        plan.policySnapshot = PlanPolicySnapshot(defaults: defaults, nfoFields: NfoFieldSelection())
        let category = CloudEntry(fileId: "shows", fileName: "剧集", isDir: true)
        let existing = CloudEntry(fileId: "f1", fileName: "Inception.2010", isDir: true)
        let drive = MockScrapeDrive(tree: [rootId: [category], category.fileId: [existing]], accountId: plan.accountId)
        // Opaque directory IDs can be identified in the target listing even without a known parent.
        let applied = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: defaults, drive: drive)
        XCTAssertFalse(applied.actions.contains { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        let reloaded = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(applied))
        let preview = LibraryDestination.cardPreview(for: reloaded.groups[0], actions: reloaded.actions, plan: reloaded,
                                                     showManagedArchive: true, currentArchiveConfigured: true)
        XCTAssertEqual(preview.paths, ["/A1/剧集/Inception.2010"])
        XCTAssertNil(preview.status)
        XCTAssertTrue(LibraryDestination.cardPreview(for: reloaded.groups[0], actions: reloaded.actions, plan: reloaded,
                                                    showManagedArchive: false, currentArchiveConfigured: false).paths.isEmpty)

        let differentID = CloudEntry(fileId: "other-show", fileName: "Inception.2010", isDir: true)
        let conflictingDrive = MockScrapeDrive(tree: [rootId: [category], category.fileId: [differentID]], accountId: plan.accountId)
        plan.groups[0].folderNewName = nil
        plan.scanParents = ["f1": "source"]
        let blocked = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: defaults, drive: conflictingDrive)
        let blockedPreview = LibraryDestination.cardPreview(for: blocked.groups[0], actions: blocked.actions, plan: blocked,
                                                            showManagedArchive: true, currentArchiveConfigured: true)
        XCTAssertTrue(blockedPreview.paths.isEmpty)
        XCTAssertEqual(blockedPreview.status, "归档目录已有同名作品")
    }

    func testCollectionArchiveCardShowsSharedParentAndKeepsIndividualPaths() {
        let paths = (1...6).map { "/A1/电影/系列电影 \($0)" }
        XCTAssertEqual(LibraryDestination.cardSummaryPath(paths), "/A1/电影")
        XCTAssertEqual(LibraryDestination.cardSummaryPath(Array(paths.prefix(1))), paths[0])
        XCTAssertNil(LibraryDestination.cardSummaryPath([]))
        XCTAssertEqual(LibraryDestination.cardSummaryPath(["/A/剧集/作品", "/B/电影/作品"]), "/A/剧集/作品")
    }

    @MainActor
    func testOverlappingPausedExecutionBlocksScanCommit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let source = makeSamplePlan()
        let plan = ScrapePlan(id: "locked", accountId: "mock-scrape-acct", provider: "123", createdAt: Date(),
            roots: [PlanRoot(folderId: "0", name: "根目录")], groups: source.groups, actions: source.actions, flags: [])
        store.savePlan(plan)
        var run = TaskRun(id: "paused", planId: plan.id, accountId: plan.accountId, provider: plan.provider, sourceLabel: "",
            status: "paused", total: 1, completed: 0, succeeded: 0, failed: 0, message: "", startedAt: Date(), finishedAt: nil, errors: [])
        run.executionSnapshot = plan.executionSnapshot(actionIds: ["a1"]); store.saveTask(run)
        do {
            _ = try await ScanPlanUpdater.scan(roots: plan.roots, drive: MockScrapeDrive(tree: [:]), store: store, preflightTmdb: false)
            XCTFail("重叠执行中的范围不得提交更新")
        } catch { XCTAssertEqual(store.plans.map(\.id), ["locked"]) }
    }

    func testOverlayDoesNotKeepMovedFileInTwoDirectories() async throws {
        let file = CloudEntry(fileId: "same-id", fileName: "Show.S01E01.mkv", isDir: false, size: 100, parentFileId: "new", etag: "same")
        let proxy = ScanSnapshotDrive(MockScrapeDrive(tree: ["new": [file]]))
        let roots = [PlanRoot(folderId: "new", name: "Show", parentId: "0")]
        try await proxy.read(roots: roots)
        await proxy.overlay(["old": [file]], outside: roots, graph: ["new": "0", "old": "0"])
        let captured = await proxy.captured()
        XCTAssertEqual(captured.listings.values.flatMap { $0 }.filter { $0.fileId == "same-id" }.count, 1)
        XCTAssertEqual(captured.parents["same-id"], "new")
    }

    @MainActor
    func testScanCommitCannotReplaceAnotherAccountsPlan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let original = makeSamplePlan(); store.savePlan(original)
        let other = ScrapePlan(id: original.id, accountId: "other-account", provider: original.provider, createdAt: Date(),
            roots: original.roots, groups: original.groups, actions: original.actions, flags: [])
        XCTAssertThrowsError(try store.commitScan(other, replacing: [original.id]))
        XCTAssertEqual(store.plans.first?.accountId, original.accountId)
    }

    @MainActor
    func testUnchangedFilesKeepEpisodeStrategyOnRescan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let root = PlanRoot(folderId: "root", name: "影视", parentId: "0")
        let folder = CloudEntry(fileId: "show", fileName: "Show", isDir: true, parentFileId: "root")
        let file = CloudEntry(fileId: "episode-13", fileName: "Show.S01E13.mkv", isDir: false, size: 100, parentFileId: "show", etag: "episode-13")
        let drive = MockScrapeDrive(tree: ["root": [folder], "show": [file]])
        let show = MatchInfo(kind: "tv", id: 777, title: "Show")
        let provider = MockScannerTmdb(movies: [:], shows: ["show": show], seasonCounts: [777: [1: 12, 2: 12]])
        let first = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let group = try XCTUnwrap(first.groups.first { $0.kind == "tv" })
        let edited = try await Scanner.replanGroup(plan: first, groupId: group.id, info: show, drive: drive, strategy: .splitSequential, tmdbProvider: provider)
        store.savePlan(edited)
        let second = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        XCTAssertTrue(second.groups.contains { $0.episodeStrategy == EpisodeStrategy.splitSequential.rawValue })
        XCTAssertTrue(second.actions.contains { $0.fileId == file.fileId && $0.kind == "file" && $0.season == 2 && $0.episode == 1 })
    }

    @MainActor
    func testEditingRemainderDoesNotRewriteSubmittedAction() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let original = makeSamplePlan(); store.savePlan(original)
        _ = store.markExecutionStarted(original, requested: ["a1"], runId: "run-A")
        var remainder = try XCTUnwrap(store.pendingPlans.first)
        remainder.actions[0].newName = "不应修改历史动作"
        remainder.actions[1].newName = "new-poster.jpg"
        store.savePendingPlan(remainder)
        let stored = try XCTUnwrap(store.plans.first)
        XCTAssertEqual(stored.actions.first { $0.id == "a1" }?.newName, original.actions[0].newName)
        XCTAssertEqual(stored.actions.first { $0.id == "a2" }?.newName, "new-poster.jpg")
        XCTAssertEqual(stored.submittedActionIds, ["a1"])
    }

    @MainActor
    func testChangedScanBindingRejectsExecutionBeforeCreatingTask() {
        var plan = makeSamplePlan(); plan.scanBinding = "previous-account-binding"
        let before = PlanAndTaskStore.shared.tasks.map(\.id)
        XCTAssertFalse(ExecutionEngine.shared.enqueueOrStart(plan: plan, drive: MockScrapeDrive(tree: [:])))
        XCTAssertEqual(PlanAndTaskStore.shared.tasks.map(\.id), before)
        XCTAssertTrue(ExecutionEngine.shared.lastStartError?.contains("账号") == true)
    }

    func testManualMatchTargetsExcludeSubmittedSourceEvenWithDifferentActionId() {
        var plan = makeSamplePlan()
        let remaining = videoAction(id: "remaining", fileId: "vid2")
        plan.actions += [plan.actions[0].withId("same-source-new-id"), remaining]
        plan.submittedActionIds = ["a1"]
        XCTAssertEqual(plan.manualMatchActions(groupId: "g1").map(\.id), ["remaining"])
        plan.actions[plan.actions.count - 1].done = true
        XCTAssertTrue(plan.manualMatchActions(groupId: "g1").isEmpty)
    }

    @MainActor
    func testPendingEditRejectsSubmittedSourceRecreatedWithNewId() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let original = makeSamplePlan(); store.savePlan(original)
        _ = store.markExecutionStarted(original, requested: ["a1"], runId: "history")
        let remainder = try XCTUnwrap(store.pendingPlans.first)
        var edited = remainder
        edited.actions += [original.actions[0].withId("new-id-for-submitted-video")]
        XCTAssertThrowsError(try store.saveEditedPlan(edited, original: remainder))
        store.savePendingPlan(edited)
        XCTAssertEqual(store.plans[0].actions.filter { $0.fileId == "vid1" }.map(\.id), ["a1"])
        XCTAssertEqual(store.plans[0].actions.count, original.actions.count)
    }

    @MainActor
    func testLegacySnapshotReservationsReachManualMatchProjection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let original = makeSamplePlan(); store.savePlan(original)
        var run = sampleRun(total: 1, completed: 0, succeeded: 0)
        run.executionSnapshot = original.executionSnapshot(actionIds: ["a1"])
        store.saveTask(run)
        let projected = store.pendingProjection(original)
        XCTAssertEqual(projected.submittedActionIds, ["a1"])
        XCTAssertTrue(projected.manualMatchActions(groupId: "g1").isEmpty)
    }

    func testReplanRejectsSubmittedFileAndWholeGroupBeforeReadingCloud() async throws {
        var plan = makeSamplePlan(); plan.submittedActionIds = ["a1"]
        let drive = MockScrapeDrive(tree: [:], accountId: plan.accountId)
        let info = MatchInfo(kind: "movie", id: 27205, title: "盗梦空间", year: "2010")
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        let hooks = ScannerMovieLooseAndArtwork.makeReplanHooks(drive: drive, tmdb: provider, fullScrape: false)
        do {
            _ = try await ScannerReplan.replanFile(plan: plan, actionId: "a1", info: info, cloud: drive, hooks: hooks)
            XCTFail("已提交且未完成的文件不能重新规划")
        } catch let error as ScannerReplanError {
            if case .fileAlreadyProcessed = error { } else { XCTFail("错误类型不符：\(error)") }
        }
        do {
            _ = try await ScannerReplan.replanGroup(plan: plan, groupId: "g1", info: info, cloud: drive, hooks: hooks)
            XCTFail("含历史范围的整组不能全量重建")
        } catch let error as ScannerReplanError {
            if case .alreadyExecuted = error { } else { XCTFail("错误类型不符：\(error)") }
        }
    }

    func testEpisodeRematchKeepsTheOtherVersionsSubmittedNfo() async throws {
        var plan = makeSamplePlan()
        func video(_ id: String, _ name: String) -> PlanAction {
            PlanAction(id: id, op: "rename", groupId: "g1", fileId: id, parentId: "f1",
                oldName: name, newName: name, destParentId: nil, destRef: nil, kind: "file", mediaKind: "tv",
                tmdbId: 42, season: 1, episode: 1, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        }
        let hd = video("hd", "Show.S01E01.1080p.mkv"), uhd = video("uhd", "Show.S01E01.2160p.mkv")
        let nfo = PlanAction(id: "episode-uhd-nfo", op: "artwork", groupId: "g1", fileId: nil, parentId: "f1",
            oldName: "", newName: "Show.S01E01.2160p.nfo", destParentId: nil, destRef: nil, kind: "episode_nfo",
            mediaKind: "tv", tmdbId: 42, season: 1, episode: 1, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        plan.actions = [hd, uhd, nfo]
        plan.groups = [PlanGroup(id: "g1", kind: "tv", tmdbId: 42, title: "Show", year: "", posterPath: nil,
            folderId: "f1", folderName: "Show", folderNewName: nil, rating: nil, confidence: "高", note: nil, warn: nil,
            actionIds: plan.actions.map(\.id))]
        plan.submittedActionIds = [nfo.id]
        let drive = MockScrapeDrive(tree: ["f1": [hd, uhd].map {
            CloudEntry(fileId: $0.id, fileName: $0.oldName, isDir: false, parentFileId: "f1")
        }], accountId: plan.accountId)
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        let hooks = ScannerMovieLooseAndArtwork.makeReplanHooks(drive: drive, tmdb: provider, fullScrape: false)
        let edited = try await ScannerReplan.replanFile(plan: plan, actionId: hd.id, info: MatchInfo(kind: "movie", id: 27205, title: "新匹配"),
            cloud: drive, hooks: hooks)
        XCTAssertEqual(edited.actions.first { $0.id == nfo.id }, nfo)
        XCTAssertEqual(edited.actions.first { $0.id == uhd.id }, uhd)
    }

    func testRematchProtectsSubmittedCompanionWithSeparateFileId() async throws {
        var plan = makeSamplePlan()
        let video = try XCTUnwrap(plan.actions.first { $0.id == "a1" })
        let sub = PlanAction(id: "subtitle", op: "rename", groupId: video.groupId, fileId: "srt", parentId: video.parentId,
            oldName: "Inception.2010.en.srt", newName: "盗梦空间 (2010).en.srt", destParentId: nil, destRef: nil,
            kind: "subtitle", mediaKind: "movie", tmdbId: video.tmdbId, season: nil, episode: nil,
            artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        plan.actions.append(sub)
        plan.submittedActionIds = [sub.id]
        let drive = MockScrapeDrive(tree: [:], accountId: plan.accountId)
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        let hooks = ScannerMovieLooseAndArtwork.makeReplanHooks(drive: drive, tmdb: provider, fullScrape: false)
        do {
            _ = try await ScannerReplan.replanFile(plan: plan, actionId: video.id, info: MatchInfo(kind: "movie", id: 1, title: "改匹配"),
                cloud: drive, hooks: hooks)
            XCTFail("已提交字幕不能随视频重新规划")
        } catch ScannerReplanError.fileAlreadyProcessed { }
    }

    @MainActor
    func testUnsubmittedVideoCanStillBeRematchedAndSaved() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var original = makeSamplePlan()
        let workPolicy = PolicyOverride(imageQuality: .compact, downloadPoster: false)
        original.groups[0].policyOverride = workPolicy
        original.actions.append(videoAction(id: "remaining", fileId: "vid2"))
        original.groups[0].actionIds.append("remaining")
        store.savePlan(original)
        _ = store.markExecutionStarted(original, requested: ["a1"], runId: "history")
        let remainder = try XCTUnwrap(store.pendingPlans.first)
        let drive = MockScrapeDrive(tree: ["f1": [CloudEntry(fileId: "vid2", fileName: "Video.mkv", isDir: false, parentFileId: "f1")]], accountId: original.accountId)
        let info = MatchInfo(kind: "movie", id: 27205, title: "盗梦空间", year: "2010")
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        let hooks = ScannerMovieLooseAndArtwork.makeReplanHooks(drive: drive, tmdb: provider, fullScrape: false)
        let edited = try await ScannerReplan.replanFile(plan: remainder, actionId: "remaining", info: info, cloud: drive, hooks: hooks)
        try store.saveEditedPlan(edited, original: remainder)
        XCTAssertEqual(store.plans[0].actions.first { $0.id == "a1" }, original.actions[0])
        XCTAssertTrue(store.plans[0].actions.contains { $0.fileId == "vid2" && $0.tmdbId == 27205 })
        let changed = try XCTUnwrap(edited.actions.first { $0.fileId == "vid2" })
        XCTAssertEqual(edited.groups.first { $0.id == changed.groupId }?.policyOverride, workPolicy)
        XCTAssertEqual(store.plans[0].actions.filter { $0.fileId == "vid1" }.count, 1)
    }

    @MainActor
    func testFilmEditPersistsOldTaskDefaultsAndLeavesOtherWorkAndHistoryIntact() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var plan = makeSamplePlan()
        plan.reviewDisposition = "pending"
        plan.taskPolicy = PolicyOverride(mergeMovieSeries: false, mergeTvSeries: true,
            imageQuality: .compact, downloadPoster: false, adaptiveDirectory: true,
            adaptiveTargetDirId: "saved-library", adaptiveTargetDirPath: "/Library")
        var fields = NfoFieldSelection()
        fields.plot = false
        let baseline = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: fields, fullFileSeparator: nil)
        plan.policySnapshot = baseline
        plan.submittedActionIds = ["a1"]
        plan.groups[0].episodeStrategy = "saved-numbering"
        plan.groups[0].episodeGroupId = "saved-group"
        plan.groups[0].policyOverride = PolicyOverride(imageQuality: .original)
        plan.actions[1].selected = false
        var other = videoAction(id: "other", fileId: "vid2", groupId: "g2")
        other.selected = false
        plan.groups.append(PlanGroup(id: "g2", kind: "movie", tmdbId: 157336, title: "星际穿越", year: "2014",
            posterPath: nil, folderId: "f2", folderName: "Interstellar", folderNewName: "已有目标目录",
            rating: nil, confidence: nil, note: nil, warn: nil, actionIds: [other.id]))
        plan.actions.append(other)
        store.savePlan(plan)

        let pending = try XCTUnwrap(store.pendingPlans.first)
        XCTAssertEqual(pending.taskPolicy, plan.taskPolicy)
        XCTAssertEqual(pending.policySnapshot, baseline)
        let reset = pending.editingFilmPolicy(groupId: "g1", override: nil, fallback: baseline)
        try store.saveEditedPlan(reset, original: pending)
        let saved = try XCTUnwrap(store.plans.first)
        let savedBaseline = try XCTUnwrap(saved.policySnapshot)
        XCTAssertNil(saved.taskPolicy)
        XCTAssertEqual(savedBaseline.nfoFields, fields)
        XCTAssertNil(savedBaseline.fullFileSeparator)
        XCTAssertFalse(savedBaseline.defaults.mergeMovieSeries)
        XCTAssertTrue(savedBaseline.defaults.mergeTvSeries)
        XCTAssertEqual(savedBaseline.defaults.adaptiveTargetDirId, "saved-library")
        XCTAssertEqual(savedBaseline.defaults.imageQuality, .compact)
        XCTAssertFalse(savedBaseline.defaults.movie.poster)
        XCTAssertNil(saved.groups[0].policyOverride)
        XCTAssertEqual(saved.groups[0].tmdbId, plan.groups[0].tmdbId)
        XCTAssertEqual(saved.groups[0].episodeStrategy, "saved-numbering")
        XCTAssertEqual(saved.groups[0].episodeGroupId, "saved-group")
        XCTAssertEqual(saved.actions.first { $0.id == "a1" }, plan.actions[0])
        XCTAssertEqual(saved.actions.first { $0.id == "a2" }?.selected, false)
        XCTAssertEqual(saved.groups.first { $0.id == "g2" }?.folderNewName, "已有目标目录")
        XCTAssertEqual(saved.actions.first { $0.id == "other" }, other)

        let reopened = PlanAndTaskStore(storageURL: dir)
        reopened.load()
        XCTAssertEqual(reopened.plans.first?.policySnapshot, savedBaseline)
        XCTAssertNil(reopened.plans.first?.taskPolicy)
    }

    func testFilmAssetEditKeepsUntouchedLegacyFieldsAndMediaPrecedence() throws {
        let baseline = DefaultPolicies()
        let legacy = PolicyOverride(imageQuality: baseline.imageQuality, movieNaming: baseline.movieNaming,
            writeNfo: false, movieAssets: MediaPolicyOverride(nfo: true, fanart: false))
        var work = FilmOverride(legacy)
        XCTAssertEqual(work.policy, legacy)
        XCTAssertEqual(work.legacyOverride?.movieNaming, baseline.movieNaming)
        XCTAssertEqual(work.legacyOverride?.writeNfo, false)
        XCTAssertNil(work.legacyOverride?.movieAssets)
        let previous = baseline.applying(work.policy)
        var changed = previous
        changed.movie.poster.toggle()
        work.updateAssets(changed, baseline: baseline, isTv: false)
        let result = try XCTUnwrap(work.policy)
        XCTAssertEqual(result.movieNaming, legacy.movieNaming)
        XCTAssertEqual(result.imageQuality, legacy.imageQuality)
        XCTAssertEqual(result.writeNfo, false)
        XCTAssertEqual(result.movieAssets?.nfo, true)
        XCTAssertEqual(result.movieAssets?.fanart, false)
        XCTAssertEqual(baseline.applying(result), changed)
        let restored = try JSONDecoder().decode(PolicyOverride.self, from: JSONEncoder().encode(result))
        XCTAssertEqual(FilmOverride(restored), work)
    }

    func testFilmEditKeepsASelectedMoveUsingAnAlreadySubmittedDirectory() throws {
        var plan = sharedDirectoryPlan()
        plan.submittedActionIds = ["category", "mkdir-B", "rename-A"]
        let directory = try XCTUnwrap(plan.actions.firstIndex { $0.id == "mkdir-B" })
        plan.actions[directory].selected = false
        let snapshot = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: NfoFieldSelection())
        let edited = plan.editingFilmPolicy(groupId: "g1", override: PolicyOverride(imageQuality: .compact), fallback: snapshot)
        XCTAssertEqual(edited.actions.first { $0.id == "mkdir-B" }, plan.actions[directory])
        XCTAssertEqual(edited.actions.first { $0.id == "move-B" }?.selected, true)
    }

    @MainActor
    func testFailedFilmSettingsWriteLeavesPendingPlanUnchanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlanAndTaskStore(storageURL: root)
        store.savePlan(makeSamplePlan())
        let original = try XCTUnwrap(store.pendingPlans.first)
        let snapshot = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: NfoFieldSelection())
        let edited = original.editingFilmPolicy(groupId: "g1", override: PolicyOverride(scrapeEnabled: false), fallback: snapshot)
        let destination = root.appendingPathComponent("plans.json")
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)

        XCTAssertThrowsError(try store.saveEditedPlan(edited, original: original))
        XCTAssertNil(store.pendingPlans.first?.groups.first?.policyOverride)
        XCTAssertEqual(store.pendingPlans.first?.actions, original.actions)
    }

    func testRemainderExecutionRestoresOnlyRequiredDirectoryChain() throws {
        let plan = sharedDirectoryPlan()
        let selected = ExecutionEngine.executableActionIds(plan: plan)
        let prepared = try ExecutionEngine.preparedExecution(plan: plan, actionIds: selected, appliedDirectoryIds: [])
        XCTAssertEqual(prepared.actionIds, ["category", "mkdir-B", "move-B"])
        XCTAssertFalse(prepared.actionIds.contains("rename-A"))
        XCTAssertFalse(prepared.actionIds.contains("mkdir-A"))
        let snapshot = prepared.plan.executionSnapshot(actionIds: prepared.actionIds)
        XCTAssertEqual(snapshot.actions.count, 3)
        XCTAssertFalse(snapshot.actions.contains { $0.fileId == "vid1" })
    }

    func testAppliedSharedDirectoryIsReusedAndRevertedDoneDirectoryIsRebuilt() throws {
        var plan = sharedDirectoryPlan()
        plan.actions[0].done = true
        let selected = ExecutionEngine.executableActionIds(plan: plan)
        let reused = try ExecutionEngine.preparedExecution(plan: plan, actionIds: selected, appliedDirectoryIds: ["category"])
        XCTAssertEqual(reused.actionIds, ["mkdir-B", "move-B"])
        let rebuilt = try ExecutionEngine.preparedExecution(plan: plan, actionIds: selected, appliedDirectoryIds: [])
        XCTAssertEqual(rebuilt.actionIds, ["category", "mkdir-B", "move-B"])
        XCTAssertFalse(try XCTUnwrap(rebuilt.plan.actions.first { $0.id == "category" }).done)
    }

    func testDirectoryReuseIsScopedToPlanRunsAndExcludesRevertedWal() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("directory-wal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let plan = sharedDirectoryPlan()
        let record = try wal.prepare(taskId: "other-plan-run", accountId: plan.accountId, actionId: "category",
            operation: "mkdir", before: nil, after: RemoteSnapshot(id: "directory", parent: "0", name: "category", directory: true))
        try wal.change(record, state: "applied")
        XCTAssertTrue(ExecutionEngine.reusableDirectoryIds(plan: plan, runIds: [], wal: wal).isEmpty)
        XCTAssertTrue(ExecutionEngine.reusableDirectoryIds(plan: plan, runIds: ["this-plan-run"], wal: wal).isEmpty)
        XCTAssertEqual(ExecutionEngine.reusableDirectoryIds(plan: plan, runIds: ["other-plan-run"], wal: wal), ["category"])
        var rescanned = plan; rescanned.scanPriorRunIds = ["other-plan-run"]
        XCTAssertTrue(ExecutionEngine.reusableDirectoryIds(plan: rescanned, runIds: ["other-plan-run"], wal: wal).isEmpty)
        try wal.reverted(record, undoResult: nil)
        XCTAssertTrue(ExecutionEngine.reusableDirectoryIds(plan: plan, runIds: ["other-plan-run"], wal: wal).isEmpty)
    }

    @MainActor
    func testRescanAddsNewArchiveTargetAndDropsItAfterClearingTheSetting() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let savedPolicies = AppSettings.shared.policies
        AppSettings.shared.policies = DefaultPolicies()
        let filmFolder = CloudEntry(fileId: "movie", fileName: "Inception", isDir: true, parentFileId: "source")
        let film = CloudEntry(fileId: "video", fileName: "Inception.2010.mkv", isDir: false,
                              size: 100, parentFileId: "movie", etag: "unchanged")
        let drive = MockScrapeDrive(tree: ["source": [filmFolder], "movie": [film]])
        let savedTarget = AppSettings.shared.archiveTargets[drive.accountId]
        defer {
            AppSettings.shared.setArchiveTarget(savedTarget, for: drive.accountId)
            AppSettings.shared.policies = savedPolicies
        }
        let target = ArchiveTargetDirectory(folderId: "library", displayPath: "/A1")
        AppSettings.shared.setArchiveTarget(nil, for: drive.accountId)
        let provider = MockScannerTmdb(movies: [
            "inception": MatchInfo(kind: "movie", id: 27205, title: "盗梦空间", year: "2010"),
        ], shows: [:], seasonCounts: [:])
        let roots = [PlanRoot(folderId: "source", name: "电影", parentId: "0")]
        let noArchive = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store,
                                                        tmdbProvider: provider, preflightTmdb: false)
        XCTAssertFalse(noArchive.hasConfiguredArchiveTarget)
        AppSettings.shared.setArchiveTarget(target, for: drive.accountId)
        let oldPreview = LibraryDestination.cardPreview(for: try XCTUnwrap(noArchive.groups.first),
            actions: noArchive.actions, plan: noArchive, showManagedArchive: true, currentArchiveConfigured: true)
        XCTAssertEqual(oldPreview.status, "归档目录待重扫")
        XCTAssertTrue(oldPreview.paths.isEmpty)
        let scanned = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store,
                                                     tmdbProvider: provider, preflightTmdb: false)
        XCTAssertEqual(scanned.id, noArchive.id)
        let group = try XCTUnwrap(scanned.groups.first)
        let archiveMove = try XCTUnwrap(scanned.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        let scope = try ExecutionEngine.preparedExecution(plan: scanned, actionIds: [archiveMove.id],
                                                          appliedDirectoryIds: []).scopeIds
        XCTAssertFalse(scanned.usesClearedArchiveTarget(target, scope: scope))
        XCTAssertTrue(LibraryDestination.verifiedPreviewDestinations(for: group, actions: scanned.actions,
                                                                      accountId: scanned.accountId).first?.path.hasPrefix("/A1/") == true)

        AppSettings.shared.setArchiveTarget(nil, for: drive.accountId)
        let liveTarget = AppSettings.shared.archiveTargets[drive.accountId]
        XCTAssertTrue(scanned.usesClearedArchiveTarget(liveTarget, scope: scope))
        XCTAssertFalse(scanned.usesClearedArchiveTarget(liveTarget, scope: Set(scanned.actions.filter { $0.op == "rename" }.map(\.id))))
        XCTAssertTrue(LibraryDestination.verifiedPreviewDestinations(for: group, actions: scanned.actions,
            accountId: scanned.accountId, showManagedArchive: !scanned.archiveTargetWasCleared(liveTarget)).isEmpty)

        let rescanned = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store,
                                                       tmdbProvider: provider, preflightTmdb: false)
        XCTAssertEqual(scanned.id, rescanned.id)
        XCTAssertFalse(rescanned.hasConfiguredArchiveTarget)
        XCTAssertFalse(rescanned.actions.contains(where: AdaptiveDirectoryPlanner.isManagedArchiveAction))
        XCTAssertTrue(rescanned.actions.contains { $0.fileId == film.fileId && $0.op == "rename" })
    }

    @MainActor
    func testLibraryTargetStaysFrozenUntilPolicySelectionAndGetsFreshDirectoryIdentity() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let savedPolicies = AppSettings.shared.policies
        defer { AppSettings.shared.policies = savedPolicies }
        AppSettings.shared.policies = DefaultPolicies()
        let folder = CloudEntry(fileId: "movie", fileName: "Inception", isDir: true, parentFileId: "source")
        let file = CloudEntry(fileId: "video", fileName: "Inception.2010.mkv", isDir: false, size: 100, parentFileId: "movie", etag: "unchanged")
        let otherFolder = CloudEntry(fileId: "other-movie", fileName: "Interstellar", isDir: true, parentFileId: "other-source")
        let otherFile = CloudEntry(fileId: "other-video", fileName: "Interstellar.2014.mkv", isDir: false,
            size: 200, parentFileId: "other-movie", etag: "other-video")
        let drive = MockScrapeDrive(tree: [
            "source": [folder], "movie": [file], "other-source": [otherFolder], "other-movie": [otherFile],
        ])
        let previousTarget = AppSettings.shared.archiveTargets[drive.accountId]
        AppSettings.shared.setArchiveTarget(.init(folderId: "library-A", displayPath: "/A"), for: drive.accountId)
        defer { AppSettings.shared.setArchiveTarget(previousTarget, for: drive.accountId) }
        let provider = MockScannerTmdb(movies: [
            "inception": MatchInfo(kind: "movie", id: 27205, title: "盗梦空间", year: "2010"),
            "interstellar": MatchInfo(kind: "movie", id: 157336, title: "星际穿越", year: "2014"),
        ], shows: [:], seasonCounts: [:])
        let roots = [PlanRoot(folderId: "source", name: "电影", parentId: "0")]
        let otherRoot = PlanRoot(folderId: "other-source", name: "另一批电影", parentId: "0")
        let first = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let oldDirectory = try XCTUnwrap(first.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir })
        _ = store.markExecutionStarted(first, requested: [oldDirectory.id], runId: "library-A-run")
        var oldRun = TaskRun(id: "library-A-run", planId: first.id, accountId: first.accountId, provider: first.provider,
            sourceLabel: "A", status: "done", total: 1, completed: 1, succeeded: 1, failed: 0, message: "",
            startedAt: Date(), finishedAt: Date(), errors: [])
        oldRun.executionSnapshot = first.executionSnapshot(actionIds: [oldDirectory.id]); store.saveTask(oldRun)
        let wal = ReversibleWalStore(storageURL: dir.appendingPathComponent("old-library-wal.json"))
        let record = try wal.prepare(taskId: "library-A-run", accountId: first.accountId, actionId: oldDirectory.id,
            operation: "mkdir", before: nil, after: RemoteSnapshot(id: "old-category", parent: "library-A", name: "电影", directory: true))
        try wal.change(record, state: "applied")
        var completedDirectoryPlan = try XCTUnwrap(store.plans.first)
        let directoryIndex = try XCTUnwrap(completedDirectoryPlan.actions.firstIndex { $0.id == oldDirectory.id })
        completedDirectoryPlan.actions[directoryIndex].done = true
        store.savePlan(completedDirectoryPlan)
        // 同一语义保留旧 ID 供历史重试，但当前列表已无目录时，旧完成日志不能阻止重建。
        let missingAgain = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let rebuiltDirectory = try XCTUnwrap(missingAgain.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir })
        XCTAssertEqual(rebuiltDirectory.id, oldDirectory.id)
        XCTAssertFalse(rebuiltDirectory.done)
        let directoryIds = ExecutionEngine.reusableDirectoryIds(plan: missingAgain, runIds: ["library-A-run"], wal: wal)
        XCTAssertTrue(directoryIds.isEmpty)
        let dependent = try XCTUnwrap(missingAgain.actions.first { $0.destRef == rebuiltDirectory.id })
        let prepared = try ExecutionEngine.preparedExecution(plan: missingAgain, actionIds: [dependent.id], appliedDirectoryIds: directoryIds)
        XCTAssertTrue(prepared.actionIds.contains(oldDirectory.id))
        AppSettings.shared.setArchiveTarget(.init(folderId: "library-B", displayPath: "/B"), for: drive.accountId)
        let other = try await ScanPlanUpdater.scan(roots: [otherRoot], drive: drive, store: store,
            tmdbProvider: provider, preflightTmdb: false)
        XCTAssertEqual(other.policySnapshot?.defaults.adaptiveTargetDirId, "library-B")

        let frozen = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store,
            tmdbProvider: provider, preflightTmdb: false)
        let frozenDirectory = try XCTUnwrap(frozen.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir })
        XCTAssertEqual(frozen.policySnapshot?.defaults.adaptiveTargetDirId, "library-A")
        XCTAssertEqual(frozen.previousArchiveTarget(ifDifferentFrom: AppSettings.shared.archiveTargets[drive.accountId])?.displayPath, "/A")
        XCTAssertNil(other.previousArchiveTarget(ifDifferentFrom: AppSettings.shared.archiveTargets[drive.accountId]))
        XCTAssertNil(frozen.previousArchiveTarget(ifDifferentFrom: nil))
        XCTAssertEqual(frozenDirectory.parentId, "library-A")
        XCTAssertEqual(frozenDirectory.id, oldDirectory.id)
        let movie = try XCTUnwrap(frozen.groups.first { $0.tmdbId == 27205 })
        let archivePath = try XCTUnwrap(LibraryDestination.previewDestinations(for: movie, actions: frozen.actions).first)
        XCTAssertTrue(archivePath.path.hasPrefix("/A/电影/"))
        XCTAssertTrue(archivePath.selected)
        let deselected = frozen.actions.map { action in
            var copy = action
            if copy.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove { copy.selected = false }
            return copy
        }
        XCTAssertEqual(LibraryDestination.previewDestinations(for: movie, actions: deselected).first,
            LibraryDestination.PreviewDestination(path: archivePath.path, selected: false))

        let combinedRoots = roots + [otherRoot]
        let choice: String
        do {
            _ = try await ScanPlanUpdater.scan(roots: combinedRoots, drive: drive, store: store,
                tmdbProvider: provider, preflightTmdb: false)
            XCTFail("合并不同归档目标的计划前应要求选择策略")
            return
        } catch let conflict as ScanPolicyConflict {
            XCTAssertEqual(Set(store.plans.map(\.id)), [first.id, other.id])
            let useDefaults = try XCTUnwrap(conflict.options.first { $0.id == "defaults" })
            XCTAssertEqual(useDefaults.snapshot.defaults.adaptiveTargetDirId, "library-B")
            choice = useDefaults.id
        }

        func assertNewDirectoryScope(_ refreshed: ScrapePlan) throws {
            XCTAssertEqual(refreshed.policySnapshot?.defaults.adaptiveTargetDirId, "library-B")
            let directory = try XCTUnwrap(refreshed.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir })
            XCTAssertEqual(directory.parentId, "library-B")
            let group = try XCTUnwrap(refreshed.groups.first { $0.tmdbId == 27205 })
            let path = try XCTUnwrap(LibraryDestination.previewDestinations(for: group, actions: refreshed.actions).first)
            XCTAssertTrue(path.path.hasPrefix("/B/电影/"))
            XCTAssertNotEqual(directory.id, oldDirectory.id)
            XCTAssertTrue(refreshed.submittedActionIds?.contains(oldDirectory.id) == true)
            XCTAssertFalse(refreshed.submittedActionIds?.contains(directory.id) == true)
            XCTAssertTrue(refreshed.actions.contains { $0.destRef == directory.id })
            XCTAssertFalse(refreshed.actions.contains { $0.destRef == oldDirectory.id })
            XCTAssertTrue(ExecutionEngine.reusableDirectoryIds(plan: refreshed, runIds: ["library-A-run"], wal: wal).isEmpty)
            let actionIds = Set(refreshed.actions.map(\.id))
            XCTAssertTrue(refreshed.actions.allSatisfy { $0.destRef.map { actionIds.contains($0) } ?? true })
            XCTAssertTrue(refreshed.groups.allSatisfy { Set($0.actionIds).isSubset(of: actionIds) })
        }

        let switched = try await ScanPlanUpdater.scan(roots: combinedRoots, drive: drive, policyChoice: choice,
            store: store, tmdbProvider: provider, preflightTmdb: false)
        XCTAssertEqual(switched.id, first.id)
        try assertNewDirectoryScope(switched)

        store.deleteTask(id: "library-A-run")
        let reloadedStore = PlanAndTaskStore(storageURL: dir)
        let rescanned = try await ScanPlanUpdater.scan(roots: combinedRoots, drive: drive, store: reloadedStore,
            tmdbProvider: provider, preflightTmdb: false)
        try assertNewDirectoryScope(rescanned)
        XCTAssertEqual(reloadedStore.plans.count, 1)
    }

    func testQueueApprovalDetectsSameIDChangesAndReusedDirectoryChanges() throws {
        let plan = sharedDirectoryPlan()
        let ids = ["move-B"]
        func digest(_ source: ScrapePlan, reused: Set<String> = []) throws -> String {
            let prepared = try ExecutionEngine.preparedExecution(plan: source, actionIds: ids, appliedDirectoryIds: reused)
            return try ExecutionEngine.queueScopeDigest(plan: prepared.plan, requestedIds: ids,
                writeIds: prepared.actionIds, scopeIds: prepared.scopeIds, driveBinding: "test-binding")
        }
        let approved = try digest(plan)
        var unrelated = plan
        unrelated.actions.append(videoAction(id: "unrelated-later", fileId: "unrelated"))
        XCTAssertEqual(try digest(unrelated), approved)

        var editedMove = plan
        let moveIndex = try XCTUnwrap(editedMove.actions.firstIndex { $0.id == "move-B" })
        editedMove.actions[moveIndex].destParentId = "new-target"
        XCTAssertNotEqual(try digest(editedMove), approved)

        let reused: Set<String> = ["category"]
        let withReuse = try digest(plan, reused: reused)
        XCTAssertNotEqual(withReuse, approved)
        var editedDirectory = plan
        let categoryIndex = try XCTUnwrap(editedDirectory.actions.firstIndex { $0.id == "category" })
        editedDirectory.actions[categoryIndex].newName = "another-category"
        XCTAssertNotEqual(try digest(editedDirectory, reused: reused), withReuse)
    }

    func testQueuedScopeGainsOnlyDirectoryDependenciesAtStart() throws {
        var plan = sharedDirectoryPlan()
        let queuedIds = ExecutionEngine.executableActionIds(plan: plan)
        // 排队后出现的新作品即使勾选，也不能扩入原队列的影片范围。
        plan.actions.append(videoAction(id: "later-video", fileId: "vid3"))
        let fixedIds = ExecutionEngine.executableActionIds(plan: plan, requested: queuedIds)
        let prepared = try ExecutionEngine.preparedExecution(plan: plan, actionIds: fixedIds, appliedDirectoryIds: [])
        XCTAssertEqual(prepared.actionIds, ["category", "mkdir-B", "move-B"])
        XCTAssertFalse(prepared.actionIds.contains("later-video"))
        XCTAssertFalse(prepared.actionIds.contains("rename-A"))
    }

    func testInvalidDirectoryDependenciesAreRejectedWithoutChangingPlan() throws {
        let original = sharedDirectoryPlan()
        var disabled = original; disabled.actions[0].enabled = false
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: disabled, actionIds: ["move-B"], appliedDirectoryIds: []))
        var missing = original; missing.actions.removeAll { $0.id == "category" }
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: missing, actionIds: ["move-B"], appliedDirectoryIds: []))
        var cyclic = original; cyclic.actions[0].destParentId = nil; cyclic.actions[0].destRef = "mkdir-B"
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: cyclic, actionIds: ["move-B"], appliedDirectoryIds: []))
        XCTAssertEqual(original.actions.filter(\.selected).map(\.id), ["mkdir-B", "move-B"])
    }

    @MainActor
    func testBdmvWithExtrasAndDirectVideoCommitsWithoutPlanningProtectedVideos() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let movie = CloudEntry(fileId: "disc", fileName: "Disc Movie", isDir: true, parentFileId: "root")
        let bdmv = CloudEntry(fileId: "bdmv", fileName: "BDMV", isDir: true, parentFileId: "disc")
        let extras = CloudEntry(fileId: "extras", fileName: "Extras", isDir: true, parentFileId: "disc")
        let trailer = CloudEntry(fileId: "trailer", fileName: "trailer.mkv", isDir: false, parentFileId: "disc")
        let bonus = CloudEntry(fileId: "bonus", fileName: "bonus.mkv", isDir: false, parentFileId: "extras")
        let drive = MockScrapeDrive(tree: ["root": [movie], "disc": [bdmv, extras, trailer], "extras": [bonus]])
        let provider = MockScannerTmdb(movies: ["disc": MatchInfo(kind: "movie", id: 1234, title: "Disc Movie", year: "2020")], shows: [:], seasonCounts: [:])
        let roots = [PlanRoot(folderId: "root", name: "电影", parentId: "0")]
        let first = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        XCTAssertTrue(first.groups.contains { $0.folderId == "disc" && $0.kind == "movie" })
        XCTAssertFalse(first.actions.contains { ["trailer", "bonus"].contains($0.fileId ?? "") })
        XCTAssertNil(first.scanListings?["extras"])
        let second = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        XCTAssertEqual(second.id, first.id)
        XCTAssertEqual(store.plans.count, 1)
        // 原盘内部不做逐文件核验，沿用 fix7 的保守确认边界，不声称可自动继承身份。
        XCTAssertTrue(second.groups.contains { $0.folderId == "disc" && $0.confirmRequired })
        XCTAssertTrue(second.actions.allSatisfy { !$0.selected })
    }

    @MainActor
    func testUnmatchedBdmvStillProducesProtectedManualGroup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let bdmv = CloudEntry(fileId: "bdmv", fileName: "BDMV", isDir: true, parentFileId: "disc")
        let trailer = CloudEntry(fileId: "trailer", fileName: "trailer.mkv", isDir: false, parentFileId: "disc")
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        let plan = try await ScanPlanUpdater.scan(roots: [PlanRoot(folderId: "disc", name: "Unknown Disc", parentId: "0")],
            drive: MockScrapeDrive(tree: ["disc": [bdmv, trailer]]), store: store, tmdbProvider: provider, preflightTmdb: false)
        XCTAssertTrue(plan.groups.contains { $0.folderId == "disc" && $0.kind == "unmatched" })
        XCTAssertTrue(plan.actions.isEmpty)
        XCTAssertEqual(store.pendingPlans.count, 1)
    }

    private struct VarietyFixture {
        let root = PlanRoot(folderId: "root", name: "/测试", parentId: "0")
        let seasonRoot = PlanRoot(folderId: "season", name: "/测试/A/喜欢你我也是 (2019) {124265}/Season 3", parentId: "show")
        let show = MatchInfo(kind: "tv", id: 124265, title: "喜欢你我也是", year: "2019")
        var provider: MockScannerTmdb {
            MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [3: 60]])
        }
        func file(_ id: String, _ name: String, parent: String = "season") -> CloudEntry {
            CloudEntry(fileId: id, fileName: name, isDir: false, size: 1024, parentFileId: parent, etag: id)
        }
        var clips: [CloudEntry] {
            ["41.第8期纯享", "42.第9期未播", "43.第9期纯享", "44.第10期未播", "45.第10期纯享",
             "46.第11期加更", "47.第11期未播", "49.第12期加更上", "50.第12期加更下", "51.第12期未播"]
                .map { file(String($0.prefix(2)), "\(show.title).S03E\($0).mp4") }
        }
        func drive(_ videos: [CloudEntry]) -> MockScrapeDrive {
            func dir(_ id: String, _ name: String, _ parent: String) -> CloudEntry {
                CloudEntry(fileId: id, fileName: name, isDir: true, parentFileId: parent)
            }
            return MockScrapeDrive(tree: [
                "root": [dir("a", "A", "root"), dir("b", "B", "root"), dir("c", "C", "root")],
                "a": [dir("show", "\(show.title) (2019) {124265}", "a")],
                "show": [dir("season", "Season 3", "show")], "season": videos
            ])
        }
    }

    private func air(_ number: Int, _ name: String, _ season: Int = 3, date: String = "") -> EpisodeMeta {
        EpisodeMeta(seasonNumber: season, episodeNumber: number, name: name, airDate: date, overview: "", stillPath: nil)
    }

    func testStandaloneVarietyEditionsDoNotForceMovieIntoTV() {
        for (source, label) in [("加長版", "加长版"), ("完整版", "完整版"), ("先導片", "先导片")] {
            let name = "作品.\(source).2160p"
            XCTAssertEqual(VarietyTag.parse(name)?.label, label)
            XCTAssertFalse(VarietyTag.suggestsTV(name))
            let target = StandardNaming.episodeFileBase(title: "作品", season: 1, episode: 8, tmdbId: nil, fileStem: name)
            XCTAssertTrue(target.contains(label))
        }
        XCTAssertNil(VarietyTag.parse("故事.完整版的秘密"))
        XCTAssertNil(VarietyTag.parse("先导片场的故事"))
        XCTAssertTrue(VarietyTag.suggestsTV("节目.第3期完整版"))
        XCTAssertNil(VarietyTag.date("20230229"))
        XCTAssertEqual(VarietyTag.date("2024年02月29日"), "2024-02-29")
    }

    func testDateOnlyRequiresUniqueAiringAndNeverInventsASeason() async throws {
        let f = VarietyFixture()
        var provider = f.provider
        provider.airings = [air(17, "第9期", date: "2022-06-02"),
                             air(18, "第10期上", date: "2022-06-03"), air(19, "第10期下", date: "2022-06-03"),
                             air(20, "普通标题", date: "2022-06-04")]
        let files = [f.file("one", "节目.第20220602期.mp4"), f.file("two", "节目.2022-06-03.mp4"),
                     f.file("plain", "节目.20220604.mp4"), f.file("cut", "节目.20220602.加长版.mp4"),
                     f.file("explicit", "节目.S03E25.第20220602期.mp4"),
                     f.file("bonus", "节目.20220602.先导片.mp4"), f.file("miss", "节目.2022.06.05.mp4")]
        let results = await VarietyEpisodes.resolve(files, hints: [:], show: f.show.id, tmdb: provider)
        XCTAssertEqual(results["one"]?.season, 3)
        XCTAssertEqual(results["one"]?.episode, 17)
        XCTAssertEqual(results["plain"]?.episode, 20)
        XCTAssertEqual(results["explicit"]?.episode, 25)
        XCTAssertEqual(results["cut"]?.episode, 17)
        for id in ["two", "miss", "bonus"] {
            XCTAssertEqual(results[id]?.pending, true)
        }
        let multiple = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [f.show.id: [2: 40, 3: 60]], airings: provider.airings)
        let unresolved = await VarietyEpisodes.resolve(files, hints: [:], show: f.show.id, tmdb: multiple)
        XCTAssertEqual(unresolved["one"]?.pending, true)
    }

    @MainActor
    func testVarietyVerifiedDateResistsGlobalMergeAndKeepsStandaloneEditions() async throws {
        let f = VarietyFixture()
        var policies = DefaultPolicies()
        policies.episodeStrategy = EpisodeStrategy.merge.rawValue
        var provider = MockScannerTmdb(movies: [:], shows: [f.show.title: f.show], seasonCounts: [f.show.id: [1: 12, 2: 24, 3: 60]])
        provider.airings = [air(17, "第9期", date: "2022-06-02")]
        let files = [f.file("one", "喜欢你我也是.20220602.完整版.mp4"),
                     f.file("two", "喜欢你我也是.S03E18.先导片.mp4"),
                     f.file("three", "喜欢你我也是.20220604.mp4")]
        let plan = try await Scanner.scan(roots: [f.root], drive: f.drive(files), tmdbProvider: provider,
                                          globalPolicies: policies, planAdaptiveArchive: false, persistResult: false)
        let actions = plan.actions.filter { $0.kind == "file" && $0.op == "rename" }
        XCTAssertTrue(actions.contains { $0.newName.contains("S03E17") && $0.newName.contains("完整版") })
        XCTAssertTrue(actions.contains { $0.newName.contains("S03E18") && $0.newName.contains("先导片") })
        XCTAssertTrue(plan.actions.contains { $0.fileId == "three" && $0.op == "unmatched" && !$0.selected && !$0.enabled })
        XCTAssertEqual(plan.groups.first { $0.tmdbId == f.show.id }?.episodeStrategy, EpisodeStrategy.original.rawValue)
    }

    @MainActor
    func testTVNamingLanguagesPersistThroughPlanReloadAndRecalculation() async throws {
        let f = VarietyFixture()
        var policies = DefaultPolicies()
        policies.tvNaming.folderMatchFileName = false
        policies.tvNaming.fileLanguage = "bilingual"
        policies.tvNaming.folderLanguage = "english"
        var provider = f.provider
        provider.translations = ["en": "Yes I Do"]
        let files = [f.file("one", "喜欢你我也是.S03E08.mp4")]
        let plan = try await Scanner.scan(roots: [f.root], drive: f.drive(files), tmdbProvider: provider,
                                          globalPolicies: policies, planAdaptiveArchive: false, persistResult: false)
        let group = try XCTUnwrap(plan.groups.first { $0.tmdbId == f.show.id })
        XCTAssertEqual(group.title, f.show.title)
        XCTAssertEqual(group.folderNewName?.hasPrefix("Yes I Do"), true)
        XCTAssertTrue(plan.actions.contains { $0.fileId == "one" && $0.newName.hasPrefix("喜欢你我也是 Yes I Do") })
        let saved = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(plan))
        let updated = PolicyResolver.applyOverrides(to: saved, global: policies)
        XCTAssertTrue(updated.actions.contains { $0.fileId == "one" && $0.newName.hasPrefix("喜欢你我也是 Yes I Do") })
        XCTAssertEqual(updated.groups.first { $0.id == group.id }?.folderNewName, group.folderNewName)
    }

    @MainActor
    func testAnimatedMovieUsesMovieLanguageEvenWithStandaloneCutMarker() async throws {
        let f = VarietyFixture()
        let movie = MatchInfo(kind: "movie", id: 112, title: "测试动画", year: "2020",
                              originalTitle: "原題", genreIds: [16], originalLanguage: "ja")
        let provider = MockScannerTmdb(movies: [movie.title: movie], shows: [:], seasonCounts: [:], translations: ["en": "Test Film"])
        var policies = DefaultPolicies()
        policies.movieNaming.fileLanguage = "english"
        policies.movieNaming.folderMatchFileName = false
        policies.movieNaming.folderLanguage = "none"
        let file = f.file("film", "测试动画.2020.加长版.mkv", parent: "0")
        let plan = try await Scanner.scan(roots: [PlanRoot(folderId: "0", name: "根目录")],
            drive: MockScrapeDrive(tree: ["0": [file]]), tmdbProvider: provider, globalPolicies: policies,
            planAdaptiveArchive: false, persistResult: false)
        let group = try XCTUnwrap(plan.groups.first { $0.tmdbId == movie.id })
        XCTAssertEqual(group.kind, "movie")
        XCTAssertEqual(group.title, movie.title)
        XCTAssertTrue(plan.actions.contains { $0.fileId == "film" && $0.newName.hasPrefix("Test Film") })
        XCTAssertEqual(policies.movieNaming.titles(for: group).folder, "原題")
        XCTAssertTrue(plan.actions.contains { $0.op == "mkdir" && $0.newName.hasPrefix("原題") })
        policies.movieNaming.folderMatchFileName = true
        XCTAssertEqual(policies.movieNaming.titles(for: group).folder, "Test Film")
    }

    func testUnavailableTranslationFallsBackWithoutDuplicatingTitles() async {
        let movie = MatchInfo(kind: "movie", id: 7, title: "示例", originalTitle: "原題", originalLanguage: "ja")
        var naming = MediaNamingPrefs.movieDefault()
        naming.fileLanguage = "bilingual"
        let named = await VarietyFixture().provider.preparedForNaming(movie, prefs: naming)
        XCTAssertEqual(naming.titles(for: named).file, "示例")
        let english = MatchInfo(kind: "movie", id: 8, title: "Example", originalTitle: "EXAMPLE", originalLanguage: "en")
        XCTAssertEqual(naming.titles(for: english).file, "Example")
        naming.fileLanguage = "none"
        XCTAssertEqual(naming.titles(for: named).file, "原題")
    }

    func testVarietyIssueAndReleaseParserIgnoresStoryText() {
        XCTAssertEqual(VarietyTag.parse("节目.第十二期（上）")?.label, "第12期上")
        XCTAssertEqual(VarietyTag.parse("第１２期 【中】 纯享版")?.label, "第12期纯享版中")
        XCTAssertEqual(VarietyTag.parse("第12期加更下 结局")?.label, "第12期加更下")
        XCTAssertEqual(VarietyTag.parse("第12期 上海之行")?.part, "")
        XCTAssertEqual(VarietyTag.parse("第12期 王某上门做客")?.part, "")
        XCTAssertNil(VarietyTag.parse("电影.上部.1080p"))
        XCTAssertEqual(MediaParser.parse("节目.S03E23第12期上").episode, 23)
        XCTAssertEqual(VarietyTag.parse("第１２期.去广告版")?.label, "第12期去广告版")
        XCTAssertEqual(MediaParser.parse("喜欢你我也是.第十二期加更下 故事标题.mp4").cleanTitle, "喜欢你我也是")
    }

    @MainActor
    func testVarietyWrongLowerPartUsesVerifiedAiringsAcrossLayouts() async throws {
        let f = VarietyFixture()
        var provider = f.provider
        provider.airings = [air(23, "第12期上"), air(24, "第12期下"), air(25, "先导片")]
        let names = ["喜欢你我也是.S03E23.第12期上 终极告白惊现神转折.mp4",
                     "喜欢你我也是.S03E23.第12期下 CU王蓓甜蜜牵手.mp4",
                     "喜欢你我也是.S03E25.先导片.mp4"]
        for layout in 0...3 {
            let parent = layout == 3 ? "0" : "season"
            let files = names.enumerated().map { f.file("v\($0.offset)", $0.element, parent: parent) }
            let root = layout == 0 ? f.root : (layout == 1 ? f.seasonRoot : PlanRoot(folderId: "0", name: "根目录"))
            let season = CloudEntry(fileId: "season", fileName: "Season 3", isDir: true, parentFileId: "0")
            let drive = layout <= 1 ? f.drive(files) : MockScrapeDrive(tree: layout == 2 ? ["0": [season], "season": files] : ["0": files])
            let plan = try await Scanner.scan(roots: [root], drive: drive, tmdbProvider: provider, preflightTmdb: false, persistResult: false)
            let actions = plan.actions.filter { $0.kind == "file" && $0.op == "rename" }
            XCTAssertEqual(actions.compactMap(\.episode).sorted(), [23, 24, 25], "入口 \(layout)")
            let lower = try XCTUnwrap(actions.first { $0.fileId == "v1" })
            XCTAssertTrue(lower.newName.contains("S03E24") && lower.newName.contains("第12期下"))
            XCTAssertTrue(lower.oldName.contains("S03E23") && lower.note?.contains("TMDB") == true)
            XCTAssertTrue(PreviewVersions.File(action: lower, releaseDirectory: "").numberingNote?.contains("S03E23 → S03E24") == true)
            XCTAssertFalse(plan.actions.contains { $0.op == "unmatched" })
        }
    }

    @MainActor
    func testVarietyGapOnlySuggestsNumberAndManualChoiceSurvivesRescan() async throws {
        let f = VarietyFixture()
        let clips = ["23.第12期上","23.第12期下","25.先导片"].map { f.file($0, "喜欢你我也是.S03E\($0).mp4") }
        let drive = f.drive(clips)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let plan = try await ScanPlanUpdater.scan(roots: [f.root], drive: drive, store: store, tmdbProvider: f.provider, preflightTmdb: false)
        let review = try XCTUnwrap(plan.actions.first { $0.fileId == "23.第12期下" && $0.op == "unmatched" })
        XCTAssertEqual(review.episode, 24)
        XCTAssertTrue(review.blocked?.contains("S03E24") == true)
        XCTAssertFalse(review.enabled || review.selected || PlanSelection.executable(review))
        XCTAssertTrue(PlanSelection.selectedIds(plan: plan).isEmpty)
        let assignment = GroupMatchOverride(key: "lower", actionIds: [review.id], season: 3, episode: 24, year: "2019")
        let edited = try await Scanner.replanTargetGroups(plan: plan, targets: [assignment], info: f.show, drive: drive, tmdbProvider: f.provider)
        XCTAssertTrue(edited.actions.contains { $0.fileId == review.fileId && $0.op == "rename" && $0.newName.contains("S03E24") })
        XCTAssertFalse(edited.groups.contains(where: \.confirmRequired))
        store.savePlan(edited)
        let rescanned = try await ScanPlanUpdater.scan(roots: [f.root], drive: drive, store: store, tmdbProvider: f.provider, preflightTmdb: false)
        XCTAssertTrue(rescanned.actions.contains { $0.fileId == review.fileId && $0.op == "rename" && $0.episode == 24 })
        XCTAssertFalse(rescanned.actions.contains { $0.op == "unmatched" })
    }

    @MainActor
    func testVarietyVerifiedOneEpisodeKeepsThreeSegmentsInOrderAndDistinctSidecars() async throws {
        let f = VarietyFixture()
        var provider = f.provider
        provider.airings = [air(23, "第12期")]
        let parts = ["下", "上", "中"]
        var clips = parts.map { f.file($0, "喜欢你我也是.S03E23.第12期\($0).mp4") }
        clips += parts.map { f.file("sub\($0)", "喜欢你我也是.S03E23.第12期\($0).zh.srt") }
        clips.append(f.file("ambiguous", "S03E23.srt"))
        let p = try await Scanner.scan(roots: [f.root], drive: f.drive(clips), tmdbProvider: provider, preflightTmdb: false, persistResult: false)
        let videos = PreviewVersions.videoActions(p.actions)
        let rows = PreviewVersions.rowsByEpisode(videos) { "\($0.season ?? 0)-\($0.episode ?? 0)" }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.countText, "3 段")
        XCTAssertEqual(rows.first?.files.compactMap(\.fileId), ["上", "中", "下"])
        XCTAssertTrue(PreviewVersions.episodeVersions(for: videos, releaseDirName: "") { _ in "S03E23" }.isEmpty)
        XCTAssertEqual(Set(videos.map(\.newName)).count, 3)
        for part in parts {
            XCTAssertTrue(p.actions.contains { $0.fileId == "sub\(part)" && $0.newName.contains("第12期\(part)") })
        }
        XCTAssertFalse(p.actions.contains { $0.fileId == "ambiguous" })
        let stable = videos.map { f.file($0.fileId!, $0.newName) }
        let second = try await Scanner.scan(roots: [f.root], drive: f.drive(stable), tmdbProvider: provider, preflightTmdb: false, persistResult: false)
        XCTAssertTrue(PreviewVersions.videoActions(second.actions).allSatisfy { $0.op == "skip" })
    }

    @MainActor
    func testVarietyBareIssueUsesAiringNumberAndKeepsVersionsDistinct() async throws {
        let f = VarietyFixture()
        var provider = f.provider
        provider.airings = [air(17, "第九期"), air(18, "第9期加更"), air(19, "第9期未播")]
        let names = ["上", "中", "下", "纯享", "去广告版", "加长版", "完整版", "加更", "未播"]
        let clips = names.map { f.file($0, "喜欢你我也是.第9期\($0).mp4") }
        let plan = try await Scanner.scan(roots: [f.root], drive: f.drive(clips), tmdbProvider: provider, preflightTmdb: false, persistResult: false)
        let files = PreviewVersions.videoActions(plan.actions)
        XCTAssertEqual(files.count, names.count)
        XCTAssertEqual(Set(files.map(\.newName)).count, names.count)
        XCTAssertEqual(files.filter { $0.episode == 17 && $0.season == 3 }.count, 7)
        XCTAssertTrue(files.contains { $0.fileId == "加更" && $0.episode == 18 })
        XCTAssertTrue(files.contains { $0.fileId == "未播" && $0.episode == 19 })
        XCTAssertFalse(files.contains { $0.episode == 9 || $0.season == 0 })
    }

    func testVarietySpecialRequiresMatchingSeasonAndAirDateDisambiguates() async throws {
        let f = VarietyFixture()
        var provider = f.provider
        provider.airings = [air(1, "第1期"), air(41, "第9期纯享", date: "2022-06-01"),
                             air(42, "第9期纯享", date: "2022-06-02"), air(5, "第二季 第9期加更", 0), air(7, "第三季 第9期加更", 0)]
        let files = [f.file("sp", "第9期加更.mp4"), f.file("date", "第9期纯享.20220602.mp4"),
                     f.file("ambiguous", "第9期纯享.mp4"), f.file("missing", "第17期未播.mp4"),
                     f.file("explicit", "S00E09.第9期加更.mp4"), f.file("special", "S03E48.第9期纯享.mp4")]
        let result = await VarietyEpisodes.resolve(files, hints: [:], show: f.show.id, tmdb: provider)
        XCTAssertEqual(result["sp"]?.season, 0)
        XCTAssertEqual(result["sp"]?.episode, 7)
        XCTAssertEqual(result["date"]?.episode, 42)
        XCTAssertEqual(result["ambiguous"]?.pending, true)
        XCTAssertEqual(result["missing"]?.pending, true)
        XCTAssertEqual(result["explicit"]?.episode, 9)
        XCTAssertEqual(result["special"]?.episode, 48)
    }

    func testVarietyNoGuessForMultipleSeasonsOrOccupiedNextSlot() async throws {
        let f = VarietyFixture()
        let provider = MockScannerTmdb(movies: [:], shows: [f.show.title: f.show], seasonCounts: [f.show.id: [2: 60, 3: 60]],
            airings: [air(23, "第12期上"), air(24, "第12期下")])
        let files = [f.file("a", "S03E23.第12期上.mp4"), f.file("b", "S03E23.第12期下.mp4"),
                     f.file("taken", "S03E24.mp4"), f.file("bare", "第12期上.mp4")]
        let map = await VarietyEpisodes.resolve(files, hints: [:], show: f.show.id, tmdb: provider)
        XCTAssertEqual(map["b"]?.pending, true)
        XCTAssertNil(map["b"]?.suggestedEpisode)
        XCTAssertEqual(map["bare"]?.pending, true)
    }

    @MainActor
    func testVarietyUnverifiedIssueDoesNotBecomeEpisodeOrSpecialOnScan() async throws {
        let f = VarietyFixture()
        let files = [f.file("upper", "喜欢你我也是.第十二期上.mp4"),
                     f.file("bonus", "喜欢你我也是.第12期加更.mp4"), f.file("cut", "喜欢你我也是.纯享版.mp4")]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try await ScanPlanUpdater.scan(roots: [f.root], drive: f.drive(files),
            store: PlanAndTaskStore(storageURL: dir), tmdbProvider: f.provider, preflightTmdb: false)
        let actions = PreviewVersions.videoActions(plan.actions)
        XCTAssertEqual(Set(actions.compactMap(\.fileId)), Set(files.map(\.fileId)))
        XCTAssertTrue(actions.allSatisfy { $0.op == "unmatched" && $0.blocked != nil && $0.episode == nil && $0.season == 3 })
        XCTAssertTrue(PlanSelection.selectedIds(plan: plan).isEmpty)
        XCTAssertTrue(plan.groups.contains(where: \.confirmRequired))
    }

    @MainActor
    func testVarietyManualChoiceWinsEvenWhenCatalogSplitsSegments() async throws {
        let f = VarietyFixture()
        let clips = ["23.第12期上","23.第12期下","25.先导片"].map { f.file($0, "喜欢你我也是.S03E\($0).mp4") }
        let drive = f.drive(clips)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let plan = try await ScanPlanUpdater.scan(roots: [f.root], drive: drive, store: store, tmdbProvider: f.provider, preflightTmdb: false)
        let pending = try XCTUnwrap(plan.actions.first { $0.op == "unmatched" && $0.fileId == "23.第12期下" })
        let keep = GroupMatchOverride(key: "keep", actionIds: [pending.id], season: 3, episode: 23, year: "2019")
        let edited = try await Scanner.replanTargetGroups(plan: plan, targets: [keep], info: f.show, drive: drive, tmdbProvider: f.provider)
        store.savePlan(edited)
        var provider = f.provider
        provider.airings = [air(23, "第12期上"), air(24, "第12期下")]
        let next = try await ScanPlanUpdater.scan(roots: [f.root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let decision = try XCTUnwrap(next.actions.first { $0.op == "rename" && $0.fileId == pending.fileId })
        XCTAssertEqual(decision.episode, 23)
        XCTAssertTrue(decision.newName.contains("第12期下"))
        XCTAssertFalse(next.actions.contains { $0.op == "unmatched" })
    }

    func testVarietyDifferentPartsAndEditionsExcludedFromDuplicateGrouping() {
        let items = ["上", "下", "纯享版", "完整版"].map { part -> DuplicateDetector.Candidate in
            let name = "喜欢你我也是.S03E23.第12期\(part).mp4"
            let entry = CloudEntry(fileId: part, fileName: name, isDir: false, size: 100, parentFileId: "s",
                                   contentHash: String(repeating: "a", count: 32), hashAlgorithm: "MD5")
            return DuplicateDetector.Candidate(accountId: "mock", entry: entry, sourcePath: name, workKey: "1",
                workTitle: "喜欢你我也是", season: 3, episode: 23, targetDir: "Season 03", targetName: name)
        }
        XCTAssertTrue(DuplicateDetector.analyze(candidates: items).isEmpty)
    }

    @MainActor
    func testVarietyExplicitEpisodesWinOverReleaseLabelsAcrossContainers() async throws {
        let f = VarietyFixture()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try await ScanPlanUpdater.scan(roots: [f.root], drive: f.drive(f.clips),
            store: PlanAndTaskStore(storageURL: dir), tmdbProvider: f.provider, preflightTmdb: false)
        let videos = plan.actions.filter { $0.kind == "file" }
        XCTAssertEqual(videos.count, 10)
        XCTAssertEqual(Set(videos.compactMap(\.fileId)), Set(f.clips.map(\.fileId)))
        XCTAssertTrue(videos.allSatisfy { $0.season == 3 && $0.episode == $0.fileId.flatMap(Int.init) && $0.op == "rename" })
        XCTAssertFalse(plan.actions.contains { $0.season == 0 || $0.episode == 48 })
    }

    private var seasonLibrary: DefaultPolicies {
        var policies = DefaultPolicies()
        policies.adaptiveDirectory = true
        policies.adaptiveTargetAccountId = "mock-scrape-acct"
        policies.adaptiveTargetDirId = "library"
        policies.adaptiveTargetDirPath = "/A1"
        return policies
    }

    private var thirdSeasonDirectory: String { "喜欢你我也是 3 (2019) {tmdb-124265}" }
    private var varietyDirectory: String { "喜欢你我也是 (2019) {tmdb-124265}" }

    private func archiveDir(_ id: String, _ name: String, _ parent: String) -> CloudEntry {
        CloudEntry(fileId: id, fileName: name, isDir: true, parentFileId: parent)
    }

    @MainActor
    private func singleSeasonPlan() async throws -> ScrapePlan {
        let f = VarietyFixture()
        return try await Scanner.scan(roots: [f.seasonRoot], drive: f.drive(f.clips), tmdbProvider: f.provider,
                                      planAdaptiveArchive: false, preflightTmdb: false, persistResult: false)
    }

    @MainActor
    func testStandaloneSeasonArchiveRescanUsesRealShowAndSeasonParents() async throws {
        let f = VarietyFixture()
        let drive = f.drive(f.clips)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let previous = AppSettings.shared.policies
        let target = AppSettings.shared.archiveTargets[drive.accountId]
        defer {
            AppSettings.shared.policies = previous
            AppSettings.shared.setArchiveTarget(target, for: drive.accountId)
        }
        AppSettings.shared.policies = DefaultPolicies()
        AppSettings.shared.setArchiveTarget(.init(folderId: "library", displayPath: "/A1"), for: drive.accountId)
        let first = try await ScanPlanUpdater.scan(roots: [f.seasonRoot], drive: drive, store: store,
                                                    tmdbProvider: f.provider, preflightTmdb: false)
        let again = try await ScanPlanUpdater.scan(roots: [f.seasonRoot], drive: drive, store: store,
                                                    tmdbProvider: f.provider, preflightTmdb: false)
        let matched = try await Scanner.replanGroup(plan: again, groupId: try XCTUnwrap(again.groups.first?.id),
                                                     info: f.show, drive: drive, tmdbProvider: f.provider)
        for plan in [first, again, matched] {
            let group = try XCTUnwrap(plan.groups.first)
            let move = try XCTUnwrap(plan.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
            let show = try XCTUnwrap(PlanSelection.dependencyOf(move, all: plan.actions))
            let category = try XCTUnwrap(PlanSelection.dependencyOf(show, all: plan.actions))
            XCTAssertEqual(category.destParentId, "library")
            XCTAssertEqual(category.newName, "剧集")
            XCTAssertEqual(show.newName, thirdSeasonDirectory)
            XCTAssertEqual(move.parentId, "show")
            XCTAssertEqual(move.fileId, "season")
            XCTAssertEqual(move.season, 3)
            XCTAssertTrue([category, show, move].allSatisfy { $0.selected && $0.archiveTargetAccountId == drive.accountId })
            XCTAssertEqual(plan.actions.filter { $0.op == "move" }.count, 1)
            XCTAssertFalse(plan.actions.contains { $0.fileId == "show" || ($0.op == "mkdir" && $0.parentId == "season") })
            let rename = try XCTUnwrap(LibraryDestination.selectedFolderRename(for: group, actions: plan.actions))
            XCTAssertEqual(rename.newName, "Season 03")
            let prepared = try ExecutionEngine.preparedExecution(plan: plan, actionIds: [move.id], appliedDirectoryIds: [])
            XCTAssertEqual(prepared.actionIds, [category.id, show.id, move.id])
            XCTAssertEqual(LibraryDestination.cardPreview(for: group, actions: plan.actions, plan: plan,
                showManagedArchive: true, currentArchiveConfigured: true).paths, ["/A1/剧集/\(thirdSeasonDirectory)/Season 03"])
            let off = PlanSelection.set(plan: plan, ids: [move.id], on: false)
            XCTAssertFalse(off.actions.contains { $0.op == "mkdir" && $0.selected })
            let on = PlanSelection.set(plan: off, ids: [move.id], on: true)
            XCTAssertEqual(on.actions.filter { $0.op == "mkdir" && $0.selected }.count, 2)
            var onlyNames = on
            onlyNames.groups[0].policyOverride = PolicyOverride(renameOnly: true)
            let restricted = onlyNames.applyingRenameOnly()
            XCTAssertFalse(restricted.actions.contains { ($0.op == "move" || $0.op == "mkdir") && $0.selected })
            XCTAssertEqual(restricted.restoringRenameOnlySelections().actions, onlyNames.actions)
        }
    }

    @MainActor
    func testStandaloneSeasonArchiveReusesVerifiedShowAndSkipsSameSeason() async throws {
        let raw = try await singleSeasonPlan()
        let category = archiveDir("tv", "剧集", "library")
        let show = archiveDir("target", varietyDirectory, "tv")
        var tree = ["library": [category], "tv": [show], "target": [archiveDir("one", "Season 01", "target")]]
        let plan = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: seasonLibrary, drive: MockScrapeDrive(tree: tree))
        XCTAssertEqual(plan.actions.first { $0.op == "move" }?.destParentId, "target")
        XCTAssertFalse(plan.actions.contains { $0.op == "mkdir" })
        let group = try XCTUnwrap(plan.groups.first)
        let input = WorkDetailInput(primary: .init(id: .init(plan: plan.id, group: group.id), plan: plan),
            related: [], group: group, imageQuality: .original, posterURL: nil)
        let snapshot = await input.prepare()
        XCTAssertEqual(snapshot?.folderPlan.title, "将合并到已有剧集")
        XCTAssertEqual(snapshot?.folderPlan.name, varietyDirectory)
        XCTAssertEqual(snapshot?.folderPlan.rows.map(\.name), ["Season 01", "Season 03"])
        XCTAssertEqual(snapshot?.folderPlan.rows.map(\.highlighted), [false, true])
        XCTAssertEqual(snapshot?.pages.first?.headerTitle, "第 3 季")
        XCTAssertEqual(snapshot?.pages.first?.firstEpisodeFileCount, 1)
        XCTAssertEqual(snapshot?.pages.first?.episodeCount, 10)
        for duplicate in ["Season 3", "Season 03", "S03", "第三季"] {
            tree["target"] = [archiveDir("other", duplicate, "target")]
            tree["other"] = VarietyFixture().clips
            let conflict = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: seasonLibrary, drive: MockScrapeDrive(tree: tree))
            XCTAssertEqual(conflict.actions.filter { $0.archiveVideoId != nil && $0.blocked != nil }.count, 10)
            XCTAssertFalse(conflict.actions.contains { AdaptiveDirectoryPlanner.isManagedArchiveAction($0) })
        }
        tree["tv"] = [archiveDir("show", varietyDirectory, "tv")]
        tree["show"] = [archiveDir("season", "Season 3", "show")]
        let there = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: seasonLibrary, drive: MockScrapeDrive(tree: tree))
        XCTAssertFalse(there.actions.contains { $0.op == "move" || $0.op == "mkdir" })
        XCTAssertEqual(there.groups.first?.archiveScanStatus, .alreadyInLibrary(parentPath: "A1/剧集/\(varietyDirectory)"))
    }

    @MainActor
    func testStandaloneSeasonArchivesByGenreAndReusesLegacyShowByIdentity() async throws {
        var raw = try await singleSeasonPlan()
        for (genre, category) in [(10764, "综艺"), (16, "动漫")] {
            raw.groups[0].genreIds = [genre]
            let fresh = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: seasonLibrary,
                                                               drive: MockScrapeDrive(tree: ["library": []]))
            let move = try XCTUnwrap(fresh.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
            XCTAssertEqual(move.destLabel, "A1/\(category)/\(thirdSeasonDirectory)")
            XCTAssertTrue(fresh.actions.contains { $0.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir && $0.newName == category })

            let target = archiveDir("target", varietyDirectory, "tv")
            let legacyTree = ["library": [archiveDir("tv", "剧集", "library")], "tv": [target], "target": []]
            let legacy = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: seasonLibrary, drive: MockScrapeDrive(tree: legacyTree))
            let legacyMove = try XCTUnwrap(legacy.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
            XCTAssertEqual(legacyMove.destParentId, target.fileId)
            XCTAssertEqual(legacyMove.destLabel, "A1/剧集/\(varietyDirectory)")
        }
    }

    @MainActor
    func testStandaloneSeasonArchiveRespectsNamingAndDisabledRename() async throws {
        let raw = try await singleSeasonPlan()
        let drive = VarietyFixture().drive([])
        for renameFolders in [true, false] {
            var policy = seasonLibrary
            policy.renameFolders = renameFolders
            policy.seasonFolders = !renameFolders
            policy.tvNaming.folderYearEnabled = false
            let plan = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: policy, drive: drive)
            XCTAssertNil(plan.groups.first?.folderNewName)
            let path = LibraryDestination.previewDestinations(for: plan.groups[0], actions: plan.actions)
            XCTAssertEqual(path.first?.path, "/A1/剧集/喜欢你我也是 3 {tmdb-124265}/Season 3")
            XCTAssertFalse(plan.actions.contains { $0.op == "rename" && $0.kind == "folder" })
            let cleared = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: DefaultPolicies(), drive: drive)
            XCTAssertFalse(cleared.actions.contains { AdaptiveDirectoryPlanner.isManagedArchiveAction($0) })
        }
    }

    @MainActor
    func testStandaloneSeasonArchiveProtectsSourceAndAmbiguousDestinations() async throws {
        let raw = try await singleSeasonPlan()
        let category = archiveDir("tv", "剧集", "library")
        let show = archiveDir("target", thirdSeasonDirectory, "tv")
        let file = CloudEntry(fileId: "file", fileName: thirdSeasonDirectory, isDir: false, parentFileId: "tv")
        for tree in [["library": [category], "tv": [show, show]], ["library": [category], "tv": [file]],
                     ["show": [archiveDir("sibling", "Season 03", "show")]]] {
            let plan = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: seasonLibrary, drive: MockScrapeDrive(tree: tree))
            XCTAssertFalse(plan.actions.contains { AdaptiveDirectoryPlanner.isManagedArchiveAction($0) })
            XCTAssertNotNil(plan.groups.first?.archiveScanStatus)
        }
    }

    @MainActor
    func testStandaloneSeasonArchiveSharesOneShowAcrossTwoSelectedSeasons() async throws {
        var raw = try await singleSeasonPlan()
        let extra = PlanGroup(id: "g2", kind: "tv", tmdbId: 124265, title: "喜欢你我也是", year: "2019",
            posterPath: nil, folderId: "s4", folderName: "Season 04", folderNewName: nil, rating: nil, confidence: nil,
            note: nil, warn: nil, actionIds: [])
        raw.groups.append(extra)
        raw.scanParents = ["s4": "show", "season": "show"]
        let merged = SeriesMerger.mergeIfEnabled(raw, enabled: true, appendTag: true)
        let plan = await AdaptiveDirectoryPlanner.apply(plan: merged, policies: seasonLibrary, drive: VarietyFixture().drive([]))
        let moves = plan.actions.filter { $0.op == "move" }
        XCTAssertEqual(Set(moves.compactMap(\.fileId)), ["season", "s4"])
        XCTAssertEqual(Set(moves.compactMap(\.destRef)).count, 1)
        XCTAssertEqual(plan.actions.filter { $0.op == "mkdir" }.map(\.newName), ["剧集", varietyDirectory])
        let off = PlanSelection.set(plan: plan, ids: [moves[0].id], on: false)
        XCTAssertEqual(off.actions.filter { $0.op == "mkdir" && $0.selected }.count, 2)

        var disabled = seasonLibrary
        disabled.mergeTvSeries = false
        raw.policySnapshot = .init(defaults: disabled, nfoFields: NfoFieldSelection())
        let independent = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: disabled, drive: VarietyFixture().drive([]))
        let separate = independent.actions.filter { $0.op == "move" }
        XCTAssertEqual(Set(separate.compactMap(\.destRef)).count, 2)
        XCTAssertEqual(Set(separate.compactMap(\.fileId)), ["season", "s4"])
        XCTAssertEqual(PreviewWorkspaceScope.cards(in: [independent]).count, 2)
    }

    @MainActor
    func testStandaloneSeasonArchiveRejectsLegacyCategoryMoveAtExecution() async throws {
        var raw = try await singleSeasonPlan()
        let old = PlanAction(id: "old", op: "move", groupId: raw.groups[0].id, fileId: "season", parentId: "show",
            oldName: varietyDirectory, newName: varietyDirectory, destParentId: "tv", destRef: nil, destLabel: "A1/剧集",
            kind: AdaptiveDirectoryPlanner.kindAdaptiveMove, mediaKind: "tv", tmdbId: 124265, season: nil, episode: nil,
            artworkUrl: nil, selected: true, done: false, error: nil, note: nil, archiveTargetAccountId: raw.accountId)
        raw.actions.append(old)
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: raw, actionIds: [old.id], appliedDirectoryIds: []))
        let fixed = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: seasonLibrary, drive: VarietyFixture().drive([]))
        XCTAssertFalse(fixed.actions.contains { $0.id == old.id })
        XCTAssertEqual(fixed.actions.first { $0.op == "move" }?.destLabel, "A1/剧集/\(thirdSeasonDirectory)")
    }

    private func incrementalTree(source: [CloudEntry], target: [CloudEntry], showName: String? = nil) -> [String: [CloudEntry]] {
        ["library": [archiveDir("tv", "剧集", "library")],
         "tv": [archiveDir("target", showName ?? varietyDirectory, "tv")],
         "target": [archiveDir("s03", "Season 03", "target")],
         "s03": target,
         "show": [archiveDir("season", "Season 3", "show")],
         "season": source]
    }

    @MainActor
    private func incrementalPlan(_ tree: [String: [CloudEntry]], whole: Bool = false,
                                 policies: DefaultPolicies? = nil) async throws -> ScrapePlan {
        let f = VarietyFixture()
        let drive = MockScrapeDrive(tree: tree)
        let root = whole ? PlanRoot(folderId: "show", name: "/测试/\(varietyDirectory)", parentId: "inbox") : f.seasonRoot
        let global = policies ?? seasonLibrary
        return try await Scanner.scan(roots: [root], drive: drive, tmdbProvider: f.provider,
            policySnapshot: PlanPolicySnapshot(defaults: global, nfoFields: NfoFieldSelection()),
            preflightTmdb: false, persistResult: false)
    }

    @MainActor
    func testIncrementalWholeShowAddsFourSeasonsAroundExistingThird() async throws {
        let f = VarietyFixture()
        var tree = incrementalTree(source: [], target: [f.file("keep", "喜欢你我也是.S03E01.mkv", parent: "s03")],
                                   showName: "旧片名 {tmdb-124265}")
        let seasons = [1, 2, 4, 5]
        tree["show"] = seasons.map { archiveDir("in\($0)", "Season \($0)", "show") }
        for n in seasons {
            tree["in\(n)"] = [f.file("v\(n)", "喜欢你我也是.S0\(n)E01.mkv", parent: "in\(n)")]
        }
        let plan = try await incrementalPlan(tree, whole: true)
        let moves = plan.actions.filter { $0.op == "move" && $0.kind == "file" }
        XCTAssertEqual(moves.compactMap(\.season).sorted(), seasons)
        XCTAssertEqual(plan.actions.filter { $0.op == "mkdir" }.count, 4)
        for move in moves {
            let dir = try XCTUnwrap(PlanSelection.dependencyOf(move, all: plan.actions))
            XCTAssertEqual(dir.destParentId, "target")
            XCTAssertEqual(dir.newName, StandardNaming.seasonDirName(try XCTUnwrap(move.season)))
            XCTAssertEqual(move.destLabel, "A1/剧集/旧片名 {tmdb-124265}/\(dir.newName)")
            let prepared = try ExecutionEngine.preparedExecution(plan: plan, actionIds: [move.id], appliedDirectoryIds: [])
            XCTAssertEqual(prepared.actionIds, [dir.id, move.id])
        }
        XCTAssertFalse(plan.actions.contains { $0.fileId == "show" || $0.fileId == "keep" || $0.op == "delete" || $0.kind == "tvshow_nfo" })
        let paths = LibraryDestination.previewDestinations(for: plan.groups[0], actions: plan.actions)
        XCTAssertEqual(paths.count, 4)
        XCTAssertEqual(LibraryDestination.cardSummaryPath(paths.map(\.path)), "/A1/剧集/旧片名 {tmdb-124265}")
    }

    @MainActor
    func testIncrementalSeasonOnlyAdds21To30WithoutTouchingEarlierEpisodes() async throws {
        let f = VarietyFixture()
        let source = (1...30).map { f.file("new\($0)", String(format: "喜欢你我也是.S03E%02d.1080p.mp4", $0)) }
        let existing = (1...20).map { f.file("old\($0)", String(format: "喜欢你我也是.S03E%02d.4K.mkv", $0), parent: "s03") }
        let tree = incrementalTree(source: source, target: existing)
        for whole in [false, true] {
            let plan = try await incrementalPlan(tree, whole: whole)
            let moves = plan.actions.filter { $0.op == "move" && $0.kind == "file" && $0.selected }
            XCTAssertEqual(moves.compactMap(\.episode).sorted(), Array(21...30))
            XCTAssertTrue(moves.allSatisfy { $0.destParentId == "s03" && $0.archiveTargetAccountId == plan.accountId })
            XCTAssertEqual(plan.actions.filter { $0.kind == "file" && $0.op == "skip" && $0.blocked != nil }.count, 20)
            XCTAssertFalse(plan.actions.contains { $0.selected && ($0.op == "mkdir" || $0.kind == "folder" || ($0.episode ?? 21) < 21) })
            let preview = LibraryDestination.previewDestinations(for: plan.groups[0], actions: plan.actions)
            XCTAssertEqual(preview.map(\.path), ["/A1/剧集/\(varietyDirectory)/Season 03"])
            let stored = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(plan))
            XCTAssertEqual(stored.actions.compactMap(\.archiveVideoId), plan.actions.compactMap(\.archiveVideoId))
        }
    }

    @MainActor
    func testIncrementalMixedSeasonsAndRangeOverlapStayIndependent() async throws {
        let f = VarietyFixture()
        var tree = incrementalTree(source: [f.file("overlap", "喜欢你我也是.S03E02-E04.mp4"),
            f.file("add", "喜欢你我也是.S03E05.mp4")], target: [f.file("old", "喜欢你我也是.S03E03.mkv", parent: "s03")])
        tree["show"]?.append(archiveDir("other", "Season 4", "show"))
        tree["other"] = [f.file("v4", "喜欢你我也是.S04E01.mp4", parent: "other")]
        let plan = try await incrementalPlan(tree, whole: true)
        XCTAssertEqual(Set(plan.actions.filter { $0.op == "move" }.compactMap(\.fileId)), ["add", "v4"])
        XCTAssertEqual(plan.actions.filter { $0.op == "mkdir" }.map(\.newName), ["Season 04"])
        XCTAssertFalse(plan.actions.contains { $0.fileId == "overlap" && PlanSelection.executable($0) })
    }

    @MainActor
    func testIncrementalSubtitlesAndNfoFollowOnlyNewEpisode() async throws {
        let f = VarietyFixture()
        let a = "喜欢你我也是.S03E21"
        let b = "喜欢你我也是.S03E22"
        let source = [f.file("v", a + ".mp4"), f.file("sub", a + ".zh.srt"), f.file("nfo", a + ".nfo"),
            f.file("same", b + ".mp4"), f.file("skip", b + ".en.srt"), f.file("other", "说明.txt")]
        let tree = incrementalTree(source: source, target: [f.file("stored", b + ".mkv", parent: "s03")])
        let plan = try await incrementalPlan(tree)
        let moves = plan.actions.filter { $0.op == "move" }
        XCTAssertEqual(Set(moves.compactMap(\.fileId)), ["v", "sub", "nfo"])
        XCTAssertTrue(moves.allSatisfy { $0.archiveVideoId == "v" && $0.destParentId == "s03" })
        XCTAssertFalse(plan.actions.contains { $0.kind == "episode_nfo" || $0.fileId == "skip" })
        let video = try XCTUnwrap(moves.first { $0.kind == "file" })
        let off = PlanSelection.set(plan: plan, ids: [video.id], on: false)
        XCTAssertFalse(off.actions.contains { $0.archiveVideoId == "v" && $0.selected && PlanSelection.executable($0) })
        let sub = try XCTUnwrap(moves.first { $0.kind == "subtitle" })
        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: plan, actionIds: [sub.id], appliedDirectoryIds: []))
    }

    @MainActor
    func testIncrementalAmbiguityUnreadableOrUnknownSeasonProtectsLibrary() async throws {
        let f = VarietyFixture()
        var tree = incrementalTree(source: f.clips, target: [f.file("unknown", "没有编号.mp4", parent: "s03")])
        for stage in 0...2 {
            if stage == 1 { tree["target"]?.append(archiveDir("second", "第三季", "target")) }
            if stage == 2 { tree["tv"]?.append(archiveDir("twice", "另一份 {tmdb-124265}", "tv")) }
            let plan = try await incrementalPlan(tree)
            XCTAssertFalse(plan.actions.contains { $0.op == "move" || $0.op == "mkdir" })
            XCTAssertNotNil(plan.groups.first?.archiveScanStatus)
        }
    }

    @MainActor
    func testIncrementalDestinationRecheckedBeforeMoveAndNoFullScrapeOverwrite() async throws {
        let f = VarietyFixture()
        var policy = seasonLibrary
        policy.fullScrape = true
        let tree = incrementalTree(source: [f.file("v", "喜欢你我也是.S03E23.mp4")], target: [])
        let plan = try await incrementalPlan(tree, policies: policy)
        let video = try XCTUnwrap(plan.actions.first { $0.op == "move" && $0.kind == "file" })
        XCTAssertNoThrow(try TVArchiveMerger.verifyMove(video, entries: []))
        XCTAssertThrowsError(try TVArchiveMerger.verifyMove(video, entries: [f.file("late", "喜欢你我也是.S03E22-E24.mkv")]))
        let asset = try XCTUnwrap(plan.actions.first { $0.kind == "episode_nfo" })
        XCTAssertEqual(asset.destParentId, "s03")
        XCTAssertFalse(asset.replaceExisting)
        let downstream = ConflictPolicy.dependentActionIds(conflictAction: video, allActions: plan.actions)
        XCTAssertTrue(downstream.contains(asset.id))
    }

    @MainActor
    func testIncrementalRescanPreservesDeselectionAndNewLibraryFiles() async throws {
        let f = VarietyFixture()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        var tree = incrementalTree(source: Array(f.clips.prefix(3)), target: [])
        let drive = MockScrapeDrive(tree: tree)
        let old = AppSettings.shared.archiveTargets[drive.accountId]
        defer { AppSettings.shared.setArchiveTarget(old, for: drive.accountId) }
        AppSettings.shared.setArchiveTarget(.init(folderId: "library", displayPath: "/A1"), for: drive.accountId)
        let first = try await ScanPlanUpdater.scan(roots: [f.seasonRoot], drive: drive, store: store, tmdbProvider: f.provider, preflightTmdb: false)
        let disabled = try XCTUnwrap(first.actions.first { $0.op == "move" && $0.fileId == "42" })
        let edited = PlanSelection.set(plan: first, ids: [disabled.id], on: false)
        try store.saveEditedPlan(edited, original: first)
        tree["s03"] = [f.file("arrived", "喜欢你我也是.S03E41.mkv", parent: "s03")]
        let next = try await ScanPlanUpdater.scan(roots: [f.seasonRoot], drive: MockScrapeDrive(tree: tree),
                                                   store: store, tmdbProvider: f.provider, preflightTmdb: false)
        XCTAssertEqual(next.actions.filter { $0.op == "move" && $0.selected }.compactMap(\.fileId), ["43"])
        XCTAssertFalse(next.actions.contains { $0.archiveVideoId == "42" && $0.selected && PlanSelection.executable($0) })
    }

    @MainActor
    func testIncrementalVarietyPartsAndDisabledRenameRemainDistinct() async throws {
        let f = VarietyFixture()
        var policy = seasonLibrary
        policy.renameFiles = false
        let source = [f.file("v", "喜欢你我也是.S03E23.第12期下.mp4")]
        let tree = incrementalTree(source: source, target: [f.file("up", "喜欢你我也是.S03E23.第12期上.mp4", parent: "s03")],
                                   showName: "旧名 (2019) {124265}")
        let plan = try await incrementalPlan(tree, policies: policy)
        let move = try XCTUnwrap(plan.actions.first { $0.op == "move" })
        XCTAssertEqual(move.newName, source[0].fileName)
        XCTAssertEqual(move.destParentId, "s03")
        XCTAssertFalse(plan.actions.contains { $0.op == "rename" && $0.selected })
    }

    private final class IncrementalCountingDrive: CloudDrive, @unchecked Sendable {
        let kind: ProviderKind
        let accountId = "mock-scrape-acct"
        let rootId = "0"
        let trashSupport: TrashSupport = .recycle
        var tree: [String: [CloudEntry]]
        var beforeRead: (@Sendable (String) async throws -> Void)?
        var reads: [String] = []
        var batches: [[String]] = []
        var singleMoves = 0
        init(_ entries: [String: [CloudEntry]], kind: ProviderKind) {
            tree = entries
            self.kind = kind
        }
        func list(folderId: String) async throws -> [CloudEntry] {
            try await beforeRead?(folderId)
            reads.append(folderId)
            return tree[folderId] ?? []
        }
        func moveBatch(fileIds: [String], destParentId: String) async throws -> [String: String] {
            batches.append(fileIds)
            let ids = Set(fileIds)
            let moved = (tree["season"] ?? []).filter { ids.contains($0.fileId) }
            tree["season"]?.removeAll { ids.contains($0.fileId) }
            tree[destParentId, default: []] += moved.map { entry in
                CloudEntry(fileId: entry.fileId, fileName: entry.fileName, isDir: false, size: entry.size,
                           parentFileId: destParentId, etag: entry.etag)
            }
            return Dictionary(uniqueKeysWithValues: moved.map { ($0.fileId, $0.fileId) })
        }
        func rename(fileId: String, newName: String) async throws -> String { throw DriveError.invalidInput("unexpected rename") }
        func mkdir(parentId: String, name: String) async throws -> String { throw DriveError.invalidInput("unexpected mkdir") }
        func move(fileId: String, destParentId: String) async throws -> String {
            guard fileId == "show", let folder = tree["inbox"]?.first else { throw DriveError.invalidInput("unexpected single move") }
            singleMoves += 1
            tree["inbox"] = []
            tree[destParentId, default: []].append(CloudEntry(fileId: fileId, fileName: folder.fileName,
                isDir: true, parentFileId: destParentId))
            return fileId
        }
        func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt { throw DriveError.invalidInput("unexpected upload") }
        func trash(fileId: String) async throws -> String { throw DriveError.invalidInput("unexpected trash") }
    }

    @MainActor
    func testIncrementalBatchRecheckUsesSameReadsAndStopsLateOverlap() async throws {
        let f = VarietyFixture()
        let source = (21...30).map { f.file("v\($0)", "喜欢你我也是.S03E\($0).mp4") }
        let target = (1...20).map { f.file("old\($0)", String(format: "喜欢你我也是.S03E%02d.mkv", $0), parent: "s03") }
        let tree = incrementalTree(source: source, target: target)
        var policy = seasonLibrary
        policy.renameFiles = false
        let plan = try await incrementalPlan(tree, policies: policy)
        let actions = plan.actions.filter { $0.op == "move" && $0.kind == "file" }
        XCTAssertEqual(actions.count, 10)
        let items = actions.map { BatchMoveItem(action: $0.id, id: $0.fileId!, parent: "season") }
        let check = try XCTUnwrap(TVArchiveMerger.batchValidator(for: actions))
        for kind in [ProviderKind.p123, .guangya] {
            // 用同一批十集、相同分类和已经缓存的来源，分别比较归档规划与纯移动阶段。
            for incremental in [false, true] {
                var comparison = tree
                comparison["inbox"] = [archiveDir("show", varietyDirectory, "inbox")]
                comparison["show"] = [archiveDir("season", "Season 03", "show")]
                if !incremental { comparison["tv"] = []; comparison["target"] = nil; comparison["s03"] = nil }
                let counted = IncrementalCountingDrive(comparison, kind: kind)
                let snapshot = ScanSnapshotDrive(counted)
                let origin = PlanRoot(folderId: "show", name: "/来源/\(varietyDirectory)", parentId: "inbox")
                let raw = try await Scanner.scan(roots: [origin], drive: snapshot, tmdbProvider: f.provider,
                    policySnapshot: PlanPolicySnapshot(defaults: policy, nfoFields: NfoFieldSelection()),
                    planAdaptiveArchive: false, preflightTmdb: false, persistResult: false)
                counted.reads = []
                let organized = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: policy, drive: snapshot)
                XCTAssertEqual(counted.reads, incremental ? ["library", "tv", "target", "s03"] : ["library", "tv"])
                let moves = organized.actions.filter { $0.op == "move" && $0.selected }
                XCTAssertEqual(moves.count, incremental ? 10 : 1)
                if !incremental {
                    let folder = try XCTUnwrap(moves.first)
                    XCTAssertEqual(folder.fileId, "show")
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: temp) }
                    let normal = ReversibleTransaction(taskId: "normal", drive: counted, wal: ReversibleWalStore(storageURL: temp))
                    counted.reads = []
                    _ = try await normal.move(action: folder.id, id: "show", parent: "inbox", dest: "tv")
                    XCTAssertEqual(counted.reads, ["inbox", "tv", "tv"])
                    XCTAssertEqual(counted.singleMoves, 1)
                }
            }
            for mode in 0...2 {
                let drive = IncrementalCountingDrive(tree, kind: kind)
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: url) }
                let tx = ReversibleTransaction(taskId: "test", drive: drive, wal: ReversibleWalStore(storageURL: url))
                if mode == 2 {
                    drive.tree["s03"]?.append(f.file("late", "喜欢你我也是.S03E29.2160p.mkv", parent: "s03"))
                    do {
                        _ = try await tx.moveBatch(items: items, dest: "s03", validateDestination: check)
                        XCTFail("late overlap")
                    } catch {
                        XCTAssertTrue(error.localizedDescription.contains("目标已包含"))
                    }
                    XCTAssertEqual(drive.reads, ["season", "s03"])
                    XCTAssertTrue(drive.batches.isEmpty)
                    XCTAssertEqual(drive.tree["season"]?.count, 10)
                } else {
                    let moved = try await tx.moveBatch(items: items, dest: "s03", validateDestination: mode == 0 ? nil : check)
                    XCTAssertEqual(moved.count, 10)
                    XCTAssertEqual(drive.reads, ["season", "s03", "s03"])
                    XCTAssertEqual(drive.batches.count, 1)
                    XCTAssertEqual(drive.tree["s03"]?.count, 30)
                    XCTAssertTrue(drive.tree["season"]?.isEmpty == true)
                }
            }
        }
    }

    @MainActor
    func testVarietySeasonRootAndRematchDoNotCreateNestedSeason() async throws {
        let f = VarietyFixture()
        let drive = f.drive([f.file("49", "S03E49.第12期加更上.mp4"), f.file("50", "S03E50.第12期加更下.mp4")])
        let first = try await Scanner.scan(roots: [f.seasonRoot], drive: drive, tmdbProvider: f.provider,
            preflightTmdb: false, persistResult: false)
        let group = try XCTUnwrap(first.groups.first)
        let rematched = try await Scanner.replanGroup(plan: first, groupId: group.id, info: f.show, drive: drive, tmdbProvider: f.provider)
        for plan in [first, rematched] {
            XCTAssertEqual(plan.groups.first?.tmdbId, f.show.id)
            XCTAssertNil(plan.groups.first?.folderNewName)
            XCTAssertEqual(plan.actions.filter { $0.kind == "file" && $0.season == 3 }.compactMap(\.episode).sorted(), [49, 50])
            XCTAssertFalse(plan.actions.contains { $0.op == "mkdir" || $0.op == "move" || ($0.kind == "folder" && $0.op == "rename") })
        }
    }

    @MainActor
    func testVarietyKeepsGenuineSpecialsAndSubtitles() async throws {
        let f = VarietyFixture()
        let files = [f.file("49", "喜欢你我也是.S03E49.第12期加更上.mp4"),
                     f.file("sub", "喜欢你我也是.S03E49.第12期加更上.zh.srt"),
                     f.file("sp", "喜欢你我也是.S00E03.花絮.mp4"), f.file("bonus", "喜欢你我也是.花絮02.mp4")]
        let plan = try await Scanner.scan(roots: [f.root], drive: f.drive(files), tmdbProvider: f.provider,
            preflightTmdb: false, persistResult: false)
        XCTAssertTrue(plan.actions.contains { $0.fileId == "sub" && $0.newName.contains("S03E49") && $0.op == "rename" })
        for id in ["sp", "bonus"] {
            XCTAssertTrue(plan.actions.contains { $0.fileId == id && $0.season == 0 && $0.kind == "file" })
        }
    }

    @MainActor
    func testEpisodeConflictRetentionSwitch() async throws {
        let f = VarietyFixture()
        let hash = String(repeating: "a", count: 32)
        for digest in [hash, String(repeating: "b", count: 32), nil] {
            let videos = ["A", "B"].map { id in
                CloudEntry(fileId: id, fileName: "喜欢你我也是.S03E42.第9期未播 \(id).mp4",
                    isDir: false, size: 1024, parentFileId: "season",
                    contentHash: id == "A" ? hash : digest, hashAlgorithm: "MD5")
            }
            let drive = f.drive(videos)
            let plan = try await Scanner.scan(roots: [f.root], drive: drive, tmdbProvider: f.provider,
                globalPolicies: DefaultPolicies(), persistResult: false)
            let group = try XCTUnwrap(plan.groups.first { $0.tmdbId == f.show.id })
            let one = try await EpisodeConflictReview.preview(plan: plan, group: group, drive: drive,
                names: [:], policies: DefaultPolicies(), onlySlot: 1, provider: f.provider)
            XCTAssertEqual(one.actions.filter { $0.groupId == group.id && $0.selected }.compactMap(\.fileId), ["A"])
            for automatic in [false, true] {
                var settings = DefaultPolicies()
                settings.autoMoveConfirmedDuplicates = automatic
                let preview = try await EpisodeConflictReview.preview(plan: plan, group: group, drive: drive,
                    names: [1: "甲", 2: "乙"], policies: settings, provider: f.provider)
                XCTAssertEqual(preview.actions.compactMap(\.duplicateEvidence).count, automatic && digest == hash ? 1 : 0)
                if let retained = preview.actions.compactMap(\.duplicateEvidence).first?.candidate.fileId {
                    let refreshed = PolicyResolver.applyOverrides(to: preview, global: settings)
                    XCTAssertFalse(refreshed.actions.contains { $0.fileId == retained && $0.kind == "file" && $0.enabled })
                }
                XCTAssertFalse(preview.groups.contains { $0.confirmRequired })
                XCTAssertFalse(preview.actions.contains { $0.op == "unmatched" })
            }
        }
    }

    @MainActor
    func testVarietyNameCollisionRetainsSourceAndDeselectsWorkOnRescan() async throws {
        let f = VarietyFixture()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let old = try await ScanPlanUpdater.scan(roots: [f.root], drive: f.drive(f.clips), store: store,
            tmdbProvider: f.provider, preflightTmdb: false)
        let extra = f.file("another", "喜欢你我也是.S03E42.第9期未播 另一份.mp4")
        let drive = f.drive(f.clips + [extra])
        let plan = try await ScanPlanUpdater.scan(roots: [f.root], drive: drive, store: store,
            tmdbProvider: f.provider, preflightTmdb: false)
        XCTAssertEqual(plan.id, old.id)
        XCTAssertEqual(store.pendingPlans.count, 1)
        XCTAssertEqual(Set(plan.actions.filter { $0.kind == "file" }.compactMap(\.fileId)), Set((f.clips + [extra]).map(\.fileId)))
        let pending = try XCTUnwrap(plan.actions.first { $0.op == "unmatched" && $0.episode == 42 })
        XCTAssertFalse(pending.enabled || pending.selected || PlanSelection.executable(pending))
        XCTAssertTrue(pending.blocked?.contains(pending.oldName) == true)
        XCTAssertFalse(plan.actions.contains { $0.fileId == pending.fileId && $0.op != "unmatched" })
        let rematched = try await Scanner.replanGroup(plan: plan, groupId: pending.groupId, info: f.show, drive: drive, tmdbProvider: f.provider)
        for result in [plan, rematched] {
            XCTAssertTrue(result.groups.contains { $0.confirmRequired && $0.confirmReasons.contains { $0.contains("命名冲突") } })
            XCTAssertTrue(PlanSelection.selectedIds(plan: result).isEmpty)
        }

        let conflictGroup = try XCTUnwrap(plan.groups.first { $0.id == pending.groupId })
        let resolved = try await EpisodeConflictReview.preview(plan: plan, group: conflictGroup, drive: drive,
            names: [:], policies: DefaultPolicies(), provider: f.provider)
        XCTAssertFalse(resolved.actions.contains { $0.op == "unmatched" && $0.episode == 42 })
        XCTAssertEqual(Set(resolved.actions.filter { $0.kind == "file" && $0.newName.contains(" - 版本") }.compactMap(\.fileId)).count, 2)

        // 目标在扫描前就存在时，另一部剧仍须能正常预览，冲突不能影响整批作品。
        let target = try XCTUnwrap(old.actions.first { $0.fileId == "42" && $0.op == "rename" }?.newName)
        let other = MatchInfo(kind: "tv", id: 777, title: "Other Show", year: "2020")
        let mixed = MockScrapeDrive(tree: [
            "0": [CloudEntry(fileId: "season", fileName: "Season 3", isDir: true, parentFileId: "0"),
                  CloudEntry(fileId: "other", fileName: other.title, isDir: true, parentFileId: "0")],
            "season": [extra, f.file("standard", target)],
            "other": [f.file("good", "Other Show.S01E02.mp4", parent: "other")]
        ])
        let provider = MockScannerTmdb(movies: [:], shows: [f.show.title: f.show, other.title: other], seasonCounts: [:])
        let separate = try await ScanPlanUpdater.scan(roots: [PlanRoot(folderId: "0", name: "根目录")], drive: mixed,
            store: PlanAndTaskStore(storageURL: dir.appendingPathComponent("mixed")), tmdbProvider: provider, preflightTmdb: false)
        XCTAssertTrue(separate.actions.contains { $0.fileId == "another" && $0.blocked != nil })
        XCTAssertTrue(separate.actions.contains { $0.fileId == "standard" && $0.op == "skip" })
        XCTAssertTrue(separate.actions.contains { $0.fileId == "good" && $0.selected && PlanSelection.executable($0) })
    }

    @MainActor
    func testVarietyCollisionInSeasonAndLooseLayoutKeepsBothSourceIDs() async throws {
        let f = VarietyFixture()
        for loose in [false, true] {
            let parent = loose ? "0" : "season"
            let clips = ["甲", "乙"].map { f.file($0, "喜欢你我也是.S03E42.第9期未播 \($0).mp4", parent: parent) }
            let season = CloudEntry(fileId: "season", fileName: "Season 3", isDir: true, parentFileId: "0")
            let drive = MockScrapeDrive(tree: loose ? ["0": clips] : ["0": [season], "season": clips])
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let plan = try await ScanPlanUpdater.scan(roots: [PlanRoot(folderId: "0", name: "根目录")], drive: drive,
                store: PlanAndTaskStore(storageURL: dir), tmdbProvider: f.provider, preflightTmdb: false)
            XCTAssertEqual(Set(plan.actions.filter { $0.kind == "file" }.compactMap(\.fileId)), Set(["甲", "乙"]))
            let pending = try XCTUnwrap(plan.actions.first { $0.op == "unmatched" && $0.blocked != nil })
            XCTAssertTrue(plan.groups.contains { $0.id == pending.groupId && $0.actionIds.contains(pending.id) && $0.confirmRequired })
        }
    }

    @MainActor
    func testVarietyRescanDoesNotRestoreLegacyAutomaticSpecialNumbers() async throws {
        let f = VarietyFixture()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let drive = f.drive(f.clips)
        var old = try await ScanPlanUpdater.scan(roots: [f.root], drive: drive, store: store,
            tmdbProvider: f.provider, preflightTmdb: false)
        let index = try XCTUnwrap(old.actions.firstIndex { $0.fileId == "49" && $0.op == "rename" })
        let a = old.actions[index]
        old.actions[index] = PlanAction(id: a.id, op: a.op, groupId: a.groupId, fileId: a.fileId, parentId: a.parentId,
            oldName: a.oldName, newName: "喜欢你我也是 - S00E05.mp4", destParentId: nil, destRef: nil,
            kind: "file", mediaKind: "tv", tmdbId: f.show.id, season: 0, episode: 5, artworkUrl: nil,
            selected: true, done: false, error: nil, note: "特别篇 → S00E05")
        store.savePlan(old)
        let plan = try await ScanPlanUpdater.scan(roots: [f.root], drive: drive, store: store,
            tmdbProvider: f.provider, preflightTmdb: false)
        XCTAssertTrue(plan.actions.contains { $0.fileId == "49" && $0.season == 3 && $0.episode == 49 })
    }

    @MainActor
    func testOrdinaryUnplannedVideoStillRejectsWholeScan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let season = CloudEntry(fileId: "season", fileName: "Season 01", isDir: true, parentFileId: "0")
        let video = CloudEntry(fileId: "episode", fileName: "Unknown.S01E01.mkv", isDir: false, parentFileId: "season")
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        let roots = [PlanRoot(folderId: "0", name: "根目录")]
        let drive = MockScrapeDrive(tree: ["0": [season], "season": [video]])
        let known = MatchInfo(kind: "tv", id: 777, title: "Unknown")
        let previous = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store,
            tmdbProvider: MockScannerTmdb(movies: [:], shows: ["Unknown": known], seasonCounts: [:]), preflightTmdb: false)
        do {
            _ = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
            XCTFail("普通目录不能绕过完整性保护")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("部分源视频未进入识别计划"))
            XCTAssertTrue(error.localizedDescription.contains("共 1 个"))
            XCTAssertTrue(error.localizedDescription.contains(video.fileName))
            XCTAssertEqual(store.pendingPlans.map(\.id), [previous.id])
            XCTAssertEqual(store.pendingPlans.first?.actions, previous.actions)
        }
    }

    private func videoAction(id: String, fileId: String, operation: String = "rename", groupId: String = "g1") -> PlanAction {
        PlanAction(id: id, op: operation, groupId: groupId, fileId: fileId, parentId: "f1",
            oldName: "Video.mkv", newName: "Video (2020).mkv", destParentId: nil, destRef: nil,
            kind: "file", mediaKind: "movie", tmdbId: 27205, season: nil, episode: nil, artworkUrl: nil,
            selected: true, done: false, error: nil, note: nil)
    }

    private func sharedDirectoryPlan() -> ScrapePlan {
        func mkdir(_ id: String, parentRef: String? = nil, selected: Bool) -> PlanAction {
            PlanAction(id: id, op: "mkdir", groupId: id == "category" ? "" : "g1", fileId: nil, parentId: "0",
                oldName: "", newName: id, destParentId: parentRef == nil ? "0" : nil, destRef: parentRef,
                kind: "folder", mediaKind: "movie", tmdbId: nil, season: nil, episode: nil, artworkUrl: nil,
                selected: selected, done: false, error: nil, note: nil)
        }
        var plan = makeSamplePlan()
        var historical = videoAction(id: "rename-A", fileId: "vid1"); historical.selected = false
        let move = PlanAction(id: "move-B", op: "move", groupId: "g1", fileId: "vid2", parentId: "f1",
            oldName: "B.mkv", newName: "B.mkv", destParentId: nil, destRef: "mkdir-B", kind: "file",
            mediaKind: "movie", tmdbId: 27205, season: nil, episode: nil, artworkUrl: nil,
            selected: true, done: false, error: nil, note: nil)
        plan.actions = [mkdir("category", selected: false), mkdir("mkdir-A", parentRef: "category", selected: false), historical,
                        mkdir("mkdir-B", parentRef: "category", selected: true), move]
        plan.submittedActionIds = ["category", "mkdir-A", "rename-A"]
        return plan
    }

    private actor ReadProbeDrive: CloudDrive {
        nonisolated let kind: ProviderKind = .p123
        nonisolated let accountId = "acct_1"
        var writes = 0
        func list(folderId: String) async throws -> [CloudEntry] { throw DriveError.network("读取失败") }
        func rename(fileId: String, newName: String) async throws -> String { writes += 1; return fileId }
        func mkdir(parentId: String, name: String) async throws -> String { writes += 1; return name }
        func move(fileId: String, destParentId: String) async throws -> String { writes += 1; return fileId }
        func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt { writes += 1; return .created(fileId: name) }
    }

    @MainActor
    func testReadFailureKeepsExistingPlanAndScanProxyRejectsWrites() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir); store.savePlan(makeSamplePlan())
        let before = store.plans.map(\.id)
        let drive = ReadProbeDrive()
        var progress: [ScanStageProgress] = []
        do {
            _ = try await ScanPlanUpdater.scan(roots: [PlanRoot(folderId: "0", name: "")], drive: drive, store: store,
                preflightTmdb: false, onStageProgress: { progress.append($0) })
            XCTFail("读取失败不能提交")
        } catch { XCTAssertEqual(store.plans.map(\.id), before) }
        XCTAssertEqual(progress.last?.stage, .reading)
        XCTAssertTrue(progress.allSatisfy { $0.completed == 0 && $0.total == nil })
        let proxy = ScanSnapshotDrive(drive)
        do { _ = try await proxy.rename(fileId: "x", newName: "y"); XCTFail("扫描代理不能写入") } catch { }
        let writes = await drive.writes; XCTAssertEqual(writes, 0)
    }

    @MainActor
    func testPolicyConflictLeavesBothPendingPlansUntouched() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let source = makeSamplePlan()
        for (id, value) in [("left", true), ("right", false)] {
            var policy = PolicyOverride(); policy.renameFiles = value
            var plan = ScrapePlan(id: id, accountId: "mock-scrape-acct", provider: "123", createdAt: Date(), roots: [PlanRoot(folderId: id, name: id, parentId: "root")], groups: source.groups, actions: source.actions, flags: [], taskPolicy: policy)
            plan.reviewDisposition = "pending"; store.savePlan(plan)
        }
        let children = ["left", "right"].map { CloudEntry(fileId: $0, fileName: $0, isDir: true, parentFileId: "root") }
        do {
            _ = try await ScanPlanUpdater.scan(roots: [PlanRoot(folderId: "root", name: "影视", parentId: "0")], drive: MockScrapeDrive(tree: ["root": children]), store: store, preflightTmdb: false)
            XCTFail("不同策略必须选择")
        } catch let conflict as ScanPolicyConflict {
            XCTAssertEqual(conflict.options.count, 3)
            XCTAssertEqual(conflict.options.first(where: { $0.id == "left" })?.snapshot.defaults.renameFiles, true)
            XCTAssertEqual(conflict.options.first(where: { $0.id == "right" })?.snapshot.defaults.renameFiles, false)
            XCTAssertEqual(Set(store.plans.map(\.id)), ["left", "right"])
        }
    }

    @MainActor
    func testOverlappingScansWithDifferentSnapshotsAndNoTaskOverridesAskForPolicy() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let source = makeSamplePlan()
        for (id, value) in [("left", true), ("right", false)] {
            var fields = NfoFieldSelection()
            fields.plot = value
            var plan = ScrapePlan(id: id, accountId: "mock-scrape-acct", provider: "123", createdAt: Date(),
                roots: [PlanRoot(folderId: id, name: id, parentId: "root")], groups: source.groups,
                actions: source.actions, flags: [])
            plan.policySnapshot = PlanPolicySnapshot(defaults: DefaultPolicies(), nfoFields: fields)
            plan.reviewDisposition = "pending"
            store.savePlan(plan)
        }
        let children = ["left", "right"].map { CloudEntry(fileId: $0, fileName: $0, isDir: true, parentFileId: "root") }
        do {
            _ = try await ScanPlanUpdater.scan(roots: [PlanRoot(folderId: "root", name: "影视", parentId: "0")],
                drive: MockScrapeDrive(tree: ["root": children]), store: store, preflightTmdb: false)
            XCTFail("不同计划快照必须要求选择")
        } catch let conflict as ScanPolicyConflict {
            XCTAssertEqual(Set(conflict.options.map(\.id)), ["left", "right", "defaults"])
            XCTAssertEqual(conflict.options.first(where: { $0.id == "right" })?.snapshot.nfoFields.plot, false)
            XCTAssertEqual(Set(store.plans.map(\.id)), ["left", "right"])
        }
    }

    private func sampleRun(total: Int, completed: Int, succeeded: Int) -> TaskRun {
        TaskRun(id: "history", planId: "plan_1", accountId: "acct_1", provider: "p123", sourceLabel: "测试",
            status: "done", total: total, completed: completed, succeeded: succeeded, failed: 0, message: "",
            startedAt: Date(), finishedAt: Date(), errors: [])
    }

    @MainActor
    func testSameShowVersionsShareOneSeasonBeforeMovingFiles() async throws {
        let show = MatchInfo(kind: "tv", id: 12345, title: "逐玉", year: "2026")
        let provider = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 40]])
        let roots = ["A", "B"].map { PlanRoot(folderId: $0, name: "逐玉 \($0) {tv-tmdb-12345}", parentId: "0") }
        for existing in [Set<String>(), ["A"], ["B"], ["A", "B"]] {
            var tree = [String: [CloudEntry]]()
            for source in ["A", "B"] {
                let parent = existing.contains(source) ? "season-\(source)" : source
                if parent != source { tree[source] = [archiveDir(parent, "Season 01", source)] }
                let stem = "逐玉.S01E01." + (source == "A" ? "1080p" : "2160p.HDR")
                tree[parent] = [".mkv", ".zh.srt", ".nfo"].map {
                    CloudEntry(fileId: source + $0, fileName: stem + $0, isDir: false, parentFileId: parent)
                }
            }
            let drive = MockScrapeDrive(tree: tree)
            var policy = DefaultPolicies()
            policy.episodeNfo = false; policy.episodeThumb = false
            let plan = try await Scanner.scan(roots: roots, drive: drive, tmdbProvider: provider,
                globalPolicies: policy, planAdaptiveArchive: false, persistResult: false)
            let group = try XCTUnwrap(plan.groups.first)
            XCTAssertEqual(plan.groups.count, 1)
            XCTAssertEqual(Set(group.actionIds), Set(plan.actions.map(\.id)))
            let creates = plan.actions.filter { $0.op == "mkdir" }
            XCTAssertEqual(creates.count, existing.contains("A") ? 0 : 1)
            XCTAssertTrue(creates.allSatisfy { $0.parentId == "A" && $0.newName == "Season 01" })
            let moves = plan.actions.filter { $0.op == "move" }
            XCTAssertEqual(moves.count, existing.contains("A") ? 3 : 6)
            XCTAssertEqual(Set(moves.compactMap(\.fileId)), Set(tree.values.flatMap { $0 }.filter {
                !$0.isDir && $0.parentFileId != "season-A"
            }.map(\.fileId)))
            for move in moves {
                XCTAssertEqual(move.destRef, creates.first?.id)
                XCTAssertEqual(move.destParentId, existing.contains("A") ? "season-A" : nil)
                XCTAssertTrue(move.selected && move.enabled && move.blocked == nil)
                XCTAssertNotEqual(move.kind, "folder")
            }
            XCTAssertEqual(plan.actions.filter { $0.op == "artwork" && $0.season == 1 }.count, 1)
            XCTAssertTrue(ConflictDetector.detect(in: plan.actions).isEmpty)
            XCTAssertFalse(plan.actions.contains { $0.selected && ["trash", "delete"].contains($0.op) })
            let selected = try ExecutionEngine.preparedExecution(plan: plan, actionIds: moves.map(\.id), appliedDirectoryIds: [])
            XCTAssertEqual(Set(selected.actionIds), Set((creates + moves).map(\.id)))
            let pending = try XCTUnwrap(moves.last)
            let retry = try ExecutionEngine.preparedExecution(plan: plan, actionIds: [pending.id],
                appliedDirectoryIds: Set(creates.map(\.id)))
            XCTAssertEqual(retry.actionIds, [pending.id])
        }
    }

    @MainActor
    func testSameShowVersionsKeepDistinctFilesWhenAnotherVersionConflicts() async throws {
        let show = MatchInfo(kind: "tv", id: 12345, title: "逐玉", year: "2026")
        let provider = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 40, 2: 1]])
        let roots = ["A", "B", "C"].map { PlanRoot(folderId: $0, name: "逐玉 \($0) {tv-tmdb-12345}", parentId: "0") }
        func pair(_ parent: String, _ edition: String) -> [CloudEntry] {
            [".mkv", ".zh.srt"].map {
                CloudEntry(fileId: parent + edition + $0, fileName: "逐玉.S01E01.\(edition)" + $0,
                           isDir: false, parentFileId: parent)
            }
        }
        for emptySeasonExists in [true, false] {
            var tree = ["A": [CloudEntry(fileId: "second", fileName: "逐玉.S02E01.mkv", isDir: false, parentFileId: "A")],
                        "B": pair("B", "1080p"), "C": [archiveDir("c1", "Season 01", "C")],
                        "c1": pair("c1", "1080p") + pair("c1", "2160p.HDR")]
            if emptySeasonExists { tree["A"]?.append(archiveDir("a1", "Season 01", "A")); tree["a1"] = [] }
            let plan = try await Scanner.scan(roots: roots, drive: MockScrapeDrive(tree: tree), tmdbProvider: provider,
                globalPolicies: DefaultPolicies(), planAdaptiveArchive: false, persistResult: false)
            let first = plan.actions.filter { $0.season == 1 }
            let mkdir = first.filter { $0.op == "mkdir" }
            XCTAssertEqual(mkdir.count, 1)
            XCTAssertEqual(mkdir.first?.parentId, "B")
            let moves = first.filter { $0.op == "move" }
            XCTAssertEqual(Set(moves.compactMap(\.fileId)), ["B1080p.mkv", "B1080p.zh.srt", "c12160p.HDR.mkv", "c12160p.HDR.zh.srt"])
            XCTAssertTrue(moves.allSatisfy { $0.destRef == mkdir.first?.id })
            XCTAssertEqual(first.filter { $0.op == "unmatched" }.compactMap(\.fileId), ["c11080p.mkv"])
            XCTAssertEqual(first.filter { $0.op == "artwork" && $0.episode == nil }.compactMap(\.parentId), ["B"])
        }
    }

    @MainActor
    func testSameShowVersionsProtectConflictsAndUnverifiedTargets() async throws {
        let show = MatchInfo(kind: "tv", id: 12345, title: "逐玉", year: "2026")
        let provider = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 40]])
        let roots = ["A", "B"].map { PlanRoot(folderId: $0, name: "逐玉 \($0) {tv-tmdb-12345}", parentId: "0") }
        let tree = Dictionary(uniqueKeysWithValues: roots.map { root in
            (root.folderId, [CloudEntry(fileId: root.folderId + ".mkv", fileName: "逐玉.S01E01.1080p.mkv",
                isDir: false, parentFileId: root.folderId)])
        })
        let raw = try await Scanner.scan(roots: roots, drive: MockScrapeDrive(tree: tree), tmdbProvider: provider,
            taskPolicy: PolicyOverride(mergeTvSeries: false), globalPolicies: DefaultPolicies(),
            planAdaptiveArchive: false, persistResult: false)
        XCTAssertEqual(raw.groups.count, 2)
        XCTAssertEqual(raw.actions.filter { $0.op == "mkdir" }.count, 2)
        func merge(_ plan: ScrapePlan) -> ScrapePlan {
            SeriesMerger.mergeIfEnabled(plan, enabled: true, appendTag: false)
        }
        let merged = merge(raw)
        XCTAssertEqual(merged.actions.filter { $0.op == "mkdir" }.count, 1)
        XCTAssertEqual(merged.actions.filter { $0.op == "move" }.compactMap(\.fileId), ["A.mkv"])
        XCTAssertTrue(merged.actions.contains { $0.fileId == "B.mkv" && $0.blocked != nil && !$0.selected })
        let index = try XCTUnwrap(raw.actions.firstIndex { $0.fileId == "B.mkv" && $0.op == "move" })
        var other = raw
        other.groups[1].tmdbId = 54321
        XCTAssertEqual(merge(other).actions, other.actions)
        other = raw
        other.actions[index].archiveTargetAccountId = "other-account"
        XCTAssertEqual(merge(other).actions, other.actions)
        other = raw
        other.actions[index].selected = false
        XCTAssertEqual(merge(other).actions, other.actions)
    }

    func testTvFolderRangePreservedOrHeldForManualStrategyReview() async throws {
        let show = MatchInfo(kind: "tv", id: 1396, title: "绝命毒师", year: "2008", posterPath: nil)
        let folder = CloudEntry(fileId: "show", fileName: "Breaking Bad", isDir: true, parentFileId: "0")
        let item = CloudEntry(fileId: "range", fileName: "Breaking.Bad.S01E01-E03.mkv", isDir: false, parentFileId: "show")
        let node = ScanTreeNode(entry: folder, items: [item], parent: nil, depth: 0)
        let drive = MockScrapeDrive(tree: ["show": [item]])
        let tmdb = MockScannerTmdb(movies: [:], shows: ["breaking": show], seasonCounts: [1396: [1: 7]])
        let hooks = ScannerTvAndBdmvHooks(
            planMovieFolder: { _, _, _, _, _, _, _, _, _, _ in 0 },
            planExtraMovie: { _, _, _, _, _, _, _, _ in },
            planArtwork: { _, _, _, _, _, _, _, _ in })
        for strategy in [EpisodeStrategy.original, .merge] {
            var actions: [PlanAction] = []
            var groups: [PlanGroup] = []
            var flags: [String] = []
            var taken: Set<String> = []
            _ = try await ScannerTvAndBdmv.planTvFolder(folder: folder, tree: [node], allVideos: [item], drive: drive, tmdb: tmdb,
                actions: &actions, groups: &groups, flags: &flags, rootTaken: &taken,
                forced: show, remembered: nil, doneId: nil, startIdx: 0, strategy: strategy, hooks: hooks)
            let action = try XCTUnwrap(actions.first(where: { $0.fileId == item.fileId }))
            if strategy == .original {
                XCTAssertTrue(action.newName.contains("S01E01-E03"))
            } else {
                XCTAssertEqual(action.op, "unmatched")
                XCTAssertFalse(action.selected)
                XCTAssertFalse(flags.isEmpty)
            }
        }
    }

    func testLoosePlannerPreservesEpisodeRange() async {
        let show = MatchInfo(kind: "tv", id: 1396, title: "绝命毒师", year: "2008", posterPath: nil)
        let item = CloudEntry(fileId: "range", fileName: "Show.S01E01-E03.mkv", isDir: false, parentFileId: "root")
        let tmdb = MockScannerTmdb(movies: [:], shows: ["show": show], seasonCounts: [:])
        var actions: [PlanAction] = []
        var groups: [PlanGroup] = []
        var flags: [String] = []
        var taken: Set<String> = [item.fileName.lowercased()]
        _ = await ScannerMovieLooseAndArtwork.planLooseFiles(
            dir: CloudEntry(fileId: "root", fileName: "电视剧", isDir: true), items: [item], tmdb: tmdb, fullScrape: false,
            actions: &actions, groups: &groups, flags: &flags, taken: &taken, forced: (item.fileId, show))
        XCTAssertTrue(actions.first(where: { $0.fileId == item.fileId })?.newName.contains("S01E01-E03") == true)
    }

    func testSeasonDirectoryPlannerPreservesEpisodeRangeAndSingleEpisode() {
        let items = [
            CloudEntry(fileId: "range", fileName: "Show.S01E01-E03.mkv", isDir: false, parentFileId: "season"),
            CloudEntry(fileId: "single", fileName: "Show.S01E04.mkv", isDir: false, parentFileId: "season")
        ]
        var actions: [PlanAction] = []
        var flags: [String] = []
        _ = ScannerMovieLooseAndArtwork.planDir(items: items,
            show: MatchInfo(kind: "tv", id: 1396, title: "绝命毒师", year: "2008", posterPath: nil),
            defaultSeason: 1, gid: "g", actions: &actions, flags: &flags)
        XCTAssertTrue(actions.first(where: { $0.fileId == "range" })?.newName.contains("S01E01-E03") == true)
        XCTAssertTrue(actions.first(where: { $0.fileId == "single" })?.newName.contains("S01E04") == true)
        XCTAssertTrue(flags.isEmpty)
    }

    func testScannerCreatesEnabledEpisodeAssetsFromPolicyWithoutManualConfiguration() async throws {
        let video = CloudEntry(fileId: "episode", fileName: "Show.S01E01.mkv", isDir: false, size: 100, parentFileId: "show")
        let provider = MockScannerTmdb(movies: [:], shows: ["show": MatchInfo(kind: "tv", id: 777, title: "Show")], seasonCounts: [777: [1: 10]])
        for enabled in [true, false] {
            var policies = DefaultPolicies(); policies.episodeNfo = enabled; policies.episodeThumb = enabled
            let plan = try await Scanner.scan(roots: [PlanRoot(folderId: "show", name: "Show", parentId: "0")],
                drive: MockScrapeDrive(tree: ["show": [video]]), tmdbProvider: provider, globalPolicies: policies, persistResult: false)
            let assets = plan.actions.filter { $0.kind == "episode_nfo" || ($0.kind == "image" && $0.episode != nil) }
            XCTAssertEqual(assets.count, enabled ? 2 : 0)
            XCTAssertTrue(assets.allSatisfy { $0.enabled && $0.selected && $0.episode == 1 && $0.tmdbId == 777 })
            if enabled {
                let file = try XCTUnwrap(plan.actions.first { $0.kind == "file" && $0.fileId == video.fileId && $0.op != "move" })
                let stem = MediaParser.splitNameExt(file.newName).0
                XCTAssertEqual(Set(assets.map(\.newName)), [stem + ".nfo", stem + "-thumb.jpg"])
                XCTAssertTrue(assets.allSatisfy { $0.destRef != nil || $0.destParentId != nil })
            }
        }
    }

    func testStandardEpisodeNamesAndExistingNfoDoNotCreateNamingConflicts() async throws {
        let title = "方圆八百米"
        let show = MatchInfo(kind: "tv", id: 278868, title: title, year: "2026")
        let provider = MockScannerTmdb(movies: [:], shows: [title: show], seasonCounts: [278868: [1: 20]])
        let season = CloudEntry(fileId: "season", fileName: "Season 01", isDir: true, parentFileId: "show")
        let roots = [PlanRoot(folderId: "show", name: title, parentId: "0")]
        var policies = DefaultPolicies()
        policies.episodeNfo = true
        let files: [CloudEntry] = (1...20).flatMap { episode in
            let stem = StandardNaming.episodeFileBase(title: title, season: 1, episode: episode,
                tmdbId: show.id, fileStem: "2160p 60fps HDR DDP2.0", options: policies.tvNaming.fileOptions())
            return [
                CloudEntry(fileId: "episode-\(episode)", fileName: stem + ".mkv", isDir: false, size: 100, parentFileId: "season"),
                CloudEntry(fileId: "nfo-\(episode)", fileName: stem + ".nfo", isDir: false, size: 10, parentFileId: "season")
            ]
        }
        let drive = MockScrapeDrive(tree: ["show": [season], "season": files])

        for fullScrape in [false, true] {
            policies.fullScrape = fullScrape
            let plan = try await Scanner.scan(roots: roots, drive: drive, tmdbProvider: provider,
                globalPolicies: policies, persistResult: false)
            XCTAssertEqual(plan.actions.filter { $0.op == "skip" && $0.kind == "file" }.count, 20)
            let existingNfo = plan.actions.filter { $0.op == "skip" && $0.kind == "companion" }
            let nfoActions = plan.actions.filter { $0.kind == "episode_nfo" && $0.selected }
            XCTAssertEqual(existingNfo.count, 20)
            XCTAssertEqual(nfoActions.count, 20)
            XCTAssertEqual(Set(existingNfo.map(\.newName)), Set(nfoActions.map(\.newName)))
            XCTAssertTrue(nfoActions.allSatisfy { $0.replaceExisting == fullScrape })
            XCTAssertEqual(ConflictDetector.detect(in: plan.actions).count, 0)
            XCTAssertFalse(plan.flags.contains { $0.hasPrefix("⚠️ 命名冲突：") })
        }
    }

    func testManualReplanCreatesEpisodeAssetsWithoutChangingUnrelatedGroup() async throws {
        let video = CloudEntry(fileId: "episode", fileName: "Show.S01E01.mkv", isDir: false, size: 100, parentFileId: "show")
        let show = MatchInfo(kind: "tv", id: 777, title: "Show")
        let provider = MockScannerTmdb(movies: [:], shows: ["show": show], seasonCounts: [777: [1: 10]])
        let drive = MockScrapeDrive(tree: ["show": [video]])
        var off = DefaultPolicies(); off.episodeNfo = false; off.episodeThumb = false
        off.renameFiles = false
        var plan = try await Scanner.scan(roots: [PlanRoot(folderId: "show", name: "Show", parentId: "0")],
            drive: drive, tmdbProvider: provider, globalPolicies: off, persistResult: false)
        let group = try XCTUnwrap(plan.groups.first { $0.kind == "tv" })
        plan.taskPolicy = PolicyOverride(episodeNfo: true, downloadEpisodeThumb: true)
        let other = PlanGroup(id: "unrelated", kind: "tv", tmdbId: 888, title: "Other", year: "", posterPath: nil,
            folderId: "other", folderName: "Other", folderNewName: nil, rating: nil, confidence: "高", note: nil, warn: nil, actionIds: ["other-file"])
        let otherAction = PlanAction(id: "other-file", op: "skip", groupId: other.id, fileId: "other-episode", parentId: "other",
            oldName: "Other.S01E01.mkv", newName: "Other.S01E01.mkv", destParentId: nil, destRef: nil, kind: "file", mediaKind: "tv",
            tmdbId: 888, season: 1, episode: 1, artworkUrl: nil, selected: false, done: false, error: nil, note: nil)
        plan.groups.append(other); plan.actions.append(otherAction)
        let updated = try await Scanner.replanGroup(plan: plan, groupId: group.id, info: show, drive: drive, tmdbProvider: provider)
        XCTAssertEqual(updated.actions.filter { $0.groupId == group.id && ($0.kind == "episode_nfo" || ($0.kind == "image" && $0.episode != nil)) }.count, 2)
        let renames = updated.actions.filter { $0.groupId == group.id && $0.op == "rename" && $0.kind == "file" }
        XCTAssertFalse(renames.isEmpty)
        XCTAssertTrue(renames.allSatisfy { !$0.enabled && !$0.selected })
        XCTAssertEqual(updated.actions.filter { $0.groupId == other.id }, [otherAction])
    }

    private struct GuangyaArchiveFixture {
        let source = PlanRoot(folderId: "series", name: "测试电影系列", parentId: "")
        let films = zip(["甲片", "乙片", "丙片"], [535167, 842675, 1381967]).map {
            MatchInfo(kind: "movie", id: $0.1, title: $0.0, year: "2020", collectionId: 77880, collectionName: "测试电影")
        }
        let account = "archive-test-account"

        var policies: DefaultPolicies {
            var policy = DefaultPolicies()
            policy.adaptiveDirectory = true
            policy.adaptiveTargetDirId = "archive"
            policy.adaptiveTargetDirPath = "/测试用归档目录"
            policy.adaptiveTargetAccountId = account
            return policy
        }
        var names: [String] {
            films.map { StandardNaming.folderName(title: $0.title, year: $0.year, tmdbId: $0.id, prefs: policies.movieNaming) }
        }
        func dir(_ id: String, _ name: String, _ parent: String) -> CloudEntry {
            .init(fileId: id, fileName: name, isDir: true, parentFileId: parent)
        }
        func tree(flat: Bool = false, categoryExists: Bool = true) -> [String: [CloudEntry]] {
            var tree: [String: [CloudEntry]] = [
                "": [dir("series", source.name, ""), dir("archive", "测试用归档目录", "")],
                "series": flat ? [] : [dir("other", "不相关的目录", "series")],
                "archive": categoryExists ? [dir("movies", "电影", "archive")] : [], "movies": []
            ]
            for index in films.indices {
                let folder = "m\(index)", parent = flat ? "series" : folder
                tree[parent, default: []].append(.init(fileId: "v\(index)", fileName: "\(films[index].title).2020.2160p.mkv",
                                                        isDir: false, parentFileId: parent))
                if !flat { tree["series"]?.append(dir(folder, names[index], "series")) }
            }
            return tree
        }
        func drive(_ tree: [String: [CloudEntry]], accountId: String? = nil,
                   kind: ProviderKind = .guangya, binding: String = "fixture-endpoint") -> MockScrapeDrive {
            let parents = Dictionary(tree.flatMap { parent, children in children.map { ($0.fileId, parent) } },
                                     uniquingKeysWith: { first, _ in first })
            return MockScrapeDrive(tree: tree, accountId: accountId ?? account, parents: parents, kind: kind, binding: binding)
        }
        func scan(flat: Bool = false, categoryExists: Bool = true, merge: Bool = true, archive: Bool = true) async throws -> ScrapePlan {
            var defaults = policies
            defaults.mergeMovieSeries = merge
            let snapshot = ScanSnapshotDrive(drive(tree(flat: flat, categoryExists: categoryExists)))
            try await snapshot.read(roots: [source])
            let tmdb = MockScannerTmdb(movies: Dictionary(uniqueKeysWithValues: films.map { ($0.title, $0) }),
                                       shows: [:], seasonCounts: [:], resolveMovieCollections: true)
            return try await Scanner.scan(roots: [source], drive: snapshot, tmdbProvider: tmdb, globalPolicies: defaults,
                planAdaptiveArchive: archive, preflightTmdb: false, persistResult: false)
        }
    }

    @MainActor
    func testEpisodeConflictArchiveAndVersionNamesSurviveReloadAndRescan() async throws {
        let fixture = GuangyaArchiveFixture()
        let account = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(account)
        let settings = AppSettings.shared
        let previous = settings.policies
        defer {
            settings.setArchiveTarget(nil, for: account)
            settings.policies = previous
            try? FileManager.default.removeItem(at: dir)
        }
        settings.policies = DefaultPolicies()
        settings.setArchiveTarget(.init(folderId: "archive", displayPath: "/测试用归档目录"), for: account)
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let root = PlanRoot(folderId: "show", name: "人=鱼 (2026)[4K][60fps] {tv tmdb-273119}", parentId: "test")
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 22]])
        var tree = fixture.tree()
        tree["test"] = [fixture.dir("show", root.name, "test")]
        tree["show"] = [fixture.dir("normal", "Season 1 普码", "show"), fixture.dir("high", "Season 1 SDR 60fps 高码", "show")]
        for (parent, count) in [("show", 19), ("normal", 22), ("high", 22)] {
            for i in 1...count {
                let name = String(format: "S01E%02d.2160p.60fps.WEB-DL.FLAC.10bits.H.265.mp4", i)
                let id = "\(parent)-\(i)"
                tree[parent, default: []].append(.init(fileId: id, fileName: name, isDir: false, size: 100, parentFileId: parent, etag: id))
            }
        }
        let drive = fixture.drive(tree, accountId: account)
        let store = PlanAndTaskStore(storageURL: dir)
        _ = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: tmdb, preflightTmdb: false)
        let original = try XCTUnwrap(store.pendingPlans.first)
        let group = try XCTUnwrap(original.groups.first)
        XCTAssertTrue(group.confirmRequired)
        XCTAssertTrue(PlanSelection.selectedIds(plan: original).isEmpty)
        let batch = EpisodeConflictReview.Batch(original.actions)
        XCTAssertFalse(batch.rows.isEmpty)
        let names = Dictionary(uniqueKeysWithValues: batch.slots.map { ($0, "片源-\($0)") })
        let labels = try batch.labels(names)
        let resolved = try await EpisodeConflictReview.preview(plan: original, group: group, drive: drive,
            names: names, policies: settings.policies(for: account), provider: tmdb)
        try store.saveEdits([(original, resolved)])
        let reopened = PlanAndTaskStore(storageURL: dir)
        let saved = try XCTUnwrap(reopened.pendingPlans.first)
        let rescanned = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: reopened,
            tmdbProvider: tmdb, preflightTmdb: false)
        for result in [resolved, saved, rescanned] {
            let work = try XCTUnwrap(result.groups.first)
            XCTAssertFalse(work.confirmRequired)
            XCTAssertEqual(work.episodeResolution?.labels, labels)
            let files = PreviewVersions.videoActions(result.actions)
            XCTAssertEqual(files.count, 63)
            XCTAssertFalse(files.contains { $0.op == "unmatched" })
            XCTAssertFalse(result.flags.contains { $0.hasPrefix("命名冲突：") })
            XCTAssertTrue(files.allSatisfy { file in
                guard let label = labels[file.fileId ?? ""] else { return true }
                return file.selected && MediaParser.splitNameExt(file.newName).stem.hasSuffix(" - " + label)
            })
            XCTAssertTrue(ConflictDetector.detect(in: result.actions).isEmpty)
            let paths = LibraryDestination.verifiedPreviewDestinations(for: work, actions: result.actions, accountId: account)
            XCTAssertEqual(paths.filter(\.selected).map(\.path), ["/测试用归档目录/剧集/人鱼 (2026) {tmdb-273119}"])
            let move = try XCTUnwrap(result.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
            XCTAssertEqual(move.fileId, "show")
            let steps = Set(ExecutionEngine.executableActionIds(plan: result))
            XCTAssertTrue(steps.contains(move.id))
            XCTAssertTrue(steps.contains(try XCTUnwrap(move.destRef)))
            _ = try ExecutionEngine.preparedExecution(plan: result, actionIds: Array(steps), appliedDirectoryIds: [])
        }
        let edit = try XCTUnwrap(reopened.pendingPlans.first)
        let move = try XCTUnwrap(edit.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        try reopened.saveEdits([(edit, PlanSelection.set(plan: edit, ids: [move.id], on: false))])
        let unchecked = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: reopened,
            tmdbProvider: tmdb, preflightTmdb: false)
        XCTAssertEqual(unchecked.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }?.selected, false)
        let item = try XCTUnwrap(tree["high"]?.first)
        tree["high"]?[0] = .init(fileId: item.fileId, fileName: item.fileName, isDir: false, size: 101,
                                 parentFileId: "high", etag: "changed")
        let changed = try await ScanPlanUpdater.scan(roots: [root], drive: fixture.drive(tree, accountId: account),
            store: reopened, tmdbProvider: tmdb, preflightTmdb: false)
        XCTAssertTrue(changed.groups.first?.confirmRequired == true)
        XCTAssertTrue(ExecutionEngine.executableActionIds(plan: changed).isEmpty)
    }

    @MainActor
    func testSingleSourceResolutionDoesNotExpandOnRescan() async throws {
        let f = VarietyFixture()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let videos = ["甲", "乙"].map { f.file($0, "喜欢你我也是.S03E42.第9期未播 \($0).mp4") }
        let drive = f.drive(videos)
        let settings = AppSettings.shared
        let oldTarget = settings.archiveTargets[drive.accountId]
        defer {
            settings.setArchiveTarget(oldTarget, for: drive.accountId)
            try? FileManager.default.removeItem(at: dir)
        }
        settings.setArchiveTarget(.init(folderId: "archive", displayPath: "/媒体库"), for: drive.accountId)
        let store = PlanAndTaskStore(storageURL: dir)
        _ = try await ScanPlanUpdater.scan(roots: [f.root], drive: drive, store: store, tmdbProvider: f.provider, preflightTmdb: false)
        let original = try XCTUnwrap(store.pendingPlans.first)
        let group = try XCTUnwrap(original.groups.first { $0.kind == "tv" })
        let one = try await EpisodeConflictReview.preview(plan: original, group: group, drive: drive,
            names: [1: "普码", 2: "高码"], policies: settings.policies(for: drive.accountId), onlySlot: 1, provider: f.provider)
        try store.saveEdits([(original, one)])
        let again = try await ScanPlanUpdater.scan(roots: [f.root], drive: drive, store: store, tmdbProvider: f.provider, preflightTmdb: false)
        for result in [one, again] {
            let work = try XCTUnwrap(result.groups.first { $0.kind == "tv" })
            XCTAssertEqual(work.episodeResolution?.onlyLabel, "普码")
            XCTAssertEqual(work.archiveScanStatus, .skipped("仅重命名「普码」，不移动整个作品目录"))
            XCTAssertFalse(work.confirmRequired)
            let selected = result.actions.filter { $0.selected && PlanSelection.executable($0) }
            XCTAssertEqual(selected.map(\.op), ["rename"])
            XCTAssertTrue(selected.first?.newName.hasSuffix(" - 普码.mp4") == true)
            XCTAssertFalse(result.actions.contains { $0.groupId == work.id && $0.op == "move" && $0.enabled })
        }
        let added = f.drive(videos + [f.file("丙", "喜欢你我也是.S03E42.第9期未播 丙.mp4")])
        let changed = try await ScanPlanUpdater.scan(roots: [f.root], drive: added, store: store, tmdbProvider: f.provider, preflightTmdb: false)
        XCTAssertTrue(changed.groups.contains { $0.confirmRequired })
        XCTAssertTrue(ExecutionEngine.executableActionIds(plan: changed).isEmpty)
    }

    @MainActor
    func testSeasonIdentityDrivesEpisodePlanAndYearGate() async throws {
        let hit = MatchInfo(kind: "tv", id: 139797, title: "猎罪图鉴", year: "2022")
        let choices = [ManualSeason(number: 1, year: 2022, count: 20),
                       ManualSeason(number: 2, year: 2024, count: 28, name: "追影篇")]
        let provider = MockScannerTmdb(movies: [:], shows: [hit.title: hit], seasonCounts: [:], seasonRows: choices)
        for (folder, file) in [("猎罪图鉴 2 (2024)", "第01集"), ("猎罪图鉴二", "猎罪图鉴.E01.2024"),
                               ("猎罪图鉴 第二季", "猎罪图鉴.E01.2022"), ("猎罪图鉴 第二部", "E01"),
                               ("猎罪图鉴.S02", "E01"), ("猎罪图鉴.S2", "E01"),
                               ("猎罪图鉴·追影篇", "E01"), ("猎罪图鉴", "猎罪图鉴.2024.E01"),
                               ("猎罪图鉴", "猎罪图鉴第二部.第01集"), ("猎罪图鉴", "追影篇.第01集")] {
            let drive = MockScrapeDrive(tree: ["f": [CloudEntry(fileId: "v", fileName: file + ".mkv", isDir: false, parentFileId: "f")]],
                                        accountId: UUID().uuidString)
            let plan = try await Scanner.scan(roots: [PlanRoot(folderId: "f", name: folder, parentId: "parent")],
                drive: drive, tmdbProvider: provider, globalPolicies: DefaultPolicies(), persistResult: false)
            let group = try XCTUnwrap(plan.groups.first, folder)
            XCTAssertEqual(group.year, "2022", folder)
            XCTAssertEqual(group.matchedSeason?.number, 2, folder + file)
            XCTAssertFalse(group.confirmRequired, "\(folder) \(group.confirmReasons)")
            let video = try XCTUnwrap(plan.actions.first { $0.op == "rename" && $0.kind == "file" }, folder)
            XCTAssertTrue(video.newName.contains("S02E01"), video.newName)
            XCTAssertEqual(video.tmdbId, hit.id)
            XCTAssertEqual(video.metadataSeason ?? video.season, 2)
        }
    }

    @MainActor
    func testSeasonDirectoryRequiresParentAndSeasonMetadata() async throws {
        let hit = MatchInfo(kind: "tv", id: 101, title: "测试剧", year: "2022")
        let provider = MockScannerTmdb(movies: [:], shows: [hit.title: hit], seasonCounts: [:],
            seasonRows: [.init(number: 2, year: 2024, count: 12, name: "追影篇")])
        for label in ["追影篇", "二", "2", "第二部", "无关目录"] {
            let drive = MockScrapeDrive(tree: ["f": [CloudEntry(fileId: "v", fileName: "第01集.mkv", isDir: false, parentFileId: "f")]],
                                        accountId: UUID().uuidString)
            let root = PlanRoot(folderId: "f", name: "/测试剧/" + label, parentId: "p")
            let plan = try await Scanner.scan(roots: [root], drive: drive, tmdbProvider: provider,
                globalPolicies: DefaultPolicies(), persistResult: false)
            let group = try XCTUnwrap(plan.groups.first, label)
            if label == "无关目录" {
                XCTAssertEqual(group.kind, "unmatched")
                XCTAssertFalse(plan.actions.contains { $0.selected })
            } else {
                XCTAssertEqual(group.matchedSeason?.number, 2, label)
                XCTAssertEqual(group.standaloneSeason, 2, label)
                XCTAssertTrue(plan.actions.contains { $0.selected && $0.newName.contains("S02E01") }, label)
            }
        }
    }

    @MainActor
    func testNamedChapterMapsLocalSeasonOneOnlyWithVerifiedMetadata() async throws {
        let folder = "【高清剧集网发布 www.TTHDTT.com】奔跑吧·天路篇[全8集][国语配音+中文字幕].Keep.Running.Tian.Lu.Pian.S01.2025.2160p.WEB-DL.H265.AAC-ColorTV"
        let files = (1...8).map { ep in
            CloudEntry(fileId: "v\(ep)", fileName: "奔跑吧·天路篇.Keep.Running.Tian.Lu.Pian.S01E0\(ep).2025.2160p.WEB-DL.H265.AAC-ColorTV.mp4",
                       isDir: false, parentFileId: "f")
        }
        let show = MatchInfo(kind: "tv", id: 239870, title: "奔跑吧·特别篇", year: "2020", genreIds: [10764])
        let hint = InstallmentHint(MediaParser.parse(folder))
        let source = ManualMatchFacts(folder: folder, files: files.map(\.fileName), sourceKind: "tv")
        let search: (String) async -> [MatchInfo] = { $0 == show.title ? [show] : [] }
        let first = ManualSeason(number: 1, year: 2020, count: 8, name: "黄河篇")
        for name in ["天路篇", "奔跑吧·天路篇", "第 6 季"] {
            let season = ManualSeason(number: 6, year: 2025, count: 8, name: name)
            var provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:], seasonRows: [first, season])
            let candidate = await hint.verifiedShow(provider: provider, search: search)
            provider.shows = ["天路篇": try XCTUnwrap(candidate, name)]
            let drive = MockScrapeDrive(tree: ["f": files], accountId: UUID().uuidString)
            let plan = try await Scanner.scan(roots: [PlanRoot(folderId: "f", name: folder, parentId: "p")],
                drive: drive, tmdbProvider: provider, globalPolicies: DefaultPolicies(), persistResult: false)
            let group = try XCTUnwrap(plan.groups.first)
            XCTAssertFalse(group.confirmRequired, group.confirmReasons.joined())
            XCTAssertEqual(group.matchedSeason?.number, 6, name)
            XCTAssertEqual(source.preferredSeason(in: provider.seasonRows, suggested: 1, show: show), 6)
            let renames = plan.actions.filter { $0.selected && $0.kind == "file" && $0.op == "rename" }
            XCTAssertEqual(Set(renames.compactMap(\.episode)), Set(1...8))
            XCTAssertTrue(renames.allSatisfy { ($0.metadataSeason ?? $0.season) == 6 && $0.newName.contains("S06E") })
        }
        let unnamed = ManualSeason(number: 6, year: 2025, count: 8)
        for rows in [[first], [unnamed, .init(number: 7, year: 2025, count: 8)],
                     [.init(number: 6, year: 2025, count: 8, name: "其他篇")], [.init(number: 6, year: 2025, count: 7)]] {
            let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:], seasonRows: rows)
            let rejected = await hint.verifiedShow(provider: provider, search: search)
            XCTAssertNil(rejected)
        }
    }

    @MainActor
    func testBilingualUnderTheSkinNeverAutoSelectsAnEnglishNamesake() async throws {
        let folder = "【高清剧集网发布 www.BPHDTV.com】猎罪图鉴[60帧率版本][全20集][国语配音+中文字幕].Under.the.Skin.S01.2022.2160p.WEB-DL.H265.60fps.DDP5.1-ColorTV"
        let namesake = MatchInfo(kind: "tv", id: 888, title: "另一部剧", year: "2022", originalTitle: "Under the Skin")
        let right = MatchInfo(kind: "tv", id: 139797, title: "猎罪图鉴", year: "2022")
        let rows = [ManualSeason(number: 1, year: 2022, count: 20), ManualSeason(number: 2, year: 2024, count: 28)]
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:], seasonRows: rows)
        for raw in [folder, "猎罪图鉴.Under.The.Skin.S01E01.2022.mkv",
                    "猎罪图鉴Under.The.Skin.S01E01.2022.mkv", "Under.The.Skin.猎罪图鉴.S01E01.2022.mkv",
                    "猎罪图鉴2.Under.The.Skin.S02.2024.2160p.WEB-DL"] {
            let hint = InstallmentHint(MediaParser.parse(raw))
            XCTAssertEqual(hint.showQueries.map { $0.lowercased() }, ["猎罪图鉴", "under the skin"], raw)
            var searches: [String] = []
            let hit = await hint.verifiedShow(provider: provider) { query in
                searches.append(query)
                return query == "猎罪图鉴" ? [namesake, right] : [namesake]
            }
            XCTAssertEqual(hit?.id, right.id, raw)
            XCTAssertEqual(searches, ["猎罪图鉴"])
            let rejected = await hint.verifiedShow(provider: provider) { _ in [namesake] }
            XCTAssertNil(rejected, raw)
        }
        let first = InstallmentHint(MediaParser.parse(folder))
        let sample = MediaParser.parse("猎罪图鉴.Under.The.Skin.S01E01.2022.mkv")
        XCTAssertEqual(InstallmentHint.bilingualSource([MediaParser.parse("Under.The.Skin"), sample])?.index, 1)
        XCTAssertEqual(InstallmentHint.bilingualSource([MediaParser.parse("猎罪图鉴.Under.The.Skin"), sample])?.index, 1)
        XCTAssertNil(InstallmentHint.bilingualSource([MediaParser.parse("猎罪图鉴 {tv-tmdb-139797}"), sample]))
        let second = InstallmentHint(MediaParser.parse("猎罪图鉴2.Under.The.Skin.2024.2160p"))
        XCTAssertEqual(second.season(in: rows, show: right), 2)
        var translated = provider
        translated.translations = ["zh": "猎罪图鉴", "en": "Under the Skin"]
        let english = MatchInfo(kind: "tv", id: 139797, title: "Under the Skin", year: "2022")
        let alias = await first.verifiedShow(provider: translated) { $0 == "猎罪图鉴" ? [] : [english] }
        XCTAssertEqual(alias?.id, right.id)
        let noSeason = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:], seasonRows: [rows[1]])
        let missing = await first.verifiedShow(provider: noSeason) { _ in [right] }
        XCTAssertNil(missing)
        let otherYear = InstallmentHint(MediaParser.parse("猎罪图鉴.Under.The.Skin.S01E01.2025.mkv"))
        let conflict = await otherYear.verifiedShow(provider: provider) { _ in [right] }
        XCTAssertNil(conflict)
        let duplicateTitle = MatchInfo(kind: "tv", id: 777, title: "猎罪图鉴", year: "2022")
        let ambiguous = await first.verifiedShow(provider: provider) { _ in [duplicateTitle, right] }
        XCTAssertNil(ambiguous)
    }

    @MainActor
    func testBilingualSeasonAliasUsesOfficialTranslationAndShowYear() async throws {
        let folder = "【高清剧集网发布 www.PTHDTV.com】伍六七之记忆碎片[全10集][国语配音+中文字幕].Scissor.Seven.S05.2018.2160p.WEB-DL.H265.EDR.AAC-ColorTV"
        let hit = MatchInfo(kind: "tv", id: 79141, title: "刺客伍六七", year: "2018")
        let hint = InstallmentHint(MediaParser.parse(folder))
        XCTAssertEqual(hint.number, 5)
        XCTAssertTrue(hint.showQueries.contains("Scissor Seven"))
        let rows = [ManualSeason(number: 1, year: 2018, count: 14), ManualSeason(number: 5, year: 2024, count: 10, name: "伍六七之记忆碎片")]
        var provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:], seasonRows: rows)
        let search: (String) async -> [MatchInfo] = { $0 == "Scissor Seven" ? [hit] : [] }
        let unrelated = await hint.verifiedShow(provider: provider, search: search)
        XCTAssertNil(unrelated)
        provider.translations = ["en": "Scissor Seven"]
        let candidate = await hint.verifiedShow(provider: provider, search: search)
        provider.shows = ["Scissor.Seven": try XCTUnwrap(candidate)]
        let files = (1...10).map { ep in
            CloudEntry(fileId: "v\(ep)", fileName: String(format: "伍六七之记忆碎片.Scissor.Seven.S05E%02d.2018.2160p.WEB-DL.H265.EDR.AAC-ColorTV.mkv", ep),
                       isDir: false, parentFileId: "f")
        }
        let drive = MockScrapeDrive(tree: ["f": files], accountId: UUID().uuidString)
        let plan = try await Scanner.scan(roots: [PlanRoot(folderId: "f", name: folder, parentId: "parent")],
            drive: drive, tmdbProvider: provider, globalPolicies: DefaultPolicies(), persistResult: false)
        let group = try XCTUnwrap(plan.groups.first)
        XCTAssertFalse(group.confirmRequired)
        XCTAssertEqual(group.matchedSeason?.number, 5)
        XCTAssertEqual(plan.actions.filter { $0.op == "rename" && $0.kind == "file" && $0.newName.contains("S05E") }.count, 10)
    }

    @MainActor
    func testNumberedFilesNeedConfirmedSeasonAndEpisodeCount() async throws {
        let hit = MatchInfo(kind: "tv", id: 101, title: "测试剧", year: "2020")
        let files = ["01", "02", "03"].map { CloudEntry(fileId: $0, fileName: $0 + ".mkv", isDir: false, parentFileId: "f") }
        for count in [3, 8] {
            let provider = MockScannerTmdb(movies: [:], shows: [hit.title: hit], seasonCounts: [:],
                seasonRows: [.init(number: 2, year: 2024, count: count)])
            let drive = MockScrapeDrive(tree: ["f": files], accountId: UUID().uuidString)
            let plan = try await Scanner.scan(roots: [PlanRoot(folderId: "f", name: "测试剧 第二季 (2024)", parentId: "p")],
                drive: drive, tmdbProvider: provider, globalPolicies: DefaultPolicies(), persistResult: false)
            let selected = plan.actions.filter { $0.op == "rename" && $0.selected && $0.kind == "file" }
            XCTAssertEqual(selected.count, count == 3 ? 3 : 0)
            XCTAssertTrue(selected.allSatisfy { $0.season == 2 })
        }
    }

    func testSeasonYearMustBelongToMatchedSeason() {
        let hit = MatchInfo(kind: "tv", id: 123, title: "测试剧", year: "2018")
        let rows = [ManualSeason(number: 1, year: 2018, count: 12), ManualSeason(number: 2, year: 2024, count: 12),
                    ManualSeason(number: 3, year: 2024, count: 8)]
        let index = ScanSeasonIndex(show: hit, seasons: rows)
        XCTAssertNil(index.resolve(MediaParser.parse("测试剧.2024.E01")))
        XCTAssertEqual(index.resolve(MediaParser.parse("测试剧.S03E02.2024"), folder: 2), 3)
        XCTAssertNil(InstallmentHint(MediaParser.parse("2046.2004")).number)
        XCTAssertNil(InstallmentHint(MediaParser.parse("三体.2023")).number)
        XCTAssertNil(InstallmentHint(MediaParser.parse("刺客伍六七.2018")).number)
        XCTAssertNil(InstallmentHint(MediaParser.parse("一九四二")).number)
        XCTAssertEqual(InstallmentHint(MediaParser.parse("刺客伍六七.S05E01")).base, "刺客伍六七")
        var group = PlanGroup(id: "g", kind: "tv", tmdbId: 123, title: hit.title, year: hit.year, posterPath: nil,
            folderId: "f", folderName: "测试剧 S02 2021", folderNewName: nil, rating: nil, confidence: nil, note: nil, warn: nil, actionIds: [])
        index.attach(to: &group, numbers: [2])
        XCTAssertTrue(ManualConfirmation.evaluateGroup(group, actions: []).first?.contains("第 2 季年份（2024）") == true)
        group.folderName = "测试剧 S02 2024 {tmdb-456}"
        XCTAssertTrue(ManualConfirmation.evaluateGroup(group, actions: []).first?.contains("456") == true)
        index.attach(to: &group, numbers: [4])
        XCTAssertTrue(group.confirmRequired)
    }

    func testSeriesMovieUsesOnlyVerifiedMemberAndReleaseYear() async {
        let one = MatchInfo(kind: "movie", id: 101, title: "流浪地球", year: "2019", collectionId: 7)
        let two = MatchInfo(kind: "movie", id: 102, title: "流浪地球 2", year: "2023", collectionId: 7)
        let provider = MockScannerTmdb(movies: ["流浪地球": one], shows: [:], seasonCounts: [:], parts: [one, two])
        for stem in ["流浪地球二", "流浪地球 2", "流浪地球第二部.2023", "流浪地球.2023"] {
            let selected = await provider.matchedMovie(stem: stem, fallbackNames: [], fallbackId: nil)
            XCTAssertEqual(selected?.id, two.id, stem)
        }
        let forced = await provider.matchedMovie(stem: "流浪地球第二部.2023", fallbackNames: [], fallbackId: 101)
        XCTAssertEqual(forced?.id, one.id)
        let conflict = await provider.matchedMovie(stem: "流浪地球第二部.2019", fallbackNames: [], fallbackId: nil)
        XCTAssertNil(conflict)
    }

    func testManualMatchSeasonFactsFromOriginalReleaseNames() throws {
        let folder = "【高清剧集网发布 www.BPHDTV.com】猎罪图鉴 2[全28集][国语音轨] (2024)"
        let names = (1...28).map { String(format:"猎罪图鉴.S02E%02d.2024.2160p.mkv", $0) }
        let source = ManualMatchFacts(folder: folder, files: names + names, sourceKind: "tv")
        XCTAssertEqual(source.title, "猎罪图鉴")
        XCTAssertEqual(source.year, 2024)
        XCTAssertEqual(source.season, 2)
        XCTAssertEqual(source.episodeLabel, "S02E01")
        XCTAssertEqual(source.episodes.count, 28)
        let plain = ManualMatchFacts(folder: folder, files: ["S02E01.mkv", "S02E02-E04.mp4"], sourceKind: "tv")
        XCTAssertEqual(plain.title, "猎罪图鉴")
        XCTAssertEqual(plain.year, 2024)
        XCTAssertEqual(plain.episodes.count, 4)
        XCTAssertEqual(ManualMatchFacts.cleanTitle("【高清剧集网发布 www.site.com】猎罪图鉴 第二季 2024", season: 2), "猎罪图鉴")
        let data = Data(#"{"id":139797,"first_air_date":"2022-01-01","seasons":[{"season_number":2,"air_date":"2024-12-01","episode_count":28},{"season_number":1,"air_date":"2022-02-01","episode_count":20},{"season_number":0,"air_date":null,"episode_count":0}]}"#.utf8)
        let choices = try XCTUnwrap(ManualSeason.decode(data, showID: 139797))
        XCTAssertEqual(choices.map(\.number), [0, 1, 2])
        XCTAssertNil(ManualSeason.decode(data, showID: 42))
        let hit = MatchInfo(kind: "tv", id: 139797, title: "猎罪图鉴", year: "2022")
        XCTAssertTrue(ManualMatchCheck(source: source, candidate: hit, selectedSeason: choices[2]).consistent)
        XCTAssertFalse(ManualMatchCheck(source: source, candidate: hit).consistent)
        let mismatch = ManualMatchCheck(source: source, candidate: hit, selectedSeason: .init(number: 2, year: 2023, count: 28))
        XCTAssertEqual(mismatch.rows.filter { $0.reason != nil }.map(\.id), ["年份"])
        XCTAssertEqual(source.preferredSeason(in: choices, suggested: 1), 2)
        XCTAssertNil(source.preferredSeason(in: [choices[1]], suggested: 1))
        XCTAssertEqual(mismatch.heading, "有 1 项不一致")
        XCTAssertEqual(mismatch.rows[1].reason, "来源是 2024，TMDB 这一季是 2023，可能选错了季。")
        XCTAssertEqual(ManualMatchCheck(source: source, candidate: hit, selectedSeason: choices[2]).heading, "信息匹配一致")
        XCTAssertEqual(ManualMatchCheck(source: source, candidate: hit).heading, "部分信息待核实")
        XCTAssertEqual(ManualMatchCheck(source: source, candidate: hit, selectedSeason: choices[1]).heading, "有 3 项不一致")
        XCTAssertNil(ManualMatchCheck.typeConflict(source: source, candidate: hit))
        XCTAssertNil(choices[0].year)
        XCTAssertNil(choices[0].count)
        let subset = ManualMatchCheck(source: plain, candidate: hit, selectedSeason: choices[2])
        XCTAssertEqual(subset.rows.filter { $0.reason != nil }.map(\.id), ["集数"])
        let mixed = ManualMatchFacts(folder: folder, files: ["S02E01.mkv", "S01E03.mp4"], sourceKind: "tv")
        XCTAssertTrue(mixed.mixed)
        XCTAssertNil(mixed.season)
    }

    func testManualMatchMovieKeepsSequelAndRanksBySourceYear() {
        let source = ManualMatchFacts(folder: "下载", files: ["【高清电影发布 www.test.com】流浪地球 2 (2023) {tmdb-842675} - 2160p.mkv"], sourceKind: "movie")
        XCTAssertEqual(source.title, "流浪地球 2")
        XCTAssertEqual(source.year, 2023)
        let a = MatchInfo(kind: "movie", id: 535167, title: "流浪地球", year: "2019")
        let b = MatchInfo(kind: "movie", id: 842675, title: "流浪地球 2", year: "2023")
        XCTAssertEqual(source.rankedMovies([a,b]).map(\.id), [b.id,a.id])
        XCTAssertTrue(ManualMatchCheck(source: source, candidate: b).consistent)
        XCTAssertEqual(ManualMatchCheck(source: source, candidate: a).rows.filter { $0.reason != nil }.map(\.id), ["年份","片名"])
        XCTAssertNil(ManualMatchFacts(folder: "示例 {tmdb-2020}", files: [], sourceKind: nil).year)
    }

    func testManualMatchTypeConflictRequiresConfirmationInBothDirections() {
        let movie = ManualMatchFacts(folder: "流浪地球 - Special Edition (2020)",
                                     files: ["流浪地球 - Special Edition (2020).mkv"], sourceKind: "movie")
        let show = ManualMatchFacts(folder: "【高清剧集网发布 www.BPHDTV.com】猎罪图鉴2[杜比视界版][全28集][国语音轨+简繁英字幕]",
                                    files: ["S02E01.2024.2160p.mkv"], sourceKind: "tv")
        XCTAssertEqual(show.title, "猎罪图鉴")
        XCTAssertEqual(movie.kind, "movie")
        let tvHit = MatchInfo(kind: "tv", id: 1, title: "猎罪图鉴", year: "2022")
        let filmHit = MatchInfo(kind: "movie", id: 2, title: "流浪地球", year: "2020")
        for (source, candidate) in [(movie, tvHit), (show, filmHit)] {
            let check = ManualMatchCheck(source: source, candidate: candidate)
            XCTAssertEqual(check.rows.filter(\.typeConflict).map(\.id), ["类型"])
            XCTAssertNotNil(ManualMatchCheck.typeConflict(source: source, candidate: candidate))
            XCTAssertFalse(check.consistent)
        }
        let unknown = ManualMatchFacts(folder: "", files: [], sourceKind: nil)
        XCTAssertNil(ManualMatchCheck.typeConflict(source: unknown, candidate: filmHit))
        XCTAssertFalse(ManualMatchCheck(source: unknown, candidate: filmHit).consistent)
    }

    func testFolderNumberPreservesOfficialTitlesAndRequiresUnambiguousMovieOrder() {
        for title in ["流浪地球 2", "流浪地球2", "影片 II", "影片 第二部", "猎罪图鉴 第二季"] {
            XCTAssertEqual(StandardNaming.folderName(title: title, year: "", tmdbId: nil, installment: 2), title)
        }
        XCTAssertEqual(StandardNaming.folderName(title: "剧名 2024", year: "", tmdbId: nil, installment: 2), "剧名 2024 2")
        let parts: [[String: Any]] = [["id": 10, "release_date": "2023-12-31"], ["id": 11, "release_date": "2023-03-01"]]
        XCTAssertEqual(TmdbClient.releasePosition(movieId: 10, parts: parts), 2)
        XCTAssertNil(TmdbClient.releasePosition(movieId: 10, parts: parts + [["id": 12]]))
        XCTAssertNil(TmdbClient.releasePosition(movieId: 10, parts: parts + [["id": 12, "release_date": "2023-12-31"]]))
        XCTAssertNil(TmdbClient.releasePosition(movieId: 12, parts: parts))
    }

    @MainActor
    func testSingletonNumberOnlyOnOuterFolderAndGoneWhenAnotherSeasonAppears() async throws {
        let show = MatchInfo(kind: "tv", id: 139797, title: "猎罪图鉴", year: "2022")
        let one = MatchInfo(kind: "movie", id: 4101, title: "出发", year: "2021", collectionId: 42, collectionName: "远行")
        let two = MatchInfo(kind: "movie", id: 4102, title: "归来", year: "2023", collectionId: 42, collectionName: "远行")
        let provider = MockScannerTmdb(movies: [one.title: one, two.title: two], shows: [show.title: show],
            seasonCounts: [show.id: [1: 1, 2: 1, 3: 1]], positions: [one.id: 1, two.id: 2])
        let fixture = GuangyaArchiveFixture()
        let settings = AppSettings.shared
        let previous = settings.policies
        settings.policies = DefaultPolicies()
        defer { settings.policies = previous }
        for ids in [["s2"], ["s1"], ["s3", "s2"], ["m1"], ["m2"], ["m1", "m2"]] {
            let account = UUID().uuidString
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(account)
            defer {
                settings.setArchiveTarget(nil, for: account)
                try? FileManager.default.removeItem(at: dir)
            }
            settings.setArchiveTarget(.init(folderId: "archive", displayPath: "/媒体库"), for: account)
            let store = PlanAndTaskStore(storageURL: dir)
            var tree: [String: [CloudEntry]] = ["": [fixture.dir("archive","媒体库","")], "archive": []]
            var roots: [PlanRoot] = []
            for id in ids {
                let tv = id.hasPrefix("s")
                let item = tv ? show : id == "m1" ? one : two
                let name = tv ? "猎罪图鉴.S0\(id.suffix(1))E01.2022" : "\(item.title).\(item.year)"
                let folder = id == "s2" ? "猎罪图鉴 (2022) {tmdb-139797}" :
                    id == "m2" ? "归来 (2023) {tmdb-4102}" : name + ".1080p"
                roots.append(PlanRoot(folderId: id, name: folder, parentId: "N"))
                tree["N", default: []].append(fixture.dir(id, folder, "N"))
                tree[id] = [CloudEntry(fileId: "v"+id, fileName: name+".mkv", isDir: false, size: 120, parentFileId: id, etag: id)]
            }
            let plan = try await ScanPlanUpdater.scan(roots: roots, drive: fixture.drive(tree, accountId: account),
                store: store, tmdbProvider: provider, preflightTmdb: false)
            let numbered = ids == ["s2"] || ids == ["m2"]
            XCTAssertEqual(plan.groups.compactMap(\.folderInstallment), numbered ? [2] : [], "\(ids)")
            if numbered {
                let expected = ids == ["s2"] ? "猎罪图鉴 2 (2022) {tmdb-139797}" : "归来 2 (2023) {tmdb-4102}"
                let group = try XCTUnwrap(plan.groups.first)
                XCTAssertEqual(group.folderNewName, expected)
                XCTAssertTrue(plan.actions.contains { $0.op == "rename" && $0.fileId == ids[0] && $0.newName == expected })
                XCTAssertTrue(plan.actions.contains { $0.isVersionArchiveFolderMove && $0.newName == expected })
                XCTAssertFalse(plan.actions.contains { $0.kind == "file" && $0.newName.hasPrefix(group.title + " 2 ") })
                XCTAssertEqual(try JSONDecoder().decode(PlanGroup.self, from: JSONEncoder().encode(group)).folderInstallment, 2)
                let alreadyNamed = PlanRoot(folderId: ids[0], name: expected, parentId: "N")
                tree["N"] = [fixture.dir(ids[0], expected, "N")]
                let again = try await Scanner.scan(roots: [alreadyNamed], drive: fixture.drive(tree, accountId: account),
                    tmdbProvider: provider, planAdaptiveArchive: false, persistResult: false)
                XCTAssertNil(again.groups.first?.folderNewName)
                XCTAssertFalse(again.actions.contains { $0.op == "rename" && $0.fileId == ids[0] })
            } else if ids == ["s3", "s2"] {
                XCTAssertEqual(plan.groups.count, 1)
                XCTAssertEqual(plan.groups.first?.folderId, "s2")
                XCTAssertEqual(plan.actions.first(where: \.isVersionArchiveFolderMove)?.newName, "猎罪图鉴 (2022) {tmdb-139797}")
            }
        }
    }

    @MainActor
    func testManualFirstSeasonJoinsVerifiedSecondSeasonInSameParent() async throws {
        let show = MatchInfo(kind: "tv", id: 139797, title: "猎罪图鉴", year: "2022")
        let wrong = MatchInfo(kind: "tv", id: 777, title: "Under the Skin", year: "2022")
        var provider = MockScannerTmdb(movies: [:], shows: ["Under.the.Skin.S02": show, "Under.the.Skin.S01": wrong],
                                       seasonCounts: [show.id: [1: 20, 2: 28], wrong.id: [1: 20]])
        provider.seasonRows = [.init(number: 1, year: 2022, count: 20), .init(number: 2, year: 2024, count: 28)]
        let root = PlanRoot(folderId: "tests", name: "命名规范测试区", parentId: "root")
        var tree: [String: [CloudEntry]] = ["library": [], "tests": []]
        for season in [2, 1] {
            let id = "s\(season)"
            let year = season == 1 ? 2022 : 2024
            let title = season == 1 ? "【高清剧集网发布 www.BPHDTV.com】猎罪图鉴[60帧率版本][全20集].Under.the.Skin.S01.2022.2160p.WEB-DL.H265.60fps.DDP5.1-ColorTV"
                : "【高清剧集网发布 www.BPHDTV.com】猎罪图鉴 2[杜比视界版本][全28集].Under.The.Skin.S02.2024.2160p.WEB-DL.H265.DV-ZeroTV"
            tree["tests"]?.append(CloudEntry(fileId: id, fileName: title, isDir: true, parentFileId: "tests"))
            tree[id] = (1...(season == 1 ? 20 : 28)).map { ep in
                let number = String(format: "S%02dE%02d", season, ep)
                return CloudEntry(fileId: number, fileName: "Under.The.Skin.\(number).\(year).2160p.WEB-DL.mkv",
                                  isDir: false, size: 100, parentFileId: id, etag: number)
            }
        }
        let settings = AppSettings.shared
        let previous = settings.policies
        defer { settings.policies = previous }
        settings.policies = DefaultPolicies()
        for archive in [true, false] {
            let drive = MockScrapeDrive(tree: tree, accountId: UUID().uuidString, kind: .guangya)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(drive.accountId)
            if archive { settings.setArchiveTarget(.init(folderId: "library", displayPath: "/媒体库"), for: drive.accountId) }
            defer {
                settings.setArchiveTarget(nil, for: drive.accountId)
                try? FileManager.default.removeItem(at: dir)
            }
            let store = PlanAndTaskStore(storageURL: dir)
            let scanned = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store,
                tmdbProvider: provider, preflightTmdb: false)
            // 详情可能在下次启动后才打开，季表证据要能通过计划持久化。
            let saved = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(scanned))
            XCTAssertEqual(saved.groups.first { $0.folderId == "s2" }?.matchedSeason?.year, 2024)
            var legacy = saved
            for index in legacy.groups.indices { legacy.groups[index].matchedSeason = nil }
            for (draft, scoped) in [(scanned, false), (saved, false), (legacy, false), (legacy, true)] {
                let first = try XCTUnwrap(draft.groups.first { $0.folderId == "s1" })
                let second = try XCTUnwrap(draft.groups.first { $0.folderId == "s2" })
                XCTAssertEqual(first.tmdbId, wrong.id)
                XCTAssertEqual(second.tmdbId, show.id)
                XCTAssertFalse(second.needsManualMatchReview)
                let target = GroupMatchOverride(key: first.id, actionIds: draft.manualMatchActions(groupId: first.id).map(\.id), season: 1)
                let result: ScrapePlan
                if scoped {
                    result = try await Scanner.replanTargetGroups(plan: draft, targets: [target], info: show, drive: drive, tmdbProvider: provider)
                } else {
                    result = try await Scanner.replanGroup(plan: draft, groupId: first.id, info: show, drive: drive, tmdbProvider: provider)
                }
                XCTAssertEqual(result.groups.count, 1)
                XCTAssertEqual(result.groups.first?.folderId, "s1")
                XCTAssertNil(result.groups.first?.archiveScanStatus)
                XCTAssertEqual(result.actions.flatMap(\.surplusMembers).map(\.fileId), ["s2"])
                XCTAssertEqual(result.groups.first?.mergedTVRoots?.map(\.folderId), ["s2"])
                var preview = result.actions
                for i in preview.indices { preview[i].selected = true }
                XCTAssertTrue(ConflictDetector.detect(in: preview).isEmpty)
                XCTAssertEqual(result.actions.filter { $0.op == "rename" && $0.kind == "folder" }.compactMap(\.fileId), ["s1"])
                XCTAssertEqual(result.actions.filter { $0.kind == "file" && $0.op == "rename" && $0.selected }.count, 48)
                let transfer = try XCTUnwrap(result.actions.first { $0.kind == "folder" && $0.op == "move" && $0.season == 2 && $0.selected })
                XCTAssertEqual(transfer.destParentId, "s1")
                let folder = try XCTUnwrap(result.actions.first { $0.op == "mkdir" && $0.season == 2 && $0.selected })
                XCTAssertEqual(transfer.sourceDirectoryRef, folder.id)
                XCTAssertEqual(result.actions.filter { $0.kind == "file" && $0.op == "move" && $0.destRef == folder.id && $0.selected }.count, 28)
                XCTAssertEqual(result.actions.filter { $0.isVersionArchiveFolderMove && $0.selected }.compactMap(\.fileId), archive ? ["s1"] : [])
            }
            // 旧计划中没有季表，且不能从 TMDB 核实第二季年份时，保留真实的目录冲突。
            let first = try XCTUnwrap(legacy.groups.first { $0.folderId == "s1" })
            var unverified = provider
            unverified.seasonRows = [.init(number: 1, year: 2022, count: 20),
                                     .init(number: 2, year: archive ? 2023 : nil, count: 28)]
            let protected = try await Scanner.replanGroup(plan: legacy, groupId: first.id, info: show,
                                                          drive: drive, tmdbProvider: unverified)
            XCTAssertEqual(protected.groups.count, 2)
            XCTAssertFalse(ConflictDetector.detect(in: protected.actions).isEmpty)
        }
    }

    @MainActor
    func testManualSecondSeasonMergesBeforeArchiveWithoutDuplicateShowRename() async throws {
        let show = MatchInfo(kind: "tv", id: 139797, title: "猎罪图鉴", year: "2022")
        let provider = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 20, 2: 28]])
        let roots = [
            PlanRoot(folderId: "s1", name: "【高清剧集网发布 www.BPHDTV.com】猎罪图鉴[60帧率版本][全20集][国语配音+中文字幕].Under.the.Skin.S01.2022.2160p.WEB-DL.H265.60fps.DDP5.1-ColorTV", parentId: "tests"),
            PlanRoot(folderId: "s2", name: "【高清剧集网发布 www.BPHDTV.com】猎罪图鉴2[杜比视界版本][全28集][国语配音+中文字幕].Under.The.Skin.S02.2024.2160p.WEB-DL.DDP5.1.H265.DV-ZeroTV", parentId: "tests")
        ]
        var tree: [String: [CloudEntry]] = ["library": []]
        for season in 1...2 {
            let id = "s\(season)"
            let year = season == 1 ? 2022 : 2024
            tree[id] = (1...(season == 1 ? 20 : 28)).map { ep in
                let number = String(format: "S%02dE%02d", season, ep)
                return CloudEntry(fileId: number, fileName: "Under.The.Skin.\(number).\(year).2160p.WEB-DL.mkv",
                                  isDir: false, size: 100, parentFileId: id, etag: number)
            }
        }
        let settings = AppSettings.shared
        let previous = settings.policies
        defer { settings.policies = previous }
        for archive in [true, false] {
            let drive = MockScrapeDrive(tree: tree, accountId: UUID().uuidString, kind: .guangya)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(drive.accountId)
            let store = PlanAndTaskStore(storageURL: dir)
            settings.policies = DefaultPolicies()
            if archive { settings.setArchiveTarget(.init(folderId: "library", displayPath: "/媒体库"), for: drive.accountId) }
            defer {
                settings.setArchiveTarget(nil, for: drive.accountId)
                try? FileManager.default.removeItem(at: dir)
            }
            let plan = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
            var verified = provider
            verified.seasonRows = [.init(number: 1, year: 2022, count: 20), .init(number: 2, year: 2024, count: 28)]
            let automatic = try await Scanner.scan(roots: roots, drive: drive, tmdbProvider: verified, persistResult: false)
            XCTAssertEqual(automatic.groups.count, 1)
            XCTAssertFalse(automatic.groups.contains { $0.confirmRequired })
            XCTAssertEqual(automatic.actions.filter { $0.kind == "file" && $0.op == "rename" && $0.selected && $0.season == 2 }.count, 28)
            XCTAssertTrue(ConflictDetector.detect(in: automatic.actions).isEmpty)
            // 未获得季表时仍可手动核实，原有保护和重扫行为必须保留。
            let second = try XCTUnwrap(plan.groups.first { $0.folderId == "s2" })
            XCTAssertTrue(second.awaitingSeasonYearConfirmation)
            func check(_ result: ScrapePlan) {
                // 预览也检查未勾选的改名，不能靠取消勾选来消除冲突。
                var preview = result.actions
                for i in preview.indices { preview[i].selected = true }
                XCTAssertTrue(ConflictDetector.detect(in: preview).isEmpty)
                XCTAssertEqual(result.groups.count, 1)
                XCTAssertEqual(result.groups.first?.folderId, "s1")
                XCTAssertEqual(result.groups.first?.mergedTVRoots?.map(\.folderId), ["s2"])
                XCTAssertEqual(result.groups.first?.manuallyMatchedTVFolders, ["s2"])
                XCTAssertEqual(result.actions.flatMap(\.surplusMembers).map(\.fileId), ["s2"])
                XCTAssertEqual(result.actions.filter { $0.op == "rename" && $0.kind == "folder" }.compactMap(\.fileId), ["s1"])
                XCTAssertEqual(result.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && $0.selected }
                    .compactMap(\.fileId), archive ? ["s1"] : [])
                XCTAssertEqual(result.actions.filter { $0.kind == "file" && $0.op == "rename" && $0.selected }.count, 48)
                for season in 1...2 {
                    let folder = result.actions.first { $0.op == "mkdir" && $0.season == season && $0.selected }
                    XCTAssertEqual(folder?.parentId, "s\(season)")
                    if season == 2 {
                        let transfer = result.actions.first { $0.op == "move" && $0.kind == "folder" && $0.season == 2 }
                        XCTAssertEqual(transfer?.sourceDirectoryRef, folder?.id)
                        XCTAssertEqual(transfer?.destParentId, "s1")
                        XCTAssertEqual(result.actions.first { $0.newName == "season02-poster.jpg" }?.parentId, "s1")
                    }
                    let moves = result.actions.filter { $0.kind == "file" && $0.op == "move" && $0.season == season }
                    XCTAssertEqual(moves.filter { $0.destRef == folder?.id && $0.selected }.count, season == 1 ? 20 : 28)
                }
            }
            let edited = try await Scanner.replanGroup(plan: plan, groupId: second.id, info: show, drive: drive, tmdbProvider: provider)
            check(edited)
            let target = GroupMatchOverride(key: second.id, actionIds: plan.manualMatchActions(groupId: second.id).map(\.id), season: 2)
            let scoped = try await Scanner.replanTargetGroups(plan: plan, targets: [target], info: show, drive: drive, tmdbProvider: provider)
            check(scoped)
            try store.saveEditedPlan(edited, original: plan)
            let rescanned = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
            check(rescanned)
            if archive {
                var reserved = plan
                let move = try XCTUnwrap(plan.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
                reserved.submittedActionIds = [move.id]
                let protected = try await Scanner.replanGroup(plan: reserved, groupId: second.id, info: show, drive: drive, tmdbProvider: provider)
                XCTAssertEqual(protected.groups.count, 2)
                XCTAssertTrue(protected.actions.contains(move))
                XCTAssertFalse(ConflictDetector.detect(in: protected.actions).isEmpty)
            }
        }
    }

    // 复原 0.6.11 的混放电影计划，继续验证旧卡纠正和共享归档目录的兼容性。
    private func restoreLegacyMovieFolder(_ plan: inout ScrapePlan, root: PlanRoot) {
        let ids = Set(plan.groups.filter { $0.kind == "movie" && $0.folderId == nil &&
            ($0.sourceRootId == root.folderId || $0.sourceRootId == nil) }.map(\.id))
        let shared = "folder-\(root.folderId)"
        for i in plan.actions.indices where ids.contains(plan.actions[i].groupId) {
            plan.actions[i].groupId = shared
        }
        plan.groups.removeAll { ids.contains($0.id) }
        let rows = plan.actions.filter { $0.groupId == shared }
        var group = PlanGroup(id: shared, kind: "movie", tmdbId: nil, title: root.name, year: "",
            posterPath: nil, folderId: root.folderId, folderName: root.name, folderNewName: nil,
            rating: nil, confidence: nil, note: nil, warn: nil, actionIds: rows.map(\.id))
        group.sourceRootId = root.folderId
        plan.groups.append(group)
    }

    @MainActor
    func testSharedFolderSeparatesThirtyMoviesAndKeepsVersionsAndSubtitles() async throws {
        let fixture = GuangyaArchiveFixture()
        let root = PlanRoot(folderId: "mixed", name: "本周下载", parentId: "")
        let movies = (1...30).map { MatchInfo(kind: "movie", id: $0, title: String(format: "影片%02d", $0), year: "2023") }
        let provider = MockScannerTmdb(movies: Dictionary(uniqueKeysWithValues: movies.map { ($0.title, $0) }), shows: [:], seasonCounts: [:])
        var tree = fixture.tree()
        tree["mixed"] = movies.map { CloudEntry(fileId: "f\($0.id)", fileName: "\($0.title).2023.2160p.mkv", isDir: false, parentFileId: "mixed") }
        tree["mixed"]! += [
            .init(fileId: "sub", fileName: "影片01.2023.2160p.zh.srt", isDir: false, parentFileId: "mixed"),
            .init(fileId: "alt", fileName: "影片01.2023.1080p.mp4", isDir: false, parentFileId: "mixed")
        ]
        let drive = fixture.drive(tree)
        let result = try await Scanner.scan(roots: [root], drive: drive, tmdbProvider: provider,
            globalPolicies: fixture.policies, persistResult: false)
        let cards = PreviewWorkspaceScope.cards(in: [result])
        XCTAssertEqual(cards.count, 30)
        XCTAssertEqual(result.groups.count, 30)
        XCTAssertFalse(result.actions.contains { $0.fileId == "mixed" })
        let byGroup = Dictionary(grouping: result.actions, by: \.groupId)
        for card in cards {
            let movie = card.primary.group
            let rows = byGroup[movie.id] ?? []
            let destinations = LibraryDestination.previewDestinations(for: movie, actions: result.actions)
            XCTAssertEqual(destinations.count, 1)
            XCTAssertTrue(destinations.first?.path.contains(movie.title) == true)
            XCTAssertEqual(Set(rows.map(\.id)), Set(movie.actionIds))
            XCTAssertEqual(rows.contains { $0.fileId == "sub" }, movie.tmdbId == 1)
            XCTAssertEqual(PreviewVersions.videoActions(rows).count, movie.tmdbId == 1 ? 2 : 1)
        }
        let first = try XCTUnwrap(result.groups.first { $0.tmdbId == 1 })
        let updated = try await Scanner.replanGroup(plan: result, groupId: first.id,
            info: MatchInfo(kind: "movie", id: 2500, title: "新片名", year: "2023"), drive: drive, tmdbProvider: provider)
        XCTAssertFalse(updated.flags.contains { $0.contains("批量识别未完成") }, updated.flags.joined())
        XCTAssertEqual(PreviewWorkspaceScope.cards(in: [updated]).count, 30)
        XCTAssertEqual(updated.actions.filter { $0.fileId == "sub" && $0.op == "move" }.count, 1)
        XCTAssertFalse(updated.groups.contains { $0.tmdbId == 1 })
        XCTAssertEqual(Set(PreviewVersions.videoActions(updated.actions).compactMap(\.fileId)), Set(tree["mixed"]!.filter(ScannerTreeEngine.isVideo).map(\.fileId)))
        XCTAssertTrue(updated.actions.contains { $0.fileId == "alt" && $0.tmdbId == 2500 })
    }

    @MainActor
    func testMixedMovieAndTVDoNotShareFolderOwnership() async throws {
        let fixture = GuangyaArchiveFixture()
        var tree = fixture.tree()
        let root = PlanRoot(folderId: "mixed", name: "本周下载", parentId: "")
        tree["mixed"] = ["猎罪图鉴.S02E02.mkv", "猎罪图鉴.S02E01.mkv", "流浪地球.2019.mkv"].map {
            CloudEntry(fileId: $0, fileName: $0, isDir: false, parentFileId: root.folderId)
        }
        let provider = MockScannerTmdb(movies: ["流浪地球": .init(kind: "movie", id: 535167, title: "流浪地球", year: "2019")],
            shows: ["猎罪图鉴": .init(kind: "tv", id: 139797, title: "猎罪图鉴", year: "2022")], seasonCounts: [:])
        let plan = try await Scanner.scan(roots: [root], drive: fixture.drive(tree), tmdbProvider: provider,
            globalPolicies: fixture.policies, persistResult: false)
        let cards = PreviewWorkspaceScope.cards(in: [plan])
        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(Set(cards.map { $0.primary.group.kind }), ["tv", "movie"])
        XCTAssertEqual(Set(plan.actions.filter { $0.mediaKind == "tv" }.compactMap(\.episode)), [1, 2])
        XCTAssertFalse(plan.actions.contains { $0.fileId == root.folderId })
    }

    @MainActor
    func testManualNumericMovieFolderBecomesOneTVSeasonOnRescan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let root = PlanRoot(folderId: "show", name: "炽夏.2160p", parentId: "tests")
        var movies: [String: MatchInfo] = [:]
        let videos = (1...29).reversed().map { ep -> CloudEntry in
            let number = String(format: "%02d", ep)
            movies[number + ".2026"] = MatchInfo(kind: "movie", id: 1000 + ep, title: number, year: "2006")
            return CloudEntry(fileId: "v\(ep)", fileName: "\(number).2026.2160p.HD国语内封中字无水印[最新电影www.dyg7.com].mkv",
                              isDir: false, size: 100, parentFileId: "show", etag: "v\(ep)")
        }
        let drive = MockScrapeDrive(tree: ["show": videos, "library": []], accountId: UUID().uuidString, kind: .guangya)
        let provider = MockScannerTmdb(movies: movies, shows: [:], seasonCounts: [288603: [1: 29]])
        let show = MatchInfo(kind: "tv", id: 288603, title: "炽夏", year: "2026")
        AppSettings.shared.setArchiveTarget(.init(folderId: "library", displayPath: "/媒体库"), for: drive.accountId)
        defer { AppSettings.shared.setArchiveTarget(nil, for: drive.accountId) }
        let plan = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let old = try XCTUnwrap(plan.groups.first)
        let files = plan.manualMatchActions(groupId: old.id)
        XCTAssertEqual(plan.groups.count, 1)
        XCTAssertEqual(old.kind, "unmatched")
        XCTAssertTrue(old.manualReviewReasons.contains { $0.contains("疑似剧集") })
        XCTAssertTrue(plan.actions.allSatisfy { $0.op == "unmatched" && !$0.selected })
        XCTAssertEqual(files.count, 29)
        let facts = ManualMatchFacts(folder: old.folderName, files: files.map(\.oldName), sourceKind: old.kind)
        XCTAssertEqual(facts.kind, "tv")
        XCTAssertEqual(facts.title, "炽夏")
        XCTAssertEqual(facts.episodes, Set(1...29))
        XCTAssertNil(facts.season)
        let report = await ScanCompletionReport.build(for: plan, peers: [], grouped: true)
        XCTAssertEqual(report.pending, 1)
        XCTAssertTrue(report.attention.first?.detail.contains("疑似剧集") == true)
        let target = GroupMatchOverride(key: old.id, actionIds: files.map(\.id), season: 1)
        let edited = try await Scanner.replanTargetGroups(plan: plan, targets: [target], info: show, drive: drive, tmdbProvider: provider)
        func check(_ result: ScrapePlan) throws {
            XCTAssertEqual(result.groups.count, 1)
            XCTAssertFalse(result.actions.contains { $0.groupId == old.id || $0.mediaKind == "movie" })
            let group = try XCTUnwrap(result.groups.first { $0.tmdbId == show.id })
            XCTAssertEqual(group.folderId, "show")
            let actions = result.actions.filter { $0.groupId == group.id }
            XCTAssertFalse(result.actions.contains { $0.op == "mkdir" && $0.newName == "电影" })
            let buckets = PreviewVersions.seasonBuckets(actions, folder: group.folderName, grouped: true)
            XCTAssertEqual(buckets.map(\.season), [1])
            XCTAssertEqual(buckets.first?.uniqueEpisodes, 29)
            let preview = buckets.flatMap(\.items).map { PreviewVersions.File(action: $0, releaseDirectory: group.folderName) }
            XCTAssertEqual(preview.count, 29)
            XCTAssertTrue(preview.allSatisfy { $0.targetName != $0.sourceName && $0.targetName.contains("S01E") })
            let renames = actions.filter { $0.kind == "file" && $0.op == "rename" && $0.selected }
            XCTAssertEqual(renames.count, 29)
            for action in renames {
                let ep = try XCTUnwrap(action.episode)
                XCTAssertEqual(action.season, 1)
                XCTAssertEqual(action.fileId, "v\(ep)")
                XCTAssertTrue(action.newName.contains(String(format: "炽夏 - S01E%02d", ep)))
            }
            let season = try XCTUnwrap(actions.first { $0.op == "mkdir" && $0.newName == "Season 01" && $0.selected })
            XCTAssertEqual(actions.filter { $0.kind == "file" && $0.op == "move" && $0.destRef == season.id && $0.selected }.count, 29)
            XCTAssertTrue(LibraryDestination.previewDestinations(for: group, actions: result.actions)
                .contains { $0.selected && $0.path.hasPrefix("/媒体库/剧集/炽夏 (2026)") })
        }
        try check(edited)
        try store.saveEditedPlan(edited, original: plan)
        let rescanned = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        try check(rescanned)

        // 直接走旧电影规划器，模拟升级前已保存的 29 个错误匹配。
        let folder = CloudEntry(fileId: "show", fileName: root.name, isDir: true, parentFileId: "tests")
        let node = ScanTreeNode(entry: folder, items: videos, parent: nil, depth: 0)
        var moviePlan = plan
        moviePlan.groups = []
        moviePlan.actions = []
        var taken = Set<String>()
        _ = await ScannerMovieLooseAndArtwork.planMovieFolder(folder: folder, tree: [node], allVideos: videos,
            drive: drive, tmdb: provider, fullScrape: false, actions: &moviePlan.actions, groups: &moviePlan.groups,
            flags: &moviePlan.flags, rootTaken: &taken, forced: nil, remembered: nil, doneId: nil)
        restoreLegacyMovieFolder(&moviePlan, root: root)
        moviePlan = await AdaptiveDirectoryPlanner.apply(plan: moviePlan, policies: try XCTUnwrap(plan.policySnapshot?.defaults), drive: drive)
        let movie = try XCTUnwrap(moviePlan.groups.first)
        XCTAssertEqual(movie.kind, "movie")
        let oldFiles = moviePlan.manualMatchActions(groupId: movie.id)
        XCTAssertEqual(oldFiles.count, 29)
        XCTAssertEqual(Set(oldFiles.compactMap(\.tmdbId)).count, 29)
        let destinations = LibraryDestination.previewDestinations(for: movie, actions: moviePlan.actions)
        XCTAssertEqual(destinations.count, 29)
        let correction = GroupMatchOverride(key: movie.id, actionIds: oldFiles.map(\.id), season: 1)
        let changed = MockScrapeDrive(tree: ["show": Array(videos.dropFirst()), "library": []],
                                      accountId: drive.accountId, kind: .guangya)
        do {
            _ = try await Scanner.replanTargetGroups(plan: moviePlan, targets: [correction], info: show, drive: changed, tmdbProvider: provider)
            XCTFail("目录已变化，不应逐文件替换")
        } catch ScannerReplanError.sourceVideoChanged {}
        let replaced = try await Scanner.replanTargetGroups(plan: moviePlan, targets: [correction], info: show, drive: drive, tmdbProvider: provider)
        try check(replaced)
        XCTAssertFalse(replaced.actions.contains { $0.groupId == movie.id })
        // 用旧版逐文件入口还原早已保存的两张卡，重新匹配、重扫都能修复。
        let hooks = ScannerMovieLooseAndArtwork.makeReplanHooks(drive: drive, tmdb: provider, fullScrape: false)
        var legacy = try await ScannerReplan.replanTargetGroups(plan: moviePlan, targets: [correction], info: show,
            cloud: drive, tmdb: provider, hooks: hooks)
        XCTAssertEqual(legacy.groups.count, 1)
        XCTAssertFalse(legacy.actions.contains { $0.groupId == movie.id })
        // 新版逐文件入口也会清理旧卡，显式还原旧版残留的建目录和素材动作。
        let stale = moviePlan.actions.filter { $0.groupId == movie.id && ($0.op == "mkdir" || $0.op == "artwork") }
        var ghost = movie
        ghost.actionIds = stale.map(\.id)
        legacy.groups.append(ghost)
        legacy.actions += stale
        XCTAssertEqual(legacy.groups.count, 2)
        let loose = try XCTUnwrap(legacy.groups.first { $0.tmdbId == show.id })
        XCTAssertEqual(ScannerReplan.obsoleteMovieGroup(in: legacy, for: loose), movie.id)
        var protected = legacy
        protected.submittedActionIds = [try XCTUnwrap(legacy.actions.first { $0.groupId == movie.id }?.id)]
        XCTAssertNil(ScannerReplan.obsoleteMovieGroup(in: protected, for: loose))
        let retry = GroupMatchOverride(key: loose.id, actionIds: legacy.manualMatchActions(groupId: loose.id).map(\.id), season: 1)
        let repaired = try await Scanner.replanTargetGroups(plan: legacy, targets: [retry], info: show, drive: drive, tmdbProvider: provider)
        try check(repaired)
        try store.saveEditedPlan(legacy, original: rescanned)
        let recovered = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        try check(recovered)
    }

    @MainActor
    func testManualNumericCorrectionKeepsOtherMovieArchiveDependency() async throws {
        let roots = [PlanRoot(folderId: "show", name: "炽夏.2160p", parentId: "tests"),
                     PlanRoot(folderId: "other", name: "Other (2023)", parentId: "tests")]
        let episodes = ["01", "02"].map {
            CloudEntry(fileId: $0, fileName: "\($0).2026.2160p.mkv", isDir: false, parentFileId: "show")
        }
        let film = CloudEntry(fileId: "film", fileName: "Other.2023.1080p.mkv", isDir: false, parentFileId: "other")
        let drive = MockScrapeDrive(tree: ["show": episodes, "other": [film], "library": []],
                                    accountId: UUID().uuidString, kind: .guangya)
        let provider = MockScannerTmdb(movies: [
            "01.2026": MatchInfo(kind: "movie", id: 101, title: "01", year: "2024"),
            "02.2026": MatchInfo(kind: "movie", id: 102, title: "02", year: "2006"),
            "other": MatchInfo(kind: "movie", id: 103, title: "Other", year: "2023")
        ], shows: [:], seasonCounts: [288603: [2: 2]])
        var defaults = DefaultPolicies()
        defaults.adaptiveDirectory = true
        defaults.adaptiveTargetDirId = "library"
        defaults.adaptiveTargetDirPath = "/媒体库"
        defaults.adaptiveTargetAccountId = drive.accountId
        var plan = try await Scanner.scan(roots: roots, drive: drive, tmdbProvider: provider,
                                          globalPolicies: defaults, persistResult: false)
        restoreLegacyMovieFolder(&plan, root: roots[0])
        let old = try XCTUnwrap(plan.groups.first { $0.folderId == "show" })
        let other = try XCTUnwrap(plan.groups.first { $0.folderId == "other" })
        let shared = try XCTUnwrap(plan.actions.first { $0.op == "mkdir" && $0.newName == "电影" })
        let files = plan.manualMatchActions(groupId: old.id)
        let target = GroupMatchOverride(key: old.id, actionIds: files.map(\.id), season: 2)
        let show = MatchInfo(kind: "tv", id: 288603, title: "炽夏", year: "2026")
        let result = try await Scanner.replanTargetGroups(plan: plan, targets: [target], info: show, drive: drive, tmdbProvider: provider)
        XCTAssertEqual(result.groups.count, 2)
        XCTAssertFalse(result.actions.contains { $0.groupId == old.id })
        XCTAssertTrue(result.actions.contains { $0.id == shared.id && $0.selected })
        XCTAssertTrue(result.actions.contains { $0.groupId == other.id && $0.destRef == shared.id && $0.selected })
        let renamed = result.actions.filter { $0.kind == "file" && $0.op == "rename" && $0.season == 2 }
        XCTAssertEqual(Set(renamed.compactMap(\.episode)), [1, 2])
    }

    func testSuspectedEpisodesRequireOneUnambiguousNumberSequence() {
        let names = ["03.2026.2160p.mkv", "01.2026.2160p.mkv", "02.2026.2160p.mkv"]
        let facts = ManualMatchFacts(folder: "Summer.2160p", files: names, sourceKind: "movie")
        XCTAssertTrue(facts.inferredFromNumbers)
        XCTAssertEqual(facts.title, "Summer")
        XCTAssertEqual(facts.kind, "tv")
        XCTAssertEqual(facts.year, 2026)
        XCTAssertEqual(facts.episodes, [1, 2, 3])
        for folder in ["电影", "Summer 三部曲", "Summer {movie tmdb-123}"] {
            XCTAssertTrue(ScannerTvAndBdmv.suspectedEpisodes(folder: folder, files: names).isEmpty)
        }
        for files in [Array(names.prefix(2)), names + ["预告.mkv"], names + [names[0]],
                      names + ["05.2026.2160p.mkv"], names + ["04.2025.2160p.mkv"]] {
            XCTAssertTrue(ScannerTvAndBdmv.suspectedEpisodes(folder: "Summer", files: files).isEmpty)
        }
    }

    func testManualNumericSeasonRejectsAmbiguousFiles() {
        XCTAssertEqual(ScannerTvAndBdmv.numberedSeason(["02.mkv", "01.mkv"]), ["01.mkv": 1, "02.mkv": 2])
        for names in [["01.mkv"], ["01.mkv", "01.mp4"], ["00.mkv", "01.mkv"], ["01.mkv", "03.mkv"],
                      ["01.2026.mkv", "02.2025.mkv"], ["01.2026.mkv", "预告.mkv"], ["2025.mkv", "2026.mkv"]] {
            XCTAssertTrue(ScannerTvAndBdmv.numberedSeason(names).isEmpty)
        }
    }

    @MainActor
    func testManualSeasonCorrectionPreservesDedicatedFolderAndArchiveOnRescan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let root = PlanRoot(folderId: "show", name: "【高清剧集网发布 www.TTHDTT.com】奔跑吧·天路篇[全8集][国语配音+中文字幕]", parentId: "tests")
        let videos = (1...8).map { ep in
            CloudEntry(fileId: "v\(ep)", fileName: "奔跑吧·天路篇.Keep.Running.Tian.Lu.Pian.S01E0\(ep).2025.2160p.mkv",
                       isDir: false, size: 100, parentFileId: "show", etag: "v\(ep)")
        }
        let drive = MockScrapeDrive(tree: ["show": videos, "library": []], accountId: UUID().uuidString, kind: .guangya)
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [239870: [6: 8]])
        let show = MatchInfo(kind: "tv", id: 239870, title: "奔跑吧·特别篇", year: "2020", genreIds: [10764])
        AppSettings.shared.setArchiveTarget(.init(folderId: "library", displayPath: "/媒体库"), for: drive.accountId)
        defer { AppSettings.shared.setArchiveTarget(nil, for: drive.accountId) }
        let plan = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        let old = try XCTUnwrap(plan.groups.first)
        let files = plan.manualMatchActions(groupId: old.id)
        XCTAssertEqual(files.count, 8)
        let target = GroupMatchOverride(key: old.id, actionIds: files.map(\.id), season: 6)
        let edited = try await Scanner.replanTargetGroups(plan: plan, targets: [target], info: show, drive: drive, tmdbProvider: provider)
        func check(_ result: ScrapePlan) throws {
            let group = try XCTUnwrap(result.groups.first { $0.tmdbId == show.id })
            XCTAssertEqual(group.folderId, "show")
            XCTAssertNil(group.archiveScanStatus)
            let actions = result.actions.filter { $0.groupId == group.id }
            let season = try XCTUnwrap(actions.first { $0.op == "mkdir" && $0.newName == "Season 06" && $0.selected })
            let moves = actions.filter { $0.kind == "file" && $0.op == "move" && $0.destRef == season.id && $0.selected }
            XCTAssertEqual(Set(moves.compactMap(\.fileId)), Set(videos.map(\.fileId)))
            XCTAssertEqual(Set(moves.compactMap(\.season)), [6])
            XCTAssertEqual(Set(moves.compactMap(\.episode)), Set(1...8))
            XCTAssertTrue(actions.contains { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && $0.fileId == "show" && $0.selected })
            XCTAssertTrue(LibraryDestination.previewDestinations(for: group, actions: result.actions)
                .contains { $0.selected && $0.path.hasPrefix("/媒体库/综艺/奔跑吧·特别篇") })
        }
        try check(edited)
        try store.saveEditedPlan(edited, original: plan)
        let rescanned = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        try check(rescanned)
    }

    @MainActor
    func testManualSeasonCorrectionCannotClaimPartialOrChangedFolder() async throws {
        let videos = (1...3).map { ep in
            CloudEntry(fileId: "v\(ep)", fileName: "Show.S01E0\(ep).mkv", isDir: false, size: 100, parentFileId: "show")
        }
        let show = MatchInfo(kind: "tv", id: 777, title: "Show", year: "2022")
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        let drive = MockScrapeDrive(tree: ["show": videos])
        var defaults = DefaultPolicies()
        defaults.adaptiveDirectory = true
        defaults.adaptiveTargetDirId = "library"
        defaults.adaptiveTargetDirPath = "/媒体库"
        defaults.adaptiveTargetAccountId = drive.accountId
        let plan = try await Scanner.scan(roots: [PlanRoot(folderId: "show", name: "Show", parentId: "0")],
            drive: drive, tmdbProvider: provider, globalPolicies: defaults, persistResult: false)
        let group = try XCTUnwrap(plan.groups.first)
        let files = plan.manualMatchActions(groupId: group.id)
        XCTAssertEqual(files.count, 3)
        let other = CloudEntry(fileId: "other", fileName: "Other.mkv", isDir: false, parentFileId: "show")
        let changed = MockScrapeDrive(tree: ["show": videos + [other]])
        for (input, count) in [(drive, 2), (changed, 3)] {
            let target = GroupMatchOverride(key: group.id, actionIds: files.prefix(count).map(\.id), season: 6)
            let edited = try await Scanner.replanTargetGroups(plan: plan, targets: [target], info: show, drive: input, tmdbProvider: provider)
            XCTAssertTrue(edited.groups.contains { $0.tmdbId == show.id && $0.folderId == nil })
            XCTAssertFalse(edited.actions.contains { $0.fileId == "other" || ($0.fileId == "show" && $0.op == "move") })
            XCTAssertEqual(edited.actions.filter { $0.kind == "file" && $0.season == 6 }.count, count)
        }
    }

    @MainActor
    func testManualMatchKeepsSelectedSeasonDespiteSourceMismatch() async throws {
        let videos = (1...2).map { episode in
            CloudEntry(fileId: "v\(episode)", fileName: "Show.S01E0\(episode).mkv", isDir: false, size: 100, parentFileId: "show")
        }
        let show = MatchInfo(kind: "tv", id: 777, title: "Show", year: "2022")
        let provider = MockScannerTmdb(movies: [:], shows: ["show": show], seasonCounts: [777: [1: 2, 2: 3]])
        let drive = MockScrapeDrive(tree: ["show": videos])
        let plan = try await Scanner.scan(roots: [PlanRoot(folderId: "show", name: "Show", parentId: "0")],
            drive: drive, tmdbProvider: provider, globalPolicies: DefaultPolicies(), persistResult: false)
        let group = try XCTUnwrap(plan.groups.first { $0.kind == "tv" })
        let files = plan.manualMatchActions(groupId: group.id)
        XCTAssertEqual(files.count, 2)
        let override = GroupMatchOverride(key: group.id, actionIds: files.map(\.id), season: 2)
        let edited = try await Scanner.replanTargetGroups(plan: plan, targets: [override], info: show,
                                                          drive: drive, tmdbProvider: provider)
        let result = edited.actions.filter { $0.kind == "file" && $0.tmdbId == show.id }
        XCTAssertEqual(Set(result.compactMap(\.fileId)), ["v1", "v2"])
        XCTAssertEqual(Set(result.compactMap(\.season)), [2])
        XCTAssertEqual(Set(result.compactMap(\.episode)), [1, 2])
        XCTAssertFalse(edited.flags.contains { $0.contains("批量识别未完成") })
    }

    func testLiveScanCountsFollowWorksBeyondTheRecentRows() {
        var summary = Scanner.LiveSummary()
        let row = { (id: Int) in
            Scanner.LiveResult(identity: .init(kind: id == 0 ? "unmatched" : "movie", tmdbID: id),
                               title: "作品", poster: nil, year: "", files: 1, needsReview: id == 0,
                               canOrganize: id != 0, parts: 0, seriesName: nil, multipleVersions: false)
        }
        for id in 1...5 { summary.record(row(id), as: row(id).identity) }
        let first = row(1).identity
        XCTAssertEqual(summary.record(row(1), as: first).files, 2)
        XCTAssertEqual(summary.ready, 5)
        let review = Scanner.LiveResult(identity: first, title: "作品", poster: nil, year: "", files: 1,
                                        needsReview: true, canOrganize: true, parts: 0, seriesName: nil, multipleVersions: false)
        summary.record(review, as: first)
        summary.record(row(1), as: first)
        XCTAssertEqual(summary.ready, 4)
        XCTAssertEqual(summary.pending, 1)
        XCTAssertTrue(summary.hasResult(for: row(2).identity))
        summary.merge(row(2).identity, into: first)
        XCTAssertFalse(summary.hasResult(for: row(2).identity))
        XCTAssertTrue(summary.hasResult(for: first))
        let series = summary.record(row(6), as: first)
        XCTAssertEqual(series.files, 6)
        XCTAssertEqual(series.movies, [1, 2, 6])
        XCTAssertTrue(series.needsReview)
        XCTAssertEqual(summary.ready, 3)
        XCTAssertEqual(summary.pending, 1)
        for _ in 0..<2 { summary.record(row(0), as: row(0).identity) }
        XCTAssertEqual(summary.pending, 3)
        XCTAssertEqual(Scanner.LiveSummary().ready, 0)
        XCTAssertEqual(Scanner.LiveSummary().pending, 0)
    }

    func testScanPosterMotionOnlyScrollsWhenRowOverflows() {
        XCTAssertEqual(ScanPosterWindow.motion(count: 0, enabled: true), .still)
        for count in 1...4 { XCTAssertEqual(ScanPosterWindow.motion(count: count, enabled: true), .floating) }
        for count in [5, 6, 500] { XCTAssertEqual(ScanPosterWindow.motion(count: count, enabled: true), .scrolling) }
        for count in 0...6 { XCTAssertEqual(ScanPosterWindow.motion(count: count, enabled: false), .still) }
    }

    func testScanPosterWindowWrapsInOneRow() {
        XCTAssertEqual(ScanPosterWindow.indices(count: 0, start: 0), [])
        XCTAssertEqual(ScanPosterWindow.indices(count: 1, start: 3), [0])
        XCTAssertEqual(ScanPosterWindow.indices(count: 2, start: 1), [1, 0])
        XCTAssertEqual(ScanPosterWindow.indices(count: 3, start: -1), [2, 0, 1])
        XCTAssertEqual(ScanPosterWindow.indices(count: 4, start: 3), [3, 0, 1, 2])
        XCTAssertEqual(ScanPosterWindow.indices(count: 6, start: 4), [4, 5, 0, 1])
        XCTAssertEqual(ScanPosterWindow.indices(count: 6, start: 6), [0, 1, 2, 3])
        // 每轮只替换边缘一张，向前和向后跨圈都保留中间三张。
        for count in [5, 6, 25] {
            for start in -count...count {
                let current = ScanPosterWindow.indices(count: count, start: start)
                let next = ScanPosterWindow.indices(count: count, start: start + 1)
                XCTAssertEqual(Set(current).count, 4)
                XCTAssertEqual(Array(current.dropFirst()), Array(next.dropLast()))
            }
        }
    }

    @MainActor
    func testScanCompletionUsesOnePosterPerPreviewCard() async throws {
        let fixture = GuangyaArchiveFixture()
        let series = try await fixture.scan()
        let grouped = await ScanCompletionReport.build(for: series, peers: [], grouped: true)
        XCTAssertEqual(grouped.total, 1)
        XCTAssertEqual(grouped.ready, 1)
        XCTAssertTrue(grouped.allClear)
        XCTAssertEqual(grouped.summary, "1 部全部可直接整理")
        XCTAssertEqual(grouped.covers.count, 1)
        var films = try await fixture.scan(merge: false)
        for i in films.groups.indices { films.groups[i].posterPath = "/poster-\(i).jpg" }
        var peer = try await fixture.scan(merge: false)
        peer.scanBinding = "other-login"
        let separate = await ScanCompletionReport.build(for: films, peers: [peer], grouped: false)
        XCTAssertTrue(separate.allClear)
        XCTAssertEqual(separate.recognized, 3)
        XCTAssertEqual(separate.summary, "3 部全部可直接整理")
        let cards = PreviewWorkspaceScope.cards(in: [films])
        XCTAssertEqual(cards.map { $0.sources.count }, [1, 1, 1])
        XCTAssertEqual(separate.covers.map(\.poster), cards.map { $0.primary.group.posterPath })
        XCTAssertEqual(separate.covers.map(\.id.group), cards.map { $0.id.group })
    }

    @MainActor
    func testScanCompletionSeparatesAttentionFromPendingCount() async {
        var plan = sourceDraft("A", name: "人鱼.S01E01.1080p.mkv", season: 1, episode: 1)
        let peer = sourceDraft("B", name: "人鱼.S01E01.2160p.mkv", season: 1, episode: 1)
        plan.groups[0].title = "人鱼"
        for index in 1...4 {
            let id = "film-\(index)"
            var group = PlanGroup(id: id, kind: "movie", tmdbId: index, title: "影片\(index)", year: "2026",
                posterPath: nil, folderId: id, folderName: id, folderNewName: nil,
                rating: nil, confidence: "high", note: nil, warn: nil, actionIds: [id])
            group.confirmRequired = index == 1
            plan.groups.append(group)
            plan.actions.append(PlanAction(id: id, op: "rename", groupId: id, fileId: "file-\(index)", parentId: id,
                oldName: "video.mkv", newName: "影片\(index).mkv", destParentId: nil, destRef: nil, kind: "file",
                mediaKind: "movie", tmdbId: index, season: nil, episode: nil, artworkUrl: nil,
                selected: true, done: false, error: nil, note: nil))
        }
        let report = await ScanCompletionReport.build(for: plan, peers: [peer], grouped: true)
        XCTAssertEqual(report.total, 5)
        XCTAssertEqual(report.recognized, 5)
        XCTAssertEqual(report.ready, 4)
        XCTAssertEqual(report.pending, 1)
        XCTAssertEqual(report.summary, "4 部可直接整理，1 部待你确认")
        XCTAssertEqual(report.attention.map(\.badge), ["待确认", "多版本"])
        XCTAssertEqual(report.attention.last?.detail, "2 个来源 · 2 个文件")
        XCTAssertTrue(report.covers.isEmpty)
    }

    @MainActor
    func testScanCompletionReviewReplacesPostersAndRespectsSelection() async throws {
        var plan = try await GuangyaArchiveFixture().scan(merge: false)
        plan.groups[0].confirmRequired = true
        plan.groups[0].confirmReasons = ["需要确认年份"]
        let excluded = plan.groups[1].id
        for i in plan.actions.indices where plan.actions[i].groupId == excluded {
            plan.actions[i].selected = false
        }
        let report = await ScanCompletionReport.build(for: plan, peers: [], grouped: true)
        XCTAssertEqual(report.ready, 1)
        XCTAssertEqual(report.pending, 1)
        XCTAssertEqual(report.attention.map(\.detail), ["需要确认年份"])
        XCTAssertEqual(report.attention.first?.id.group, plan.groups.first?.id)
        XCTAssertTrue(report.covers.isEmpty)
    }

    @MainActor
    func testMovieCorrectionDropsStaleCardAndRebuildsSurvivingSeries() async throws {
        let fixture = GuangyaArchiveFixture()
        let drive = fixture.drive(fixture.tree())
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        for merge in [false, true] {
            let original = try await fixture.scan(merge: merge)
            let source = try XCTUnwrap(original.groups.first { $0.folderId == "m0" })
            let old = try XCTUnwrap(original.manualMatchActions(groupId: source.id).first)
            let corrected = MatchInfo(kind: "movie", id: 900011, title: "独立作品", year: "2020")
            let result = try await Scanner.replanTargetGroups(plan: original, targets: [.init(key: source.id, actionIds: [old.id])],
                info: corrected, drive: drive, tmdbProvider: provider)
            XCTAssertFalse(result.flags.contains { $0.contains("批量识别未完成") })
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: [result]).count, merge ? 2 : 3)
            XCTAssertFalse(result.groups.contains { $0.tmdbId == source.tmdbId })
            XCTAssertEqual(result.groups.first { $0.tmdbId == corrected.id }?.folderId, "m0")
            XCTAssertFalse(result.actions.contains { $0.tmdbId == source.tmdbId })
            XCTAssertEqual(Set(result.actions.filter(\.isMovieCollectionMemberMove).compactMap(\.fileId)),
                           merge ? ["m1","m2"] : [])
            XCTAssertEqual(result.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }.count, merge ? 2 : 3)
            let second = try XCTUnwrap(result.groups.first { $0.folderId == "m1" })
            let edited = try await Scanner.replanGroup(plan: result, groupId: second.id,
                info: MatchInfo(kind: "movie", id: 900012, title: "另一部作品", year: "2020"), drive: drive, tmdbProvider: provider)
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: [edited]).count, 3)
            XCTAssertFalse(edited.actions.contains { $0.isMovieCollectionMemberMove || $0.mediaKind == "collection" })
            XCTAssertEqual(Set(edited.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }.compactMap(\.fileId)), ["m0","m1","m2"])
        }
    }

    @MainActor
    func testGuangyaSeriesArchiveUsesFilmFoldersAfterPolicyRefresh() async throws {
        let fixture = GuangyaArchiveFixture()
        let films = [
            MatchInfo(kind: "movie", id: 1381967, title: "流浪地球：飞跃2020特别版", year: "2020"),
            MatchInfo(kind: "movie", id: 535167, title: "流浪地球", year: "2019", collectionId: 1073029, collectionName: "流浪地球（系列）"),
            MatchInfo(kind: "movie", id: 842675, title: "流浪地球 2", year: "2023", collectionId: 1073029, collectionName: "流浪地球（系列）")
        ]
        let root = PlanRoot(folderId: "series", name: "流浪🌏系列『双层杜比视界』", parentId: "")
        let tmdb = MockScannerTmdb(movies: Dictionary(uniqueKeysWithValues: films.map { ($0.title, $0) }),
                                   shows: [:], seasonCounts: [:], resolveMovieCollections: true)
        for secondTitle in ["流浪地球 2", "流浪地球2"] {
            let names = ["流浪地球：飞跃2020特别版 - Special Edition (2020) {tmdb-1381967}",
                         "流浪地球 (2019) {tmdb-535167}", "\(secondTitle) (2023) {tmdb-842675}"]
            var tree = fixture.tree()
            tree["series"] = films.indices.map { fixture.dir("m\($0)", names[$0], "series") }
            for i in films.indices {
                tree["m\(i)"] = [CloudEntry(fileId: "v\(i)", fileName: names[i] + " - 2160p.mkv",
                                           isDir: false, parentFileId: "m\(i)")]
            }
            let drive = ScanSnapshotDrive(fixture.drive(tree))
            try await drive.read(roots: [root])
            var raw = try await Scanner.scan(roots: [root], drive: drive, tmdbProvider: tmdb,
                globalPolicies: fixture.policies, planAdaptiveArchive: false, persistResult: false)
            raw = PolicyResolver.applyOverrides(to: raw, global: fixture.policies)
            raw.scanParents = await drive.captured().parents
            let result = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: fixture.policies, drive: drive)
            let cards = PreviewWorkspaceScope.cards(in: [result])
            XCTAssertEqual(cards.count, 2)
            let group = try XCTUnwrap(cards.first { $0.primary.group.kind == "collection" }?.primary.group)
            let moves = result.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }
            XCTAssertEqual(Set(moves.compactMap(\.fileId)), ["m0"])
            XCTAssertEqual(moves.count, 2)
            let mk = try XCTUnwrap(result.actions.first { $0.op == "mkdir" && $0.mediaKind == "collection" })
            XCTAssertEqual(mk.groupId, group.id)
            XCTAssertEqual(moves.first { $0.mediaKind == "collection" }?.sourceDirectoryRef, mk.id)
            XCTAssertEqual(Set(result.actions.filter(\.isMovieCollectionMemberMove).compactMap(\.fileId)), ["m1","m2"])
            XCTAssertEqual(LibraryDestination.previewDestinations(for: group, actions: result.actions).map(\.path),
                           ["/测试用归档目录/电影/" + mk.newName])
            XCTAssertFalse(result.actions.contains { $0.op == "rename" && $0.newName == mk.newName })
        }
    }

    @MainActor
    func testGuangyaTVVersionDirectoriesUseShowAsArchiveSource() async throws {
        let fixture = GuangyaArchiveFixture()
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let root = PlanRoot(folderId: "show", name: "人=鱼 (2026)[4K][WEB-DL][H265][10bit][60fps][DDP][FLAC] {tv tmdb-273119}", parentId: "")
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 18]])
        for loose in [false, true] {
            var tree = fixture.tree()
            tree[""] = [fixture.dir("show", root.name, ""), fixture.dir("archive", "测试用归档目录", "")]
            tree["show"] = [fixture.dir("normal", "Season 1 普码", "show"), fixture.dir("high", "Season 1 SDR 60fps 高码", "show")]
            tree["high"] = [CloudEntry(fileId: "extra", fileName: "人鱼.S01E01.2160p.HDR.mkv", isDir: false, parentFileId: "high")]
            if loose {
                tree["normal"] = [CloudEntry(fileId: "standard", fileName: "人鱼.S01E01.1080p.mkv", isDir: false, parentFileId: "normal")]
            }
            let parent = loose ? "show" : "normal"
            for i in 1...18 {
                tree[parent, default: []].append(CloudEntry(fileId: "ep\(i)", fileName: String(format: "S01E%02d.2026.2160p.60fps.WEB-DL.FLAC.10bits.H.265.mp4", i),
                                                           isDir: false, parentFileId: parent))
            }
            let plan = try await Scanner.scan(roots: [root], drive: fixture.drive(tree), tmdbProvider: tmdb,
                                              globalPolicies: fixture.policies, persistResult: false)
            let moves = plan.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }
            let report = await ScanCompletionReport.build(for: plan, peers: [], grouped: true)
            XCTAssertEqual(report.attention.map(\.badge), ["多版本"])
            XCTAssertTrue(report.covers.isEmpty)
            XCTAssertEqual(moves.compactMap(\.fileId), ["show"])
            XCTAssertEqual(moves.first?.parentId, "")
            XCTAssertEqual(moves.first?.destLabel, "测试用归档目录/剧集")
            XCTAssertEqual(moves.first?.selected, true)
            let scope = try ExecutionEngine.preparedExecution(plan: plan, actionIds: moves.map(\.id), appliedDirectoryIds: [])
            XCTAssertEqual(Set(scope.actionIds), Set(plan.actions.filter(AdaptiveDirectoryPlanner.isManagedArchiveAction).map(\.id)))
            XCTAssertFalse(plan.actions.contains { $0.op == "unmatched" })
            let seasonRenames = plan.actions.filter { $0.kind == "folder" && $0.op == "rename" && $0.season == 1 }
            XCTAssertEqual(seasonRenames.map(\.newName), ["Season 01"])
            XCTAssertEqual(Set(plan.actions.filter { $0.kind == "file" }.compactMap(\.fileId)).count, loose ? 20 : 19)
            XCTAssertEqual(plan.groups.count, 1)
            XCTAssertFalse(plan.actions.contains { $0.op == "delete" && $0.selected })
            XCTAssertTrue(ConflictDetector.detect(in: plan.actions).isEmpty)
        }
    }

    @MainActor
    func testGuangyaManualCorrectionsRebuildOneShowFromSplitVersionCards() async throws {
        let fixture = GuangyaArchiveFixture()
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let root = PlanRoot(folderId: "show", name: "人=鱼 (2026) {tv tmdb-273119}", parentId: "")
        let tmdb = MockScannerTmdb(movies: [:], shows: [
            "人鱼": show, "普码": MatchInfo(kind: "tv", id: 321623, title: "度假季"),
            "高码": MatchInfo(kind: "tv", id: 325270, title: "Mermaids to Lovers")
        ], seasonCounts: [show.id: [1: 22]])
        var tree = fixture.tree()
        tree[""] = [fixture.dir("show", root.name, ""), fixture.dir("archive", "测试用归档目录", "")]
        tree["show"] = [fixture.dir("normal", "Season 1 普码", "show"), fixture.dir("high", "Season 1 SDR 60fps 高码", "show")]
        for (parent, quality, count) in [("show", "2160p.60fps", 19), ("normal", "1080p", 22), ("high", "2160p.HDR", 22)] {
            for i in 1...count {
                let name = parent == "show" && i == 19 ? "S01E01.720p.mkv" : String(format: "S01E%02d.", i) + quality + ".mkv"
                tree[parent, default: []].append(CloudEntry(fileId: "\(parent)-\(i)", fileName: name, isDir: false, parentFileId: parent))
            }
        }
        let drive = fixture.drive(tree)
        // 先按普通容器扫描，模拟旧版本拆散的作品，再还原扫描根的原始名称和父链。
        let old = try await Scanner.scan(roots: [.init(folderId: "show", name: "人鱼", parentId: "")],
            drive: drive, tmdbProvider: tmdb, globalPolicies: fixture.policies, persistResult: false)
        var plan = ScrapePlan(id: old.id, accountId: old.accountId, provider: old.provider, createdAt: old.createdAt,
            roots: [root], groups: old.groups, actions: old.actions, flags: old.flags)
        plan.policySnapshot = old.policySnapshot
        plan.scanParents = ["normal": "show", "high": "show", "show": ""]
        plan.scanListings = tree
        plan.scanBinding = drive.approvalBinding
        let normal = try XCTUnwrap(plan.groups.first { $0.folderId == "normal" })
        let high = try XCTUnwrap(plan.groups.first { $0.folderId == "high" })
        XCTAssertEqual(normal.tmdbId, 321623)
        XCTAssertEqual(high.tmdbId, 325270)
        plan = try await Scanner.replanGroup(plan: plan, groupId: normal.id, info: show, drive: drive, tmdbProvider: tmdb)
        XCTAssertTrue(plan.groups.contains { $0.tmdbId == 325270 })
        var held = plan
        let move = try XCTUnwrap(held.actions.firstIndex { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && $0.fileId == "normal" })
        held.actions[move].selected = false
        let separate = try await Scanner.replanGroup(plan: held, groupId: high.id, info: show, drive: drive, tmdbProvider: tmdb)
        XCTAssertFalse(separate.actions.contains { $0.fileId == "show" && $0.op == "move" })
        let result = try await Scanner.replanGroup(plan: plan, groupId: high.id, info: show, drive: drive, tmdbProvider: tmdb)
        XCTAssertEqual(result.groups.count, 1)
        let group = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(group.folderId, "show")
        XCTAssertEqual(group.tmdbId, show.id)
        XCTAssertEqual(group.confidence, "手动")
        let files = result.manualMatchActions(groupId: group.id)
        XCTAssertEqual(Set(files.compactMap(\.fileId)).count, 63)
        XCTAssertEqual(Set(files.compactMap(\.episode)), Set(1...22))
        XCTAssertEqual(result.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && $0.selected }.compactMap(\.fileId), ["show"])
        XCTAssertFalse(result.actions.contains { $0.op == "unmatched" })
        XCTAssertTrue(ConflictDetector.detect(in: result.actions).isEmpty)
    }

    func testGuangyaVersionSeasonDoesNotAbsorbOtherTitles() async throws {
        let fixture = GuangyaArchiveFixture()
        let root = fixture.dir("show", "人鱼 (2026) {tv tmdb-273119}", "")
        let children = [fixture.dir("normal", "Season 1 普码", "show"), fixture.dir("high", "Season 1 SDR 60fps 高码", "show")]
        let other = CloudEntry(fileId: "other", fileName: "另一部剧.S01E01 {tv tmdb-888}.mkv", isDir: false, parentFileId: "high")
        let role = try await ScannerTreeEngine.classify(dir: root, kids: children) { id in
            id == "high" ? [other] : []
        }
        XCTAssertEqual(role, .container)
        let film = CloudEntry(fileId: "film", fileName: "另一部电影.mkv", isDir: false, parentFileId: "show")
        let looseFilm = try await ScannerTreeEngine.classify(dir: root, kids: children + [film]) { _ in [] }
        XCTAssertEqual(looseFilm, .container)
        let mixed = try await ScannerTreeEngine.classify(dir: root, kids: children + [fixture.dir("movie", "其他电影", "show")]) { _ in [] }
        XCTAssertEqual(mixed, .container)
        XCTAssertNil(ScannerTreeEngine.seasonOfDir("Season 1 普码"))
    }

    @MainActor
    func testGuangyaExistingMovieFoldersArchiveFromRealScanner() async throws {
        let fixture = GuangyaArchiveFixture()
        for (merge, existingCategory) in [(true, true), (true, false), (false, true)] {
            let plan = try await fixture.scan(categoryExists: existingCategory, merge: merge)
            XCTAssertNil(plan.scanListings, "早期规划不能依赖提交后才保存的列表")
            let groups = plan.groups.filter { $0.kind != "unmatched" }
            XCTAssertEqual(groups.count, 3)
            let cards = PreviewWorkspaceScope.cards(in: [plan])
            XCTAssertEqual(cards.count, merge ? 1 : 3)
            XCTAssertEqual(cards.first?.primary.group.kind, merge ? "collection" : "movie")
            XCTAssertEqual(cards.first?.sources.count, merge ? 3 : 1)
            XCTAssertEqual(PreviewWorkspaceScope.Results([plan]).readyCards.count, cards.count)
            let moves = plan.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }
            let members = plan.actions.filter(\.isMovieCollectionMemberMove)
            let categories = plan.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir }
            XCTAssertEqual(categories.count, existingCategory ? 0 : 1)
            XCTAssertTrue(moves.allSatisfy { $0.archiveTargetAccountId == fixture.account && $0.destLabel == "测试用归档目录/电影" })
            if existingCategory {
                XCTAssertTrue(moves.allSatisfy { $0.destParentId == "movies" && $0.destRef == nil })
            } else {
                let dir = try XCTUnwrap(categories.first)
                XCTAssertTrue(moves.allSatisfy { $0.destRef == dir.id && $0.destParentId == nil })
            }
            let paths = Set(groups.flatMap { LibraryDestination.previewDestinations(for: $0, actions: plan.actions).map(\.path) })
            if merge {
                let mk = try XCTUnwrap(plan.actions.first { $0.op == "mkdir" && $0.mediaKind == "collection" })
                XCTAssertEqual(mk.parentId, "series")
                XCTAssertEqual(Set(members.compactMap(\.fileId)), ["m0", "m1", "m2"])
                XCTAssertTrue(members.allSatisfy { $0.destRef == mk.id && $0.parentId == "series" })
                XCTAssertEqual(moves.map(\.sourceDirectoryRef), [mk.id])
                XCTAssertEqual(paths, ["/测试用归档目录/电影/" + mk.newName])
                let card = try XCTUnwrap(cards.first)
                let related = card.sources.filter { $0.id != card.id }.map { WorkDetailInput.Source(id: $0.id, plan: plan) }
                let input = WorkDetailInput(primary: .init(id: card.id, plan: plan), related: related,
                    group: card.primary.group, imageQuality: .standard, posterURL: nil)
                let snapshot = await input.prepare()
                XCTAssertEqual(snapshot?.collectionArchive?.wholeCollectionPaths, paths)
                XCTAssertEqual(snapshot?.folderPlan.name, mk.newName)
                XCTAssertEqual(snapshot?.folderPlan.rows.count, 3)
                var cleared = input
                cleared.showManagedArchive = false
                let hidden = await cleared.prepare()
                XCTAssertEqual(hidden?.collectionArchive?.hasDestinations, false)
                let deps = PlanSelection.dependencies(try XCTUnwrap(moves.first), all: plan.actions)
                XCTAssertEqual(Set(deps.map(\.id)), Set([mk.id] + categories.map(\.id)))
            } else {
                XCTAssertTrue(members.isEmpty)
                XCTAssertFalse(plan.actions.contains { $0.mediaKind == "collection" })
                XCTAssertEqual(Set(moves.compactMap(\.fileId)), ["m0","m1","m2"])
                XCTAssertEqual(paths, Set(fixture.names.map { "/测试用归档目录/电影/" + $0 }))
            }
        }
    }

    @MainActor
    func testGuangyaFlatMovieCollectionStillCreatesPerFilmFolders() async throws {
        let fixture = GuangyaArchiveFixture()
        let plan = try await fixture.scan(flat: true)
        let dirs = plan.actions.filter { $0.op == "mkdir" && $0.mediaKind == "movie" }
        XCTAssertEqual(Set(dirs.map(\.newName)), Set(fixture.names))
        XCTAssertTrue(dirs.allSatisfy { $0.parentId == "series" && $0.archiveTargetAccountId == nil })
        let moves = plan.actions.filter { $0.op == "move" && $0.kind == "file" }
        XCTAssertEqual(Set(moves.compactMap(\.fileId)), ["v0", "v1", "v2"])
        XCTAssertEqual(Set(moves.compactMap(\.destRef)), Set(dirs.map(\.id)))
        XCTAssertEqual(Set(plan.actions.filter(\.isMovieCollectionMemberMove).compactMap(\.sourceDirectoryRef)), Set(dirs.map(\.id)))
        XCTAssertEqual(plan.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }.count, 1)
        XCTAssertFalse(plan.actions.contains { $0.op == "move" && $0.fileId == "series" })
    }

    @MainActor
    func testGuangyaArchiveCanCombineReusedAndNewlyPlannedMovieFolders() async throws {
        let fixture = GuangyaArchiveFixture()
        var raw = try await fixture.scan(flat: true, merge: false, archive: false)
        restoreLegacyMovieFolder(&raw, root: fixture.source)
        raw.groups[0].kind = "collection"
        let primary = raw.groups[0]
        let oldMkdir = try XCTUnwrap(raw.actions.first { $0.op == "mkdir" && $0.tmdbId == fixture.films[0].id })
        let content = try XCTUnwrap(raw.actions.first { $0.fileId == "v0" && ($0.op == "rename" || $0.op == "skip") })
        raw.actions.removeAll { $0.destRef == oldMkdir.id || $0.id == oldMkdir.id || $0.fileId == "v0" }
        raw.actions.append(PlanAction(id: "already-in-movie-folder", op: "rename", groupId: primary.id, fileId: "v0",
            parentId: "m0", oldName: content.oldName, newName: content.newName, destParentId: nil, destRef: nil,
            kind: "file", mediaKind: "movie", tmdbId: fixture.films[0].id, season: nil, episode: nil,
            artworkUrl: nil, selected: true, done: false, error: nil, note: nil))
        var tree = fixture.tree(flat: true)
        tree["series"]?.removeAll { $0.fileId == "v0" }
        tree["series"]?.append(fixture.dir("m0", fixture.names[0], "series"))
        tree["m0"] = [.init(fileId: "v0", fileName: content.oldName, isDir: false, parentFileId: "m0")]
        let applied = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: fixture.policies, drive: fixture.drive(tree))
        XCTAssertEqual(applied.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }.compactMap(\.fileId), ["m0"])
        XCTAssertEqual(applied.actions.filter { $0.op == "mkdir" && $0.destParentId == "movies" }.count, 2)
        XCTAssertEqual(LibraryDestination.previewDestinations(for: primary, actions: applied.actions).count, 3)
        XCTAssertFalse(applied.actions.contains { $0.op == "move" && $0.fileId == "series" })
    }

    @MainActor
    func testGuangyaMovieFolderArchiveBlocksUnverifiedConflictAndWrongAccount() async throws {
        let fixture = GuangyaArchiveFixture()
        // 旧版已将所有成员压入一个组，仍应对每个源目录做归属检查。
        var raw = try await fixture.scan(merge: false, archive: false)
        var legacy = try XCTUnwrap(raw.groups.first)
        legacy.kind = "collection"
        for i in raw.actions.indices { raw.actions[i].groupId = legacy.id }
        legacy.actionIds = raw.actions.map(\.id)
        raw.groups = [legacy]
        raw.scanBinding = "fixture-endpoint"
        var tree = fixture.tree()
        tree["m1"]?.append(.init(fileId: "unknown", fileName: "未识别的别部影片.mkv", isDir: false, parentFileId: "m1"))
        tree["movies"] = [fixture.dir("differentID", fixture.names[2], "movies")]
        let result = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: fixture.policies, drive: fixture.drive(tree))
        XCTAssertEqual(result.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove }.compactMap(\.fileId), ["m0"])
        let group = try XCTUnwrap(result.groups.first { $0.kind == "collection" })
        let card = LibraryDestination.cardPreview(for: group, actions: result.actions, plan: result,
            showManagedArchive: true, currentArchiveConfigured: true)
        XCTAssertEqual(card.paths, ["/测试用归档目录/电影/" + fixture.names[0]])
        XCTAssertTrue(card.status?.contains("部分电影留在原处") == true)
        XCTAssertTrue(card.status?.contains("同名") == true)
        for other in [fixture.drive(tree, accountId: "other-account"), fixture.drive(tree, kind: .p123),
                      fixture.drive(tree, binding: "other-endpoint")] {
            let blocked = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: fixture.policies, drive: other)
            XCTAssertFalse(blocked.actions.contains(where: AdaptiveDirectoryPlanner.isManagedArchiveAction))
        }
        // 已在分类里的相同对象是原位；不移动外层，也不追加一层合集名。
        tree = fixture.tree()
        tree["series"] = []
        tree["movies"] = fixture.names.enumerated().map { fixture.dir("m\($0.offset)", $0.element, "movies") }
        let there = await AdaptiveDirectoryPlanner.apply(plan: raw, policies: fixture.policies, drive: fixture.drive(tree))
        XCTAssertFalse(there.actions.contains(where: AdaptiveDirectoryPlanner.isManagedArchiveAction))
        let collection = try XCTUnwrap(there.groups.first { $0.kind == "collection" })
        XCTAssertEqual(collection.archiveScanStatus, .alreadyInLibrary(parentPath: "测试用归档目录/电影"))
        XCTAssertEqual(LibraryDestination.existingArchivePath(for: collection, actions: there.actions, plan: there),
                       "/测试用归档目录/电影")
    }

    @MainActor
    func testGuangyaArchiveRootParentRequiresActualFolderMembership() async throws {
        let fixture = GuangyaArchiveFixture()
        let raw = try await fixture.scan(merge: false, archive: false)
        let group = try XCTUnwrap(raw.groups.first { $0.folderId == "m0" })
        var plan = ScrapePlan(id: raw.id, accountId: raw.accountId, provider: raw.provider, createdAt: raw.createdAt,
            roots: [.init(folderId: "m0", name: group.folderName, parentId: "")],
            groups: [group], actions: raw.actions.filter { $0.groupId == group.id }, flags: [])
        plan.scanParents = ["m0": ""]
        var tree = fixture.tree()
        tree["series"]?.removeAll { $0.fileId == "m0" }
        let unknown = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: fixture.policies, drive: fixture.drive(tree))
        XCTAssertEqual(unknown.groups.first?.archiveScanStatus, .skipped("无法确认源目录位置"))
        XCTAssertFalse(unknown.actions.contains { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        tree[""]?.append(fixture.dir("m0", group.folderName, ""))
        let good = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: fixture.policies, drive: fixture.drive(tree))
        let move = try XCTUnwrap(good.actions.first { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove })
        XCTAssertEqual(move.fileId, "m0")
        XCTAssertEqual(move.parentId, "")
        XCTAssertEqual(move.destParentId, "movies")
    }

    // MARK: - Mock CloudDrive & Mock ScannerTmdbProvider

    private final class MockScrapeDrive: CloudDrive, @unchecked Sendable {
        let approvalBinding: String
        let kind: ProviderKind
        let accountId: String
        var rootId: String { kind.rootId }
        let isLanEndpoint: Bool = false
        let trashSupport: TrashSupport = .recycle

        private let tree: [String: [CloudEntry]]
        private let parents: [String: String]

        init(tree: [String: [CloudEntry]], accountId: String = "mock-scrape-acct", parents: [String: String] = [:],
             kind: ProviderKind = .p123, binding: String = "") {
            self.approvalBinding = binding
            self.kind = kind
            self.tree = tree
            self.accountId = accountId
            self.parents = parents
        }

        func list(folderId: String) async throws -> [CloudEntry] {
            tree[folderId] ?? []
        }
        func parentIdOf(fileId: String) async throws -> String? { parents[fileId] }

        func rename(fileId: String, newName: String) async throws -> String { fileId }
        func mkdir(parentId: String, name: String) async throws -> String { "dir_\(parentId)_\(name)" }
        func move(fileId: String, destParentId: String) async throws -> String { fileId }
        func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt { .created(fileId: "up_\(name)") }
        func trash(fileId: String) async throws -> String { "ok" }
    }

    private struct MockScannerTmdb: ScannerTmdbProvider {
        let movies: [String: MatchInfo]
        var shows: [String: MatchInfo]
        let seasonCounts: [Int: [Int: Int]]
        var seasonRows: [ManualSeason] = []
        var parts: [MatchInfo] = []
        func seasons(showId: Int) async -> [ManualSeason] { seasonRows }
        func collectionParts(collectionId: Int) async -> [MatchInfo] { parts }

        var airings: [EpisodeMeta] = []
        var translations: [String: String] = [:]
        var resolveMovieCollections = false
        var positions: [Int: Int] = [:]
        func collectionPosition(movieId: Int, collectionId: Int) async -> Int? { positions[movieId] }
        func titleTranslations(kind: String, id: Int) async -> [String: String] { translations }

        func varietyEpisodes(showId: Int, season: Int) async -> [EpisodeMeta] {
            airings.filter { $0.seasonNumber == season }
        }

        func show(names: [String], fixedId: Int?) async -> (MatchInfo?, Int) {
            if let fixedId, let hit = shows.values.first(where: { $0.id == fixedId }) { return (hit, -1) }
            for (idx, n) in names.enumerated() {
                let lower = n.lowercased()
                if let hit = shows.first(where: { lower.contains($0.key.lowercased()) })?.value {
                    return (hit, idx)
                }
            }
            return (nil, -1)
        }

        func movie(stem: String, fallbackNames: [String], fallbackId: Int?) async -> MatchInfo? {
            if let fallbackId, let hit = movies.values.first(where: { $0.id == fallbackId }) { return hit }
            for n in [stem] + fallbackNames {
                let lower = n.lowercased()
                if let hit = movies.first(where: { lower.contains($0.key.lowercased()) })?.value {
                    return hit
                }
            }
            return nil
        }

        func movieInfo(id: Int) async -> MatchInfo? {
            movies.values.first(where: { $0.id == id })
        }

        func collectionOf(movieId: Int) async -> (Int, String)? {
            guard resolveMovieCollections, let film = await movieInfo(id: movieId),
                  let id = film.collectionId, let name = film.collectionName else { return nil }
            return (id, name)
        }
        func collectionPosterOf(movieId: Int, collectionId: Int) async -> String? { nil }
        func seasonCounts(showId: Int) async -> [Int: Int] { seasonCounts[showId] ?? [:] }
        var groupMapping: [EpisodeMapping.Episode: EpisodeMapping.Episode] = [:]
        func episodeGroupMap(groupId: String) async -> [EpisodeMapping.Episode: EpisodeMapping.Episode] { groupMapping }
    }

    // MARK: - 1. PlanStore 原子读写、绑定键与安全校验

    func testPlanStoreAtomicSaveLoadAndBindingValidation() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("plan_store_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = PlanStore(plansDir: tmpDir)
        let plan = makeSamplePlan()

        let savedUrl = try store.save(plan, name: "scrape_test.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedUrl.path))

        let loaded = try store.loadNamed("scrape_test.json")
        XCTAssertEqual(loaded.id, plan.id)
        XCTAssertEqual(loaded.groups.count, plan.groups.count)
        XCTAssertEqual(loaded.actions.count, plan.actions.count)

        let key1 = store.key(plan)
        let key2 = store.key(loaded)
        XCTAssertEqual(key1, key2)
        XCTAssertEqual(key1.count, 64)

        // forTask 账号不匹配应拒绝
        XCTAssertThrowsError(try store.forTask(
            planName: "scrape_test.json",
            expectedAccountId: "other-account",
            expectedPlanKey: key1,
            actionIds: ["a1"]
        ))

        // forTask 合法绑定应返回筛选后的计划
        let scoped = try store.forTask(
            planName: "scrape_test.json",
            expectedAccountId: plan.accountId,
            expectedPlanKey: key1,
            actionIds: ["a1"]
        )
        XCTAssertEqual(scoped.actions.map(\.id), ["a1", "a2"])
    }

    // MARK: - 2. ScannerTreeEngine 分类、旧产物检测与 M10 holderOf 守卫

    func testScannerTreeClassifyAndHolderOfGuard() {
        XCTAssertEqual(ScannerTreeEngine.seasonOfDir("Season 02"), 2)
        XCTAssertEqual(ScannerTreeEngine.seasonOfDir("Specials"), 0)
        XCTAssertEqual(ScannerTreeEngine.seasonOfDir("第3季"), 3)
        XCTAssertTrue(ScannerTreeEngine.ignoredDir("@eaDir"))
        XCTAssertTrue(ScannerTreeEngine.isCategoryDir("电影"))

        let items = [
            CloudEntry(fileId: "1", fileName: "movie.nfo", isDir: false, size: 100),
            CloudEntry(fileId: "2", fileName: "tvshow.nfo", isDir: false, size: 100),
            CloudEntry(fileId: "3", fileName: "Movie.mkv", isDir: false, size: 1_000_000),
        ]
        let stale = ScannerTreeEngine.staleArtifacts(items: items, newKind: "tv", matchChanged: true)
        XCTAssertTrue(stale.contains(where: { $0.fileName == "movie.nfo" }))
        XCTAssertFalse(stale.contains(where: { $0.fileName == "Movie.mkv" }))

        // M10 holderOf 守卫
        final class Node {
            let name: String
            weak var parent: Node?
            init(_ name: String, parent: Node? = nil) { self.name = name; self.parent = parent }
        }
        let root = Node("root")
        let child = Node("child", parent: root)
        let grand = Node("grand", parent: child)
        let holderRoot = ScannerTreeEngine.holderOf(node: root, root: root, parent: { (n: Node) in n.parent })
        let holderChild = ScannerTreeEngine.holderOf(node: child, root: root, parent: { (n: Node) in n.parent })
        let holderGrand = ScannerTreeEngine.holderOf(node: grand, root: root, parent: { (n: Node) in n.parent })
        XCTAssertNil(holderRoot)
        XCTAssertTrue(holderChild === child)
        XCTAssertTrue(holderGrand === child)
    }

    // MARK: - 3. EpisodeStrategyMapper 四种集序策略

    func testEpisodeStrategyMapperAllStrategies() throws {
        let eps = [
            EpisodeMapping.EpisodeKey(season: 1, episode: 1),
            EpisodeMapping.EpisodeKey(season: 1, episode: 13),
        ]
        let counts = [1: 12, 2: 12]

        let orig = try EpisodeStrategyMapper.map(strategy: .original, episodes: eps, seasonCounts: counts)
        XCTAssertEqual(orig, eps)

        let splitSeq = try EpisodeStrategyMapper.map(strategy: .splitSequential, episodes: eps, seasonCounts: counts)
        XCTAssertEqual(splitSeq[0], EpisodeMapping.EpisodeKey(season: 1, episode: 1))
        XCTAssertEqual(splitSeq[1], EpisodeMapping.EpisodeKey(season: 2, episode: 1))

        let splitAbs = try EpisodeStrategyMapper.map(strategy: .splitAbsolute, episodes: eps, seasonCounts: counts)
        XCTAssertEqual(splitAbs[1], EpisodeMapping.EpisodeKey(season: 2, episode: 13))

        let twoSeason = [
            EpisodeMapping.EpisodeKey(season: 1, episode: 1),
            EpisodeMapping.EpisodeKey(season: 2, episode: 1),
        ]
        let merged = try EpisodeStrategyMapper.map(strategy: .merge, episodes: twoSeason, seasonCounts: counts)
        XCTAssertEqual(merged[1], EpisodeMapping.EpisodeKey(season: 1, episode: 13))
    }

    // MARK: - 4. PlanSelection、PreviewTwoRowFilter 与 LibraryTarget 重叠检测

    func testPlanSelectionAndPreviewFilters() {
        var plan = makeSamplePlan()
        XCTAssertEqual(PlanSelection.groupState(plan: plan, groupId: "g1"), .all)

        plan = PlanSelection.set(plan: plan, ids: ["a1"], on: false)
        XCTAssertEqual(PlanSelection.groupState(plan: plan, groupId: "g1"), .some)

        plan = PlanSelection.setAll(plan: plan, on: false)
        XCTAssertEqual(PlanSelection.selectedIds(plan: plan).count, 0)

        let agg = PreviewTwoRowFilter.aggregate(plan: plan, state: PreviewTwoRowFilter.State())
        XCTAssertEqual(agg.statusCount(.all), plan.actions.count)

        let sections = PreviewSectionGrouping.sections(plan: plan, groups: plan.groups, bySource: false)
        XCTAssertFalse(sections.isEmpty)

        // LibraryTarget 路径重叠检测
        let t1 = LibraryTarget(accountId: "a1", folderId: "/Movies", path: "/Movies")
        let t2 = LibraryTarget(accountId: "a1", folderId: "/Movies/SciFi", path: "/Movies/SciFi", parentId: "/Movies", ancestors: ["/Movies"])
        XCTAssertTrue(LibraryTargets.overlap([t1, t2]))
    }

    // MARK: - 5. 模拟云盘端到端 Scanner.scan 与 Scanner.replanGroup

    @MainActor
    func testFirstMovieAppearsWhileNextDirectoryIsStillReading() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = PlanAndTaskStore(storageURL: storage)
        let movie = CloudEntry(fileId: "m", fileName: "First.2020.mkv", isDir: false, size: 100, parentFileId: "a")
        let folders = [CloudEntry(fileId: "a", fileName: "First (2020)", isDir: true, parentFileId: "0"),
                       CloudEntry(fileId: "b", fileName: "Movies", isDir: true, parentFileId: "0")]
        let drive = IncrementalCountingDrive(["0": folders, "a": [movie], "b": []], kind: .p123)
        let provider = MockScannerTmdb(movies: ["first": MatchInfo(kind: "movie", id: 123, title: "First")],
                                       shows: [:], seasonCounts: [:])
        let gate = ScanPauseGate()
        gate.pause()
        let blocked = expectation(description: "reading second directory")
        let matched = expectation(description: "first work in preview")
        drive.beforeRead = { id in
            if id == "b" {
                blocked.fulfill()
                try await gate.waitIfPaused()
            }
        }
        var events: [ScanStageProgress] = []
        var titles: [String] = []
        let scan = Task {
            try await ScanPlanUpdater.scan(roots: [], drive: drive, store: store, tmdbProvider: provider,
                preflightTmdb: false, onStageProgress: { events.append($0) }, onRecognition: { work in
                    titles.append(work.title)
                    matched.fulfill()
                })
        }
        defer { scan.cancel(); gate.resume() }
        await fulfillment(of: [blocked, matched], timeout: 5)
        XCTAssertEqual(titles, ["First"])
        XCTAssertFalse(events.contains { $0.stage == .reading && $0.isComplete })
        XCTAssertTrue(store.plans.isEmpty)
        gate.resume()
        _ = try await completedScan(scan)
        XCTAssertEqual(drive.reads, ["0", "a", "b"])
        XCTAssertEqual(titles, ["First"])
        XCTAssertEqual(store.plans.count, 1)
    }

    @MainActor
    func testScanStageProgressCountsActualReadsAndFinishesAfterCommit() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = PlanAndTaskStore(storageURL: storage)
        let show = CloudEntry(fileId: "show", fileName: "Show", isDir: true, parentFileId: "0")
        let episodes = (1...3).map {
            CloudEntry(fileId: "e\($0)", fileName: "Show.S01E0\($0).mkv", isDir: false, size: 100, parentFileId: "show")
        }
        let drive = IncrementalCountingDrive(["0": [show], "show": episodes], kind: .p123)
        let provider = MockScannerTmdb(movies: [:], shows: ["show": MatchInfo(kind: "tv", id: 777, title: "Show")],
                                      seasonCounts: [777: [1: episodes.count]])
        var events: [ScanStageProgress] = []
        var rows: [(title: String, files: Int)] = []
        _ = try await ScanPlanUpdater.scan(roots: [], drive: drive, store: store, tmdbProvider: provider,
            preflightTmdb: false, onStageProgress: { progress in
                events.append(progress)
                if progress.stage == .checking && progress.isComplete {
                    XCTAssertEqual(store.plans.first?.accountId, drive.accountId)
                }
            }, onResults: { rows += $0.map { ($0.title, $0.files) } })

        XCTAssertEqual(rows.map(\.title), ["Show"])
        XCTAssertEqual(rows.map(\.files), [episodes.count])
        let reads = events.filter { $0.stage == .reading }
        let recognition = events.filter { $0.stage == .recognizing }
        let checks = events.filter { $0.stage == .checking }
        XCTAssertEqual(Array(events.suffix(checks.count)), checks)
        XCTAssertTrue(reads.last?.isComplete == true && recognition.last?.isComplete == true)
        for stage in [reads, recognition, checks] {
            XCTAssertEqual(stage.last?.isComplete, true)
            XCTAssertEqual(stage.last?.completed, stage.last?.total)
            XCTAssertFalse(stage.dropLast().contains(where: \.isComplete))
            XCTAssertEqual(stage.map(\.completed), stage.map(\.completed).sorted())
        }
        XCTAssertEqual(drive.reads, ["0", "show"], "进度统计应复用扫描快照")
        XCTAssertTrue(reads.dropLast().contains { $0.completed > 0 })
        XCTAssertTrue(reads.dropLast().allSatisfy { $0.total == nil })
        XCTAssertEqual(reads.last?.completed, drive.reads.count)
        XCTAssertEqual(recognition.compactMap(\.total).first, episodes.count)
        XCTAssertEqual(recognition.last?.completed, episodes.count)
        XCTAssertTrue(checks.dropLast().contains { $0.completed > 0 })
    }

    @MainActor
    func testScanStageProgressDoesNotFinishWhenCommitFails() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        try Data("not-a-directory".utf8).write(to: storage)
        let store = PlanAndTaskStore(storageURL: storage)
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        var events: [ScanStageProgress] = []
        do {
            _ = try await ScanPlanUpdater.scan(roots: [], drive: MockScrapeDrive(tree: [:]), store: store,
                tmdbProvider: provider, preflightTmdb: false, onStageProgress: { events.append($0) })
            XCTFail("计划存储目录不可用时不能提交")
        } catch {
            let check = try XCTUnwrap(events.last)
            XCTAssertEqual(check.stage, .checking)
            XCTAssertFalse(events.contains { $0.stage == .checking && $0.isComplete })
            XCTAssertLessThan(check.completed, try XCTUnwrap(check.total))
            XCTAssertTrue(store.plans.isEmpty)
        }
    }

    private actor PreviewGateTmdb: ScannerTmdbProvider {
        let secondStarted: XCTestExpectation
        private var gate: CheckedContinuation<Void, Never>?
        private var released = false

        init(secondStarted: XCTestExpectation) { self.secondStarted = secondStarted }

        func movie(stem: String, fallbackNames: [String], fallbackId: Int?) async -> MatchInfo? {
            let second = stem.contains("Second")
            if second && !released {
                await withCheckedContinuation { departure in
                    gate = departure
                    secondStarted.fulfill()
                }
            }
            return MatchInfo(kind: "movie", id: second ? 2 : 1, title: second ? "Second" : "First", year: "2020")
        }

        func release() {
            released = true
            gate?.resume()
            gate = nil
        }

        func show(names: [String], fixedId: Int?) async -> (MatchInfo?, Int) { (nil, -1) }
        func movieInfo(id: Int) async -> MatchInfo? { nil }
        func collectionOf(movieId: Int) async -> (Int, String)? { nil }
        func seasonCounts(showId: Int) async -> [Int: Int] { [:] }
        func episodeGroupMap(groupId: String) async -> [EpisodeMapping.Episode: EpisodeMapping.Episode] { [:] }
    }

    @MainActor
    private func waitForScanPause(_ gate: ScanPauseGate, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !gate.hasWaiters && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(gate.hasWaiters, "扫描未在检查点挂起", file: file, line: line)
    }

    @MainActor
    private func completedScan(_ scan: Task<ScrapePlan, Error>) async throws -> ScrapePlan {
        let finished = expectation(description: "扫描应在继续或取消后结束")
        var result: Result<ScrapePlan, Error>?
        Task {
            result = await scan.result
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 3)
        if result == nil { scan.cancel() }
        return try XCTUnwrap(result).get()
    }

    @MainActor
    func testCancellingPausedScanStopsDirectoryReadsAndReleasesAccount() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = PlanAndTaskStore(storageURL: storage)
        let child = CloudEntry(fileId: "child", fileName: "Movies", isDir: true, parentFileId: "0")
        let drive = IncrementalCountingDrive(["0": [child], "child": []], kind: .p123)
        let provider = MockScannerTmdb(movies: [:], shows: [:], seasonCounts: [:])
        let gate = ScanPauseGate()
        var events: [ScanStageProgress] = []
        let scan = Task {
            try await ScanPlanUpdater.scan(roots: [], drive: drive, store: store, tmdbProvider: provider,
                preflightTmdb: false, pauseGate: gate, onStageProgress: { progress in
                    events.append(progress)
                    if progress.stage == .reading && progress.completed == 1 { gate.pause() }
                })
        }
        defer { scan.cancel(); gate.resume() }
        await waitForScanPause(gate)
        let paused = events
        scan.cancel()
        do {
            _ = try await completedScan(scan)
            XCTFail("取消后不能提交")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(gate.hasWaiters)
        XCTAssertEqual(drive.reads, ["0"])
        XCTAssertEqual(events, paused)
        XCTAssertTrue(store.plans.isEmpty)
        XCTAssertTrue(PlanAndTaskStore(storageURL: storage).plans.isEmpty)
        _ = try await completedScan(Task {
            try await ScanPlanUpdater.scan(roots: [], drive: drive, store: store, tmdbProvider: provider, preflightTmdb: false)
        })
        XCTAssertEqual(drive.reads, ["0", "0", "child"])
    }

    @MainActor
    func testPausedScanRetainsLivePreviewAndResumesWithoutBlockingAnotherAccount() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = PlanAndTaskStore(storageURL: storage)
        let original = makeSamplePlan()
        store.savePlan(original)
        let files = ["First", "Second"].map {
            CloudEntry(fileId: $0, fileName: "\($0).2020.mkv", isDir: false, size: 10, parentFileId: "0")
        }
        let drive = MockScrapeDrive(tree: ["0": files], accountId: original.accountId)
        let secondStarted = expectation(description: "第二部电影识别中")
        let provider = PreviewGateTmdb(secondStarted: secondStarted)
        let gate = ScanPauseGate()
        var titles: [String] = []
        var events: [ScanStageProgress] = []
        let scan = Task {
            try await ScanPlanUpdater.scan(roots: [], drive: drive, store: store, tmdbProvider: provider,
                preflightTmdb: false, pauseGate: gate, onStageProgress: { progress in
                    events.append(progress)
                    if progress.stage == .checking && progress.completed + 1 == progress.total { gate.pause() }
                }, onRecognition: { titles.append($0.title) })
        }
        defer { scan.cancel(); gate.resume() }
        await fulfillment(of: [secondStarted], timeout: 3)
        let paused = events
        gate.pause()
        await provider.release()
        await waitForScanPause(gate)
        let other = MockScrapeDrive(tree: ["0": [files[0]]], accountId: "other")
        let otherPlan = try await completedScan(Task {
            try await ScanPlanUpdater.scan(roots: [], drive: other, store: store, tmdbProvider: provider, preflightTmdb: false)
        })
        XCTAssertEqual(titles, ["First"])
        XCTAssertEqual(events, paused, "暂停期间返回的识别结果不能提前推进进度")
        XCTAssertEqual(store.plans.first { $0.id == original.id }, original)

        gate.resume()
        await waitForScanPause(gate)
        XCTAssertEqual(titles, ["First", "Second"])
        XCTAssertEqual(events.last?.stage, .checking)
        XCTAssertEqual(events.last?.isComplete, false)
        XCTAssertEqual(PlanAndTaskStore(storageURL: storage).plans.first { $0.id == original.id }, original)
        gate.resume()
        let committed = try await completedScan(scan)
        XCTAssertEqual(titles, ["First", "Second"])
        XCTAssertEqual(events.filter { $0.stage == .checking && $0.isComplete }.count, 1)
        XCTAssertEqual(committed.groups.map(\.title), titles)
        XCTAssertEqual(store.plans.first { $0.id == original.id }, committed)
        XCTAssertEqual(store.plans.first { $0.accountId == other.accountId }, otherPlan)
    }

    @MainActor
    func testResumingScanAtCommitRechecksPlanEditedWhilePaused() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = PlanAndTaskStore(storageURL: storage)
        var existing = makeSamplePlan()
        store.savePlan(existing)
        let drive = MockScrapeDrive(tree: [:], accountId: existing.accountId)
        let gate = ScanPauseGate()
        let scan = Task {
            try await ScanPlanUpdater.scan(roots: [], drive: drive, store: store, preflightTmdb: false,
                pauseGate: gate, onStageProgress: { progress in
                    if progress.stage == .checking && progress.completed + 1 == progress.total { gate.pause() }
                })
        }
        defer { scan.cancel(); gate.resume() }
        await waitForScanPause(gate)
        existing.groups[0].title = "暂停期间手动修改"
        store.savePlan(existing)
        gate.resume()
        do {
            _ = try await completedScan(scan)
            XCTFail("继续扫描不能覆盖暂停时的修改")
        } catch { XCTAssertTrue(error.localizedDescription.contains("计划或执行状态已变化")) }
        XCTAssertEqual(store.plans, [existing])
        XCTAssertEqual(PlanAndTaskStore(storageURL: storage).plans, [existing])
    }

    @MainActor
    func testWorkspaceStreamsFirstWorkBeforeSecondRecognitionAndOtherAccountCommits() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = PlanAndTaskStore(storageURL: storage)
        let oldPlan = makeSamplePlan()
        store.savePlan(oldPlan)
        let roots = [PlanRoot(folderId: "0", name: "根目录")]
        let firstFile = CloudEntry(fileId: "same-video-id", fileName: "First.2020.mkv", isDir: false, size: 10, parentFileId: "0")
        let secondFile = CloudEntry(fileId: "second-video-id", fileName: "Second.2020.mkv", isDir: false, size: 10, parentFileId: "0")
        let a = MockScrapeDrive(tree: ["0": [firstFile, secondFile]], accountId: oldPlan.accountId)
        let b = MockScrapeDrive(tree: ["0": [firstFile]], accountId: "other-workspace-account")
        let secondStarted = expectation(description: "Second title is awaiting lookup")
        let gate = PreviewGateTmdb(secondStarted: secondStarted)
        var fromA: [(title: String, fileId: String?)] = []
        var fromB: [(title: String, fileId: String?)] = []
        var progressA: [ScanStageProgress] = []
        var progressB: [ScanStageProgress] = []
        let scanning = Task {
            try await ScanPlanUpdater.scan(roots: roots, drive: a, store: store, tmdbProvider: gate,
                preflightTmdb: false, onStageProgress: { progressA.append($0) }, onRecognition: {
                fromA.append(($0.title, $0.fileId))
            })
        }
        await fulfillment(of: [secondStarted], timeout: 3)
        XCTAssertEqual(fromA.map(\.title), ["First"])
        let pausedProgress = progressA
        XCTAssertEqual(pausedProgress.last?.stage, .recognizing)
        XCTAssertEqual(pausedProgress.last?.isComplete, false)
        XCTAssertEqual(pausedProgress.last?.completed, 1)
        XCTAssertEqual(pausedProgress.last?.total, 2)
        XCTAssertEqual(store.plans, [oldPlan], "A's staged result must not become executable")

        let btmdb = MockScannerTmdb(movies: ["first": MatchInfo(kind: "movie", id: 3, title: "Other First", year: "2020")],
                                  shows: [:], seasonCounts: [:])
        do {
            _ = try await ScanPlanUpdater.scan(roots: roots, drive: a, store: store, tmdbProvider: btmdb, preflightTmdb: false)
            XCTFail("The same account cannot start a second scan while A is blocked")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已有扫描"))
        }
        let readyB = try await ScanPlanUpdater.scan(roots: roots, drive: b, store: store, tmdbProvider: btmdb,
            preflightTmdb: false, onStageProgress: { progressB.append($0) }, onRecognition: {
            fromB.append(($0.title, $0.fileId))
        })
        XCTAssertEqual(progressB.last?.stage, .checking)
        XCTAssertEqual(progressB.last?.isComplete, true)
        XCTAssertEqual(fromB.map(\.title), ["Other First"])
        XCTAssertEqual(fromA.first?.fileId, firstFile.fileId)
        XCTAssertEqual(fromA.first?.fileId, fromB.first?.fileId, "Physical IDs may be equal in separate accounts")
        XCTAssertEqual(readyB.accountId, b.accountId)
        XCTAssertEqual(store.plans.count, 2)

        scanning.cancel()
        await gate.release()
        do {
            _ = try await scanning.value
            XCTFail("A's cancellation must not commit a result")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(fromA.map(\.title), ["First"], "Late callbacks after cancellation must not update preview")
        XCTAssertEqual(progressA, pausedProgress, "其他账号的提交与取消后的迟到结果都不能推进原扫描")
        XCTAssertEqual(store.plans.first(where: { $0.accountId == a.accountId }), oldPlan)
        XCTAssertEqual(store.plans.first(where: { $0.accountId == b.accountId }), readyB)
    }

    @MainActor
    func testRemovingPreviewRequiresCurrentSnapshotAndRetainsSiblingPlans() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let first = makeSamplePlan()
        store.savePlan(first)
        for (id, account) in [("second", first.accountId), ("other", "acct_2")] {
            store.savePlan(ScrapePlan(id: id, accountId: account, provider: first.provider,
                createdAt: first.createdAt, roots: first.roots, groups: first.groups, actions: first.actions, flags: []))
        }
        let shown = try XCTUnwrap(store.pendingPlan(id: first.id))
        var updated = shown
        updated.groups[0].title = "重新识别后的作品"
        try store.saveEditedPlan(updated, original: shown)
        XCTAssertThrowsError(try store.removePendingPreview(expected: shown))
        XCTAssertEqual(store.pendingPlans.count, 3)
        let current = try XCTUnwrap(store.pendingPlan(id: first.id))
        try store.removePendingPreview(expected: current)
        XCTAssertThrowsError(try store.removePendingPreview(expected: current))
        let reloaded = PlanAndTaskStore(storageURL: dir)
        XCTAssertEqual(Set(reloaded.pendingPlans.map(\.id)), ["second", "other"])
        XCTAssertEqual(reloaded.plans.count, 3)
        XCTAssertTrue(reloaded.tasks.isEmpty)
    }

    func testMergedPreviewRetainsPlanIdentityAndAccountFilter() {
        let first = makeSamplePlan()
        let second = ScrapePlan(id: "second", accountId: first.accountId, provider: first.provider,
            createdAt: first.createdAt, roots: first.roots, groups: first.groups, actions: first.actions, flags: [])
        let cards = PreviewWorkspaceScope.works(in: [first, second])
        XCTAssertEqual(cards.map(\.id.plan), [first.id, second.id])
        XCTAssertEqual(Set(cards.map(\.id)).count, 2, "跨计划作品 ID 相同，也要保留各自的来源和详情入口")
        XCTAssertEqual(PreviewWorkspaceScope.summary(cards.map(\.group)), "已识别：2")
        let account = DriveAccount(id: "same", provider: .p123, label: "同名")
        let key = PreviewWorkspaceScope.accountKey(account)
        let filter = PreviewAccountFilter.account(key)
        XCTAssertTrue(filter.includes(PreviewWorkspaceScope.accountKey(provider: account.provider.rawValue, accountID: account.id), provider: .p123))
        XCTAssertFalse(filter.includes(PreviewWorkspaceScope.accountKey(provider: "guangya", accountID: account.id), provider: .guangya))
        XCTAssertFalse(filter.includes(PreviewWorkspaceScope.accountKey(provider: "123", accountID: "other"), provider: .p123))
        XCTAssertNotEqual(PreviewWorkspaceScope.accountKey(provider: "a:b", accountID: "c"),
                          PreviewWorkspaceScope.accountKey(provider: "a", accountID: "b:c"))
    }

    @MainActor
    func testRemovingMergedAccountPreviewIsAtomicAndKeepsOtherAccountsAndHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let first = makeSamplePlan()
        func add(_ id: String, _ account: String, _ provider: String) {
            store.savePlan(ScrapePlan(id: id, accountId: account, provider: provider, createdAt: first.createdAt,
                roots: first.roots, groups: first.groups, actions: first.actions, flags: []))
        }
        store.savePlan(first)
        let initial = store.pendingPlans
        add("second", first.accountId, first.provider)
        XCTAssertThrowsError(try store.removeAccountPreviews(expected: initial))
        let prior = store.pendingPlans
        add("other", "acct_2", first.provider)
        add("other-provider", first.accountId, "webdav")
        XCTAssertThrowsError(try store.removeAccountPreviews(expected: store.pendingPlans))
        XCTAssertThrowsError(try store.removeAccountPreviews(expected: initial + initial))
        var updated = prior[0]
        updated.groups[0].title = "刚刚更正的作品"
        try store.saveEditedPlan(updated, original: prior[0])
        XCTAssertThrowsError(try store.removeAccountPreviews(expected: prior))
        XCTAssertEqual(PlanAndTaskStore(storageURL: dir).pendingPlans.count, 4)
        let current = store.pendingPlans(accountId: first.accountId).filter { $0.provider == first.provider }
        try store.removeAccountPreviews(expected: Array(current.reversed()))
        XCTAssertThrowsError(try store.removeAccountPreviews(expected: current))
        let reloaded = PlanAndTaskStore(storageURL: dir)
        XCTAssertEqual(Set(reloaded.pendingPlans.map(\.id)), ["other", "other-provider"])
        XCTAssertEqual(reloaded.plans.count, 4)
        XCTAssertEqual(reloaded.plans.first { $0.id == "second" }?.groups[0].title, "刚刚更正的作品")
    }

    func testPreviewAccountTitlePreservesCustomAndWebDAVNames() {
        var account = DriveAccount(provider: .p123, label: "123 · 9421")
        XCTAssertEqual(PreviewWorkspaceScope.accountTitle(account), "123云盘 · 9421")
        account.extra["customLabel"] = "1"
        XCTAssertEqual(PreviewWorkspaceScope.accountTitle(account), "123云盘 · 123 · 9421")
        let duck = DriveAccount(provider: .guangya, label: "光鸭 · VMnd")
        XCTAssertEqual(PreviewWorkspaceScope.accountTitle(duck), "光鸭云盘 · VMnd")
        let server = DriveAccount(provider: .webdav, label: "家庭 · 影音")
        XCTAssertEqual(PreviewWorkspaceScope.accountTitle(server), "WebDAV · 家庭 · 影音")
    }

    func testPreviewFileSummaryUsesDecimalPoint() {
        let files = PreviewWorkspaceScope.ScannedFiles(count: 36, bytes: 183_200_000_000)
        XCTAssertTrue(files.summary.hasPrefix("已扫描 36 个文件 · 183.2"))
        XCTAssertTrue(files.summary.hasSuffix("GB"))
        XCTAssertEqual(files.summary, "已扫描 " + files.fileSummary)
        XCTAssertEqual(PreviewWorkspaceScope.ScannedFiles(count: 1, bytes: nil).summary, "已扫描 1 个文件")
    }

    func testPreviewSummarySeparatesUnmatchedFromReview() {
        let movie = sharedDirectoryPlan().groups[0]
        var review = movie
        review.confirmRequired = true
        var unknown = movie
        unknown.kind = "unmatched"
        let mixed = [movie, review, movie, movie, movie, unknown, unknown]
        let counts = PreviewWorkspaceScope.recognitionCounts(mixed)
        XCTAssertEqual(counts.matched, 5)
        XCTAssertEqual(counts.unmatched, 2)
        XCTAssertEqual(PreviewWorkspaceScope.recognitionCounts([unknown]).matched, 0)
        XCTAssertEqual(PreviewWorkspaceScope.recognitionCounts([movie, review]).unmatched, 0)
        XCTAssertEqual(PreviewWorkspaceScope.summary([]), "已识别：0")
        XCTAssertEqual(PreviewWorkspaceScope.summary([movie, review]), "已识别：2")
        XCTAssertEqual(PreviewWorkspaceScope.summary([unknown]), "已识别：0  未识别：1")
        XCTAssertEqual(PreviewWorkspaceScope.summary(mixed), "已识别：5  未识别：2")
    }

    func testPreviewFilterKeepsAccountsDistinctAcrossProviders() {
        let accounts: [(String, ProviderKind?)] = [("A", .p123), ("B", .p123), ("C", .guangya), ("D", .webdav), ("old", nil)]
        func ids(_ filter: PreviewAccountFilter) -> [String] {
            accounts.filter { filter.includes($0.0, provider: $0.1) }.map { $0.0 }
        }
        XCTAssertEqual(ids(.all), ["A", "B", "C", "D", "old"])
        XCTAssertEqual(ids(.provider(.p123)), ["A", "B"])
        XCTAssertEqual(ids(.provider(.guangya)), ["C"])
        XCTAssertEqual(ids(.provider(.webdav)), ["D"])
        XCTAssertEqual(ids(.account("B")), ["B"])
        XCTAssertEqual(ids(.account("old")), ["old"])
        XCTAssertTrue(ids(.account("missing")).isEmpty)
    }

    func testPreviewCardsIgnoreSubmittedActionsAndKeepExistingSources() async {
        var plan = sharedDirectoryPlan()
        let info = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(info["g1"]?.multipleVersions, false)
        XCTAssertEqual(info["g1"]?.status, "可整理")
        let sources = PreviewWorkspaceScope.representedSources(in: [plan])
        XCTAssertTrue(sources.contains(.file("vid1")))
        XCTAssertTrue(sources.contains(.file("vid2")))
        XCTAssertTrue(sources.contains(.folder("f1", "movie", 27205)))
        plan.submittedActionIds = nil
        let both = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(both["g1"]?.multipleVersions, true)
        for index in plan.actions.indices { plan.actions[index].selected = false }
        let unselected = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(unselected["g1"]?.status, "已识别")
        XCTAssertEqual(unselected["g1"]?.multipleVersions, true)
        plan.groups[0].confirmRequired = true
        let reviewed = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(reviewed["g1"]?.status, "待确认")
    }

    func testPreviewListPathKeepsLastTwoFolders() {
        let path = "/云盘/下载/测试/节目（2026）/"
        XCTAssertEqual(PreviewWorkspaceScope.compactPath(path), "…/测试/节目（2026）")
        XCTAssertEqual(PreviewWorkspaceScope.compactPath("电影"), "电影")
        XCTAssertEqual(PreviewWorkspaceScope.compactPath("/"), "/")
        XCTAssertEqual(PreviewWorkspaceScope.compactPath("/测试/电影"), "/测试/电影")
    }

    private func previewVideo(_ name: String, id: Int = 42, file: String? = nil,
                              season: Int? = nil, episode: Int? = nil, op: String = "rename",
                              metadataSeason: Int? = nil) -> PlanAction {
        PlanAction(id: name, op: op, groupId: "g1", fileId: file ?? name, parentId: "f1",
                   oldName: name, newName: name, destParentId: nil, destRef: nil, kind: "file",
                   mediaKind: season == nil ? "movie" : "tv", tmdbId: id, season: season,
                   episode: episode, artworkUrl: nil, selected: true, done: false, error: nil, note: nil,
                   metadataSeason: metadataSeason)
    }

    func testVersionCardCountsBytesAndTrueOverlap() {
        typealias Option = PreviewWorkspaceScope.VersionOption
        func option(_ id: String, _ label: String, _ episodes: Set<Int>, _ bytes: Int64?, directory: String = "",
                    season: Int? = 1) -> Option {
            let files = Set(episodes.map { "\(id)-\($0)" })
            return Option(work: .init(plan: "show", group: "g1"), id: id,
                label: "4K · WEB-DL · 60fps · H.265 10bit · " + label, path: "/人鱼/" + directory,
                summary: "", actions: files, pageID: "season-1", videoIDs: files, episodes: episodes,
                season: season, bytes: bytes, fileCount: files.count, canSelect: true, selected: true)
        }
        var options = [
            option("a", "DDP / FLAC · MP4", Set(1...22), 118_240_000_000, directory: "Season 1 高码"),
            option("b", "DDP5.1 · MKV · 副本 1", Set(1...22), 29_850_000_000, directory: "Season 1 普码"),
            option("c", "DDP5.1 · MP4 · 副本 2", Set(1...12), 12_430_000_000),
            option("d", "FLAC · MP4", [1, 3, 4, 5, 6, 7], 10_170_000_000),
            option("e", "DDP5.1 4音轨 · MKV", [8], 1_190_000_000, directory: "高码.mkv")
        ]
        for index in 2...4 { options[index].selected = false }
        let initial = DetailVersionReview(options)
        XCTAssertEqual(initial.visibleRows(expanded: false, confirmed: false).count, 2)
        XCTAssertEqual(initial.visibleRows(expanded: true, confirmed: false).count, 5)
        XCTAssertEqual(initial.visibleRows(expanded: true, confirmed: true).count, 2)
        XCTAssertEqual(initial.rows.count - initial.selected.count, 3)
        XCTAssertEqual(initial.summary, "已选 2 个版本 · 44 个文件 · 148.09 GB")
        XCTAssertEqual(initial.shared, "各版本共有 · 4K · WEB-DL · 60fps · H.265 10bit")
        XCTAssertEqual(initial.rows.map(\.title), ["DDP / FLAC · MP4 · 高码", "DDP5.1 · MKV · 普码",
                                                 "DDP5.1 · MP4", "FLAC · MP4", "DDP5.1 4音轨 · MKV"])
        XCTAssertEqual(initial.rows[0].episodeRange, "第 1–22 集")
        XCTAssertEqual(initial.rows[3].episodeRange, "第 1、3–7 集")
        XCTAssertTrue(initial.hasOverlap)
        options[2].selected = true
        let three = DetailVersionReview(options)
        XCTAssertEqual(three.fileCount, 56)
        XCTAssertEqual(three.size, "160.52 GB")
        XCTAssertNotEqual(three.stamp, initial.stamp)
        options[3].selected = true
        options[4].selected = true
        let all = DetailVersionReview(options)
        XCTAssertEqual(all.fileCount, 63)
        XCTAssertEqual(all.size, "171.88 GB")
        XCTAssertEqual(all.rows.map(\.id), initial.rows.map(\.id))
        XCTAssertEqual(all.selected.count, all.rows.count)
        let fraction = [option("x", "HDR", [2], 1_004_000_000), option("y", "SDR", [3], 1_004_000_000)]
        XCTAssertEqual(DetailVersionReview(fraction).size, "2.01 GB")
        XCTAssertFalse(DetailVersionReview(fraction).hasOverlap)
        let unknown = DetailVersionReview(fraction + [option("z", "DV", [3], nil, season: 2)])
        XCTAssertEqual(unknown.size, "大小未知")
        XCTAssertFalse(unknown.hasOverlap)
    }

    func testClearedVersionSelectionSurvivesReentryAndUnchangedReplan() async throws {
        var draft = sourceDraft("show", season: 1, episode: 1)
        draft.actions = (1...22).flatMap { episode in
            ["HDR.mkv", "SDR.mp4", "DV.mkv"].prefix(episode <= 19 ? 3 : 2).map { spec in
                previewVideo("Fish.S01E\(episode).\(spec)", season: 1, episode: episode)
            }
        }
        let id = PreviewWorkspaceScope.Work.ID(plan: draft.id, group: "g1")
        func detail(_ plan: ScrapePlan) async throws -> WorkDetailInput.Snapshot {
            let input = WorkDetailInput(primary: .init(id: id, plan: plan), related: [], group: plan.groups[0],
                                        imageQuality: .standard, posterURL: nil)
            let snapshot = await input.prepare()
            return try XCTUnwrap(snapshot)
        }
        let initial = try await detail(draft)
        let page = "season-1"
        let stamp = try XCTUnwrap(initial.reviews[page]?.stamp)
        XCTAssertEqual(initial.fileCount, 63)
        XCTAssertEqual(initial.selectedFileCount, 63)
        draft.groups[0].confirmedVersionPages = [page: stamp]
        let saved = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(draft))
        let restored = VersionSelectionReplay(saved).restoring(in: saved)
        let confirmed = try await detail(restored)
        XCTAssertEqual(confirmed.reviews[page]?.stamp, restored.groups[0].confirmedVersionPages?[page])
        var cleared = restored
        for _ in initial.versions {
            let before = try await detail(cleared)
            let row = try XCTUnwrap(before.versions.first(where: \.selected))
            cleared = row.toggled(in: cleared, options: before.versions)
        }
        XCTAssertNil(cleared.groups[0].confirmedVersionPages?[page])
        let reloaded = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(cleared))
        let replay = VersionSelectionReplay(reloaded)
        for candidate in [cleared, reloaded, replay.restoring(in: replay.baseline)] {
            let snapshot = try await detail(candidate)
            XCTAssertEqual(snapshot.fileCount, 63)
            XCTAssertEqual(snapshot.selectedFileCount, 0)
            XCTAssertTrue(snapshot.needsVersionSelection(for: page))
            XCTAssertEqual(snapshot.pageIDs, [page])
            XCTAssertTrue(snapshot.pages[0].episodes.isEmpty)
            XCTAssertEqual(snapshot.pages[0].episodeCount, 0)
            let review = try XCTUnwrap(snapshot.reviews[page])
            XCTAssertFalse(review.canConfirm)
            XCTAssertTrue(review.visibleRows(expanded: false, confirmed: false).isEmpty)
            XCTAssertEqual(review.visibleRows(expanded: true, confirmed: false).count, initial.versions.count)
            XCTAssertTrue(review.visibleRows(expanded: false, confirmed: false).isEmpty)
            XCTAssertEqual(review.rows.map(\.id), initial.reviews[page]?.rows.map(\.id))
            XCTAssertNotNil(PreviewWorkspaceScope.emptyVersionSelection(in: [candidate], included: [id]))
            XCTAssertNil(PreviewWorkspaceScope.emptyVersionSelection(in: [candidate], included: []))
            XCTAssertTrue(ExecutionEngine.executableActionIds(plan: candidate).isEmpty)
        }
        var changed = replay.baseline
        changed.actions.append(previewVideo("Fish.S01E20.DV.mkv", season: 1, episode: 20))
        let updated = try await detail(replay.restoring(in: changed))
        XCTAssertEqual(updated.selectedFileCount, 64)
        XCTAssertNil(VersionSelectionReplay(saved).restoring(in: changed).groups[0].confirmedVersionPages?[page])
        let empty = try await detail(reloaded)
        let first = try XCTUnwrap(empty.versions.first)
        let chosen = first.toggled(in: reloaded, options: empty.versions)
        let newDetail = try await detail(chosen)
        XCTAssertEqual(newDetail.selectedFileCount, first.fileCount)
        XCTAssertFalse(newDetail.needsVersionSelection(for: page))
        let rows = try XCTUnwrap(newDetail.pages.first)
        XCTAssertEqual(rows.episodes.count, first.fileCount)
        XCTAssertEqual(Set(rows.episodes.map(\.oldFileName)), first.videoIDs)
        XCTAssertEqual(rows.episodeCount, first.episodes.count)
        XCTAssertEqual(rows.firstEpisodeFileCount, 1)
        XCTAssertNil(PreviewWorkspaceScope.emptyVersionSelection(in: [chosen], included: [id]))
        XCTAssertEqual(Set(ExecutionEngine.executableActionIds(plan: chosen)), first.actions)
    }

    func testDetailSnapshotReusesSeasonButInvalidatesEditedFiles() async throws {
        var plan = sourceDraft("same", season: 1, episode: 1)
        var first = previewVideo("Fish.S02E01.HDR.mkv", file: "a", season: 1, episode: 1, metadataSeason: 2)
        first.newName = "Fish.S01E01.mkv"
        let other = previewVideo("Fish.S02E01.SDR.mp4", file: "b", season: 1, episode: 1, metadataSeason: 2)
        let move = previewVideo("move", file: "a", season: 1, episode: 1, op: "move")
        plan.actions = [move, first, other]
        func input(_ draft: ScrapePlan) -> WorkDetailInput {
            WorkDetailInput(primary: .init(id: .init(plan: draft.id, group: "g1"), plan: draft), related: [],
                            group: draft.groups[0], imageQuality: .standard, posterURL: nil)
        }
        let before = await input(plan).prepare()
        let page = try XCTUnwrap(before?.pages.first)
        XCTAssertEqual(before?.fileCount, 2)
        XCTAssertEqual(page.episodes.map(\.newFileName), [first.newName, other.newName])
        XCTAssertEqual(page.metadataRequests, [1: [], 2: [1]])
        XCTAssertEqual(before?.versions.count, 2)
        plan.actions[1].newName = "Corrected.S01E01.mkv"
        let changed = await input(plan).prepare()
        XCTAssertNotEqual(before?.input, changed?.input)
        XCTAssertEqual(changed?.pages.first?.episodes.first?.newFileName, plan.actions[1].newName)
        plan.actions[1].selected = false
        plan.actions[0].selected = false
        let unselected = await input(plan).prepare()
        XCTAssertEqual(unselected?.pages.first?.episodes.map(\.newFileName), [other.newName])
        XCTAssertEqual(unselected?.pages.first?.episodes.map(\.id), [other.id])
        XCTAssertEqual(unselected?.versions.filter(\.selected).count, 1)
        plan.submittedActionIds = [other.id]
        let remaining = await input(plan).prepare()
        XCTAssertEqual(remaining?.fileCount, 1)
        XCTAssertEqual(remaining?.pages.first?.episodes.map(\.id), [first.id])
        XCTAssertEqual(remaining?.pages.first?.episodes.first?.newFileName, first.oldName)
        XCTAssertEqual(remaining?.needsVersionSelection(for: "season-1"), false)
    }

    func testSeasonPreviewIndexesOnlyRequestedEpisodesAndKeepsFirstMatch() {
        let json = #"{"name":"天路篇","poster_path":"/season.jpg","episodes":[{"episode_number":1,"name":"第一集","still_path":"/1.jpg"},{"episode_number":1,"name":"重复"},{"episode_number":2,"name":"第二集"}]}"#
        let preview = TmdbClient.decodeSeasonPreview(Data(json.utf8), season: 6, requested: [1, 3])
        XCTAssertEqual(preview.info?.posterPath, "/season.jpg")
        XCTAssertEqual(preview.episodes.count, 1)
        XCTAssertEqual(preview.episodes[1]?.seasonNumber, 6)
        XCTAssertEqual(preview.episodes[1]?.name, "第一集")
        XCTAssertEqual(preview.episodes[1]?.stillPath, "/1.jpg")
        XCTAssertNil(preview.episodes[3])
        XCTAssertTrue(TmdbClient.decodeSeasonPreview(nil, season: 6, requested: [1]).episodes.isEmpty)
    }

    func test123PreviewInventoryUsesAttributedSnapshotFilesNotSharedFolderTotals() async throws {
        let sample = makeSamplePlan()
        let first = sample.groups[0]
        let sibling = PlanGroup(id: "g2", kind: "movie", tmdbId: 19, title: "另一部电影", year: "2026",
            posterPath: nil, folderId: first.folderId, folderName: first.folderName, folderNewName: nil,
            rating: nil, confidence: nil, note: nil, warn: nil, actionIds: ["sibling"])
        let firstVideo = previewVideo("A.mkv", file: "a")
        let move = previewVideo("move", file: "a", op: "move")
        let subtitle = PlanAction(id: "subtitle", op: "rename", groupId: first.id, fileId: "s",
            parentId: first.folderId, oldName: "A.srt", newName: "A.zh.srt", destParentId: nil, destRef: nil,
            kind: "subtitle", mediaKind: nil, tmdbId: nil, season: nil, episode: nil, artworkUrl: nil,
            selected: true, done: false, error: nil, note: nil)
        let siblingVideo = PlanAction(id: "sibling", op: "skip", groupId: sibling.id, fileId: "b",
            parentId: sibling.folderId, oldName: "B.iso", newName: "B.iso", destParentId: nil, destRef: nil,
            kind: "file", mediaKind: "movie", tmdbId: 19, season: nil, episode: nil, artworkUrl: nil,
            selected: false, done: false, error: nil, note: nil)
        var plan = ScrapePlan(id: sample.id, accountId: sample.accountId, provider: "123",
            createdAt: sample.createdAt, roots: sample.roots, groups: [first, sibling],
            actions: [firstVideo, move, subtitle, siblingVideo, sample.actions[1]], flags: [])
        let file = CloudEntry(fileId: "a", fileName: "A.mkv", isDir: false, size: 1_000_000_000)
        let sub = CloudEntry(fileId: "s", fileName: "A.srt", isDir: false, size: 2_400)
        plan.scanListings = ["f1": [
            file, file, sub,
            CloudEntry(fileId: "b", fileName: "B.iso", isDir: false, size: 2_000_000_000),
            CloudEntry(fileId: "unassigned", fileName: "extra.txt", isDir: false, size: 800),
            CloudEntry(fileId: "dir", fileName: "unread", isDir: true, size: 3_000_000_000)
        ]]
        let info = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        let a = try XCTUnwrap(info[first.id]?.scannedFiles)
        let b = try XCTUnwrap(info[sibling.id]?.scannedFiles)
        XCTAssertEqual(a.count, 2, "改名＋移动及重复目录记录只算同一源文件一次")
        XCTAssertEqual(a.bytes, 1_000_002_400)
        XCTAssertNotNil(a.sizeLabel)
        XCTAssertEqual(b.count, 1)
        XCTAssertEqual(b.bytes, 2_000_000_000)
        plan.submittedActionIds = [firstVideo.id]
        let remaining = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(remaining[first.id]?.scannedFiles?.count, 1)
        XCTAssertEqual(remaining[first.id]?.scannedFiles?.bytes, 2_400)
    }

    func test123PreviewInventoryHidesUnknownIncompleteConflictingOrOverflowingSizes() async throws {
        let sample = makeSamplePlan()
        var group = sample.groups[0]
        group.kind = "tv"
        var plan = ScrapePlan(id: sample.id, accountId: sample.accountId, provider: "123",
            createdAt: sample.createdAt, roots: sample.roots, groups: [group],
            actions: [previewVideo("S01E01.mkv", file: "a", season: 1, episode: 1),
                      previewVideo("S02E01.mkv", file: "b", season: 2, episode: 1)], flags: [])
        let small = CloudEntry(fileId: "a", fileName: "S01E01.mkv", isDir: false, size: 1_000)
        for (children, count) in [
            ([small], 1),
            ([small, CloudEntry(fileId: "b", fileName: "S02E01.mkv", isDir: false)], 2),
            ([small, CloudEntry(fileId: "b", fileName: "S02E01.mkv", isDir: false, size: -1)], 2),
            ([small, CloudEntry(fileId: "b", fileName: "S02E01.mkv", isDir: false, size: Int64.max)], 2),
            ([small, CloudEntry(fileId: "a", fileName: "duplicate.mkv", isDir: false, size: 1_001),
                     CloudEntry(fileId: "b", fileName: "S02E01.mkv", isDir: false, size: 2_000)], 2)
        ] {
            plan.scanListings = ["f1": children]
            let cards = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
            let stats = try XCTUnwrap(cards[group.id]?.scannedFiles)
            XCTAssertEqual(cards[group.id]?.count, 2, "文件统计不改变季数角标")
            XCTAssertEqual(stats.count, count)
            XCTAssertNil(stats.bytes)
            XCTAssertNil(stats.sizeLabel)
        }
    }

    @MainActor
    func testPreviewInventorySurvivesScanCommitAndReloadOnAllDrives() async throws {
        for kind in ProviderKind.allCases { try await checkInventoryAfterReload(kind) }
    }

    @MainActor
    private func checkInventoryAfterReload(_ kind: ProviderKind) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let match = MatchInfo(kind: "movie", id: 7891, title: "Feature One", year: "2026")
        let provider = MockScannerTmdb(movies: ["Feature.One": match, "feature one": match], shows: [:], seasonCounts: [:])
        let root = kind.rootId
        let video = CloudEntry(fileId: kind == .webdav ? "/Feature.One.2026.mkv" : "vid", fileName: "Feature.One.2026.mkv", isDir: false, size: 3_000_000_000, parentFileId: root)
        let sub = CloudEntry(fileId: kind == .webdav ? "/Feature.One.2026.zh.srt" : "sub", fileName: "Feature.One.2026.zh.srt", isDir: false, size: 700, parentFileId: root)
        let unrelated = CloudEntry(fileId: "unrelated", fileName: "notice.txt", isDir: false, size: 20, parentFileId: root)
        let drive = MockScrapeDrive(tree: [root: [video, sub, unrelated]], accountId: "inventory-" + UUID().uuidString, kind: kind)
        let result = try await ScanPlanUpdater.scan(roots: [], drive: drive, store: store,
            tmdbProvider: provider, preflightTmdb: false)
        let saved = try XCTUnwrap(PlanAndTaskStore(storageURL: dir).pendingPlan(id: result.id))
        XCTAssertEqual(saved.provider, kind.rawValue)
        XCTAssertEqual(saved.scanListings?[root], [video, sub, unrelated])
        let group = try XCTUnwrap(saved.groups.first { $0.tmdbId == match.id })
        let cards = await PreviewWorkspaceScope.CardSource(plan: saved, grouped: true).details()
        let stats = try XCTUnwrap(cards[group.id]?.scannedFiles)
        XCTAssertEqual(stats.count, 2)
        XCTAssertEqual(stats.bytes, 3_000_000_700)
    }

    func testPreviewInventoryDoesNotGuessFromProtectedDiscsOrStalePlans() async {
        let sample = makeSamplePlan()
        var group = sample.groups[0]
        group.folderName = "片名 (208.7GB 38个文件)"
        group.note = "BDMV 原盘（仅改外层目录，内部结构保持原样）"
        let roots = [PlanRoot(folderId: "f1", name: group.folderName)]
        let video = previewVideo("A.mkv", file: "a")
        for provider in ["123", "guangya", "webdav"] {
            var plan = ScrapePlan(id: sample.id, accountId: sample.accountId, provider: provider,
                createdAt: sample.createdAt, roots: roots, groups: [group],
                actions: [], flags: [])
            plan.scanListings = ["f1": [
                CloudEntry(fileId: "disc", fileName: "BDMV", isDir: true, size: 208_700_000_000),
                CloudEntry(fileId: "a", fileName: "A.mkv", isDir: false, size: 500)
            ]]
            let cards = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
            XCTAssertNil(cards[group.id]?.scannedFiles)
            plan.actions = [video]
            let resolved = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
            XCTAssertEqual(resolved[group.id]?.scannedFiles?.count, 1)
            XCTAssertEqual(resolved[group.id]?.scannedFiles?.bytes, 500)
            plan.scanListings = nil
            let legacy = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
            XCTAssertNil(legacy[group.id]?.scannedFiles)
        }
    }

    func testPreviewCountsPositiveSeasonsOnceAndDetectsAlternateReleases() async {
        var plan = makeSamplePlan()
        plan.groups[0].kind = "tv"
        plan.actions = [
            previewVideo("Show.S01E01.HDR.mkv", file: "a", season: 1, episode: 1),
            previewVideo("move", file: "a", season: 1, episode: 1, op: "move"),
            previewVideo("Show.S00E01.mkv", season: 0, episode: 1),
            previewVideo("Show.S01E02.HDR.mkv", season: 1, episode: 2)
        ]
        let one = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(one["g1"]?.count, 1)
        XCTAssertEqual(one["g1"]?.multipleVersions, false)
        plan.actions.append(previewVideo("Show.S03E01.mkv", season: 3, episode: 1))
        plan.actions.append(previewVideo("Show.S01E01.DV.mkv", season: 1, episode: 1))
        for grouped in [true, false] {
            let cards = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: grouped).details()
            XCTAssertEqual(cards["g1"]?.count, 2)
            XCTAssertEqual(cards["g1"]?.multipleVersions, true)
        }
        plan.actions = ["上", "下"].map { previewVideo("节目.S01E23.第12期\($0).mp4", season: 1, episode: 23) }
        let split = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(split["g1"]?.multipleVersions, false)
    }

    func testMixedReleaseSpecsDoNotMakeDisjointEpisodesVersions() async throws {
        let releases = [(1...16, "HDR", "mkv"), (17...20, "DV", "mp4"),
                        (21...22, "60fps", "mkv"), (23...28, "SDR", "mp4")]
        var plan = makeSamplePlan()
        plan.groups[0].kind = "tv"
        plan.groups[0].folderName = "Show"
        for mixedContainers in [false, true] {
            plan.actions = releases.flatMap { episodes, tag, ext in
                episodes.map { n in
                    previewVideo("Show.S01E\(n).2160p.\(tag).\(mixedContainers ? ext : "mkv")", season: 1, episode: n)
                }
            }
            for grouped in [false, true] {
                for expected: ClosedRange<Int>? in [nil, 1...28] {
                    let bucket = try XCTUnwrap(PreviewVersions.seasonBuckets(plan.actions, folder: "Show", grouped: grouped,
                        expectedEpisodeRange: { _ in expected }).first)
                    XCTAssertFalse(bucket.hasMultiVersion)
                    XCTAssertTrue(bucket.versions.isEmpty)
                    XCTAssertEqual(bucket.items.map(\.episode), (1...28).map(Optional.some))
                    XCTAssertEqual(bucket.uniqueEpisodes, 28)
                }
                let card = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: grouped).details()
                XCTAssertEqual(card["g1"]?.multipleVersions, false)
                var archived = plan
                for index in archived.actions.indices { archived.actions[index].done = true }
                archived.submittedActionIds = archived.actions.map(\.id)
                let library = await PreviewVersions.libraryBadges(in: [.init(plan: archived, grouped: grouped)])
                XCTAssertTrue(library.isEmpty)
            }
        }
        plan.actions.append(previewVideo("Show.S01E17.HDR.mkv", season: 1, episode: 17))
        for grouped in [false, true] {
            let card = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: grouped).details()
            XCTAssertEqual(card["g1"]?.multipleVersions, true)
        }
    }

    func testEpisodeCoverageDistinguishesDisjointRangesFromActualOverlap() throws {
        let bundle = previewVideo("Show.S01E01-E03.HDR.mkv", season: 1, episode: 1)
        // Legacy action without stored season/episode must use the resolved file numbering.
        let next = previewVideo("Show.S01E04-E05.DV.mp4")
        let alternate = previewVideo("Show.S01E03.60fps.mp4", season: 1, episode: 3)
        var sparse = previewVideo("Show.S01E01E03.DV.mkv", season: 1, episode: 1)
        sparse.newName = "Show - S01E01-E03.mkv"
        let middle = previewVideo("Show.S01E02.SDR.mp4", season: 1, episode: 2)
        for grouped in [false, true] {
            func bucket(_ actions: [PlanAction]) throws -> PreviewVersions.SeasonBucket {
                try XCTUnwrap(PreviewVersions.seasonBuckets(actions, folder: "Show", grouped: grouped).first)
            }
            XCTAssertFalse(try bucket([bundle, next]).hasMultiVersion)
            XCTAssertFalse(try bucket([sparse, middle]).hasMultiVersion)
            let overlapping = try bucket([bundle, next, alternate])
            XCTAssertTrue(overlapping.hasMultiVersion)
            if grouped {
                XCTAssertGreaterThan(overlapping.versions.count, 1)
                XCTAssertEqual(Set(overlapping.versions.flatMap(\.items).map(\.id)), Set([bundle.id, next.id, alternate.id]))
            }
        }
    }

    func testEpisodeVersionEvidenceStaysInSeasonAndIgnoresExtraSegmentsAndPendingNumbers() {
        let regular = previewVideo("Show.S01E01.HDR.mkv", file: "regular", season: 1, episode: 1)
        let move = previewVideo("Show.S01E01.HDR.mkv", file: "regular", season: 1, episode: 1, op: "move")
        let second = previewVideo("Show.S02E01.DV.mkv", season: 2, episode: 1)
        let extra = previewVideo("Show.S00E01.SDR.mp4", season: 0, episode: 1)
        var pending = previewVideo("未核实.S01E01.mkv", season: 1, episode: 1, op: "unmatched")
        pending.blocked = "待核对集号"
        let split = ["上", "下"].map { previewVideo("节目.S03E23.第12期\($0).mp4", season: 3, episode: 23) }
        let alternate = previewVideo("节目.S03E23.第12期上.2160p.mp4", season: 3, episode: 23)
        for grouped in [false, true] {
            let inputs = [regular, move, second, extra, pending] + split
            let seasons = PreviewVersions.seasonBuckets(inputs, folder: "Show", grouped: grouped)
            XCTAssertEqual(seasons.map(\.season), [0, 1, 2, 3])
            XCTAssertFalse(seasons.contains(where: \.hasMultiVersion))
            XCTAssertEqual(seasons.first { $0.season == 1 }?.pendingCount, 1)
            let parts = seasons.first { $0.season == 3 }
            XCTAssertEqual(parts?.rows.first?.partsOnly, true)
            XCTAssertTrue(parts?.versions.isEmpty == true)
            let varied = PreviewVersions.seasonBuckets(inputs + [alternate], folder: "Show", grouped: grouped)
            XCTAssertEqual(varied.filter(\.hasMultiVersion).map(\.season), [3])
            XCTAssertTrue(varied.first { $0.season == 3 }?.inlineVariety == true)
        }
    }

    func testEpisodeVersionsUseVerifiedMetadataWithoutGuessingUnmatchedRanges() {
        let s1 = previewVideo("Show.S01E01.HDR.mkv", season: 1, episode: 1, metadataSeason: 1)
        let s2 = previewVideo("Show.S01E01.DV.mp4", season: 1, episode: 1, metadataSeason: 2)
        let s1Alternate = previewVideo("Show.S01E01.60fps.mkv", season: 1, episode: 1, metadataSeason: 1)
        // 非默认季集策略不能自动映射多集文件，它虽保留原编号，但还没有确认身份。
        let pending = previewVideo("Show.S01E01-E02.SDR.mp4", season: 1, episode: 1, op: "unmatched")
        let e2 = previewVideo("Show.S01E02.HDR.mkv", season: 1, episode: 2)
        for grouped in [false, true] {
            func versions(_ actions: [PlanAction]) -> Bool {
                PreviewVersions.seasonBuckets(actions, folder: "Show", grouped: grouped).contains(where: \.hasMultiVersion)
            }
            XCTAssertFalse(versions([s1, s2]))
            XCTAssertTrue(versions([s1, s2, s1Alternate]))
            XCTAssertFalse(versions([pending, e2]))
        }
    }

    func testLibraryBadgeUsesCompletedVersionsAndExcludesIdenticalCopies() async {
        var plan = makeSamplePlan()
        plan.groups[0].kind = "tv"
        plan.groups[0].tmdbId = 42
        plan.actions = [
            previewVideo("Show.S01E01.HDR.mkv", file: "a", season: 1, episode: 1),
            previewVideo("move", file: "a", season: 1, episode: 1, op: "move"),
            previewVideo("Show.S01E02.HDR.mkv", file: "b", season: 1, episode: 2),
            previewVideo("Show.S01E01.DV.mkv", file: "c", season: 1, episode: 1)
        ]
        func badges(_ plan: ScrapePlan) async -> Set<PreviewWorkspaceScope.Work.ID> {
            await PreviewVersions.libraryBadges(in: [.init(plan: plan, grouped: true)])
        }

        for index in plan.actions.indices.dropLast() { plan.actions[index].done = true }
        plan.submittedActionIds = plan.actions.dropLast().map(\.id)
        let pending = await badges(plan)
        XCTAssertTrue(pending.isEmpty)

        plan.actions[3].done = true
        plan.submittedActionIds = plan.actions.map(\.id)
        let versions = await badges(plan)
        XCTAssertEqual(versions, [.init(plan: plan.id, group: "g1")])

        let digest = String(repeating: "a", count: 32)
        plan.scanListings = ["f1": [
            CloudEntry(fileId: "a", fileName: plan.actions[0].oldName, isDir: false,
                       size: 123, parentFileId: "f1", contentHash: digest, hashAlgorithm: "md5"),
            CloudEntry(fileId: "c", fileName: plan.actions[3].oldName, isDir: false,
                       size: 123, parentFileId: "f1", contentHash: digest, hashAlgorithm: "md5")
        ]]
        let copies = await badges(plan)
        XCTAssertTrue(copies.isEmpty)
    }

    func testPreviewCollectionCountsTitlesSeparatelyFromDiscsAndVersions() async {
        var plan = makeSamplePlan()
        plan.groups[0].kind = "collection"
        plan.actions = [previewVideo("Film.1080p.Disc1.mkv"), previewVideo("Film.1080p.Disc2.mkv")]
        let one = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(one["g1"]?.count, 1)
        XCTAssertEqual(one["g1"]?.multipleVersions, false)
        plan.actions.append(previewVideo("Sequel.1080p.mkv", id: 43))
        let series = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(series["g1"]?.count, 2)
        XCTAssertEqual(series["g1"]?.multipleVersions, false)
        plan.actions.append(previewVideo("Sequel.2160p.mkv", id: 43))
        let variants = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        XCTAssertEqual(variants["g1"]?.count, 2)
        XCTAssertEqual(variants["g1"]?.multipleVersions, true)
    }

    func testPreviewCollectionUsesSharedCountAndHidesFirstMovieYear() async throws {
        var plan = makeSamplePlan()
        plan.groups[0].kind = "collection"
        plan.actions = [previewVideo("长津湖.mp4"), previewVideo("水门桥.mp4", id: 43)]
        let cards = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        let info = try XCTUnwrap(cards["g1"])
        XCTAssertNil(info.lookup)
        for title in ["长津湖（系列）", "长津湖 (系列)", "长津湖系列", "长津湖"] {
            let label = PreviewWorkspaceScope.CardHeading(title: title, year: "2021", poster: nil,
                kind: "collection", info: info, metadata: nil)
            XCTAssertEqual(label.title, "长津湖")
            XCTAssertEqual(label.detail, "系列")
            XCTAssertEqual(label.amount?.count, 2)
            XCTAssertEqual(label.amount?.unit, "部")
            XCTAssertEqual(label.note, "系列 · 2 部")
            XCTAssertEqual(label.notePrefix, "系列 · ")
            XCTAssertEqual(label.quantity, "2 部")
        }
    }

    func testPreviewCardHeadingDoesNotInventSingleOrUnresolvedCounts() {
        let examples: [(String, Int?, String, String?)] = [
            ("movie", 0, "2026", nil),
            ("collection", nil, "系列", nil),
            ("collection", 0, "系列", nil),
            ("collection", 1, "", nil),
            ("tv", 0, "2026", nil),
            ("tv", 1, "2026", nil),
            ("tv", 5, "", "5 季")
        ]
        for (kind, count, prefix, quantity) in examples {
            let info = count.map { PreviewWorkspaceScope.CardInfo(status: "已识别", count: $0, multipleVersions: true) }
            let label = PreviewWorkspaceScope.CardHeading(title: "作品", year: "2026", poster: nil,
                kind: kind, info: info, metadata: nil)
            XCTAssertEqual(label.detail, prefix)
            XCTAssertEqual(label.amount?.count, quantity == nil ? nil : count)
            XCTAssertEqual(label.notePrefix, prefix)
            XCTAssertEqual(label.quantity, quantity)
            XCTAssertEqual(label.note, prefix + (quantity ?? ""))
        }
    }

    func testPreviewSingleMovieRestoresOnlyRemainingMember() async throws {
        var plan = makeSamplePlan()
        plan.groups[0].kind = "collection"
        plan.actions = [previewVideo("first.mkv"), previewVideo("next.1080p.mkv", id: 43),
                        previewVideo("next.2160p.mkv", id: 43)]
        plan.submittedActionIds = ["first.mkv"]
        let cards = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        let info = try XCTUnwrap(cards["g1"])
        XCTAssertEqual(info.lookup, .movie(43))
        XCTAssertEqual(info.count, 1)
        XCTAssertTrue(info.multipleVersions)
        let metadata = PreviewWorkspaceScope.CardMetadata(name: "哈利波特与密室", year: "2002", poster: "/second.jpg")
        let label = PreviewWorkspaceScope.CardHeading(title: "哈利波特（系列）", year: "2001", poster: "/first.jpg",
            kind: "collection", info: info, metadata: metadata)
        XCTAssertEqual(label.title, metadata.name)
        XCTAssertEqual(label.note, "2002")
        XCTAssertEqual(label.poster, metadata.poster)
    }

    func testPreviewSingleSeasonResolvesActualYearAndPoster() async throws {
        var plan = makeSamplePlan()
        plan.groups[0].kind = "tv"
        plan.groups[0].tmdbId = 124265
        plan.actions = [previewVideo("S03E01.mkv", season: 3, episode: 1),
                        previewVideo("S00E01.mkv", season: 0, episode: 1)]
        let cards = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        let info = try XCTUnwrap(cards["g1"])
        XCTAssertEqual(info.lookup, .season(show: 124265, number: 3))
        let payload = Data(#"{"number_of_seasons":6,"poster_path":"/show.jpg","seasons":[{"season_number":1,"air_date":"2019-01-01","poster_path":""},{"season_number":3,"name":"第3季","air_date":"2022-04-01","poster_path":"/s3.jpg"}]}"#.utf8)
        let metadata = try XCTUnwrap(PreviewWorkspaceScope.CardMetadata.season(3, from: payload))
        XCTAssertNil(PreviewWorkspaceScope.CardMetadata.season(2, from: payload))
        let label = PreviewWorkspaceScope.CardHeading(title: "喜欢你我也是", year: "2019", poster: "/show.jpg",
            kind: "tv", info: info, metadata: metadata)
        XCTAssertEqual(label.title, "喜欢你我也是 第3季")
        XCTAssertEqual(label.note, "2022")
        XCTAssertEqual(label.poster, "/s3.jpg")
        let fallback = PreviewWorkspaceScope.CardHeading(title: "喜欢你我也是", year: "2019", poster: "/show.jpg",
            kind: "tv", info: info, metadata: nil)
        XCTAssertTrue(fallback.note.isEmpty)
        XCTAssertEqual(fallback.poster, "/show.jpg")
        let missingSeason = try XCTUnwrap(PreviewWorkspaceScope.CardMetadata.season(1, from: payload))
        let firstSeason = PreviewWorkspaceScope.CardInfo(status: "已识别", count: 1, lookup: .season(show: 124265, number: 1))
        let showFallback = PreviewWorkspaceScope.CardHeading(title: "喜欢你我也是", year: "2019", poster: nil,
            kind: "tv", info: firstSeason, metadata: missingSeason)
        XCTAssertEqual(showFallback.poster, "/show.jpg")
    }

    func testPreviewMultipleSeasonsUseSourceNumbersEvenWhenDestinationIsMerged() async throws {
        var plan = makeSamplePlan()
        plan.groups[0].kind = "tv"
        plan.actions = [previewVideo("A", season: 1, episode: 1, metadataSeason: 1),
                        previewVideo("B", season: 1, episode: 2, metadataSeason: 3)]
        let cards = await PreviewWorkspaceScope.CardSource(plan: plan, grouped: true).details()
        let info = try XCTUnwrap(cards["g1"])
        XCTAssertEqual(info.count, 2)
        XCTAssertNil(info.lookup)
        let label = PreviewWorkspaceScope.CardHeading(title: "节目", year: "2019", poster: "/show.jpg",
            kind: "tv", info: info, metadata: nil)
        XCTAssertEqual(label.note, "2 季")
        XCTAssertEqual(label.title, "节目")
        XCTAssertEqual(label.poster, "/show.jpg")
    }

    @MainActor
    func testTwoIndependentScansSharePreviewAndOnlyPlanVerifiedDuplicateWhenEnabled() async throws {
        let before = AppSettings.shared.policies
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { AppSettings.shared.policies = before; try? FileManager.default.removeItem(at: dir) }
        var settings = DefaultPolicies()
        settings.autoMoveConfirmedDuplicates = true
        AppSettings.shared.policies = settings
        let store = PlanAndTaskStore(storageURL: dir)
        let match = MatchInfo(kind: "movie", id: 7891, title: "Feature One", year: "2026")
        let provider = MockScannerTmdb(movies: ["Feature.One": match, "feature one": match], shows: [:], seasonCounts: [:])
        func file(_ dir: String, _ name: String) -> CloudEntry {
            CloudEntry(fileId: dir + "-media", fileName: name, isDir: false, size: 3_000_000_000, parentFileId: dir,
                       contentHash: String(repeating: "d", count: 32), hashAlgorithm: "MD5")
        }
        let drive = MockScrapeDrive(tree: ["A": [file("A","Feature.One.2026.mkv")], "B": [file("B","Feature.One.2026.2160p.mkv")]],
                                    accountId: UUID().uuidString, binding: "scan-fixture")
        for root in ["A", "B"] {
            _ = try await ScanPlanUpdater.scan(roots: [PlanRoot(folderId: root, name: root)], drive: drive, store: store,
                                               tmdbProvider: provider, preflightTmdb: false)
        }
        let drafts = PlanAndTaskStore(storageURL: dir).pendingPlans(accountId: drive.accountId)
        XCTAssertEqual(drafts.count, 2)
        XCTAssertTrue(store.tasks.isEmpty)
        let results = PreviewWorkspaceScope.Results(drafts)
        let sections = results.sections(manual: false, category: nil, query: "")
        XCTAssertEqual(sections.flatMap(\.works).count, 1)
        XCTAssertEqual(sections.flatMap(\.sourceIDs).count, 2)
        let card = try await mergedCardInfo(drafts)
        XCTAssertFalse(card.multipleVersions)
        XCTAssertTrue(card.hasCopies)
        let evidence = try XCTUnwrap(drafts.flatMap(\.actions).compactMap(\.duplicateEvidence).first)
        XCTAssertEqual(evidence.primary.fileId, "A-media")
        XCTAssertEqual(evidence.candidate.fileId, "B-media")
    }

    private func sourceDraft(_ dir: String, name: String = "Title.mkv", hash: String? = nil,
                             bytes: Int64 = 20, season: Int? = nil, episode: Int? = nil,
                             account: String = "cloud", binding: String = "same-endpoint", provider: String = "123",
                             automatic: Bool = false) -> ScrapePlan {
        var group = makeSamplePlan().groups[0]
        group.folderId = dir
        group.folderName = dir
        group.folderPath = "/" + dir
        group.kind = season == nil ? "movie" : "tv"
        group.actionIds = ["video"]
        let file = CloudEntry(fileId: dir + "/file", fileName: name, isDir: false, size: bytes, parentFileId: dir,
                              contentHash: hash, hashAlgorithm: "MD5")
        let video = PlanAction(id: "video", op: "rename", groupId: group.id, fileId: file.fileId, parentId: dir,
            oldName: name, newName: "target.mkv", destParentId: nil, destRef: nil, kind: "file",
            mediaKind: group.kind, tmdbId: group.tmdbId, season: season, episode: episode, artworkUrl: nil,
            selected: true, done: false, error: nil, note: nil)
        var draft = ScrapePlan(id: dir, accountId: account, provider: provider, createdAt: Date(),
            roots: [PlanRoot(folderId: dir, name: dir)], groups: [group], actions: [video], flags: [])
        var policies = DefaultPolicies()
        policies.autoMoveConfirmedDuplicates = automatic
        draft.policySnapshot = .init(defaults: policies, nfoFields: NfoFieldSelection())
        draft.scanBinding = binding
        draft.scanListings = [dir: [file]]
        draft.reviewDisposition = "pending"
        return draft
    }

    private func mergedCardInfo(_ plans: [ScrapePlan]) async throws -> PreviewWorkspaceScope.CardInfo {
        let cards = PreviewWorkspaceScope.cards(in: plans)
        XCTAssertEqual(cards.count, 1)
        let sources = plans.map { PreviewWorkspaceScope.CardSource(plan: $0, grouped: true) }
        let info = await PreviewWorkspaceScope.CardSource.details(for: cards, in: sources)
        let key = try XCTUnwrap(cards.first?.id)
        return try XCTUnwrap(info[key])
    }

    func testLiveMergesFindEarlierSeasonEditionAndSeriesAcrossInterveningWorks() {
        var state = PreviewVersions.LiveMerges()
        func add(_ plan: ScrapePlan, movies: Bool = true) -> [PreviewVersions.LiveMerges.Event] {
            state.ingest(groups: plan.groups, actions: plan.actions, listings: plan.scanListings ?? [:],
                         movies: movies, tv: true)
        }
        let hash = String(repeating: "a", count: 32)
        let season = sourceDraft("S1", name: "Show.1080p.mkv", hash: hash, season: 1, episode: 1)
        XCTAssertTrue(add(season).isEmpty)
        var first = sourceDraft("First")
        first.groups[0].collectionId = 77
        XCTAssertTrue(add(first).isEmpty)
        XCTAssertTrue(add(sourceDraft("E2", season: 1, episode: 2)).isEmpty)
        let next = add(sourceDraft("S2", season: 2, episode: 1))
        XCTAssertEqual(next.first?.detail, "第 2 季")
        XCTAssertEqual(next.first?.target.kind, "tv")
        XCTAssertEqual(next.first?.season, 2)
        var batch = sourceDraft("S3", season: 3, episode: 1)
        batch.actions += sourceDraft("S4", season: 4, episode: 1).actions
        batch.actions += sourceDraft("SP", season: 0, episode: 1).actions
        XCTAssertEqual(add(batch).compactMap(\.season), [3, 4, 0])
        XCTAssertTrue(add(batch).isEmpty)
        XCTAssertTrue(add(sourceDraft("copy", name: "Show.2160p.mkv", hash: hash, season: 1, episode: 1)).isEmpty)
        let version = sourceDraft("4K", name: "Show.2160p.mkv", season: 1, episode: 1)
        XCTAssertEqual(add(version).count, 1)
        XCTAssertTrue(add(version).isEmpty)
        var second = sourceDraft("Second")
        second.groups[0].tmdbId = 7890123
        second.groups[0].collectionId = 77
        second.groups[0].posterPath = "/second.jpg"
        XCTAssertTrue(add(second, movies: false).isEmpty)
        let series = add(second)
        XCTAssertEqual(series.first?.target.tmdbID, first.groups[0].tmdbId)
        XCTAssertEqual(series.first?.incoming.tmdbID, second.groups[0].tmdbId)
        XCTAssertEqual(series.first?.poster, "/second.jpg")
        XCTAssertNil(series.first?.season)
    }

    func testDuplicateDirectoryDetailsIsolateAAndA1WithoutHidingActualVersions() async throws {
        let digest = String(repeating: "a", count: 32)
        for tv in [false, true] {
            let a = sourceDraft("A", hash: digest, season: tv ? 1 : nil, episode: tv ? 1 : nil)
            for hash in [digest, nil, String(repeating: "b", count: 32)] {
                let a1 = sourceDraft("A1", hash: hash, season: tv ? 1 : nil, episode: tv ? 1 : nil)
                let plans = [a, a1]
                let card = try XCTUnwrap(PreviewWorkspaceScope.cards(in: plans).first)
                let review = try await mergedCardInfo(plans)
                let duplicate = hash == nil || hash == digest
                XCTAssertEqual(!review.duplicateSets.isEmpty, duplicate)
                for selected in card.sources {
                    XCTAssertEqual(card.detailSources(for: selected, review: nil, comparingCopy: false), [selected])
                    XCTAssertEqual(card.detailSources(for: selected, review: review, comparingCopy: true), [selected])
                    let sources = card.detailSources(for: selected, review: review, comparingCopy: false)
                    XCTAssertEqual(sources.count, duplicate ? 1 : 2)
                    let inputs = try sources.map { work in
                        WorkDetailInput.Source(id: work.id, plan: try XCTUnwrap(plans.first { $0.id == work.id.plan }))
                    }
                    let result = await WorkDetailInput(primary: inputs[0], related: Array(inputs.dropFirst()),
                        group: sources[0].group, imageQuality: .standard, posterURL: nil).prepare()
                    let detail = try XCTUnwrap(result)
                    XCTAssertEqual(detail.fileCount, duplicate ? 1 : 2)
                    XCTAssertEqual(detail.reviews.isEmpty, duplicate)
                    if duplicate {
                        XCTAssertEqual(detail.input.primary.id, selected.id)
                        XCTAssertEqual(detail.actions.compactMap(\.fileId), [selected.id.plan + "/file"])
                    }
                }
            }
        }
    }

    private actor CopyCheckDrive: CloudDrive {
        let accountId = "cloud"
        let approvalBinding = "same-endpoint"
        let kind = ProviderKind.p123
        let capabilities = DriveCapabilities(supportsUploadedEntryLookup: true)
        let trashSupport: TrashSupport
        var listing: [String: [CloudEntry]] = [:]
        var reads = 0
        var lookups = 0
        var removed: [String] = []
        var fallback: CloudEntry?

        init(_ support: TrashSupport = .recycle) { trashSupport = support }
        func install(_ plan: ScrapePlan) { listing[plan.id] = plan.scanListings?[plan.id] }
        func supply(_ info: CloudEntry) { fallback = info }
        func list(folderId: String) async throws -> [CloudEntry] {
            reads += 1
            return listing[folderId] ?? []
        }
        func uploadedEntry(fileId: String, parentId: String, name: String) async throws -> CloudEntry? {
            lookups += 1
            return fallback
        }
        func trash(fileId: String) async throws -> String { removed.append(fileId); return fileId }
        func rename(fileId: String, newName: String) async throws -> String { throw DriveError.invalidInput("rename") }
        func mkdir(parentId: String, name: String) async throws -> String { throw DriveError.invalidInput("mkdir") }
        func move(fileId: String, destParentId: String) async throws -> String { throw DriveError.invalidInput("move") }
        func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt { throw DriveError.invalidInput("upload") }
    }

    func testOnDemandReviewOnlyReadsEachDirectoryOnceAndPairsReorderedVideos() async throws {
        let drive = CopyCheckDrive()
        func season(_ dir: String, reversed: Bool) -> ScrapePlan {
            var plan = sourceDraft(dir, season: 1, episode: 1)
            var entries: [CloudEntry] = []
            var actions: [PlanAction] = []
            for n in 1...63 {
                let name = "E\(n).mkv"
                let id = dir + "/" + name
                let hash = String(format: "%032x", n)
                entries.append(CloudEntry(fileId: id, fileName: name, isDir: false, size: 900, parentFileId: dir,
                                          contentHash: hash, hashAlgorithm: "MD5"))
                actions.append(PlanAction(id: name, op: "rename", groupId: plan.groups[0].id, fileId: id, parentId: dir,
                    oldName: name, newName: "Title " + name, destParentId: nil, destRef: nil, kind: "file",
                    mediaKind: "tv", tmdbId: plan.groups[0].tmdbId, season: 1, episode: n, artworkUrl: nil,
                    selected: true, done: false, error: nil, note: nil))
            }
            plan.scanListings = [dir: entries]
            plan.actions = reversed ? Array(actions.reversed()) : actions
            plan.groups[0].actionIds = actions.map(\.id)
            return plan
        }
        let a = season("A", reversed: false), b = season("A1", reversed: true)
        await drive.install(a)
        await drive.install(b)
        let raw = PreviewWorkspaceScope.Results([a, b])
        let info = try await mergedCardInfo([a, b])
        let copies = try XCTUnwrap(info.duplicateSets.first)
        let checked = try await DuplicateRetentionPlanner.review(copies, sources: raw.sources, drive: drive) { _ in }
        let reads = await drive.reads, lookups = await drive.lookups
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(lookups, 0)
        XCTAssertEqual(checked.count, 63)
        XCTAssertEqual(checked.bytes, 63 * 900)
        for keeper in copies.ids {
            let edits = try raw.keeping(keeper, in: copies)
            let result = try XCTUnwrap(edits.first { $0.1.id == keeper.plan }?.1)
            XCTAssertEqual(try checked.scheduling(.leave, keeping: keeper, in: result), result)
            let moved = try checked.scheduling(.move, keeping: keeper, in: result)
            let moves = moved.actions.filter(\.isRetentionMove)
            XCTAssertEqual(moves.count, 63)
            XCTAssertTrue(moves.allSatisfy { $0.duplicateEvidence?.primary.parentFileId == keeper.plan &&
                $0.parentId != keeper.plan && $0.duplicateEvidence?.primary.fileName == $0.oldName })
            XCTAssertTrue(ExecutionEngine.reviewedActionIds(plan: moved, included: []).isEmpty)
            XCTAssertEqual(ExecutionEngine.reviewedActionIds(plan: moved, included: [keeper]).count, 126)
            var partial = moved
            partial.groups[0].versionExcludedVideos = [keeper.plan + "/E2.mkv"]
            XCTAssertEqual(ExecutionEngine.reviewedActionIds(plan: partial, included: [keeper]).count, 124)
        }
    }

    func testSuspectedReviewFailsClosedAndRechecksBothFilesBeforeDelete() async throws {
        let hash = String(repeating: "a", count: 32)
        let a = sourceDraft("A", hash: hash), b = sourceDraft("B")
        let drive = CopyCheckDrive()
        await drive.install(a)
        await drive.install(b)
        let raw = PreviewWorkspaceScope.Results([a, b])
        let info = try await mergedCardInfo([a, b])
        let copies = try XCTUnwrap(info.duplicateSets.first)
        let keeper = try XCTUnwrap(copies.ids.first { $0.plan == "A" })
        XCTAssertFalse(copies.verified)
        do {
            _ = try await DuplicateRetentionPlanner.review(copies, sources: raw.sources, drive: drive) { _ in }
            XCTFail("缺少完整哈希不能判定相同")
        } catch { XCTAssertTrue(error.localizedDescription.contains("哈希")) }
        let confirmed = sourceDraft("B", hash: hash)
        let changed = sourceDraft("B", hash: String(repeating: "b", count: 32))
        await drive.install(changed)
        do {
            _ = try await DuplicateRetentionPlanner.review(copies, sources: raw.sources, drive: drive) { _ in }
            XCTFail("同大小不同内容不能判定相同")
        } catch { XCTAssertTrue(error.localizedDescription.contains("不一致")) }
        await drive.install(b)
        let entry = try XCTUnwrap(confirmed.scanListings?["B"]?.first)
        await drive.supply(entry)
        let review = try await DuplicateRetentionPlanner.review(copies, sources: raw.sources, drive: drive) { _ in }
        let plan = try review.scheduling(.delete, keeping: keeper, in: a)
        let action = try XCTUnwrap(plan.actions.last)
        XCTAssertEqual(action.kind, DuplicateRetentionPlanner.reviewedDelete)
        var excluded = plan
        excluded.groups[0].versionExcludedVideos = ["A/file"]
        XCTAssertTrue(ExecutionEngine.reviewedActionIds(plan: excluded, included: [keeper]).isEmpty)
        XCTAssertEqual(ExecutionEngine.reviewedActionIds(plan: plan, included: [keeper]).count, 2)
        XCTAssertTrue(ExecutionEngine.reviewedActionIds(plan: plan, included: []).isEmpty)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let wal = ReversibleWalStore(storageURL: url)
        let ops = ReversibleTransaction(taskId: "review", drive: drive, wal: wal)
        func execute() async throws {
            try await DuplicateRetentionPlanner.deleteVerifiedCopy(action: action, ops: ops, remap: IdRemap(pathMode: false), prior: [])
        }
        await drive.install(changed)
        do { try await execute(); XCTFail("副本变更后不得删除") } catch {}
        await drive.install(b)
        await drive.install(sourceDraft("A", hash: String(repeating: "b", count: 32)))
        do { try await execute(); XCTFail("主本变更后不得删除") } catch {}
        let untouched = await drive.removed
        XCTAssertTrue(untouched.isEmpty)
        await drive.install(a)
        try await execute()
        do { try await execute(); XCTFail("同一删除记录不能再发送") } catch {}
        let deleted = await drive.removed
        XCTAssertEqual(deleted, ["B/file"])
        XCTAssertTrue(wal.rollbackableTaskIDs().isEmpty)
        XCTAssertEqual(wal.rows(taskId: "review").first?.state, "applied")
        let restricted = CopyCheckDrive(.none)
        await restricted.install(a)
        await restricted.install(confirmed)
        let limited = try await DuplicateRetentionPlanner.review(copies, sources: raw.sources, drive: restricted) { _ in }
        XCTAssertThrowsError(try limited.scheduling(.delete, keeping: keeper, in: a))
        XCTAssertNoThrow(try limited.scheduling(.move, keeping: keeper, in: a))
    }

    func testDuplicateFoldersWaitForOneDecisionAndVersionsRequireConfirmation() async throws {
        let digest = String(repeating: "a", count: 32)
        let a = sourceDraft("A", hash: digest)
        for other in [sourceDraft("备份/A 的副本", hash: digest), sourceDraft("下载/A")] {
            let raw = PreviewWorkspaceScope.Results([a, other])
            let info = try await mergedCardInfo([a, other])
            let copies = try XCTUnwrap(info.duplicateSets.first)
            XCTAssertEqual(copies.verified, other.id.hasPrefix("备份"))
            let id = try XCTUnwrap(raw.readyCards.first?.id)
            let checking = raw.reviewing([:])
            XCTAssertEqual(checking.manualCards.map(\.id), [id])
            XCTAssertTrue(checking.readyCards.isEmpty)
            XCTAssertTrue(checking.selected.isEmpty)
            let page = raw.reviewing([id: info])
            XCTAssertEqual(page.manualCards.count, 1)
            XCTAssertTrue(page.readyCards.isEmpty)
            XCTAssertTrue(page.selected.isEmpty)
            XCTAssertTrue(ExecutionEngine.reviewedActionIds(plan: a, included: page.selected).isEmpty)
            let edits = try page.keeping(id, in: copies)
            let after = PreviewWorkspaceScope.Results(edits.map { $0.1 })
            XCTAssertEqual(after.readyCards.count, 1)
            XCTAssertEqual(after.selected, [id])
            XCTAssertEqual(ExecutionEngine.reviewedActionIds(plan: a, included: after.selected), ["video"])
            XCTAssertFalse(edits.flatMap { $0.1.actions }.contains { ["delete", "trash"].contains($0.op) })
        }
        for other in [sourceDraft("B", name: "Title.H265.10bit.mkv"), sourceDraft("C", hash: String(repeating: "b", count: 32))] {
            let raw = PreviewWorkspaceScope.Results([a,other])
            let info = try await mergedCardInfo([a,other])
            let page = raw.reviewing([raw.readyCards[0].id: info])
            XCTAssertEqual(page.readyCards.count, 1)
            XCTAssertTrue(page.selected.isEmpty)
            XCTAssertTrue(page.manualCards.isEmpty)
            var confirmed = a
            confirmed.groups[0].confirmedVersionPages = ["movie-single": DetailVersionReview(info.options).stamp]
            let next = PreviewWorkspaceScope.Results([confirmed, other])
            let reviewed = next.reviewing([next.readyCards[0].id: info])
            XCTAssertEqual(reviewed.selected.count, 2)
            XCTAssertEqual(reviewed.selectedCardCount, 1)
            let edits = reviewed.selectionEdits(false, ids: reviewed.selected)
            XCTAssertEqual(edits.count, 1)
            let off = try XCTUnwrap(edits.first?.1)
            XCTAssertEqual(off.actions, confirmed.actions)
            let restored = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(off))
            let excluded = PreviewWorkspaceScope.Results([restored, other]).reviewing([next.readyCards[0].id: info])
            XCTAssertTrue(excluded.selected.isEmpty)
            XCTAssertTrue(ExecutionEngine.reviewedActionIds(plan: other, included: excluded.selected).isEmpty)
            XCTAssertEqual(excluded.selectionEdits(true, ids: reviewed.selected).first?.1, confirmed)
        }
    }

    func testSurplusSummaryCombinesAcrossSeasonsAndRemainsOneStep() throws {
        var plan = sourceDraft("A", name: "Show.S01E01.H265.mkv", season: 1, episode: 1)
        let group = plan.groups[0]
        for n in [1, 2] {
            let entry = CloudEntry(fileId: "extra\(n)", fileName: "S0\(n)E01.mkv", isDir: false, size: 4000, parentFileId: "folder\(n)")
            let file = SurplusFile(fileId: entry.fileId, name: entry.fileName, parent: entry.parentFileId,
                                    path: nil, season: n, evidence: entry)
            plan.actions.append(.surplusSummary(groupId: group.id, tmdbId: group.tmdbId, files: [file], retain: true))
        }
        let protected = plan.protectingSurplusFolders()
        let summary = try XCTUnwrap(protected.actions.first(where: \.isSurplusEpisode))
        XCTAssertEqual(protected.actions.filter(\.isSurplusEpisode).count, 1)
        XCTAssertEqual(summary.sourceIDs, ["extra1", "extra2"])
        XCTAssertNil(summary.fileId)
        XCTAssertEqual(protected.protectingSurplusFolders(), protected)
        // 只选了第一季，不能顺带移动第二季多余的文件。
        XCTAssertFalse(ExecutionEngine.executableActionIds(plan: protected).contains(summary.id))
    }

    func testComplementaryEpisodesPreferCompleteCoverageAndNeverSplitAnEpisodeRange() throws {
        func episode(_ n: Int, _ tag: String) -> PlanAction {
            previewVideo("Show.S01E0\(n).\(tag).mkv", season: 1, episode: n)
        }
        let a = (1...3).map { episode($0, "1080p.WEB-DL.H264") }
        let b = (3...5).map { episode($0, "2160p.BluRay.H265.10bit") }
        let files = a + b
        let kept = try XCTUnwrap(PreviewVersions.complementarySeason(files, folder: "Show", expected: 1...5))
        XCTAssertEqual(kept.count, 5)
        XCTAssertEqual(kept, PreviewVersions.complementarySeason(files.reversed(), folder: "Show", expected: 1...5))
        let leftover = episode(2, "720p")
        let same = try XCTUnwrap(PreviewVersions.complementPlan(files + [leftover], folder: "Show", expected: 1...5))
        XCTAssertTrue(same.extras.contains(leftover.fileId!))
        let separate = PlanAction(id: "other", op: "rename", groupId: "g1", fileId: "independent", parentId: "other",
            oldName: leftover.oldName, newName: leftover.newName, destParentId: nil, destRef: nil, kind: "file",
            mediaKind: "tv", tmdbId: 42, season: 1, episode: 2, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        let other = try XCTUnwrap(PreviewVersions.complementPlan(files + [separate], folder: "Show", expected: 1...5))
        XCTAssertFalse(other.extras.contains("independent"))
        XCTAssertFalse(other.selected.contains("independent"))
        XCTAssertNil(PreviewVersions.complementarySeason(files, folder: "Show", expected: 1...6))
        let bucket = try XCTUnwrap(PreviewVersions.seasonBuckets(files, folder: "Show", grouped: true) { _ in 1...5 }.first)
        XCTAssertFalse(bucket.hasMultiVersion)
        XCTAssertEqual(bucket.rows.count, 5)
        XCTAssertTrue(PreviewVersions.seasonBuckets(files, folder: "Show", grouped: true)[0].hasMultiVersion)
        let full = (1...5).map { episode($0, "HDR") } + (1...5).map { episode($0, "DV") }
        XCTAssertNil(PreviewVersions.complementarySeason(full, folder: "Show", expected: 1...5))
        let ranges = [previewVideo("Show.S01E01-E03.HDR.mkv", season: 1, episode: 1),
                      previewVideo("Show.S01E03-E05.DV.mkv", season: 1, episode: 3)]
        XCTAssertNil(PreviewVersions.complementarySeason(ranges, folder: "Show", expected: 1...5))
    }

    @MainActor
    func testScannerCombinesPartialSeasonsAndDisambiguatesFullEncodes() async throws {
        let fixture = GuangyaArchiveFixture()
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 5]])
        let tv = PlanRoot(folderId: "show", name: "人鱼 (2026) {tv tmdb-273119}", parentId: "test")
        for full in [false, true] {
            var tree = fixture.tree()
            tree["test"] = [fixture.dir("show", tv.name, "test")]
            tree["show"] = []
            for (codec, range) in [("H264", 1...(full ? 5 : 3)), ("H265", (full ? 1 : 3)...5)] {
                for ep in range {
                    let name = "人鱼.S01E0\(ep).1080p.\(codec).mkv"
                    tree["show"]?.append(CloudEntry(fileId: name, fileName: name, isDir: false, size: 200, parentFileId: "show"))
                }
            }
            let drive = fixture.drive(tree, accountId: UUID().uuidString)
            let plan = try await Scanner.scan(roots: [tv], drive: drive, tmdbProvider: tmdb, preflightTmdb: false, persistResult: false)
            let videos = PreviewVersions.videoActions(plan.actions)
            XCTAssertEqual(videos.count, full ? 10 : 5)
            XCTAssertEqual(Set(videos.map(\.newName)).count, videos.count)
            XCTAssertFalse(plan.groups.contains(where: \.needsManualMatchReview))
            XCTAssertEqual(plan.actions.filter { $0.kind == "surplus_episode" }.count, full ? 0 : 1)
            XCTAssertEqual(plan.actions.contains { $0.isSurplusEpisode && $0.enabled && $0.selected }, !full)
        }
    }

    @MainActor
    func testSeriesPolicyRefreshesOnRescanAndPreservesEachMovie() async throws {
        let fixture = GuangyaArchiveFixture()
        let account = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(account)
        let settings = AppSettings.shared
        let saved = settings.policies
        defer {
            settings.policies = saved
            try? FileManager.default.removeItem(at: dir)
        }
        let store = PlanAndTaskStore(storageURL: dir)
        let drive = fixture.drive(fixture.tree(), accountId: account)
        let movies = MockScannerTmdb(movies: Dictionary(uniqueKeysWithValues: fixture.films.map { ($0.title, $0) }),
                                      shows: [:], seasonCounts: [:], resolveMovieCollections: true)
        settings.policies = DefaultPolicies()
        for mode in [SeriesMergeMode.both, .off, .movies, .shows, .both] {
            settings.policies.seriesMergeMode = mode
            let plan = try await ScanPlanUpdater.scan(roots: [fixture.source], drive: drive, store: store,
                                                      tmdbProvider: movies, preflightTmdb: false)
            XCTAssertEqual(plan.policySnapshot?.defaults.seriesMergeMode, mode)
            XCTAssertEqual(plan.groups.count, 3)
            let enabled = mode == .both || mode == .movies
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: [plan]).count, enabled ? 1 : 3)
            XCTAssertEqual(plan.actions.filter(\.isMovieCollectionMemberMove).count, enabled ? 3 : 0)
            XCTAssertEqual(plan.actions.filter { $0.op == "mkdir" && $0.mediaKind == "collection" }.count, enabled ? 1 : 0)
            XCTAssertFalse(plan.groups.contains(where: \.needsManualMatchReview))
            for (i, film) in fixture.films.enumerated() {
                XCTAssertTrue(plan.actions.contains { $0.fileId == "v\(i)" && $0.tmdbId == film.id })
            }
        }
    }

    @MainActor
    func testComplementChecksBroadcastSeasonBeforeChangingNumbers() async throws {
        let show = MatchInfo(kind: "tv", id: 12345, title: "逐玉", year: "2026")
        let shows = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 2, 2: 5]])
        let root = PlanRoot(folderId: "show", name: "逐玉 {tv-tmdb-12345}", parentId: "0")
        for strategy in EpisodeStrategy.allCases {
            let splitting = strategy == .splitSequential || strategy == .splitAbsolute
            var files = [CloudEntry]()
            for (spec, range) in [("1080p", 1...3), ("2160p.HDR", 3...5)] {
                for ep in range {
                    let code = splitting ? "S01E0\(ep + 2)" : "S02E0\(ep)"
                    let name = "逐玉.\(code).\(spec).mkv"
                    files.append(CloudEntry(fileId: name, fileName: name, isDir: false, size: 1024, parentFileId: "show"))
                }
            }
            var policies = DefaultPolicies()
            policies.episodeStrategy = strategy.rawValue
            let plan = try await Scanner.scan(roots: [root], drive: MockScrapeDrive(tree: ["show": files]), tmdbProvider: shows,
                                              globalPolicies: policies, planAdaptiveArchive: false, persistResult: false)
            let videos = PreviewVersions.videoActions(plan.actions)
            XCTAssertEqual(videos.count, 5, strategy.rawValue)
            XCTAssertEqual(Set(videos.compactMap(\.season)), [strategy == .merge ? 1 : 2])
            XCTAssertEqual(videos.compactMap(\.episode).sorted(), strategy == .merge || strategy == .splitAbsolute ? Array(3...7) : Array(1...5))
            XCTAssertEqual(plan.actions.filter(\.isSurplusEpisode).count, 1)
            XCTAssertEqual(Set(videos.compactMap { $0.metadataEpisode ?? $0.episode }), Set(1...5))
        }
    }

    func testLegacySurplusSettingIsLockedToRetention() throws {
        for json in ["{}", #"{"surplusFileHandling":"leaveInPlace"}"#] {
            let defaults = try JSONDecoder().decode(DefaultPolicies.self, from: Data(json.utf8))
            XCTAssertEqual(defaults.surplusFileHandling, .retention)
        }
    }

    @MainActor
    func testSeparateAnimeSeasonsInSharedSourceKeepOnlyTheirOwnOperations() async throws {
        let show = MatchInfo(kind: "tv", id: 12345, title: "星际动画", year: "2026", genreIds: [16])
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 2, 2: 2]])
        let root = PlanRoot(folderId: "shared", name: "星际动画 {tv-tmdb-12345}", parentId: "0")
        for strategy: EpisodeStrategy in [.original, .splitSequential, .splitAbsolute] {
            var policy = seasonLibrary
            policy.episodeStrategy = strategy.rawValue
            policy.mergeTvSeries = false
            var files: [CloudEntry] = []
            for episode in 1...4 {
                let code = strategy == .original && episode > 2 ? "S02E0\(episode - 2)" : "S01E0\(episode)"
                let name = "星际动画.\(code)"
                files.append(CloudEntry(fileId: "v\(episode)", fileName: name + ".mkv", isDir: false, size: 1024, parentFileId: "shared"))
                files.append(CloudEntry(fileId: "s\(episode)", fileName: name + ".zh.srt", isDir: false, size: 50, parentFileId: "shared"))
            }
            let drive = MockScrapeDrive(tree: ["shared": files, "library": []])
            let plan = try await Scanner.scan(roots: [root], drive: drive, tmdbProvider: tmdb,
                globalPolicies: policy, planAdaptiveArchive: false, persistResult: false)
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: [plan]).count, 2, strategy.rawValue)
            XCTAssertEqual(PreviewWorkspaceScope.Results([plan]).readyCards.count, 2)
            XCTAssertTrue(plan.groups.allSatisfy { $0.folderId == nil && $0.sharedSeasonRootId == "shared" })
            XCTAssertFalse(plan.actions.contains { $0.fileId == "shared" })
            let second = try XCTUnwrap(plan.groups.last)
            let local = plan.actions.filter { $0.groupId == second.id }
            XCTAssertEqual(Set(local.compactMap(\.fileId)), ["v3", "v4", "s3", "s4"])
            XCTAssertEqual(Set(local.compactMap(\.season)), [2])
            XCTAssertEqual(Set(PreviewVersions.videoActions(local).compactMap(\.episode)), strategy == .splitAbsolute ? [3, 4] : [1, 2])
            let edited = try await Scanner.replanGroup(plan: plan, groupId: second.id, info: show, drive: drive,
                strategy: strategy, tmdbProvider: tmdb, planAdaptiveArchive: false)
            XCTAssertEqual(Set(edited.actions.filter { $0.groupId == second.id }.compactMap(\.fileId)), ["v3", "v4", "s3", "s4"])
            XCTAssertEqual(edited.actions.filter { $0.groupId != second.id }, plan.actions.filter { $0.groupId != second.id })
            let archived = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: policy, drive: drive)
            let moves = archived.actions.filter { $0.kind == "file" && $0.op == "move" && $0.archiveVideoId != nil }
            XCTAssertEqual(Set(moves.compactMap(\.fileId)), ["v1","v2","v3","v4"], "\(archived.flags)")
            XCTAssertEqual(Set(moves.compactMap { $0.destLabel.map(DrivePaths.parentOf) }).count, 2)
            XCTAssertFalse(archived.actions.contains { $0.fileId == "shared" })
            XCTAssertTrue(ConflictDetector.detect(in: archived.actions).isEmpty)
        }
    }

    func testDetailParentsHideWorkFolderOnlyInDetail() {
        XCTAssertEqual(LibraryDestination.detailArchiveParent("/媒体库/剧集/猎罪图鉴 (2022) {tmdb-139797}", tv: true), "/媒体库/剧集")
        XCTAssertEqual(LibraryDestination.detailArchiveParent("媒体库/剧集/猎罪图鉴/Season 02", tv: true), "/媒体库/剧集")
        XCTAssertEqual(LibraryDestination.detailArchiveParent("/媒体库/电影/系列", tv: false), "/媒体库/电影")
        XCTAssertEqual(LibraryDestination.detailArchiveParent("/媒体库/电影/Season 02", tv: false), "/媒体库/电影")
        XCTAssertEqual(LibraryDestination.detailArchiveParent("/作品", tv: false), "/")
    }

    @MainActor
    func testCustomAnimeGroupSplitsByTargetSeasonWithoutLosingMetadata() async throws {
        let show = MatchInfo(kind: "tv", id: 12345, title: "动画剧集", year: "2026", genreIds: [16])
        var provider = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 4]])
        provider.groupMapping = [
            .init(season: 1, episode: 3): .init(season: 2, episode: 1),
            .init(season: 1, episode: 4): .init(season: 2, episode: 2)
        ]
        let root = PlanRoot(folderId: "show", name: "动画剧集 {tv-tmdb-12345}", parentId: "0")
        let files = (1...4).map { ep in
            CloudEntry(fileId: "clip\(ep)", fileName: "动画剧集.S01E0\(ep).mkv", isDir: false, size: 1024, parentFileId: "show")
        }
        let drive = MockScrapeDrive(tree: ["show": files])
        for merge in [false, true] {
            var defaults = DefaultPolicies()
            defaults.mergeTvSeries = merge
            let plan = try await Scanner.scan(roots: [root], drive: drive, tmdbProvider: provider, globalPolicies: defaults,
                planAdaptiveArchive: false, persistResult: false)
            let first = try XCTUnwrap(plan.groups.first)
            let edited = try await Scanner.replanGroup(plan: plan, groupId: first.id, info: show, drive: drive,
                episodeGroupId: "anime", episodeGroupName: "分篇", tmdbProvider: provider, planAdaptiveArchive: false)
            let videos = PreviewVersions.videoActions(edited.actions)
            XCTAssertEqual(Set(videos.compactMap(\.season)), [1, 2])
            XCTAssertEqual(Set(videos.compactMap(\.metadataSeason)), [1])
            XCTAssertEqual(Set(videos.compactMap(\.metadataEpisode)), [1, 2, 3, 4])
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: [edited]).count, merge ? 1 : 2)
            if !merge {
                let data = await PreviewWorkspaceScope.CardSource(plan: edited, grouped: true).details()
                let labels = edited.groups.map { group in
                    PreviewWorkspaceScope.CardHeading(title: group.title, year: group.year, poster: nil,
                        kind: group.kind, info: data[group.id], metadata: nil).title
                }
                XCTAssertEqual(labels, ["动画剧集 第 1 季", "动画剧集 第 2 季"])
            }
            XCTAssertEqual(edited.groups.first?.id, first.id)
            XCTAssertTrue(edited.groups.allSatisfy { $0.episodeGroupId == "anime" })
            if !merge {
                XCTAssertEqual(Set(SeriesMerger.separateSuffixes(in: edited).values), [" - S01", " - S02"])
            }
        }
    }

    func testAnimeCardIdentityUsesBroadcastSeasonAndRespectsEpisodeStrategy() {
        func draft(_ folder: String, broadcast: Int, strategy: EpisodeStrategy, merge: Bool) -> ScrapePlan {
            var plan = sourceDraft(folder, season: 1, episode: 1)
            plan.groups[0].episodeStrategy = strategy.rawValue
            plan.taskPolicy = PolicyOverride(mergeTvSeries: merge)
            let target = strategy == .merge ? 1 : broadcast
            plan.actions = [previewVideo(folder + ".mkv", season: target, episode: 1, metadataSeason: broadcast)]
            return plan
        }
        for strategy: EpisodeStrategy in [.original, .merge, .splitAbsolute, .splitSequential] {
            let first = draft("first", broadcast: 1, strategy: strategy, merge: false)
            let second = draft("second", broadcast: 2, strategy: strategy, merge: false)
            let version = draft("alt", broadcast: 2, strategy: strategy, merge: false)
            let special = draft("special", broadcast: 0, strategy: strategy, merge: false)
            let cards = PreviewWorkspaceScope.cards(in: [first, second, version, special])
            XCTAssertEqual(cards.map { $0.sources.count }, [1, 2, 1], strategy.rawValue)
            var enabled = [first, second]
            for i in enabled.indices { enabled[i].taskPolicy = PolicyOverride(mergeTvSeries: true) }
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: enabled).count, 1)
            enabled[1].groups[0].episodeGroupId = "custom"
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: enabled).count, 2)
            enabled[0].groups[0].episodeGroupId = "custom"
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: enabled).count, 1)
            enabled[0].groups[0].policyOverride = PolicyOverride(mergeSeries: false)
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: enabled).count, 2)
        }
    }

    func testComplementDefaultsAndGroupingAreIndependent() throws {
        let legacy = try JSONDecoder().decode(DefaultPolicies.self, from: Data("{}".utf8))
        XCTAssertTrue(legacy.episodeFileComplement)
        var disabled = legacy
        disabled.episodeFileComplement = false
        let data = try JSONEncoder().encode(disabled)
        XCTAssertFalse(try JSONDecoder().decode(DefaultPolicies.self, from: data).episodeFileComplement)
        let clips = [previewVideo("Show.S01E01.HDR.mkv", season: 1, episode: 1),
                     previewVideo("Show.S01E02.DV.mkv", season: 1, episode: 2)]
        for grouped in [true, false] {
            for enabled in [true, false] {
                let season = try XCTUnwrap(PreviewVersions.seasonBuckets(clips, folder: "Show", grouped: grouped,
                    complement: enabled) { _ in 1...2 }.first)
                XCTAssertEqual(season.hasMultiVersion, !enabled)
                XCTAssertEqual(season.items.count, 2)
            }
        }
    }

    @MainActor
    func testShowCardsFollowMergePolicyWithOrWithoutArchive() async throws {
        let fixture = GuangyaArchiveFixture()
        let show = MatchInfo(kind: "tv", id: 12345, title: "B剧", year: "2026")
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 1, 2: 1]])
        let settings = AppSettings.shared
        let previous = settings.policies
        defer { settings.policies = previous }
        let roots = [2,1].map { PlanRoot(folderId: "b\($0)", name: "B剧\($0) {tv-tmdb-12345}", parentId: "N") }
        var tree: [String: [CloudEntry]] = ["": [fixture.dir("archive","归档","")], "archive": []]
        for (season, root) in zip([2,1], roots) {
            tree["N", default: []].append(fixture.dir(root.folderId, root.name, "N"))
            let id = "S\(season)"
            tree[root.folderId] = [fixture.dir(id, id, root.folderId)]
            tree[id] = [CloudEntry(fileId: "v\(season)", fileName: "B剧.S0\(season)E01.mkv", isDir: false,
                                   size: 1024, parentFileId: id, etag: id)]
        }
        for archive in [true, false] {
            let account = UUID().uuidString
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(account)
            defer {
                settings.setArchiveTarget(nil, for: account)
                try? FileManager.default.removeItem(at: dir)
            }
            settings.policies = DefaultPolicies()
            if archive { settings.setArchiveTarget(.init(folderId: "archive", displayPath: "/归档"), for: account) }
            let store = PlanAndTaskStore(storageURL: dir)
            for merge in [true, false, true] {
                settings.policies.mergeTvSeries = merge
                let plan = try await ScanPlanUpdater.scan(roots: roots, drive: fixture.drive(tree, accountId: account),
                    store: store, tmdbProvider: tmdb, preflightTmdb: false)
                XCTAssertEqual(PreviewWorkspaceScope.cards(in: [plan]).count, merge ? 1 : 2)
                XCTAssertEqual(PreviewWorkspaceScope.Results([plan]).readyCards.count, merge ? 1 : 2)
                XCTAssertEqual(plan.groups.count, merge ? 1 : 2)
                XCTAssertTrue(ConflictDetector.detect(in: plan.actions).isEmpty)
                XCTAssertTrue(plan.groups.compactMap(\.archiveScanStatus).isEmpty)
                XCTAssertEqual(plan.actions.filter { $0.isVersionArchiveFolderMove }.count, archive ? plan.groups.count : 0)
                XCTAssertEqual(plan.actions.contains { $0.op == "move" && $0.fileId == "S2" && $0.destParentId == "b1" }, merge)
                XCTAssertEqual(plan.actions.flatMap(\.surplusMembers).map(\.fileId), merge ? ["b2"] : [])
                if merge { XCTAssertEqual(plan.groups[0].folderId, "b1") }
            }
        }
    }

    @MainActor
    func testComplementKeepsUninvolvedFolderAndUsesSeasonTargetBeforeLooseFiles() async throws {
        let fixture = GuangyaArchiveFixture()
        let show = MatchInfo(kind: "tv", id: 12345, title: "G剧", year: "2026")
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 24]])
        let settings = AppSettings.shared
        let previous = settings.policies
        defer { settings.policies = previous }
        settings.policies = DefaultPolicies()
        for separate in [true, false] {
            for archive in [true, false] {
                let account = UUID().uuidString
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent(account)
                defer {
                    settings.setArchiveTarget(nil, for: account)
                    try? FileManager.default.removeItem(at: temp)
                }
                if archive { settings.setArchiveTarget(.init(folderId: "archive", displayPath: "/归档"), for: account) }
                let title = "G剧 {tv-tmdb-12345}"
                let z = PlanRoot(folderId: "z", name: title, parentId: "Z")
                let v = PlanRoot(folderId: "v", name: title, parentId: "V")
                var tree: [String: [CloudEntry]] = [
                    "": [fixture.dir("archive","归档","")], "archive": [],
                    "Z": [fixture.dir("z",title,"Z")], "V": [fixture.dir("v",title,"V")],
                    "z": [fixture.dir("s","S1","z")]
                ]
                func add(_ parent: String, _ episodes: ClosedRange<Int>, _ spec: String) {
                    for n in episodes {
                        let name = String(format: "G剧.S01E%02d.%@.mkv", n, spec)
                        tree[parent, default: []].append(CloudEntry(fileId: "\(parent)-\(n)", fileName: name, isDir: false,
                            size: 1024, parentFileId: parent, etag: "\(parent)-\(n)"))
                    }
                }
                if separate {
                    add("s", 1...12, "1080p")
                    add("z", 1...18, "HDR")
                    add("v", 9...24, "4K")
                } else {
                    add("z", 1...15, "1080p")
                    add("s", 12...24, "1080p")
                }
                let store = PlanAndTaskStore(storageURL: temp)
                let drive = fixture.drive(tree, accountId: account)
                for roots in (separate ? [[v,z], [z,v]] : [[z]]) {
                    let draft = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store,
                        tmdbProvider: tmdb, preflightTmdb: false)
                    let plan = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(draft))
                    XCTAssertEqual(plan.groups.count, 1)
                    XCTAssertEqual(plan.groups.first?.folderId, "z")
                    XCTAssertFalse(plan.groups.contains(where: \.needsManualMatchReview))
                    XCTAssertTrue(ConflictDetector.detect(in: plan.actions).isEmpty)
                    let extras = try XCTUnwrap(plan.actions.first(where: \.isSurplusEpisode))
                    let retained = extras.surplusMembers.filter { $0.evidence?.isDir != true }
                    let expected = separate ? (9...18).map { "v-\($0)" } : (12...15).map { "z-\($0)" }
                    XCTAssertEqual(Set(retained.map(\.fileId)), Set(expected))
                    let files = PreviewVersions.videoActions(plan.actions)
                    XCTAssertEqual(files.count, separate ? 36 : 24)
                    XCTAssertEqual(files.filter { $0.complemented == true }.count, 24)
                    XCTAssertTrue(Set(files.compactMap(\.fileId)).isDisjoint(with: expected))
                    let versions = PreviewVersions.seasonBuckets(plan.actions, folder: title, grouped: true).flatMap(\.versions)
                    XCTAssertEqual(versions.map { $0.items.count }, separate ? [24,12] : [])
                    if separate {
                        let work = try XCTUnwrap(PreviewWorkspaceScope.works(in: [plan]).first)
                        let options = PreviewWorkspaceScope.VersionOption.options(for: work, in: plan, local: plan.actions)
                        let complete = try XCTUnwrap(options.first { $0.fileCount == 24 })
                        let other = try XCTUnwrap(options.first { $0.fileCount == 12 })
                        let onlyIndependent = complete.toggled(in: plan, options: options)
                        XCTAssertFalse(ExecutionEngine.executableActionIds(plan: onlyIndependent).contains(extras.id))
                        let onlyCombined = other.toggled(in: plan, options: options)
                        let ids = ExecutionEngine.executableActionIds(plan: onlyCombined)
                        XCTAssertTrue(ids.contains(extras.id))
                        XCTAssertFalse(onlyCombined.actions.contains { ids.contains($0.id) && other.videoIDs.contains($0.fileId ?? "") })
                    }
                    let selected = ExecutionEngine.executableActionIds(plan: plan)
                    XCTAssertTrue(selected.contains(extras.id))
                    _ = try ExecutionEngine.preparedExecution(plan: plan, actionIds: selected, appliedDirectoryIds: [])
                    if archive {
                        XCTAssertEqual(plan.actions.filter { $0.kind == "file" && $0.op == "move" && $0.archiveVideoId != nil }.count, files.count)
                    }
                }
            }
        }
    }

    @MainActor
    func testFilesAcrossSourcesOnlyComplementWhenEnabledAndComplete() async throws {
        let show = MatchInfo(kind: "tv", id: 12345, title: "逐玉", year: "2026")
        let roots = ["A", "B"].map { PlanRoot(folderId: $0, name: "逐玉 \($0) {tv-tmdb-12345}", parentId: "0") }
        var tree: [String: [CloudEntry]] = [:]
        for root in roots {
            let a = root.folderId == "A"
            for number in (a ? 1...3 : 3...5) {
                let name = "逐玉.S01E0\(number)." + (a ? "1080p" : "2160p.HDR")
                for ext in [".mkv", ".zh.srt"] {
                    tree[root.folderId, default: []].append(CloudEntry(fileId: name + ext, fileName: name + ext,
                        isDir: false, size: 1024, parentFileId: root.folderId))
                }
            }
        }
        for (enabled, count, expected) in [(true, 5, 5), (false, 5, 6), (true, 6, 6)] {
            let provider = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: count]])
            var policies = DefaultPolicies()
            policies.episodeFileComplement = enabled
            let plan = try await Scanner.scan(roots: roots, drive: MockScrapeDrive(tree: tree), tmdbProvider: provider,
                globalPolicies: policies, planAdaptiveArchive: false, persistResult: false)
            let videos = PreviewVersions.videoActions(plan.actions)
            XCTAssertEqual(videos.count, expected)
            XCTAssertEqual(Set(videos.compactMap(\.episode)), Set(1...5))
            XCTAssertEqual(plan.groups.count, 1)
            XCTAssertFalse(plan.groups.contains(where: \.needsManualMatchReview))
            XCTAssertEqual(Set(plan.actions.filter { $0.kind == "subtitle" }.compactMap(\.fileId)).count, expected)
            XCTAssertFalse(plan.actions.contains { $0.op == "delete" && $0.selected })
        }
    }

    func testVersionSuffixOnlyDisambiguatesRecognizedDifferences() {
        let first = previewVideo("Film.1080p.WEB-DL.x264.mkv")
        var planned = first
        planned.newName = "Film.mkv"
        func base(_ name: String) -> String {
            PreviewVersions.distinctBase("Film", ext: ".mkv", original: name, folder: "", media: 42, actions: [planned])
        }
        XCTAssertEqual(base("Film.1080p.WEB-DL.AVC.mkv"), "Film")
        XCTAssertTrue(base("Film.1080p.WEB-DL.H265.10bit.mkv").contains("H.265 10bit"))
        XCTAssertTrue(base("Film.1080p.BluRay.H264.mkv").contains("BluRay"))
    }

    @MainActor
    func testFishFourAudiosDoesNotRequireManualConflictReview() async throws {
        let fixture = GuangyaArchiveFixture()
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let provider = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 22]])
        let root = PlanRoot(folderId: "show", name: "人=鱼 (2026)[4K][WEB-DL][H265][10bit][60fps][DDP][FLAC] {tv tmdb-273119}", parentId: "test")
        let stem = "S01E08.2026.2160p.60fps.WEB-DL.H265.10bit.DDP.5.1"
        for suffixes in [[".4Audios", ""], ["", ".4Audios"]] {
            var tree = fixture.tree()
            tree["test"] = [fixture.dir("show", root.name, "test")]
            tree["show"] = suffixes.map { suffix in
                let name = stem + suffix + ".mkv"
                return CloudEntry(fileId: name, fileName: name, isDir: false, size: 200, parentFileId: "show")
            }
            let plan = try await Scanner.scan(roots: [root], drive: fixture.drive(tree), tmdbProvider: provider,
                globalPolicies: fixture.policies, preflightTmdb: false, persistResult: false)
            let files = PreviewVersions.videoActions(plan.actions)
            XCTAssertEqual(files.count, 2)
            XCTAssertEqual(Set(files.map(\.newName)).count, 2)
            let refreshed = PolicyResolver.applyOverrides(to: plan, global: fixture.policies)
            XCTAssertEqual(Set(PreviewVersions.videoActions(refreshed.actions).map(\.newName)).count, 2)
            XCTAssertTrue(ConflictDetector.detect(in: refreshed.actions).isEmpty)
            XCTAssertFalse(plan.actions.contains { $0.op == "unmatched" || $0.isSurplusEpisode })
            XCTAssertTrue(files.contains { PreviewVersions.extractedLabel($0, folder: root.name).contains("4音轨") })
            XCTAssertTrue(plan.actions.contains { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && $0.selected })
        }
    }

    @MainActor
    func testFish63FilesWithMixedSeasonDirectoriesAndAudioCount() async throws {
        let fixture = GuangyaArchiveFixture()
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 22]])
        let root = PlanRoot(folderId: "show", name: "人=鱼 (2026)[4K][WEB-DL][H265][10bit][60fps][DDP][FLAC] {tv tmdb-273119}", parentId: "test")
        var tree = fixture.tree()
        tree["test"] = [fixture.dir("show", root.name, "test")]
        tree["show"] = [fixture.dir("standard", "Season 1 普码", "show"), fixture.dir("high", "Season 1 SDR 60fps 高码", "show")]
        for i in 1...22 {
            let ep = String(format: "S01E%02d", i)
            let ddp = "\(ep).2026.2160p.60fps.WEB-DL.H265.10bit.DDP.5.1"
            let name = i == 8 ? ddp + ".4Audios.mkv" : "\(ep).2026.2160p.60fps.WEB-DL.FLAC.10bits.H.265.mp4"
            let sources = [("show", name), ("high", ddp + ".mkv"),
                           ("standard", "Mermaid.2026.\(ep).2160p.WEB-DL.H.265.AV3A.5.1.4.nosub.mp4")]
            for (parent, file) in sources where parent != "show" || i <= 19 {
                tree[parent, default: []].append(CloudEntry(fileId: "\(parent)-\(i)", fileName: file, isDir: false,
                    size: 1234, parentFileId: parent, etag: file))
            }
        }
        let draft = try await Scanner.scan(roots: [root], drive: fixture.drive(tree), tmdbProvider: tmdb,
            globalPolicies: fixture.policies, preflightTmdb: false, persistResult: false)
        let plan = PolicyResolver.applyOverrides(to: draft, global: fixture.policies)
        let videos = PreviewVersions.videoActions(plan.actions)
        XCTAssertEqual(videos.count, 63)
        XCTAssertEqual(Set(videos.map(\.newName)).count, 63)
        XCTAssertFalse(plan.groups.contains(where: \.needsManualMatchReview))
        XCTAssertTrue(ConflictDetector.detect(in: plan.actions).isEmpty)
        XCTAssertTrue(plan.actions.contains { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && $0.selected })
        let work = try XCTUnwrap(PreviewWorkspaceScope.works(in: [plan]).first)
        let input = WorkDetailInput(primary: .init(id: work.id, plan: plan), related: [], group: work.group,
                                    imageQuality: .standard, posterURL: nil)
        let detail = await input.prepare()
        XCTAssertEqual(detail?.fileCount, 63)
        XCTAssertEqual(detail?.pages.first?.episodes.count, 63)
        XCTAssertEqual(detail?.pages.first?.metadataRequests, [1: Set(1...22)])
        XCTAssertEqual(detail?.requests.first, detail?.pages.first?.metadataRequests)
        XCTAssertEqual(detail?.pageIDs, detail?.pages.map(\.id))
        XCTAssertEqual(detail?.versions.reduce(0) { $0 + $1.fileCount }, 63)
        var pending = previewVideo("Unknown.S01E08.mkv", season: 1, episode: 8, op: "unmatched")
        pending.blocked = "命名冲突：目标名已被占用"
        for grouped in [true, false] {
            let season = try XCTUnwrap(PreviewVersions.seasonBuckets(videos + [pending], folder: root.name, grouped: grouped).first)
            XCTAssertEqual(season.pendingCount, 1)
            let labels = PreviewVersions.compactLabelsByActionID(in: season.versions)
            XCTAssertNil(labels[pending.id])
            XCTAssertEqual(labels.count, 63)
            XCTAssertFalse(labels.values.contains("规格未识别"))
        }
    }

    @MainActor
    func testVersionSelectionOnRescanRestoresEmptyUntilInventoryChanges() async throws {
        let fixture = GuangyaArchiveFixture()
        let account = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(account)
        let settings = AppSettings.shared
        let previous = settings.policies
        defer {
            settings.policies = previous
            try? FileManager.default.removeItem(at: dir)
        }
        settings.policies = DefaultPolicies()
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let root = PlanRoot(folderId: "show", name: "人鱼 (2026) {tv tmdb-273119}", parentId: "test")
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 2]])
        let store = PlanAndTaskStore(storageURL: dir)
        func scan(_ specs: [String]) async throws -> ScrapePlan {
            var tree = fixture.tree()
            tree["test"] = [fixture.dir("show", root.name, "test")]
            tree["show"] = []
            for spec in specs {
                for episode in 1...2 {
                    let name = "人鱼.S01E0\(episode).2026.\(spec).WEB-DL.mkv"
                    tree["show"]?.append(CloudEntry(fileId: name, fileName: name, isDir: false, size: 1234,
                                                    parentFileId: "show", etag: name))
                }
            }
            _ = try await ScanPlanUpdater.scan(roots: [root], drive: fixture.drive(tree, accountId: account),
                store: store, tmdbProvider: tmdb, preflightTmdb: false)
            return try XCTUnwrap(store.pendingPlans.first)
        }
        func rows(_ plan: ScrapePlan) throws -> [PreviewWorkspaceScope.VersionOption] {
            let work = try XCTUnwrap(PreviewWorkspaceScope.works(in: [plan]).first)
            return PreviewWorkspaceScope.VersionOption.options(for: work, in: plan, local: plan.actions)
        }
        let specs = ["2160p.HDR", "1080p.SDR"]
        let draft = try await scan(specs)
        XCTAssertEqual(try rows(draft).count, 2)
        var cleared = draft
        for _ in specs {
            let options = try rows(cleared)
            cleared = try XCTUnwrap(options.first(where: \.selected)).toggled(in: cleared, options: options)
        }
        try store.saveEditedPlan(cleared, original: draft)
        let unchanged = try await scan(specs)
        XCTAssertEqual(try rows(unchanged).count, 2)
        XCTAssertFalse(try rows(unchanged).contains(where: \.selected))
        let engine = ExecutionEngine.shared
        XCTAssertFalse(engine.submitSelection(from: [unchanged], drive: fixture.drive(fixture.tree(), accountId: account)))
        XCTAssertTrue(engine.lastStartError?.contains("请至少选择 1 个版本") == true)
        let changed = try await scan(specs + ["720p.SDR"])
        XCTAssertEqual(try rows(changed).count, 3)
        XCTAssertTrue(try rows(changed).allSatisfy(\.selected))
    }

    @MainActor
    func testRescanRefreshesSurplusPolicyAndPreservesAudioVariants() async throws {
        let fixture = GuangyaArchiveFixture()
        let account = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(account)
        let settings = AppSettings.shared
        let previous = settings.policies
        defer {
            settings.setArchiveTarget(nil, for: account)
            settings.policies = previous
            try? FileManager.default.removeItem(at: dir)
        }
        settings.policies = DefaultPolicies()
        settings.setArchiveTarget(.init(folderId: "archive", displayPath: "/测试用归档目录"), for: account)
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let root = PlanRoot(folderId: "show", name: "人鱼 (2026) {tv tmdb-273119}", parentId: "test")
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 5]])
        var tree = fixture.tree()
        tree["test"] = [fixture.dir("show", root.name, "test")]
        tree["show"] = []
        for (suffix, range) in [("", 1...3), (".4Audios", 3...5)] {
            for ep in range {
                let name = "S01E0\(ep).2026.2160p.60fps.WEB-DL.H265.10bit.DDP.5.1\(suffix).mkv"
                tree["show"]?.append(CloudEntry(fileId: name, fileName: name, isDir: false, size: 1024,
                                               parentFileId: "show", etag: name))
            }
        }
        let drive = fixture.drive(tree, accountId: account)
        let store = PlanAndTaskStore(storageURL: dir)
        for enabled in [true, true, false, false] {
            settings.policies.episodeFileComplement = enabled
            _ = try await ScanPlanUpdater.scan(roots: [root], drive: drive, store: store, tmdbProvider: tmdb, preflightTmdb: false)
            let plan = try XCTUnwrap(store.pendingPlans.first)
            XCTAssertEqual(plan.policySnapshot?.defaults.surplusFileHandling, .retention)
            XCTAssertEqual(plan.policySnapshot?.defaults.episodeFileComplement, enabled)
            let videos = PreviewVersions.videoActions(plan.actions)
            XCTAssertEqual(Set(videos.map(\.newName)).count, enabled ? 5 : 6)
            XCTAssertFalse(plan.groups.contains(where: \.needsManualMatchReview))
            XCTAssertTrue(ConflictDetector.detect(in: plan.actions).isEmpty)
            XCTAssertEqual(plan.actions.filter(\.isSurplusEpisode).count, enabled ? 1 : 0)
            XCTAssertEqual(plan.actions.contains { $0.isSurplusEpisode && $0.selected }, enabled)
            let archive = plan.actions.filter { $0.archiveTargetAccountId == account && $0.op == "move" && $0.selected }
            XCTAssertEqual(archive.count, enabled ? 5 : 1)
            if enabled {
                let current = try XCTUnwrap(plan.actions.first(where: \.isSurplusEpisode))
                XCTAssertTrue(ExecutionEngine.executableActionIds(plan: plan).contains(current.id))
            } else {
                // 模拟旧版无法识别 4Audios 时，确认门槛取消了全卡勾选。
                var legacy = plan
                legacy.groups[0].confirmReasons = ["命名冲突：目标名已被占用"]
                store.savePlan(ManualConfirmation.applyGate(to: legacy))
            }
        }
    }

    @MainActor
    func testSurplusNeverMovesSourceFoldersOrAppearsInPreview() async throws {
        let fixture = GuangyaArchiveFixture()
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let provider = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 5]])
        let root = PlanRoot(folderId: "show", name: "人鱼 (2026) {tv tmdb-273119}", parentId: "test")
        let legacy = try JSONDecoder().decode(DefaultPolicies.self, from: Data("{}".utf8))
        XCTAssertEqual(legacy.surplusFileHandling, .retention)
        for existing in [true, false] {
            var tree = fixture.tree()
            tree["test"] = [fixture.dir("show", root.name, "test")]
            tree["show"] = [fixture.dir("source", "Season 1 普码", "show")]
            for (parent, spec, episodes) in [("source", "1080p", 1...4), ("show", "2160p.HDR", 2...5)] {
                for ep in episodes {
                    let name = "人鱼.S01E0\(ep).\(spec)"
                    for ext in [".mkv", ".zh.srt"] {
                        tree[parent, default: []].append(CloudEntry(fileId: name + ext, fileName: name + ext,
                            isDir: false, size: 1024, parentFileId: parent, etag: name))
                    }
                }
            }
            if existing {
                tree["archive"]?.append(fixture.dir("tv", "剧集", "archive"))
                tree["tv"] = [fixture.dir("lib", "人鱼 (2026) {tmdb-273119}", "tv")]
                tree["lib"] = [fixture.dir("season", "Season 01", "lib")]
                tree["season"] = []
            }
            do {
                let policies = fixture.policies
                let drive = fixture.drive(tree)
                let draft = try await Scanner.scan(roots: [root], drive: drive, tmdbProvider: provider,
                    globalPolicies: policies, preflightTmdb: false, persistResult: false)
                let plan = try JSONDecoder().decode(ScrapePlan.self, from: JSONEncoder().encode(draft))
                XCTAssertEqual(plan.policySnapshot?.defaults.surplusFileHandling, .retention)
                let extra = try XCTUnwrap(plan.actions.first(where: \.isSurplusEpisode))
                XCTAssertEqual(plan.actions.filter(\.isSurplusEpisode).count, 1)
                XCTAssertEqual(extra.surplusMembers.count, 3)
                XCTAssertEqual(extra.newName, "移入保留区")
                XCTAssertTrue(Set(extra.sourceIDs).isDisjoint(with: plan.actions.compactMap(\.fileId)))
                XCTAssertNil(extra.parentId)
                XCTAssertNil(extra.fileId)
                let item = try XCTUnwrap(extra.surplusFiles?.first)
                XCTAssertEqual(item.parent, "show")
                XCTAssertEqual(extra.selected, true)
                XCTAssertEqual(item.evidence?.fileId, item.fileId)
                XCTAssertTrue(ExecutionEngine.unresolvedMoves([extra], refs: [:]).isEmpty)
                XCTAssertEqual(PreviewTwoRowFilter.aggregate(plan: plan, state: .init()).statusCount(.all),
                               plan.actions.filter { !$0.isSurplusEpisode && !$0.done }.count)
                XCTAssertFalse(PreviewVersions.pendingActionsByGroup(in: plan).values.joined().contains { $0.isSurplusEpisode })
                let moves = plan.actions.filter { $0.op == "move" && $0.selected && !$0.isSurplusEpisode }
                let videos = moves.filter { $0.kind == "file" }
                XCTAssertEqual(videos.count, 5, "\(plan.flags)")
                XCTAssertEqual(moves.filter { $0.kind == "subtitle" }.count, 5)
                XCTAssertEqual(Set(videos.compactMap(\.episode)), Set(1...5))
                XCTAssertFalse(moves.contains { $0.fileId == item.fileId })
                XCTAssertFalse(plan.actions.contains { ["show", "source"].contains($0.fileId ?? "") && ["rename", "move", "delete"].contains($0.op) })
                let ids = ExecutionEngine.executableActionIds(plan: plan)
                XCTAssertEqual(ids.contains(extra.id), true)
                XCTAssertTrue(ExecutionEngine.executableActionIds(plan: plan, requested: [extra.id]).isEmpty)
                _ = try ExecutionEngine.preparedExecution(plan: plan, actionIds: ids, appliedDirectoryIds: [])
                XCTAssertTrue(ConflictDetector.detect(in: plan.actions).isEmpty)
                if existing {
                    XCTAssertTrue(videos.allSatisfy { $0.destParentId == "season" })
                } else {
                    let dirs = plan.actions.filter { $0.op == "mkdir" && ids.contains($0.id) }
                    XCTAssertEqual(dirs.count, 3)
                    XCTAssertEqual(dirs.last?.destRef, dirs.dropLast().last?.id)
                    XCTAssertTrue(videos.allSatisfy { $0.destRef == dirs.last?.id })
                }
            }
        }
    }

    func testGroupedSelectionTracksVideoSubtitleAndSharedFolderTogether() async throws {
        var plan = sourceDraft("A", name: "Show.S01E01.H265.10bit.mkv", season: 1, episode: 1)
        let group = plan.groups[0]
        func action(_ id: String, name: String, kind: String, op: String = "rename") -> PlanAction {
            PlanAction(id: id, op: op, groupId: group.id, fileId: id, parentId: "A",
                       oldName: name, newName: name, destParentId: nil, destRef: nil, kind: kind,
                       mediaKind: "tv", tmdbId: group.tmdbId, season: 1, episode: 1,
                       artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        }
        plan.actions += [action("b", name: "Show.S01E01.H264.mkv", kind: "file"),
                         action("sub", name: "Show.S01E01.H264.zh.srt", kind: "subtitle"),
                         action("folder", name: "Show", kind: "folder", op: "move")]
        plan.groups[0].actionIds = plan.actions.map(\.id)
        let info = try await mergedCardInfo([plan])
        XCTAssertEqual(info.options.count, 2)
        let row = try XCTUnwrap(info.options.first { $0.label.contains("H.264") })
        XCTAssertTrue(row.summary.contains("含字幕"))
        XCTAssertEqual(row.actions, ["b", "sub"])
        let updated = row.toggled(in: plan, options: info.options)
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: updated), ["video"])
        let after = try await mergedCardInfo([updated])
        let restore = try XCTUnwrap(after.options.first { !$0.selected })
        let all = restore.toggled(in: updated, options: after.options)
        XCTAssertEqual(Set(ExecutionEngine.executableActionIds(plan: all)), ["video","b","sub","folder"])
        let off = await PreviewWorkspaceScope.CardSource(plan: all, grouped: false).details()
        XCTAssertTrue(off[group.id]?.options.isEmpty == true)
        XCTAssertTrue(off[group.id]?.multipleVersions == true)
        let groups = PreviewWorkspaceScope.Results([plan])
        XCTAssertTrue(groups.reviewing([:]).selected.isEmpty)
        let id = groups.readyCards[0].id
        let pending = groups.reviewing([id: info])
        XCTAssertEqual(pending.selectedCardCount, 0)
        XCTAssertTrue(pending.selectionEdits(true, ids: [id]).isEmpty)
        plan.groups[0].confirmedVersionPages = ["season-1": DetailVersionReview(info.options).stamp]
        let reviewed = PreviewWorkspaceScope.Results([plan]).reviewing([id: info])
        XCTAssertEqual(reviewed.selectedCardCount, 1)
        let optedOut = try XCTUnwrap(reviewed.selectionEdits(false, ids: [id]).first?.1)
        XCTAssertEqual(optedOut.actions, plan.actions)
        XCTAssertEqual(optedOut.groups[0].confirmedVersionPages, plan.groups[0].confirmedVersionPages)
        let unchecked = PreviewWorkspaceScope.Results([optedOut]).reviewing([id: info])
        XCTAssertEqual(unchecked.selectedCardCount, 0)
        let visible = unchecked.visibleSelection(in: unchecked.sections(manual: false, category: nil, query: ""))
        XCTAssertTrue(visible.canSelect)
        XCTAssertFalse(visible.canClear)
        XCTAssertEqual(unchecked.selectionEdits(true, ids: [id]).first?.1, plan)
        let edited = row.toggled(in: plan, options: info.options)
        let newInfo = try await mergedCardInfo([edited])
        XCTAssertTrue(PreviewWorkspaceScope.Results([edited]).reviewing([id: newInfo]).selected.isEmpty)
    }

    func testMovieBatchSelectionIsScopedByFilmAndRetainsSingleVersions() async throws {
        typealias Scope = PreviewWorkspaceScope
        var plan = sourceDraft("films")
        plan.groups[0].kind = "collection"
        plan.groups[0].collectionId = 42
        plan.actions = (1...3).flatMap { film in
            (film == 3 ? ["1080p"] : ["1080p","2160p"]).map { version in
                let file = "Movie\(film).\(version).mkv"
                return PlanAction(id: file, op: "rename", groupId: "g1", fileId: file, parentId: "films",
                    oldName: file, newName: file, destParentId: nil, destRef: nil, kind: "file", mediaKind: "movie",
                    tmdbId: film, season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
            }
        }
        plan.groups[0].actionIds = plan.actions.map(\.id)
        let card = try XCTUnwrap(Scope.cards(in: [plan]).first)
        let info = try await mergedCardInfo([plan])
        let pages = Dictionary(grouping: info.options, by: \.pageID).filter { $0.value.count > 1 }
        XCTAssertEqual(Set(pages.keys), ["movie-tmdb-1","movie-tmdb-2"])
        let first = "movie-tmdb-1"
        plan.groups[0].confirmedVersionPages = [first: DetailVersionReview(try XCTUnwrap(pages[first])).stamp]
        let partial = Scope.Results([plan]).reviewing([card.id: info])
        XCTAssertEqual(partial.selectedCardCount, 1)
        XCTAssertEqual(partial.pendingVersionMessages.count, 1)
        XCTAssertEqual(partial.versions[card.id]?.canBatch, false)
        XCTAssertTrue(partial.versions[card.id]?.confirmedRows("movie-tmdb-2").isEmpty == true)
        plan.groups[0].confirmedVersionPages = pages.mapValues { DetailVersionReview($0).stamp }
        let state = Scope.CardVersions(info.options, stamps: plan.groups[0].confirmedVersionPages)
        XCTAssertTrue(state.ready)
        XCTAssertEqual(state.batchLabel, "全部保留")
        let quality = try XCTUnwrap(state.commonLabels.first { $0.contains("1080p") })
        let batch = try state.choosing(.batch(label: quality), card: card, plans: [plan.id: plan])
        let edited = try XCTUnwrap(batch.edits.first?.1)
        XCTAssertEqual(edited.actions.filter(\.selected).count, 3)
        let uniform = Scope.CardVersions(batch.rows, stamps: edited.groups[0].confirmedVersionPages)
        XCTAssertTrue(uniform.ready)
        XCTAssertEqual(uniform.batchLabel, quality)
        let reloaded = try await mergedCardInfo([edited])
        XCTAssertEqual(reloaded.options.map(\.id), batch.rows.map(\.id))
        XCTAssertEqual(reloaded.options.map(\.selected), batch.rows.map(\.selected))
        XCTAssertEqual(reloaded.options.map(\.actions), batch.rows.map(\.actions))
        let other = try XCTUnwrap(uniform.multiple["movie-tmdb-1"]?.first { !$0.selected })
        let change = try uniform.choosing(.film(page: other.pageID, option: other.id), card: card, plans: [edited.id: edited])
        let custom = try XCTUnwrap(change.edits.first?.1)
        XCTAssertEqual(Set(custom.actions.filter(\.selected).map(\.id)), ["Movie1.2160p.mkv","Movie2.1080p.mkv","Movie3.1080p.mkv"])
        let mixed = Scope.CardVersions(change.rows, stamps: custom.groups[0].confirmedVersionPages)
        XCTAssertTrue(mixed.ready)
        XCTAssertEqual(mixed.batchLabel, "自定义")
        let restored = try mixed.choosing(.batch(label: nil), card: card, plans: [custom.id: custom])
        XCTAssertEqual(restored.edits.first?.1.actions.filter(\.selected).count, 5)
        XCTAssertThrowsError(try mixed.choosing(.batch(label: "unknown"), card: card, plans: [custom.id: custom]))
    }

    func testSeasonCardUsesOnlyConfirmedPagesAndKeepsOtherSeasonIndependent() async throws {
        for count in [1, 2, 3, 4, 6, 10] {
            var plan = sourceDraft("seasons", season: 1, episode: 1)
            let multi = min(count, 4)
            plan.actions = (1...count).flatMap { season in
                (season == multi ? ["1080p", "2160p"] : ["1080p"]).map { spec in
                    previewVideo("Show.S0\(season)E01.\(spec).mkv", season: season, episode: 1)
                }
            }
            plan.groups[0].actionIds = plan.actions.map(\.id)
            let info = try await mergedCardInfo([plan])
            let page = "season-\(multi)"
            let rows = info.options.filter { $0.pageID == page }
            XCTAssertEqual(rows.count, 2)
            let unconfirmed = PreviewWorkspaceScope.CardVersions(info.options, stamps: nil)
            XCTAssertEqual(Set(unconfirmed.multiple.keys), [page])
            XCTAssertTrue(unconfirmed.confirmedRows(page).isEmpty)
            let state = PreviewWorkspaceScope.CardVersions(info.options, stamps: [page: DetailVersionReview(rows).stamp])
            XCTAssertTrue(state.ready)
            XCTAssertEqual(state.confirmedRows(page).count, 2)
            XCTAssertTrue(state.confirmedRows("season-0").isEmpty)
            var changed = info.options
            changed[changed.firstIndex { $0.pageID == page }!].selected = false
            XCTAssertFalse(PreviewWorkspaceScope.CardVersions(changed, stamps: [page: DetailVersionReview(rows).stamp]).ready)
        }
    }

    private func pendingImage(_ name: String = "poster.jpg", media: String = "movie", season: Int? = nil,
                              episode: Int? = nil, kind: String = "image", url: String? = nil) -> PlanAction {
        PlanAction(id: UUID().uuidString, op: "artwork", groupId: "g1", fileId: nil, parentId: "folder",
                   oldName: "", newName: name, destParentId: nil, destRef: nil, kind: kind, mediaKind: media,
                   tmdbId: 27205, season: season, episode: episode, artworkUrl: url, selected: false,
                   done: false, error: nil, note: nil, artworkUrlQuality: url == nil ? nil : .standard)
    }

    func testPreloadSwitchIsLocalAndOptIn() throws {
        let name = "preload-tests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.preloadArtwork)
        let policy = settings.policies
        settings.preloadArtwork = true
        XCTAssertTrue(AppSettings(defaults: defaults).preloadArtwork)
        XCTAssertEqual(settings.policies, policy)
        settings.preloadArtwork = false
        XCTAssertFalse(AppSettings(defaults: defaults).preloadArtwork)
    }

    func testPreloadFollowsPendingArtworkAndEffectiveQuality() {
        var plan = sourceDraft("tv", season: 1, episode: 1)
        let poster = pendingImage(media: "tv", url: "https://image.tmdb.org/t/p/w780/show.jpg")
        let season = pendingImage("season01-poster.jpg", media: "tv", season: 1)
        let thumb = pendingImage("foo-thumb.jpg", media: "tv", season: 1, episode: 2)
        var existing = pendingImage("season02-poster.jpg", media: "tv", season: 2)
        existing.artworkScanState = .init(alreadyPresent: true)
        var disabled = pendingImage("season03-poster.jpg", media: "tv", season: 3)
        disabled.enabled = false
        var done = pendingImage("season04-poster.jpg", media: "tv", season: 4)
        done.done = true
        var blocked = pendingImage("season05-poster.jpg", media: "tv", season: 5)
        blocked.blocked = "冲突"
        plan.actions += [thumb, season, existing, disabled, done, blocked, poster,
                         pendingImage("tvshow.nfo", media: "tv", kind: "tvshow_nfo"),
                         pendingImage("fanart.jpg", media: "tv"), pendingImage("backdrop.jpg", media: "tv"),
                         pendingImage("clearlogo.png", media: "tv", kind: "clearlogo")]
        var global = DefaultPolicies()
        global.imageQuality = .original
        func jobs() -> [ArtworkPreload.Item] {
            ArtworkPreload(plans: [plan, plan], defaults: global).items()
        }
        XCTAssertEqual(jobs().map(\.action.id), [poster.id, season.id])
        XCTAssertEqual(jobs().first?.key.url, poster.artworkUrl)
        plan.submittedActionIds = [poster.id]
        XCTAssertEqual(jobs().map(\.action.id), [season.id])
        plan.submittedActionIds = nil
        plan.taskPolicy = .init(imageQuality: .compact, downloadFanart: true, downloadClearlogo: true, downloadEpisodeThumb: true)
        XCTAssertEqual(jobs().map(\.key.role), ["poster", "season", "backdrop", "logo", "thumb"])
        XCTAssertTrue(jobs().allSatisfy { $0.key.quality == .compact && $0.key.url == nil })
        plan.groups[0].policyOverride = .init(imageQuality: .original, seasonPoster: false)
        XCTAssertEqual(jobs().map(\.key.role), ["poster", "backdrop", "logo", "thumb"])
        XCTAssertTrue(jobs().allSatisfy { $0.key.quality == .original })
        plan.groups[0].confirmRequired = true
        XCTAssertTrue(jobs().isEmpty)
        plan.groups[0].confirmRequired = false
        plan.groups[0].policyOverride = .init(scrapeEnabled: false)
        XCTAssertTrue(jobs().isEmpty)
    }

    func testPreloadWaitsUntilDuplicateChoiceIsResolved() async throws {
        let digest = String(repeating: "c", count: 32)
        var a = sourceDraft("A", hash: digest)
        var a1 = sourceDraft("A1", hash: digest)
        a.actions.append(pendingImage())
        a1.actions.append(pendingImage())
        let pending = await ArtworkPreload(plans: [a, a1], defaults: DefaultPolicies()).readyItems()
        XCTAssertTrue(pending.isEmpty)
        let chosen = await ArtworkPreload(plans: [a1], defaults: DefaultPolicies()).readyItems()
        XCTAssertEqual(chosen.map(\.action.id), [a1.actions.last?.id].compactMap { $0 })
    }

    func testPreloadUsesExactUploadBytesAcrossCacheReopen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let images = TmdbImageLoader(cacheDir: dir)
        let poster = "https://image.tmdb.org/t/p/w780/film.jpg"
        let original = Data([255, 216, 255, 224] + Array(repeating: UInt8(90), count: 32))
        let small = Data([255, 216, 255, 224] + Array(repeating: UInt8(11), count: 24))
        await images.store(data: original, for: poster)
        await images.store(data: small, for: poster.replacingOccurrences(of: "w780", with: "w185"))
        var plan = sourceDraft("film")
        let action = pendingImage(url: poster)
        plan.actions.append(action)
        let request = ArtworkPreload(plans: [plan], defaults: DefaultPolicies())
        let preloader = ArtworkFetcher(cacheDir: dir)
        await preloader.preload(request)
        let fetcher = ArtworkFetcher(cacheDir: dir)
        let bytes = try await fetcher.contentFor(action: action, config: nil)
        XCTAssertEqual(bytes, original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 2)
        let other = "https://image.tmdb.org/t/p/original/movie.jpg"
        try original.write(to: dir.appendingPathComponent(TmdbImageLoader.cacheKey(for: other) + ".jpg"))
        let detail = await images.load(urlString: other)
        XCTAssertEqual(detail, original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 3)
    }

    func testPageMenuKeepsSpecialSeasonAndMovieFallbackLabels() {
        let special = WorkPageTab(label: "特别篇", episodes: 8, versionCount: 2)
        XCTAssertEqual(special.menuTitle(), "特别篇 · 8 集 · 2 版")
        let movie = WorkPageTab(label: "第 3 项", episodes: nil, versionCount: 0)
        XCTAssertEqual(movie.menuTitle(movieTitle: "第 3 项"), "第 3 项")
        XCTAssertEqual(movie.menuTitle(movieTitle: "海上钢琴师"), "第 3 项 · 海上钢琴师")
        XCTAssertEqual(movie.menuTitle(movieTitle: ""), "第 3 项")
    }

    func testDetailVersionCardOnlyBelongsToOneSeasonOrMovie() async throws {
        for kind in ["tv", "collection"] {
            let tv = kind == "tv"
            var plan = sourceDraft("mixed")
            plan.groups[0].kind = kind
            plan.actions = (1...6).flatMap { (part: Int) in
                (part == 4 ? ["1080p","2160p"] : ["1080p"]).map { spec in
                    previewVideo("Film.S0\(part)E01.\(spec).mkv", id: tv ? 42 : part,
                                 season: tv ? part : nil, episode: tv ? 1 : nil)
                }
            }
            plan.groups[0].actionIds = plan.actions.map(\.id)
            let id = PreviewWorkspaceScope.Work.ID(plan: plan.id, group: "g1")
            let input = WorkDetailInput(primary: .init(id: id, plan: plan), related: [], group: plan.groups[0],
                                        imageQuality: .standard, posterURL: nil)
            let detail = await input.prepare()
            let snapshot = try XCTUnwrap(detail)
            let multi = tv ? "season-4" : "movie-tmdb-4"
            XCTAssertEqual(snapshot.pageIDs.count, 6)
            XCTAssertEqual(Array(snapshot.reviews.keys), [multi])
            XCTAssertEqual(snapshot.tabs.map(\.label), snapshot.pages.map(\.tabTitle))
            for (index, tab) in snapshot.tabs.enumerated() {
                let isMulti = snapshot.pageIDs[index] == multi
                let suffix = isMulti ? " · 2 版" : ""
                XCTAssertEqual(tab.versionCount, isMulti ? 2 : 0)
                XCTAssertEqual(tab.episodes, tv ? 1 : nil)
                let subtitle = tv ? "1 集" : "测试电影"
                XCTAssertEqual(tab.menuTitle(movieTitle: "测试电影"), "\(tab.label) · \(subtitle)\(suffix)")
            }
            for page in snapshot.pageIDs + snapshot.pageIDs.reversed() {
                XCTAssertEqual(snapshot.reviews[page]?.rows.count, page == multi ? 2 : nil)
                XCTAssertFalse(snapshot.needsVersionSelection(for: page))
            }
            XCTAssertEqual(snapshot.selectedFileCount, 7)
        }
    }

    func testEverySeasonHasItsOwnConfirmedVersionAndIndependentPreview() async throws {
        var plan = sourceDraft("full", season: 1, episode: 1)
        plan.actions = (1...6).flatMap { (season: Int) in
            ["1080p","2160p"].map { spec in
                previewVideo("Show.S0\(season)E01.\(spec).mkv", season: season, episode: 1)
            }
        }
        plan.groups[0].actionIds = plan.actions.map(\.id)
        let info = try await mergedCardInfo([plan])
        let id = try XCTUnwrap(PreviewWorkspaceScope.cards(in: [plan]).first?.id)
        let input = WorkDetailInput(primary: .init(id: id, plan: plan), related: [], group: plan.groups[0],
                                    imageQuality: .standard, posterURL: nil)
        let snapshot = await input.prepare()
        let stamps = try XCTUnwrap(snapshot?.reviews.mapValues(\.stamp))
        XCTAssertEqual(stamps.count, 6)
        plan.groups[0].confirmedVersionPages = stamps
        let reviewed = PreviewWorkspaceScope.Results([plan]).reviewing([id: info])
        XCTAssertEqual(reviewed.selectedCardCount, 1)
        XCTAssertTrue(reviewed.pendingVersionMessages.isEmpty)
        let options = try XCTUnwrap(reviewed.versions[id])
        for season in 1...6 {
            let rows = options.confirmedRows("season-\(season)")
            XCTAssertEqual(rows.count, 2)
            XCTAssertTrue(rows.allSatisfy { $0.season == season })
        }
    }

    func testLegacyEpisodeVersionsKeepTheSeasonSelectorWhenOnlyNamesHaveNumbers() async throws {
        var plan = sourceDraft("legacy", season: 2, episode: 1)
        plan.actions = ["1080p", "2160p"].map { spec in
            previewVideo("Show.S02E01.\(spec).mkv", episode: 1)
        }
        let source = WorkDetailInput.Source(id: .init(plan: plan.id, group: "g1"), plan: plan)
        let snapshot = await WorkDetailInput(primary: source, related: [], group: plan.groups[0],
                                             imageQuality: .standard, posterURL: nil).prepare()
        XCTAssertEqual(snapshot?.pageIDs, ["season-2"])
        XCTAssertEqual(snapshot?.reviews["season-2"]?.rows.count, 2)
    }

    func testEmptyVersionPageCanSwitchAndRestoreWithoutAffectingSiblings() async throws {
        for kind in ["tv", "collection"] {
            var plan = sourceDraft("versions")
            plan.groups[0].kind = kind
            let tv = kind == "tv"
            plan.actions = [1, 2].flatMap { (part: Int) in
                ["1080p", "2160p"].map { spec in
                    previewVideo("Title.S0\(part)E01.\(spec).mkv", id: tv ? 42 : part,
                                 season: tv ? part : nil, episode: tv ? 1 : nil)
                }
            }
            plan.groups[0].actionIds = plan.actions.map(\.id)
            let pageID = tv ? "season-1" : "movie-tmdb-1"
            let sibling = tv ? "season-2" : "movie-tmdb-2"
            func read(_ draft: ScrapePlan) async throws -> WorkDetailInput.Snapshot {
                let source = WorkDetailInput.Source(id: .init(plan: draft.id, group: "g1"), plan: draft)
                let result = await WorkDetailInput(primary: source, related: [], group: draft.groups[0],
                                                   imageQuality: .standard, posterURL: nil).prepare()
                return try XCTUnwrap(result)
            }
            var state = try await read(plan)
            let order = state.pageIDs
            for target in [1, 0, 1, 2] {
                let pick = target > (state.reviews[pageID]?.selected.count ?? 0)
                let row = try XCTUnwrap(state.versions.first { $0.pageID == pageID && $0.selected != pick })
                plan = row.toggled(in: plan, options: state.versions)
                state = try await read(plan)
                XCTAssertEqual(state.pageIDs, order)
                XCTAssertEqual(state.tabs.map(\.versionCount), [2, 2])
                let index = try XCTUnwrap(order.firstIndex(of: pageID))
                XCTAssertEqual(state.tabs[index].episodes, tv ? min(target, 1) : nil)
                XCTAssertEqual(state.fileCount, 4)
                XCTAssertEqual(state.selectedFileCount, 2 + target)
                XCTAssertEqual(state.needsVersionSelection(for: pageID), target == 0)
                XCTAssertFalse(state.needsVersionSelection(for: sibling))
                XCTAssertEqual(state.pages.first { $0.id == pageID }?.episodes.count, target)
                XCTAssertEqual(state.pages.first { $0.id == sibling }?.episodes.count, 2)
            }
        }
    }

    func testSingleFilmSizingAndVersionConfirmationAcrossScans() async throws {
        let a = sourceDraft("A", name: "Film.1080p.mkv", bytes: 2_000_000_000)
        let b = sourceDraft("B", name: "Film.2160p.mkv", bytes: 6_000_000_000)
        let info = try await mergedCardInfo([a, b])
        let card = try XCTUnwrap(PreviewWorkspaceScope.cards(in: [a, b]).first)
        let single = "movie-single"
        var plan = a
        plan.groups[0].confirmedVersionPages = [single: DetailVersionReview(info.options).stamp]
        let state = PreviewWorkspaceScope.CardVersions(info.options, stamps: plan.groups[0].confirmedVersionPages)
        let option = try XCTUnwrap(state.confirmedRows(single).first { $0.work.plan == b.id })
        XCTAssertEqual(option.sizeLabel, "6.00 GB")
        XCTAssertFalse(state.canBatch)
        let change = try state.choosing(.film(page: single, option: option.id), card: card, plans: [a.id: plan, b.id: b])
        let next = try XCTUnwrap(change.edits.first { $0.0.id == plan.id }?.1)
        let fresh = try await mergedCardInfo([next,b])
        let result = PreviewWorkspaceScope.Results([next,b]).reviewing([card.id: fresh])
        XCTAssertEqual(result.selected.map(\.plan), [b.id])
        XCTAssertEqual(result.selectedCardCount, 1)
        XCTAssertEqual(ExecutionEngine.reviewedActionIds(plan: b, included: result.selected), ["video"])
        XCTAssertTrue(ExecutionEngine.reviewedActionIds(plan: next, included: result.selected).isEmpty)
    }

    func testPartialVersionArchivesOnlyChosenVideosAndCompanions() throws {
        var draft = sourceDraft("A", name: "Show.S01E01.H265.mkv", season: 1, episode: 1)
        let group = draft.groups[0]
        draft.actions[0].newName = "Show - S01E01 - H265.mkv"
        func item(_ id: String, _ name: String, kind: String, episode: Int = 1) -> PlanAction {
            PlanAction(id: id, op: "rename", groupId: group.id, fileId: id, parentId: "A", oldName: name,
                newName: name, destParentId: nil, destRef: nil, kind: kind, mediaKind: "tv", tmdbId: group.tmdbId,
                season: 1, episode: episode, artworkUrl: nil, selected: true, done: false, error: nil, note: nil)
        }
        let extra = item("other", "Show.S01E01.H264.mkv", kind: "file")
        let extra2 = item("other2", "Show.S01E02.H264.mkv", kind: "file", episode: 2)
        let subtitle = item("keep-sub", "Show.S01E01.H265.zh.srt", kind: "subtitle")
        let otherSub = item("other-sub", "Show.S01E01.H264.zh.srt", kind: "subtitle")
        let archive = PlanAction(id: "archive-A", op: "move", groupId: group.id, fileId: "A", parentId: "source",
            oldName: "Show", newName: "Show", destParentId: "library-tv", destRef: nil, destLabel: "/媒体库/剧集",
            kind: AdaptiveDirectoryPlanner.kindAdaptiveMove, mediaKind: "tv", tmdbId: group.tmdbId,
            season: nil, episode: nil, artworkUrl: nil, selected: true, done: false, error: nil, note: nil,
            archiveTargetAccountId: draft.accountId)
        draft.actions += [extra, extra2, subtitle, otherSub, archive]
        draft.scanListings?["A"]?.append(contentsOf: [extra, extra2, subtitle, otherSub].map {
            CloudEntry(fileId: $0.fileId!, fileName: $0.oldName, isDir: false, size: 20, parentFileId: "A")
        })
        let work = try XCTUnwrap(PreviewWorkspaceScope.works(in: [draft]).first)
        let options = PreviewWorkspaceScope.VersionOption.options(for: work, in: draft, local: draft.actions)
        XCTAssertEqual(options.count, 2)
        let complete = try XCTUnwrap(PreviewWorkspaceScope.VersionOption.recommended(in: options))
        XCTAssertEqual(complete.episodes, [1, 2])
        let partial = complete.toggled(in: draft, options: options)
        let selected = Set(ExecutionEngine.executableActionIds(plan: partial))
        let moves = partial.actions.filter { $0.op == "move" && selected.contains($0.id) }
        XCTAssertEqual(Set(moves.compactMap(\.fileId)), ["A/file", "keep-sub"])
        XCTAssertTrue(moves.allSatisfy { $0.destLabel == "/媒体库/剧集/Show/Season 01" })
        let chosenVideo = try XCTUnwrap(moves.first { $0.kind == "file" })
        let libraryCopy = CloudEntry(fileId: "in-library", fileName: "Show.S01E01.H264.mkv", isDir: false)
        XCTAssertNoThrow(try TVArchiveMerger.verifyMove(chosenVideo, entries: [libraryCopy]))
        let sameName = CloudEntry(fileId: "same-name", fileName: chosenVideo.newName, isDir: false)
        XCTAssertThrowsError(try TVArchiveMerger.verifyMove(chosenVideo, entries: [sameName]))

        XCTAssertThrowsError(try ExecutionEngine.preparedExecution(plan: partial, actionIds: ["archive-A"], appliedDirectoryIds: []))
        XCTAssertNoThrow(try ExecutionEngine.preparedExecution(plan: partial, actionIds: Array(selected), appliedDirectoryIds: []))
        let candidates = PreviewWorkspaceScope.VersionCoverage.candidates(in: [partial], included: [work.id])
        XCTAssertEqual(candidates.first?.missing(expected: 2), [2])
        XCTAssertEqual(candidates.first?.missing(expected: 3), [])
        let revised = PreviewWorkspaceScope.VersionOption.options(for: work, in: partial, local: partial.actions)
        let restore = try XCTUnwrap(revised.first { !$0.selected })
        let all = restore.toggled(in: partial, options: revised)
        XCTAssertTrue(ExecutionEngine.executableActionIds(plan: all).contains("archive-A"))
        XCTAssertFalse(all.actions.contains { $0.isVersionArchive })
    }

    func testVersionLabelsShowOnlyDistinctParametersAndAccurateSize() {
        let a = "2160p · WEB-DL · 60fps · DDP / FLAC · MP4 · H.265 10bit"
        let b = "2160p · WEB-DL · 60fps · DDP5.1 · MKV · H.265 10bit"
        let labels = VersionDisplayLabels([a, b])
        XCTAssertEqual(labels.shared, ["2160p", "WEB-DL", "60fps", "H.265 10bit"])
        XCTAssertEqual(labels.differences(a), "DDP / FLAC · MP4")
        XCTAssertEqual(labels.differences(b), "DDP5.1 · MKV")
        XCTAssertEqual(VersionDisplayLabels.fileSize(118_240_000_000), "118.24 GB")
        XCTAssertNil(VersionDisplayLabels.fileSize(nil))
    }

    func testSelectionChangesKeepVersionInventoryEqual() {
        let original = sourceDraft("A", name: "Show.S01E01.mkv", season: 1, episode: 1)
        var toggled = original
        toggled.actions[0].selected = false
        toggled.groups[0].versionWorkDeselected = true
        toggled.groups[0].confirmedVersionPages = ["season-1": "stamp"]
        let inventory = PreviewWorkspaceScope.CardSource(plan: original, grouped: true).ignoringSelection()
        XCTAssertEqual(inventory, PreviewWorkspaceScope.CardSource(plan: toggled, grouped: true).ignoringSelection())
        toggled.actions[0].blocked = "待核实"
        XCTAssertNotEqual(inventory, PreviewWorkspaceScope.CardSource(plan: toggled, grouped: true).ignoringSelection())
    }

    func testSameFolderHashesDoNotDiscardUniqueEpisodes() async throws {
        let hash = String(repeating: "a", count: 32)
        var plan = sourceDraft("A", name: "Show.S01E01.mkv", hash: hash, season: 1, episode: 1)
        for i in 1...2 {
            let name = "Show.S01E0\(i).backup.mkv"
            plan.actions.append(previewVideo(name, season: 1, episode: i))
            plan.scanListings?["f1", default: []].append(CloudEntry(fileId: name, fileName: name, isDir: false,
                size: 20, parentFileId: "f1", contentHash: hash, hashAlgorithm: "MD5"))
        }
        plan.groups[0].actionIds = plan.actions.map(\.id)
        let info = try await mergedCardInfo([plan])
        let review = try XCTUnwrap(info.duplicateSets.first)
        XCTAssertEqual(review.files.count, 2)
        let raw = PreviewWorkspaceScope.Results([plan])
        let page = raw.reviewing([raw.readyCards[0].id:info])
        XCTAssertTrue(page.readyCards.isEmpty)
        let edit = try XCTUnwrap(page.keeping(review.ids[0], in: review, file: "A/file").first?.1)
        XCTAssertEqual(edit.actions.map(\.fileId), ["A/file", "Show.S01E02.backup.mkv"])
    }

    @MainActor
    func testCopiedSeriesReviewCanKeepSecondFolderAndReplanArchive() async throws {
        let fixture = GuangyaArchiveFixture()
        let account = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(account)
        let settings = AppSettings.shared
        let previous = settings.policies
        defer {
            settings.setArchiveTarget(nil, for: account)
            settings.policies = previous
            try? FileManager.default.removeItem(at: dir)
        }
        settings.policies = DefaultPolicies()
        settings.setArchiveTarget(ArchiveTargetDirectory(folderId: "archive", displayPath: "/测试用归档目录"), for: account)
        let store = PlanAndTaskStore(storageURL: dir)
        let show = MatchInfo(kind: "tv", id: 273119, title: "人鱼", year: "2026")
        let tmdb = MockScannerTmdb(movies: [:], shows: [show.title: show], seasonCounts: [show.id: [1: 2]])
        var tree = fixture.tree()
        let roots = ["A", "B"].map { PlanRoot(folderId: $0, name: "人鱼 (2026) {tv tmdb-273119}" + ($0 == "A" ? "" : " 的副本"), parentId: "test") }
        tree["test"] = roots.map { fixture.dir($0.folderId, $0.name, "test") }
        for root in roots {
            tree[root.folderId] = [1,2].map { ep in
                CloudEntry(fileId: "\(root.folderId)-\(ep)", fileName: "人鱼.S01E0\(ep).1080p.mkv",
                    isDir: false, size: 100, parentFileId: root.folderId)
            }
        }
        let drive = fixture.drive(tree, accountId: account)
        _ = try await ScanPlanUpdater.scan(roots: roots, drive: drive, store: store, tmdbProvider: tmdb, preflightTmdb: false)
        let plan = try XCTUnwrap(store.pendingPlans.first)
        let info = try await mergedCardInfo([plan])
        let copies = try XCTUnwrap(info.duplicateSets.first)
        XCTAssertFalse(copies.verified)
        let raw = PreviewWorkspaceScope.Results([plan])
        let page = raw.reviewing([raw.readyCards[0].id:info])
        let card = try XCTUnwrap(page.manualCards.first)
        let keeper = try XCTUnwrap(card.sources.first { $0.group.folderId == "B" })
        let edited = try XCTUnwrap(page.keeping(keeper.id, in: copies).first?.1)
        let refreshed = try await Scanner.restoringKeeper(keeper.group.id, in: edited, original: plan, drive: drive)
        try store.saveEditedPlan(refreshed, original: plan)
        let pending = try XCTUnwrap(PlanAndTaskStore(storageURL: dir).pendingPlans.first)
        XCTAssertEqual(pending.groups.map(\.folderId), ["B"])
        XCTAssertEqual(pending.actions.filter { $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && $0.selected }.compactMap(\.fileId), ["B"])
        XCTAssertEqual(PreviewVersions.videoActions(pending.actions).count, 2)
        XCTAssertFalse(pending.actions.contains { $0.op == "delete" && $0.selected })
    }

    func testResultCardsMergeVersionsOnlyWithinSameDriveAccount() async throws {
        let hash = String(repeating: "a", count: 32)
        for episode: Int? in [nil, 1] {
            let a = sourceDraft("电影库/A", name: "Title.1080p.mkv", hash: hash, season: episode, episode: episode)
            let b = sourceDraft("下载/B", name: "Title.2160p.mkv", hash: String(repeating: "b", count: 32), season: episode, episode: episode)
            let other = try await mergedCardInfo([a,b])
            XCTAssertTrue(other.multipleVersions)
            XCTAssertFalse(other.hasCopies)
            let same = sourceDraft("备份/C", name: "Title.1080p.mkv", hash: hash, season: episode, episode: episode, automatic: true)
            let copy = try await mergedCardInfo([a,same])
            XCTAssertTrue(copy.hasCopies)
            XCTAssertFalse(copy.multipleVersions)
            let pending = DuplicateRetentionPlanner.checkingCopies(in: same, against: [a])
            XCTAssertEqual(pending.actions.compactMap(\.duplicateEvidence).count, 1)
            let unknown = sourceDraft("其他/D", name: "Title.1080p.mkv", season: episode, episode: episode, automatic: true)
            let uncertain = try await mergedCardInfo([a,unknown])
            XCTAssertFalse(uncertain.hasCopies)
            XCTAssertFalse(uncertain.multipleVersions)
            XCTAssertTrue(uncertain.unverifiedCopies)
            XCTAssertEqual(DuplicateRetentionPlanner.checkingCopies(in: unknown, against: [a]), unknown)
            for (provider, account, binding) in [("another","cloud","same-endpoint"), ("123","second","same-endpoint"), ("123","cloud","changed")] {
                let isolated = sourceDraft("独立/E", name: "Title.1080p.mkv", hash: hash, season: episode, episode: episode,
                    account: account, binding: binding, provider: provider, automatic: true)
                XCTAssertEqual(PreviewWorkspaceScope.Results([a,isolated]).readyCards.count, 2)
                XCTAssertEqual(DuplicateRetentionPlanner.checkingCopies(in: isolated, against: [a]), isolated)
            }
        }
    }

    func testResultCardsMergeCopiesAcrossScansWithoutLosingSourceSelections() throws {
        for episode: Int? in [nil, 1] {
            let a = sourceDraft("A", hash: "abc", season: episode, episode: episode)
            var b = sourceDraft("B", hash: "abc", season: episode, episode: episode)
            let page = PreviewWorkspaceScope.Results([a, b])
            let sections = page.sections(manual: false, category: nil, query: "")
            XCTAssertEqual(sections.flatMap(\.works).count, 1)
            XCTAssertEqual(sections.flatMap(\.sourceIDs).count, 2)
            XCTAssertEqual(page.readyCards.first?.sources.map(\.path), ["/A", "/B"])
            XCTAssertEqual(page.selected.count, 2)
            XCTAssertEqual(page.selectedCardCount, 1)
            b.actions[0].selected = false
            let partial = PreviewWorkspaceScope.Results([a, b])
            XCTAssertEqual(partial.selected.map(\.plan), ["A"])
            XCTAssertEqual(partial.selectedCardCount, 1)
            b.groups[0].tmdbId = 9999
            XCTAssertEqual(PreviewWorkspaceScope.Results([a, b]).readyCards.count, 2)
            b.scanBinding = "other"
            b.groups[0].tmdbId = a.groups[0].tmdbId
            XCTAssertEqual(PreviewWorkspaceScope.Results([a, b]).readyCards.count, 2)
        }
    }

    func testMergedCardPreservesDistinctScopesAndNeverUsesNamesForIdentity() async throws {
        let a = sourceDraft("a")
        let b = sourceDraft("b", name: "Other.2160p.HDR.mkv")
        let cards = PreviewWorkspaceScope.cards(in: [a, b])
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(PreviewWorkspaceScope.recognitionCounts(cards.lazy.map { $0.primary.group }).matched, 1)
        XCTAssertEqual(cards.first?.sources.map(\.path), ["/a", "/b"])
        XCTAssertEqual(PreviewWorkspaceScope.Results([a, b]).selected.count, 2)
        let info = try await mergedCardInfo([a, b])
        XCTAssertEqual(info.scannedFiles?.count, 2)
        XCTAssertEqual(info.scannedFiles?.bytes, 40)
        XCTAssertTrue(info.multipleVersions)
        XCTAssertFalse(info.hasCopies)
        var unrelated = b
        unrelated.groups[0].tmdbId = 98
        var uncertain = b
        uncertain.groups[0].confirmRequired = true
        for other in [unrelated, uncertain, sourceDraft("c", account: "other"), sourceDraft("d", binding: "other"),
                      sourceDraft("tv", season: 1, episode: 1)] {
            XCTAssertEqual(PreviewWorkspaceScope.cards(in: [a, other]).count, 2)
        }
    }

    func testSameBytesAndFullHashAcrossNamesAreCopiesEvenWhenAutomaticMoveIsOff() async throws {
        let digest = String(repeating: "a", count: 32)
        let a = sourceDraft("a", name: "中文原片.mkv", hash: digest)
        let b = sourceDraft("b", name: "Release.2160p.mkv", hash: digest.uppercased())
        let info = try await mergedCardInfo([a, b])
        XCTAssertTrue(info.hasCopies)
        XCTAssertFalse(info.multipleVersions)
        XCTAssertEqual(info.scannedFiles?.count, 2)
        XCTAssertEqual(DuplicateRetentionPlanner.checkingCopies(in: b, against: [a]), b)
        let different = sourceDraft("c", hash: String(repeating: "b", count: 32), automatic: true)
        let files = try await mergedCardInfo([a, b, different])
        XCTAssertTrue(files.hasCopies)
        XCTAssertTrue(files.multipleVersions)
        for keep in [different, sourceDraft("d", hash: "weak", automatic: true), sourceDraft("e", hash: digest, bytes: 0, automatic: true),
                     sourceDraft("f", hash: digest, bytes: 23, automatic: true), sourceDraft("g", hash: digest, account: "other", automatic: true),
                     sourceDraft("h", hash: digest, binding: "other", automatic: true)] {
            XCTAssertEqual(DuplicateRetentionPlanner.checkingCopies(in: keep, against: [a]), keep)
        }
    }

    func testCrossScanDuplicateUsesExistingReversibleEvidenceAndExcludesSubmittedMaster() throws {
        let digest = String(repeating: "f", count: 32)
        var a = sourceDraft("a", name: "Original.mkv", hash: digest)
        let b = sourceDraft("b", name: "Copy.mkv", hash: digest, automatic: true)
        let pending = DuplicateRetentionPlanner.checkingCopies(in: b, against: [a])
        let copy = try XCTUnwrap(pending.actions.first { $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate })
        XCTAssertEqual(copy.duplicateEvidence?.primary.fileId, "a/file")
        XCTAssertEqual(copy.duplicateEvidence?.candidate.fileId, "b/file")
        XCTAssertEqual(ExecutionEngine.executableActionIds(plan: pending), [copy.id])
        XCTAssertFalse(pending.actions[0].enabled)
        XCTAssertTrue(a.actions[0].enabled)
        XCTAssertEqual(DuplicateRetentionPlanner.checkingCopies(in: pending, against: [a]), pending)
        a.submittedActionIds = ["video"]
        XCTAssertEqual(DuplicateRetentionPlanner.checkingCopies(in: b, against: [a]), b)
    }

    func testMergedSeasonsSeparateEpisodesFromVersionsAndExactCopies() async throws {
        let digest = String(repeating: "1", count: 32)
        let a = sourceDraft("a", name: "Show.S01E01.mkv", hash: digest, season: 1, episode: 1)
        let c = sourceDraft("c", name: "Show.S03E01.mkv", hash: digest, season: 3, episode: 1, automatic: true)
        let d = sourceDraft("d", name: "Show.S01E02.mkv", hash: digest, season: 1, episode: 2, automatic: true)
        let info = try await mergedCardInfo([a, c, d])
        XCTAssertEqual(info.count, 2)
        XCTAssertFalse(info.hasCopies)
        XCTAssertFalse(info.multipleVersions)
        XCTAssertEqual(DuplicateRetentionPlanner.checkingCopies(in: c, against: [a]), c)
        XCTAssertEqual(DuplicateRetentionPlanner.checkingCopies(in: d, against: [a]), d)
        let b = sourceDraft("b", name: "Show.S01E01.DV.mkv", hash: String(repeating: "2", count: 32), season: 1, episode: 1)
        let versions = try await mergedCardInfo([a, b])
        XCTAssertTrue(versions.multipleVersions)
        XCTAssertEqual(versions.count, 1)
    }

    @MainActor
    func testUnifiedResultsScopeSelectionSearchAndStaleBatchEdits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlanAndTaskStore(storageURL: dir)
        let first = makeSamplePlan()
        func copy(_ id: String, _ accountID: String, _ provider: String) -> ScrapePlan {
            ScrapePlan(id: id, accountId: accountID, provider: provider, createdAt: Date(), roots: first.roots,
                groups: first.groups, actions: first.actions, flags: [])
        }
        var second = copy("second", first.accountId, first.provider)
        second.groups[0].title = "唯一搜索结果"
        second.groups[0].confirmRequired = true
        let key = PreviewWorkspaceScope.accountKey(provider: first.provider, accountID: first.accountId)
        for draft in [first, second, copy("other", "other", first.provider), copy("otherDrive", first.accountId, "another")] {
            store.savePlan(draft)
        }
        let drafts = store.pendingDrafts(accountKey: key)
        XCTAssertEqual(Set(drafts.map(\.id)), [first.id, second.id])
        let page = PreviewWorkspaceScope.Results(drafts)
        let rows = page.ready + page.manual
        XCTAssertEqual(Set(rows.map(\.id)).count, drafts.flatMap(\.groups).count)
        XCTAssertEqual(page.sections(manual: true, category: "电影", query: " 唯一搜索 ").flatMap(\.works).map(\.id.plan), [second.id])
        XCTAssertTrue(page.sections(manual: false, category: nil, query: "唯一搜索").isEmpty)
        let edits = drafts.map { draft -> (ScrapePlan, ScrapePlan) in
            var revised = draft
            revised.flags.append("批量修改")
            return (draft, revised)
        }
        var changed = first
        changed.flags.append("更新")
        store.savePlan(changed)
        XCTAssertThrowsError(try store.saveEdits(edits))
        XCTAssertFalse(store.pendingDrafts(accountKey: key).contains { $0.flags.contains("批量修改") })
        store.savePlan(first)
        try store.saveEdits(edits)
        XCTAssertEqual(PlanAndTaskStore(storageURL: dir).pendingDrafts(accountKey: key).filter { $0.flags.contains("批量修改") }.count, 2)
    }

    func testPreviewSingleTitleKeepsOfficialTitleAndNoExtraSeasonLabel() throws {
        let payload = Data(#"{"number_of_seasons":1,"poster_path":"/show.jpg","seasons":[{"season_number":0},{"season_number":1,"name":"第1季","air_date":"2025-04-01","poster_path":"/s1.jpg"}]}"#.utf8)
        let metadata = try XCTUnwrap(PreviewWorkspaceScope.CardMetadata.season(1, from: payload))
        XCTAssertTrue(metadata.name.isEmpty)
        let info = PreviewWorkspaceScope.CardInfo(status: "已识别", count: 1, lookup: .season(show: 289116, number: 1))
        let show = PreviewWorkspaceScope.CardHeading(title: "天才，女友", year: "2025", poster: "/saved-show.jpg",
            kind: "tv", info: info, metadata: metadata)
        XCTAssertEqual(show.title, "天才，女友")
        XCTAssertEqual(show.note, "2025")
        XCTAssertEqual(show.poster, "/show.jpg")

        let withoutShow = Data(#"{"number_of_seasons":1,"seasons":[{"season_number":1,"poster_path":"/s1.jpg"}]}"#.utf8)
        let missingShow = try XCTUnwrap(PreviewWorkspaceScope.CardMetadata.season(1, from: withoutShow))
        let saved = PreviewWorkspaceScope.CardHeading(title: "天才，女友", year: "2025", poster: "/saved-show.jpg",
            kind: "tv", info: info, metadata: missingShow)
        let seasonFallback = PreviewWorkspaceScope.CardHeading(title: "天才，女友", year: "2025", poster: "",
            kind: "tv", info: info, metadata: missingShow)
        XCTAssertEqual(saved.poster, "/saved-show.jpg")
        XCTAssertEqual(seasonFallback.poster, "/s1.jpg")

        let movie = PreviewWorkspaceScope.CardHeading(title: "哈利波特与魔法石", year: "2001", poster: nil,
            kind: "movie", info: nil, metadata: nil)
        XCTAssertEqual(movie.title, "哈利波特与魔法石")
        XCTAssertEqual(movie.note, "2001")
    }

    func testWorkspaceScanBudgetsAreIndependentAndReplansCannotResetABudget() async {
        @Sendable func consumeBudget() async -> [Bool] {
            await HybridRecognitionOrchestrator.withScanBudget {
                var config = AiRecognizerConfig()
                config.maxCallsPerScan = 1
                let first = await HybridRecognitionOrchestrator.tryConsumeBudget(config: config)
                await Task.yield()
                HybridRecognitionOrchestrator.resetScanBudget()
                let afterReplan = await HybridRecognitionOrchestrator.tryConsumeBudget(config: config)
                return [first, afterReplan]
            }
        }
        async let one = consumeBudget()
        async let two = consumeBudget()
        let results = await (one, two)
        XCTAssertEqual(results.0, [true, false])
        XCTAssertEqual(results.1, [true, false])
    }

    func testScannerEndToEndScanAndReplanWithMockDrive() async throws {
        let drive = MockScrapeDrive(tree: [
            "root_movies": [
                CloudEntry(fileId: "m_dir", fileName: "Inception.1998.1080p", isDir: true, parentFileId: "root_movies"),
                CloudEntry(fileId: "t_dir", fileName: "Breaking.Bad.S01", isDir: true, parentFileId: "root_movies"),
            ],
            "m_dir": [
                CloudEntry(fileId: "m_vid", fileName: "Inception.2010.1080p.BluRay.mkv", isDir: false, size: 2_000_000_000, parentFileId: "m_dir"),
            ],
            "t_dir": [
                CloudEntry(fileId: "t_e1", fileName: "Breaking.Bad.S01E01.1080p.mkv", isDir: false, size: 1_000_000_000, parentFileId: "t_dir"),
                CloudEntry(fileId: "t_e2", fileName: "Breaking.Bad.S01E02.1080p.mkv", isDir: false, size: 1_000_000_000, parentFileId: "t_dir"),
            ],
        ])

        let tmdb = MockScannerTmdb(
            movies: [
                "inception": MatchInfo(kind: "movie", id: 27205, title: "盗梦空间", year: "2010", posterPath: "/p1.jpg", originalTitle: "Inception"),
            ],
            shows: [
                "breaking": MatchInfo(kind: "tv", id: 1396, title: "绝命毒师", year: "2008", posterPath: "/p2.jpg", originalTitle: "Breaking Bad"),
            ],
            seasonCounts: [1396: [1: 7]]
        )

        let root = PlanRoot(folderId: "root_movies", name: "影视库", parentId: "0")
        let plan = try await Scanner.scan(
            roots: [root],
            drive: drive,
            tmdbProvider: tmdb
        )

        XCTAssertFalse(plan.groups.isEmpty)
        XCTAssertTrue(plan.groups.contains(where: { $0.tmdbId == 27205 }))
        XCTAssertTrue(plan.groups.contains(where: { $0.tmdbId == 1396 }))

        let movieGroup = try XCTUnwrap(plan.groups.first { $0.tmdbId == 27205 })
        XCTAssertTrue(movieGroup.needsManualMatchReview)
        let review = plan.manualMatchSource(for: movieGroup)
        XCTAssertTrue(review.folder.compared(with: movieGroup.reviewCandidate).contains { $0.differs && $0.text.contains("1998") })
        XCTAssertFalse(review.file?.compared(with: movieGroup.reviewCandidate).contains(where: \.differs) ?? true)
        let movieActions = Set(plan.actions.filter { $0.groupId == movieGroup.id }.map(\.id))
        XCTAssertTrue(movieActions.isDisjoint(with: ExecutionEngine.executableActionIds(plan: plan)))

        let newMatch = MatchInfo(kind: "movie", id: 157336, title: "星际穿越", year: "2014", posterPath: "/inter.jpg", originalTitle: "Interstellar")
        let replanned = try await Scanner.replanGroup(
            plan: plan, groupId: movieGroup.id, info: newMatch, drive: drive, tmdbProvider: tmdb
        )
        let corrected = try XCTUnwrap(replanned.groups.first { $0.tmdbId == 157336 && $0.title == "星际穿越" })
        XCTAssertFalse(corrected.needsManualMatchReview)
        XCTAssertTrue(corrected.manualReviewReasons.isEmpty)
    }

    // MARK: - Helpers

    private func makeSamplePlan(fileOperation: String = "rename") -> ScrapePlan {
        let g1 = PlanGroup(
            id: "g1",
            kind: "movie",
            tmdbId: 27205,
            title: "盗梦空间",
            year: "2010",
            posterPath: "/p1.jpg",
            folderId: "f1",
            folderName: "Inception.2010",
            folderNewName: "盗梦空间 (2010) {tmdb-27205}",
            rating: 8.4,
            confidence: "high",
            note: nil,
            warn: nil,
            actionIds: ["a1", "a2"]
        )
        let a1 = PlanAction(
            id: "a1",
            op: fileOperation,
            groupId: "g1",
            fileId: "vid1",
            parentId: "f1",
            oldName: "Inception.2010.mkv",
            newName: "盗梦空间 (2010).mkv",
            destParentId: nil,
            destRef: nil,
            kind: "file",
            mediaKind: "movie",
            tmdbId: 27205,
            season: nil,
            episode: nil,
            artworkUrl: nil,
            selected: true,
            done: false,
            error: nil,
            note: nil
        )
        let a2 = PlanAction(
            id: "a2",
            op: "artwork",
            groupId: "g1",
            fileId: nil,
            parentId: "f1",
            oldName: "",
            newName: "poster.jpg",
            destParentId: nil,
            destRef: nil,
            kind: "image",
            mediaKind: "movie",
            tmdbId: 27205,
            season: nil,
            episode: nil,
            artworkUrl: nil,
            selected: true,
            done: false,
            error: nil,
            note: nil
        )
        return ScrapePlan(
            id: "plan_1",
            accountId: "acct_1",
            provider: "123云盘",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            roots: [PlanRoot(folderId: "0", name: "根目录")],
            groups: [g1],
            actions: [a1, a2],
            flags: []
        )
    }
}
