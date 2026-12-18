import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 影视库总览：只读展示已整理/刮削成功的作品记录卡片（不可点击跳转）。
public struct FilmLibraryView: View {
    private struct CompletedWorkRecord: Identifiable {
        let id: PreviewWorkspaceScope.Work.ID
        let group: PlanGroup
        let category: PreviewFilterKind?
        let isAnimatedMovie: Bool
        let provider: String
        let posterUrl: URL?
        let fileCount: Int
        let seasonCount: Int
        let organized: Bool
        let scraped: Bool
        let completedAt: Date
    }

    private struct CompletedWorkIdentification: View {
        let year: String
        let tmdbID: Int?
        let source: DetailProductionSource?
        @State private var evidence: (source: DetailProductionSource, names: [String])?

        var body: some View {
            let countries = evidence.flatMap { $0.source == source ? $0.names : nil } ?? []
            WorkDetailIdentificationRow(metadata: WorkDetailIdentification(year: year, countries: countries, tmdbID: tmdbID),
                                        spacing: 6)
                .task(id: source) {
                    // 仅可见作品卡读取本机缓存；已整理历史不补发 TMDB 请求。
                    guard let source, evidence?.source != source, !Task.isCancelled else { return }
                    let names = await TmdbClient.shared.cachedProductionRegions(kind: source.kind, id: source.tmdbID, presentation: .compact)
                    guard !Task.isCancelled, !names.isEmpty else { return }
                    evidence = (source, names)
                }
        }
    }

    @State private var store = PlanAndTaskStore.shared
    @State private var search = ""
    @State private var kindFilter: PreviewFilterKind = .all
    @State private var versionBadges: Set<PreviewWorkspaceScope.Work.ID> = []

    public init() {}

    private var completedRecords: [CompletedWorkRecord] {
        let runsByPlan = Dictionary(grouping: store.tasks, by: \.planId)
        var records: [CompletedWorkRecord] = []
        var seenKeys = Set<String>()

        for plan in store.plans {
            let planRuns = runsByPlan[plan.id] ?? []
            let latestSuccessRun = planRuns.first(where: { $0.isSuccessful || $0.succeeded > 0 })
            let completedDate = latestSuccessRun?.finishedAt ?? latestSuccessRun?.startedAt ?? plan.createdAt

            let byGroup = Dictionary(grouping: plan.actions, by: \.groupId)
            for grp in plan.groups where grp.kind != "unmatched" {
                guard let grpActions = byGroup[grp.id] else { continue }
                let doneOrganize = grpActions.contains { ($0.op == "rename" || $0.op == "move" || $0.op == "mkdir") && $0.done }
                let doneScrape = grpActions.contains { $0.op == "artwork" && $0.done }
                guard doneOrganize || doneScrape else { continue }

                let dedupKey = grp.tmdbId.map { "\(grp.kind)-\($0)" } ?? grp.id
                guard seenKeys.insert(dedupKey).inserted else { continue }

                let fileActions = grpActions.filter { $0.kind == "file" }
                let seasons = Set(fileActions.compactMap(\.season))
                let posterUrl: URL? = {
                    if let pp = grp.posterPath, !pp.isEmpty {
                        return AppSettings.shared.imageUrl(path: pp, size: "w342")
                    }
                    if let fallback = grpActions.first(where: { $0.kind == "image" && $0.newName.lowercased() == "poster.jpg" })?.artworkUrl {
                        return URL(string: fallback.replacingOccurrences(of: "/t/p/w780/", with: "/t/p/w342/"))
                    }
                    return nil
                }()
                let sourceName = PreviewSectionGrouping.source(plan: plan, group: grp)?.name ?? ""
                records.append(CompletedWorkRecord(
                    id: .init(plan: plan.id, group: grp.id),
                    group: grp,
                    category: PreviewFilter.mediaKind(grp, sourceName: sourceName),
                    isAnimatedMovie: grp.kind == "movie" && PreviewFilter.isAnimation(grp, sourceName: sourceName),
                    provider: plan.provider,
                    posterUrl: posterUrl,
                    fileCount: Set(fileActions.map { $0.fileId ?? $0.id }).count,
                    seasonCount: seasons.count,
                    organized: doneOrganize,
                    scraped: doneScrape,
                    completedAt: completedDate
                ))
            }
        }
        return records.sorted { $0.completedAt > $1.completedAt }
    }

    private func filter(_ completedRecords: [CompletedWorkRecord]) -> [CompletedWorkRecord] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return completedRecords.filter { rec in
            (kindFilter == .all || rec.category == kindFilter || (kindFilter == .animation && rec.isAnimatedMovie))
                && PreviewFilter.matches(rec.group, query: q)
        }
    }

    public var body: some View {
        let completedRecords = self.completedRecords
        let filteredRecords = filter(completedRecords)
        let grouped = AppSettings.shared.episodeVersionGrouping
        let versionSources = store.plans.map { PreviewWorkspaceScope.CardSource(plan: $0, grouped: grouped) }
        VStack(spacing: 0) {
            if !completedRecords.isEmpty {
                SettingSegments("分类筛选", selection: $kindFilter, values: PreviewFilterKind.visibleCases) { $0.rawValue }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            if completedRecords.isEmpty {
                ContentUnavailableView(
                    "暂无已整理作品",
                    systemImage: "film.stack",
                    description: Text("成功整理或刮削的作品记录会展示在这里。")
                )
            } else if filteredRecords.isEmpty {
                ContentUnavailableView(
                    "未找到匹配作品",
                    systemImage: "magnifyingglass",
                    description: Text("试试更换关键字或切换分类筛选。")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(filteredRecords) { rec in
                            workRecordCard(rec)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 64)
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .bottomFloatingSearch(
            text: $search,
            prompt: "搜索片名、年份或 TMDB ID",
            visible: !completedRecords.isEmpty
        )
        .softTopScrollEdge()
        .navigationTitle("影视库总览")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: versionSources) {
            let badges = await PreviewVersions.libraryBadges(in: versionSources)
            if !Task.isCancelled { versionBadges = badges }
        }
    }

    private func workRecordCard(_ rec: CompletedWorkRecord) -> some View {
        let g = rec.group
        let posterURL = rec.posterUrl
        let badgeText = rec.category?.rawValue ?? "影视"

        return HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.16))
                TmdbImageView(url: posterURL, placeholderSystemName: g.kind == "tv" ? "tv" : "film")
                Text(badgeText)
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(MMTheme.purpleBadge, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .frame(width: 64, height: 94)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text(g.title.isEmpty ? g.folderName : g.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                CompletedWorkIdentification(year: g.year, tmdbID: g.tmdbId,
                                            source: DetailProductionSource(planID: rec.id.plan, group: g))

                WorkMetadataRow(spacing: 6) {
                    Text(summaryLine(rec))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if versionBadges.contains(rec.id) {
                        WorkBadge(kind: .multipleVersions)
                    }
                }

                HStack(spacing: 6) {
                    if rec.organized {
                        recordStatusBadge("已整理")
                    }
                    if rec.scraped {
                        recordStatusBadge("已刮削")
                    }
                    Spacer(minLength: 4)
                    Text(Self.dateFormatter.string(from: rec.completedAt))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func recordStatusBadge(_ text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
            Text(text)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(MMTheme.greenOk)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(MMTheme.greenOk.opacity(0.14), in: Capsule())
    }

    private func summaryLine(_ rec: CompletedWorkRecord) -> String {
        let providerLabel: String = switch rec.provider.lowercased() {
        case "guangya": "光鸭"
        case "p123", "123": "123"
        case "webdav": "WebDAV"
        default: rec.provider
        }
        if rec.group.kind == "tv", rec.seasonCount > 0 {
            return "\(providerLabel) · \(rec.seasonCount) 季 · \(rec.fileCount) 集"
        }
        return "\(providerLabel) · \(rec.fileCount) 个文件"
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM/dd HH:mm"
        return f
    }()
}

/// 崩溃日志查看页（对标 Android CrashReporter 查看入口）。
public struct CrashReportView: View {
    @State private var report: String? = CrashReporter.readReport()
    @State private var copied = false
    @State private var clearFailed = false

    public init() {}

    public var body: some View {
        Group {
            if let report {
                ScrollView {
                    Text(report)
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            } else {
                ContentUnavailableView("暂无崩溃记录", systemImage: "checkmark.shield", description: Text("应用运行正常，未捕获到异常崩溃堆栈。"))
            }
        }
        .softTopScrollEdge()
        .navigationTitle("崩溃日志")
        .alert("崩溃报告未能删除，请稍后重试。", isPresented: $clearFailed) { Button("好") {} }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let report {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(copied ? "已复制" : "复制") {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = report
                        #endif
                        copied = true
                    }
                    ConfirmedButton("清空", message: "删除本机崩溃报告，无法撤销。") {
                        clearFailed = !CrashReporter.clear()
                        if !clearFailed { self.report = nil }
                    }
                }
            }
        }
    }
}
