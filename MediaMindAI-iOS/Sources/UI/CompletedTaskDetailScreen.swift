import SwiftUI
import UIKit

@MainActor
enum TaskUploadRecovery {
    static func needsReconciliation(_ runId: String) -> Bool {
        ExecutionEngine.needsReconciliation(runId)
    }

    static func settle(_ run: TaskRun) -> TaskRun {
        guard run.status == "paused", ExecutionEngine.shared.liveRun(id: run.id) == nil,
              let current = PlanAndTaskStore.shared.tasks.first(where: { $0.id == run.id }), current == run else { return run }
        var updated = ExecutionEngine.restoredProgress(run, journal: OperationJournal.shared.rows(forRunId: run.id),
                                                        wal: ReversibleWalStore.shared.recoveryRows(for: run))
        if updated.total > 0, updated.completed == updated.total, updated.failed == 0,
           updated.executionSnapshot?.actions.allSatisfy(\.done) == true, !needsReconciliation(run.id) {
            updated.status = "done"
            updated.finishedAt = Date()
            updated.message = "全部操作已核实"
        }
        guard updated != run else { return run }
        PlanAndTaskStore.shared.saveTask(updated)
        if updated.status == "done" { ExecutionEngine.shared.finishSessionIfDrained(run.executionSessionId) }
        return updated
    }

    private static func relatedUploadTaskIds(_ run: TaskRun) -> Set<String> {
        let plan = PlanAndTaskStore.shared.plans.first { $0.id == run.planId && $0.accountId == run.accountId }
        return Set(PlanAndTaskStore.shared.tasks.filter { $0.planId == run.planId && $0.accountId == run.accountId }.map(\.id))
            .union(plan?.executionRunIds ?? [])
    }

    static func matchingArtwork(_ run: TaskRun, drive: any CloudDrive) -> JournalReconciler.MatchingArtworkRetention? {
        guard run.accountId == drive.accountId, drive.kind == .p123,
              !OperationJournal.shared.uncertainRows().contains(where: { $0.runId == run.id && $0.status == .undoPrepared }) else { return nil }
        guard run.matchesExecutionDrive(drive) else { return nil }
        return run.matchingArtworkRetention(relatedTaskIds: relatedUploadTaskIds(run))
    }

    static func candidate(_ run: TaskRun) -> ReversibleWalRecord? {
        guard run.status == "paused", ["123", "p123"].contains(run.provider.lowercased()),
              let snapshot = run.executionSnapshot, snapshot.id == run.planId, snapshot.accountId == run.accountId else { return nil }
        let artworkNames = Dictionary(snapshot.actions.filter { $0.op == "artwork" && !$0.done }.map { ($0.id, $0.newName) },
                                      uniquingKeysWith: { first, _ in first })
        return ReversibleWalStore.shared.existingUploadCandidate(taskId: run.id, accountId: run.accountId,
                                                                 artworkNames: artworkNames, relatedTaskIds: relatedUploadTaskIds(run))
    }

    static func confirmationMessage(_ row: ReversibleWalRecord) -> String {
        let name = row.after?.name ?? "此文件"
        return "将再次核对目标目录中的“\(name)”。确认后保留现有文件，跳过这项上传，然后继续原任务的剩余操作。"
    }

    static func drive(for run: TaskRun) throws -> any CloudDrive {
        guard let account = AccountStore.shared.get(id: run.accountId) else {
            throw DriveError.invalidInput("找不到原网盘账号")
        }
        let drive = try AccountStore.shared.buildDrive(for: account)
        if !run.matchesExecutionDrive(drive) {
            throw DriveError.invalidInput("账号凭据或端点已变化，请先确认原网盘账号")
        }
        return drive
    }

    static func keep(_ row: ReversibleWalRecord) async throws {
        let engine = ExecutionEngine.shared
        let store = PlanAndTaskStore.shared
        guard !engine.isRollingBack, !engine.isRunning,
              let run = store.tasks.first(where: { $0.id == row.taskId }),
              candidate(run)?.id == row.id else {
            throw DriveError.invalidInput("任务状态已变化，请重新核实")
        }
        try await JournalReconciler.keepExistingUpload(row, drive: try drive(for: run), relatedTaskIds: relatedUploadTaskIds(run))
        if let current = store.tasks.first(where: { $0.id == run.id && $0.status == "paused" }) {
            _ = settle(current)
        }
    }
}

/// A single attempt, with the original attempt and batch selectors kept in view.
public struct CompletedTaskDetailScreen: View {
    private let initialRun: TaskRun

    private struct LogTarget: Identifiable {
        let id = UUID()
        let run: TaskRun
        let work: PlanGroup?
    }

    @State private var logTarget: LogTarget?
    @State private var rollingBack = false
    @State private var cancellation = TaskCancellation.shared
    @State private var assetChoice: TaskControl?
    @State private var rollbackHint: String?
    @State private var retryHint: String?
    @State private var confirmation: Confirmation?
    @State private var decision: (target: Confirmation, accepted: Bool)?
    @State private var retryPreview: RetryConfirmation?
    @State private var selectedAttempt: TaskRun?
    @State private var recoveringUpload = false
    @State private var expandedWorks: Set<String> = []
    @State private var workOrder = TaskResult.WorkOrder()
    @State private var didSetInitialExpansion = false
    @State private var showOtherFailures = false
    @State private var copiedErrors = false
    @ReduceDecorativeMotion private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var actionFocus: ActionFocus?
    private let onContinue: (() -> Void)?

    private enum ActionFocus: Hashable { case primary, undo }

    private enum Confirmation: Identifiable {
        case retry(RetryConfirmation)
        case undo(TaskRun, TaskUndoImpact)

        var id: ActionFocus {
            switch self {
            case .retry: return .primary
            case .undo: return .undo
            }
        }
    }

    private struct RetryConfirmation: Equatable {
        let attempt: TaskRun
        let requested: [String]
        let writes: [PlanAction]
    }

    public init(run: TaskRun, onContinue: (() -> Void)? = nil) {
        self.initialRun = run
        self.onContinue = onContinue
    }

    private var run: TaskRun {
        let selected = selectedAttempt ?? initialRun
        let scope = RunningSession.Verification(selected)
        if let live = ExecutionEngine.shared.liveRun(id: selected.id), scope.matches(live) { return live }
        // 别的窗口删除当前记录时，绝不把操作静默转到进详情时的另一批。
        return PlanAndTaskStore.shared.tasks.first(where: { scope.matches($0) }) ?? selected
    }

    private func confirmedAttempt(_ target: TaskRun) -> TaskRun? {
        guard ExecutionEngine.shared.liveRun(id: target.id) == nil,
              !ExecutionEngine.shared.isAutomaticallyVerifying(runId: target.id) else { return nil }
        return RunningSession.Verification(target).confirmed(target, selected: selectedAttempt ?? initialRun,
                                                              in: PlanAndTaskStore.shared.tasks)
    }

    private var allRuns: [TaskRun] {
        let live = ExecutionEngine.shared.currentRuns
        let active = Set(live.map(\.id))
        var runs = PlanAndTaskStore.shared.tasks.filter { !active.contains($0.id) } + live
        if !runs.contains(where: { $0.id == initialRun.id }) { runs.append(initialRun) }
        return runs
    }

    private var batches: [TaskRun] {
        guard initialRun.executionSessionId != nil else { return [initialRun] }
        return TaskRunHistory.representatives(in: TaskRunHistory.sessionRuns(for: initialRun, in: allRuns))
    }

    private var attempts: [TaskRun] {
        TaskRunHistory.attempts(for: run, in: allRuns)
    }

    private func select(_ batch: TaskRun) {
        guard !rollingBack, !recoveringUpload, confirmation == nil, decision == nil, assetChoice == nil else { return }
        selectedAttempt = batch
        retryPreview = nil
        expandedWorks = Set(workOrder.works(for: batch).prefix(1).map(\.id))
        showOtherFailures = false
        copiedErrors = false
        logTarget = nil
        retryHint = nil
        rollbackHint = nil
    }

    private func batchTitle(_ batch: TaskRun) -> String {
        let provider = ProviderKind.ofOrNull(batch.provider)?.label ?? batch.provider
        let alias = AccountStore.shared.get(id: batch.accountId)?.label ?? String(batch.accountId.suffix(5))
        return "\(provider) · \(alias) · \(batch.sourceLabel.isEmpty ? "本次整理" : batch.sourceLabel)"
    }

    private var batchSelector: some View {
        Menu {
            ForEach(batches) { batch in
                Button { select(batch) } label: {
                    Text("\(batchTitle(batch)) · \(attemptStatus(batch.status)) · \(batch.id)")
                }
            }
        } label: {
            Label("共 \(batches.count) 个来源 · \(batchTitle(run))", systemImage: "square.stack")
                .font(.footnote).foregroundStyle(MMTheme.accent).lineLimit(2)
        }
        .disabled(rollingBack || recoveringUpload)
    }

    private var attemptSelector: some View {
        Menu {
            ForEach(attempts) { attempt in
                Button {
                    select(attempt)
                } label: {
                    Text("\(attempt.id) · \(attemptStatus(attempt.status)) · \(attempt.startedAt.formatted(date: .abbreviated, time: .shortened))")
                }
            }
        } label: {
            Label("执行记录 (\(attempts.count)) · 当前 \(run.id)", systemImage: "clock.arrow.circlepath")
                .font(.footnote).foregroundStyle(MMTheme.accent)
        }
        .disabled(rollingBack || recoveringUpload)
    }

    private func attemptStatus(_ status: String) -> String {
        switch status {
        case "running": return "进行中"
        case "paused": return "已暂停"
        case "done": return "已完成"
        case "failed": return "失败"
        case "stopped": return taskCopy("已停止")
        default: return "无变更"
        }
    }

    private var journalRows: [JournalRow] {
        OperationJournal.shared.rows(forRunId: run.id)
    }

    private var walRows: [ReversibleWalRecord] {
        ReversibleWalStore.shared.rows(taskId: run.id)
    }

    private var pendingUploads: [ReversibleWalRecord] {
        let target = run
        guard ExecutionEngine.shared.liveRun(id: target.id) == nil,
              !ExecutionEngine.shared.isAutomaticallyVerifying(runId: target.id) else { return [] }
        return walRows.filter {
            $0.accountId == target.accountId && $0.operation == "upload" && ["prepared", "uncertain"].contains($0.state)
        }
    }

    private var hasUncertainReceipts: Bool {
        ExecutionEngine.shared.liveRun(id: run.id) == nil && TaskUploadRecovery.needsReconciliation(run.id)
    }

    private var hasRollbackable: Bool {
        OperationJournal.shared.hasRollbackableRows(runId: run.id)
            || walRows.contains(where: { $0.state == "applied" })
    }

    private var matchingPlan: ScrapePlan? {
        run.executionSnapshot
    }

    private var result: TaskResult {
        let attempt = run
        return TaskResult(attempt, control: cancellation.controls[attempt.id])
    }

    private var attempting: Bool {
        let engine = ExecutionEngine.shared
        return engine.liveRun(id: run.id) != nil || engine.isAutomaticallyVerifying(runId: run.id)
    }

    private var pausedInPlace: Bool {
        let engine = ExecutionEngine.shared
        return engine.isPaused && engine.liveRun(id: run.id) != nil && run.interruption == nil
    }

    public var body: some View {
        let works = workOrder.works(for: run)
        let sharedCount = (matchingPlan?.actions.count ?? 0) - works.reduce(0) { $0 + $1.actions.count }
        ZStack(alignment: .top) {
            TaskRedesignTheme.page.ignoresSafeArea()
            LinearGradient(colors: [result.state == .interrupted ? TaskRedesignTheme.interruptedGlow : TaskRedesignTheme.detailGlow,
                                    TaskRedesignTheme.page], startPoint: .top, endPoint: .bottom)
                .frame(height: 230)
                .ignoresSafeArea(edges: .top)
                .accessibilityHidden(true)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    heroStatusHeader
                    if batches.count > 1 { batchSelector }
                    if attempts.count > 1 { attemptSelector }

                    if !works.isEmpty {
                        let active = Set(ExecutionEngine.shared.activeActionIds(runId: run.id))
                        ForEach(works) { work in
                            workResultCard(work, active: active)
                        }
                        if sharedCount > 0 {
                            Text("另有 \(sharedCount) 项任务操作，可在下方「查看全部」中查看。")
                                .font(.footnote).foregroundStyle(TaskRedesignTheme.secondary)
                        }
                    } else {
                        fallbackSummaryCard
                    }

                    if hasUncertainReceipts {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("网盘回执待核实", systemImage: "exclamationmark.triangle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(MMTheme.accent)
                            ForEach(pendingUploads) { upload in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(upload.after?.name ?? "素材文件").font(.footnote.weight(.medium))
                                    Text("请先核实云端结果，再继续操作。")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Button {
                                Task { await reconcilePendingUploads() }
                            } label: {
                                Text(recoveringUpload ? "核实中…" : "重新核实")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(MMTheme.accent)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(recoveringUpload || ExecutionEngine.shared.isCancellingSession
                                || ExecutionEngine.shared.manuallyVerifyingRunIds.contains(run.id)
                                || ExecutionEngine.shared.isRollingBack
                                || ExecutionEngine.shared.isExecuting(accountId: run.accountId))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                    }

                    failureSection

                    // 没有可执行按钮时，说明随正文滚动，避免占用底部安全区。
                    if result.canOfferRetry && !attempting && !rollingBack && retryPreview?.attempt != run && retryHint == nil {
                        Text(hasUncertainReceipts ? "核实网盘回执后可继续。" : "原计划暂无可继续的操作，请在预览中核对。")
                            .font(.caption).foregroundStyle(TaskRedesignTheme.secondary)
                    }
                    if let retryHint {
                        Text(retryHint)
                            .font(.footnote)
                            .foregroundStyle(MMTheme.accent)
                            .padding(.horizontal, 4)
                    }
                    if let control = cancellation.controls[run.id], control.state == "needs_asset_choice" {
                        Button("撤销暂停：\(control.unverifiedAssetIds.count) 项旧素材需确认转存") {
                            assetChoice = control
                        }
                            .font(.footnote).disabled(rollingBack)
                    } else if let control = cancellation.controls[run.id], control.mode == "undo",
                              ["requested", "undoing"].contains(control.state), !ExecutionEngine.shared.isRollingBack {
                        Button("撤销中断，继续处理") {
                            Task { await runRollback(accepting: control) }
                        }
                            .font(.footnote).disabled(rollingBack)
                    }
                    if let rollbackHint {
                        Text(rollbackHint)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                    }

                    footer
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !result.undoCompleted { actionBar }
        }
        .task(id: run) {
            let attempt = run
            guard result.canOfferRetry, confirmedAttempt(attempt) != nil else { retryPreview = nil; return }
            retryPreview = try? previewRetry(attempt)
        }
        .onAppear {
            guard !didSetInitialExpansion else { return }
            didSetInitialExpansion = true
            if expandedWorks.isEmpty, result.state == .succeeded || result.state == .stopped, let first = works.first {
                expandedWorks.insert(first.id)
            }
        }
        .softTopScrollEdge()
        .navigationTitle(taskCopy("整理详情"))
        .navigationBarTitleDisplayMode(.inline)
        // 在导航栈上方展示，保留导航栏、安全区和滚动位置。
        .fullScreenCover(item: $confirmation, onDismiss: finishConfirmation) { target in
            Group {
                switch target {
                case .retry(let preview): retryConfirmation(preview)
                case .undo(_, let impact): undoConfirmation(effect: impact)
                }
            }
            .presentationBackground(.clear)
            .interactiveDismissDisabled()
        }
        .sheet(item: $logTarget) { target in
            TaskExecutionLogSheet(run: target.run, work: target.work)
        }
        .alert("确认转存旧素材？", isPresented: Binding(get: { assetChoice != nil }, set: { if !$0 { assetChoice = nil } }), presenting: assetChoice) { control in
            Button("确认转存并继续撤销") {
                assetChoice = nil
                Task { await runRollback(accepting: control) }
            }
            Button("取消", role: .cancel) { assetChoice = nil }
        } message: { control in
            let rows = ReversibleWalStore.shared.rows(taskId: control.taskId)
            let names = control.unverifiedAssetIds.map { id in rows.first(where: { $0.id == id })?.after?.name ?? id }
            Text("以下旧素材缺少内容摘要，可能包含后续修改。确认后只将当前素材移动到可恢复的撤销保留区，不删除：\n" + names.joined(separator: "\n"))
        }
    }

    private var heroStatusHeader: some View {
        let counts = result.counts
        let content: (title: String, subtitle: String, icon: String, fill: Color, tint: Color)
        switch result.state {
        case _ where result.undoCompleted:
            content = (taskCopy("已撤销"), taskCopy("本次整理已撤销，可在日志中查看处理结果。"), "arrow.uturn.backward",
                       TaskRedesignTheme.neutralFill, TaskRedesignTheme.text)
        case .running where pausedInPlace, .stopped where pausedInPlace:
            content = ("已暂停", "已完成 \(counts.success)/\(counts.total) 项，可在任务中心继续。", "pause.fill",
                       TaskRedesignTheme.neutralFill, TaskRedesignTheme.text)
        case .running:
            content = ("整理中", "已完成 \(counts.success)/\(counts.total) 项。", "arrow.triangle.2.circlepath",
                       TaskRedesignTheme.warningFill, TaskRedesignTheme.link)
        case .stopped:
            let subtitle = hasUncertainReceipts
                ? "已完成 \(counts.success)/\(counts.total) 项，仍有网盘回执待核实。"
                : (counts.success == 0 && !hasRollbackable
                ? taskCopy("你手动停止了任务，%lld 部作品共完成 %lld/%lld 项，文件还没有被改动。", matchingPlan?.uniqueMediaCount ?? 0, counts.success, counts.total)
                : taskCopy("你手动停止了任务，已完成 %lld/%lld 项，已完成的操作保持不变。", counts.success, counts.total))
            content = (taskCopy("已停止"), subtitle, "stop.fill", TaskRedesignTheme.neutralFill, TaskRedesignTheme.text)
        case .interrupted:
            content = (taskCopy("出错中断"), taskCopy("遇到错误，已自动停止。已完成的 %lld 项保持不变，%lld 项还没执行。", counts.success, counts.notRun),
                       "exclamationmark.octagon.fill", TaskRedesignTheme.failureFill, TaskRedesignTheme.failureText)
        case .failed(let stopped):
            let summary = stopped
                ? taskCopy("任务已手动停止 · 成功 %lld · 失败 %lld · 未执行 %lld · 共 %lld 项", counts.success, counts.failed, counts.notRun, counts.total)
                : taskCopy("任务已结束 · 成功 %lld · 失败 %lld · 未执行 %lld · 共 %lld 项", counts.success, counts.failed, counts.notRun, counts.total)
            content = (taskCopy("%lld 项需要处理", counts.failed), summary, "exclamationmark.triangle.fill",
                       TaskRedesignTheme.warningFill, TaskRedesignTheme.link)
        case .succeeded:
            let summary = matchingPlan.map { taskCopy("%lld 部作品共 %lld 项已完成，没有冲突。", $0.uniqueMediaCount, counts.total) }
                ?? "共 \(counts.total) 项已完成，没有冲突。"
            content = (taskCopy("全部成功"), summary, "checkmark", TaskRedesignTheme.successFill, TaskRedesignTheme.successText)
        case .finishedWithSkips:
            content = ("整理已结束", "成功 \(counts.success) · 共 \(counts.total) 项。可在日志中查看跳过原因。",
                       "minus", TaskRedesignTheme.neutralFill, TaskRedesignTheme.text)
        case .noChanges:
            content = (taskCopy("无有效操作"), "这次任务没有已完成的操作。", "minus",
                       TaskRedesignTheme.neutralFill, TaskRedesignTheme.text)
        }
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: content.icon)
                .font(.title2.weight(.semibold))
                .foregroundStyle(content.tint)
                .frame(width: 56, height: 56)
                .background(content.fill, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(content.title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                Text(content.subtitle).font(.subheadline).foregroundStyle(TaskRedesignTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(TaskRedesignTheme.text)
        .padding(.vertical, 6)
    }

    private func workResultCard(_ work: TaskResult.Work, active: Set<String>) -> some View {
        let group = work.group
        let actions = work.actions
        let counts = TaskResult.Counts(actions)
        let expanded = expandedWorks.contains(group.id)
        let planned = result.state == .stopped || result.state == .running
        let stoppedAt = run.stoppedActionId ?? (result.state == .stopped ? actions.first(where: { !$0.done })?.id : nil)
        let summary = taskWorkSubtitle(group, actions: actions, detail: true)
        let items = planned || result.state == .interrupted ? "共 \(counts.total) 项"
            : "\(counts.failed > 0 ? "成功 " : "")\(counts.success)/\(counts.total) 项"
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                taskWorkPoster(group, width: 64, height: 92)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(taskMediaType(group)).font(.caption2.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2).fixedSize()
                            .background(TaskRedesignTheme.typeFill, in: RoundedRectangle(cornerRadius: 4))
                        Text(work.title).font(.headline).lineLimit(2)
                    }
                    Text([summary, items].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(TaskRedesignTheme.secondary)
                    if result.state == .succeeded {
                        let categories = Dictionary(grouping: actions, by: TaskResult.Category.init)
                        Text(TaskResult.Category.allCases.compactMap { category in
                            categories[category].map { "\(category.rawValue) \($0.count)" }
                        }.joined(separator: " · "))
                        .font(.caption.monospacedDigit()).foregroundStyle(TaskRedesignTheme.secondary)
                    }
                    TaskStagePair(result: result, actions: actions, active: active, stopped: stoppedAt,
                                  interrupted: run.interruptionActionId, paused: pausedInPlace)
                        .padding(.top, 3)
                }
            }
            .padding(16)
            if result.state == .interrupted {
                TaskSegmentedProgress(counts: counts).padding(.horizontal, 16).padding(.bottom, 14)
            }
            Divider()
            HStack(spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        if expanded { expandedWorks.remove(group.id) } else { expandedWorks.insert(group.id) }
                    }
                } label: {
                    Label("\(planned ? "计划改动" : "改动明细") · \(counts.total) 项", systemImage: "chevron.right")
                        .labelStyle(TaskDisclosureLabelStyle(expanded: expanded))
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "已展开" : "已收起")
                Button { logTarget = LogTarget(run: run, work: group) } label: {
                    Text(taskCopy("查看日志")).font(.subheadline).frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(TaskRedesignTheme.link)
                .accessibilityLabel("查看《\(work.title)》日志")
            }
            .padding(.horizontal, 16)
            if expanded {
                let files = Array(actions.lazy.filter {
                    !$0.oldName.isEmpty && !$0.newName.isEmpty && $0.oldName != $0.newName
                }.prefix(2))
                let sample = files.isEmpty ? Array(actions.prefix(2)) : files
                ForEach(sample) { action in
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        if !action.oldName.isEmpty {
                            Text(action.oldName).font(.caption).foregroundStyle(TaskRedesignTheme.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.right").foregroundStyle(TaskRedesignTheme.link)
                            Text(action.newName.isEmpty ? action.oldName : action.newName)
                                .lineLimit(1).truncationMode(.middle)
                        }.font(.footnote.weight(.medium))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
                if actions.count > sample.count {
                    Divider()
                    NavigationLink {
                        TaskItemsView(run: run, work: group)
                    } label: {
                        Text("查看全部 \(actions.count) 项改动")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(TaskRedesignTheme.link)
                    .accessibilityLabel("查看《\(work.title)》全部 \(actions.count) 项改动")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TaskRedesignTheme.card, in: RoundedRectangle(cornerRadius: 20))
    }

    private var fallbackSummaryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(run.sourceLabel.isEmpty ? "本次整理" : run.sourceLabel).font(.headline)
            Text("成功 \(run.succeeded) · 失败 \(run.failed) · 共 \(run.total) 项")
                .font(.footnote.monospacedDigit()).foregroundStyle(TaskRedesignTheme.secondary)
            if matchingPlan == nil {
                Text("旧版记录只保存了汇总计数。").font(.caption).foregroundStyle(TaskRedesignTheme.secondary)
            }
            Button("查看原始日志") { logTarget = LogTarget(run: run, work: nil) }
                .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(TaskRedesignTheme.card, in: RoundedRectangle(cornerRadius: 20))
    }

    private var failures: [TaskFailure] {
        let actions = matchingPlan?.actions.filter { !$0.done && $0.error != nil } ?? []
        var counted: [String: Int] = [:]
        var failures = actions.map { action in
            let raw = action.error ?? ""
            counted[raw, default: 0] += 1
            return TaskFailure(id: action.id, action: action, raw: raw, provider: run.provider,
                               interruption: action.id == run.interruptionActionId ? run.interruption : nil)
        }
        for (index, raw) in run.errors.enumerated() {
            if counted[raw, default: 0] > 0 {
                counted[raw, default: 0] -= 1
            } else {
                failures.append(TaskFailure(id: "log-\(index)", action: nil, raw: raw,
                                            provider: run.provider, interruption: raw == run.errors.last ? run.interruption : nil))
            }
        }
        return failures
    }

    @ViewBuilder private var failureSection: some View {
        let entries = failures
        if result.state == .interrupted {
            let primary = entries.first { $0.id == run.interruptionActionId }
                ?? entries.first(where: \.storageFull) ?? entries.last
            let others = entries.filter { $0.id != primary?.id }
            VStack(alignment: .leading, spacing: 8) {
                Text(taskCopy("中断原因")).font(.caption.bold()).foregroundStyle(TaskRedesignTheme.failureText)
                Text(primary?.reason ?? "遇到错误，已自动停止").font(.headline)
                Text(primary?.title ?? "后续操作已暂停，已完成的操作会保留。").font(.subheadline)
                    .foregroundStyle(TaskRedesignTheme.secondary)
                Text(primary?.nextStep ?? "请查看日志。").font(.subheadline.bold()).foregroundStyle(TaskRedesignTheme.link)
                if let code = primary?.code { Text(code).font(.caption2).foregroundStyle(TaskRedesignTheme.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(TaskRedesignTheme.failureFill, in: RoundedRectangle(cornerRadius: 20))
            if let first = others.first {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showOtherFailures.toggle() }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(taskCopy("另有 %lld 项失败：%@", others.count, first.title)).font(.subheadline.weight(.semibold))
                            Text(first.reason).font(.footnote).foregroundStyle(TaskRedesignTheme.secondary)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: showOtherFailures ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(TaskRedesignTheme.card, in: RoundedRectangle(cornerRadius: 20))
                .accessibilityValue(showOtherFailures ? "已展开" : "已收起")
                if showOtherFailures { ForEach(others) { TaskErrorCard(error: $0) } }
            }
            if !entries.isEmpty { copyErrors(entries) }
        } else if !entries.isEmpty || result.counts.failed > 0 {
            HStack {
                Text(taskCopy("需要处理（%lld）", result.counts.failed)).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if !entries.isEmpty { copyErrors(entries) }
            }
            if entries.isEmpty {
                Text("本次整理没有可显示的逐项错误，请查看日志。")
                    .font(.footnote).foregroundStyle(TaskRedesignTheme.secondary)
            }
            ForEach(entries) { TaskErrorCard(error: $0) }
        }
    }

    private func copyErrors(_ entries: [TaskFailure]) -> some View {
        Button(copiedErrors ? "已复制" : taskCopy("复制错误详情")) {
            UIPasteboard.general.string = entries.map { error in
                error.title + "\n" + error.explanation
            }.joined(separator: "\n\n")
            copiedErrors = true
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(TaskRedesignTheme.link)
        .frame(minWidth: 44, minHeight: 44)
    }

    private var footer: some View {
        let finish = run.finishedAt ?? run.interruptedAt ?? (run.status == "running" ? Date() : nil)
        let seconds = max(0, (finish ?? run.startedAt).timeIntervalSince(run.startedAt))
        let duration = seconds < 60
            ? "\(seconds.formatted(.number.precision(.fractionLength(0...1)))) 秒"
            : "\(Int(seconds) / 60) 分 \(Int(seconds) % 60) 秒"
        let summary = Text(finish != nil ? taskCopy("任务 ID %@ · 耗时 %@", run.id, duration) : "任务 ID \(run.id)")
            .font(.caption.monospacedDigit()).foregroundStyle(TaskRedesignTheme.secondary)
            .textSelection(.enabled)
        let link = NavigationLink {
            TaskItemsView(run: run)
        } label: {
            Text(taskCopy("查看全部")).font(.footnote).underline().foregroundStyle(TaskRedesignTheme.link)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { summary; link }
            VStack(spacing: 0) { summary; link }
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
    }

    private func retryTitle(_ count: Int) -> String {
        let counts = result.counts
        if result.state == .interrupted { return taskCopy("已处理，继续剩余 %lld 项", count) }
        if counts.failed > 0 && count == counts.remaining {
            return taskCopy("继续剩余 %lld 项（失败 %lld · 未执行 %lld）", count, counts.failed, counts.notRun)
        }
        return taskCopy("继续剩余 %lld 项", count)
    }

    @ViewBuilder private var actionBar: some View {
        let engine = ExecutionEngine.shared
        let preview = retryPreview.flatMap { result.canOfferRetry && !attempting && $0.attempt == run ? $0 : nil }
        let impact = TaskUndoImpact(wal: walRows.filter { $0.accountId == run.accountId }, journal: journalRows)
        let canUndo = !attempting && result.canOfferUndo(hasReversibleChanges: impact.total > 0)
        if result.state == .succeeded || result.state == .finishedWithSkips || preview != nil || canUndo || rollingBack {
            VStack(spacing: 2) {
                if result.state == .succeeded || result.state == .finishedWithSkips {
                    NavigationLink { FilmLibraryView() } label: { primaryLabel(taskCopy("查看媒体库")) }
                        .buttonStyle(.plain)
                } else if let preview {
                    Button { openRetry(preview) } label: { primaryLabel(retryTitle(preview.writes.count)) }
                        .buttonStyle(.plain)
                        .accessibilityFocused($actionFocus, equals: .primary)
                        .disabled(recoveringUpload || rollingBack || engine.isCancellingSession
                                  || hasUncertainReceipts || cancellation.hasUndoRequest(for: run.id))
                }
                if canUndo || rollingBack {
                    Button { presentConfirmation(.undo(run, impact)) } label: {
                        HStack(spacing: 6) {
                            if rollingBack { ProgressView().controlSize(.small) }
                            Text(rollingBack ? "正在撤销…" : taskCopy("撤销本次整理…"))
                        }
                        .font(.subheadline.weight(.medium)).foregroundStyle(TaskRedesignTheme.errorLink)
                        .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityFocused($actionFocus, equals: .undo)
                    .disabled(rollingBack || engine.isRunning || engine.isRollingBack || engine.isCancellingSession
                              || engine.manuallyVerifyingRunIds.contains(run.id) || hasUncertainReceipts)
                } else if result.counts.success == 0 {
                    Text(hasRollbackable ? "尚无完成项，请查看日志核对已写入的辅助操作。"
                         : taskCopy("还没有已完成的操作，所以没有可撤销的内容"))
                        .font(.caption).foregroundStyle(TaskRedesignTheme.secondary)
                        .padding(.vertical, 5)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.regularMaterial)
            .overlay(alignment: .top) { Rectangle().fill(TaskRedesignTheme.border).frame(height: 1) }
        }
    }

    private func primaryLabel(_ title: String) -> some View {
        Text(title).font(.headline).multilineTextAlignment(.center)
            .foregroundStyle(TaskRedesignTheme.orangeInk)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(TaskRedesignTheme.orange, in: Capsule())
    }

    private func presentConfirmation(_ target: Confirmation) {
        guard confirmation == nil, decision == nil else { return }
        withoutViewAnimation { confirmation = target }
    }

    private func closeConfirmation(_ accepted: Bool) {
        guard let confirmation else { return }
        withoutViewAnimation {
            decision = (confirmation, accepted)
            self.confirmation = nil
        }
    }

    // 等系统关闭透明全屏层后再恢复焦点或跳转，避免重试成功时关闭了错误的页面。
    private func finishConfirmation() {
        guard let decision else { return }
        self.decision = nil
        actionFocus = decision.target.id
        guard decision.accepted else { return }
        switch decision.target {
        case .retry(let preview): retryFailedActions(preview)
        case .undo(let attempt, let impact):
            Task { await runRollback(confirmed: attempt, expectedImpact: impact) }
        }
    }

    private func retryConfirmation(_ target: RetryConfirmation) -> some View {
        let actions = target.writes
        let grouped = Dictionary(grouping: actions, by: TaskResult.ActionSection.init)
        let other = grouped[.other]?.count ?? 0
        let artwork = grouped[.artwork]?.count ?? 0
        return TaskConfirmDialog(
            title: taskCopy("继续剩余 %lld 项？", actions.count),
            message: taskCopy("只处理本次任务中还没完成的操作，并自动创建需要的目录。原执行记录会保留。"),
            confirmText: taskCopy("确认继续"), destructive: false, reduceMotion: reduceMotion,
            finish: closeConfirmation
        ) {
            TaskDialogRow(title: "视频与字幕", value: "\(actions.count - artwork - other) 项")
            TaskDialogRow(title: "NFO 与海报", value: "\(artwork) 项")
            if other > 0 { TaskDialogRow(title: "其他操作", value: "\(other) 项") }
        }
    }

    private func undoConfirmation(effect: TaskUndoImpact) -> some View {
        TaskConfirmDialog(
            title: taskCopy("撤销本次整理？"),
            message: taskCopy("仅撤销本次整理已执行的操作，其他任务不受影响。遇到文件变更、冲突或素材校验信息不足时会停止，并保留日志。"),
            confirmText: taskCopy("确认撤销"), destructive: true, reduceMotion: reduceMotion,
            finish: closeConfirmation
        ) {
            Text("将还原 \(effect.total) 项").font(.caption.weight(.semibold)).foregroundStyle(TaskRedesignTheme.secondary)
            if effect.renamedFiles > 0 {
                TaskDialogRow(title: "\(effect.renamedFiles) 个文件", value: "恢复原文件名")
            }
            if effect.restored > effect.renamedFiles {
                TaskDialogRow(title: "\(effect.restored - effect.renamedFiles) 项改动", value: "恢复原名或位置")
            }
            if effect.nfo + effect.images > 0 {
                TaskDialogRow(title: "\(effect.nfo) 个 NFO、\(effect.images) 张海报",
                              value: effect.deleted > 0 ? "移入回收站" : "移入撤销暂存", destructive: effect.deleted > 0)
            }
            let folders = effect.stashed + effect.deleted - effect.nfo - effect.images
            if folders > 0 {
                TaskDialogRow(title: "\(folders) 个新建目录", value: effect.deleted > 0 ? "移入回收站" : "移入撤销暂存",
                              destructive: effect.deleted > 0)
            }
            if let example = effect.example {
                Divider()
                Text("例：\(example)").font(.caption).foregroundStyle(TaskRedesignTheme.secondary)
            }
        }
    }

    // MARK: - 动作逻辑

    private func reconcilePendingUploads() async {
        guard !recoveringUpload, hasUncertainReceipts, let attempt = confirmedAttempt(run),
              !ExecutionEngine.shared.isExecuting(accountId: attempt.accountId) else { return }
        guard ExecutionEngine.shared.beginManualVerification(attempt.id) else { return }
        recoveringUpload = true
        defer {
            recoveringUpload = false
            ExecutionEngine.shared.endManualVerification(attempt.id)
        }
        do {
            let drive = try TaskUploadRecovery.drive(for: attempt)
            let report = await JournalReconciler.reconcileTask(taskId: attempt.id, drive: drive,
                                                               matchingArtwork: TaskUploadRecovery.matchingArtwork(attempt, drive: drive))
            if let current = PlanAndTaskStore.shared.tasks.first(where: { $0.id == attempt.id && $0.status == "paused" }) {
                _ = TaskUploadRecovery.settle(current)
            }
            retryHint = report.entries.first(where: { $0.outcome == "uncertain" })?.detail
                ?? (report.confirmedRetained > 0 ? "核实完成，已保留 \(report.confirmedRetained) 项现有素材" : "核实完成")
        } catch {
            retryHint = error.localizedDescription
        }
    }

    private func previewRetry(_ attempt: TaskRun) throws -> RetryConfirmation? {
        guard let captured = attempt.executionSnapshot,
              let plan = PlanAndTaskStore.shared.plans.first(where: { $0.id == attempt.planId && $0.accountId == attempt.accountId })
        else { return nil }
        let requested = TaskResult.retryActions(in: captured).map(\.id)
        guard !requested.isEmpty else { return nil }
        let writes = try ExecutionEngine.shared.previewRetry(plan: plan, actionIds: requested, attemptId: attempt.id)
        return .init(attempt: attempt, requested: requested, writes: writes)
    }

    private func openRetry(_ preview: RetryConfirmation) {
        guard let current = confirmedAttempt(preview.attempt), !hasUncertainReceipts else { return }
        do {
            let prepared = try previewRetry(current)
            retryPreview = prepared
            guard prepared == preview else {
                retryHint = "待处理范围已变化，请重新核对后继续"
                return
            }
            presentConfirmation(.retry(preview))
        } catch {
            retryPreview = nil
            retryHint = error.localizedDescription
        }
    }

    private func retryFailedActions(_ target: RetryConfirmation) {
        guard let attempt = confirmedAttempt(target.attempt) else {
            retryHint = "原记录已变化或删除，未重试"
            return
        }
        let current = attempt.status == "paused" ? TaskUploadRecovery.settle(attempt) : attempt
        guard JournalReconciler.uncertainRows(runId: current.id).isEmpty,
              !ReversibleWalStore.shared.hasUncertain(taskId: current.id),
              !cancellation.hasUndoRequest(for: current.id) else {
            retryHint = "请先核实网盘回执和撤销状态"
            return
        }
        do {
            let prepared = try previewRetry(current)
            guard let prepared, prepared.requested == target.requested, prepared.writes == target.writes else {
                retryPreview = prepared
                retryHint = "待处理范围已变化，请重新核对后继续"
                return
            }
            guard let plan = PlanAndTaskStore.shared.plans.first(where: { $0.id == current.planId && $0.accountId == current.accountId }) else {
                retryHint = "找不到原始计划，无法重试"
                return
            }
            let drive = try TaskUploadRecovery.drive(for: current)
            guard ExecutionEngine.shared.enqueueOrStart(plan: plan, drive: drive, actionIds: target.requested,
                                                        retryOfRunId: current.id) else {
                retryHint = ExecutionEngine.shared.lastStartError
                return
            }
            if let onContinue { onContinue() } else { dismiss() }
        } catch {
            retryHint = error.localizedDescription
        }
    }

    private func runRollback(accepting control: TaskControl? = nil, confirmed target: TaskRun? = nil,
                             expectedImpact: TaskUndoImpact? = nil) async {
        guard !rollingBack && !ExecutionEngine.shared.isRollingBack else { return }
        guard let attempt = confirmedAttempt(target ?? run),
              control == nil || (control?.taskId == attempt.id && control?.accountId == attempt.accountId) else {
            rollbackHint = "原记录已变化或删除，未撤销"
            return
        }
        let taskId = attempt.id
        let accountId = attempt.accountId
        if let expectedImpact {
            let current = TaskUndoImpact(wal: ReversibleWalStore.shared.rows(taskId: taskId)
                .filter { $0.accountId == accountId }, journal: OperationJournal.shared.rows(forRunId: taskId))
            guard current == expectedImpact, current.total > 0 else {
                rollbackHint = "可撤销范围已变化，请重新核对后确认"
                return
            }
        }
        if ExecutionEngine.shared.isRunning || ExecutionEngine.shared.isCancellingSession
            || ExecutionEngine.shared.manuallyVerifyingRunIds.contains(taskId) {
            rollbackHint = "其他任务正在执行，请等待其停止后再撤销本次整理"
            return
        }
        guard let drive = try? TaskUploadRecovery.drive(for: attempt) else {
            rollbackHint = "找不到可用的云盘账号，无法撤销"
            return
        }
        rollingBack = true
        retryHint = nil
        defer { rollingBack = false }
        do {
            let request: TaskControl
            if let current = cancellation.controls[taskId], current.mode == "undo", ["requested", "undoing"].contains(current.state) {
                request = current
            } else {
                request = try cancellation.request(taskId: taskId, accountId: accountId, undo: true,
                    acceptedUnverifiedAssetIds: control?.unverifiedAssetIds ?? [])
            }
            let result = await cancellation.apply(control: request, drive: drive)
            let summary = ExecutionEngine.rollbackSummary(runId: taskId)
            let legacy = ReversibleWalStore.shared.rows(taskId: taskId).isEmpty
                ? OperationJournal.shared.rows(forRunId: taskId).filter { $0.status == .undone }.count : 0
            let counts = "已处理 \(summary.undone + legacy) 项，其中转存保留 \(summary.preservedAssets) 项"
            switch result.state {
            case "completed": rollbackHint = "撤销完成：" + counts
            case "needs_asset_choice": rollbackHint = "撤销暂停：" + counts + "。旧素材缺少摘要，请确认是否转存保留。"
            case "needs_backup_choice": rollbackHint = "撤销暂停：" + counts + "。原备份缺失，请在任务中心选择处理方式。"
            default:
                let reason = "请在日志中核对冲突或尚未确认的操作后继续。"
                rollbackHint = "撤销暂停：" + counts + "。" + reason
            }
        } catch {
            rollbackHint = "撤销未继续：\(error.localizedDescription)"
        }
    }
}

// MARK: - 整理日志 / 刮削日志底部抽屉（参考图 4 & 图 5）

private enum TaskLogTab: String, CaseIterable {
    case organize = "整理日志"
    case scrape = "刮削日志"
}

/// 整理日志与操作明细共用名称层级。状态、时间、重试等控件由所在页面提供。
struct TaskNameDetails: View {
    let names: TaskLogNames
    var operation: String? = nil
    var note: String? = nil
    var usesSecondaryName = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if !names.primary.isEmpty || operation != nil {
                let prefix = Text(verbatim: operation.map { "[\($0)] " } ?? "").foregroundStyle(Color.primary)
                let name = Text(verbatim: names.primary)
                    .foregroundStyle(usesSecondaryName ? Color.secondary : Color.primary.opacity(0.78))
                Text("\(prefix)\(name)")
                    .font(.caption.monospaced())
            }
            if let original = names.original {
                Text(verbatim: "原：\(original)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let note, !note.isEmpty {
                Text(verbatim: note).font(.caption).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading)
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

private struct TaskLogEntry: Identifiable {
    let id: String
    let isScrape: Bool
    let title: String
    let statusLabel: String
    let statusColor: Color
    let names: TaskLogNames
    let hasTargetName: Bool
    let note: String?
    let error: String?
    let timestamp: Date?
}

private struct TaskExecutionLogSheet: View {
    let run: TaskRun
    let journalRows: [JournalRow]
    let walRows: [ReversibleWalRecord]
    let work: PlanGroup?

    @State private var selectedTab: TaskLogTab = .organize
    @State private var detent: PresentationDetent = .medium

    init(run: TaskRun, work: PlanGroup?) {
        self.run = run
        self.work = work
        let records = TaskLogScope.records(for: run, groupId: work?.id,
                                           journal: OperationJournal.shared.rows(forRunId: run.id),
                                           wal: ReversibleWalStore.shared.rows(taskId: run.id))
        journalRows = records.journal
        walRows = records.wal
    }

    private var entries: [TaskLogEntry] {
        var result: [TaskLogEntry] = []
        var seenActionIds = Set<String>()
        let walByAction = Dictionary(walRows.map { ($0.actionId, $0) }, uniquingKeysWith: { first, second in
            first.sequence >= second.sequence ? first : second
        })

        let journalDirectoryIds = Set(journalRows.filter { $0.op == "mkdir" }.map(\.actionId))
        let directoryIds = journalDirectoryIds.union(walRows.filter { $0.operation == "mkdir" }.map(\.actionId))

        for row in journalRows {
            seenActionIds.insert(row.actionId)
            let isScrape = row.op == "artwork"
            let title = humanTitle(op: row.op, kind: row.kind, newName: row.newName)
            let final = row.op == "mkdir" ? walByAction[row.actionId + ":finalize"] : nil
            let wal = final ?? walByAction[row.actionId]
            let status = TaskLogStatus(journalState: row.status.rawValue, journalError: row.error, walState: wal?.state, walError: wal?.error)
            let (stLabel, stColor) = statusPresentation(status)
            result.append(TaskLogEntry(
                id: "j-\(row.id)",
                isScrape: isScrape,
                title: title,
                statusLabel: stLabel,
                statusColor: stColor,
                names: TaskLogNames(oldName: row.oldName, newName: row.newName),
                hasTargetName: !row.newName.isEmpty,
                note: status.note,
                error: status.error,
                timestamp: final?.updatedAt ?? row.timestamp
            ))
        }

        for row in walRows where !seenActionIds.contains(row.actionId) {
            let isFinalize = row.actionId.hasSuffix(":finalize")
            if isFinalize, directoryIds.contains(String(row.actionId.dropLast(":finalize".count))) { continue }
            let final = row.operation == "mkdir" ? walByAction[row.actionId + ":finalize"] : nil
            let displayed = final ?? row
            let isScrape = row.operation == "artwork" || row.operation == "upload"
            let primaryName = displayed.after?.name ?? displayed.before?.name ?? "未记录文件名"
            let title = humanTitle(op: isFinalize ? "mkdir" : row.operation, kind: displayed.after?.directory == true ? "folder" : "", newName: primaryName)
            let status = TaskLogStatus(walState: displayed.state, walError: displayed.error)
            let (stLabel, stColor) = statusPresentation(status)
            let oldName = row.operation == "mkdir" || isFinalize ? nil : row.before?.name
            result.append(TaskLogEntry(
                id: "w-\(row.id)",
                isScrape: isScrape,
                title: title,
                statusLabel: stLabel,
                statusColor: stColor,
                names: TaskLogNames(oldName: oldName, newName: displayed.after?.name, fallback: primaryName),
                hasTargetName: displayed.after?.name.isEmpty == false,
                note: status.note,
                error: status.error,
                timestamp: displayed.updatedAt
            ))
        }

        return result
    }

    private var shownEntries: [TaskLogEntry] {
        entries.filter { selectedTab == .scrape ? $0.isScrape : !$0.isScrape }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground).ignoresSafeArea()

            LinearGradient(
                colors: [Color.orange.opacity(0.24), Color.yellow.opacity(0.08), Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 150)
            .ignoresSafeArea(edges: [.top, .horizontal])
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                // 顶部双 Tab：整理日志 | 刮削日志 + 右侧任务 ID
                HStack(alignment: .center, spacing: 18) {
                    ForEach(TaskLogTab.allCases, id: \.self) { tab in
                        let isOn = selectedTab == tab
                        DiscreteTabButton(value: tab, selection: $selectedTab) {
                            Text(tab.rawValue)
                                .font(isOn ? .headline.bold() : .subheadline)
                                .foregroundStyle(isOn ? .primary : .secondary)
                        }
                    }
                    Spacer()
                    Text("任务 ID：\(run.id)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 12)

                Text(work.map { "作品：\($0.title.isEmpty ? $0.folderName : $0.title)" } ?? "本次整理")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.bottom, 8)

                logPane
                    // 切换分类时从新列表顶部开始，不让分段标题的动画带动日志行。
                    .id(selectedTab)
                    .transition(.identity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .animation(nil, value: selectedTab)
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder private var logPane: some View {
        let shownEntries = self.shownEntries
        if shownEntries.isEmpty {
            ContentUnavailableView(
                selectedTab == .organize ? "暂无整理日志" : "暂无刮削日志",
                systemImage: selectedTab == .organize ? "folder" : "photo.on.rectangle.angled",
                description: Text(work == nil ? "本次整理没有对应的执行日志记录。" : "这部作品在本轮任务中没有对应的执行日志记录。")
            )
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shownEntries.enumerated()), id: \.element.id) { idx, entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(entry.title)
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.primary)
                                Text(entry.statusLabel)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(entry.statusColor)
                                Spacer()
                                if let timestamp = entry.timestamp {
                                    Text(Self.logTimeFormatter.string(from: timestamp))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }

                            TaskNameDetails(names: entry.names, note: entry.note, usesSecondaryName: entry.hasTargetName)

                            if let err = entry.error, !err.isEmpty {
                                Text(TaskFailure(id: entry.id, action: nil, raw: err, provider: run.provider,
                                                 interruption: nil).logMessage)
                                    .font(.caption2)
                                    .foregroundStyle(MMTheme.redErr)
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)

                        if idx < shownEntries.count - 1 {
                            Divider().padding(.horizontal, 18)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
        }
    }

    private func humanTitle(op: String, kind: String, newName: String) -> String {
        let low = newName.lowercased()
        switch op {
        case "mkdir":
            return low.hasPrefix("season") ? "创建季文件夹" : "创建作品文件夹"
        case "move":
            if kind == LibraryDestination.kind || kind == AdaptiveDirectoryPlanner.kindAdaptiveMove { return "归档作品" }
            if ["folder", "disc_folder", "leftover"].contains(kind) { return "移动作品文件夹" }
            return kind == "subtitle" ? "移动字幕文件" : "移动视频文件"
        case "rename":
            if kind == "folder" { return "重命名文件夹" }
            if kind == "subtitle" { return "重命名字幕文件" }
            return "重命名视频文件"
        case "trash":
            return "清理重复/保留项"
        case "artwork", "upload":
            if kind == "episode_nfo" || (low.hasSuffix(".nfo") && low.range(of: #"s\d{1,2}e\d{1,3}"#, options: .regularExpression) != nil) { return "上传分集 NFO" }
            if kind == "season_nfo" || low == "season.nfo" { return "上传季 NFO" }
            if kind == "tvshow_nfo" || kind == "movie_nfo" || low.hasSuffix(".nfo") { return "上传作品 NFO" }
            if kind == "clearlogo" || low.contains("logo") { return "上传作品 LOGO" }
            if low.contains("fanart") || low.contains("backdrop") { return "上传作品背景图" }
            if low.contains("thumb") { return "上传分集缩略图" }
            if low.contains("season") && low.contains("poster") { return "上传季海报" }
            if low.contains("poster") || low == "folder.jpg" { return "上传作品海报" }
            return "上传刮削素材"
        default:
            return MMTheme.opLabel(op)
        }
    }

    private func statusPresentation(_ status: TaskLogStatus) -> (String, Color) {
        switch status.tone {
        case .success: return (status.label, MMTheme.accent)
        case .neutral: return (status.label, .secondary)
        case .warning: return (status.label, .orange)
        case .failure: return (status.label, MMTheme.redErr)
        }
    }

    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()
}

enum TaskRedesignTheme {
    private static func color(_ light: UInt32, _ dark: UInt32? = nil) -> Color {
        Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark ?? light : light
            return UIColor(red: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }

    static let page = color(0xF2F2F7, 0x161618)
    static let card = color(0xFFFFFF, 0x242427)
    static let text = color(0x1C1C1E, 0xF4F4F6)
    static let secondary = color(0x636366, 0xBBBBBF)
    static let border = color(0xD1D1D6, 0x595960)
    static let detailGlow = color(0xF3E8C5, 0x38301F)
    static let interruptedGlow = color(0xF6E3DA, 0x392622)
    static let centerGlow = color(0xF1E0D0, 0x352B24)
    static let orange = color(0xF29A4A)
    static let orangeInk = color(0x2A1400)
    static let link = color(0x9A4A00, 0xFFC18B)
    static let rotation = color(0xD4700A, 0xFFC18B)
    static let track = color(0xF6E6D3, 0x48372A)
    static let success = color(0x34A853)
    static let successFill = color(0xE3F3E8, 0x233C2C)
    static let successText = color(0x1E6B38, 0xA1E8B5)
    static let failure = color(0xD6362B)
    static let failureFill = color(0xFBE4E1, 0x482724)
    static let failureText = color(0xA3261D, 0xFFB3AA)
    static let errorLink = color(0xC0302A, 0xFF9B94)
    static let warningFill = color(0xFCEBCB, 0x45331F)
    static let neutralFill = color(0xECECF0, 0x37373B)
    static let typeFill = color(0x9333EA, 0x8C36CA)
    static let dialog = color(0xF8F8FA, 0x29292D)
    static let dialogBlock = color(0xEFEFF4, 0x39393D)
    static let cancelFill = color(0xE5E5EA, 0x49494E)
    static let overlay = color(0x141418).opacity(0.42)
}

func taskMediaType(_ group: PlanGroup) -> String {
    switch group.kind {
    case "tv": return "剧集"
    case "movie": return "电影"
    case "collection": return "合集"
    default: return "影视"
    }
}

func taskWorkSubtitle(_ group: PlanGroup, actions: [PlanAction], detail: Bool = false) -> String {
    if group.kind == "tv" {
        let video = actions.filter { $0.kind == "file" || $0.kind == "subtitle" || $0.kind == "episode_nfo" }
        let seasons = Set(video.compactMap(\.season)).sorted()
        let episodes = Set(video.compactMap(taskEpisodeTag))
        let seasonText = seasons.count == 1 ? "第 \(seasons[0]) 季" : (seasons.isEmpty ? nil : "\(seasons.count) 季")
        let type = detail ? (seasons.isEmpty ? nil : "已识别 \(seasons.count) 季") : taskMediaType(group)
        return [type, detail ? nil : seasonText, episodes.isEmpty ? nil : "\(episodes.count) 集"]
            .compactMap { $0 }.joined(separator: " · ")
    }
    return [detail ? "" : taskMediaType(group), group.year].filter { !$0.isEmpty }.joined(separator: " · ")
}

func taskEpisodeTag(_ action: PlanAction) -> String? {
    if let range = action.newName.range(of: #"S\d{1,3}E\d{1,4}-E\d{1,4}"#, options: [.regularExpression, .caseInsensitive]) {
        return action.newName[range].uppercased()
    }
    if let season = action.season ?? action.metadataSeason, let episode = action.episode ?? action.metadataEpisode,
       season >= 0, episode >= 0 { return String(format: "S%02dE%02d", season, episode) }
    for name in [action.newName, action.oldName] {
        if let range = name.range(of: #"S\d{1,3}E\d{1,4}(?:-E\d{1,4})?"#, options: [.regularExpression, .caseInsensitive]) {
            return name[range].uppercased()
        }
    }
    return nil
}

@MainActor
func taskWorkPoster(_ group: PlanGroup, width: CGFloat, height: CGFloat) -> some View {
    let poster = group.posterPath.flatMap { $0.isEmpty ? nil : AppSettings.shared.imageUrl(path: $0, size: "w185") }
    return TmdbImageView(url: poster, placeholderSystemName: group.kind == "tv" ? "tv" : "film")
        .frame(width: width, height: height)
        .background(TaskRedesignTheme.neutralFill)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
}

struct TaskStagePair: View {
    let result: TaskResult
    let actions: [PlanAction]
    let active: Set<String>
    var stopped: String? = nil
    var interrupted: String? = nil
    var compact = false
    var animate = false
    var paused = false

    var body: some View {
        let organize = chip("整理", actions.filter { $0.op != "artwork" })
        let scrape = chip("刮削", actions.filter { $0.op == "artwork" })
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                organize
                Rectangle().fill(TaskRedesignTheme.border).frame(width: 10, height: 1).accessibilityHidden(true)
                scrape
            }
            VStack(alignment: .leading, spacing: 5) { organize; scrape }
        }
    }

    private func chip(_ title: String, _ rows: [PlanAction]) -> some View {
        let interruptedHere = result.state == .interrupted && rows.contains { $0.id == interrupted }
        let status = interruptedHere ? TaskResult.Stage.interrupted
            : result.stage(rows, active: active, interruptedAction: interrupted, stoppedAction: stopped)
        return TaskStatusChip(label: title, status: status, animate: animate && !paused, compact: compact, paused: paused)
    }
}

struct TaskStatusChip: View {
    let label: String
    let status: TaskResult.Stage
    var animate: Bool = false
    var compact = false
    var paused = false

    private var appearance: (title: String, symbol: String, foreground: Color, background: Color) {
        switch status {
        case .notStarted:
            return (compact ? label : taskCopy("%@ 未开始", label), "circle", TaskRedesignTheme.secondary, TaskRedesignTheme.card)
        case .running:
            if paused { return ("已暂停", "pause.fill", TaskRedesignTheme.secondary, .clear) }
            return (taskCopy("%@中", label), "arrow.triangle.2.circlepath", TaskRedesignTheme.link, .clear)
        case .succeeded:
            return (taskCopy("已%@", label), "checkmark", TaskRedesignTheme.successText, TaskRedesignTheme.successFill)
        case .failed(let count):
            return (taskCopy("%@ %lld 项失败", label, count), "exclamationmark.circle.fill", TaskRedesignTheme.failureText, TaskRedesignTheme.failureFill)
        case .stopped:
            if paused { return ("\(label) 已暂停", "pause.fill", TaskRedesignTheme.text, TaskRedesignTheme.neutralFill) }
            return (taskCopy("%@ 已停止", label), "stop.fill", TaskRedesignTheme.text, TaskRedesignTheme.neutralFill)
        case .interrupted:
            return (taskCopy("%@ 已中断", label), "stop.fill", TaskRedesignTheme.failureText, TaskRedesignTheme.failureFill)
        }
    }

    var body: some View {
        let appearance = self.appearance
        HStack(spacing: 5) {
            Image(systemName: appearance.symbol)
                .modifier(ActivityRotation(rotating: animate && status == .running, period: 1))
                .foregroundStyle(status == .running ? TaskRedesignTheme.rotation : appearance.foreground)
                .accessibilityHidden(true)
            Text(appearance.title)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(appearance.foreground)
        .padding(.horizontal, compact ? 0 : 9)
        .padding(.vertical, compact ? 0 : 3)
        .frame(minHeight: compact ? 20 : 28)
        .fixedSize(horizontal: false, vertical: true)
        .background(compact ? Color.clear : appearance.background, in: Capsule())
        .overlay { if !compact && status == .notStarted { Capsule().strokeBorder(TaskRedesignTheme.border) } }
    }
}

private struct TaskDisclosureLabelStyle: LabelStyle {
    let expanded: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.rotationEffect(.degrees(expanded ? 90 : 0)).accessibilityHidden(true)
            configuration.title
        }
    }
}

private struct TaskSegmentedProgress: View {
    let counts: TaskResult.Counts

    var body: some View {
        let segments = [(counts.success, TaskRedesignTheme.success, "成功"), (counts.failed, TaskRedesignTheme.failure, "失败"),
                        (counts.notRun, TaskRedesignTheme.border, "未执行")]
        let visible = segments.enumerated().filter { $0.element.0 > 0 }
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                let width = max(0, proxy.size.width - CGFloat(max(0, visible.count - 1)) * 2)
                let failedWidth = counts.failed > 0 ? min(width, max(6, width * CGFloat(counts.failed) / CGFloat(max(1, counts.total)))) : 0
                HStack(spacing: 2) {
                    ForEach(visible, id: \.offset) { segment in
                        let share = segment.offset == 1 ? failedWidth
                            : (width - failedWidth) * CGFloat(segment.element.0) / CGFloat(max(1, counts.success + counts.notRun))
                        RoundedRectangle(cornerRadius: 4).fill(segment.element.1).frame(width: share)
                    }
                }
            }
            .frame(height: 8)
            HStack(spacing: 12) {
                ForEach(segments.indices, id: \.self) { i in
                    HStack(spacing: 5) {
                        Circle().fill(segments[i].1).frame(width: 8, height: 8)
                        Text("\(segments[i].2) \(segments[i].0)")
                    }
                }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(TaskRedesignTheme.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("成功 \(counts.success) 项，失败 \(counts.failed) 项，未执行 \(counts.notRun) 项")
    }
}

struct TaskFailure: Identifiable {
    let id: String
    let action: PlanAction?
    let raw: String
    let provider: String
    let interruption: TaskResult.Interruption?

    var storageFull: Bool {
        if interruption == .storageFull { return true }
        return (provider == ProviderKind.p123.rawValue && raw.range(of: #"(?<!\d)5055(?!\d)"#, options: .regularExpression) != nil)
            || (provider == ProviderKind.webdav.rawValue && raw.contains("服务器空间不足"))
    }

    var code: String? {
        if storageFull {
            if provider == ProviderKind.p123.rawValue { return "123 云盘错误码 5055" }
            if provider == ProviderKind.webdav.rawValue { return "WebDAV HTTP 507" }
        }
        if let range = raw.range(of: #"(?:错误码|HTTP|code)\s*[:：=]?\s*-?\d{3,6}\b"#, options: [.regularExpression, .caseInsensitive]) {
            return String(raw[range])
        }
        guard let action else { return nil }
        let labels: [String?] = [action.destLabel, action.newName, action.oldName]
        guard let label = labels.compactMap({ $0 }).first(where: {
            !$0.isEmpty && !$0.hasPrefix("action:") && $0 != action.destParentId && $0 != action.parentId
                && $0 != action.fileId && $0 != action.destRef && UUID(uuidString: $0) == nil
                && $0.contains(where: { $0.isLetter || $0 == "/" })
        }) else { return nil }
        return "目标：\(label)"
    }

    // 详细日志仍保留可读的服务端原因，过滤目录标识和执行内部引用。
    var logMessage: String {
        let identifiers = #"(?i)(?:parent_?id|folder_?id|dir_?id|file_?id|目录\s*ID|action:)\s*[:=：]?\s*[^\s,，;；\]\)）]+"#
        return raw.replacingOccurrences(of: identifiers, with: "（内部标识已隐藏）", options: .regularExpression)
    }

    var explanation: String {
        [reason, nextStep, code].compactMap { $0 }.joined(separator: "\n")
    }

    var title: String {
        guard let action else { return "操作失败" }
        let candidate = action.newName.isEmpty ? action.oldName : action.newName
        let name = candidate == action.destParentId || candidate == action.parentId || candidate.hasPrefix("action:") ? "" : candidate
        let operation = action.op == "artwork" ? "上传" : MMTheme.opLabel(action.op)
        return name.isEmpty ? "\(operation)失败" : "\(operation) \(name) 失败"
    }

    var reason: String {
        if storageFull { return provider == ProviderKind.p123.rawValue ? "123 云盘空间已满" : "云盘空间已满" }
        if interruption == .authorization { return "云盘登录已失效或当前账号没有权限。" }
        if interruption == .network { return "云盘连接中断，本次操作需要核实。" }
        if ConflictPolicy.isDeferrableConflict(raw) || raw.contains("目标已存在") {
            return "目标目录里已有同名文件或文件夹，已跳过，原文件没有改动。"
        }
        if raw.contains("没有权限") || raw.contains("权限不足") { return "当前账号没有操作权限。" }
        if raw.contains("目录不存在") || raw.contains("路径不存在") { return "目标路径不存在。" }
        return "操作没有成功。"
    }

    var nextStep: String {
        if storageFull { return "请先清理云盘空间或扩容，否则继续仍会失败。" }
        if interruption == .authorization { return "请重新登录或检查云盘权限，再继续。" }
        if interruption == .network { return "恢复网络连接，核实网盘回执后再继续。" }
        if ConflictPolicy.isDeferrableConflict(raw) || raw.contains("目标已存在") { return "先将已有\(action?.kind == "folder" || action?.op == "mkdir" ? "文件夹" : "文件")改名，再继续。" }
        if raw.contains("没有权限") || raw.contains("权限不足") { return "请检查云盘账号的读写权限，再继续。" }
        if raw.contains("目录不存在") || raw.contains("路径不存在") { return "请在云盘核对目标目录，再继续。" }
        return taskCopy("请查看日志，或稍后重试。")
    }
}

private struct TaskErrorCard: View {
    let error: TaskFailure

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.title3).foregroundStyle(TaskRedesignTheme.failureText)
                .frame(width: 24, height: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(error.title).font(.subheadline.bold())
                Text(error.reason).font(.footnote).foregroundStyle(TaskRedesignTheme.secondary)
                Text(error.nextStep).font(.footnote.weight(.semibold)).foregroundStyle(TaskRedesignTheme.link)
                if let code = error.code { Text(code).font(.caption2).foregroundStyle(TaskRedesignTheme.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(TaskRedesignTheme.card, in: RoundedRectangle(cornerRadius: 20))
    }
}

struct TaskDialogRow: View {
    let title: String
    let value: String
    var destructive = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer(minLength: 8)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
                .foregroundStyle(destructive ? TaskRedesignTheme.failureText : TaskRedesignTheme.text)
        }
        .font(.footnote)
    }
}

struct TaskDialogSurface<Content: View>: View {
    let progress: Double
    let reduceMotion: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            // 遮罩始终铺满整个屏幕，只有卡片参与缩放。
            TaskRedesignTheme.overlay
                .opacity(progress)
                .ignoresSafeArea()
                .accessibilityHidden(true)
            content()
                .scaleEffect(reduceMotion ? 1 : 0.96 + 0.04 * progress)
                .opacity(progress)
        }
    }
}

struct TaskConfirmDialog<Details: View>: View {
    let title: String
    let message: String
    let confirmText: String
    let destructive: Bool
    let reduceMotion: Bool
    var cancelText = "取消"
    let finish: (Bool) -> Void
    @ViewBuilder let details: () -> Details
    @AccessibilityFocusState private var focused: Bool
    @State private var visible = false

    private var animation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.18) }

    var body: some View {
        TaskDialogSurface(progress: visible ? 1 : 0, reduceMotion: reduceMotion) {
            ViewThatFits(in: .vertical) {
                card
                ScrollView { card }
            }
            .frame(maxWidth: 300)
            .padding(16)
            .disabled(!visible)
            .allowsHitTesting(visible)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { close(false) }
        .onAppear {
            withAnimation(animation) { visible = true }
            focused = true
        }
    }

    private func close(_ accepted: Bool) {
        guard visible else { return }
        withAnimation(animation, completionCriteria: .removed) {
            visible = false
        } completion: {
            finish(accepted)
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                .accessibilityFocused($focused)
            Text(message).font(.subheadline).foregroundStyle(TaskRedesignTheme.secondary)
            VStack(alignment: .leading, spacing: 6, content: details)
                .padding(12)
                .background(TaskRedesignTheme.dialogBlock, in: RoundedRectangle(cornerRadius: 14))
            TaskDialogActions(confirmText: confirmText, destructive: destructive, cancelText: cancelText,
                              cancel: { close(false) }, confirm: { close(true) })
        }
        .foregroundStyle(TaskRedesignTheme.text)
        .padding(.horizontal, 20).padding(.top, 24).padding(.bottom, 20)
        .background(TaskRedesignTheme.dialog, in: RoundedRectangle(cornerRadius: 28))
        .shadow(color: .black.opacity(0.16), radius: 18, y: 6)
    }
}

struct TaskDialogActions: View {
    let confirmText: String
    let destructive: Bool
    var cancelText = "取消"
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { buttons(inline: true) }
            VStack(spacing: 10) { buttons(inline: false) }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func buttons(inline: Bool) -> some View {
        Button(action: cancel) {
            label(cancelText, inline: inline, fill: TaskRedesignTheme.cancelFill, tint: TaskRedesignTheme.text)
        }
        Button(action: confirm) {
            label(confirmText, inline: inline, fill: destructive ? TaskRedesignTheme.failure : TaskRedesignTheme.orange,
                  tint: destructive ? .white : TaskRedesignTheme.orangeInk)
        }
    }

    private func label(_ title: String, inline: Bool, fill: Color, tint: Color) -> some View {
        Text(title)
            .font(.subheadline.bold())
            .multilineTextAlignment(.center)
            .foregroundStyle(tint)
            .fixedSize(horizontal: inline, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minWidth: 88)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(fill, in: Capsule())
            .contentShape(Rectangle())
    }
}

func taskCopy(_ key: String, _ arguments: CVarArg...) -> String {
    let template = Bundle.main.localizedString(forKey: key, value: key, table: "TaskCenter")
    return arguments.isEmpty ? template : String(format: template, locale: Locale.current, arguments: arguments)
}
