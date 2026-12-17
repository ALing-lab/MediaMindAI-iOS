import SwiftUI

/// 1:1 复刻自 Android `TaskItemsScreen.kt`：任务内逐条操作状态筛选（全部/成功/失败/未执行）、失败项依赖闭包勾选（`FailedRetry`）与选中子集重试。
public struct TaskItemsView: View {
    public let run: TaskRun

    private enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case failed = "失败"
        case done = "成功"
        case pending = "未执行"
        var id: String { rawValue }
    }

    @State private var store = PlanAndTaskStore.shared
    @State private var filter: Filter = .all
    @State private var query = ""
    @State private var selectedFailedIds: Set<String> = []
    @State private var retryHint: String?
    private struct RetryRequest {
        let attempt: TaskRun
        let ids: Set<String>
    }
    @State private var pendingRetry: RetryRequest?

    public init(run: TaskRun) {
        self.run = run
    }

    private var currentAttempt: TaskRun? {
        let scope = RunningSession.Verification(run)
        if let live = ExecutionEngine.shared.liveRun(id: run.id), scope.matches(live) { return live }
        return store.tasks.first(where: { scope.matches($0) })
    }

    private func pendingReceipts(for attempt: TaskRun?) -> Set<String> {
        guard let attempt, attempt.status == "paused", ExecutionEngine.shared.liveRun(id: attempt.id) == nil else { return [] }
        var ids = Set(OperationJournal.shared.uncertainRows().lazy.filter { $0.runId == attempt.id }.map(\.actionId))
        for row in ReversibleWalStore.shared.uncertainRecords() where row.taskId == attempt.id && row.accountId == attempt.accountId {
            ids.insert(row.actionId)
        }
        return ids
    }

    public var body: some View {
        let current = currentAttempt
        let linkedPlan = current?.executionSnapshot ?? run.executionSnapshot
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allActions = linkedPlan?.actions.filter { $0.op != "unmatched" } ?? []
        let pending = pendingReceipts(for: current)
        let failedActions = allActions.filter { !$0.done && $0.error != nil && !pending.contains($0.id) }
        let failedSet = Set(failedActions.map(\.id))
        let filtered = allActions.filter { act in
            let statusOk: Bool
            switch filter {
            case .all: statusOk = true
            case .failed: statusOk = failedSet.contains(act.id)
            case .done: statusOk = act.done && !pending.contains(act.id)
            case .pending: statusOk = !act.done && act.error == nil && !pending.contains(act.id)
            }
            guard statusOk else { return false }
            guard !q.isEmpty else { return true }
            return act.newName.lowercased().contains(q) || act.oldName.lowercased().contains(q)
        }
        let activeSelection = selectedFailedIds.intersection(failedSet)

        VStack(spacing: 0) {
            SettingSegments("状态筛选", selection: $filter, values: Filter.allCases) { $0.rawValue }
            .padding()

            if !failedActions.isEmpty, let plan = linkedPlan {
                HStack(spacing: 12) {
                    Button(activeSelection.count == failedSet.count ? "取消全选" : "全选失败项") {
                        let selectAll = activeSelection.count != failedSet.count
                        selectedFailedIds = FailedRetry.toggle(
                            selected: activeSelection,
                            ids: Array(failedSet),
                            on: selectAll,
                            failed: failedSet,
                            plan: plan
                        )
                    }
                    .font(.caption.bold())
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Text("已选 \(activeSelection.count)/\(failedSet.count) 项失败")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }

            if let retryHint {
                Text(retryHint)
                    .font(.caption)
                    .foregroundStyle(MMTheme.accent)
                    .padding(.horizontal)
                    .padding(.bottom, 6)
            }

            if filtered.isEmpty {
                ContentUnavailableView(linkedPlan == nil ? "旧版记录无执行快照" : "无匹配的操作项", systemImage: "checklist",
                    description: Text(linkedPlan == nil ? "请返回任务详情查看原始执行日志；当前预览计划不会作为历史执行明细。" : "切换筛选条件或关键词查看其他记录。"))
            } else {
                List(filtered) { act in
                    let isFailed = failedSet.contains(act.id)
                    let isChecked = activeSelection.contains(act.id)
                    HStack(alignment: .top, spacing: 10) {
                        if isFailed, let plan = linkedPlan {
                            SelectionButton(selected: isChecked, name: act.newName.isEmpty ? act.oldName : act.newName, square: true) {
                                selectedFailedIds = FailedRetry.toggle(
                                    selected: activeSelection,
                                    ids: [act.id],
                                    on: !isChecked,
                                    failed: failedSet,
                                    plan: plan
                                )
                            }
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                // 操作明细先显示新名，原名独立排在下一行。
                                Text(verbatim: "[\(MMTheme.opLabel(act.op))] \(act.newName.isEmpty ? act.oldName : act.newName)")
                                    .font(.caption.monospaced())
                                    .lineLimit(nil)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 6)
                                if pending.contains(act.id) {
                                    Label("待核实", systemImage: "clock").font(.caption).foregroundStyle(.orange)
                                } else if act.done {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(MMTheme.greenOk)
                                } else if act.error != nil {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(MMTheme.redErr)
                                } else {
                                    Image(systemName: "clock").foregroundStyle(.secondary)
                                }
                            }
                            if !act.oldName.isEmpty && !act.newName.isEmpty && act.oldName != act.newName {
                                Text(verbatim: "原：\(act.oldName)")
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .lineLimit(nil)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let err = act.error {
                                Text(err).font(.caption2).foregroundStyle(MMTheme.redErr)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .bottomFloatingSearch(text: $query, prompt: "搜索文件名")
        .softTopScrollEdge()
        .navigationTitle("任务操作明细")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if selectedFailedIds.isEmpty {
                selectedFailedIds = failedSet
            }
        }
        .alert("重试选中的失败项？",
               isPresented: Binding(get: { pendingRetry != nil }, set: { if !$0 { pendingRetry = nil } }),
               presenting: pendingRetry) { request in
            Button("确认重试") {
                retrySelected(request)
            }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text("将重试选中的 \(request.ids.count) 项失败操作，并补齐必要的目录依赖。确认后会生成新的执行记录，旧记录保留。")
        }
        .toolbar {
            if !failedActions.isEmpty, let current, ExecutionEngine.shared.liveRun(id: current.id) == nil,
               !ExecutionEngine.shared.isAutomaticallyVerifying(runId: current.id) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("重试选中 (\(activeSelection.count))") {
                        pendingRetry = RetryRequest(attempt: current, ids: activeSelection)
                    }
                    .disabled(activeSelection.isEmpty)
                }
            }
        }
    }

    private func retrySelected(_ request: RetryRequest) {
        let scope = RunningSession.Verification(request.attempt)
        guard ExecutionEngine.shared.liveRun(id: scope.id) == nil,
              !ExecutionEngine.shared.isAutomaticallyVerifying(runId: scope.id),
              let current = scope.confirmed(request.attempt, selected: run, in: store.tasks),
              let plan = current.executionSnapshot, plan.id == current.planId, plan.accountId == current.accountId else {
            retryHint = "原尝试已变化或删除，未重试"
            return
        }
        guard pendingReceipts(for: current).isEmpty else {
            retryHint = "请先在任务中心核实云盘回执"
            return
        }
        let selectedIds = request.ids.intersection(plan.actions.filter { !$0.done && $0.error != nil }.map(\.id))
        guard !selectedIds.isEmpty else { return }
        guard let drive = try? TaskUploadRecovery.drive(for: current) else {
            retryHint = "找不到该任务所属云盘账号，无法重试"
            return
        }
        // 按原计划动作顺序固定排序，保证 TaskQueue 去重稳定；不提前抹除 error（由 ExecutionEngine 启动校验通过后再清理）
        let orderedSelected = plan.actions.map(\.id).filter { selectedIds.contains($0) }
        let idsToRun = FailedRetry.retryIds(selected: orderedSelected, plan: plan)
        let idSet = Set(idsToRun)
        guard let retryPlan = store.plans.first(where: { $0.id == plan.id && $0.accountId == plan.accountId }),
              idSet.isSubset(of: Set(retryPlan.actions.map(\.id))) else {
            retryHint = "原计划已变更，请前往「预览」重新确认"
            return
        }
        guard ExecutionEngine.shared.enqueueOrStart(plan: retryPlan, drive: drive, actionIds: idsToRun, retryOfRunId: run.id) else {
            retryHint = ExecutionEngine.shared.lastStartError
            return
        }
        let extraDeps = max(0, idsToRun.count - selectedIds.count)
        retryHint = extraDeps > 0
            ? "已提交重试 \(selectedIds.count) 项（自动连带 \(extraDeps) 项前置目录依赖）"
            : "已将选中的 \(idsToRun.count) 项失败操作提交执行队列"
    }
}
