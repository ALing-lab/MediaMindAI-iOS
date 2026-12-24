import SwiftUI
import UIKit

// 保留初始记录，运行中的任务可能尚未写入历史。
struct TaskDetailRoute: Hashable {
    let run: TaskRun

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.run.id == rhs.run.id }
    func hash(into hasher: inout Hasher) { hasher.combine(run.id) }
}

/// 只记录这个窗口已经收起的结果；不把切换底栏、切换分段或弹出详情当成撤销。
@MainActor @Observable
final class RunningDisplayState {
    private var dismissedID: String?
    private var dismissedAttempt: String?

    private func newestAttempt(_ id: String?) -> String? {
        guard let id else { return nil }
        return PlanAndTaskStore.shared.tasks.filter { $0.executionSessionId == id }
            .max { $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt }?.id
    }

    func leftTasksTab() {
        let engine = ExecutionEngine.shared
        if engine.activeSessionId == nil {
            dismissedID = engine.resultSessionId
            dismissedAttempt = newestAttempt(dismissedID)
        }
    }

    func visibleID(active: String?, result: String?) -> String? {
        if let active { return active }
        return dismissedID == result && dismissedAttempt == newestAttempt(result) ? nil : result
    }
}

/// 本轮的一个只读截面。扫描计划只用于计数已排队的动作，不会成为任务。
struct RunningSession {
    struct Verification: Equatable {
        let id: String
        let account: String
        let plan: String
        let session: String?

        init(_ run: TaskRun) {
            id = run.id
            account = run.accountId
            plan = run.planId
            session = run.executionSessionId
        }

        func matches(_ run: TaskRun?) -> Bool {
            guard let run, !account.isEmpty else { return false }
            return self == Verification(run)
        }

        func confirmed(_ target: TaskRun, selected: TaskRun, in records: [TaskRun]) -> TaskRun? {
            guard matches(target), matches(selected), let current = records.first(where: { $0.id == id }),
                  current == target else { return nil }
            return current
        }

        // 健康写入和自动重试本身也有 prepared/uncertain；只显示自动收尾后仍未决的证据。
        static func manualCandidates(_ pending: [JournalReconciler.PendingTask], live: Set<String>,
                                     automatic: Set<String>) -> [JournalReconciler.PendingTask] {
            pending.filter { !live.contains($0.id) && !automatic.contains($0.id) && $0.actionCount > 0 }
        }
    }

    struct Lane: Identifiable {
        let id: String // DriveAccount.id；绝不用显示名、目录或作品 ID 合并账号。
        let provider: String
        var runs: [TaskRun] = []
        var progress: [TaskRun] = []
        var waiting: [QueuedTaskItem] = []
        var live: TaskRun?
        var checking = false

        var executing: Bool { !checking && live?.status == "running" }
        var status: String {
            if checking { return "正在核实" }
            if executing { return "整理中" }
            if live != nil || progress.contains(where: { $0.status == "paused" }) { return "已暂停" }
            if !waiting.isEmpty { return "排队中" }
            return !progress.isEmpty && progress.allSatisfy(RunningSession.verified) ? "已完成" : "需查看"
        }
    }

    let id: String
    let terminal: Bool
    let paused: Bool
    let cancelling: Bool
    let uncertain: Set<String>
    private(set) var lanes: [Lane] = []
    private(set) var workCount = 0
    private(set) var finishedWorks = 0
    private(set) var queuedWorks = 0
    private(set) var skipped = 0
    private(set) var failed = 0

    init(id: String, terminal: Bool, paused: Bool, cancelling: Bool, runs: [TaskRun], live: [TaskRun],
         queue: [QueuedTaskItem], plans: [ScrapePlan], uncertain: Set<String>, automatic: Set<String> = []) {
        self.id = id
        self.terminal = terminal
        self.paused = paused
        self.cancelling = cancelling
        self.uncertain = uncertain
        let liveIDs = Set(live.map(\.id))
        let members = (runs.filter { $0.executionSessionId == id && !liveIDs.contains($0.id) }
                       + live.filter { $0.executionSessionId == id })
            .sorted { $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt }
        for run in members {
            if !lanes.contains(where: { $0.id == run.accountId }) {
                lanes.append(.init(id: run.accountId, provider: run.provider))
            }
            guard let i = lanes.firstIndex(where: { $0.id == run.accountId }) else { continue }
            lanes[i].runs.append(run)
            if liveIDs.contains(run.id) {
                lanes[i].live = run
                lanes[i].checking = automatic.contains(run.id)
            }
        }
        for run in Self.progressRuns(members) {
            guard let i = lanes.firstIndex(where: { $0.id == run.accountId }) else { continue }
            lanes[i].progress.append(run)
            failed += run.failed
            guard let plan = run.executionSnapshot else { continue }
            var unfinished = Set<String>()
            for action in plan.actions {
                if !action.done || action.error != nil { unfinished.insert(action.groupId) }
                if Self.isSkip(action) {
                    skipped += 1
                    unfinished.insert(action.groupId)
                }
            }
            workCount += plan.groups.count
            if !Self.hasUncertainReceipt(for: run, in: lanes[i].runs, uncertain: uncertain) {
                finishedWorks += plan.groups.lazy.filter { !unfinished.contains($0.id) }.count
            }
        }
        for item in queue where item.executionSessionId == id {
            if !lanes.contains(where: { $0.id == item.accountId }) {
                lanes.append(.init(id: item.accountId, provider: item.provider))
            }
            guard let i = lanes.firstIndex(where: { $0.id == item.accountId }) else { continue }
            lanes[i].waiting.append(item)
            if let plan = plans.first(where: { $0.id == item.planId && $0.accountId == item.accountId }) {
                let ids = Set(item.actionIds ?? [])
                let groups = Set(plan.groups.map(\.id))
                let count = Set(plan.actions.lazy.filter {
                    !$0.groupId.isEmpty && groups.contains($0.groupId) && ids.contains($0.id)
                }.map(\.groupId)).count
                queuedWorks += count
                if !members.contains(where: { item.isRetry(of: $0, in: members) }) { workCount += count }
            }
        }
    }

    /// 只读进度投影。每条重试链按同账号、同计划、同根尝试合并，每个动作取最后一次结果；
    /// 绝不将合成的快照交给详情、核实、回滚或执行引擎。原始尝试独立保留在 Lane.runs。
    static func progressRuns(_ runs: [TaskRun]) -> [TaskRun] {
        TaskRunHistory.representatives(in: runs).map { latest in
            guard latest.retryOfRunId != nil || latest.retryRootRunId != nil else { return latest }
            let lineage = TaskRunHistory.attempts(for: latest, in: runs)
            var result = latest
            guard var snapshot = latest.executionSnapshot,
                  lineage.contains(where: { $0.id == TaskRunHistory.rootId(of: latest, in: runs) }),
                  lineage.allSatisfy({ run in
                      run.executionSnapshot?.id == run.planId && run.executionSnapshot?.accountId == run.accountId
                        && run.executionSnapshot?.actions.count == run.total
                  }) else {
                // 历史记录被删或范围不全时，最近一次尝试成功也不能证明整轮成功。
                result.executionSnapshot = nil
                return result
            }
            var actionIDs = Set<String>(), groupIDs = Set<String>()
            snapshot.actions = lineage.flatMap { item in
                item.executionSnapshot?.actions.filter { actionIDs.insert($0.id).inserted } ?? []
            }
            snapshot.groups = lineage.flatMap { item in
                item.executionSnapshot?.groups.filter { groupIDs.insert($0.id).inserted } ?? []
            }
            result.executionSnapshot = snapshot
            result.total = snapshot.actions.count
            result.succeeded = snapshot.actions.filter { $0.done && $0.error == nil && !isSkip($0) }.count
            result.failed = snapshot.actions.filter { $0.error != nil }.count
            result.completed = snapshot.actions.filter { $0.done || $0.error != nil }.count
            return result
        }
    }

    static func hasUncertainReceipt(for run: TaskRun, in runs: [TaskRun], uncertain: Set<String>) -> Bool {
        if uncertain.contains(run.id) { return true }
        guard !uncertain.isEmpty else { return false }
        let root = TaskRunHistory.rootId(of: run, in: runs)
        return runs.contains { uncertain.contains($0.id) && $0.accountId == run.accountId && $0.planId == run.planId &&
            TaskRunHistory.rootId(of: $0, in: runs) == root }
    }

    static func isSkip(_ action: PlanAction) -> Bool {
        guard action.done, let note = action.note else { return false }
        return note == "已存在，未覆盖" || note.contains("已跳过") || note.hasPrefix("没有可用的图片 URL")
    }

    static func verified(_ run: TaskRun) -> Bool {
        guard run.isSuccessful, run.succeeded == run.total, let plan = run.executionSnapshot,
              plan.actions.count == run.total else { return false }
        return plan.actions.allSatisfy { $0.done && $0.error == nil && !isSkip($0) }
    }

    var complete: Bool {
        terminal && !cancelling && !paused && !lanes.isEmpty && lanes.allSatisfy { lane in
            lane.live == nil && lane.waiting.isEmpty && !lane.progress.isEmpty
                && !lane.runs.contains { uncertain.contains($0.id) }
                && lane.progress.allSatisfy(Self.verified)
        }
    }

    // 引擎落盘后仍会写入性能日志，最后一条已核实的执行暂时还挂在本轮。
    // 此状态只衔接圆圈，绿勾仍等 complete，不替代队列或回执判定。
    var finishingVisual: Bool {
        guard !terminal, !paused, !cancelling, lanes.contains(where: { $0.live != nil }) else { return false }
        return lanes.allSatisfy { lane in
            !lane.checking && lane.waiting.isEmpty && !lane.progress.isEmpty
                && !lane.runs.contains { uncertain.contains($0.id) }
                && (lane.live.map(Self.verified) ?? true)
                && lane.progress.allSatisfy(Self.verified)
        }
    }

    var showSwitcher: Bool {
        !terminal && !paused && !cancelling && lanes.lazy.filter(\.executing).prefix(2).count == 2
    }

    func focus(_ chosen: String?) -> Lane? {
        if showSwitcher, let chosen,
           let manual = lanes.first(where: { $0.id == chosen && $0.executing }) {
            return manual
        }
        return lanes.first(where: \.executing) ?? lanes.first(where: { $0.live != nil }) ?? lanes.first
    }

    var accountSummary: String {
        let queued = queuedWorks > 0 ? " · 排队 \(queuedWorks) 部" : ""
        return "\(lanes.count) 个账号 · \(finishedWorks)/\(workCount) 部作品" + queued
    }
}

/// 可见行受限，换片、换账号和不同子任务的同名动作都使用独立标识。
struct RunningWork: Identifiable, Equatable {
    struct ID: Hashable {
        let account: String
        let run: String
        let group: String
    }

    // 过渡只记住上一次看到的标识，不保留旧的状态、计数或操作内容。
    struct Window: Equatable {
        let id: ID
        let actions: [String]
    }
    struct Transition: Equatable {
        let next: Window?
        let closing: ID?
    }
    private var window: Window { .init(id: id, actions: rows.map(\.action.id)) }

    struct Hold {
        let id: ID
        let deadline: ContinuousClock.Instant

        init(_ id: ID, prior: Hold?, now: ContinuousClock.Instant) {
            self.id = id
            // 同一作品连续收到回执，沿用最早的结束时刻，绝不因每一帧刷新而续期。
            if let prior, prior.id == id { deadline = prior.deadline }
            else { deadline = now.advanced(by: .milliseconds(330)) }
        }
    }
    struct Row: Identifiable, Equatable {
        struct ID: Hashable { let work: RunningWork.ID; let action: String }
        let id: ID
        let action: PlanAction
        let active: Bool
    }

    let id: ID
    let group: PlanGroup
    let rows: [Row]
    let finished: Bool
    let hasError: Bool
    let skipped: Bool
    let progress: String

    static let limit = 4

    private static func next(in run: TaskRun?, active: [String], previous: Window?, hold: Bool,
                             unverified: Bool) -> RunningWork? {
        guard let run, let plan = run.executionSnapshot,
              plan.id == run.planId, plan.accountId == run.accountId, plan.provider == run.provider else { return nil }
        let open = plan.actions.filter { !$0.done && $0.error == nil }
        let now = Set(active)
        let firstActive = open.first(where: { now.contains($0.id) })
        let oldID = previous?.id.run == run.id && previous?.id.account == run.accountId ? previous?.id.group : nil
        // 并发波次内优先保持仍在执行的作品。跨阶段切换不等于上一部作品完成。
        let retained = oldID.flatMap { id in
            open.first { $0.groupId == id && (firstActive == nil || now.contains($0.id)) }
        }
        let pendingWork = open.first { !$0.groupId.isEmpty }
        let interrupted = run.status == "paused" ? plan.actions.first { !$0.groupId.isEmpty && $0.error != nil } : nil
        let nextID = (retained ?? firstActive ?? pendingWork ?? interrupted)?.groupId
        guard let groupID = (hold ? oldID : nil) ?? nextID,
              let group = plan.groups.first(where: { $0.id == groupID }) else { return nil }
        let id = ID(account: run.accountId, run: run.id, group: groupID)
        let actions = plan.actions.filter { $0.groupId == groupID }
        guard !actions.isEmpty else { return nil }
        let visible = hold && id == previous?.id ? Set(previous?.actions ?? []) : []
        let closing = actions.filter { visible.contains($0.id) && ($0.done || $0.error != nil) }
        let waiting = actions.filter { !$0.done && $0.error == nil }
        let running = waiting.filter { now.contains($0.id) }
        let upcoming = waiting.lazy.filter { !now.contains($0.id) }
        let failed = run.status == "paused" && !hold ? Array(actions.lazy.filter { $0.error != nil }.prefix(1)) : []
        let window = Array((closing + failed + running + Array(upcoming.prefix(limit))).prefix(limit))
        let rows = window.map {
            Row(id: .init(work: id, action: $0.id), action: $0, active: now.contains($0.id))
        }
        let hasError = actions.contains { $0.error != nil }
        let skipped = actions.contains(where: RunningSession.isSkip)
        return .init(id: id, group: group, rows: rows,
                     finished: !unverified && !skipped && !hasError && waiting.isEmpty,
                     hasError: hasError, skipped: skipped,
                     progress: "\(actions.count - waiting.count)/\(actions.count) 项操作")
    }

    /// 始终从本轮、当前账号的快照取值。动画可以暂留旧行的位置，但不能暂留旧回执。
    static func frame(lane: RunningSession.Lane?, attempt: TaskRun?, active: [String], previous: Window?,
                      animate: Bool, uncertain: Set<String>) -> (work: Self?, transition: Transition) {
        guard let lane, !lane.checking, attempt == nil || attempt?.accountId == lane.id else {
            return (nil, .init(next: nil, closing: nil))
        }
        // 普通执行与详情页读取同一尝试；仅显式重试使用本轮已合并的去重投影。
        let retry = attempt?.retryOfRunId != nil || attempt?.retryRootRunId != nil
        let merged = attempt.flatMap { attempt -> TaskRun? in
            guard retry else { return nil }
            let projected: [TaskRun]
            if lane.runs.first(where: { $0.id == attempt.id }) == attempt {
                projected = lane.progress
            } else {
                // 引擎回执比父页面快一帧时，只重算此重试链，仍按动作 ID 去重。
                let records = lane.runs.filter { $0.id != attempt.id } + [attempt]
                projected = RunningSession.progressRuns(TaskRunHistory.attempts(for: attempt, in: records))
            }
            return projected.first { $0.id == attempt.id && $0.executionSnapshot != nil }
        }
        let run = merged ?? attempt
        let incomplete = retry && merged == nil
        let unresolved = run.map { RunningSession.hasUncertainReceipt(for: $0, in: lane.runs, uncertain: uncertain) } ?? false
        let current = next(in: run, active: active, previous: previous, hold: false,
                           unverified: incomplete || unresolved)
        let target = current?.window
        if animate, !incomplete, let previous, previous.id.account == lane.id, previous != target,
           let last = run ?? lane.progress.last(where: { $0.id == previous.id.run }),
           last.id == previous.id.run, !RunningSession.hasUncertainReceipt(for: last, in: lane.runs, uncertain: uncertain),
           let closing = next(in: last, active: active, previous: previous, hold: true, unverified: false),
           closing.id == previous.id, closing.finished || (run != nil && closing.rows.contains {
               $0.action.done || $0.action.error != nil
           }) {
            return (closing, .init(next: target, closing: closing.id))
        }
        return (current, .init(next: target, closing: nil))
    }
}

/// 进行中只展示已提交的整理；未提交的作品统一留在预览。
struct TasksTabView: View {
    private let display: RunningDisplayState
    @Binding private var selectedTab: TaskFilterTab
    private let completionVisible: Bool
    private let open: (MainRoute) -> Void

    init(selectedTab: Binding<TaskFilterTab>, display: RunningDisplayState,
         completionVisible: Bool, open: @escaping (MainRoute) -> Void) {
        _selectedTab = selectedTab
        self.display = display
        self.completionVisible = completionVisible
        self.open = open
    }


    enum TaskFilterTab: Int, CaseIterable {
        case active = 0
        case completed = 1
    }

    @ReduceDecorativeMotion private var reduceMotion
    @State private var taskViewportHeight: CGFloat = 0
    @State private var pickerHeight: CGFloat = 0
    @State private var shortPages: [TaskFilterTab: Bool] = [:]
    @State private var emptyContentHeights: [TaskFilterTab: CGFloat] = [:]
    @State private var taskMotion = PageMotion(usesOuterPan: true)
    @State private var engine = ExecutionEngine.shared
    @State private var store = PlanAndTaskStore.shared
    @State private var queue = TaskQueue.shared
    @State private var journal = OperationJournal.shared
    @State private var reconciliationNotice: (text: String, symbol: String)?
    private var reconcileHint: String? {
        get { reconciliationNotice?.text }
        nonmutating set { reconciliationNotice = newValue.map { ($0, "info.circle.fill") } }
    }
    private var reconcilingTaskIds: Set<String> { engine.manuallyVerifyingRunIds }
    @State private var pendingReconcileReasons: [String: String] = [:]
    @State private var keepUploadChoice: ReversibleWalRecord?
    private struct StopTarget: Identifiable {
        let id: String
        let counts: TaskResult.Counts
        let returnsToPreview: Bool
        var pausedRun: TaskRun? = nil
    }

    @State private var stopTarget: StopTarget?
    @State private var commandBusy = false
    @State private var pendingDeleteRun: TaskRun? = nil
    @State private var cancellation = TaskCancellation.shared
    @State private var backupChoice: TaskControl? = nil
    @State private var applyingBackupChoice = false
    @State private var assetChoice: TaskControl?
    @State private var applyingAssetChoice = false

    private var taskOverlayPresented: Bool {
        stopTarget != nil || backupChoice != nil || assetChoice != nil || keepUploadChoice != nil || pendingDeleteRun != nil
    }

    private var unverifiedAssetControls: [TaskControl] {
        cancellation.controls.values.filter { $0.state == "needs_asset_choice" }
            .sorted { $0.taskId < $1.taskId }
    }

    private var interruptedUndoControls: [TaskControl] {
        guard !engine.isRollingBack else { return [] }
        return cancellation.controls.values.filter { $0.mode == "undo" && ["requested", "undoing"].contains($0.state) }
            .sorted { $0.taskId < $1.taskId }
    }

    private var missingBackupControls: [TaskControl] {
        cancellation.controls.values.filter { $0.state == "needs_backup_choice" }
            .sorted { $0.taskId < $1.taskId }
    }

    private func requestStop(_ session: RunningSession) {
        guard !commandBusy, !session.cancelling, engine.activeSessionId == session.id else { return }
        let waiting = session.lanes.flatMap(\.waiting)
        let counts = TaskResult.sessionCounts(runs: session.lanes.flatMap(\.progress), waiting: waiting)
        withoutViewAnimation {
            stopTarget = StopTarget(id: session.id, counts: counts, returnsToPreview: !waiting.isEmpty)
        }
    }

    private func stopDialog(_ target: StopTarget) -> some View {
        let counts = target.counts
        let queueMessage = target.returnsToPreview ? "尚未启动的排队任务会退回预览。" : ""
        return TaskConfirmDialog(
            title: taskCopy("停止本次整理？"),
            message: "已完成的 \(counts.success) 项保持不变，剩余 \(counts.remaining) 项暂不执行。正在写入的操作会先核实结果。\(queueMessage)已开始的任务可在详情页继续。",
            confirmText: taskCopy("停止任务"), destructive: false, reduceMotion: reduceMotion, cancelText: taskCopy("返回"),
            finish: { accepted in
                guard stopTarget?.id == target.id else { return }
                withoutViewAnimation { stopTarget = nil }
                guard accepted else { return }
                if var run = target.pausedRun {
                    guard run.status == "paused", store.tasks.contains(run), engine.liveRun(id: run.id) == nil,
                          !engine.isRollingBack, !reconcilingTaskIds.contains(run.id) else { return }
                    run.status = "stopped"
                    run.message = "已停止"
                    run.finishedAt = Date()
                    store.saveTask(run)
                    engine.finishSessionIfDrained(run.executionSessionId)
                } else {
                    cancelSession(target.id)
                }
            }
        ) {
            TaskDialogRow(title: "已完成", value: "\(counts.success) 项")
            if counts.failed > 0 { TaskDialogRow(title: "失败", value: "\(counts.failed) 项") }
            TaskDialogRow(title: "未执行", value: "\(counts.notRun) 项")
        }
        .presentationBackground(.clear)
        .interactiveDismissDisabled()
    }

    private func cancelSession(_ id: String) {
        guard !commandBusy, !engine.isRollingBack else { return }
        commandBusy = true
        Task {
            defer { commandBusy = false }
            guard id == engine.activeSessionId else { reconcileHint = "本轮状态已变化，请重新查看"; return }
            if !(await engine.cancelSession(id: id)) {
                reconcileHint = engine.lastStartError ?? "未能停止全部任务，请检查未完成的操作"
            }
        }
    }

    private func activeCount(_ active: String?, paused: [TaskRun]) -> Int {
        var ids = Set(paused.map { $0.executionSessionId ?? $0.id })
        if let active { ids.insert(active) }
        for item in queue.items { ids.insert(item.executionSessionId ?? item.id) }
        return ids.count
    }

    private func history(_ runs: [TaskRun], active: String?) -> [TaskRun] {
        var busy = Set(runs.filter { ["running", "paused"].contains($0.status) }.compactMap(\.executionSessionId))
        busy.formUnion(queue.items.compactMap(\.executionSessionId))
        if let active { busy.insert(active) }
        return TaskRunHistory.sessionRepresentatives(in: runs.filter { run in
            ["done", "failed", "stopped", "no_changes"].contains(run.status)
                && !busy.contains(run.executionSessionId ?? "")
        })
    }

    // 两页和标题共享本轮计算结果。手指拖动只更新分页进度。
    private struct TaskSections {
        let session: RunningSession?
        let restored: TaskRun?
        let paused: [TaskRun]
        let completed: [TaskRun]
        let activeCount: Int
    }

    private func taskStatusPicker(activeCount: Int) -> some View {
        NativeSegments(label: "任务状态", selection: $selectedTab, values: TaskFilterTab.allCases) { tab in
            tab == .completed ? "已完成" : "进行中 (\(activeCount))"
        }
        .background {
            TwoPagePan(area: .listOutsideControl,
                       position: { taskMotion.indicatorIndex ?? CGFloat(selectedTab.rawValue) },
                       move: { taskMotion.commands.send(.scrub($0)) },
                       finish: { taskMotion.commands.send(.snap($0 ?? selectedTab.rawValue)) })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private func taskPageContent(_ sections: TaskSections, pendingChecks: [JournalReconciler.PendingTask]) -> some View {
        let pageHeight = max(0, taskViewportHeight - pickerHeight)
        let shortPage = shortPages[selectedTab] ?? true
        return ScrollView {
            VStack(spacing: 0) {
                taskStatusPicker(activeCount: sections.activeCount)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pickerHeight = $0 }

                // 横滑落位前仍按原页计算纵向范围，短页也要给相邻页留出完整可见高度。
                InlineSegmentedPager(pages: TaskFilterTab.allCases, selection: $selectedTab,
                                     initialHeight: 1, motion: taskMotion,
                                     shortPageViewport: pageHeight) { tab in
                    taskPageRows(for: tab, sections: sections, pendingChecks: pendingChecks, emptyHeight: pageHeight)
                        .frame(maxWidth: .infinity, alignment: .top)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            }
            .background(alignment: .top) {
                // Read the outer ScrollView's safe-area-adjusted viewport without adding a scroll row.
                Color.clear
                    .containerRelativeFrame(.vertical)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { taskViewportHeight = $0 }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .scrollBounceBehavior(.always, axes: .vertical)
        .scrollIndicators(shortPage || pageHeight == 0 ? .hidden : .automatic, axes: .vertical)
        .background {
            ZStack(alignment: .top) {
                TaskRedesignTheme.page.ignoresSafeArea()
                LinearGradient(colors: [TaskRedesignTheme.centerGlow, TaskRedesignTheme.page],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 200).ignoresSafeArea(edges: .top).accessibilityHidden(true)
            }
        }
    }

    private func emptyTaskHint(for tab: TaskFilterTab) -> some View {
        ContentUnavailableView(
            tab == .active ? "暂无进行中的任务" : "暂无已完成任务",
            systemImage: tab == .active ? "bolt.circle" : "checkmark.circle",
            description: Text(tab == .active
                              ? "在「预览」点云盘名，进入「识别结果」执行整理后，可在这里查看进度。"
                              : "已完成和已停止的整理记录会保存在这里，可查看详情、日志和可撤销的操作。")
        )
        .textSelection(.disabled)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func taskPageRows(for tab: TaskFilterTab, sections: TaskSections, pendingChecks: [JournalReconciler.PendingTask], emptyHeight: CGFloat) -> some View {
        let showRecovery = tab == .active && !pendingChecks.isEmpty
        let hasBanners = !missingBackupControls.isEmpty || !unverifiedAssetControls.isEmpty || !interruptedUndoControls.isEmpty || reconcileHint != nil || showRecovery
        let isTabEmpty = tab == .active ? sections.activeCount == 0 && sections.session == nil : sections.completed.isEmpty
        if isTabEmpty && !hasBanners {
            emptyTaskHint(for: tab)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { emptyContentHeights[tab] = $0 }
                .onGeometryChange(for: Bool.self) { $0.size.height <= emptyHeight + 0.5 } action: { shortPages[tab] = $0 }
                .padding(.top, max(0, (emptyHeight - (emptyContentHeights[tab] ?? emptyHeight)) / 2))
        } else {
            LazyVStack(spacing: 12) {
                ForEach(interruptedUndoControls) { control in
                    Button("撤销中断，继续处理（\(control.taskId)）") {
                        continueUndoPreservingAssets(control, resumeExisting: true)
                    }
                    .font(.footnote).padding(12)
                    .disabled(applyingAssetChoice || engine.isRollingBack)
                }
                ForEach(unverifiedAssetControls) { control in
                    Button("撤销暂停：\(control.unverifiedAssetIds.count) 项旧素材需确认转存") {
                        assetChoice = control
                    }
                    .font(.footnote).padding(12).disabled(applyingAssetChoice)
                }
                ForEach(missingBackupControls) { control in
                    Button("撤销暂停：\(control.missingBackupIds.count) 项备份缺失，选择处理方式") {
                        backupChoice = control
                    }
                    .font(.footnote)
                    .padding(12)
                }


                if let reconcileHint {
                    HStack(spacing: 8) {
                        Image(systemName: reconciliationNotice?.symbol ?? "info.circle.fill")
                            .foregroundStyle(MMTheme.accent)
                        Text(reconcileHint).font(.footnote)
                        Spacer()
                        Button("关闭") { self.reconcileHint = nil }
                            .font(.caption)
                            .foregroundStyle(MMTheme.accent)
                    }
                    .padding(12)
                    .modifier(WorkCardSurface(radius: 12))
                }

                if showRecovery {
                    reconciliationBanner(pendingChecks)
                }

                if isTabEmpty {
                    emptyTaskHint(for: tab)
                        .padding(.top, 48)
                } else if tab == .active {
                    activeTabContent(sections)
                } else {
                    completedTabContent(sections.completed, pendingChecks: pendingChecks)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 24)
            .onGeometryChange(for: Bool.self) { $0.size.height <= emptyHeight + 0.5 } action: { shortPages[tab] = $0 }
        }
    }

    private func reconciliationBanner(_ pending: [JournalReconciler.PendingTask]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("有 \(pending.count) 个任务待核实", systemImage: "exclamationmark.triangle.fill")
                .font(.footnote.weight(.medium)).foregroundStyle(.orange)
            if pending.count == 1, let task = pending.first {
                reconciliationButton(taskId: task.id, title: "手动核实 · \(task.id)", busyTitle: "核实中…")
            } else {
                Menu {
                    ForEach(pending) { task in
                        Button("\(task.id) · \(task.actionCount) 项待核实") {
                            Task { await runReconcile(taskId: task.id) }
                        }
                        .disabled(reconcilingTaskIds.contains(task.id))
                    }
                } label: {
                    Text("选择任务核实")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .foregroundStyle(MMTheme.accent)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }
                .disabled(engine.isRollingBack)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .modifier(WorkCardSurface(radius: 14))
    }

    private func reconciliationButton(taskId: String, title: String, busyTitle: String) -> some View {
        let busy = reconcilingTaskIds.contains(taskId)
        return Button {
            Task { await runReconcile(taskId: taskId) }
        } label: {
            HStack(spacing: 6) {
                ZStack {
                    if busy { ProgressView().controlSize(.small) }
                    else { Image(systemName: pendingReconcileReasons[taskId] == nil ? "arrow.clockwise" : "clock") }
                }
                .frame(width: 16)
                ZStack {
                    Text(title).hidden()
                    Text(busyTitle).hidden()
                    Text(busy ? busyTitle : title)
                }
                .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .foregroundStyle(.white)
            .background(MMTheme.actionOrange, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy || engine.isRollingBack || engine.isCancellingSession)
    }

    private var taskPage: some View {
        let live = engine.currentRuns
        let liveIDs = Set(live.map(\.id))
        let runs = store.tasks.filter { !liveIDs.contains($0.id) } + live
        let visible = TaskRunHistory.representatives(in: runs).filter { run in
            !queue.items.contains { $0.isRetry(of: run, in: runs) }
        }
        let automatic = engine.automaticallyVerifyingRunIds
        let paused = visible.filter {
            !liveIDs.contains($0.id) && !automatic.contains($0.id) && ($0.status == "paused" || $0.status == "running")
        }
        let journalPending = journal.uncertainRows()
        let walPending = ReversibleWalStore.shared.uncertainRecords()
        let pending = RunningSession.Verification.manualCandidates(
            JournalReconciler.pendingTasks(journal: journalPending, wal: walPending),
            live: liveIDs, automatic: automatic)
        let activeID = engine.activeSessionId
        let id = display.visibleID(active: activeID, result: engine.resultSessionId)
        let restored = TaskRunHistory.interruptedWork(session: activeID, paused: paused, live: live)
        let session = id.map { id in
            RunningSession(id: id, terminal: activeID == nil, paused: restored != nil || engine.isPaused,
                           cancelling: engine.isCancellingSession, runs: store.tasks, live: live,
                           queue: queue.items, plans: store.plans, uncertain: Set(pending.map(\.id)).union(automatic),
                           automatic: automatic)
        }.flatMap { $0.lanes.isEmpty ? nil : $0 }
        let sections = TaskSections(session: session, restored: restored, paused: paused.filter { $0.id != restored?.id },
                                    completed: history(visible, active: activeID), activeCount: activeCount(activeID, paused: paused))
        // 核实和继续并入原作品卡。其他尝试的恢复入口与核实提示仍独立显示。
        return taskPageContent(sections, pendingChecks: pending.filter { $0.id != restored?.id })
            .softTopScrollEdge()
            .fullScreenCover(item: $stopTarget, content: stopDialog)
    }

    private var taskPageWithRecovery: some View {
        taskPage
            .sheet(item: $backupChoice) { control in
                NavigationStack {
                    Form {
                        Section {
                            Text("原备份已缺失。继续后将尝试采用本任务当前生成的文件，或重新刮削补齐；这些文件不是原备份。无法核验的文件不会被覆盖。")
                            ForEach(control.missingBackupIds, id: \.self) { actionId in
                                let row = ReversibleWalStore.shared.find(taskId: control.taskId, actionId: actionId)
                                Text(row?.before?.name ?? actionId)
                            }
                        }
                        Button("同意以新文件补齐并继续撤销", role: .destructive) {
                            continueUndoWithSubstitutions(control)
                        }
                        .disabled(applyingBackupChoice)
                        Button("暂不处理，保留当前文件") { backupChoice = nil }
                            .disabled(applyingBackupChoice)
                    }
                    .navigationTitle("缺失备份处理")
                    .interactiveDismissDisabled(applyingBackupChoice)
                }
            }
            .alert("确认转存旧素材？", isPresented: Binding(get: { assetChoice != nil }, set: { if !$0 { assetChoice = nil } }), presenting: assetChoice) { control in
                Button("确认转存并继续撤销") {
                    continueUndoPreservingAssets(control)
                }
                Button("取消", role: .cancel) { assetChoice = nil }
            } message: { control in
                let rows = ReversibleWalStore.shared.rows(taskId: control.taskId)
                let names = control.unverifiedAssetIds.map { id in rows.first(where: { $0.id == id })?.after?.name ?? id }
                Text("以下旧素材缺少内容摘要，可能包含后续修改。确认后只将当前素材移动到可恢复的撤销保留区，不删除：\n" + names.joined(separator: "\n"))
            }
    }

    var body: some View {
        taskPageWithRecovery
            .alert("保留云盘上的素材？", isPresented: Binding(get: { keepUploadChoice != nil }, set: { if !$0 { keepUploadChoice = nil } }), presenting: keepUploadChoice) { row in
                Button("保留并继续") {
                    Task { await keepUploadAndContinue(row) }
                }
                Button("取消", role: .cancel) { keepUploadChoice = nil }
            } message: { row in
                Text(TaskUploadRecovery.confirmationMessage(row))
            }
            .alert(
                "删除本次整理记录？",
                isPresented: Binding(get: { pendingDeleteRun != nil }, set: { if !$0 { pendingDeleteRun = nil } }),
                presenting: pendingDeleteRun
            ) { target in
                Button("删除本次记录", role: .destructive) {
                    let isActive = engine.liveRun(id: target.id) != nil
                    store.deleteTask(id: target.id, allowPaused: !isActive)
                    pendingDeleteRun = nil
                }
                Button("取消", role: .cancel) { pendingDeleteRun = nil }
            } message: { _ in
                Text("仅删除本次整理的本地记录。其他记录仍保留，较早的一次可能重新显示在任务中心。不影响网盘文件。若需要撤销本次操作，请保留此记录。")
            }
    }

    private func continueUndoWithSubstitutions(_ control: TaskControl) {
        guard !applyingBackupChoice else { return }
        guard !engine.isRollingBack && !engine.isRunning && !engine.isCancellingSession else {
            reconcileHint = "其他任务正在执行或撤销，请等待其停止后重试"
            return
        }
        guard let account = AccountStore.shared.accounts.first(where: { $0.id == control.accountId }) else {
            reconcileHint = "原任务所属云盘账号已删除或不可用"
            backupChoice = nil
            return
        }
        applyingBackupChoice = true
        Task { @MainActor in
            defer { applyingBackupChoice = false; backupChoice = nil }
            do {
                guard !engine.isRollingBack && !engine.isRunning && !engine.isCancellingSession else {
                    reconcileHint = "其他任务正在执行或撤销，请等待其停止后重试"
                    return
                }
                let drive = try AccountStore.shared.buildDrive(for: account)
                let request = try cancellation.request(taskId: control.taskId, accountId: control.accountId, undo: true,
                                                       acceptedSubstitutions: control.missingBackupIds)
                let result = await cancellation.apply(control: request, drive: drive)
                reconcileHint = result.state == "completed" ? "已补齐并完成撤销" : "撤销仍有缺失备份、冲突或待核实日志，请核实后重试"
            } catch {
                reconcileHint = "继续撤销失败：\(error.localizedDescription)"
            }
        }
    }

    private func continueUndoPreservingAssets(_ control: TaskControl, resumeExisting: Bool = false) {
        guard !applyingAssetChoice && !engine.isRollingBack && !engine.isCancellingSession else { return }
        guard !engine.isRunning else {
            reconcileHint = "其他任务正在执行，请等待其停止后重试"
            return
        }
        guard let account = AccountStore.shared.get(id: control.accountId),
              let drive = try? AccountStore.shared.buildDrive(for: account) else {
            reconcileHint = "原任务所属云盘账号不可用，未执行转存"
            assetChoice = nil
            return
        }
        applyingAssetChoice = true
        assetChoice = nil
        Task { @MainActor in
            defer { applyingAssetChoice = false }
            do {
                guard !engine.isRollingBack && !engine.isRunning && !engine.isCancellingSession else {
                    reconcileHint = "其他任务正在执行或撤销，请等待其停止后重试"
                    return
                }
                let request: TaskControl
                if resumeExisting {
                    guard let current = cancellation.controls[control.taskId], current.mode == "undo",
                          ["requested", "undoing"].contains(current.state) else { return }
                    request = current
                } else {
                    request = try cancellation.request(taskId: control.taskId, accountId: control.accountId, undo: true,
                        acceptedUnverifiedAssetIds: control.unverifiedAssetIds)
                }
                let result = await cancellation.apply(control: request, drive: drive)
                let summary = ExecutionEngine.rollbackSummary(runId: control.taskId)
                reconcileHint = result.state == "completed"
                    ? "撤销完成：已处理 \(summary.undone) 项，其中转存保留 \(summary.preservedAssets) 项"
                    : "撤销暂停：已处理 \(summary.undone) 项，其中转存保留 \(summary.preservedAssets) 项，请核实后继续"
            } catch { reconcileHint = "继续撤销失败：\(error.localizedDescription)" }
        }
    }

    // MARK: - 进行中标签页

    @ViewBuilder
    private func activeTabContent(_ sections: TaskSections) -> some View {
        if let session = sections.session {
            let recovery = sections.restored.map(recoveryControl)
            RunningStage(session: session, selected: selectedTab == .active, busy: commandBusy,
                         completionVisible: completionVisible && !taskOverlayPresented,
                         openTask: openTask, display: display, recovery: recovery,
                         cancel: { requestStop(session) })
                .id(session.id)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.96)))
            if let recovery, recovery.needsCheck && !recovery.checking {
                if let reason = pendingReconcileReasons[recovery.run.id] {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
                reconciliationButton(taskId: recovery.run.id, title: "仅核实，不继续", busyTitle: "核实中…")
                    .disabled(commandBusy || session.cancelling)
            }
            if let reason = engine.blockingQueueMessage {
                Text(reason).font(.footnote).foregroundStyle(.secondary)
            }
        }
        // 中断及旧队列的恢复入口保留；正常排队数已包含在本轮进度，无需逐条卡片。
        ForEach(sections.paused) { run in pausedRecovery(run) }
        ForEach(queue.items) { item in
            if item.executionSessionId == nil || item.executionSessionId != sections.session?.id
                || engine.blockingQueueMessage != nil || (!engine.isRunning && !engine.isPaused) {
                queuedRecovery(item)
            }
        }
    }

    // MARK: - 已完成标签页

    @ViewBuilder
    private func completedTabContent(_ completedRuns: [TaskRun], pendingChecks: [JournalReconciler.PendingTask]) -> some View {
        let counts = Dictionary(uniqueKeysWithValues: pendingChecks.map { ($0.id, $0.actionCount) })
        let index = TaskRunHistory.CompletedIndex(store.tasks)
        let reversible = ReversibleWalStore.shared.rollbackableTaskIDs()
            .union(OperationJournal.shared.rows.lazy.filter(\.isReversible).map(\.runId))
        ForEach(completedRuns) { run in
            let members = index.members(of: run)
            completedTaskCard(run, members: members, pendingCount: members.reduce(0) { $0 + (counts[$1.id] ?? 0) },
                              attempts: index.attemptCount(of: run),
                              hasUndo: members.contains { $0.succeeded > 0 && reversible.contains($0.id) })
        }
    }

    private func openTask(_ run: TaskRun) {
        open(.task(TaskDetailRoute(run: run)))
    }

    @discardableResult
    private func continuePaused(_ run: TaskRun, plan: ScrapePlan, drive: any CloudDrive) -> Bool {
        let run = TaskUploadRecovery.settle(run)
        guard run.status == "paused" else { return false }
        guard let captured = run.executionSnapshot else {
            reconcileHint = "旧任务缺少执行范围，不能自动扩大续跑；请重新扫描确认"
            return false
        }
        let ids = captured.actions.filter { !$0.done && ExecutionEngine.execOps.contains($0.op) }.map(\.id)
        guard Set(ids).isSubset(of: Set(plan.actions.map(\.id))), engine.enqueueOrStart(plan: plan, drive: drive, actionIds: ids, retryOfRunId: run.id) else {
            reconcileHint = engine.lastStartError ?? "原动作已变更，请重新扫描确认"
            return false
        }
        // 父尝试仅在引擎实际启动重试时收口；排队或启动失败不提前改写暂停状态。
        return true
    }

    private func keepUploadAndContinue(_ row: ReversibleWalRecord) async {
        guard engine.beginManualVerification(row.taskId) else { return }
        defer { engine.endManualVerification(row.taskId) }
        do {
            try await TaskUploadRecovery.keep(row)
            pendingReconcileReasons.removeValue(forKey: row.taskId)
            reconcileHint = "已保留 \(row.after?.name ?? "现有素材")，此项记为跳过"
            guard !TaskUploadRecovery.needsReconciliation(row.taskId),
                  let current = store.tasks.first(where: { $0.id == row.taskId && $0.status == "paused" }) else { return }
            guard let plan = store.plans.first(where: { $0.id == current.planId && $0.accountId == current.accountId }) else {
                reconcileHint = "已保留现有素材。找不到原计划，无法继续任务"
                return
            }
            continuePaused(current, plan: plan, drive: try TaskUploadRecovery.drive(for: current))
        } catch {
            reconcileHint = error.localizedDescription
        }
    }

    private func recoveryControl(_ run: TaskRun) -> RunningStage.Recovery {
        let checking = reconcilingTaskIds.contains(run.id)
        let pending = TaskUploadRecovery.needsReconciliation(run.id)
        let upload = TaskUploadRecovery.candidate(run)
        let title = upload != nil ? "保留并继续" : (pending ? "核实后继续" : "查看详情并继续")
        return .init(run: run, checking: checking, needsCheck: pending, title: title,
                     disabled: checking || engine.isRollingBack || (upload != nil && engine.isRunning)) {
            guard !commandBusy, !engine.isCancellingSession, !engine.isRollingBack,
                  !reconcilingTaskIds.contains(run.id), engine.liveRun(id: run.id) == nil,
                  store.tasks.first(where: { $0.id == run.id }) == run else { return }
            if let upload {
                keepUploadChoice = upload
                return
            }
            Task {
                if pending { await runReconcile(taskId: run.id) }
                guard !Task.isCancelled, !engine.isCancellingSession, !engine.isRollingBack,
                      !reconcilingTaskIds.contains(run.id), !TaskUploadRecovery.needsReconciliation(run.id),
                      engine.liveRun(id: run.id) == nil,
                      let current = store.tasks.first(where: { $0.id == run.id && $0.status == "paused" }),
                      RunningSession.Verification(run).matches(current),
                      !queue.items.contains(where: { $0.isRetry(of: current, in: store.tasks) }) else { return }
                guard let plan = store.plans.first(where: { $0.id == current.planId && $0.accountId == current.accountId }) else {
                    reconcileHint = "找不到原计划，无法继续任务"
                    return
                }
                do {
                    continuePaused(current, plan: plan, drive: try TaskUploadRecovery.drive(for: current))
                } catch {
                    reconcileHint = error.localizedDescription
                }
            }
        }
    }

    private func pausedRecovery(_ run: TaskRun) -> some View {
        let recovery = recoveryControl(run)
        let groups = run.executionSnapshot?.groups ?? []
        let name = groups.first?.title ?? run.sourceLabel
        let summary = groups.count > 1 ? "\(name) 等 \(groups.count) 部作品" : name
        let state = TaskResult(run).state == .interrupted ? "出错中断" : "已暂停"
        return VStack(alignment: .leading, spacing: 10) {
            Button { openTask(run) } label: {
                HStack {
                    Label("\(providerDisplay(run.provider)) · \(summary) · \(state) \(run.succeeded)/\(run.total)",
                          systemImage: "pause.circle")
                        .font(.footnote).multilineTextAlignment(.leading).lineLimit(2)
                    Spacer()
                    Text("查看详情").font(.caption)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            if recovery.needsCheck, let reason = pendingReconcileReasons[run.id] ?? run.errors.last {
                Text(reason).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("停止任务") {
                    withoutViewAnimation {
                        stopTarget = StopTarget(id: run.id, counts: TaskResult(run).counts,
                                                returnsToPreview: false, pausedRun: run)
                    }
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(MMTheme.accent)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.14), in: Capsule())
                .disabled(reconcilingTaskIds.contains(run.id))

                Spacer()

                Button(action: recovery.needsCheck ? recovery.resume : { openTask(run) }) {
                    Text(recovery.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(MMTheme.actionOrange, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(recovery.disabled)
            }

        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .modifier(WorkCardSurface(radius: 16))
    }

    private func startQueuedTask(_ item: QueuedTaskItem) {
        guard !engine.isRunning && !engine.isRollingBack else { return }
        guard let plan = store.plans.first(where: { $0.id == item.planId && $0.accountId == item.accountId }),
              let account = AccountStore.shared.get(id: item.accountId),
              let drive = try? AccountStore.shared.buildDrive(for: account) else {
            reconcileHint = "排队任务的计划或账号不可用，请移出队列后重新扫描"
            return
        }
        if !engine.startQueued(item, plan: plan, drive: drive) {
            reconcileHint = engine.lastStartError ?? "任务未启动，排队记录已保留"
        }
    }

    private func queuedRecovery(_ item: QueuedTaskItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("\(providerDisplay(item.provider)) · \(item.sourceLabel) · 排队 \(item.actionCount) 项操作",
                  systemImage: "clock")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                if !engine.isRunning && !engine.isRollingBack && !engine.isPaused {
                    Button("开始任务") { startQueuedTask(item) }
                }
                Spacer()
                ConfirmedButton("移出队列", question: "移出这批作品？", message: "仅取消这批尚未开始的操作，不影响已执行的项目。") {
                    engine.withdrawQueuedWork(id: item.id)
                }
                .disabled(engine.isCancellingSession || engine.isRollingBack)
            }
            .font(.footnote.weight(.medium)).frame(minHeight: 44)
            if !engine.isRunning, let reason = engine.lastStartError {
                Text(reason).font(.caption).foregroundStyle(MMTheme.redErr)
            }
            if let previous = TaskRunHistory.representatives(in: store.tasks).first(where: { item.isRetry(of: $0, in: store.tasks) }) {
                Button { openTask(previous) } label: {
                    Text("查看历史记录").font(.caption).foregroundStyle(MMTheme.accent)
                }

            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .modifier(WorkCardSurface(radius: 16))
    }

    // 已完成页与详情页使用同一状态口径。多来源任务只合并展示，仍打开真实的执行记录。
    private func completedTaskCard(_ run: TaskRun, members: [TaskRun], pendingCount: Int,
                                   attempts: Int, hasUndo: Bool) -> some View {
        let latest = run.executionSessionId == nil ? [run] : RunningSession.progressRuns(members)
        let counts = TaskResult.sessionCounts(runs: latest, waiting: [])
        let groups = latest.flatMap { $0.executionSnapshot?.groups.filter { $0.kind != "unmatched" } ?? [] }
        let first = groups.first
        let name = first.map { $0.title.isEmpty ? $0.folderName : $0.title } ?? run.sourceLabel
        let title = name.isEmpty ? "本次整理" : name
        let status = historyStatus(latest, counts: counts, pending: pendingCount)
        let date = Self.shortDateFormatter.string(from: run.finishedAt ?? run.interruptedAt ?? run.startedAt)
        return TaskHistoryCardLink(allowsMenu: pendingCount == 0, openDetail: { openTask(run) }) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    if let first {
                        taskWorkPoster(first, width: 52, height: 74)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(groups.count > 1 ? "\(title) 等 \(groups.count) 部作品" : title)
                            .font(.headline).lineLimit(2)
                        Label(status.text, systemImage: status.icon)
                            .font(.footnote.weight(.semibold)).foregroundStyle(status.tint)
                        Text("成功 \(counts.success) · 失败 \(counts.failed) · 未执行 \(counts.notRun) · 共 \(counts.total) 项")
                            .font(.caption.monospacedDigit()).foregroundStyle(TaskRedesignTheme.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                        .foregroundStyle(TaskRedesignTheme.secondary).accessibilityHidden(true)
                }
                Divider()
                HStack(spacing: 8) {
                    Text(latest.count > 1 ? "\(latest.count) 个来源" : providerDisplay(run.provider))
                    if attempts > 1 { Text("\(attempts) 次记录") }
                    if hasUndo && pendingCount == 0 {
                        Text("可撤销").foregroundStyle(TaskRedesignTheme.link)
                    }
                    Spacer(minLength: 0)
                    Text(date).monospacedDigit()
                }
                .font(.caption).foregroundStyle(TaskRedesignTheme.secondary)
            }
            .multilineTextAlignment(.leading)
            .padding(16)
            .background(TaskRedesignTheme.card, in: RoundedRectangle(cornerRadius: 20))
            .contentShape(Rectangle())
        } actions: {
            Button(role: .destructive) { pendingDeleteRun = run } label: {
                Label("删除本次整理记录", systemImage: "trash")
            }
        }
    }

    private func historyStatus(_ runs: [TaskRun], counts: TaskResult.Counts, pending: Int) -> (text: String, icon: String, tint: Color) {
        if pending > 0 { return ("\(pending) 项待核实", "clock", TaskRedesignTheme.link) }
        if runs.contains(where: { TaskResult($0).state == .interrupted }) {
            return ("出错中断", "exclamationmark.octagon.fill", TaskRedesignTheme.failureText)
        }
        if counts.failed > 0 {
            return ("\(counts.failed) 项需要处理", "exclamationmark.triangle.fill", TaskRedesignTheme.link)
        }
        if runs.contains(where: { $0.status == "stopped" }) {
            return ("已停止", "stop.circle.fill", TaskRedesignTheme.secondary)
        }
        if runs.allSatisfy(\.hasNoEffectiveOperations) {
            return ("无有效操作", "minus.circle", TaskRedesignTheme.secondary)
        }
        if runs.allSatisfy(RunningSession.verified) {
            return ("全部成功", "checkmark.circle.fill", TaskRedesignTheme.successText)
        }
        return ("整理已结束，查看详情", "info.circle", TaskRedesignTheme.secondary)
    }

    private func providerDisplay(_ raw: String) -> String {
        switch raw.lowercased() {
        case "guangya": return "光鸭"
        case "p123", "123": return "123"
        case "webdav": return "WebDAV"
        default: return raw
        }
    }



    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM/dd HH:mm"
        return f
    }()

    private func runReconcile(taskId: String) async {
        guard engine.liveRun(id: taskId) == nil, !engine.isAutomaticallyVerifying(runId: taskId) else { return }
        guard engine.beginManualVerification(taskId) else { return }
        defer { engine.endManualVerification(taskId) }

        guard !Task.isCancelled else { return }
        let title = "任务 \(taskId)"
        guard !engine.isRollingBack else {
            reconciliationNotice = ("\(title) · 撤销结束后可核实", "clock")
            return
        }
        let transactions = ReversibleWalStore.shared.uncertainRecords().filter { $0.taskId == taskId }
        let display = JournalReconciler.uncertainRows(runId: taskId, journal: journal)
        guard !transactions.isEmpty || !display.isEmpty else {
            pendingReconcileReasons.removeValue(forKey: taskId)
            reconciliationNotice = ("\(title) · 云盘操作已收口", "checkmark.circle")
            return
        }

        let run = store.tasks.first { $0.id == taskId }
        var accountIds = Set(transactions.map(\.accountId).filter { !$0.isEmpty })
        if let accountId = run?.accountId, !accountId.isEmpty { accountIds.insert(accountId) }
        guard accountIds.count == 1, let accountId = accountIds.first,
              let account = AccountStore.shared.get(id: accountId) else {
            pendingReconcileReasons[taskId] = "无法确认此任务所属的网盘账号"
            reconciliationNotice = ("\(title) · 无法确认所属网盘账号", "clock")
            return
        }

        guard !engine.isExecuting(accountId: accountId) else {
            reconciliationNotice = ("\(title) · 原账号仍有操作在途，待结束后可重新核实", "clock")
            return
        }
        do {
            let drive: any CloudDrive
            if let run, !run.accountId.isEmpty {
                drive = try TaskUploadRecovery.drive(for: run)
            } else {
                drive = try AccountStore.shared.buildDrive(for: account)
            }
            let approval = run.flatMap { TaskUploadRecovery.matchingArtwork($0, drive: drive) }
            let report = await JournalReconciler.reconcileTask(taskId: taskId, drive: drive, matchingArtwork: approval)
            if let current = store.tasks.first(where: { $0.id == taskId && $0.status == "paused" }) {
                // 同一批可能部分成功、部分待核实，逐项更新后再呈现剩余问题。
                _ = TaskUploadRecovery.settle(current)
            }
            if let pending = report.entries.first(where: { $0.outcome == "uncertain" }) {
                let name = transactions.first(where: { $0.actionId == pending.actionId })?.after?.name
                    ?? display.first(where: { $0.actionId == pending.actionId })?.newName
                pendingReconcileReasons[taskId] = [name, pending.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            } else {
                pendingReconcileReasons.removeValue(forKey: taskId)
            }
            let retained = report.confirmedRetained > 0 ? " / 保留现有 \(report.confirmedRetained)" : ""
            reconciliationNotice = ("\(title) · 已生效 \(report.confirmedApplied) / 未生效 \(report.confirmedNotApplied) / 已回滚 \(report.confirmedReverted)\(retained) / 待定 \(report.stillUncertain)", report.stillUncertain == 0 ? "checkmark.circle" : "clock")
        } catch {
            pendingReconcileReasons[taskId] = error.localizedDescription
            reconciliationNotice = ("\(title) · \(error.localizedDescription)", "exclamationmark.circle")
        }
    }

}

/// 本次挂载的完成反馈只消费真正的「未完成 → 已完成」事件，不随忙状态或重新可见而重播。
private struct ExecutionHeroMotion {
    struct Input: Equatable {
        let complete: Bool
        let busy: Bool
        let spinning: Bool
        let symbol: String
        let animate: Bool
        let finishing: Bool
        var visible: Bool

        var success: Bool { complete && !busy }
        var allowsCompletionMotion: Bool { animate && visible && !busy }

        func whileMounted(_ mounted: Bool) -> Self {
            var input = self
            input.visible = visible && mounted
            return input
        }
    }

    struct Arrival {
        let arcDegrees: Double?
        let previousSymbol: String
    }

    private(set) var previous: Input
    private(set) var arrival: Arrival?
    private(set) var finishingArc = false
    private var sawCompletion: Bool

    init(_ input: Input) {
        previous = input
        sawCompletion = input.complete
    }

    func beginsCompletion(_ next: Input) -> Bool {
        !sawCompletion && next.complete && previous.allowsCompletionMotion && next.allowsCompletionMotion
    }

    func retainsRunningArc(_ next: Input) -> Bool {
        next.finishing && previous.spinning && previous.allowsCompletionMotion && next.allowsCompletionMotion
    }

    mutating func update(_ next: Input, rotationDegrees: @autoclosure () -> Double) {
        if beginsCompletion(next) {
            arrival = Arrival(arcDegrees: previous.spinning ? rotationDegrees() : nil, previousSymbol: previous.symbol)
        } else if !next.complete || !next.allowsCompletionMotion {
            arrival = nil
        }
        sawCompletion = sawCompletion || next.complete
        finishingArc = retainsRunningArc(next)
        if !finishingArc { previous = next }
    }
}

private struct ExecutionHeroArtwork: View {
    let input: ExecutionHeroMotion.Input
    @State private var mounted = false
    @State private var motion: ExecutionHeroMotion
    private let diameter: CGFloat = 108

    init(input: ExecutionHeroMotion.Input) {
        self.input = input
        _motion = State(initialValue: ExecutionHeroMotion(input.whileMounted(false)))
    }

    var body: some View {
        let visible = input.whileMounted(mounted)
        // 只清除装饰动画，不替换外层暂停／收起按钮或其旁白焦点。
        ZStack {
            artwork(visible)
                .id(visible.allowsCompletionMotion)
                .transition(.identity)
        }
        .onAppear { mounted = true }
        .onDisappear {
            mounted = false
            motion.update(input.whileMounted(false), rotationDegrees: 0)
        }
        .onChange(of: visible) { _, next in
            motion.update(next, rotationDegrees: ActivityRotation.degrees(at: CACurrentMediaTime()))
        }
    }

    private func artwork(_ input: ExecutionHeroMotion.Input) -> some View {
        let allowed = input.allowsCompletionMotion
        let finishing = motion.retainsRunningArc(input)
        // 成功边沿先锁住角度；写性能日志的收尾帧不闪现播放图标。
        let willComplete = motion.beginsCompletion(input)
        let face = finishing || willComplete ? motion.previous : input
        let arrival = allowed && face.success ? motion.arrival : nil
        let playsCompletion = arrival != nil
        let hideOldSymbol = finishing || (willComplete && motion.finishingArc) || face.success
        return ZStack {
            ExecutionHeroOutline(complete: face.success, spinning: face.spinning,
                                 rotating: face.animate && face.visible, closingAngle: arrival?.arcDegrees,
                                 animateCompletion: playsCompletion, progress: face.success ? 1 : 0)
                .animation(playsCompletion ? .linear(duration: ProgressCompletionMotion.fadeDuration) : nil,
                           value: face.success)
            Image(systemName: arrival?.previousSymbol ?? face.symbol)
                .font(.system(size: 32, weight: .bold, design: .rounded))
                .foregroundStyle(MMTheme.accent)
                .contentTransition(face.animate && !hideOldSymbol ? .symbolEffect(.replace) : .identity)
                .opacity(hideOldSymbol ? 0 : 1)
                .animation(playsCompletion || finishing ? .easeOut(duration: ProgressCompletionMotion.fadeDuration) : nil,
                           value: hideOldSymbol)
            ProgressCompletionCheckmark(diameter: diameter, complete: face.success, animate: playsCompletion)
        }
        .frame(width: diameter, height: diameter)
        .overlay {
            if allowed {
                ProgressCompletionBurst(diameter: diameter, complete: playsCompletion)
            }
        }
    }
}

private struct ExecutionHeroOutline: View, Animatable {
    let complete: Bool
    let spinning: Bool
    let rotating: Bool
    let closingAngle: Double?
    let animateCompletion: Bool
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let (filled, greenOpacity) = ProgressCompletionMotion.outline(at: animateCompletion ? progress : (complete ? 1 : 0))
        ZStack {
            if greenOpacity < 1 {
                Circle().fill(MMTheme.accent.opacity(0.10)).padding(-10).opacity(1 - greenOpacity)
                Circle().stroke(MMTheme.accent.opacity(0.16), lineWidth: 4)
                if spinning || closingAngle != nil {
                    ZStack {
                        ForEach([0.0, 180.0], id: \.self) { degrees in
                            Circle().trim(from: 0, to: 0.32 + 0.18 * filled)
                                .stroke(MMTheme.accent, style: StrokeStyle(lineWidth: 5 - filled, lineCap: .round))
                                .rotationEffect(.degrees(degrees))
                        }
                    }
                    .rotationEffect(.degrees(closingAngle ?? 0))
                    .modifier(ActivityRotation(rotating: spinning && rotating))
                } else {
                    Circle().stroke(MMTheme.accent, lineWidth: 4)
                }
            }
            if complete {
                ProgressCompletionRing(opacity: greenOpacity)
            }
        }
        .transaction { $0.animation = nil }
    }
}

/// 仅保存短暂的可见行以做进出过渡；任务进度、暂停、取消和回滚始终由执行引擎决定。
private struct RunningStage: View {
    struct Recovery {
        let run: TaskRun
        let checking: Bool
        let needsCheck: Bool
        let title: String
        let disabled: Bool
        let resume: () -> Void
    }

    let session: RunningSession
    let selected: Bool
    let busy: Bool
    let completionVisible: Bool
    let openTask: (TaskRun) -> Void
    let display: RunningDisplayState
    let recovery: Recovery?
    let cancel: () -> Void

    @Environment(\.scenePhase) private var phase
    @ReduceDecorativeMotion private var reduceMotion
    @State private var chosen: String?
    @State private var workOrder = TaskResult.WorkOrder()
    @State private var window: RunningWork.Window?
    @State private var hold: RunningWork.Hold?
    private let engine = ExecutionEngine.shared

    private var animate: Bool { selected && phase == .active && !reduceMotion }
    private var transition: AnyTransition {
        guard animate else { return .identity }
        return .asymmetric(insertion: .opacity, removal: .opacity)
    }

    private var title: String {
        if session.cancelling { return session.terminal ? "正在核实" : "正在停止" }
        if busy || engine.isRollingBack { return "正在处理" }
        if session.terminal {
            if session.complete { return "整理完成" }
            if session.lanes.contains(where: { lane in lane.progress.contains { $0.status == "stopped" } }) { return "已停止" }
            if session.failed > 0 { return "部分操作失败" }
            if session.skipped > 0 { return "部分操作已跳过" }
            return "整理已结束"
        }
        if checkingOnly { return "正在核实" }
        if let recovery, TaskResult(recovery.run).state == .interrupted { return "出错中断" }
        if session.paused { return "已暂停" }
        if !session.lanes.contains(where: \.executing) { return "等待处理" }
        return "正在整理"
    }

    private var spinning: Bool {
        !session.terminal && !session.paused && !session.cancelling && session.lanes.contains(where: \.executing)
    }

    private var checkingOnly: Bool {
        recovery?.checking == true || (session.lanes.contains(where: \.checking) && !session.lanes.contains(where: \.executing))
    }

    private var archived: [String] {
        guard session.complete else { return [] }
        var categories = Set<String>()
        var wroteArchive = false
        for lane in session.lanes {
            for run in lane.progress {
                guard let plan = run.executionSnapshot else { return [] }
                let moved = Set(plan.actions.filter {
                    $0.op == "move" && ($0.kind == LibraryDestination.kind ||
                        AdaptiveDirectoryPlanner.isManagedArchiveAction($0) || $0.archiveVideoId != nil)
                }.map(\.groupId))
                wroteArchive = wroteArchive || !moved.isEmpty
                for group in plan.groups {
                    if case .skipped = group.archiveScanStatus { return [] }
                    guard moved.contains(group.id) || LibraryDestination.existingArchivePath(
                        for: group, actions: plan.actions.filter { $0.groupId == group.id }, plan: plan
                    ) != nil else { return [] }
                    let source = PreviewSectionGrouping.source(plan: plan, group: group)?.name ?? ""
                    switch PreviewFilter.mediaKind(group, sourceName: source) {
                    case .animation: categories.insert("动漫库")
                    case .variety: categories.insert("综艺库")
                    case .tv: categories.insert("剧集库")
                    default: categories.insert("电影库")
                    }
                }
            }
        }
        return wroteArchive ? ["电影库", "剧集库", "综艺库", "动漫库"].filter(categories.contains) : []
    }

    private func activate() {
        if session.terminal {
            guard engine.activeSessionId == nil, engine.resultSessionId == session.id else { return }
            withAnimation(animate ? .easeOut(duration: 0.24) : nil) { display.leftTasksTab() }
        } else if let recovery {
            guard engine.activeSessionId == session.id, !recovery.disabled else { return }
            if recovery.needsCheck { recovery.resume() } else { openTask(recovery.run) }
        } else if session.paused || !spinning {
            engine.resumeSession(id: session.id)
        } else {
            engine.pauseSession(id: session.id)
        }
    }

    private var hero: some View {
        let symbol = checkingOnly ? "clock" : (session.terminal ? "exclamationmark" : (spinning ? "pause.fill" : "play.fill"))
        let action = checkingOnly ? "正在核实网盘回执" : (session.terminal ? "收起本轮结果" : (spinning ? "暂停全部整理" : "继续全部整理"))
        let input = ExecutionHeroMotion.Input(
            complete: session.complete, busy: busy || engine.isRollingBack, spinning: spinning, symbol: symbol,
            animate: animate, finishing: !spinning && !checkingOnly && session.finishingVisual,
            visible: completionVisible && !session.cancelling
        )
        return Button(action: activate) {
            ExecutionHeroArtwork(input: input)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(checkingOnly ? action : (recovery?.title ?? action))
        .accessibilityValue("\(title)，\(session.accountSummary)")
        .accessibilityIdentifier("executionSessionControl")
        .disabled(session.cancelling || busy || engine.isRollingBack || checkingOnly || recovery?.disabled == true)
    }

    private func accountLabel(_ lane: RunningSession.Lane) -> String {
        let account = AccountStore.shared.get(id: lane.id)
        let provider = account?.provider.label ?? ProviderKind.ofOrNull(lane.provider)?.label ?? lane.provider
        let alias = account?.label ?? ""
        let duplicate = session.lanes.contains { other in
            other.id != lane.id && other.provider == lane.provider && AccountStore.shared.get(id: other.id)?.label == alias
        }
        let suffix = alias.isEmpty || duplicate ? " · \(lane.id.suffix(5))" : ""
        return (alias.isEmpty || alias == provider ? provider : "\(provider) · \(alias)") + suffix
    }

    private func switcher(_ focus: String?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(session.lanes.filter(\.executing)) { lane in
                    let isSelected = lane.id == focus
                    Button {
                        guard lane.id != focus else { chosen = lane.id; return }
                        AppHaptics.selectionChanged()
                        chosen = lane.id
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(accountLabel(lane)).font(.subheadline.weight(.semibold))
                            Text(lane.status).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 15)
                        .padding(.vertical, 9)
                        .frame(minHeight: 46)
                        .background(isSelected ? MMTheme.accent.opacity(0.13) : Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(MMTheme.accent, lineWidth: 1.5)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(2)
        }
        .accessibilityIdentifier("executionAccountSwitcher")
    }

    var body: some View {
        let lane = session.lanes.first { $0.id == recovery?.run.accountId } ?? session.focus(chosen)
        let live = lane?.live.flatMap { selected in
            let current = engine.liveRun(id: selected.id)
            return RunningSession.Verification(selected).matches(current) ? current : nil
        }
        let attempt = session.terminal ? nil : (recovery?.run ?? live)
        let active = live.map { engine.activeActionIds(runId: $0.id) } ?? []
        let libraries = archived
        let works = attempt.map(workOrder.works(for:)) ?? []
        let useWorkCards = !session.terminal && !checkingOnly && !works.isEmpty
            && (attempt?.status == "running" || attempt?.status == "paused")
        let frame: (work: RunningWork?, transition: RunningWork.Transition) = useWorkCards
            ? (nil, .init(next: nil, closing: nil))
            : RunningWork.frame(lane: lane, attempt: attempt, active: active, previous: window,
                                animate: animate && recovery == nil, uncertain: session.uncertain)
        return VStack(spacing: 16) {
            if !useWorkCards {
                hero.padding(.top, 32)
                VStack(spacing: 7) {
                    Text(title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                    if !libraries.isEmpty {
                        Text("已按标准媒体库归档").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text(session.accountSummary).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    if let recovery, recovery.needsCheck && !recovery.checking {
                        Text("轻点上方按钮\(recovery.title)").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if session.showSwitcher { switcher(lane?.id) }
            Group {
                if useWorkCards, let attempt {
                    runningCards(attempt, works: works, active: Set(active))
                    if let recovery, recovery.needsCheck {
                        Text("轻点继续按钮\(recovery.title)").font(.footnote).foregroundStyle(.secondary)
                    }
                } else if let work = frame.work {
                    workView(work)
                        .id(work.id)
                        .transition(transition)
                } else if let live, live.executionSnapshot?.actions.contains(where: {
                    $0.groupId.isEmpty && $0.op == "mkdir" && active.contains($0.id)
                }) == true {
                    Label("正在准备共用目录", systemImage: "folder.badge.plus")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else if !libraries.isEmpty {
                    libraryRows(libraries).transition(transition)
                } else if session.terminal && !session.complete {
                    Text("请在「已完成」查看各次整理的结果。")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else if let lane, lane.live == nil, recovery == nil, !session.terminal {
                    Label(lane.status, systemImage: lane.waiting.isEmpty ? "info.circle" : "clock")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .animation(animate ? .easeInOut(duration: 0.26) : nil, value: frame.work?.id)
            if let live, engine.isAutomaticallyVerifying(runId: live.id) {
                Label("正在核实网盘回执…", systemImage: "checkmark.shield")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !useWorkCards && !session.terminal && !session.cancelling {
                Button("停止", action: cancel)
                    .foregroundStyle(TaskRedesignTheme.errorLink).frame(minWidth: 44, minHeight: 44)
                    .disabled(busy || engine.isRollingBack || recovery?.checking == true)
            }
            if !session.terminal, let run = attempt ?? lane?.runs.last {
                Button("查看整理详情") { openTask(run) }
                    .font(.footnote.weight(.medium)).frame(minHeight: 44)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .onChange(of: session.lanes.filter(\.executing).map(\.id)) { _, ids in
            if let chosen, !ids.contains(chosen), !session.paused { self.chosen = nil }
        }
        .task(id: frame.transition) { @MainActor in
            if let id = frame.transition.closing {
                let clock = ContinuousClock()
                let current = RunningWork.Hold(id, prior: hold, now: clock.now)
                hold = current
                do { try await clock.sleep(until: current.deadline) } catch { return }
            }
            guard !Task.isCancelled else { return }
            hold = nil
            window = frame.transition.next
        }
    }

    private func runningCards(_ run: TaskRun, works: [TaskResult.Work], active: Set<String>) -> some View {
        let interruptedWork = run.interruptionActionId.flatMap { id in works.first { work in work.actions.contains { $0.id == id } } }
        let focused = interruptedWork ?? works.first { work in work.actions.contains { active.contains($0.id) } }
            ?? works.first { work in work.actions.contains { !$0.done && $0.error == nil } }
            ?? works.last
        let disabled = busy || engine.isRollingBack || session.cancelling || checkingOnly || recovery?.checking == true
        let pending = works.compactMap { work -> (String, Int)? in
            guard work.id != focused?.id, !work.actions.contains(where: { active.contains($0.id) }) else { return nil }
            let remaining = work.actions.filter { !$0.done && $0.error == nil }.count
            return remaining > 0 ? (work.title, remaining) : nil
        }
        let queue = pending + waitingWorks()
        return VStack(spacing: 16) {
            if let focused {
                RunningTaskCard(group: focused.group, actions: focused.actions, activeIDs: active,
                                result: TaskResult(run), animate: animate, disabled: disabled, paused: session.paused,
                                interruptedAction: run.interruptionActionId, recoveryTitle: recovery?.title,
                                stop: cancel, togglePause: activate)
                    .accessibilityIdentifier("executionCurrentWork")
                if !queue.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("排队中 · \(queue.count) 部").font(.footnote).foregroundStyle(TaskRedesignTheme.secondary)
                        ForEach(queue.indices, id: \.self) { index in
                            HStack {
                                Text(queue[index].0).font(.subheadline.weight(.semibold)).lineLimit(2)
                                Spacer(minLength: 6)
                                Text("\(queue[index].1) 项 · 等待").font(.footnote.monospacedDigit())
                                    .foregroundStyle(TaskRedesignTheme.secondary)
                            }
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(TaskRedesignTheme.card, in: RoundedRectangle(cornerRadius: 20))
                }
                RunningTaskOperations(actions: focused.actions, active: active, animate: animate && !session.paused)
                    .id(RunningWork.ID(account: run.accountId, run: run.id, group: focused.id))
            }
        }
    }

    private func waitingWorks() -> [(String, Int)] {
        let started = Set(session.lanes.flatMap(\.runs).compactMap(\.queuedItemId))
        var result: [(String, Int)] = []
        for item in session.lanes.flatMap(\.waiting) where !started.contains(item.id) {
            guard let ids = item.approval?.allowedWriteIds ?? item.actionIds,
                  let plan = PlanAndTaskStore.shared.plans.first(where: { $0.id == item.planId && $0.accountId == item.accountId })
            else { continue }
            let scope = Set(ids)
            let grouped = Dictionary(grouping: plan.actions.filter { scope.contains($0.id) }, by: \.groupId)
            for group in plan.groups where group.kind != "unmatched" {
                guard let count = grouped[group.id]?.count else { continue }
                result.append((group.title.isEmpty ? group.folderName : group.title, count))
            }
        }
        return result
    }

    private func workView(_ work: RunningWork) -> some View {
        let group = work.group
        let poster = group.posterPath.flatMap { $0.isEmpty ? nil : AppSettings.shared.imageUrl(path: $0, size: "w185") }
        let workState = work.finished ? "已完成" : (work.hasError ? "有失败项" :
            (work.skipped ? "有跳过项" : (session.paused ? "已暂停" : "整理中")))
        return VStack(spacing: 12) {
            HStack(spacing: 12) {
                TmdbImageView(url: poster, placeholderSystemName: group.kind == "tv" ? "tv" : "film")
                    .frame(width: 42, height: 62)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(group.title.isEmpty ? group.folderName : group.title).font(.headline).lineLimit(2)
                    Text(work.progress).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                ZStack {
                    if work.finished {
                        tick(size: 26).transition(.scale.combined(with: .opacity))
                    } else if work.hasError || work.skipped {
                        Image(systemName: work.hasError ? "exclamationmark.circle" : "minus.circle")
                            .font(.title2).foregroundStyle(.orange)
                    } else if !session.terminal {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.title2.bold()).foregroundStyle(.orange)
                            .modifier(ActivityRotation(rotating: spinning && animate))
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .frame(width: 30, height: 30)
                .accessibilityLabel(workState)
            }
            .accessibilityElement(children: .combine)
            .padding(.horizontal, 4)
            if !work.rows.isEmpty {
                VStack(spacing: 0) {
                    ForEach(work.rows) { row in
                        operation(row).transition(transition)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .modifier(WorkCardSurface(radius: 20))
            }
        }
        .multilineTextAlignment(.leading)
        .animation(animate ? .easeOut(duration: 0.14) : nil, value: work.rows)
        .accessibilityIdentifier("executionCurrentWork")
    }

    private func tick(size: CGFloat) -> some View {
        Circle().fill(MMTheme.greenOk)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "checkmark").font(.system(size: size * 0.53, weight: .bold)).foregroundStyle(.white)
            }
    }

    private func operation(_ row: RunningWork.Row) -> some View {
        let a = row.action
        let skipped = RunningSession.isSkip(a)
        let state = a.error != nil ? "失败" : (skipped ? "已跳过" : (a.done ? "已完成" : (row.active ? "处理中" : "等待")))
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(MMTheme.opLabel(a.op)).font(.caption.weight(.medium))
                    .foregroundStyle(row.active ? MMTheme.accent : Color.secondary)
                Text(ExecutionEngine.labelOf(a)).font(.subheadline)
                    .lineLimit(2).truncationMode(.middle)
                if let message = a.error ?? (skipped ? a.note : nil) {
                    Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            ZStack {
                Circle().stroke(Color.secondary.opacity(0.32), lineWidth: 1.6)
                if a.error != nil || skipped {
                    Image(systemName: skipped ? "minus.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(skipped ? Color.secondary : MMTheme.redErr)
                } else if a.done {
                    tick(size: 21).transition(.scale.combined(with: .opacity))
                }
            }
            .frame(width: 21, height: 21).accessibilityLabel(state)
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private func libraryRows(_ categories: [String]) -> some View {
        VStack(spacing: 12) {
            ForEach(categories, id: \.self) { category in
                HStack(spacing: 12) {
                    Image(systemName: category == "电影库" ? "film" : (category == "剧集库" ? "tv" : "mic"))
                        .frame(width: 24).foregroundStyle(.secondary)
                    Text(category).font(.body.weight(.medium))
                    Spacer()
                    tick(size: 22)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 15)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                .overlay { Capsule().stroke(Color.secondary.opacity(0.16)) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(category)，已归档")
            }
        }
    }
}

private struct RunningTaskCard: View {
    let group: PlanGroup
    let actions: [PlanAction]
    let activeIDs: Set<String>
    let result: TaskResult
    let animate: Bool
    let disabled: Bool
    let paused: Bool
    let interruptedAction: String?
    let recoveryTitle: String?
    let stop: () -> Void
    let togglePause: () -> Void

    var body: some View {
        let counts = TaskResult.Counts(actions)
        let active = actions.first { activeIDs.contains($0.id) }
        let fraction = Double(counts.success) / Double(max(1, counts.total))
        let percent = counts.success == counts.total ? 100 : min(99, Int((fraction * 100).rounded()))
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                taskWorkPoster(group, width: 52, height: 74)
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.title.isEmpty ? group.folderName : group.title).font(.headline).lineLimit(2)
                    Text(taskWorkSubtitle(group, actions: actions)).font(.footnote)
                        .foregroundStyle(TaskRedesignTheme.secondary)
                    TaskStagePair(result: result, actions: actions, active: activeIDs, interrupted: interruptedAction, compact: true,
                                  animate: animate, paused: paused)
                }
                Spacer(minLength: 0)
                Button("停止", action: stop)
                    .font(.subheadline.weight(.medium)).foregroundStyle(TaskRedesignTheme.errorLink)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    .buttonStyle(.plain).disabled(disabled)
                    .accessibilityHint("停止整个任务，包括排队作品，保留已完成的操作")
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if result.state == .interrupted { Text("出错中断") }
                        else if paused { Text("已暂停") }
                        else if let active {
                            let episode = taskEpisodeTag(active)
                            Text(taskCopy("正在%@", ExecPhases.label(ExecPhases.of(active.op))) + (episode.map { " \($0)" } ?? ""))
                        } else if counts.success == counts.total { Text("已完成") }
                        else if counts.failed > 0 { Text("有失败项") }
                        else { Text(disabled ? "等待任务状态更新" : "等待执行") }
                        Spacer(minLength: 0)
                        Text("\(percent)%").monospacedDigit().foregroundStyle(TaskRedesignTheme.link)
                    }
                    .font(.subheadline.weight(.semibold))
                    GeometryReader { geometry in
                        Capsule().fill(TaskRedesignTheme.track)
                            .overlay(alignment: .leading) {
                                Capsule().fill(TaskRedesignTheme.orange).frame(width: geometry.size.width * CGFloat(fraction))
                            }
                            .animation(animate ? .easeOut(duration: 0.2) : nil, value: fraction)
                    }
                    .frame(height: 6)
                    .accessibilityRepresentation { ProgressView(value: fraction) { Text("整理进度") } }
                    Text(taskCopy("已完成 %lld/%lld 项", counts.success, counts.total)).font(.caption.monospacedDigit())
                        .foregroundStyle(TaskRedesignTheme.secondary)
                }
                Button(action: togglePause) {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                        .foregroundStyle(TaskRedesignTheme.link)
                        .frame(width: 44, height: 44)
                        .background(TaskRedesignTheme.track, in: Circle())
                }
                .buttonStyle(.plain).disabled(disabled)
                .accessibilityLabel(recoveryTitle ?? (paused ? "继续全部整理" : "暂停全部整理"))
                .accessibilityIdentifier("executionSessionControl")
            }
        }
        .multilineTextAlignment(.leading)
        .padding(16)
        .background(TaskRedesignTheme.card, in: RoundedRectangle(cornerRadius: 20))
    }
}

private struct RunningTaskOperations: View {
    let actions: [PlanAction]
    let active: Set<String>
    let animate: Bool
    @State private var expansion: [TaskResult.ActionSection: Bool] = [:]

    var body: some View {
        let grouped = Dictionary(grouping: actions, by: TaskResult.ActionSection.init)
        let sections = TaskResult.ActionSection.allCases.filter { grouped[$0] != nil }
        let current = actions.first { active.contains($0.id) } ?? actions.first { !$0.done && $0.error == nil }
        let currentSection = current.map(TaskResult.ActionSection.init)
        VStack(alignment: .leading, spacing: 0) {
            Text("操作明细").font(.footnote).foregroundStyle(TaskRedesignTheme.secondary)
                .padding(.top, 14).padding(.bottom, 4)
            ForEach(sections) { section in
                let rows = grouped[section] ?? []
                let open = expansion[section] ?? (currentSection == section)
                if section != sections.first { Divider() }
                Button {
                    withAnimation(animate ? .easeOut(duration: 0.2) : nil) {
                        expansion[section] = !open
                    }
                } label: {
                    HStack {
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                            .rotationEffect(.degrees(open ? 90 : 0)).accessibilityHidden(true)
                        Text(section.rawValue).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(TaskResult.Counts(rows).success)/\(rows.count)")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(currentSection == section ? TaskRedesignTheme.link : TaskRedesignTheme.secondary)
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(open ? "已展开" : "已收起")
                if open {
                    operations(rows, focus: currentSection == section && expansion[section] == nil ? current?.id : nil)
                }
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16)
        .background(TaskRedesignTheme.card, in: RoundedRectangle(cornerRadius: 20))
    }

    private func operations(_ rows: [PlanAction], focus: String?) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { action in
                        VStack(spacing: 0) {
                            Divider()
                            operation(action, done: TaskResult.actionSucceeded(action))
                        }.id(action.id)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(focus == nil ? 312 : 120, CGFloat(rows.count) * 60))
            .onChange(of: focus, initial: true) { _, id in
                guard let id else { return }
                withAnimation(animate ? .easeOut(duration: 0.2) : nil) { reader.scrollTo(id, anchor: .bottom) }
            }
        }
    }

    private func operation(_ action: PlanAction, done: Bool) -> some View {
        let current = active.contains(action.id) && !done && action.error == nil
        let error = action.error != nil
        let icon = done ? "checkmark.circle.fill" : (error ? "exclamationmark.circle.fill" : (current ? "arrow.triangle.2.circlepath" : "circle"))
        let tint = done ? TaskRedesignTheme.successText : (error ? TaskRedesignTheme.failureText
            : (current ? TaskRedesignTheme.rotation : TaskRedesignTheme.secondary))
        let title = action.newName.isEmpty ? action.oldName : action.newName
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint).frame(width: 18, height: 20)
                .modifier(ActivityRotation(rotating: animate && current, period: 1))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let episode = taskEpisodeTag(action) {
                        Text(episode).font(.caption.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 4).padding(.vertical, 2)
                            .foregroundStyle(tint)
                            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                            .fixedSize()
                    }
                    Text(title).font(.subheadline.weight(current ? .semibold : .regular)).lineLimit(1).truncationMode(.tail)
                }
                if !action.oldName.isEmpty {
                    Text("原名 \(action.oldName)").font(.caption)
                        .foregroundStyle(TaskRedesignTheme.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 60, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? "完成" : (error ? "失败" : (current ? "进行中" : "等待")))
    }
}

private struct TaskHistoryCardLink<Card: View, Actions: View>: View {
    let allowsMenu: Bool
    let openDetail: () -> Void
    @ViewBuilder let card: () -> Card
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        let link = Button(action: openDetail) { card() }
            .buttonStyle(.plain)
        if allowsMenu {
            link.contextMenu(menuItems: actions)
        } else {
            link
        }
    }
}
