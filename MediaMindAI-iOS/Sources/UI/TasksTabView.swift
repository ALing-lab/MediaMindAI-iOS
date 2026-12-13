import SwiftUI
import UIKit

/// The enclosing list handles vertical movement. One horizontal pan covers its content and blank space.
private struct TaskContentPan: UIViewRepresentable {
    let motion: PageMotion
    let selectedIndex: Int

    final class Marker: UIView, UIGestureRecognizerDelegate {
        var motion: PageMotion?
        var selectedIndex = 0
        private var origin: CGFloat?
        private var startX: CGFloat = 0
        private let pan = UIPanGestureRecognizer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            pan.delegate = self
            pan.addTarget(self, action: #selector(dragged(_:)))
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let list = view as? UIScrollView {
                    list.addGestureRecognizer(pan)
                    return
                }
                ancestor = view.superview
            }
        }

        func detach() {
            pan.view?.removeGestureRecognizer(pan)
            if origin != nil { motion?.commands.send(.snap(selectedIndex)) }
            origin = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // The marker has the exact bounds of the segmented control, which tracks its own touches.
            guard pan.numberOfTouches == 0, !bounds.contains(touch.location(in: self)) else { return false }
            startX = touch.location(in: pan.view).x
            return true
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === pan else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other === (pan.view as? UIScrollView)?.panGestureRecognizer
        }

        @objc private func dragged(_ pan: UIPanGestureRecognizer) {
            guard let list = pan.view, list.bounds.width > 0, let motion else { return }
            let sign: CGFloat = list.effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 : -1
            let travel = (pan.location(in: list).x - startX) * sign
            if pan.state == .began { origin = motion.indicatorIndex ?? CGFloat(selectedIndex) }
            guard let start = origin else { return }
            let position = min(1, max(0, start + travel / list.bounds.width))
            switch pan.state {
            case .began, .changed:
                motion.commands.send(.scrub(position))
            case .ended:
                origin = nil
                let target = SwipeLanding.page(start: start, travel: travel, width: list.bounds.width,
                                               speed: pan.velocity(in: list).x * sign)
                motion.commands.send(.snap(target))
            case .cancelled, .failed:
                origin = nil
                motion.commands.send(.snap(selectedIndex))
            default:
                break
            }
        }
    }

    func makeUIView(context: Context) -> Marker { Marker(frame: .zero) }

    func updateUIView(_ marker: Marker, context: Context) {
        marker.motion = motion
        marker.selectedIndex = selectedIndex
    }

    static func dismantleUIView(_ marker: Marker, coordinator: ()) { marker.detach() }
}

// 保留初始记录，运行中的任务可能尚未写入历史。
struct TaskDetailRoute: Hashable {
    let run: TaskRun

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.run.id == rhs.run.id }
    func hash(into hasher: inout Hasher) { hasher.combine(run.id) }
}

/// 任务中心页（参考任务中心双标签卡片流：进行中 / 已完成 + 4 步流水线状态 + 队列与实时进度 + WAL 崩溃核实）。
struct TasksTabView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Binding private var selectedTab: TaskFilterTab
    private let open: (MainRoute) -> Void

    init(selectedTab: Binding<TaskFilterTab>, open: @escaping (MainRoute) -> Void) {
        _selectedTab = selectedTab
        self.open = open
    }

    @State private var previewPlan: ScrapePlan? = nil
    @State private var pendingCancelPlan: ScrapePlan? = nil

    private var pendingPlans: [ScrapePlan] { store.pendingPlans }

    enum TaskFilterTab: Int, CaseIterable {
        case active = 0
        case completed = 1
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var taskViewportHeight: CGFloat = 0
    @State private var pickerHeight: CGFloat = 0
    @State private var measuredPages: [TaskFilterTab: CGFloat] = [:]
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
    @State private var reconcilingTaskIds: Set<String> = []
    @State private var pendingReconcileReasons: [String: String] = [:]
    @State private var keepUploadChoice: ReversibleWalRecord?
    @State private var showStopConfirm = false
    @State private var stoppingRun: TaskRun? = nil
    @State private var pendingDeleteRun: TaskRun? = nil
    @State private var cancellation = TaskCancellation.shared
    @State private var backupChoice: TaskControl? = nil
    @State private var applyingBackupChoice = false
    @State private var assetChoice: TaskControl?
    @State private var applyingAssetChoice = false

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

    private var activeRun: TaskRun? {
        guard engine.isRunning, let r = engine.currentRun else { return nil }
        return r
    }

    private var representativeRuns: [TaskRun] {
        var runs = store.tasks
        if let live = activeRun {
            runs.removeAll { $0.id == live.id }
            runs.append(live)
        }
        return TaskRunHistory.representatives(in: runs).filter { run in
            !queue.items.contains { $0.isRetry(of: run, in: runs) }
        }
    }

    private func attemptCount(_ run: TaskRun) -> Int {
        TaskRunHistory.attempts(for: run, in: store.tasks).count
    }

    /// 已暂停且尚未完成的任务记录（显示在「进行中」以便随时继续或取消）。
    private var pausedRuns: [TaskRun] {
        let activeId = activeRun?.id
        return representativeRuns.filter { $0.id != activeId && ($0.status == "paused" || $0.status == "running") }
    }

    private var activeCount: Int {
        pendingPlans.count + (activeRun != nil ? 1 : 0) + pausedRuns.count + queue.items.count
    }

    private var completedRuns: [TaskRun] {
        let activeId = activeRun?.id
        return representativeRuns.filter { $0.id != activeId && ["done", "failed", "stopped", "no_changes"].contains($0.status) }
    }

    private var taskStatusPicker: some View {
        MotionSegments(pages: TaskFilterTab.allCases, selection: $selectedTab, motion: taskMotion, nativeLabel: "任务状态") { tab in
            tab == .completed ? "已完成" : (activeCount > 0 ? "进行中 (\(activeCount))" : "进行中")
        }
        .background {
            TaskContentPan(motion: taskMotion, selectedIndex: selectedTab.rawValue)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var taskPageContent: some View {
        let pendingChecks = JournalReconciler.pendingTasks(journal: journal.uncertainRows(), wal: ReversibleWalStore.shared.uncertainRecords())
        let pageHeight = max(0, taskViewportHeight - pickerHeight)
        let shortPage = measuredPages[selectedTab].map { $0 <= pageHeight + 0.5 } ?? false
        return ScrollView {
            VStack(spacing: 0) {
                taskStatusPicker
                    .background(Color(.systemGroupedBackground))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pickerHeight = $0 }

                // Match the selected page's content height. Blank space belongs to the outer viewport.
                InlineSegmentedPager(pages: TaskFilterTab.allCases, selection: $selectedTab,
                                     initialHeight: 1, motion: taskMotion,
                                     shortPageViewport: 0) { tab in
                    taskPageRows(for: tab, pendingChecks: pendingChecks, emptyHeight: pageHeight)
                        .frame(maxWidth: .infinity, alignment: .top)
                        .transaction(value: selectedTab) {
                            if !AppSettings.shared.hapticsEnabled { $0.animation = nil }
                        }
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
        .scrollIndicators(shortPage || pageHeight == 0 || measuredPages[selectedTab] == nil ? .hidden : .automatic, axes: .vertical)
        .background {
            ZStack(alignment: .top) {
                Color(.systemGroupedBackground).ignoresSafeArea()
                TopAmbientGlow()
            }
        }
    }

    private func emptyTaskHint(for tab: TaskFilterTab) -> some View {
        ContentUnavailableView(
            tab == .active ? "暂无进行中的任务" : "暂无已完成任务",
            systemImage: tab == .active ? "bolt.circle" : "checkmark.circle",
            description: Text(tab == .active
                              ? "在「云盘」扫描完成后，待执行任务会显示在这里。"
                              : "执行完成或已取消的任务记录会归档在这里，可随时查看日志与一键回滚。")
        )
        .textSelection(.disabled)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func taskPageRows(for tab: TaskFilterTab, pendingChecks: [JournalReconciler.PendingTask], emptyHeight: CGFloat) -> some View {
        let hasBanners = !missingBackupControls.isEmpty || !unverifiedAssetControls.isEmpty || !interruptedUndoControls.isEmpty || reconcileHint != nil || !pendingChecks.isEmpty
        let isTabEmpty = (tab == .active && activeCount == 0) || (tab == .completed && completedRuns.isEmpty)
        if isTabEmpty && !hasBanners {
            emptyTaskHint(for: tab)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredPages[tab] = $0 }
                .padding(.top, max(0, (emptyHeight - (measuredPages[tab] ?? emptyHeight)) / 2))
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
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !pendingChecks.isEmpty {
                    reconciliationBanner(pendingChecks)
                }

                if isTabEmpty {
                    emptyTaskHint(for: tab)
                        .padding(.top, 48)
                } else if tab == .active {
                    activeTabContent
                } else {
                    completedTabContent(pendingChecks: pendingChecks)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredPages[tab] = $0 }
        }
    }

    private func reconciliationBanner(_ pending: [JournalReconciler.PendingTask]) -> some View {
        let activeId = activeRun?.id
        let running = pending.first { $0.id == activeId }
        let interrupted = pending.filter { $0.id != activeId }

        return VStack(alignment: .leading, spacing: 10) {
            if let running {
                Label("任务 \(running.id) 有 \(running.actionCount) 项操作正在处理", systemImage: "arrow.clockwise")
                    .font(.footnote.weight(.medium)).foregroundStyle(MMTheme.accent)
                reconciliationButton(taskId: running.id, title: "核实当前任务", busyTitle: "等待本次执行结束…")
            }
            if !interrupted.isEmpty {
                Label("有 \(interrupted.count) 个任务待核实", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium)).foregroundStyle(.orange)
                if activeId == nil, interrupted.count == 1, let task = interrupted.first {
                    reconciliationButton(taskId: task.id, title: "核实任务 \(task.id)", busyTitle: "核实中…")
                } else {
                    AppActionMenu {
                        ForEach(interrupted) { task in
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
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
            .background(MMTheme.accent, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy || engine.isRollingBack)
    }

    var body: some View {
        taskPageContent
            .softTopScrollEdge()
            .fullScreenCover(item: $previewPlan) { plan in
                PreviewTabView(planId: plan.id, onStartExecution: {
                    previewPlan = nil
                    selectedTab = .active
                })
            }
            .onChange(of: pendingPlans.map(\.id)) { old, new in
                if new.contains(where: { !old.contains($0) }) { selectedTab = .active }
            }
            .alert("取消待执行任务？", isPresented: Binding(get: { pendingCancelPlan != nil }, set: { if !$0 { pendingCancelPlan = nil } }), presenting: pendingCancelPlan) { plan in
                Button("取消任务", role: .destructive) {
                    store.cancelPendingPlan(id: plan.id)
                    pendingCancelPlan = nil
                }
                Button("继续保留", role: .cancel) { pendingCancelPlan = nil }
            } message: { _ in Text("仅取消本地待执行计划，不修改云盘文件。") }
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
            .alert("保留云盘上的素材？", isPresented: Binding(get: { keepUploadChoice != nil }, set: { if !$0 { keepUploadChoice = nil } }), presenting: keepUploadChoice) { row in
                Button("保留并继续") {
                    Task { await keepUploadAndContinue(row) }
                }
                Button("取消", role: .cancel) { keepUploadChoice = nil }
            } message: { row in
                Text(TaskUploadRecovery.confirmationMessage(row))
            }
            .alert("停止当前任务？", isPresented: $showStopConfirm) {
                Button("停止并保留已完成项") {
                    let run = stoppingRun
                    if let run {
                        let acctId = !run.accountId.isEmpty ? run.accountId : (AccountStore.shared.activeAccount?.id ?? "")
                        Task {
                            if let ctrl = try? TaskCancellation.shared.request(taskId: run.id, accountId: acctId, undo: false) {
                                _ = await TaskCancellation.shared.applyKeep(control: ctrl)
                            } else {
                                await engine.stopAndWait()
                            }
                            await MainActor.run { reconcileHint = "任务已停止并保留已完成项" }
                        }
                    } else {
                        engine.stop()
                    }
                }
                Button("停止并撤销已完成项", role: .destructive) {
                    let run = stoppingRun
                    if let run {
                        let acct: DriveAccount? = !run.accountId.isEmpty
                            ? AccountStore.shared.get(id: run.accountId)
                            : AccountStore.shared.activeAccount
                        if let acct, let drive = try? AccountStore.shared.buildDrive(for: acct) {
                            Task {
                                do {
                                    let ctrl = try TaskCancellation.shared.request(taskId: run.id, accountId: acct.id, undo: true)
                                    let done = await TaskCancellation.shared.apply(control: ctrl, drive: drive)
                                    await MainActor.run {
                                        if done.state == "completed" {
                                            reconcileHint = "任务已停止并撤销已完成操作"
                                        } else if done.state == "needs_asset_choice" {
                                            reconcileHint = "撤销暂停：旧素材缺少摘要，请确认是否转存保留"
                                        } else if done.state == "needs_backup_choice" {
                                            reconcileHint = "撤销暂停：缺失备份 \(done.missingBackupIds.count) 项，请在任务中心选择处理方式"
                                        } else {
                                            reconcileHint = "撤销遇到冲突或待核实日志，请先点击「核实云端真实状态」"
                                        }
                                    }
                                } catch {
                                    await engine.stopAndWait()
                                    await MainActor.run { reconcileHint = "停止撤销失败：\(error.localizedDescription)" }
                                }
                            }
                        } else {
                            engine.stop()
                            reconcileHint = "原任务所属云盘账号已删除或不可用，无法撤销已完成操作"
                        }
                    } else {
                        engine.stop()
                    }
                }
                Button("继续执行", role: .cancel) {}
            } message: {
                Text("选择停止方式：保留已完成项，或尝试把本轮已执行的云端操作逐条回滚。")
            }
            .alert(
                "删除本次尝试记录？",
                isPresented: Binding(get: { pendingDeleteRun != nil }, set: { if !$0 { pendingDeleteRun = nil } }),
                presenting: pendingDeleteRun
            ) { target in
                Button("删除本次记录", role: .destructive) {
                    let isActive = engine.currentRun?.id == target.id && (engine.isRunning || engine.isPaused)
                    store.deleteTask(id: target.id, allowPaused: !isActive)
                    pendingDeleteRun = nil
                }
                Button("取消", role: .cancel) { pendingDeleteRun = nil }
            } message: { _ in
                Text("仅删除本次尝试的本地记录；其它尝试仍保留，较早的一次可能重新显示在任务中心。不影响网盘文件。若需要撤销本次操作，请保留此记录。")
            }
    }

    private func continueUndoWithSubstitutions(_ control: TaskControl) {
        guard !applyingBackupChoice else { return }
        guard !engine.isRollingBack && (!engine.isRunning || engine.currentRun?.id == control.taskId) else {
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
                guard !engine.isRollingBack && (!engine.isRunning || engine.currentRun?.id == control.taskId) else {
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
        guard !applyingAssetChoice && !engine.isRollingBack else { return }
        guard !engine.isRunning || engine.currentRun?.id == control.taskId else {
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
                guard !engine.isRollingBack && (!engine.isRunning || engine.currentRun?.id == control.taskId) else {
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
    private var activeTabContent: some View {
        ForEach(pendingPlans) { plan in pendingPlanCard(plan) }
        if let run = activeRun {
            runningTaskCard(run)
        }

        ForEach(pausedRuns) { run in
            pausedTaskCard(run)
        }

        ForEach(queue.items) { item in
            queuedTaskCard(item)
        }
    }

    // MARK: - 已完成标签页

    @ViewBuilder
    private func completedTabContent(pendingChecks: [JournalReconciler.PendingTask]) -> some View {
        let counts = Dictionary(uniqueKeysWithValues: pendingChecks.map { ($0.id, $0.actionCount) })
        ForEach(completedRuns) { run in
            completedTaskCard(run, pendingCount: counts[run.id] ?? 0)
        }
    }

    private func openTask(_ run: TaskRun) {
        open(.task(TaskDetailRoute(run: run)))
    }

    private func openPreview(_ plan: ScrapePlan) {
        if sizeClass == .regular {
            // 宽屏预览仍需占满分栏，手机直接从任务中心推入。
            previewPlan = plan
        } else {
            open(.preview(plan.id))
        }
    }

    private func pendingPlanCard(_ plan: ScrapePlan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            cardHeaderRow(taskId: plan.id,
                subtitle: "\(providerDisplay(plan.provider)) · \(plan.roots.map(\.name).joined(separator: "、"))",
                badgeText: "", badgeColor: MMTheme.accent)
                .contentShape(Rectangle()).onTapGesture {
                    openPreview(plan)
                }
            pipelineStepRow(steps: [("识别", .done), ("待执行", .active), ("整理", .pending), ("刮削", .pending)])
                .contentShape(Rectangle()).onTapGesture {
                    openPreview(plan)
                }
            if let update = plan.flags.last(where: { $0.hasPrefix("扫描更新：") }) {
                Text(update).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    .contentShape(Rectangle()).onTapGesture {
                        openPreview(plan)
                    }
            }
            HStack {
                Button("取消任务") { pendingCancelPlan = plan }
                    .font(.subheadline.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 5)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                Spacer()
                Button {
                    guard let account = AccountStore.shared.get(id: plan.accountId),
                          let drive = try? AccountStore.shared.buildDrive(for: account) else {
                        reconcileHint = "找不到任务所属云盘账号，请检查账号配置"
                        return
                    }
                    if !engine.enqueueOrStart(plan: plan, drive: drive) {
                        reconcileHint = engine.lastStartError
                    }
                } label: {
                    Text(engine.isRunning ? "加入队列" : "立即执行").font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 5)
                        .foregroundStyle(.white).background(MMTheme.accent, in: Capsule())
                }
            }
            .buttonStyle(.plain).foregroundStyle(MMTheme.accent)
            cardFooterRow(fileCount: uniqueVideoCount(in: plan, pendingOnly: true) ?? 0, folderCount: plan.groups.count, extraCount: nil, date: plan.createdAt)
                .contentShape(Rectangle()).onTapGesture {
                    openPreview(plan)
                }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(.secondarySystemGroupedBackground))
                .contentShape(RoundedRectangle(cornerRadius: 16))
                .onTapGesture {
                    openPreview(plan)
                }
                .accessibilityLabel("预览扫描计划 \(plan.id)")
                .accessibilityAddTraits(.isButton)
        }
    }

    // MARK: - 1. 正在执行卡片

    private func uniqueVideoCount(in plan: ScrapePlan?, pendingOnly: Bool = false) -> Int? {
        guard let plan else { return nil }
        let keys = Set(plan.actions.filter { $0.kind == "file" && (!pendingOnly || (!$0.done && !(plan.submittedActionIds ?? []).contains($0.id))) }.map { $0.fileId ?? $0.id })
        return keys.isEmpty ? nil : keys.count
    }

    private func runningTaskCard(_ run: TaskRun) -> some View {
        let linkedPlan = store.plans.first(where: { $0.id == run.planId })
        let fileCount = uniqueVideoCount(in: run.executionSnapshot) ?? 0
        let folderCount = run.executionSnapshot?.groups.count ?? 0
        let hasScrape = run.executionSnapshot?.actions.contains(where: { $0.op == "artwork" && $0.selected }) ?? false

        return VStack(alignment: .leading, spacing: 10) {
            cardHeaderRow(
                taskId: run.id,
                subtitle: "\(providerDisplay(run.provider)) · \(run.sourceLabel.isEmpty ? run.planId : run.sourceLabel)",
                badgeText: "",
                badgeColor: .blue
            )

            pipelineStepRow(steps: [
                ("识别", .done),
                ("整理", engine.isPaused ? .pending : (engine.currentPhase == ExecPhases.artwork ? .done : .active)),
                ("刮削", hasScrape ? (engine.isPaused ? .pending : (engine.currentPhase == ExecPhases.artwork ? .active : ((engine.currentPhase ?? 0) > ExecPhases.artwork ? .done : .pending))) : .none)
            ])

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(run.message.isEmpty ? (engine.isPaused ? "任务已暂停" : "正在执行云端操作…") : run.message)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    Text("\(run.completed)/\(run.total)")
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(run.completed)))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: run.completed)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(MMTheme.accent)
                }
                ProgressView(value: Double(run.completed), total: Double(max(1, run.total)))
                    .tint(MMTheme.accent)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: run.completed)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(MMTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack {
                Button {
                    stoppingRun = run
                    showStopConfirm = true
                } label: {
                    Text("取消任务")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(MMTheme.accent)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    engine.isPaused.toggle()
                } label: {
                    Text(engine.isPaused ? "继续任务" : "暂停任务")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(MMTheme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            cardFooterRow(fileCount: fileCount, folderCount: folderCount, extraCount: nil, date: run.startedAt)
            Button { openTask(run) } label: {
                Text("查看执行详情（\(max(1, attemptCount(run))) 次尝试）")
                    .font(.caption).foregroundStyle(MMTheme.accent)
            }

        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
        guard reconcilingTaskIds.insert(row.taskId).inserted else { return }
        defer { reconcilingTaskIds.remove(row.taskId) }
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

    private func pausedTaskCard(_ run: TaskRun) -> some View {
        let linkedPlan = store.plans.first(where: { $0.id == run.planId })
        let fileCount = uniqueVideoCount(in: run.executionSnapshot) ?? 0
        let folderCount = run.executionSnapshot?.groups.count ?? 0
        let hasScrape = run.executionSnapshot?.actions.contains(where: { $0.op == "artwork" && $0.selected }) ?? false
        let needsReconcile = TaskUploadRecovery.needsReconciliation(run.id)
        let upload = TaskUploadRecovery.candidate(run)

        return VStack(alignment: .leading, spacing: 10) {
            Button { openTask(run) } label: {
                VStack(alignment: .leading, spacing: 10) {
                    cardHeaderRow(
                        taskId: run.id,
                        subtitle: "\(providerDisplay(run.provider)) · \(run.sourceLabel.isEmpty ? run.planId : run.sourceLabel)",
                        badgeText: "已暂停",
                        badgeColor: .orange
                    )

                    pipelineStepRow(steps: [
                        ("识别", .done),
                        ("整理", .pending),
                        ("刮削", hasScrape ? .pending : .none)
                    ])

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("任务已暂停 · 已完成 \(run.completed)/\(run.total)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("查看详情 ›")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(MMTheme.accent)
                        }
                        ProgressView(value: Double(run.completed), total: Double(max(1, run.total)))
                            .tint(.orange)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .contentShape(Rectangle())
            }

            .buttonStyle(.plain)

            if needsReconcile, let reason = pendingReconcileReasons[run.id] ?? run.errors.last {
                Text(reason).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button {
                    var stopped = run
                    stopped.status = "stopped"
                    stopped.message = "已取消"
                    stopped.finishedAt = Date()
                    store.saveTask(stopped)
                } label: {
                    Text("取消任务")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(MMTheme.accent)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(reconcilingTaskIds.contains(run.id))

                Spacer()

                Button {
                    if let upload {
                        keepUploadChoice = upload
                        return
                    }
                    guard let pausedPlan = linkedPlan,
                          let acct = AccountStore.shared.get(id: run.accountId),
                          let drive = try? AccountStore.shared.buildDrive(for: acct) else {
                        reconcileHint = "找不到原计划或云盘账号，无法继续任务"
                        return
                    }
                    if needsReconcile {
                        Task {
                            await runReconcile(taskId: run.id)
                            guard !TaskUploadRecovery.needsReconciliation(run.id),
                                  let current = store.tasks.first(where: { $0.id == run.id && $0.status == "paused" }) else { return }
                            continuePaused(current, plan: pausedPlan, drive: drive)
                        }
                    } else {
                        continuePaused(run, plan: pausedPlan, drive: drive)
                    }
                } label: {
                    Text(upload != nil ? "保留并继续" : (needsReconcile ? "核实后继续" : "继续任务"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(MMTheme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(reconcilingTaskIds.contains(run.id) || (upload != nil && (engine.isRunning || engine.isRollingBack)))
            }

            cardFooterRow(fileCount: fileCount, folderCount: folderCount, extraCount: nil, date: run.startedAt)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 2. 排队等待卡片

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

    private func queuedTaskCard(_ item: QueuedTaskItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            cardHeaderRow(
                taskId: item.planId,
                subtitle: "\(providerDisplay(item.provider)) · \(item.sourceLabel.isEmpty ? item.planId : item.sourceLabel)",
                badgeText: "排队中",
                badgeColor: .orange
            )

            pipelineStepRow(steps: [
                ("识别", .done),
                ("整理", .pending),
                ("刮削", .pending)
            ])

            HStack {
                Label(item.retryOfRunId != nil ? "重试尝试排队中（\(item.actionCount) 项操作）" : "排队等待当前任务完成后自动开始（\(item.actionCount) 项操作）", systemImage: "clock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if !engine.isRunning && !engine.isRollingBack {
                    Button("开始任务") {
                        startQueuedTask(item)
                    }
                        .font(.caption.weight(.medium)).foregroundStyle(MMTheme.accent)
                }
                Button("移出队列") {
                    queue.remove(id: item.id)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(MMTheme.redErr)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            if !engine.isRunning, let reason = engine.lastStartError {
                Text(reason).font(.caption).foregroundStyle(MMTheme.redErr)
            }
            if let previous = TaskRunHistory.representatives(in: store.tasks).first(where: { item.isRetry(of: $0, in: store.tasks) }) {
                Button { openTask(previous) } label: {
                    Text("查看历史尝试").font(.caption).foregroundStyle(MMTheme.accent)
                }

            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 4. 已完成 / 已取消历史卡片（对应参考图 2）

    private func completedTaskCard(_ run: TaskRun, pendingCount: Int) -> some View {
        let linkedPlan = run.executionSnapshot
        let rows = journal.rows(forRunId: run.id)
        let walRows = ReversibleWalStore.shared.rows(taskId: run.id)
        let fileCount = uniqueVideoCount(in: linkedPlan) ?? Set(rows.filter { $0.kind == "file" }.map { $0.fileId ?? $0.actionId }).count
        let folderCount = linkedPlan?.groups.count ?? rows.filter { $0.kind == "folder" }.count
        let artworkCount = rows.filter { $0.op == "artwork" }.count
        let isStopped = run.status == "stopped"
        let isDone = run.isSuccessful
        let hasScrape = artworkCount > 0 || (linkedPlan?.actions.contains { $0.op == "artwork" && $0.done } ?? false)
        let hasRollback = journal.hasRollbackableRows(runId: run.id) || walRows.contains(where: { $0.state == "applied" })

        let hasUncertain = rows.contains(where: { $0.status == .prepared || $0.status == .uncertain || $0.status == .undoPrepared })
            || walRows.contains(where: { $0.state == "uncertain" || $0.state == "prepared" || $0.state == "undo_prepared" })

        let steps: [(String, StepState)] = isStopped
            ? [("识别", .cancelled), ("整理", .cancelled), ("刮削", .cancelled)]
            : [
                ("识别", .done),
                ("整理", isDone ? .done : (run.failed > 0 ? .failed : .pending)),
                ("刮削", hasScrape ? .done : .none)
            ]

        return TaskHistoryCardLink(allowsMenu: !hasUncertain, openDetail: { openTask(run) }) {
            VStack(alignment: .leading, spacing: 10) {
                cardHeaderRow(
                    taskId: run.id,
                    subtitle: "\(providerDisplay(run.provider)) · \(run.sourceLabel.isEmpty ? run.planId : run.sourceLabel)",
                    badgeText: "",
                    badgeColor: .blue
                )

                if pendingCount == 0 { pipelineStepRow(steps: steps) }

                HStack(spacing: 6) {
                    if pendingCount > 0 {
                        let outcome = isStopped ? "已取消" : (run.failed > 0 || run.status == "failed" ? "执行有失败项" : "执行已结束")
                        Label("\(outcome) · \(pendingCount) 项待核实", systemImage: "clock")
                            .font(.caption.weight(.medium)).foregroundStyle(.orange)
                    } else if isDone && run.failed == 0 {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(MMTheme.greenOk)
                            .font(.subheadline)
                        Text(attemptCount(run) > 1 || run.retryOfRunId != nil ? "最近尝试已完成" : "任务执行完成")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(MMTheme.greenOk)
                    } else if run.hasNoEffectiveOperations {
                        Image(systemName: "minus.circle").foregroundStyle(.secondary)
                        Text("无有效操作").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    } else if isStopped {
                        Image(systemName: "minus.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.subheadline)
                        Text("已取消")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    } else if run.status == "paused" {
                        Image(systemName: "pause.circle.fill")
                            .foregroundStyle(.orange)
                            .font(.subheadline)
                        Text("已暂停 · 成功 \(run.succeeded)/\(run.total)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                    } else {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(MMTheme.redErr)
                            .font(.subheadline)
                        Text("部分失败 · 成功 \(run.succeeded) / 失败 \(run.failed)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(MMTheme.redErr)
                    }

                    Spacer()

                    if hasRollback {
                        Text("可回滚")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(MMTheme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(MMTheme.accent.opacity(0.12), in: Capsule())
                    }
                }

                if attemptCount(run) > 1 {
                    Text("共 \(attemptCount(run)) 次尝试 · 当前显示最近一次，点开可查看全部记录")
                        .font(.caption2).foregroundStyle(.secondary)
                }

                cardFooterRow(
                    fileCount: fileCount,
                    folderCount: folderCount,
                    extraCount: artworkCount > 0 ? artworkCount : nil,
                    date: run.finishedAt ?? run.startedAt
                )
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        } actions: {
            if run.status == "paused",
               let pausedPlan = linkedPlan,
               let acct = AccountStore.shared.get(id: run.accountId),
               let drive = try? AccountStore.shared.buildDrive(for: acct) {
                Button {
                    continuePaused(run, plan: pausedPlan, drive: drive)
                } label: {
                    Label("继续任务", systemImage: "play.fill")
                }
            }
            Button(role: .destructive) {
                pendingDeleteRun = run
            } label: {
                Label("删除本次尝试记录", systemImage: "trash")
            }
        }
    }

    // MARK: - 共享卡片子组件

    private enum StepState {
        case done, active, pending, cancelled, failed, none
    }

    private func cardHeaderRow(taskId: String, subtitle: String, badgeText: String, badgeColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(taskId)
                    .font(.subheadline.monospaced().bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)


                Spacer()

                if !badgeText.isEmpty {
                    Text(badgeText)
                        .font(.caption2.weight(.medium)).foregroundStyle(badgeColor)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(badgeColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func pipelineStepRow(steps: [(String, StepState)]) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { _, pair in
                if pair.1 != .none {
                    stepChip(title: pair.0, state: pair.1)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func stepChip(title: String, state: StepState) -> some View {
        let (icon, fg, bg): (String, Color, Color) = switch state {
        case .done:
            ("checkmark", MMTheme.greenOk, MMTheme.greenOk.opacity(0.14))
        case .active:
            ("arrow.triangle.2.circlepath", MMTheme.accent, MMTheme.accent.opacity(0.14))
        case .pending:
            ("circle", .secondary, Color.secondary.opacity(0.12))
        case .cancelled:
            ("minus.circle", .secondary, Color.secondary.opacity(0.12))
        case .failed:
            ("xmark.circle", MMTheme.redErr, MMTheme.redErr.opacity(0.14))
        case .none:
            ("circle", .secondary, Color.clear)
        }
        return HStack(spacing: 3) {
            TaskStepIcon(name: icon, rotating: state == .active)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func cardFooterRow(fileCount: Int, folderCount: Int, extraCount: Int?, date: Date) -> some View {
        HStack(spacing: 12) {
            Label("\(fileCount)", systemImage: "film")
            if folderCount > 0 {
                Label("\(folderCount)", systemImage: "folder")
            }
            if let extraCount, extraCount > 0 {
                Label("\(extraCount)", systemImage: "photo")
            }
            Spacer()
            Text(Self.shortDateFormatter.string(from: date))
                .monospacedDigit()
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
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
        guard reconcilingTaskIds.insert(taskId).inserted else { return }
        defer { reconcilingTaskIds.remove(taskId) }

        await engine.waitForAttemptToFinish(taskId)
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

        do {
            let drive: any CloudDrive
            if let run, !run.accountId.isEmpty {
                drive = try TaskUploadRecovery.drive(for: run)
            } else {
                drive = try AccountStore.shared.buildDrive(for: account)
            }
            let approval = run.flatMap { TaskUploadRecovery.matchingArtwork($0, drive: drive) }
            let report = await JournalReconciler.reconcileTask(taskId: taskId, drive: drive, matchingArtwork: approval)
            if let pending = report.entries.first(where: { $0.outcome == "uncertain" }) {
                let name = transactions.first(where: { $0.actionId == pending.actionId })?.after?.name
                    ?? display.first(where: { $0.actionId == pending.actionId })?.newName
                pendingReconcileReasons[taskId] = [name, pending.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            } else {
                pendingReconcileReasons.removeValue(forKey: taskId)
                if let current = store.tasks.first(where: { $0.id == taskId && $0.status == "paused" }) {
                    _ = TaskUploadRecovery.settle(current)
                }
            }
            let retained = report.confirmedRetained > 0 ? " / 保留现有 \(report.confirmedRetained)" : ""
            reconciliationNotice = ("\(title) · 已生效 \(report.confirmedApplied) / 未生效 \(report.confirmedNotApplied) / 已回滚 \(report.confirmedReverted)\(retained) / 待定 \(report.stillUncertain)", report.stillUncertain == 0 ? "checkmark.circle" : "clock")
        } catch {
            pendingReconcileReasons[taskId] = error.localizedDescription
            reconciliationNotice = ("\(title) · \(error.localizedDescription)", "exclamationmark.circle")
        }
    }

}

/// 兼容 iOS 17，动画生命周期随图标出现/消失，不创建计时器。
private struct TaskStepIcon: View {
    let name: String
    let rotating: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false
    var body: some View {
        Image(systemName: name)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .animation(spinning ? .linear(duration: 1.2).repeatForever(autoreverses: false) : .default, value: spinning)
            .onAppear { spinning = rotating && !reduceMotion }
            .onChange(of: rotating) { _, value in spinning = value && !reduceMotion }
            .onChange(of: reduceMotion) { _, value in spinning = rotating && !value }
            .onDisappear { spinning = false }
    }
}

private struct TaskHistoryCardLink<Card: View, Actions: View>: View {
    let allowsMenu: Bool
    let openDetail: () -> Void
    @ViewBuilder let card: () -> Card
    @ViewBuilder let actions: () -> Actions
    @State private var menuOpen = false

    var body: some View {
        if allowsMenu && !AppSettings.shared.hapticsEnabled {
            card()
                .gesture(LongPressGesture().exclusively(before: TapGesture()).onEnded { result in
                    switch result {
                    case .first: menuOpen = true
                    case .second: openDetail()
                    }
                })
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { openDetail() }
                .accessibilityAction(named: Text("更多操作")) { menuOpen = true }
                .modifier(QuietMenuPresentation(open: $menuOpen, presentsBelow: true, actions: actions))
        } else {
            let link = Button(action: openDetail) { card() }
                .buttonStyle(.plain)
            if allowsMenu {
                link.contextMenu(menuItems: actions)
            } else {
                link
            }
        }
    }
}
