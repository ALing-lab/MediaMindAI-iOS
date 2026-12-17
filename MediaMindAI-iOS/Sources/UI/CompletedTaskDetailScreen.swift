import SwiftUI
import UIKit

private struct TaskLogRequest: Identifiable {
    let id = UUID()
    let groupId: String
    let title: String
}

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

/// 任务执行结果详情页（参考图 3/4/5：顶部暖色结果头 + 每部作品海报与「已整理 / 已刮削」状态条 + 整理日志 / 刮削日志底部抽屉 + 重试与一键撤销回滚）。
public struct CompletedTaskDetailScreen: View {
    private let initialRun: TaskRun

    @State private var logRequest: TaskLogRequest?
    @State private var rollingBack = false
    @State private var cancellation = TaskCancellation.shared
    @State private var assetChoice: TaskControl?
    @State private var rollbackHint: String?
    @State private var retryHint: String?
    @State private var rollbackTarget: TaskRun?
    @State private var retryTarget: TaskRun?
    @State private var selectedAttempt: TaskRun?
    @State private var recoveringUpload = false

    public init(run: TaskRun) {
        self.initialRun = run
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
        guard !rollingBack, !recoveringUpload, retryTarget == nil, rollbackTarget == nil, assetChoice == nil else { return }
        selectedAttempt = batch
        logRequest = nil
        retryHint = nil
        rollbackHint = nil
    }

    private func batchTitle(_ batch: TaskRun) -> String {
        let provider = ProviderKind.ofOrNull(batch.provider)?.label ?? batch.provider
        let alias = AccountStore.shared.get(id: batch.accountId)?.label ?? String(batch.accountId.suffix(5))
        return "\(provider) · \(alias) · \(batch.sourceLabel.isEmpty ? batch.planId : batch.sourceLabel)"
    }

    private var batchSelector: some View {
        AppActionMenu {
            ForEach(batches) { batch in
                Button { select(batch) } label: {
                    Text("\(batchTitle(batch)) · \(attemptStatus(batch.status)) · \(batch.id)")
                }
            }
        } label: {
            Label("本轮 \(batches.count) 批 · \(batchTitle(run))", systemImage: "square.stack")
                .font(.footnote).foregroundStyle(MMTheme.accent).lineLimit(2)
        }
        .disabled(rollingBack || recoveringUpload)
    }

    private var attemptSelector: some View {
        AppActionMenu {
            ForEach(attempts) { attempt in
                Button {
                    select(attempt)
                } label: {
                    Text("\(attempt.id) · \(attemptStatus(attempt.status)) · \(attempt.startedAt.formatted(date: .abbreviated, time: .shortened))")
                }
            }
        } label: {
            Label("执行尝试 (\(attempts.count)) · 当前 \(run.id)", systemImage: "clock.arrow.circlepath")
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
        case "stopped": return "已停止"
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

    private var hasRollbackable: Bool {
        OperationJournal.shared.hasRollbackableRows(runId: run.id)
            || walRows.contains(where: { $0.state == "applied" })
    }

    private var matchingPlan: ScrapePlan? {
        run.executionSnapshot
    }

    private var matchedGroups: [PlanGroup] {
        (matchingPlan?.groups ?? []).filter { $0.kind != "unmatched" }
    }

    private var countSummary: String {
        if let snapshot = matchingPlan { return "共 \(snapshot.uniqueMediaCount) 部影片" }
        return "共 \(run.total) 项操作"
    }

    private var isAllSucceeded: Bool {
        run.isSuccessful
    }

    public var body: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground).ignoresSafeArea()

            // 顶部暖金光晕渐变头（成功与未完成统一暖金渐变，适配浅色/深色模式）
            LinearGradient(
                colors: [
                    Color(red: 1.0, green: 0.84, blue: 0.28).opacity(0.42),
                    Color(red: 1.0, green: 0.90, blue: 0.50).opacity(0.14),
                    Color.clear
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 220)
            .ignoresSafeArea(edges: [.top, .horizontal])
            .allowsHitTesting(false)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if batches.count > 1 { batchSelector }
                    if attempts.count > 1 { attemptSelector }
                    // 顶部任务 ID 与文件数
                    HStack(spacing: 6) {
                        Text("任务 ID：\(run.id)，\(countSummary)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let fin = run.finishedAt {
                            let secs = max(0, Int(fin.timeIntervalSince(run.startedAt)))
                            Text("耗时 \(secs)s")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    // 顶部大状态头（对应参考图 3）
                    heroStatusHeader

                    // 每部作品整理与刮削结果卡片
                    if !matchedGroups.isEmpty, let plan = matchingPlan {
                        VStack(spacing: 12) {
                            ForEach(matchedGroups) { grp in
                                workResultCard(group: grp, plan: plan)
                            }
                        }
                    } else {
                        if run.executionSnapshot == nil {
                            Text("旧版记录未保存当次执行快照，仅展示原始计数；无法可靠归属作品的日志不在此展示。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        fallbackSummaryCard
                    }

                    if !pendingUploads.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("上传待核实", systemImage: "exclamationmark.triangle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(MMTheme.accent)
                            ForEach(pendingUploads) { upload in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(upload.after?.name ?? "素材文件").font(.footnote.weight(.medium))
                                    Text(upload.error ?? "尚无核实详情，请在任务中心核实云端状态。")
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

                    // 错误摘要（若有）
                    if !run.errors.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("错误摘要（\(run.errors.count)）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(MMTheme.redErr)
                            ForEach(Array(run.errors.enumerated()), id: \.offset) { _, err in
                                Text("• \(err)")
                                    .font(.caption)
                                    .foregroundStyle(MMTheme.redErr)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(MMTheme.redErr.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }

                    // 提示信息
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

                    // 操作卡片：逐条明细 / 重试失败项 / 一键撤销
                    if matchingPlan != nil || hasRollbackable { actionSectionCard }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .softTopScrollEdge()
        .navigationTitle("MediaMind AI 智能整理")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $logRequest) { request in
            let scope = TaskLogScope(plan: matchingPlan, groupId: request.groupId)
            TaskExecutionLogSheet(
                run: run,
                initialTab: .organize,
                journalRows: journalRows.filter { row in scope.contains(actionId: row.actionId) },
                walRows: walRows.filter { row in scope.contains(actionId: row.actionId) },
                scopeTitle: request.title
            )
            .presentationDetents([.large, .medium])
            .presentationDragIndicator(.visible)
        }
        .alert(retryTarget?.status == "paused" ? "继续剩余操作？" : "重试失败／未完成项？",
               isPresented: Binding(get: { retryTarget != nil }, set: { if !$0 { retryTarget = nil } }),
               presenting: retryTarget) { target in
            Button(ExecutionEngine.shared.isRunning ? "加入重试队列" : "确认重试") {
                retryFailedActions(target)
            }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("仅处理尝试 \(target.id) 中尚未完成的操作，并补齐必要的目录依赖。确认后会生成新的执行记录，旧记录保留。")
        }
        .alert("撤销本次任务？",
               isPresented: Binding(get: { rollbackTarget != nil }, set: { if !$0 { rollbackTarget = nil } }),
               presenting: rollbackTarget) { target in
            Button("确认逆序撤销", role: .destructive) {
                Task { await runRollback(confirmed: target) }
            }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("仅撤销当前尝试（\(target.id)）已执行的操作，其他批次保留。遇到文件变更、冲突或素材校验信息不足时会停止，并保留日志。")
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

    // MARK: - 顶部结果大头

    private var heroStatusHeader: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: isAllSucceeded
                                ? [Color(red: 1.0, green: 0.84, blue: 0.35), MMTheme.accent]
                                : [Color(red: 0.98, green: 0.67, blue: 0.50), Color(red: 0.92, green: 0.45, blue: 0.34)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 56, height: 56)
                if isAllSucceeded {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(.white)
                } else {
                    SadFaceEmblem(size: 32, strokeColor: Color.black.opacity(0.75))
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(heroTitle)
                    .font(.title2.bold())
                    .foregroundStyle(.primary)
                Text(heroSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    private var heroTitle: String {
        let isRetry = attempts.count > 1 || run.retryOfRunId != nil
        if run.status == "running" { return isRetry ? "本次尝试执行中" : "正在执行" }
        if isAllSucceeded { return isRetry ? "本次尝试成功" : "全部成功" }
        if run.hasNoEffectiveOperations { return "无有效操作" }
        return isRetry ? "本次尝试未完成" : "任务未完成"
    }

    private var heroSubtitle: String {
        if run.status == "running" { return "当前尝试已完成 \(run.completed)/\(run.total) 项，可在任务中心暂停或停止。" }
        if run.hasNoEffectiveOperations { return "本条记录没有成功执行的操作，不能作为整理完成的依据。" }
        if isAllSucceeded {
            if attempts.count > 1 || run.retryOfRunId != nil { return "本次尝试成功 \(run.succeeded)/\(run.total) 项；其它尝试请在上方切换查看。" }
            return "智能整理和刮削影视库，帮助你轻松管理媒体库，秒出海报墙"
        }
        if run.status == "stopped" {
            return run.failed > 0
                ? "任务已手动停止（成功 \(run.succeeded) / 失败 \(run.failed) / 共 \(run.total)）"
                : "任务已手动停止，尚有未完成操作（已完成 \(run.succeeded)/\(run.total)）"
        }
        if run.status == "paused" {
            return run.failed > 0
                ? "任务已暂停（成功 \(run.succeeded) / 失败 \(run.failed) / 共 \(run.total)）"
                : "任务已暂停，可返回任务中心继续执行（已完成 \(run.succeeded)/\(run.total)）"
        }
        return "任务执行失败，请检查后重新尝试（成功 \(run.succeeded) / 失败 \(run.failed)）"
    }

    // MARK: - 单部作品整理/刮削结果卡（参考图 3）

    private func workResultCard(group g: PlanGroup, plan: ScrapePlan) -> some View {
        let groupActions = plan.actions.filter { $0.groupId == g.id }
        let groupActionIds = Set(groupActions.map(\.id))
        let fileActions = groupActions.filter { $0.kind == "file" }
        let uniqueFileCount = Set(fileActions.map { $0.fileId ?? $0.id }).count
        let seasons = Set(fileActions.compactMap(\.season))

        let fileRenameActions = groupActions.filter { $0.op == "rename" && $0.kind == "file" && $0.selected }
        let folderRenameActions = groupActions.filter { ($0.op == "rename" || $0.op == "mkdir") && $0.kind == "folder" && $0.selected }
        let organizeActions = groupActions.filter { ($0.op == "rename" || $0.op == "move" || $0.op == "mkdir") && $0.selected }
        let scrapeActions = groupActions.filter { $0.op == "artwork" && $0.selected }

        let groupJournal = journalRows.filter { groupActionIds.contains($0.actionId) }
        let organizeAllDone = (!organizeActions.isEmpty && organizeActions.allSatisfy(\.done))
            || (organizeActions.isEmpty && groupJournal.contains { $0.op != "artwork" && $0.status == .applied })
        let scrapeAllDone = (!scrapeActions.isEmpty && scrapeActions.allSatisfy(\.done))
            || (scrapeActions.isEmpty && groupJournal.contains { $0.op == "artwork" && $0.status == .applied })
        let fileRenameAllDone = !fileRenameActions.isEmpty && fileRenameActions.allSatisfy(\.done)
        let folderRenameAllDone = !folderRenameActions.isEmpty && folderRenameActions.allSatisfy(\.done)
        let hasScrapePlanned = !scrapeActions.isEmpty

        let posterURL: URL? = g.posterPath.flatMap { AppSettings.shared.imageUrl(path: $0, size: "w185") }
        let badgeText: String = switch g.kind {
        case "tv": "剧集"
        case "movie": "电影"
        case "collection": "合集"
        default: "影视"
        }
        let titleSuffix: String = {
            if g.kind == "tv", !seasons.isEmpty {
                return " | 已识别 \(seasons.count) 季"
            }
            if !g.year.isEmpty {
                return " · \(g.year)"
            }
            return ""
        }()

        return HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.16))
                TmdbImageView(url: posterURL, placeholderSystemName: g.kind == "tv" ? "tv" : "film")
            }
            .frame(width: 66, height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(badgeText)
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(MMTheme.purpleBadge, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    Text((g.title.isEmpty ? g.folderName : g.title) + titleSuffix)
                        .font(.subheadline.bold())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                let selectedCount = groupActions.filter(\.selected).count
                Text(selectedCount == 0
                     ? "未纳入本次执行"
                     : (g.kind == "tv"
                        ? "整理 \(uniqueFileCount) 集 | 已完成 \(groupActions.filter(\.done).count)/\(selectedCount) 项"
                        : "整理 \(uniqueFileCount) 个文件 | 已完成 \(groupActions.filter(\.done).count)/\(selectedCount) 项"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if selectedCount == 0 {
                        stageBadge(title: "未执行", ok: false, failed: false)
                    } else if !isAllSucceeded && !hasScrapePlanned && !fileRenameActions.isEmpty && !folderRenameActions.isEmpty {
                        stageBadge(title: "文件重命名", ok: fileRenameAllDone, failed: !fileRenameAllDone)
                        Rectangle()
                            .fill(Color.secondary.opacity(0.28))
                            .frame(height: 1)
                            .frame(maxWidth: 24)
                        stageBadge(title: "文件夹重命名", ok: folderRenameAllDone, failed: !folderRenameAllDone)
                    } else {
                        stageBadge(title: organizeAllDone ? "已整理" : "整理未完成", ok: organizeAllDone, failed: !organizeAllDone && !isAllSucceeded)
                        if hasScrapePlanned || scrapeAllDone {
                            Rectangle()
                                .fill(Color.secondary.opacity(0.28))
                                .frame(height: 1)
                                .frame(maxWidth: 28)
                            stageBadge(title: scrapeAllDone ? "已刮削" : "刮削未完成", ok: scrapeAllDone, failed: !scrapeAllDone && !isAllSucceeded)
                        }
                    }

                    Spacer(minLength: 4)

                    Button("查看日志") {
                        logRequest = TaskLogRequest(groupId: g.id, title: g.title.isEmpty ? g.folderName : g.title)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var fallbackSummaryCard: some View {
        let organizedCount = journalRows.filter { $0.op != "artwork" && $0.status == .applied }.count
        let scrapedCount = journalRows.filter { $0.op == "artwork" && $0.status == .applied }.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(run.sourceLabel.isEmpty ? "任务 \(run.id)" : run.sourceLabel)
                    .font(.subheadline.bold())
                Spacer()
            }
            Text("网盘：\(run.provider) · 成功 \(run.succeeded) / 失败 \(run.failed) / 共 \(run.total)")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                stageBadge(title: organizedCount > 0 ? "已整理 (\(organizedCount))" : "整理记录", ok: organizedCount > 0)
                if scrapedCount > 0 {
                    stageBadge(title: "已刮削 (\(scrapedCount))", ok: true)
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func stageBadge(title: String, ok: Bool, failed: Bool = false) -> some View {
        let tint: Color = ok ? MMTheme.greenOk : (failed ? Color(red: 0.96, green: 0.36, blue: 0.28) : .secondary)
        return HStack(spacing: 4) {
            if ok {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
            } else if failed {
                ZStack {
                    Circle()
                        .fill(tint)
                        .frame(width: 15, height: 15)
                    SadFaceEmblem(size: 10, strokeColor: .white)
                }
            } else {
                Image(systemName: "circle")
                    .font(.caption)
            }
            Text(title)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.14), in: Capsule())
    }

    // MARK: - 底部操作区

    private var actionSectionCard: some View {
        VStack(spacing: 0) {
            if matchingPlan != nil {
                NavigationLink {
                    TaskItemsView(run: run)
                } label: {
                    actionRowLabel(icon: "checklist", title: "查看逐条计划操作明细", tint: .primary)
                }

                .buttonStyle(.plain)
            }

            if !isAllSucceeded, matchingPlan != nil, pendingUploads.isEmpty, !cancellation.hasUndoRequest(for: run.id),
               ExecutionEngine.shared.liveRun(id: run.id) == nil {
                Divider().padding(.leading, 44)
                Button {
                    retryTarget = run
                } label: {
                    actionRowLabel(icon: "arrow.clockwise.circle.fill", title: run.status == "paused" ? "继续剩余操作" : "仅重试失败 / 未完成项", tint: MMTheme.accent)
                }
                .buttonStyle(.plain)
                .disabled(recoveringUpload || ExecutionEngine.shared.isCancellingSession)
            }

            if hasRollbackable {
                if matchingPlan != nil { Divider().padding(.leading, 44) }
                Button {
                    rollbackTarget = run
                } label: {
                    HStack(spacing: 12) {
                        if rollingBack {
                            ProgressView().controlSize(.small).frame(width: 22)
                        } else {
                            Image(systemName: "arrow.uturn.backward.circle.fill")
                                .foregroundStyle(MMTheme.redErr)
                                .frame(width: 22)
                        }
                        Text(rollingBack ? "正在按 WAL 逆序撤销…" : (batches.count > 1 ? "仅撤销当前批次的本次尝试" : "一键撤销本次整理操作"))
                            .font(.subheadline)
                            .foregroundStyle(MMTheme.redErr)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(rollingBack || ExecutionEngine.shared.isRunning || ExecutionEngine.shared.isRollingBack
                    || ExecutionEngine.shared.isCancellingSession || ExecutionEngine.shared.manuallyVerifyingRunIds.contains(run.id))
            }
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func actionRowLabel(icon: String, title: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .frame(width: 22)
            Text(title)
                .font(.subheadline)
                .foregroundStyle(tint)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    // MARK: - 动作逻辑

    private func reconcilePendingUploads() async {
        guard !recoveringUpload, !pendingUploads.isEmpty, let attempt = confirmedAttempt(run),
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

    private func retryFailedActions(_ target: TaskRun) {
        guard let attempt = confirmedAttempt(target) else {
            retryHint = "原尝试已变化或删除，未重试"
            return
        }
        let current = attempt.status == "paused" ? TaskUploadRecovery.settle(attempt) : attempt
        if current.status == "done", attempt.status == "paused" { return }
        guard ExecutionEngine.shared.liveRun(id: current.id) == nil,
              let plan = current.executionSnapshot, plan.accountId == current.accountId,
              let drive = try? TaskUploadRecovery.drive(for: current) else {
            retryHint = "找不到原始计划或有效云盘账号，无法重试"
            return
        }
        let failedIds = plan.actions.filter {
            !$0.done && $0.enabled && $0.blocked == nil && $0.op != "unmatched" && $0.op != "skip"
                && !($0.error ?? "").isEmpty
        }.map(\.id)
        let targetIds: [String]
        if !failedIds.isEmpty, current.status != "paused" {
            targetIds = FailedRetry.retryIds(selected: failedIds, plan: plan)
        } else {
            let pendingSelected = plan.actions.filter {
                !$0.done && $0.enabled && $0.blocked == nil && $0.selected && $0.op != "unmatched" && $0.op != "skip"
            }.map(\.id)
            targetIds = FailedRetry.retryIds(selected: pendingSelected, plan: plan)
        }
        guard !targetIds.isEmpty else {
            retryHint = "所有已勾选操作均已完成，无需重试"
            return
        }
        guard let livePlan = PlanAndTaskStore.shared.plans.first(where: { $0.id == attempt.planId && $0.accountId == attempt.accountId }),
              Set(targetIds).isSubset(of: Set(livePlan.actions.map(\.id))) else {
            retryHint = "原计划已重新识别或变更，请前往「预览」重新确认"
            return
        }
        guard ExecutionEngine.shared.enqueueOrStart(plan: livePlan, drive: drive, actionIds: targetIds, retryOfRunId: attempt.id) else {
            retryHint = ExecutionEngine.shared.lastStartError
            return
        }
        retryHint = "已提交 \(targetIds.count) 项未完成操作"
    }

    private func runRollback(accepting control: TaskControl? = nil, confirmed target: TaskRun? = nil) async {
        guard !rollingBack && !ExecutionEngine.shared.isRollingBack else { return }
        guard let attempt = confirmedAttempt(target ?? run),
              control == nil || (control?.taskId == attempt.id && control?.accountId == attempt.accountId) else {
            rollbackHint = "原尝试已变化或删除，未撤销"
            return
        }
        let taskId = attempt.id
        let accountId = attempt.accountId
        if ExecutionEngine.shared.isRunning || ExecutionEngine.shared.isCancellingSession
            || ExecutionEngine.shared.manuallyVerifyingRunIds.contains(taskId) {
            rollbackHint = "其他任务正在执行，请等待其停止后再撤销本次尝试"
            return
        }
        guard let drive = try? TaskUploadRecovery.drive(for: attempt) else {
            rollbackHint = "找不到可用的云盘账号，无法撤销"
            return
        }
        rollingBack = true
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
                let reason = PlanAndTaskStore.shared.tasks.first(where: { $0.id == taskId })?.message ?? "请核实冲突或待核实日志后继续"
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
    let scopeTitle: String

    @State private var selectedTab: TaskLogTab

    init(run: TaskRun, initialTab: TaskLogTab, journalRows: [JournalRow], walRows: [ReversibleWalRecord], scopeTitle: String) {
        self.run = run
        self.journalRows = journalRows
        self.walRows = walRows
        self.scopeTitle = scopeTitle
        self._selectedTab = State(initialValue: initialTab)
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
            let primaryName = displayed.after?.name ?? displayed.before?.name ?? row.actionId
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
                                .modifier(DiscreteSegmentTitle(selected: isOn))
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

                Text("作品：\(scopeTitle)")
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
    }

    @ViewBuilder private var logPane: some View {
        let shownEntries = self.shownEntries
        if shownEntries.isEmpty {
            ContentUnavailableView(
                selectedTab == .organize ? "暂无整理日志" : "暂无刮削日志",
                systemImage: selectedTab == .organize ? "folder" : "photo.on.rectangle.angled",
                description: Text("这部作品在本轮任务中没有对应的执行日志记录。")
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
                                Text(err)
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

private struct SadFaceEmblem: View {
    let size: CGFloat
    let strokeColor: Color

    var body: some View {
        Canvas { ctx, sz in
            let w = sz.width
            let h = sz.height
            let eyeR = max(1.0, w * 0.085)
            ctx.fill(Path(ellipseIn: CGRect(x: w * 0.30 - eyeR, y: h * 0.36 - eyeR, width: eyeR * 2, height: eyeR * 2)), with: .color(strokeColor))
            ctx.fill(Path(ellipseIn: CGRect(x: w * 0.70 - eyeR, y: h * 0.36 - eyeR, width: eyeR * 2, height: eyeR * 2)), with: .color(strokeColor))
            var mouth = Path()
            mouth.move(to: CGPoint(x: w * 0.30, y: h * 0.72))
            mouth.addQuadCurve(to: CGPoint(x: w * 0.70, y: h * 0.72), control: CGPoint(x: w * 0.50, y: h * 0.52))
            ctx.stroke(mouth, with: .color(strokeColor), style: StrokeStyle(lineWidth: max(1.2, w * 0.08), lineCap: .round))
        }
        .frame(width: size, height: size)
    }
}
