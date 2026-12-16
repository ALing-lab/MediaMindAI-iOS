import SwiftUI
import UIKit

enum SettingsRoute: Hashable {
    case tmdb, ai, diagnostics, ruleLibrary, organize, scrape, episode, history, retention, storage, library, logs, crashes, about
}

private struct SwitchTitleBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// Keep the interactive toggle and its title layout, but draw the title outside its pressed appearance.
private struct SettingsSwitchRow<Style: ToggleStyle>: View {
    let title: LocalizedStringKey
    @Binding var isOn: Bool
    let style: Style

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(title)
                .foregroundStyle(.clear)
                .anchorPreference(key: SwitchTitleBounds.self, value: .bounds) { $0 }
        }
        .toggleStyle(style)
        .accessibilityLabel(Text(title))
        .overlayPreferenceValue(SwitchTitleBounds.self) { anchor in
            if let anchor {
                GeometryReader { geometry in
                    let bounds = geometry[anchor]
                    Text(title)
                        .frame(width: bounds.width, height: bounds.height, alignment: .leading)
                        .position(x: bounds.midX, y: bounds.midY)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct SettingsNavigationRow: View {
    let title: String
    let value: String?
    let open: () -> Void

    var body: some View {
        Button {
            AppHaptics.navigationRowOpened()
            open()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .foregroundStyle(.primary)
                    .allowsHitTesting(false)
                Spacer(minLength: 4)
                if let value {
                    Text(value)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .allowsHitTesting(false)
                }
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(value ?? ""))
    }
}

/// 设置总页及全部子页面（1:1 对标 Android SettingsScreens + DefaultPolicyScreen + NfoFields + RetentionZone + AiDiagnostics + AiSettingsScreen + TmdbNetScreen + AccountDetailScreen）。
struct SettingsTabView: View {
    private let open: (SettingsRoute) -> Void
    @ScaledMetric(relativeTo: .subheadline) private var themeControlHeight: CGFloat = 32
    @State private var settings = AppSettings.shared
    @State private var retention = RetentionZoneStore.shared
    @State private var engineRetainedCount = 0
    @State private var revision = 0

    init(open: @escaping (SettingsRoute) -> Void) {
        self.open = open
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground).ignoresSafeArea()
            TopAmbientGlow()
            settingsList.softTopScrollEdge()
        }
    }

    @ViewBuilder
    static func destination(_ route: SettingsRoute, openRuleLibrary: @escaping () -> Void) -> some View {
        switch route {
        case .tmdb: TmdbSettingsView()
        case .ai: AiSettingsView()
        case .diagnostics: AiDiagnosticsAndRulesView(openRuleLibrary: openRuleLibrary)
        case .ruleLibrary: DistilledRulesLibraryView()
        case .organize: DefaultPolicyScreen(initialCategory: .organize)
        case .scrape: DefaultPolicyScreen(initialCategory: .scrape)
        case .episode: DefaultPolicyScreen(initialCategory: .episode)
        case .history: HistoryManageView()
        case .retention: RetentionZoneView()
        case .storage: StorageCacheView()
        case .library: FilmLibraryView()
        case .logs: DiagnosticLogView()
        case .crashes: CrashReportView()
        case .about: AboutView()
        }
    }

    private func settingsRow(_ route: SettingsRoute, _ title: String, value: String? = nil) -> some View {
        SettingsNavigationRow(title: title, value: value) { open(route) }
    }

    private var reduceMotionPreference: Binding<Bool> {
        Binding(get: { settings.reduceMotionEnabled }, set: { reduced in
            guard reduced != settings.reduceMotionEnabled else { return }
            withoutViewAnimation { settings.reduceMotionEnabled = reduced }
            if !reduced { AppHaptics.selectionChanged() }
        })
    }

    private var settingsList: some View {
        List {
            Section("外观与交互") {
                SettingSegments("外观主题", selection: $settings.themeMode, values: AppThemeMode.allCases,
                                preselectOnMount: true) { $0.label }
                    // 只在更换轨道实现时丢弃旧滑块，不打断同一模式下的轻点、拖动和回弹。
                    .id(settings.reduceMotionEnabled)
                    .frame(height: max(32, themeControlHeight))
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                SettingsSwitchRow(title: "减弱动态效果", isOn: reduceMotionPreference, style: QuietSwitchStyle())
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            }

            Section("识别与网络") {
                settingsRow(.tmdb, "TMDB 网络与密钥", value: SettingsSummary.shared.hasTmdbKey ? "已配置" : "未配置")
                settingsRow(.ai, "AI 智能识别", value: settings.aiEnabled ? AiProviderPreset.of(settings.aiProviderId).label : "关闭")
                settingsRow(.diagnostics, "AI 蒸馏规则与识别诊断")
            }

            Section("扫描与全局策略") {
                HStack {
                    SettingsSwitchRow(title: "自动防风控限速（AIMD）", isOn: $settings.scanAutomatic, style: AppSwitchStyle())
                        .frame(minHeight: 32)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .listRowInsets(EdgeInsets())
                settingsRow(.organize, "整理与命名策略", value: settings.policies(for: AccountStore.shared.activeAccount?.id ?? "").organizeSummaryLabel)
                settingsRow(.scrape, "刮削与素材策略", value: settings.policies.fullScrape ? "完整刮削" : "只补缺失")
                settingsRow(.episode, "剧集与归并策略", value: settings.policies.mergeSeries ? "自动归并" : "不归并")
            }

            Section("安全与数据") {
                settingsRow(.history, "历史记忆", value: settings.rememberHistory ? "已开启" : "已关闭")
                settingsRow(.retention, "保留区（暂存待处理文件）", value: "\(retention.items.count + engineRetainedCount) 项")
                settingsRow(.storage, "存储与缓存", value: SettingsSummary.shared.usage.map { AppDirs.formatSize($0.total) } ?? "统计中…")
                settingsRow(.library, "影视库总览")
                settingsRow(.logs, "诊断日志（已脱敏）")
                settingsRow(.crashes, "崩溃日志")
                PlanCleanupButton(includingCaches: true) { revision += 1 }
            }

            Section {
                settingsRow(.about, "关于")
            }
        }
        .scrollContentBackground(.hidden)
        .measureStorage(revision: revision)
        .onAppear { engineRetainedCount = RetentionZoneEngine.shared.retainedRecords().count }
    }
}

private struct RetentionZoneView: View {
    @State private var store = RetentionZoneStore.shared
    @State private var accounts = AccountStore.shared
    @State private var statusHint: String?
    @State private var busyId: String?
    @State private var missingBackupItem: RetentionItem?
    @State private var engineRecords: [RetentionZoneEngine.Record] = []
    @State private var cleanupSummary: String?

    private enum AccountScope: Hashable {
        case account(String)
        case unknown(String)

        init(accountId: String, provider: String) {
            self = accountId.isEmpty ? .unknown(provider) : .account(accountId)
        }
    }

    private struct AccountGroup: Identifiable {
        let id: AccountScope
        let title: String
        let account: DriveAccount?
        let automatic: [RetentionZoneEngine.Record]
        let manual: [RetentionItem]
    }

    private var accountGroups: [AccountGroup] {
        let automatic = Dictionary(grouping: engineRecords) {
            AccountScope(accountId: $0.accountId, provider: $0.provider)
        }
        let manual = Dictionary(grouping: store.items) {
            AccountScope(accountId: $0.accountId, provider: $0.provider)
        }
        return Set(automatic.keys).union(manual.keys).map { scope in
            let automaticItems = automatic[scope] ?? []
            let manualItems = manual[scope] ?? []
            let provider = automaticItems.first?.provider ?? manualItems.first?.provider ?? ""
            let label = providerName(provider)
            let title: String
            let account: DriveAccount?
            switch scope {
            case .account(let id):
                account = resolveAccount(for: id)
                if let account {
                    let type = providerName(account.provider.rawValue)
                    title = account.label == type || account.label.hasPrefix(type + " · ")
                        ? account.label : "\(type) · \(account.label)"
                } else {
                    title = "已移除账号（\(label)）· \(id.suffix(4))"
                }
            case .unknown:
                account = nil
                title = "归属不明（\(label)）"
            }
            return AccountGroup(id: scope, title: title, account: account, automatic: automaticItems, manual: manualItems)
        }.sorted { first, second in
            if (first.account != nil) != (second.account != nil) { return first.account != nil }
            let order = first.title.localizedStandardCompare(second.title)
            if order != .orderedSame { return order == .orderedAscending }
            return (first.account?.id ?? "") < (second.account?.id ?? "")
        }
    }

    var body: some View {
        let groups = accountGroups
        List {
            if let statusHint {
                Section {
                    Text(statusHint).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let regErr = RetentionZoneEngine.shared.registryError() {
                Section {
                    Label(regErr, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            if let cleanupSummary {
                Section {
                    Text(cleanupSummary).font(.caption).foregroundStyle(.secondary)
                }
            }
            if groups.isEmpty {
                ContentUnavailableView("保留区为空", systemImage: "tray",
                                       description: Text("自动归集的重复文件和在预览页手动暂存的文件会显示在这里。"))
            }
            ForEach(groups) { group in
                Section {
                    ForEach(group.automatic) { record in
                        automaticRow(record, accountAvailable: group.account != nil)
                    }
                    ForEach(group.manual) { item in
                        manualRow(item, accountAvailable: group.account != nil)
                            .removalSwipe("移除记录", enabled: busyId == nil) { store.remove(id: item.id) }
                    }
                } header: {
                    Text(group.title)
                } footer: {
                    if group.account == nil {
                        Text("原网盘账号不可用，此处暂不能还原或清理文件。")
                    }
                }
            }
        }
        .onAppear { engineRecords = RetentionZoneEngine.shared.retainedRecords() }
        .softTopScrollEdge()
        .navigationTitle("保留区")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    ConfirmedButton("清空手动暂存记录", question: "清空所有账号的手动暂存记录？",
                                    message: "云端文件仍会保留，清空后无法在这里查看或还原这些文件。") { store.clear() }
                        .disabled(busyId != nil)
                }
            }
        }
        .sheet(item: $missingBackupItem) { item in
            MissingBackupChoiceSheet(
                item: item,
                onRestoreToRoot: {
                    guard let account = resolveAccount(for: item.accountId) else {
                        statusHint = "该保留项所属云盘账号已删除或不可用"
                        return
                    }
                    Task { await restore(item: item, fallbackParentId: account.provider.rootId) }
                },
                onRestoreToCustom: { customId in
                    Task { await restore(item: item, fallbackParentId: customId) }
                }
            )
        }
    }

    private func providerName(_ provider: String) -> String {
        switch provider.lowercased() {
        case "123", "p123": return "123"
        case "guangya": return "光鸭"
        case "webdav": return "WebDAV"
        default: return provider.isEmpty ? "未知网盘" : provider
        }
    }

    private func resolveAccount(for accountId: String) -> DriveAccount? {
        guard !accountId.isEmpty else { return nil }
        return accounts.get(id: accountId)
    }

    private func sourceBadge(_ title: String, automatic: Bool) -> some View {
        let tint = automatic ? MMTheme.accent : Color.secondary
        return Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(tint.opacity(0.13), in: Capsule())
    }

    private func cleanupButton(_ name: String, provider: String, action: @escaping () async -> Void) -> some View {
        let permanent = provider == ProviderKind.webdav.rawValue
        let consequence = permanent ? "核验通过后将永久删除云端文件，无法撤销。" : "仅在核验通过且网盘支持安全清理时处理云端文件。"
        return ConfirmedButton(permanent ? "核验并永久删除" : "核验并清理", message: "「\(name)」\n\(consequence)") {
            Task { await action() }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func automaticRow(_ record: RetentionZoneEngine.Record, accountAvailable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sourceBadge("自动重复", automatic: true)
                Spacer()
                if busyId == record.recordId { ProgressView().controlSize(.small) }
            }
            Text(record.originalName).font(.subheadline.bold())
            Text(record.workTitle).font(.caption).foregroundStyle(.secondary)
            Text(record.retentionPath)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
            HStack(spacing: 10) {
                Button("安全还原") {
                    Task { await restoreEngineRecord(record) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                cleanupButton(record.originalName, provider: record.provider) { await cleanupEngineRecord(record) }
            }
            .disabled(busyId != nil || !accountAvailable)
        }
        .padding(.vertical, 4)
    }

    private func manualRow(_ item: RetentionItem, accountAvailable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sourceBadge("手动暂存", automatic: false)
                Spacer()
                if busyId == item.id { ProgressView().controlSize(.small) }
            }
            Text(item.fileName).font(.subheadline.bold())
            Text("/\(CloudRetentionZone.defaultFolderName) · \(item.reason)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if item.retainedEntry == nil {
                Text("旧记录缺少原文件信息，请在网盘中手动核实。移除记录只影响本机。")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                Button("还原至原目录") {
                    Task { await restore(item: item, fallbackParentId: nil) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                cleanupButton(item.fileName, provider: item.provider) { await deleteCloud(item: item) }
            }
            .disabled(busyId != nil || !accountAvailable || item.retainedEntry == nil)
        }
        .padding(.vertical, 4)
    }

    private func withDrive(accountId: String, id: String, perform: (any CloudDrive) async -> Void) async {
        guard busyId == nil else { return }
        guard let account = resolveAccount(for: accountId),
              let drive = try? AccountStore.shared.buildDrive(for: account) else {
            statusHint = "该保留项所属云盘账号已删除或不可用"
            return
        }
        guard ScanPlanUpdater.beginRetentionMaintenance(accountId: accountId) else {
            statusHint = "这个网盘或同一连接正在扫描、整理或等待恢复，保留区未改变"
            return
        }
        busyId = id
        defer {
            busyId = nil
            ScanPlanUpdater.endExclusiveActivity(accountId: accountId)
        }
        await perform(drive)
    }

    private func restore(item: RetentionItem, fallbackParentId: String?) async {
        await withDrive(accountId: item.accountId, id: item.id) { drive in
            do {
                try await CloudRetentionZone.restoreFromCloud(item: item, drive: drive, fallbackParentId: fallbackParentId)
                statusHint = "已还原：\(item.fileName)"
            } catch CloudRetentionZone.RestoreError.missingDestination where fallbackParentId == nil {
                missingBackupItem = item
                statusHint = "原目录不可用，请选择备选还原位置"
            } catch {
                statusHint = "还原失败：\(error.localizedDescription)"
            }
        }
    }

    private func restoreEngineRecord(_ rec: RetentionZoneEngine.Record) async {
        await withDrive(accountId: rec.accountId, id: rec.recordId) { drive in
            do {
                _ = try await RetentionZoneEngine.shared.restoreRecord(recordId: rec.recordId, drive: drive)
                engineRecords = RetentionZoneEngine.shared.retainedRecords()
                statusHint = "已安全还原：\(rec.originalName)"
            } catch {
                statusHint = "还原失败：\(error.localizedDescription)"
            }
        }
    }

    private func cleanupEngineRecord(_ rec: RetentionZoneEngine.Record) async {
        await withDrive(accountId: rec.accountId, id: rec.recordId) { drive in
            let engine = RetentionZoneEngine.shared
            let protected = engine.cleanupProtectedTaskIds(records: [rec])
            let checks = await engine.verifyForCleanup(records: [rec], drive: drive, activeTaskIds: protected)
            do {
                let outcome = try await engine.cleanupVerified(checks: checks, drive: drive)
                engineRecords = engine.retainedRecords()
                let counts = "清理结果（\(outcome.modeLabel)） 已清理 \(outcome.cleaned) / 跳过 \(outcome.skipped) / 失败 \(outcome.failed)"
                cleanupSummary = ([counts] + outcome.details).joined(separator: "\n")
            } catch {
                cleanupSummary = "清理中止：\(error.localizedDescription)"
            }
        }
    }

    private func deleteCloud(item: RetentionItem) async {
        await withDrive(accountId: item.accountId, id: item.id) { drive in
            do {
                try await CloudRetentionZone.deleteFromCloud(item: item, drive: drive)
                statusHint = "已从云端清理：\(item.fileName)"
            } catch {
                statusHint = "云端清理失败：\(error.localizedDescription)"
            }
        }
    }
}

private struct AiDiagnosticsAndRulesView: View {
    let openRuleLibrary: () -> Void
    @State private var snapshot = AiRecognitionDiagnostics.Snapshot()
    @State private var ruleCount: Int = 0

    var body: some View {
        List {
            Section("运行期识别诊断（7 维遥测）") {
                LabeledContent("本地蒸馏规则 0ms 命中", value: "\(snapshot.ruleHits)")
                LabeledContent("AI 磁盘/内存缓存命中", value: "\(snapshot.cacheHits)")
                LabeledContent("AI 实际触发次数", value: "\(snapshot.aiTriggers)")
                LabeledContent("AI 验证命中数", value: "\(snapshot.aiHits)")
                LabeledContent("低置信度未采纳", value: "\(snapshot.lowConfidenceMisses)")
                LabeledContent("传输/接口错误", value: "\(snapshot.transportErrors)")
                LabeledContent("单次扫盘预算耗尽", value: "\(snapshot.budgetExhausted)")
                LabeledContent("AI 平均响应耗时", value: "\(snapshot.avgLatencyMs) ms")
                ConfirmedButton("重置统计", message: "清空本次运行的识别统计和最近事件，保留本地规则与识别缓存。") {
                    Task {
                        await AiRecognitionDiagnostics.shared.reset()
                        snapshot = await AiRecognitionDiagnostics.shared.snapshot()
                    }
                }
            }
            if !snapshot.recentEvents.isEmpty {
                Section("最近事件日志（\(snapshot.recentEvents.count)）") {
                    ForEach(Array(snapshot.recentEvents.suffix(30).reversed().enumerated()), id: \.offset) { _, ev in
                        Text(ev).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                SettingsNavigationRow(title: "本地蒸馏规则库", value: "\(ruleCount) 条", open: openRuleLibrary)
            } header: {
                Text("本地蒸馏规则")
            } footer: {
                Text("AI 识别或手动修正后会自动沉淀混淆片名规则，下次扫描零消耗直接命中。")
            }
        }
        .softTopScrollEdge()
        .navigationTitle("AI 规则与诊断")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            snapshot = await AiRecognitionDiagnostics.shared.snapshot()
            ruleCount = await AiRuleDistiller.shared.count()
        }
    }
}

private struct DistilledRulesLibraryView: View {
    private enum TypeFilter: String, CaseIterable {
        case all = "全部"
        case movie = "电影"
        case tv = "剧集"
    }

    @State private var rules: [DistilledRule] = []
    @State private var searchQuery = ""
    @State private var typeFilter: TypeFilter = .all

    private var filteredRules: [DistilledRule] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return rules.filter { r in
            switch typeFilter {
            case .all: break
            case .movie: if r.mediaType != "movie" { return false }
            case .tv: if r.mediaType != "tv" { return false }
            }
            guard !q.isEmpty else { return true }
            if r.pattern.lowercased().contains(q) || r.targetTitle.lowercased().contains(q) {
                return true
            }
            if let tid = r.tmdbId, String(tid).contains(q) {
                return true
            }
            return false
        }
    }

    var body: some View {
        let filteredRules = self.filteredRules
        VStack(spacing: 0) {
            if !rules.isEmpty {
                SettingSegments("类型筛选", selection: $typeFilter, values: TypeFilter.allCases) { $0.rawValue }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            if rules.isEmpty {
                ContentUnavailableView(
                    "暂无本地蒸馏规则",
                    systemImage: "sparkles.rectangle.stack",
                    description: Text("AI 识别或手动修正后会自动沉淀混淆片名规则，下次扫描零消耗直接命中。")
                )
            } else if filteredRules.isEmpty {
                ContentUnavailableView(
                    "未找到匹配规则",
                    systemImage: "magnifyingglass",
                    description: Text("试试更换关键字或切换类型筛选。")
                )
            } else {
                List {
                    Section("共 \(filteredRules.count) 条规则" + (filteredRules.count == rules.count ? "" : "（总计 \(rules.count) 条）")) {
                        ForEach(filteredRules) { r in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(r.pattern) → \(r.targetTitle)")
                                    .font(.subheadline.bold())
                                HStack(spacing: 6) {
                                    Text(r.mediaType == "movie" ? "电影" : "剧集")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(MMTheme.accent.opacity(0.15), in: Capsule())
                                        .foregroundStyle(MMTheme.accent)
                                    if let tid = r.tmdbId {
                                        Text("TMDB \(String(tid))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(r.createdAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 2)
                            .removalSwipe {
                                rules.removeAll { $0.id == r.id }
                                Task { await AiRuleDistiller.shared.delete(id: r.id) }
                            }
                        }
                    }
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .bottomFloatingSearch(
            text: $searchQuery,
            prompt: "搜索原始片名、目标片名或 TMDB ID",
            visible: !rules.isEmpty
        )
        .softTopScrollEdge()
        .navigationTitle("本地蒸馏规则库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !rules.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    ConfirmedButton("清空", question: "清空全部蒸馏规则？",
                                    message: "将删除当前已沉淀的 \(rules.count) 条本地规则，后续扫描遇到对应混淆片名时会重新识别。") {
                        Task {
                            await AiRuleDistiller.shared.clear()
                            rules = []
                            searchQuery = ""
                        }
                    }
                }
            }
        }
        .task {
            rules = await AiRuleDistiller.shared.allRules()
        }
    }
}

private struct AiSettingsView: View {
    @State private var settings = AppSettings.shared
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var editingKey: Bool
    @State private var apiKey = ""
    @State private var savedKey: String?
    @State private var keySaveFailed = false
    @State private var testing = false
    @State private var testMsg: String?
    @State private var circuitErr: String?
    // 在输入完成、测试和离开时提交，避免逐字符写入钥匙串。
    @discardableResult
    private func saveKey() -> Bool {
        guard let savedKey else { return false }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        keySaveFailed = key != savedKey && !KeychainStore.APIKey.ai.store(key)
        if !keySaveFailed { self.savedKey = key }
        return !keySaveFailed
    }

    private var invalidProxy: Bool {
        (settings.aiProxyType == AiRecognizerConfig.proxyHttp || settings.aiProxyType == AiRecognizerConfig.proxySocks)
            && (settings.aiProxyHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(1...65535).contains(settings.aiProxyPort))
    }

    @State private var proxyPortText: String = AppSettings.shared.aiProxyPort > 0 ? "\(AppSettings.shared.aiProxyPort)" : ""

    var body: some View {
        Form {
            Section {
                Toggle("启用 AI 辅助识别（常规匹配未命中时兜底）", isOn: $settings.aiEnabled)
                Toggle("多候选歧义语义重排", isOn: $settings.aiEnableCandidateRerank)
                Toggle("自动蒸馏本地规则（0ms 零消耗复用）", isOn: $settings.aiEnableRuleDistillation)
                let budgetLabel = "单次扫盘 AI 预算上限：\(settings.aiMaxCallsPerScan) 次"
                if settings.hapticsEnabled {
                    Stepper(budgetLabel, value: $settings.aiMaxCallsPerScan.withSelectionFeedback(AppHaptics.selectionChanged), in: 1...200, step: 5)
                } else {
                    HStack {
                        Text(budgetLabel)
                        Spacer()
                        Button { settings.aiMaxCallsPerScan = max(1, settings.aiMaxCallsPerScan - 5) } label: {
                            Image(systemName: "minus").frame(width: 44, height: 44)
                        }
                        .disabled(settings.aiMaxCallsPerScan <= 1)
                        .accessibilityLabel("减少预算")
                        Button { settings.aiMaxCallsPerScan = min(200, settings.aiMaxCallsPerScan + 5) } label: {
                            Image(systemName: "plus").frame(width: 44, height: 44)
                        }
                        .disabled(settings.aiMaxCallsPerScan >= 200)
                        .accessibilityLabel("增加预算")
                    }
                    .buttonStyle(.plain)
                }
            }

            Section("AI 服务商（支持 5 家国内直连预设）") {
                OptionSheetPickerRow(
                    "服务商",
                    selection: $settings.aiProviderId,
                    options: AiProviderPreset.all.map { ($0.id, $0.label) }
                )
                .onChange(of: settings.aiProviderId) { _, newId in
                    let p = AiProviderPreset.of(newId)
                    settings.aiBaseUrl = p.defaultBaseUrl
                    settings.aiModel = p.defaultModel
                    Task { await AiRecognitionCache.shared.resetCircuit() }
                }

                TextField("接口地址", text: $settings.aiBaseUrl)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let urlErr = AiRecognizerConfig.validateBaseUrl(settings.aiBaseUrl) {
                    Text(urlErr).font(.caption).foregroundStyle(MMTheme.redErr)
                }
                TextField("模型名称", text: $settings.aiModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("API Key（本地 Ollama 可留空）", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($editingKey)
                    .onSubmit { saveKey() }
                    .onChange(of: editingKey) { _, focused in if !focused { saveKey() } }
                if keySaveFailed {
                    Text("钥匙串保存失败，请解锁设备后重试。").font(.caption).foregroundStyle(MMTheme.redErr)
                }
            }

            Section("AI 网络代理") {
                OptionSheetPickerRow(
                    "代理模式",
                    selection: $settings.aiProxyType,
                    options: [
                        (AiRecognizerConfig.proxyNone, "直连"),
                        (AiRecognizerConfig.proxyFollowTmdb, "复用 TMDB 代理"),
                        (AiRecognizerConfig.proxyHttp, "HTTP 代理"),
                        (AiRecognizerConfig.proxySocks, "SOCKS5 代理")
                    ]
                )
                if settings.aiProxyType == AiRecognizerConfig.proxyFollowTmdb && settings.tmdbProxyType == "none" {
                    Text("当前 TMDB 未配置代理，复用模式下将直连").font(.caption).foregroundStyle(.orange)
                }
                if settings.aiProxyType == AiRecognizerConfig.proxyHttp || settings.aiProxyType == AiRecognizerConfig.proxySocks {
                    TextField("代理主机（如 127.0.0.1）", text: $settings.aiProxyHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("代理端口（如 7890）", text: $proxyPortText)
                        .keyboardType(.numberPad)
                        .onChange(of: proxyPortText) { _, v in
                            let digits = v.filter(\.isNumber)
                            if digits != v { proxyPortText = digits }
                            let port = Int(digits) ?? 0
                            settings.aiProxyPort = (1...65535).contains(port) ? port : 0
                        }
                    if invalidProxy {
                        Text("请填写有效的代理主机与端口（1–65535）").font(.caption).foregroundStyle(MMTheme.redErr)
                    }
                }
            }

            Section {
                Button {
                    guard saveKey() else { return }
                    AppHaptics.selectionChanged()
                    testing = true
                } label: {
                    HStack {
                        if testing { ProgressView().padding(.trailing, 6) }
                        Text(testing ? "正在测试连接…" : "测试 AI 连接")
                    }
                }
                .disabled(AiRecognizerConfig.validateBaseUrl(settings.aiBaseUrl) != nil || invalidProxy)

                ConfirmedButton("重置熔断并清空 AI 缓存", message: "仅清理 AI 识别缓存并恢复连接尝试，保留密钥与本地规则。") {
                    Task {
                        let ok = await AiRecognizerClient.shared.clearCache()
                        circuitErr = nil
                        testMsg = ok ? "已重置 AI 熔断状态并清空磁盘/内存缓存" : "部分 AI 缓存未能清除，熔断状态已重置。"
                    }
                }

                if let circuitErr {
                    Text("最近熔断原因：\(circuitErr)").font(.caption).foregroundStyle(.orange)
                }
                if let testMsg {
                    Text(testMsg).font(.footnote).foregroundStyle(testMsg.hasPrefix("连接成功") || testMsg.hasPrefix("已重置") ? MMTheme.greenOk : MMTheme.redErr)
                }
            }
        }
        .disabled(testing)
        .viewRequest($testing) {
            testMsg = nil
            let result = await AiRecognizerClient.shared.testConnection()
            let latestError = await AiRecognitionCache.shared.lastError()
            guard !Task.isCancelled else { return }
            circuitErr = latestError
            switch result {
            case .success(let ok): testMsg = ok
            case .failure(let err): testMsg = "连接失败：\(err.localizedDescription)"
            }
        }
        .softTopScrollEdge()
        .onAppear {
            guard savedKey == nil else { return }
            apiKey = KeychainStore.aiApiKey
            savedKey = apiKey
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { saveKey() } }
        .onDisappear { saveKey() }
        .navigationTitle("AI 智能识别")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            circuitErr = await AiRecognitionCache.shared.lastError()
        }
    }
}
