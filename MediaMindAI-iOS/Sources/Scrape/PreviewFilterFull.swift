import Foundation
import CryptoKit

enum PreviewAccountFilter: Hashable {
    case all
    case provider(ProviderKind)
    case account(String)

    func includes(_ id: String, provider: ProviderKind?) -> Bool {
        switch self {
        case .all: return true
        case .provider(let kind): return provider == kind
        case .account(let selected): return id == selected
        }
    }
}

/// 预览与扫描完成页共用的统计和展示数据。
struct VersionDisplayLabels {
    private static let separator = " · "
    let shared: [String]

    init(_ labels: [String]) {
        let parameters = labels.map(Self.parameters)
        let common = parameters.dropFirst().reduce(Set(parameters.first ?? [])) { $0.intersection($1) }
        shared = (parameters.first ?? []).filter(common.contains)
    }

    private static func parameters(_ label: String) -> [String] {
        label.components(separatedBy: separator).filter { !$0.isEmpty }
    }

    func differences(_ label: String) -> String {
        let fields = Self.parameters(label).filter { !shared.contains($0) }
        return fields.isEmpty ? "原始规格" : fields.joined(separator: Self.separator)
    }

    static func fileSize(_ bytes: Int64?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        let scale: Double
        let unit: String
        if bytes >= 1_000_000_000 { scale = 1_000_000_000; unit = "GB" }
        else if bytes >= 1_000_000 { scale = 1_000_000; unit = "MB" }
        else { scale = 1_000; unit = "KB" }
        return String(format: "%.2f %@", locale: Locale(identifier: "en_US_POSIX"), Double(bytes) / scale, unit)
    }
}

extension ScrapePlan {
    /// 合卡与本次整理使用相同的策略快照，避免切换全局设置后旧计划的移动与展示不一致。
    func mergesSeries(for group: PlanGroup) -> Bool {
        let defaults = policySnapshot?.defaults
        let film = group.policyOverride
        guard film?.mergeSeries ?? taskPolicy?.mergeSeries ?? defaults?.mergeSeries ?? true else { return false }
        if group.kind == "tv" {
            return film?.mergeTvSeries ?? taskPolicy?.mergeTvSeries ?? defaults?.mergeTvSeries ?? true
        }
        return film?.mergeMovieSeries ?? taskPolicy?.mergeMovieSeries ?? defaults?.mergeMovieSeries ?? true
    }
}

enum PreviewWorkspaceScope {
    // 账号名称可以重复或修改。保留原始 provider，避免未知旧类型与当前账号混组。
    static func accountKey(provider: String, accountID: String) -> String {
        "\(provider.utf8.count):\(provider)\(accountID)"
    }

    static func accountKey(_ account: DriveAccount) -> String {
        accountKey(provider: account.provider.rawValue, accountID: account.id)
    }

    /// 登录时自动添加的短名已包含在云盘名称里。用户自定义的名称原样保留。
    static func accountTitle(_ account: DriveAccount) -> String {
        let provider = account.provider.label
        let prefix = String(provider.dropLast("云盘".count)) + " · "
        if account.extra["customLabel"] != "1", provider.hasSuffix("云盘"), account.label.hasPrefix(prefix) {
            return provider + " · " + String(account.label.dropFirst(prefix.count))
        }
        return provider + " · " + account.label
    }

    /// 同一账号的扫描草稿共用一页，来源 ID 只用于定位原始文件和策略。
    struct Work: Identifiable, Hashable, Sendable {
        struct ID: Hashable {
            let plan: String
            let group: String
            var key: String { "\(plan.utf8.count):\(plan)\(group)" }
        }
        let id: ID
        let group: PlanGroup
        let root: String?

        var path: String {
            group.folderPath.flatMap { $0.isEmpty ? nil : $0 }
                ?? (group.folderName.isEmpty ? (root ?? "") : group.folderName)
        }
    }

    static func works(in plans: [ScrapePlan]) -> [Work] {
        plans.flatMap { plan in
            plan.groups.map { Work(id: .init(plan: plan.id, group: $0.id), group: $0, root: plan.roots.first?.name) }
        }
    }

    struct Card: Identifiable, Sendable {
        var primary: Work
        var sources: [Work]

        // 合集仅用于展示。独立整理时每部仍持有自己的策略、勾选和操作 ID。
        mutating func presentSeries() {
            guard primary.group.kind == "movie", let cid = primary.group.collectionId, cid > 0,
                  sources.contains(where: { $0.group.kind == "collection" || $0.group.tmdbId != primary.group.tmdbId }) else { return }
            let first = sources.min { SeriesMerger.moviePrecedes($0.group, $1.group) } ?? primary
            var summary = first.group
            summary.kind = "collection"
            summary.title = sources.compactMap { $0.group.collectionName }.first { !$0.isEmpty } ?? summary.title
            primary = Work(id: first.id, group: summary, root: first.root)
        }
        var id: Work.ID { primary.id }

        /// 核对完成且没有重复文件时才跨来源展示。比较副本时始终锁定所点的目录。
        func detailSources(for requested: Work, review: CardInfo?, comparingCopy: Bool) -> [Work] {
            guard !comparingCopy, !requested.group.needsManualMatchReview,
                  sources.count > 1, review?.duplicateSets.isEmpty == true else { return [requested] }
            return [primary] + sources.filter { $0.id != primary.id }
        }

        // 与详情页相同的顺序。系列的展示首部可能不是最早扫描的来源。
        var detailSources: [Work] {
            guard let first = sources.first(where: { $0.id == id }), sources.first?.id != id else { return sources }
            return [first] + sources.filter { $0.id != id }
        }
    }

    /// 只合并可靠身份。来源自己的勾选、策略和操作 ID 始终独立。
    static func cards(in plans: [ScrapePlan]) -> [Card] {
        struct Identity: Hashable {
            let account: String
            let binding: String?
            let kind: String
            let media: Int
            let pending: [String]?
            let merging: Bool
            let seasons: Set<Int>?
            let strategy: String?
            let episodeGroup: String?
        }
        var index: [Identity: Int] = [:]
        var result: [Card] = []
        for plan in plans {
            let account = accountKey(provider: plan.provider, accountID: plan.accountId)
            let conflicts = Set(plan.groups.filter {
                $0.needsManualMatchReview && !$0.confirmReasons.isEmpty &&
                    $0.confirmReasons.allSatisfy { $0.hasPrefix("命名冲突：") }
            }.map(\.id))
            let pending = conflicts.isEmpty ? [:] : Dictionary(grouping: plan.actions.filter {
                conflicts.contains($0.groupId)
            }, by: \.groupId)
            let separate = Set(plan.groups.lazy.filter { $0.kind == "tv" && !plan.mergesSeries(for: $0) }.map(\.id))
            var seasons: [String: Set<Int>] = [:]
            if !separate.isEmpty {
                // 动漫合季会把目标改为 S01。以播出季区分来源，保留同季不同版本。
                let custom = Set(plan.groups.lazy.filter { $0.episodeGroupId != nil }.map(\.id))
                for file in PreviewVersions.videoActions(plan.actions) where separate.contains(file.groupId) {
                    if let number = custom.contains(file.groupId) ? file.season : file.metadataSeason ?? file.season {
                        seasons[file.groupId, default: []].insert(number)
                    }
                }
            }
            for work in works(in: [plan]) {
                let group = work.group
                let merging = plan.mergesSeries(for: group)
                let show = group.kind == "tv"
                var scope = seasons[group.id]
                if show && !merging && scope == nil, let number = group.standaloneSeason ?? group.matchedSeason?.number {
                    scope = [number]
                }
                let series = group.kind == "collection" || (merging && group.kind == "movie" && !group.needsManualMatchReview && (group.collectionId ?? 0) > 0)
                let media = series ? group.collectionId : group.tmdbId
                // 只把相同片单的命名冲突放在一起，不跨过识别确认门槛。
                let names = pending[group.id].map { PreviewVersions.inventoryNames($0) }
                if !group.needsManualMatchReview || names?.isEmpty == false, let media, media > 0, ["tv", "movie", "collection"].contains(group.kind) {
                    let key = Identity(account: account, binding: plan.scanBinding, kind: series ? "collection" : group.kind,
                                       media: media, pending: names, merging: merging, seasons: scope,
                                       strategy: show ? group.episodeStrategy : nil, episodeGroup: show ? group.episodeGroupId : nil)
                    if let position = index[key] {
                        result[position].sources.append(work)
                        continue
                    }
                    index[key] = result.count
                }
                result.append(Card(primary: work, sources: [work]))
            }
        }
        for i in result.indices { result[i].presentSeries() }
        return result
    }

    struct ResultSection: Identifiable {
        let title: String
        let cards: [Card]
        var works: [Work] { cards.map(\.primary) }
        var sourceIDs: [Work.ID] { cards.flatMap { $0.sources.map(\.id) } }
        var id: String { title }
    }

    struct Results {
        let sources: [String: ScrapePlan]
        private(set) var ready: [Work]
        let manual: [Work]
        private(set) var selected: Set<Work.ID>
        private(set) var readyCards: [Card]
        private(set) var manualCards: [Card]
        // 部分页已确认时，继续整理前明确提示其余页仍会按当前勾选执行。
        var pendingVersionMessages: [String] {
            readyCards.compactMap { card in
                guard let state = versions[card.id], state.ready, state.confirmed.count < state.multiple.count,
                      card.sources.contains(where: { selected.contains($0.id) }) else { return nil }
                let unit = card.primary.group.kind == "tv" ? "季" : "部电影"
                return "《\(card.primary.group.title)》还有 \(state.multiple.count - state.confirmed.count) \(unit)未确认版本，继续后将一并整理其中勾选的文件。"
            }
        }

        var selectedCardCount: Int {
            readyCards.filter { card in card.sources.contains { selected.contains($0.id) } }.count
        }
        let checks: [Card]
        private(set) var versions: [Work.ID: CardVersions] = [:]
        private let categories: [Work.ID: String]
        private let animatedMovies: Set<Work.ID>

        init(_ drafts: [ScrapePlan]) {
            sources = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, $0) })
            var selection = Set<Work.ID>()
            var overlaps = Set<Work.ID>()
            var labels: [Work.ID: String] = [:]
            var animation = Set<Work.ID>()
            for draft in drafts {
                var slots = Set<String>()
                for file in PreviewVersions.videoActions(draft.actions) {
                    let key = "\(file.groupId):\(file.metadataSeason ?? file.season ?? -1):\(file.metadataEpisode ?? file.episode ?? -1)"
                    if !slots.insert(key).inserted || file.oldName.contains("-E") || (file.episode != nil && draft.policySnapshot?.defaults.episodeFileComplement == false) {
                        overlaps.insert(.init(plan: draft.id, group: file.groupId))
                    }
                }
                let ids = Set(ExecutionEngine.executableActionIds(plan: draft))
                for action in draft.actions where ids.contains(action.id) {
                    selection.insert(.init(plan: draft.id, group: action.groupId))
                }
                let roots = PreviewSectionGrouping.Sources(plan: draft, groups: draft.groups)
                for group in draft.groups {
                    let id = Work.ID(plan: draft.id, group: group.id)
                    let sourceName = roots.root(for: group)?.name ?? ""
                    labels[id] = PreviewSectionGrouping.category(group, sourceName: sourceName)
                    if group.kind == "movie", PreviewFilter.isAnimation(group, sourceName: sourceName) {
                        animation.insert(id)
                    }
                }
            }
            let all = works(in: drafts).sorted {
                if $0.group.id == $1.group.id && $0.group.title == $1.group.title { return $0.id.plan < $1.id.plan }
                return PreviewSectionGrouping.ordered($0.group, $1.group)
            }
            animatedMovies = animation
            manual = all.filter { $0.group.needsManualMatchReview }
            ready = all.filter { !$0.group.needsManualMatchReview }
            selected = selection.intersection(ready.map(\.id))
            let rank = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1.id, $0) })
            let combined = cards(in: drafts)
                .sorted { rank[$0.id, default: 0] < rank[$1.id, default: 0] }
            for card in combined where card.primary.group.kind == "collection" {
                for film in card.sources { labels[film.id] = PreviewFilterKind.collection.rawValue }
            }
            categories = labels
            readyCards = combined.filter { !$0.primary.group.needsManualMatchReview }
            manualCards = combined.filter { $0.primary.group.needsManualMatchReview }
            checks = combined.filter { $0.sources.count > 1 || (overlaps.contains($0.id) && !$0.primary.group.needsManualMatchReview) }
        }

        /// 核对结果与输入快照一一对应。核对期间不允许批量提交尚未判定的来源。
        func reviewing(_ info: [Work.ID: CardInfo]) -> Results {
            guard !checks.isEmpty else { return self }
            var result = self
            var blocked = Set<Work.ID>()
            for card in checks where !card.primary.group.needsManualMatchReview {
                if let detail = info[card.id], detail.duplicateSets.isEmpty {
                    if !detail.options.isEmpty {
                        let versions = CardVersions(detail.options, stamps: card.primary.group.confirmedVersionPages)
                        result.versions[card.id] = versions
                        if !versions.ready || card.primary.group.versionWorkDeselected == true {
                            result.selected.subtract(card.sources.map(\.id))
                        }
                    }
                    continue
                }
                blocked.formUnion(card.sources.map(\.id))
                result.manualCards.append(card)
            }
            guard !blocked.isEmpty else { return result }
            result.readyCards.removeAll { blocked.contains($0.id) }
            result.ready.removeAll { blocked.contains($0.id) }
            result.selected.subtract(blocked)
            return result
        }

        // 只移出本次待整理的副本。保留云盘原件、其他作品、已提交动作及仍被引用的公共目录。
        func keeping(_ keeper: Work.ID, in copies: DuplicateSet, file: String? = nil) throws -> [(ScrapePlan, ScrapePlan)] {
            guard copies.ids.contains(keeper), let owner = sources[keeper.plan] else {
                throw DriveError.invalidInput("来源已变化，请重新核对")
            }
            let groups = Dictionary(grouping: copies.ids, by: \.plan)
            return try groups.map { planID, ids in
                guard let original = sources[planID], original.accountId == owner.accountId,
                      original.provider == owner.provider, original.scanBinding == owner.scanBinding,
                      ids.allSatisfy({ id in original.groups.contains { $0.id == id.group } }) else {
                    throw DriveError.invalidInput("来源或账号已变化，请重新核对")
                }
                var excluded = Set(ids.filter { $0 != keeper }.map(\.group))
                let reserved = Set(original.submittedActionIds ?? [])
                var edited = original
                if !copies.files.isEmpty {
                    guard let file, copies.files.contains(where: { $0.work == keeper && $0.id == file && !$0.retention }) else {
                        throw DriveError.invalidInput("请选择保留的文件")
                    }
                    excluded.removeAll()
                    for group in Set(ids.map(\.group)) {
                        let local = original.actions.filter { $0.groupId == group && !reserved.contains($0.id) }
                        let videos = PreviewVersions.videoActions(local)
                        let skip = Set(copies.files.filter { $0.work.plan == planID && $0.work.group == group && $0.id != file }.map(\.id))
                        guard !skip.isEmpty else { continue }
                        if videos.allSatisfy({ skip.contains($0.fileId ?? "") }) { excluded.insert(group); continue }
                        let linked = VersionOption.linked(videos, in: local)
                        let removed = Set(local.filter {
                            linked[$0.id].map(skip.contains) == true || $0.fileId.map(skip.contains) == true ||
                                $0.kind == "cleanup" || $0.op == "delete"
                        }.map(\.id))
                        edited.actions.removeAll { removed.contains($0.id) }
                        if let i = edited.groups.firstIndex(where: { $0.id == group }) {
                            edited.groups[i].actionIds.removeAll { removed.contains($0) }
                        }
                    }
                }
                edited.groups.removeAll { excluded.contains($0.id) }
                edited.actions.removeAll {
                    excluded.contains($0.groupId) && !reserved.contains($0.id) &&
                        $0.kind != AdaptiveDirectoryPlanner.kindCategoryMkdir
                }
                if copies.files.isEmpty, planID == keeper.plan, edited.actions.contains(where: { $0.groupId == keeper.group && $0.duplicateEvidence != nil }) {
                    throw DriveError.invalidInput("该来源已有移入重复保留区的计划，请选择原始来源")
                }
                let removed = Set(original.actions.map(\.id)).subtracting(edited.actions.map(\.id))
                guard !edited.actions.contains(where: { $0.destRef.map(removed.contains) == true }) else {
                    throw DriveError.invalidInput("目录仍被其他作品使用，请单独扫描后再选择")
                }
                edited.actions = PlanSelection.selectingReferencedCategories(in: edited.actions, reserved: reserved)
                return (original, edited)
            }
        }

        struct VisibleSelection {
            let sourceIDs: Set<Work.ID>
            let selectedCardCount: Int
            let hiddenCount: Int
            let canBatchScrape: Bool
            var canSelect = false
            var canClear = false
            var hasActions: Bool { canSelect || canClear }
        }

        // 普通卡沿用操作勾选。版本卡只有主来源记录参加整理的意愿，其余来源保留原选择。
        func selectionEdits(_ on: Bool, ids: Set<Work.ID>) -> [(ScrapePlan, ScrapePlan)] {
            var ordinary = ids
            var managed = Set<Work.ID>()
            for card in readyCards where ids.contains(card.id) {
                guard let state = versions[card.id] else { continue }
                ordinary.subtract(card.sources.map(\.id))
                if state.ready { managed.insert(card.id) }
            }
            let byPlan = Dictionary(grouping: ordinary, by: \.plan)
            let toggles = Dictionary(grouping: managed, by: \.plan)
            return sources.values.compactMap { plan in
                guard byPlan[plan.id] != nil || toggles[plan.id] != nil else { return nil }
                var edited = plan
                if let works = byPlan[plan.id] {
                    let groups = Set(works.map(\.group))
                    let submitted = Set(plan.submittedActionIds ?? [])
                    let held = on ? plan.versionHeldActionIDs() : []
                    let targets = plan.actions.filter {
                        groups.contains($0.groupId) && !submitted.contains($0.id) && !held.contains($0.id)
                            && PlanSelection.executable($0)
                    }.map(\.id)
                    if !targets.isEmpty { edited = PlanSelection.set(plan: plan, ids: targets, on: on) }
                }
                if let works = toggles[plan.id] {
                    let owners = Set(works.map(\.group))
                    for i in edited.groups.indices where owners.contains(edited.groups[i].id) {
                        edited.groups[i].versionWorkDeselected = on ? nil : true
                    }
                }
                return edited == plan ? nil : (plan, edited)
            }
        }

        // 菜单只需要两个布尔值，无需为每次布局拷贝全部可执行操作。
        func visibleSelection(in sections: [ResultSection]) -> VisibleSelection {
            let ids = Set(sections.flatMap(\.sourceIDs))
            var result = VisibleSelection(sourceIDs: ids, selectedCardCount: selectedCardCount,
                                          hiddenCount: selected.subtracting(ids).count,
                                          canBatchScrape: !selected.isEmpty && sources.values.contains(where: \.hasSelectedWorksForBatchScrape))
            var ordinary = ids
            for card in sections.flatMap(\.cards) {
                guard let state = versions[card.id] else { continue }
                ordinary.subtract(card.sources.map(\.id))
                guard state.ready else { continue }
                if card.primary.group.versionWorkDeselected == true { result.canSelect = true }
                else { result.canClear = true }
            }
            guard !ordinary.isEmpty else { return result }
            for plan in sources.values {
                let submitted = Set(plan.submittedActionIds ?? [])
                for action in plan.actions where !action.isSurplusEpisode && !submitted.contains(action.id) &&
                    ordinary.contains(.init(plan: plan.id, group: action.groupId)) && PlanSelection.executable(action) {
                    if action.selected { result.canClear = true } else { result.canSelect = true }
                    if result.canSelect && result.canClear { return result }
                }
            }
            return result
        }

        var filters: [String] {
            var labels = Set(ready.compactMap { categories[$0.id] })
            if ready.contains(where: { animatedMovies.contains($0.id) }) { labels.insert(PreviewFilterKind.animation.rawValue) }
            return PreviewSectionGrouping.order.filter(labels.contains)
        }

        func sections(manual isManual: Bool, category: String?, query: String) -> [ResultSection] {
            let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let animation = !isManual && category == PreviewFilterKind.animation.rawValue
            // 先筛选来源，避免批量勾选把筛选外的同名目录也算进去。
            let rows = isManual ? manualCards : readyCards
            let matches = category == nil && query.isEmpty ? rows : rows.compactMap { card -> Card? in
                if card.primary.group.kind == "collection", card.sources.count > 1 {
                    guard (category == nil || category == PreviewFilterKind.collection.rawValue || isManual),
                          PreviewFilter.matches(card.primary.group, query: query) ||
                          card.sources.contains(where: { PreviewFilter.matches($0.group, query: query) }) else { return nil }
                    return card
                }
                let visible = card.sources.filter {
                    (isManual || category == nil || categories[$0.id] == category || (animation && animatedMovies.contains($0.id)))
                        && PreviewFilter.matches($0.group, query: query)
                }
                guard let first = visible.first else { return nil }
                return isManual ? card : Card(primary: first, sources: visible)
            }
            let buckets = Dictionary(grouping: matches) {
                animation ? PreviewFilterKind.animation.rawValue : (categories[$0.id] ?? "待手动确认")
            }
            return PreviewSectionGrouping.order.compactMap { title in
                buckets[title].map { ResultSection(title: title, cards: $0) }
            }
        }
    }

    // 与扫描完成提示使用相同口径。已命中但需要确认的作品仍显示「待确认」。
    static func recognitionCounts(_ groups: some Collection<PlanGroup>) -> (matched: Int, unmatched: Int) {
        let unmatched = groups.reduce(0) { $0 + ($1.kind == "unmatched" ? 1 : 0) }
        return (groups.count - unmatched, unmatched)
    }

    static func summary(_ groups: [PlanGroup]) -> String {
        let counts = recognitionCounts(groups)
        let matched = "已识别：\(counts.matched)"
        return counts.unmatched == 0 ? matched : matched + "  未识别：\(counts.unmatched)"
    }

    /// 列表路径显示最后两级，完整路径仍供旁白和详情使用。
    static func compactPath(_ path: String) -> String {
        let parts = path.split(separator: "/")
        guard !parts.isEmpty else { return path }
        let prefix = parts.count > 2 ? "…/" : (path.hasPrefix("/") ? "/" : "")
        return prefix + parts.suffix(2).joined(separator: "/")
    }

    struct ScannedFiles: Sendable {
        var count = 0
        var bytes: Int64? = 0

        var sizeLabel: String? {
            bytes.map { $0.formatted(.byteCount(style: .decimal).locale(Locale(identifier: "en_US_POSIX"))) }
        }

        var fileSummary: String {
            "\(count) 个文件" + (sizeLabel.map { " · " + $0.replacingOccurrences(of: " ", with: "\u{00a0}") } ?? "")
        }

        var summary: String { "已扫描 " + fileSummary }

        mutating func record(_ size: Int64?) {
            if size != nil { count += 1 }
            // 云盘目录中 0 也可能是未知大小。没有所有有效字节数就不显示部分总量。
            guard let size, size > 0, let bytes else { self.bytes = nil; return }
            let sum = bytes.addingReportingOverflow(size)
            self.bytes = sum.overflow ? nil : sum.partialValue
        }
    }

    /// 只统计快照中可归到该作品的物理文件，不根据共享目录或原盘目录推算总量。
    private static func scannedFiles(in plan: ScrapePlan) -> [String: ScannedFiles] {
        guard ProviderKind.ofOrNull(plan.provider) != nil,
              let listings = plan.scanListings, !listings.isEmpty else { return [:] }
        let submitted = plan.submittedSourceIds
        let kinds: Set = ["file", "subtitle", "companion", "unmatched"]
        var owners: [String: String] = [:]
        var shared = Set<String>()
        var summaries: [String: ScannedFiles] = [:]
        for action in plan.actions where !action.done && kinds.contains(action.kind) {
            guard let id = action.fileId, !id.isEmpty, !submitted.contains(id) else { continue }
            if let prior = owners.updateValue(action.groupId, forKey: id), prior != action.groupId {
                shared.insert(id)
                summaries[prior, default: ScannedFiles()].bytes = nil
                summaries[action.groupId, default: ScannedFiles()].bytes = nil
            }
        }
        guard !owners.isEmpty else { return [:] }
        var sizes: [String: Int64] = [:]
        for entries in listings.values {
            guard !Task.isCancelled else { return [:] }
            for entry in entries where !entry.isDir && owners[entry.fileId] != nil && !shared.contains(entry.fileId) {
                let existing = sizes[entry.fileId]
                sizes[entry.fileId] = existing == nil || existing == entry.size ? entry.size : 0
            }
        }
        for (id, group) in owners where !shared.contains(id) {
            summaries[group, default: ScannedFiles()].record(sizes[id])
        }
        return summaries.filter { $0.value.count > 0 }
    }

    /// 只为可见的单季、单片卡片补资料。沿用 TMDB 的缓存和同请求合并，不读取云盘。
    enum CardLookup: Hashable, Sendable {
        case season(show: Int, number: Int)
        case movie(Int)

        func load(using client: TmdbClient = .shared) async -> CardMetadata? {
            guard !Task.isCancelled else { return nil }
            switch self {
            case let .season(show, number):
                // 剧集详情已经包含季摘要，不请求逐集数据。
                guard let data = await client.get(path: "/tv/\(show)"), !Task.isCancelled else { return nil }
                return CardMetadata.season(number, from: data)
            case let .movie(id):
                guard let movie = await client.movieDetails(id: id) else { return nil }
                return CardMetadata(name: movie.title, year: movie.year, poster: movie.posterPath)
            }
        }
    }

    struct CardMetadata: Sendable {
        let name: String
        let year: String
        let poster: String?
        var fallbackPoster: String? = nil

        static func season(_ number: Int, from data: Data) -> Self? {
            guard let show = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let seasons = show["seasons"] as? [[String: Any]],
                  let row = seasons.first(where: { $0["season_number"] as? Int == number }) else { return nil }
            let multiple = number > 1 || (show["number_of_seasons"] as? Int ?? 0) > 1
                || seasons.contains { ($0["season_number"] as? Int ?? 0) > 1 }
            let label = (row["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = label.isEmpty || label == "Season \(number)" ? "第\(number)季" : label
            let year = String((row["air_date"] as? String ?? "").prefix(4))
            let showPoster = (show["poster_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let seasonPoster = (row["poster_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return Self(name: multiple ? name : "", year: year.count == 4 && Int(year) != nil ? year : "",
                        poster: multiple ? seasonPoster : showPoster,
                        fallbackPoster: multiple ? showPoster : seasonPoster)
        }
    }

    /// 仅供预览展示，不改写作品识别、归档名称或执行计划。
    struct CardHeading {
        let title: String
        let detail: String
        let amount: (count: Int, unit: String)?
        let poster: String?

        var notePrefix: String { amount != nil && !detail.isEmpty ? detail + " · " : detail }
        var quantity: String? { amount.map { "\($0.count) \($0.unit)" } }
        var note: String { notePrefix + (quantity ?? "") }

        init(title: String, year: String, poster: String?, kind: String,
             info: CardInfo?, metadata: CardMetadata?) {
            var name = title
            var detail = year
            var amount: (count: Int, unit: String)?
            let count = info?.count ?? 0
            if kind == "collection" {
                // 跨目录合并的合集会保留首部电影的年份，不能把它作为整个系列的上映年。
                name = Self.collectionTitle(title)
                if count == 1 {
                    if let movie = metadata, !movie.name.isEmpty { name = movie.name }
                    detail = metadata?.year ?? ""
                } else {
                    detail = "系列"
                    if count > 1 { amount = (count, "部") }
                }
            } else if kind == "tv" {
                if let number = info?.separateSeason {
                    let suffix = number == 0 ? "特别篇" : "第 \(number) 季"
                    if !name.replacingOccurrences(of: " ", with: "").hasSuffix(suffix.replacingOccurrences(of: " ", with: "")) {
                        name += " " + suffix
                    }
                    detail = metadata?.year ?? (number == 1 ? year : "")
                } else if count > 1 {
                    detail = ""
                    amount = (count, "季")
                } else if case let .season(_, number) = info?.lookup {
                    let season = metadata?.name ?? (number > 1 ? "第\(number)季" : "")
                    if !season.isEmpty && !name.hasSuffix(season) {
                        name = season.hasPrefix(name) ? season : name + " " + season
                    }
                    detail = metadata?.year ?? ""
                    if detail.isEmpty && number == 1 { detail = year }
                }
            }
            self.title = name
            self.detail = detail
            self.amount = amount
            self.poster = metadata?.poster.flatMap { $0.isEmpty ? nil : $0 }
                ?? poster.flatMap { $0.isEmpty ? nil : $0 }
                ?? metadata?.fallbackPoster
        }

        private static func collectionTitle(_ title: String) -> String {
            let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
            for suffix in ["（系列）", "(系列)", "系列", " Collection"] where clean.hasSuffix(suffix) {
                let base = clean.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
                if !base.isEmpty { return base }
            }
            return clean
        }
    }

    struct VersionOption: Identifiable, Sendable {
        let work: Work.ID
        let id: String
        let label: String
        let path: String
        let summary: String
        let actions: Set<String>
        let pageID: String
        let videoIDs: Set<String>
        let episodes: Set<Int>
        let season: Int?
        let bytes: Int64?
        var sizeLabel: String? { VersionDisplayLabels.fileSize(bytes) }
        let fileCount: Int
        let canSelect: Bool
        var selected: Bool

        static func options(for work: Work, in plan: ScrapePlan, local: [PlanAction],
                            requireMultiple: Bool = false) -> [Self] {
            var sizes: [String: Int64] = [:]
            for entries in plan.scanListings?.values ?? [:].values {
                for entry in entries where !entry.isDir && entry.size > 0 { sizes[entry.fileId] = entry.size }
            }
            return options(for: work, local: local, sizes: sizes,
                           complement: plan.policySnapshot?.defaults.episodeFileComplement ?? true, requireMultiple: requireMultiple)
        }

        static func multiplePages(in options: [Self]) -> [String: [Self]] {
            Dictionary(grouping: options, by: \.pageID).filter { page, rows in
                guard rows.count > 1 else { return false }
                guard page.hasPrefix("season-") else { return true }
                // 同季分散在不同来源的互补集不需要单独确认。保留来源内已按策略拆开的版本。
                var works = Set<Work.ID>()
                var episodes = Set<Int>()
                for row in rows {
                    if !works.insert(row.work).inserted || !episodes.isDisjoint(with: row.episodes) { return true }
                    episodes.formUnion(row.episodes)
                }
                return false
            }
        }

        static func selectedVideos(in rows: [Self]) -> Set<String> {
            Set(rows.lazy.filter(\.selected).flatMap(\.videoIDs))
        }

        static func recommended(in rows: [Self]) -> Self? {
            rows.filter(\.canSelect).max { lhs, rhs in
                if lhs.episodes.count != rhs.episodes.count { return lhs.episodes.count < rhs.episodes.count }
                return false
            }
        }

        // 将字幕、附属文件和分集素材绑定到原视频。不同版本经常共用同一个季集号。
        static func linked(_ videos: [PlanAction], in local: [PlanAction]) -> [String: String] {
            let byParent = Dictionary(grouping: videos, by: \.parentId)
            var linked: [String: String] = [:]
            for file in videos {
                guard let id = file.fileId else { continue }
                linked["episode-\(file.id)-nfo"] = id
                linked["episode-\(file.id)-thumb"] = id
            }
            for action in local {
                if let id = action.archiveVideoId ?? (action.kind == "file" ? action.fileId : nil) {
                    linked[action.id] = id
                } else if ["subtitle", "companion"].contains(action.kind) {
                    let parent = byParent[action.parentId] ?? []
                    let matches = parent.filter { file in
                        [(action.oldName, file.oldName), (action.newName, file.newName)].contains { pair in
                            ScannerTvAndBdmv.companionSuffix(fileName: pair.0, videoBase: MediaParser.splitNameExt(pair.1).0) != nil
                        }
                    }
                    if let longest = matches.map({ $0.oldName.count }).max() {
                        let owners = matches.filter { $0.oldName.count == longest }
                        if owners.count == 1 { linked[action.id] = owners.first?.fileId }
                    }
                }
            }
            return linked
        }

        static func options(for work: Work, local: [PlanAction], sizes: [String: Int64], complement: Bool,
                            requireMultiple: Bool = false) -> [Self] {
            let videos: [PlanAction]
            let folder = work.group.folderName
            typealias Release = (label: String, page: String, files: [PreviewVersions.File])
            func movieReleases(_ files: [PlanAction], page: String) -> [Release] {
                let items = files.map { PreviewVersions.File(action: $0, releaseDirectory: folder) }
                let versions = PreviewVersions.movieVersions(items)
                if versions.isEmpty { return [(files.first.map { PreviewVersions.extractedLabel($0, folder: folder) } ?? "", page, items)] }
                return versions.map { ($0.label, page, $0.items) }
            }
            let groups: [Release]
            switch work.group.kind {
            case "tv":
                let seasons = PreviewVersions.seasonBuckets(local, folder: folder, grouped: true, complement: complement)
                // 同一来源只在一个页面确有多个版本时才需要勾选行。跨来源时仍要保留单个版本。
                if requireMultiple, !seasons.contains(where: { $0.hasMultiVersion && $0.versions.count > 1 }) { return [] }
                videos = PreviewVersions.videoActions(local)
                groups = seasons.flatMap { season -> [Release] in
                    let page = "season-\(season.season)"
                    if season.versions.count > 1, season.hasMultiVersion {
                        return season.versions.map { ($0.label, page, $0.items) }
                    }
                    let items = season.items.filter { $0.op != "unmatched" }.map { PreviewVersions.File(action: $0, releaseDirectory: folder) }
                    let label = season.items.first.map { PreviewVersions.extractedLabel($0, folder: folder) } ?? ""
                    return [(label, page, items)]
                }
            case "movie":
                videos = PreviewVersions.videoActions(local)
                if requireMultiple && videos.count < 2 { return [] }
                let page = work.group.collectionId != nil ? work.group.tmdbId.map { "movie-tmdb-\($0)" } : nil
                groups = movieReleases(videos, page: page ?? "movie-single")
            case "collection":
                videos = PreviewVersions.videoActions(local)
                groups = CollectionDetailSequence.films(in: work.group, files: videos).flatMap {
                    movieReleases($0.files, page: $0.id)
                }
            default: return []
            }
            if requireMultiple, Set(groups.map(\.page)).count == groups.count { return [] }
            let links = linked(videos, in: local)
            let excluded = Set(work.group.versionExcludedVideos ?? [])
            let directoryMoves = local.filter { $0.isVersionArchiveFolderMove && PlanSelection.executable($0) }
            // 大合集按视频索引操作，不对每一版重复扫描整部作品和所有附属文件。
            var actionIndices: [String: [Int]] = [:]
            var videoIndices: [String: Int] = [:]
            let indexed = groups.count > 3
            if indexed {
                for i in local.indices {
                    if let file = links[local[i].id] { actionIndices[file, default: []].append(i) }
                }
                for i in videos.indices { videoIndices[videos[i].fileId ?? videos[i].id] = i }
            }
            return groups.compactMap { label, page, files in
                guard let first = files.first else { return nil }
                let ids = Set(files.map(\.fileId))
                let relevant: [PlanAction]
                let members: [PlanAction]
                if indexed {
                    relevant = ids.flatMap { actionIndices[$0] ?? [] }.map { local[$0] }
                    members = ids.compactMap { videoIndices[$0] }.sorted().map { videos[$0] }
                } else {
                    relevant = local.filter { links[$0.id].map(ids.contains) == true }
                    members = videos.filter { ids.contains($0.fileId ?? $0.id) }
                }
                let scope = groups.count == 1 ? local : relevant
                let direct = scope.filter { PlanSelection.executable($0) && $0.op != "delete" && $0.kind != "cleanup" }
                let wholeSelected = directoryMoves.contains { move in
                    move.selected && members.contains { video in
                        ids.contains(video.fileId ?? "") && (video.parentId == move.fileId ||
                            (work.group.kind != "collection" && move.fileId == work.group.folderId))
                    }
                }
                var stats = ScannedFiles()
                let scanned = Set(relevant.compactMap(\.fileId)).union(ids)
                for id in scanned { stats.record(sizes[id] ?? 0) }
                var videoStats = ScannedFiles()
                for id in ids { videoStats.record(sizes[id] ?? 0) }
                let subtitle = relevant.contains { $0.kind == "subtitle" }
                let nfo = relevant.contains { ($0.oldName as NSString).pathExtension.lowercased() == "nfo" }
                let note = nfo ? (subtitle ? "含字幕和 NFO" : "含 NFO") : (subtitle ? "含字幕" : "无已识别 NFO")
                let dirs = Set(members.compactMap { $0.fileId == nil ? nil : $0.folderPath })
                let path = dirs.count == 1 ? dirs.first ?? work.path : work.path
                let display = files.count == 1 ? (path as NSString).appendingPathComponent(first.sourceName) : path
                let title = label.isEmpty ? "原始规格" : label.replacingOccurrences(of: "2160p", with: "4K")
                return Self(work: work.id, id: work.id.key + "/" + first.fileId, label: title, path: display,
                            summary: "\(stats.fileSummary) · \(note)", actions: Set(direct.map(\.id)),
                            pageID: page, videoIDs: ids, episodes: Set(members.flatMap { file in
                                guard let episode = file.episode else { return [Int]() }
                                return PreviewVersions.coveredEpisodes(source: file.oldName, target: file.newName,
                                    primary: episode, season: file.season)
                            }), season: members.first?.season, bytes: videoStats.bytes, fileCount: ids.count, canSelect: !direct.isEmpty || !directoryMoves.isEmpty,
                            selected: ids.isDisjoint(with: excluded) && (direct.contains(where: \.selected) || wholeSelected))
            }
        }

        func toggled(in plan: ScrapePlan, options: [Self]) -> ScrapePlan {
            guard canSelect, options.contains(where: { $0.id == id }) else { return plan }
            return Self.applying(in: plan, peers: options.filter { $0.work == work }) {
                $0.id == id ? !selected : $0.selected
            }
        }

        fileprivate static func applying(in plan: ScrapePlan, peers: [Self], choose: (Self) -> Bool) -> ScrapePlan {
            guard let work = peers.first?.work, plan.id == work.plan,
                  let index = plan.groups.firstIndex(where: { $0.id == work.group }) else { return plan }
            let reserved = Set(plan.submittedActionIds ?? [])
            let enabled = peers.filter { $0.canSelect ? choose($0) : $0.selected }
            let added = enabled.filter { !$0.selected }
            let removed = peers.filter { $0.selected && $0.canSelect && !choose($0) }
            guard !added.isEmpty || !removed.isEmpty else { return plan }
            let moved = Set(plan.actions.filter { $0.groupId == work.group && $0.isVersionArchive && $0.op == "move"
                && ($0.done || reserved.contains($0.id)) }.compactMap(\.archiveVideoId))
            let old = Set(plan.groups[index].versionSuspendedActions ?? [])
            let selectedVideos = Set(enabled.flatMap(\.videoIDs))
            let excluded = Set(peers.flatMap(\.videoIDs)).subtracting(selectedVideos)
            var result = plan
            if !removed.isEmpty {
                result = PlanSelection.set(plan: result, ids: Array(Set(removed.flatMap(\.actions)).subtracting(reserved)), on: false)
            }
            if !added.isEmpty {
                result = PlanSelection.set(plan: result, ids: Array(Set(added.flatMap(\.actions)).subtracting(reserved)), on: true)
            }
            let blocked = result.actions.filter {
                $0.groupId == work.group && !$0.done && !reserved.contains($0.id) && !$0.isVersionArchive
                    && ($0.selected || old.contains($0.id) || ($0.isVersionArchiveFolderMove
                        && PlanSelection.executable($0) && !added.isEmpty))
            }
            let whole = blocked.filter {
                $0.isVersionArchiveFolderMove
                    && result.versionArchiveVideos(in: $0, group: work.group).contains {
                        excluded.contains($0.fileId ?? $0.id) || moved.contains($0.fileId ?? $0.id)
                    }
            }
            // Do not restore a whole-folder move once a per-file archive has been submitted.
            let preserve = plan.actions.contains { $0.groupId == work.group && $0.isVersionArchive && ($0.done || reserved.contains($0.id)) }
            var suspend = Set(whole.map(\.id))
            let unsafeParents = excluded.union(moved)
            for action in blocked where action.affectsSourceFolder && !action.isRetentionMove {
                let affected = result.versionArchiveVideos(in: action, group: work.group)
                if affected.contains(where: { unsafeParents.contains($0.fileId ?? $0.id) })
                    || (!excluded.isEmpty && (action.kind == "cleanup" || (action.kind == "folder" && action.op == "move" && affected.isEmpty)))
                    || preserve && old.contains(action.id) {
                    suspend.insert(action.id)
                }
            }
            if enabled.isEmpty {
                let owned = Set(peers.flatMap(\.actions))
                suspend.formUnion(blocked.filter { !owned.contains($0.id) }.map(\.id))
            }
            if !enabled.isEmpty {
                result = PlanSelection.set(plan: result, ids: Array(old.subtracting(suspend)), on: true)
            }
            result = PlanSelection.set(plan: result, ids: Array(suspend), on: false)
            result.groups[index].versionSuspendedActions = suspend.isEmpty ? nil : suspend.sorted()
            for row in added + removed { result.groups[index].confirmedVersionPages?[row.pageID] = nil }
            result.groups[index].versionExcludedVideos = excluded.isEmpty ? nil : excluded.sorted()
            return result.planningVersionArchive(group: work.group, folderMoves: whole, selectedVideos: selectedVideos)
        }

    }

    /// 按作品详情的页面 ID 核对版本。集号相同的不同季、同名的不同电影不能共用选择。
    struct CardVersions: Sendable {
        let options: [VersionOption]
        let multiple: [String: [VersionOption]]
        let confirmed: Set<String>
        // 首次确认后可勾选整部作品。清空某页仍沿用执行引擎的空选择保护。
        var ready: Bool { !confirmed.isEmpty && multiple.values.allSatisfy { $0.contains(where: \.selected) } }
        var canBatch: Bool { multiple.count > 1 && confirmed.count == multiple.count }

        init(_ options: [VersionOption], stamps: [String: String]?) {
            self.options = options
            multiple = VersionOption.multiplePages(in: options)
            confirmed = Set(multiple.compactMap { page, rows in
                guard let stamp = stamps?[page], rows.contains(where: \.selected),
                      DetailVersionReview.selectionStamp(rows) == stamp else { return nil }
                return page
            })
        }

        func confirmedRows(_ page: String) -> [VersionOption] {
            confirmed.contains(page) ? multiple[page] ?? [] : []
        }

        var batchLabel: String {
            let labels = Set(multiple.values.map(Self.selectionLabel))
            return labels.count == 1 ? labels.first ?? "自定义" : "自定义"
        }

        static func selectionLabel(_ rows: [VersionOption]) -> String {
            let selected = rows.filter(\.selected)
            if selected.count == rows.count { return "全部保留" }
            return selected.count == 1 ? selected[0].label : "自定义"
        }

        // 只提供每部都能唯一匹配的规格；同名副本不能按位置跨片匹配。
        var commonLabels: [String] {
            guard canBatch, let first = multiple.values.first else { return [] }
            return first.map(\.label).filter { label in
                multiple.values.allSatisfy { rows in
                    let matches = rows.filter { $0.label == label }
                    return matches.count == 1 && matches[0].canSelect
                }
            }.sorted()
        }

        enum MovieChoice: Sendable {
            case film(page: String, option: String?)
            case batch(label: String?)
        }

        nonisolated func prepareChoice(_ choice: MovieChoice, card: Card, plans: [String: ScrapePlan]) async throws
            -> (edits: [(ScrapePlan, ScrapePlan)], rows: [VersionOption]) {
            try Task.checkCancellation()
            return try choosing(choice, card: card, plans: plans)
        }

        /// 单次更新所有涉及的来源。复用详情页对字幕、素材、目录移动和已提交操作的保护。
        func choosing(_ choice: MovieChoice, card: Card, plans: [String: ScrapePlan]) throws
            -> (edits: [(ScrapePlan, ScrapePlan)], rows: [VersionOption]) {
            let stale = DriveError.invalidInput("版本已变化，请重新核对作品。")
            guard card.primary.group.kind == "movie" || card.primary.group.kind == "collection" else { throw stale }
            let pages: Set<String>
            var desired = Set<String>()
            switch choice {
            case let .film(page, option):
                let rows = confirmedRows(page)
                guard !rows.isEmpty else { throw stale }
                pages = [page]
                desired = Set(rows.filter { option == nil || $0.id == option }.map(\.id))
            case let .batch(label):
                guard canBatch, label.map(commonLabels.contains) ?? true else { throw stale }
                pages = confirmed
                desired = Set(multiple.values.joined().filter { label == nil || $0.label == label }.map(\.id))
            }
            guard !desired.isEmpty else { throw stale }
            if Set(options.lazy.filter { pages.contains($0.pageID) && $0.selected }.map(\.id)) == desired {
                return ([], options)
            }
            var updated = plans
            let byWork = Dictionary(grouping: options, by: \.work)
            for (id, peers) in byWork where peers.contains(where: { pages.contains($0.pageID) }) {
                try Task.checkCancellation()
                guard let plan = updated[id.plan] else { throw stale }
                updated[id.plan] = VersionOption.applying(in: plan, peers: peers) {
                    pages.contains($0.pageID) ? desired.contains($0.id) : $0.selected
                }
            }
            let primary = card.id
            guard var owner = updated[primary.plan], let index = owner.groups.firstIndex(where: { $0.id == primary.group }) else { throw stale }
            // 普通选版仅改变勾选，可复用原规格、字幕绑定和大小。目录归档会重建动作，仍完整核对。
            var direct: [String: Set<String>] = [:]
            var needsRebuild = Set<Work.ID>()
            let affectedPlans = Set(options.lazy.filter { pages.contains($0.pageID) }.map(\.work.plan))
            for planID in affectedPlans {
                guard let plan = updated[planID], let original = plans[planID] else { throw stale }
                direct[planID] = Set(plan.actions.lazy.filter { $0.selected && PlanSelection.executable($0) }.map(\.id))
                for action in original.actions where action.isVersionArchive || action.isVersionArchiveFolderMove {
                    needsRebuild.insert(.init(plan: planID, group: action.groupId))
                }
            }
            let refreshed = card.detailSources.flatMap { source -> [VersionOption] in
                guard let plan = updated[source.id.plan], let group = plan.groups.first(where: { $0.id == source.id.group }),
                      let peers = byWork[source.id] else { return [] }
                guard let selected = direct[plan.id] else { return peers }
                if !needsRebuild.contains(source.id) {
                    let excluded = Set(group.versionExcludedVideos ?? [])
                    return peers.map { row in
                        var copy = row
                        copy.selected = row.videoIDs.isDisjoint(with: excluded) && !row.actions.isDisjoint(with: selected)
                        return copy
                    }
                }
                let work = Work(id: source.id, group: group, root: source.root)
                let local = WorkDetailInput.Source(id: source.id, plan: plan).actions.filter { !$0.done }
                return VersionOption.options(for: work, in: plan, local: local, requireMultiple: card.sources.count == 1)
            }
            let chosen = refreshed.filter { pages.contains($0.pageID) }
            guard Set(chosen.filter(\.selected).map(\.id)) == desired,
                  Set(refreshed.map(\.id)) == Set(options.map(\.id)) else { throw stale }
            for (page, rows) in Dictionary(grouping: chosen, by: \.pageID) {
                guard rows.contains(where: \.selected) else { throw stale }
                owner.groups[index].confirmedVersionPages?[page] = DetailVersionReview.selectionStamp(rows)
            }
            updated[primary.plan] = owner
            let edits = plans.values.compactMap { original -> (ScrapePlan, ScrapePlan)? in
                guard original.id == primary.plan || affectedPlans.contains(original.id),
                      let next = updated[original.id], next != original else { return nil }
                return (original, next)
            }
            return (edits, refreshed)
        }
    }

    static func emptyVersionSelection(in plans: [ScrapePlan], included: Set<Work.ID>?) -> String? {
        let drafts = Dictionary(plans.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard drafts.count == plans.count else { return "整理计划重复，请重新核对" }
        let pending = drafts.mapValues { PreviewVersions.pendingActionsByGroup(in: $0) }
        for card in cards(in: plans) where !card.primary.group.needsManualMatchReview {
            guard card.sources.contains(where: { included?.contains($0.id) ?? true }) else { continue }
            var rows: [VersionOption] = []
            for work in card.sources {
                guard let draft = drafts[work.id.plan] else { continue }
                let local = (pending[work.id.plan]?[work.id.group] ?? []).filter { !$0.done }
                if card.sources.count == 1, !local.contains(where: { $0.kind == "file" && (!$0.selected || !PlanSelection.executable($0)) }) { continue }
                rows += VersionOption.options(for: work, local: local, sizes: [:],
                    complement: draft.policySnapshot?.defaults.episodeFileComplement ?? true,
                    requireMultiple: card.sources.count == 1)
            }
            for page in VersionOption.multiplePages(in: rows).values {
                let applicable = page.filter { included?.contains($0.work) ?? true }
                if !applicable.isEmpty, !applicable.contains(where: \.selected) {
                    return "《\(card.primary.group.title)》请至少选择 1 个版本"
                }
            }
        }
        return nil
    }

    struct VersionCoverage {
        struct Season: Hashable {
            let showID: Int
            let number: Int
        }

        let season: Season
        let title: String
        let available: [Set<Int>]
        let selected: Set<Int>

        func missing(expected: Int?) -> [Int] {
            if let expected, expected > 0 {
                let episodes = Set(1...expected)
                guard available.contains(where: { episodes.isSubset(of: $0) }) else { return [] }
                return episodes.subtracting(selected).sorted()
            }
            // Offline, only report episodes that are actually present in another version.
            guard let longest = available.max(by: { $0.count < $1.count }),
                  longest.min() == 1, longest.max() == longest.count else { return [] }
            return longest.subtracting(selected).sorted()
        }

        static func candidates(in drafts: [ScrapePlan], included: Set<Work.ID>) -> [Self] {
            struct Row {
                let option: VersionOption
                let title: String
            }
            var sources: [Season: [Row]] = [:]
            var alreadyOrganized: [Season: Set<Int>] = [:]
            for draft in drafts {
                let pending = PreviewVersions.pendingActionsByGroup(in: draft)
                for work in PreviewWorkspaceScope.works(in: [draft]) {
                    let group = work.group
                    guard group.kind == "tv", !group.needsManualMatchReview, let show = group.tmdbId else { continue }
                    let local = (pending[group.id] ?? []).filter { !$0.done }
                    let options = VersionOption.options(for: work, local: local, sizes: [:],
                        complement: draft.policySnapshot?.defaults.episodeFileComplement ?? true)
                    for option in options {
                        guard let season = option.season, season > 0, !option.episodes.isEmpty else { continue }
                        sources[Season(showID: show, number: season), default: []].append(.init(option: option, title: group.title))
                    }
                    for file in draft.actions where file.groupId == group.id && file.kind == "file" && file.done &&
                        file.error == nil && (file.op == "move" || file.op == "rename") {
                        guard let season = file.season, let episode = file.episode else { continue }
                        alreadyOrganized[Season(showID: show, number: season), default: []].formUnion(
                            PreviewVersions.coveredEpisodes(source: file.oldName, target: file.newName,
                                                            primary: episode, season: season))
                    }
                }
            }
            return sources.compactMap { season, rows in
                let selected = rows.filter { included.contains($0.option.work) && $0.option.selected }
                guard let first = selected.first, selected.count < rows.count else { return nil }
                let chosen = Set(selected.flatMap { $0.option.episodes }).union(alreadyOrganized[season] ?? [])
                let alternatives = rows.map { $0.option.episodes }
                guard alternatives.contains(where: { !$0.isSubset(of: chosen) }) else { return nil }
                return Self(season: season, title: first.title, available: alternatives, selected: chosen)
            }.sorted { ($0.title, $0.season.number, $0.season.showID) < ($1.title, $1.season.number, $1.season.showID) }
        }
    }

    struct CopyFile: Identifiable, Sendable {
        let id: String
        let work: Work.ID
        let path: String
        let retention: Bool
    }

    struct DuplicateSet: Sendable {
        let ids: [Work.ID]
        let verified: Bool
        var files: [CopyFile] = []
    }

    struct SourceDetail: Sendable {
        let summary: String
        let retention: Bool
    }

    /// 比较的是整份视频清单（含重数），避免同一集相同就把整季标成副本。
    private struct Inventory {
        typealias Key = DuplicateRetentionPlanner.VideoKey
        struct Slot: Hashable {
            let signature: PreviewVersions.SourceSignature
            let size: Int64?
        }
        var ids = Set<String>()
        var contents: [Key: Int] = [:]
        var slots: [Slot: Int] = [:]
        var hashes: [Slot: [Key: Int]] = [:]
        var count = 0
        var complete: Bool { count > 0 && contents.values.reduce(0, +) == count }

        mutating func add(_ action: PlanAction, signature: PreviewVersions.SourceSignature, size: Int64?, key: Key?) {
            count += 1
            guard let id = action.fileId, !id.isEmpty, !action.oldName.isEmpty else { return }
            ids.insert(id)
            let slot = Slot(signature: signature, size: size)
            slots[slot, default: 0] += 1
            if let key {
                contents[key, default: 0] += 1
                hashes[slot, default: [:]][key, default: 0] += 1
            }
        }

        func compare(_ other: Self) -> Bool? {
            guard count > 0, count == other.count, ids.count == count, other.ids.count == count,
                  ids.isDisjoint(with: other.ids) else { return nil }
            if complete && other.complete && contents == other.contents { return true }
            guard slots == other.slots else { return nil }
            for (slot, keys) in hashes {
                guard let peers = other.hashes[slot] else { continue }
                let algorithms = Set(keys.keys.map(\.algorithm) + peers.keys.map(\.algorithm))
                if algorithms.count == 1 {
                    let required = Set(keys.keys).union(peers.keys).reduce(0) {
                        $0 + max(keys[$1, default: 0], peers[$1, default: 0])
                    }
                    if required > slots[slot, default: 0] { return nil }
                }
            }
            return false
        }
    }

    struct CardInfo: Sendable {
        var status: String
        var duplicateSets: [DuplicateSet] = []
        var options: [VersionOption] = []
        var sourceDetails: [Work.ID: SourceDetail] = [:]
        var count: Int = 0
        var multipleVersions = false
        var hasCopies = false
        var unverifiedCopies = false
        var scannedFiles: ScannedFiles?
        var lookup: CardLookup?
        var separateSeason: Int?
    }

    // 用计划快照和分组设置驱动计算。布局切换、滚动和扫描进度均不参与。
    struct CardSource: Equatable, Sendable {
        let plan: ScrapePlan
        let grouped: Bool

        /// Selection changes affect counts and buttons, not the identity or hash
        /// evidence used to classify the card.
        func ignoringSelection() -> Self {
            var copy = plan
            for i in copy.actions.indices { copy.actions[i].selected = false }
            for i in copy.groups.indices where copy.groups[i].versionWorkDeselected != nil ||
                copy.groups[i].confirmedVersionPages != nil {
                copy.groups[i].versionWorkDeselected = nil
                copy.groups[i].confirmedVersionPages = nil
            }
            return Self(plan: copy, grouped: grouped)
        }

        func details() async -> [String: CardInfo] {
            let single = works(in: [plan]).map { Card(primary: $0, sources: [$0]) }
            let result = await Self.details(for: single, in: [self])
            return Dictionary(uniqueKeysWithValues: result.map { ($0.key.group, $0.value) })
        }

        static func details(for cards: [Card], in inputs: [Self], copiesOnly: Bool = false) async -> [Work.ID: CardInfo] {
            guard let grouped = inputs.first?.grouped else { return [:] }
            let combined = Set(cards.flatMap { $0.sources.map(\.id.plan) })
            var actions: [Work.ID: [PlanAction]] = [:]
            var stats: [Work.ID: ScannedFiles] = [:]
            var movies: [Work.ID: PreviewVersions.MoviePreview] = [:]
            var sizes: [String: [String: Int64]] = [:]
            var complements: [String: Bool] = [:]
            var separate = Set<Work.ID>()
            var evidence: [String: [String: DuplicateRetentionPlanner.Video]] = [:]
            for input in inputs {
                guard !Task.isCancelled else { return [:] }
                let plan = input.plan
                complements[plan.id] = plan.policySnapshot?.defaults.episodeFileComplement ?? true
                let pending = PreviewVersions.pendingActionsByGroup(in: plan)
                let inventory = copiesOnly ? [:] : scannedFiles(in: plan)
                let releases = copiesOnly ? [:] : PreviewVersions.moviePreviews(plan: plan, actionsByGroup: pending)
                if combined.contains(plan.id) {
                    evidence[plan.id] = DuplicateRetentionPlanner.verifiedVideos(in: plan)
                    for listing in plan.scanListings?.values ?? [:].values {
                        for entry in listing where !entry.isDir && entry.size > 0 {
                            sizes[plan.id, default: [:]][entry.fileId] = entry.size
                        }
                    }
                }
                for group in plan.groups {
                    let id = Work.ID(plan: plan.id, group: group.id)
                    if group.kind == "tv" && !plan.mergesSeries(for: group) { separate.insert(id) }
                    actions[id] = pending[group.id]
                    stats[id] = inventory[group.id]
                    movies[id] = releases[group.id]
                }
            }
            var result: [Work.ID: CardInfo] = [:]
            for card in cards {
                guard !Task.isCancelled else { return [:] }
                let all = card.sources.flatMap { actions[$0.id] ?? [] }
                let ready = all.contains {
                    $0.selected && PlanSelection.executable($0) && $0.kind != AdaptiveDirectoryPlanner.kindCategoryMkdir
                }
                let group = card.primary.group
                var info = CardInfo(status: group.needsManualMatchReview ? "待确认" : (ready ? "可整理" : "已识别"))
                var files = ScannedFiles()
                var items: [PlanAction] = []
                var versions: [PreviewVersions.File] = []
                var seen = Set<String>()
                var contents = Set<DuplicateRetentionPlanner.VideoKey>()
                var matches: [DuplicateRetentionPlanner.VideoKey: [CopyFile]] = [:]
                var inventories: [Work.ID: Inventory] = [:]
                var similar: [PreviewVersions.SourceSignature: (Work.ID, Int64?, DuplicateRetentionPlanner.VideoKey?)] = [:]
                for source in card.sources {
                    if let count = stats[source.id] {
                        files.count += count.count
                        if let bytes = files.bytes, let value = count.bytes {
                            let sum = bytes.addingReportingOverflow(value)
                            files.bytes = sum.overflow ? nil : sum.partialValue
                        } else { files.bytes = nil }
                    } else { files.bytes = nil }
                    let local = actions[source.id] ?? []
                    var uncertain = Set<String>()
                    var omitted = Set(local.compactMap { $0.duplicateEvidence?.candidate.fileId })
                    if let videos = evidence[source.id.plan] {
                        let files = PreviewVersions.videoActions(local)
                        var inventory = Inventory()
                        var signatures: [String: PreviewVersions.SourceSignature] = [:]
                        for file in files {
                            let id = file.fileId ?? ""
                            if let key = videos[id]?.key {
                                let path = ((file.folderPath ?? source.path) as NSString).appendingPathComponent(file.oldName)
                                matches[key, default: []].append(.init(id: id, work: source.id, path: path, retention: omitted.contains(id)))
                            }
                            if card.sources.count > 1 {
                                let signature = PreviewVersions.SourceSignature(file, folder: source.group.folderName)
                                signatures[id] = signature
                                inventory.add(file, signature: signature, size: sizes[source.id.plan]?[id], key: videos[id]?.key)
                            }
                        }
                        inventories[source.id] = inventory
                        info.sourceDetails[source.id] = SourceDetail(
                            summary: stats[source.id]?.fileSummary ?? "\(files.count) 个视频",
                            retention: !omitted.isEmpty)
                        for file in files {
                            guard let id = file.fileId, !omitted.contains(id) else { continue }
                            if !seen.insert(id).inserted { omitted.insert(id); continue }
                            let key = videos[id]?.key
                            if let key, !contents.insert(key).inserted { omitted.insert(id); continue }
                            // 同名同规格而缺少内容证据时，仅在版本统计中暂不重复计数。
                            guard let signature = signatures[id], !file.oldName.isEmpty else { continue }
                            let size = sizes[source.id.plan]?[id]
                            if let (other, bytes, prior) = similar[signature], other != source.id,
                               (bytes == nil || size == nil || bytes == size),
                               (key == nil || prior == nil || key?.algorithm != prior?.algorithm) {
                                info.unverifiedCopies = true
                                uncertain.insert(id)
                            } else {
                                similar[signature] = (source.id, size, key)
                            }
                        }
                    }
                    if !omitted.isEmpty { info.hasCopies = true }
                    omitted.formUnion(uncertain)
                    items += local.filter { !omitted.contains($0.fileId ?? "") }
                    if group.kind == "movie", let movie = movies[source.id] {
                        versions += movie.files.filter { !omitted.contains($0.fileId) }
                    }
                }
                if files.count > 0 { info.scannedFiles = files }
                let complement = card.sources.allSatisfy { complements[$0.id.plan] != false }
                if !copiesOnly { fill(&info, group: group, items: items, grouped: grouped, complement: complement) }
                if separate.contains(card.id) {
                    let numbers = Set(items.compactMap { group.episodeGroupId == nil ? $0.metadataSeason ?? $0.season : $0.season })
                    if numbers.count == 1 { info.separateSeason = numbers.first }
                }
                if group.kind == "movie" {
                    info.multipleVersions = card.sources.count == 1 && !info.hasCopies
                        ? (movies[card.id]?.versions.count ?? 0) > 1
                        : versions.count > 1 && PreviewVersions.movieVersions(versions).count > 1
                }
                var assigned = Set<Work.ID>()
                for source in card.sources where !assigned.contains(source.id) {
                    guard let first = inventories[source.id] else { continue }
                    var peers = [source.id]
                    var verified = true
                    for item in card.sources where item.id != source.id && !assigned.contains(item.id) {
                        guard let candidate = inventories[item.id], let match = first.compare(candidate),
                              peers.dropFirst().allSatisfy({ inventories[$0]?.compare(candidate) != nil }) else { continue }
                        peers.append(item.id)
                        verified = verified && match
                    }
                    assigned.formUnion(peers)
                    if peers.count > 1 {
                        info.duplicateSets.append(.init(ids: peers, verified: verified))
                        info.status = verified ? "重复待选择" : "疑似重复待核实"
                    }
                }
                // 局部重复只核对相同文件，不能移除另一来源独有的集数或其他版本。
                if info.duplicateSets.isEmpty {
                    let sets = matches.values.filter { $0.count > 1 && Set($0.map(\.id)).count == $0.count }
                    for files in sets.sorted(by: { $0[0].path < $1[0].path }) {
                        info.duplicateSets.append(.init(ids: files.map(\.work), verified: true, files: files))
                        info.status = "重复待选择"
                    }
                }
                if !copiesOnly, grouped, info.duplicateSets.isEmpty, (info.multipleVersions || group.kind == "collection"), !group.needsManualMatchReview {
                    let rows = card.detailSources.flatMap {
                        VersionOption.options(for: $0, local: (actions[$0.id] ?? []).filter { !$0.done },
                            sizes: sizes[$0.id.plan] ?? [:], complement: complements[$0.id.plan] ?? true,
                            requireMultiple: card.sources.count == 1)
                    }
                    if !VersionOption.multiplePages(in: rows).isEmpty {
                        info.multipleVersions = true
                        info.options = rows
                    }
                }
                result[card.id] = info
            }
            return result
        }

        private static func fill(_ info: inout CardInfo, group: PlanGroup, items: [PlanAction], grouped: Bool, complement: Bool) {
            switch group.kind {
            case "tv":
                let seasons = PreviewVersions.seasonBuckets(items, folder: group.folderName, grouped: grouped, complement: complement)
                // 整理策略可能把多季合在一个目标季，统计仍以实际识别的季为准。
                var numbers = Set<Int>()
                for bucket in seasons where bucket.uniqueEpisodes > 0 {
                    for file in bucket.items where file.op != "unmatched" {
                        let number = file.metadataSeason ?? bucket.season
                        if number > 0 { numbers.insert(number) }
                    }
                }
                info.count = numbers.count
                if numbers.count == 1, let number = numbers.first, let show = group.tmdbId, show > 0 {
                    info.lookup = .season(show: show, number: number)
                }
                info.multipleVersions = seasons.contains(where: \.hasMultiVersion)
            case "collection":
                let collection = PreviewVersions.collectionInfo(items, folder: group.folderName)
                info.count = collection.count
                info.multipleVersions = collection.multipleVersions
                info.lookup = collection.singleID.map(CardLookup.movie)
            default:
                break
            }
        }
    }

    static func representedSources(in plans: [ScrapePlan]) -> Set<Scanner.RecognizedWork.Source> {
        var result = Set<Scanner.RecognizedWork.Source>()
        for plan in plans {
            let groups = Set(plan.groups.map(\.id))
            let submitted = Set(plan.submittedActionIds ?? [])
            for group in plan.groups {
                if let folder = group.folderId, let id = group.tmdbId {
                    result.insert(.folder(folder, group.kind, id))
                }
            }
            for action in plan.actions where action.kind == "file" && (groups.contains(action.groupId) || submitted.contains(action.id)) {
                if let file = action.fileId { result.insert(.file(file)) }
            }
        }
        return result
    }
}

/// 1:1 逐行复刻自 Android `PreviewFilter.kt`（166 行）与 `PreviewGrouping.kt`（44 行）：
/// 两排联动筛选（状态：全部/已匹配/未匹配/跳过 × 操作：命名/新建/移动/海报/清理/删除），
/// 单次遍历聚合 `Summary` 缓存所有计数与每组摘要，以及按类型/来源目录分组的中文拼音排序。
public enum PreviewTwoRowFilter {
    public enum Status: String, CaseIterable, Identifiable, Sendable {
        case all = "全部"
        case matched = "已匹配"
        case unmatched = "未匹配"
        case skipped = "跳过"

        public var id: String { rawValue }
        public var label: String { rawValue }
    }

    public struct OpTile: Identifiable, Hashable, Sendable {
        public let key: String
        public let label: String
        public var id: String { key }

        public init(key: String, label: String) {
            self.key = key
            self.label = label
        }
    }

    public static let baseOps: [OpTile] = [
        OpTile(key: "rename", label: "命名"),
        OpTile(key: "mkdir", label: "新建"),
        OpTile(key: "move", label: "移动"),
        OpTile(key: "artwork", label: "海报"),
        OpTile(key: "cleanup", label: "清理"),
    ]
    private static let deleteOp = OpTile(key: "delete", label: "删除")

    public struct State: Hashable, Sendable {
        public var status: Status
        public var op: String?

        public init(status: Status = .all, op: String? = nil) {
            self.status = status
            self.op = op
        }

        public var active: Bool { status != .all || op != nil }
    }

    public struct OpCount: Hashable, Sendable {
        public let selected: Int
        public let total: Int
        public var label: String { "\(selected)/\(total)" }

        public init(selected: Int, total: Int) {
            self.selected = selected
            self.total = total
        }
    }

    public struct GroupAgg: Sendable {
        public var hasActions = false
        public var hasPending = false
        public var matched = 0
        public var exec = 0
        public var execSelected = 0
        public var unmatched = 0
        public var skipped = 0
        public init() {}
    }

    public struct Summary: Sendable {
        private let statusCounts: [Status: Int]
        private let opCounts: [String: OpCount]
        public let tiles: [OpTile]
        public let matchCount: Int
        public let visibleGroupIds: [String]
        public let doneGroupCount: Int
        public let chipText: String?
        private let groups: [String: GroupAgg]

        public init(
            statusCounts: [Status: Int],
            opCounts: [String: OpCount],
            tiles: [OpTile],
            matchCount: Int,
            visibleGroupIds: [String],
            doneGroupCount: Int,
            chipText: String?,
            groups: [String: GroupAgg]
        ) {
            self.statusCounts = statusCounts
            self.opCounts = opCounts
            self.tiles = tiles
            self.matchCount = matchCount
            self.visibleGroupIds = visibleGroupIds
            self.doneGroupCount = doneGroupCount
            self.chipText = chipText
            self.groups = groups
        }

        public func statusCount(_ s: Status) -> Int { statusCounts[s] ?? 0 }
        public func opCount(_ op: String) -> OpCount { opCounts[op] ?? OpCount(selected: 0, total: 0) }

        public func groupSummary(_ groupId: String) -> String {
            guard let g = groups[groupId] else { return "没有操作" }
            if g.exec > 0 { return "\(g.exec) 项 · 已选 \(g.execSelected)" }
            var parts: [String] = []
            if g.unmatched > 0 { parts.append("\(g.unmatched) 个未匹配") }
            if g.skipped > 0 { parts.append("\(g.skipped) 个跳过") }
            return parts.isEmpty ? "没有操作" : parts.joined(separator: " · ")
        }
    }

    public static func opMatches(_ a: PlanAction, op: String) -> Bool {
        guard !a.done, !a.isSurplusEpisode else { return false }
        return op == "cleanup" ? a.kind == "cleanup" : (a.kind != "cleanup" && a.op == op)
    }

    public static func statusOf(_ a: PlanAction) -> Status {
        switch a.op {
        case "unmatched": return .unmatched
        case "skip": return .skipped
        default: return .matched
        }
    }

    public static func opsEnabled(_ s: Status) -> Bool { s == .all || s == .matched }

    public static func selectStatus(_ st: State, _ s: Status) -> State {
        State(status: s, op: opsEnabled(s) ? st.op : nil)
    }

    public static func toggleOp(_ st: State, _ op: String) -> State {
        guard opsEnabled(st.status) else { return st }
        return State(status: st.status, op: st.op == op ? nil : op)
    }

    public static func opLabel(_ op: String) -> String {
        (baseOps + [deleteOp]).first(where: { $0.key == op })?.label ?? op
    }

    public static func aggregate(plan: ScrapePlan, state st: State) -> Summary {
        var statusCounts: [Status: Int] = [.all: 0, .matched: 0, .unmatched: 0, .skipped: 0]
        let allOpKeys = Set((baseOps + [deleteOp]).map(\.key))
        var opTotal: [String: Int] = [:]
        var opSel: [String: Int] = [:]
        var groups: [String: GroupAgg] = [:]
        var match = 0

        for a in plan.actions where !a.isSurplusEpisode {
            var g = groups[a.groupId] ?? GroupAgg()
            g.hasActions = true
            if a.done {
                groups[a.groupId] = g
                continue
            }
            g.hasPending = true
            let s = statusOf(a)
            statusCounts[.all, default: 0] += 1
            statusCounts[s, default: 0] += 1

            let selected = PlanSelection.executable(a) && a.selected
            let key = a.kind == "cleanup" ? "cleanup" : a.op
            if allOpKeys.contains(key) {
                opTotal[key, default: 0] += 1
                if selected { opSel[key, default: 0] += 1 }
            }

            if (st.status == .all || s == st.status) && (st.op == nil || st.op == key) {
                match += 1
                g.matched += 1
                switch s {
                case .matched:
                    g.exec += 1
                    if selected { g.execSelected += 1 }
                case .unmatched: g.unmatched += 1
                case .skipped: g.skipped += 1
                case .all: break
                }
            }
            groups[a.groupId] = g
        }

        let opCounts = Dictionary(uniqueKeysWithValues: allOpKeys.map { k in
            (k, OpCount(selected: opSel[k] ?? 0, total: opTotal[k] ?? 0))
        })
        let tiles = (opTotal["delete"] ?? 0) > 0 ? (baseOps + [deleteOp]) : baseOps

        let orderedGroups: [PlanGroup]
        if st.status == .unmatched {
            orderedGroups = plan.groups.sorted { ($0.kind == "unmatched" ? 0 : 1) < ($1.kind == "unmatched" ? 0 : 1) }
        } else {
            orderedGroups = plan.groups
        }
        let visible = orderedGroups.filter { pg in
            let g = groups[pg.id]
            return !st.active ? (g == nil || g?.hasPending == true) : (g != nil && (g?.matched ?? 0) > 0)
        }.map(\.id)
        let doneCount = plan.groups.filter { pg in
            if let g = groups[pg.id] { return g.hasActions && !g.hasPending }
            return false
        }.count

        var chip: String? = nil
        if st.active {
            var parts: [String] = []
            if st.status != .all { parts.append(st.status.label) }
            if let op = st.op { parts.append(opLabel(op)) }
            chip = "正在筛选：\(parts.joined(separator: " · ")) · \(match) 项"
        }
        return Summary(
            statusCounts: statusCounts,
            opCounts: opCounts,
            tiles: tiles,
            matchCount: match,
            visibleGroupIds: visible,
            doneGroupCount: doneCount,
            chipText: chip,
            groups: groups
        )
    }
}

/// 1:1 复刻自 Android `PreviewGrouping.kt`：按来源目录或影视分类（电影/剧集/综艺/纪录片/演唱会/待手动确认）分区并按简体中文排序。
public enum PreviewSectionGrouping {
    public struct Section: Identifiable, Sendable {
        public let key: String
        public let title: String
        public let groups: [PlanGroup]
        public var id: String { key }
    }

    // 单根目录不需要检查任何操作。多根只为缺少来源标记的作品收集候选路径。
    struct Sources {
        private let roots: [PlanRoot]
        private let byID: [String: PlanRoot]
        private var paths: [String: [String]] = [:]

        init(plan: ScrapePlan, groups: [PlanGroup]) {
            roots = plan.roots
            let index = Dictionary(roots.map { ($0.folderId, $0) }, uniquingKeysWith: { first, _ in first })
            byID = index
            guard roots.count > 1 else { return }
            let missing = Set(groups.lazy.filter { $0.sourceRootId.flatMap { index[$0] } == nil }.map(\.id))
            guard !missing.isEmpty else { return }
            for action in plan.actions where missing.contains(action.groupId) {
                if let id = action.fileId { paths[action.groupId, default: []].append(id) }
                if let parent = action.parentId { paths[action.groupId, default: []].append(parent) }
            }
        }

        func root(for group: PlanGroup) -> PlanRoot? {
            guard roots.count > 1 else { return roots.first }
            if let id = group.sourceRootId, let root = byID[id] { return root }
            let candidates = paths[group.id] ?? []
            return roots.filter { root in
                let prefix = "/" + root.folderId.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
                func matches(_ path: String) -> Bool {
                    path == root.folderId || (root.folderId.hasPrefix("/") && path.hasPrefix(prefix))
                }
                return group.folderId.map(matches) == true || candidates.contains(where: matches)
            }.max { $0.folderId.count < $1.folderId.count }
        }
    }

    public static func source(plan: ScrapePlan, group: PlanGroup) -> PlanRoot? {
        guard plan.roots.count > 1 else { return plan.roots.first }
        return Sources(plan: plan, groups: [group]).root(for: group)
    }

    public static func category(plan: ScrapePlan, group: PlanGroup) -> String {
        category(group, sourceName: source(plan: plan, group: group)?.name ?? "")
    }

    static func category(_ group: PlanGroup, sourceName: String) -> String {
        let kind = PreviewFilter.mediaKind(group, sourceName: sourceName)
        if let kind, kind == .collection || kind == .variety { return kind.rawValue }
        guard let kind, !group.confirmRequired else {
            return "待手动确认"
        }
        if kind == .animation || (kind == .movie && PreviewFilter.isAnimation(group, sourceName: sourceName)) {
            return kind.rawValue
        }
        let combined = "\(group.title) \(sourceName)"
        if combined.contains("纪录片") || combined.localizedCaseInsensitiveContains("documentary") { return "纪录片" }
        if combined.contains("演唱会") || combined.localizedCaseInsensitiveContains("concert") { return "演唱会" }
        if combined.contains("综艺") || combined.localizedCaseInsensitiveContains("variety") { return "综艺" }
        return kind.rawValue
    }

    static let order = ["电影", "剧集", "综艺", "动漫", "合集", "纪录片", "演唱会", "待手动确认"]
    private static let zhLocale = Locale(identifier: "zh_Hans_CN")

    static func ordered(_ a: PlanGroup, _ b: PlanGroup) -> Bool {
        let left = a.title.isEmpty ? a.folderName : a.title
        let right = b.title.isEmpty ? b.folderName : b.title
        let cmp = left.compare(right, options: [], range: nil, locale: zhLocale)
        return cmp == .orderedSame ? a.id < b.id : cmp == .orderedAscending
    }

    public static func sections(plan: ScrapePlan, groups: [PlanGroup], bySource: Bool) -> [Section] {
        let sorted = groups.sorted(by: ordered)
        let sources = Sources(plan: plan, groups: groups)
        if !bySource {
            let byType = Dictionary(grouping: sorted) { category($0, sourceName: sources.root(for: $0)?.name ?? "") }
            return order.compactMap { type in
                byType[type].map { Section(key: "type:\(type)", title: type, groups: $0) }
            }
        }
        let grouped = Dictionary(grouping: sorted) { sources.root(for: $0)?.folderId ?? "" }
        var keys = plan.roots.map(\.folderId)
        if !keys.contains("") { keys.append("") }
        var seen: Set<String> = []
        return keys.filter { seen.insert($0).inserted }.compactMap { k in
            guard let list = grouped[k], !list.isEmpty else { return nil }
            let title = plan.roots.first(where: { $0.folderId == k })?.name ?? "来源目录未记录"
            return Section(key: "source:\(k)", title: title, groups: list)
        }
    }
}

// MARK: - 快捷分类过滤（合并自旧 PreviewFilterAndGrouping.swift）

/// 1:1 复刻自 Android `PreviewFilter.kt` 与 `PreviewGrouping.kt`：
/// 支持预览页按类型/冲突/策略覆盖筛选与关键词搜索，以及影视库分类归组。
public enum PreviewFilterKind: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case movie = "电影"
    case tv = "剧集"
    case variety = "综艺"
    case animation = "动漫"
    case collection = "合集"
    case warning = "需确认"
    case customPolicy = "自定义策略"

    public var id: String { rawValue }
    public static let visibleCases: [PreviewFilterKind] = [.all, .movie, .tv, .variety, .animation, .collection]
}

public enum PreviewFilter {
    private static let animationFolders: Set<String> = ["动漫", "动画", "番剧", "动画剧集", "动画电影", "anime", "animation"]

    static func isAnimation(_ group: PlanGroup, sourceName: String = "") -> Bool {
        guard group.kind == "tv" || group.kind == "movie" else { return false }
        guard group.genreIds.isEmpty else { return group.genreIds.contains(16) }
        let folders = [group.folderName, sourceName] + (group.folderPath?.split(separator: "/").map(String.init) ?? [])
        return folders.contains { animationFolders.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
    }

    static func mediaKind(_ group: PlanGroup, sourceName: String = "") -> PreviewFilterKind? {
        switch group.kind {
        case "movie": return .movie
        case "collection": return .collection
        case "tv":
            if isAnimation(group, sourceName: sourceName) { return .animation }
            if isVariety(group, sourceName: sourceName) { return .variety }
            return .tv
        default: return nil
        }
    }

    public static func isVariety(_ group: PlanGroup, sourceName: String = "") -> Bool {
        guard group.kind == "tv" else { return false }
        let name = "\(group.title) \(group.folderName) \(sourceName)"
        return isVariety(genreIds: group.genreIds, name: name)
    }

    static func isVariety(genreIds: [Int] = [], name: String) -> Bool {
        genreIds.contains(10764) || genreIds.contains(10767)
            || name.contains("综艺") || name.localizedCaseInsensitiveContains("variety")
    }

    public static func apply(
        groups: [PlanGroup],
        kind: PreviewFilterKind,
        query: String,
        plan: ScrapePlan? = nil
    ) -> [PlanGroup] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return groups.filter { g in
            let sourceName = plan.flatMap { PreviewSectionGrouping.source(plan: $0, group: g)?.name } ?? ""
            let kindOk: Bool
            switch kind {
            case .all: kindOk = true
            case .movie, .tv, .variety, .collection:
                kindOk = mediaKind(g, sourceName: sourceName) == kind
            case .animation: kindOk = isAnimation(g, sourceName: sourceName)
            case .warning: kindOk = (g.warn != nil && !(g.warn ?? "").isEmpty) || g.kind == "unmatched"
            case .customPolicy: kindOk = FilmOverride(g.policyOverride).policy != nil
            }
            return kindOk && matches(g, query: q)
        }
    }

    static func matches(_ g: PlanGroup, query: String) -> Bool {
        query.isEmpty || g.title.lowercased().contains(query) || g.folderName.lowercased().contains(query)
            || g.year.contains(query) || (g.tmdbId.map { String($0).contains(query) } ?? false)
    }
}

public enum PreviewGrouping {
    public static func category(for group: PlanGroup) -> String {
        PreviewFilter.mediaKind(group)?.rawValue ?? "待确认"
    }

    public static func groupedByCategory(_ groups: [PlanGroup]) -> [(category: String, items: [PlanGroup])] {
        let order = PreviewFilterKind.visibleCases.dropFirst().map(\.rawValue) + ["待确认"]
        let dict = Dictionary(grouping: groups, by: category(for:))
        return order.compactMap { cat in
            guard let list = dict[cat], !list.isEmpty else { return nil }
            return (cat, list)
        }
    }
}

/// 重建计划时，先还原由版本选择暂停的操作。只有版本清单相同才回放选择，
/// 包括显式全不选。操作 ID 会随重规划改变，比较的是视频归属、参数和季集。
struct VersionSelectionReplay {
    private typealias Option = PreviewWorkspaceScope.VersionOption
    private struct Membership: Hashable {
        let page: String
        let label: String
        let files: Set<String>
        let episodes: Set<Int>

        init(_ row: Option) {
            page = row.pageID
            label = row.label
            files = row.videoIDs
            episodes = row.episodes
        }
    }
    private struct Choice {
        let members: Set<Membership>
        let selected: Set<Membership>
        let stamps: [String: String]?
        let deselected: Bool?
    }

    private var choices: [Set<String>: Choice] = [:]
    private(set) var baseline: ScrapePlan

    init(_ plan: ScrapePlan, groups: Set<String>? = nil) {
        baseline = plan
        for group in plan.groups where groups?.contains(group.id) ?? true {
            guard group.versionExcludedVideos?.isEmpty == false || group.confirmedVersionPages?.isEmpty == false,
                  !group.needsManualMatchReview else { continue }
            let options = Self.options(in: plan, group: group)
            let files = Set(options.flatMap(\.videoIDs))
            guard !files.isEmpty else { continue }
            choices[files] = Choice(members: Set(options.map(Membership.init)),
                                    selected: Set(options.filter(\.selected).map(Membership.init)),
                                    stamps: group.confirmedVersionPages, deselected: group.versionWorkDeselected)
            let excluded = Set(group.versionExcludedVideos ?? [])
            baseline = Option.applying(in: baseline, peers: options) {
                $0.selected || $0.videoIDs.isSubset(of: excluded)
            }
            if let i = baseline.groups.firstIndex(where: { $0.id == group.id }) {
                baseline.groups[i].confirmedVersionPages = nil
            }
        }
    }

    func restoring(in fresh: ScrapePlan) -> ScrapePlan {
        guard !choices.isEmpty else { return fresh }
        var result = fresh
        let pending = PreviewVersions.pendingActionsByGroup(in: fresh)
        for (index, group) in fresh.groups.enumerated() where !group.needsManualMatchReview {
            let files = Set((pending[group.id] ?? []).filter { $0.kind == "file" && !$0.done }.compactMap(\.fileId))
            guard let choice = choices[files] else { continue }
            let rows = Self.options(in: result, group: group)
            guard Set(rows.map(Membership.init)) == choice.members else { continue }
            result = Option.applying(in: result, peers: rows) { choice.selected.contains(Membership($0)) }
            result.groups[index].confirmedVersionPages = choice.stamps
            result.groups[index].versionWorkDeselected = choice.deselected
        }
        return result
    }

    private static func options(in plan: ScrapePlan, group: PlanGroup) -> [Option] {
        let id = PreviewWorkspaceScope.Work.ID(plan: plan.id, group: group.id)
        let work = PreviewWorkspaceScope.Work(id: id, group: group, root: plan.roots.first?.name)
        let pending = WorkDetailInput.Source(id: id, plan: plan).actions.filter { !$0.done }
        return Option.options(for: work, local: pending, sizes: [:],
                              complement: plan.policySnapshot?.defaults.episodeFileComplement ?? true)
    }
}

/// 从当前页的计划操作生成只读展示数据。确认只保存摘要，不保存另一份勾选列表。
struct DetailVersionReview: Sendable {
    typealias Option = PreviewWorkspaceScope.VersionOption
    struct Row: Identifiable, Sendable {
        let option: Option
        let title: String
        let episodeRange: String?
        var id: String { option.id }
    }

    let rows: [Row]
    let shared: String
    let recommendation: String?
    let fileCount: Int
    let size: String
    let hasOverlap: Bool
    let stamp: String
    var selected: [Row] { rows.filter { $0.option.selected } }
    func visibleRows(expanded: Bool, confirmed: Bool) -> [Row] {
        expanded && !confirmed ? rows : selected
    }
    var canConfirm: Bool { fileCount > 0 }
    var summary: String { "已选 \(selected.count) 个版本 · \(fileCount) 个文件 · \(size)" }

    init(_ options: [Option]) {
        let recommended = Option.recommended(in: options)?.id
        recommendation = recommended
        let ordered = options.filter { $0.id == recommended } + options.filter { $0.id != recommended }
        let labels = ordered.map { row in
            row.label.components(separatedBy: " · ").filter {
                !($0.hasPrefix("副本 ") && Int($0.dropFirst(3)) != nil)
            }.joined(separator: " · ")
        }
        let display = VersionDisplayLabels(labels)
        shared = display.shared.isEmpty ? "未识别到共有参数" : "各版本共有 · " + display.shared.joined(separator: " · ")
        rows = zip(ordered, labels).map { option, label in
            let directory = option.fileCount == 1 ? (option.path as NSString).deletingLastPathComponent : option.path
            let rates = ["高码", "普码"].filter { directory.contains($0) }
            var title = display.differences(label)
            if rates.count == 1, !title.contains(rates[0]) { title += " · " + rates[0] }
            return Row(option: option, title: title, episodeRange: Self.range(option.episodes))
        }
        var seen: [Int: Set<Int>] = [:]
        var overlap = false
        var stats = PreviewWorkspaceScope.ScannedFiles()
        for row in ordered {
            guard row.selected else { continue }
            stats.record(row.bytes)
            if let season = row.season {
                if !seen[season, default: []].isDisjoint(with: row.episodes) { overlap = true }
                seen[season, default: []].formUnion(row.episodes)
            }
        }
        fileCount = Option.selectedVideos(in: ordered).count
        size = VersionDisplayLabels.fileSize(stats.bytes) ?? "大小未知"
        hasOverlap = overlap
        stamp = Self.digest(ordered)
    }

    // 识别结果只需核对确认摘要，不创建详情行、不拆分规格和格式化路径。
    static func selectionStamp(_ options: [Option]) -> String {
        let recommended = Option.recommended(in: options)?.id
        return digest(options.filter { $0.id == recommended } + options.filter { $0.id != recommended })
    }

    private static func digest(_ ordered: [Option]) -> String {
        var data = Data()
        for row in ordered {
            // 长度分隔，避免路径或 ID 中的分隔符导致确认状态串用。
            let fields = [row.pageID, row.label, row.path, row.selected ? "1" : "0",
                          String(row.bytes ?? -1), String(row.videoIDs.count)] + row.videoIDs.sorted()
                + row.episodes.sorted().map(String.init)
            for field in fields {
                data.append(contentsOf: "\(field.utf8.count):\(field)".utf8)
            }
        }
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    private static func range(_ episodes: Set<Int>) -> String? {
        let sorted = episodes.sorted()
        guard let first = sorted.first else { return nil }
        var start = first, end = first
        var parts: [String] = []
        for value in sorted.dropFirst() {
            if value - 1 != end {
                parts.append(start == end ? "\(start)" : "\(start)–\(end)")
                start = value
            }
            end = value
        }
        parts.append(start == end ? "\(start)" : "\(start)–\(end)")
        return "第 " + parts.joined(separator: "、") + " 集"
    }
}

/// 与分集、版本共用一次后台快照。树按实际目标季构建，不能用 TMDB 播出季替换用户选的集序。
struct DetailFolderPlan: Sendable {
    struct Row: Identifiable, Sendable {
        let id: String
        let name: String
        let detail: String
        let highlighted: Bool
    }

    let title: String
    let name: String
    let originals: String
    let rows: [Row]

    init(group: PlanGroup, sources: [PlanGroup], actions: [PlanAction], pages: [DetailPage],
         account: String, showManagedArchive: Bool) {
        var seen = Set<String>()
        originals = sources.flatMap { [$0.folderName] + ($0.mergedTVRoots ?? []).map(\.name) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: "、")
        if group.kind == "collection" {
            let collection = actions.first { $0.op == "mkdir" && $0.mediaKind == "collection" && $0.selected && PlanSelection.executable($0) }
            name = collection?.newName ?? group.title
            title = collection == nil ? "各部独立整理" : "将归入电影合集"
            let folders = Dictionary(grouping: sources, by: \.tmdbId)
            rows = pages.map { page in
                let member = folders[page.movieTmdbId]?.first
                let label = member?.folderNewName ?? member?.folderName ?? page.folderName ?? page.headerTitle
                return Row(id: page.id, name: label.isEmpty ? page.headerTitle : label,
                           detail: "\(page.episodes.count) 个文件", highlighted: collection != nil)
            }
            return
        }

        let rename = LibraryDestination.selectedFolderRename(for: group, actions: actions)
        let folder = rename?.newName ?? group.folderName
        guard group.kind == "tv" else {
            title = "作品目录"
            name = folder.isEmpty ? group.title : folder
            rows = []
            return
        }
        let moves = actions.filter {
            showManagedArchive && $0.archiveTargetAccountId == account && $0.op == "move" &&
                ($0.archiveVideoId != nil && $0.kind == "file" ||
                 $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && $0.season != nil) &&
                $0.selected && PlanSelection.executable($0)
        }
        let destination = moves.first?.destLabel.map { path -> String in
            let leaf = DrivePaths.nameOf(path)
            return ScannerTreeEngine.seasonOfDir(leaf) == nil ? leaf : DrivePaths.nameOf(DrivePaths.parentOf(path))
        }
        let existing = moves.isEmpty ? nil : group.archivedSeasonFolders
        name = destination ?? (folder.isEmpty ? group.title : folder)
        if existing != nil { title = "将合并到已有剧集" }
        else if group.mergedTVRoots?.isEmpty == false { title = "将合并为同一剧集" }
        else { title = "剧集目录" }
        var seasons: [Int: Row] = [:]
        for (number, label) in existing ?? [:] {
            seasons[number] = Row(id: "season-\(number)", name: label, detail: "已有", highlighted: false)
        }
        let additions = Dictionary(grouping: moves, by: \.season)
        for page in pages {
            guard let season = page.seasonNumber else { continue }
            let local = additions[season] ?? []
            let count = local.contains { $0.kind == "file" } ? local.count : page.episodes.count
            let description = local.isEmpty ? "\(count) 个文件" : "新增 \(count) 个文件"
            seasons[season] = Row(id: page.id, name: existing?[season] ?? page.folderName ?? page.tabTitle,
                                  detail: local.isEmpty && existing?[season] != nil ? "已有" : description,
                                  highlighted: !local.isEmpty)
        }
        rows = seasons.sorted { $0.key < $1.key }.map(\.value)
    }
}

/// 只随计划内容变化。海报、TMDB 回填和滚动都不参与版本分组。
struct WorkDetailInput: Equatable, Sendable {
    struct Source: Equatable, Sendable {
        let id: PreviewWorkspaceScope.Work.ID
        let plan: ScrapePlan

        var actions: [PlanAction] {
            let submitted = Set(plan.submittedActionIds ?? [])
            return plan.actions.filter { $0.groupId == id.group && !$0.isSurplusEpisode && !submitted.contains($0.id) }
        }
    }

    let primary: Source
    let related: [Source]
    let group: PlanGroup
    let imageQuality: ImageQualityOption
    let posterURL: String?
    var showManagedArchive = true

    /// 素材和分集请求只随计划变化。在后台整理一次，滑动和图片回填时直接取值。
    struct BaseAssets: Sendable {
        private(set) var incremental = false
        private(set) var hasMainArtwork = false
        private(set) var poster: PlanAction?
        private(set) var nfo: PlanAction?
        private(set) var clearlogo: PlanAction?
        private(set) var fanart: [PlanAction] = []

        init(_ actions: [PlanAction]) {
            for action in actions {
                if action.archiveVideoId != nil { incremental = true }
                guard action.op == "artwork" else { continue }
                if action.season == nil { hasMainArtwork = true }
                guard action.enabled else { continue }
                switch action.kind {
                case "movie_nfo", "tvshow_nfo":
                    if nfo == nil { nfo = action }
                case "clearlogo":
                    if clearlogo == nil { clearlogo = action }
                case "image" where action.season == nil && action.episode == nil:
                    let name = action.newName.lowercased()
                    if poster == nil && name.contains("poster") { poster = action }
                    if name.hasPrefix("fanart") || name.hasPrefix("backdrop") { fanart.append(action) }
                default: break
                }
            }
        }
    }

    struct Snapshot: Sendable {
        let folderPlan: DetailFolderPlan
        let collectionArchive: LibraryDestination.CollectionArchivePreview?
        let input: WorkDetailInput
        let actions: [PlanAction]
        let fileCount: Int
        let pages: [DetailPage]
        let pageIDs: [String]
        let tabs: [WorkPageTab]
        let requests: [[Int: Set<Int>]]
        let assets: BaseAssets
        let versions: [PreviewWorkspaceScope.VersionOption]
        let reviews: [String: DetailVersionReview]
        let selectedFileCount: Int

        func needsVersionSelection(for page: String) -> Bool {
            reviews[page]?.canConfirm == false
        }
    }

    // 从 SwiftUI .task 调用，非隔离异步函数在通用执行器处理值类型快照。
    nonisolated func prepare() async -> Snapshot? {
        var display: [PlanAction] = []
        var sourceGroups: [PlanGroup] = []
        var versions: [PreviewWorkspaceScope.VersionOption] = []
        var primaryCount = 0
        for source in [primary] + related {
            guard !Task.isCancelled else { return nil }
            let local = source.actions
            if source.id == primary.id {
                display = local
                primaryCount = local.count
            } else if group.kind == "collection" {
                for var action in local {
                    action.groupId = group.id
                    display.append(action)
                }
            } else {
                display += local
            }
            let plan = source.plan
            guard let g = plan.groups.first(where: { $0.id == source.id.group }) else { continue }
            sourceGroups.append(g)
            guard !g.needsManualMatchReview else { continue }
            let work = PreviewWorkspaceScope.Work(id: source.id, group: g, root: plan.roots.first?.name)
            let pending = local.contains(where: \.done) ? local.filter { !$0.done } : local
            versions += PreviewWorkspaceScope.VersionOption.options(for: work, in: plan, local: pending,
                                                                     requireMultiple: related.isEmpty)
        }
        guard !Task.isCancelled else { return nil }
        let multiple = PreviewWorkspaceScope.VersionOption.multiplePages(in: versions)
        let reviews = multiple.mapValues(DetailVersionReview.init)
        let selected = PreviewWorkspaceScope.VersionOption.selectedVideos(in: versions)
        // 先保留完整的来源、分页和可选项，只从明细排除未选版本。改名与移动共用同一视频 ID。
        let hidden = Set(multiple.values.joined().flatMap(\.videoIDs)).subtracting(selected)
        if AppSettings.shared.preloadArtwork {
            display = await ArtworkFetcher.shared.previewActions(display, quality: imageQuality)
            guard !Task.isCancelled else { return nil }
        }
        let pages = buildPages(for: group, actions: display, hidden: hidden, hasReviews: !reviews.isEmpty)
        let count = Set(display.lazy.filter { $0.kind == "file" }.map { $0.fileId ?? $0.id }).count
        let actions = group.kind == "collection" || related.isEmpty ? display : Array(display.prefix(primaryCount))
        let selectedCount: Int
        if versions.isEmpty {
            selectedCount = display.contains { $0.selected && PlanSelection.executable($0) } ? count : 0
        } else {
            selectedCount = selected.count
        }
        let folderPlan = DetailFolderPlan(group: group, sources: sourceGroups, actions: actions, pages: pages,
                                          account: primary.plan.accountId, showManagedArchive: showManagedArchive)
        let archive = LibraryDestination.collectionArchivePreview(for: group, actions: actions, accountId: primary.plan.accountId,
            showManagedArchive: showManagedArchive, movieIDs: Set(pages.compactMap(\.movieTmdbId)))
        return Snapshot(folderPlan: folderPlan, collectionArchive: archive, input: self, actions: actions,
                        fileCount: count, pages: pages, pageIDs: pages.map(\.id),
                        tabs: pages.map { page in
                            WorkPageTab(label: page.tabTitle, episodes: group.kind == "tv" ? page.episodeCount : nil,
                                        versionCount: reviews[page.id]?.rows.count ?? 0)
                        },
                        requests: group.kind == "tv" ? pages.map(\.metadataRequests) : [],
                        assets: BaseAssets(actions), versions: versions, reviews: reviews, selectedFileCount: selectedCount)
    }

    private func buildPages(for g: PlanGroup, actions: [PlanAction], hidden: Set<String>, hasReviews: Bool) -> [DetailPage] {
        let assets = EpisodeAssets(actions, hidden: hidden)
        func visibleItem(_ action: PlanAction) -> DetailEpisodeItem? {
            guard !hidden.contains(action.fileId ?? action.id) else { return nil }
            return makeEpisodeItem(from: action, assets: assets)
        }
        if g.kind == "unmatched" {
            let files = actions.filter { $0.kind == "file" && $0.op == "unmatched" }
            return [DetailPage(id: "unmatched", tabTitle: "待识别文件", headerTitle: g.title,
                seasonNumber: nil, movieTmdbId: nil, folderName: nil, posterFileName: nil, posterUrl: nil,
                nfoFileName: nil, episodes: files.map { makeEpisodeItem(from: $0, assets: assets) })]
        }
        // 按 fileId 去重合并 rename + move，优先保留 rename 的新旧文件名
        var mergedFiles: [String: PlanAction] = [:]
        var fileOrder: [String] = []
        for a in actions where a.kind == "file" && (a.op == "rename" || a.op == "move" || a.op == "skip") {
            let key = a.fileId ?? a.id
            if let existing = mergedFiles[key] {
                if (existing.op != "rename" && a.op == "rename") || (existing.op == "move" && a.op == "skip") {
                    mergedFiles[key] = a
                }
            } else {
                mergedFiles[key] = a
                fileOrder.append(key)
            }
        }
        let uniqueFiles = fileOrder.compactMap { mergedFiles[$0] }

        if g.kind == "tv" {
            var seasonSet = Set<Int>()
            for a in actions {
                if let s = a.season { seasonSet.insert(s) }
            }
            // 旧计划可能只在文件名中保留季号。与可整理卡的版本页面使用相同的季号。
            var inferred: [Int: Int] = [:]
            if hasReviews {
                for (index, file) in uniqueFiles.enumerated() where file.season == nil {
                    let name = file.oldName.isEmpty ? file.newName : file.oldName
                    let season = MediaParser.parse(name, folderHint: g.folderName).season ?? 1
                    seasonSet.insert(season)
                    inferred[index] = season
                }
            }
            let sortedSeasons = seasonSet.sorted()
            if sortedSeasons.isEmpty {
                let eps = uniqueFiles.compactMap(visibleItem)
                return [DetailPage(
                    id: "tv-all",
                    tabTitle: "全部文件",
                    headerTitle: g.title.isEmpty ? g.folderName : g.title,
                    seasonNumber: nil,
                    movieTmdbId: nil,
                    folderName: g.folderNewName ?? g.folderName,
                    posterFileName: "poster.jpg",
                    posterUrl: posterURL,
                    nfoFileName: "tvshow.nfo",
                    episodes: eps
                )]
            }

            let bySeason = Dictionary(grouping: uniqueFiles.indices) { uniqueFiles[$0].season ?? inferred[$0] ?? 1 }
            let incremental = actions.contains { $0.archiveVideoId != nil }
            return sortedSeasons.map { s in
                let tabTitle = s == 0 ? "特别篇" : "第 \(s) 季"
                let incrementalPath = actions.first { $0.archiveVideoId != nil && $0.kind == "file" && $0.op == "move" && $0.season == s }?.destLabel
                let folderName = incrementalPath.map { DrivePaths.nameOf($0) } ?? (g.standaloneSeason == s
                    ? (LibraryDestination.selectedFolderRename(for: g, actions: actions)?.newName ?? g.folderName)
                    : StandardNaming.seasonDirName(s))
                let seasonPosterAct = actions.first {
                    $0.op == "artwork" && $0.kind == "image" && $0.season == s && $0.episode == nil
                    && $0.newName.lowercased().contains("poster")
                }
                let seasonFiles = (bySeason[s] ?? [])
                    .sorted { (uniqueFiles[$0].episode ?? 0) < (uniqueFiles[$1].episode ?? 0) }
                let eps = seasonFiles.compactMap { visibleItem(uniqueFiles[$0]) }
                let posterFile = seasonPosterAct?.newName ?? (s == 0 ? "season-specials-poster.jpg" : String(format: "season%02d-poster.jpg", s))
                return DetailPage(
                    id: "season-\(s)",
                    tabTitle: tabTitle,
                    headerTitle: tabTitle,
                    seasonNumber: s,
                    movieTmdbId: nil,
                    folderName: folderName,
                    posterFileName: g.standaloneSeason == nil && !incremental ? posterFile : seasonPosterAct?.newName,
                    posterUrl: seasonPosterAct?.pendingArtworkURL(quality: imageQuality),
                    nfoFileName: nil,
                    episodes: eps
                )
            }
        }

        // 同一组显示用影片身份同时喂给海报、选择条和左右滑动；不影响计划动作顺序。
        if g.kind == "collection" {
            let films = CollectionDetailSequence.films(in: g, files: uniqueFiles)
            if !films.isEmpty {
                return films.enumerated().map { idx, film in
                    let first = film.files.first
                    let mid = film.tmdbId
                    let posterAct = mid.flatMap { id in
                        actions.first {
                            $0.op == "artwork" && $0.kind == "image" && $0.tmdbId == id
                                && $0.newName.lowercased().contains("poster")
                        }
                    }
                    let nfoAct = mid.flatMap { id in
                        actions.first { $0.op == "artwork" && $0.kind == "movie_nfo" && $0.tmdbId == id }
                    }
                    let tabTitle = film.tabTitle(at: idx)
                    let title = film.title ?? first?.destLabel ?? tabTitle
                    return DetailPage(
                        id: film.id,
                        tabTitle: tabTitle,
                        headerTitle: title,
                        seasonNumber: nil,
                        movieTmdbId: mid,
                        folderName: actions.first { $0.kind == "folder" && $0.mediaKind == "movie" && $0.tmdbId == mid
                            && ["mkdir", "rename", "skip"].contains($0.op) && $0.enabled }?.newName
                            ?? first?.destLabel ?? g.folderNewName ?? g.folderName,
                        posterFileName: posterAct?.newName ?? "poster.jpg",
                        posterUrl: posterAct?.pendingArtworkURL(quality: imageQuality),
                        nfoFileName: nfoAct?.newName ?? "movie.nfo",
                        episodes: film.files.compactMap(visibleItem)
                    )
                }
            }
        }

        // 单部电影
        let eps = uniqueFiles.compactMap(visibleItem)
        return [DetailPage(
            id: g.collectionId != nil ? (g.tmdbId.map { "movie-tmdb-\($0)" } ?? "movie-single") : "movie-single",
            tabTitle: "电影详情",
            headerTitle: g.title.isEmpty ? g.folderName : g.title,
            seasonNumber: nil,
            movieTmdbId: g.tmdbId,
            folderName: g.folderNewName ?? g.folderName,
            posterFileName: "poster.jpg",
            posterUrl: posterURL,
            nfoFileName: "movie.nfo",
            episodes: eps
        )]
    }

    // 保持原先 first 的匹配顺序，多版本共用季集号时不让后面的素材覆盖前面的。
    private struct EpisodeAssets {
        struct Slot: Hashable {
            let season: Int?
            let episode: Int?
            init(_ action: PlanAction) {
                season = action.season
                episode = action.episode
            }
        }
        var nfo: [Slot: String] = [:]
        var thumbs: [Slot: PlanAction] = [:]
        init(_ actions: [PlanAction], hidden: Set<String>) {
            var omitted = Set<String>()
            if !hidden.isEmpty {
                for file in actions where file.kind == "file" && hidden.contains(file.fileId ?? file.id) {
                    omitted.insert("episode-\(file.id)-nfo")
                    omitted.insert("episode-\(file.id)-thumb")
                }
            }
            for action in actions where action.op == "artwork" {
                guard !omitted.contains(action.id), action.archiveVideoId.map(hidden.contains) != true else { continue }
                let key = Slot(action)
                if action.kind == "episode_nfo", nfo[key] == nil { nfo[key] = action.newName }
                if action.kind == "image", thumbs[key] == nil { thumbs[key] = action }
            }
        }
    }

    private func makeEpisodeItem(from fileAct: PlanAction, assets: EpisodeAssets) -> DetailEpisodeItem {
        var sourceName = fileAct.oldName
        if fileAct.op == "move", fileAct.episode != nil {
            // 移动动作的 oldName 可能已是改名后的名称。
            sourceName = fileAct.parentId.flatMap { parent in
                primary.plan.scanListings?[parent]?.first(where: { $0.fileId == fileAct.fileId })?.fileName
            } ?? ""
        }
        let keepsOriginal = fileAct.episode != nil && fileAct.op == "rename" && !fileAct.done
            && (!fileAct.selected || !PlanSelection.executable(fileAct))
        let newName = fileAct.newName.isEmpty || keepsOriginal ? fileAct.oldName : fileAct.newName
        let stem = MediaParser.splitNameExt(newName).0
        let slot = EpisodeAssets.Slot(fileAct)
        let epThumbAct = assets.thumbs[slot]
        return DetailEpisodeItem(
            id: fileAct.id,
            archiveSkipReason: fileAct.archiveVideoId != nil ? fileAct.blocked : nil,
            season: fileAct.season,
            episode: fileAct.episode,
            metadataSeason: fileAct.metadataSeason ?? fileAct.season,
            metadataEpisode: fileAct.metadataEpisode ?? fileAct.episode,
            newFileName: newName,
            oldFileName: sourceName,
            episodeNfoFileName: assets.nfo[slot] ?? "\(stem).nfo",
            episodeThumbFileName: epThumbAct?.newName ?? "\(stem)-thumb.jpg",
            thumbUrl: epThumbAct?.pendingArtworkURL(quality: imageQuality)
        )
    }

}

/// 只存展示信息。详情与作品卡各自保留原有的当前页和版本选择。
struct WorkPageTab: Sendable {
    let label: String
    let episodes: Int?
    let versionCount: Int

    func menuTitle(movieTitle: String? = nil) -> String {
        var text = label
        if let episodes {
            text += " · \(episodes) 集"
        } else if let movieTitle, !movieTitle.isEmpty, movieTitle != label {
            text += " · \(movieTitle)"
        }
        if versionCount > 1 { text += " · \(versionCount) 版" }
        return text
    }
}

struct DetailPage: Identifiable, Sendable {
    let id: String
    let tabTitle: String
    let headerTitle: String
    let seasonNumber: Int?
    let movieTmdbId: Int?
    let folderName: String?
    let posterFileName: String?
    let posterUrl: String?
    let nfoFileName: String?
    let episodes: [DetailEpisodeItem]

    var episodeCount: Int {
        let numbers = Set(episodes.compactMap(\.episode))
        return numbers.isEmpty ? episodes.count : numbers.count
    }

    // 同集的多个版本必须一同出现，不能把第二个版本当成下一集。
    var firstEpisodeFileCount: Int {
        guard let first = episodes.first else { return 0 }
        guard let number = first.episode else { return 1 }
        return episodes.prefix(while: { $0.episode == number }).count
    }

    var metadataRequests: [Int: Set<Int>] {
        var requests: [Int: Set<Int>] = [:]
        if let seasonNumber { requests[seasonNumber] = [] }
        for row in episodes {
            if let key = row.metaLookupKey { requests[key.season, default: []].insert(key.episode) }
        }
        return requests
    }
}

struct DetailEpisodeItem: Identifiable, Sendable {
    let id: String
    let archiveSkipReason: String?
    let season: Int?
    let episode: Int?
    let metadataSeason: Int?
    let metadataEpisode: Int?
    let newFileName: String
    let oldFileName: String
    let episodeNfoFileName: String?
    let episodeThumbFileName: String?
    let thumbUrl: String?

    var metaLookupKey: EpisodeMapping.EpisodeKey? {
        guard let s = metadataSeason, let e = metadataEpisode else { return nil }
        return .init(season: s, episode: e)
    }
}

/// 详情页按源文件名展示原编号，目标编号取自当前计划。
struct EpisodeNumberPreview: Equatable, Sendable {
    let sourceName: String
    let targetName: String
    let season: Int?
    let episode: Int

    var label: String {
        let targetRange = EpisodeRangeParser.parse(targetName)
        let targetEpisodes = targetRange?.primaryEpisode == episode && targetRange?.season == season
            ? (targetRange?.episodes ?? [episode]) : [episode]
        let target = Self.code(season: season, episodes: targetEpisodes)
        guard !sourceName.isEmpty else { return "原编号未知 → " + target }

        let source: String
        if let range = EpisodeRangeParser.parse(sourceName) {
            source = Self.code(season: range.season, episodes: range.episodes)
        } else {
            let parsed = MediaParser.parse(sourceName)
            guard let first = parsed.episode else { return "原编号未知 → " + target }
            source = Self.code(season: parsed.season, episodes: [first])
        }
        return source == target ? target : source + " → " + target
    }

    static func code(season: Int?, episodes: [Int]) -> String {
        let prefix = season.map { String(format: "S%02d", $0) } ?? ""
        let numbers = episodes.map { String(format: "E%02d", $0) }
        if let first = episodes.first, let last = episodes.last,
           episodes.count > 1, last - first + 1 == episodes.count {
            return prefix + String(format: "E%02d–E%02d", first, last)
        }
        return prefix + numbers.joined()
    }
}

enum PreviewVersions {
    /// 只用于扫描中的合卡提示，不参与选择、命名、归档或删除。
    struct LiveMerges {
        typealias ID = Scanner.RecognizedWork.Identity
        typealias Event = Scanner.MergeEvent
        private struct Slot: Hashable {
            let work: ID
            let season: Int?
            let episode: Int?
            let part: Int?
        }
        private var files = Set<String>()
        private var digests: [Slot: Set<String>] = [:]
        private var specs: [Slot: Set<[String]>] = [:]
        private var seasons: [ID: Set<Int>] = [:]
        private var signalled: [ID: Set<[String]>] = [:]
        private var collections: [Int: ID] = [:]
        private var members = Set<ID>()

        mutating func ingest(groups: [PlanGroup], actions: [PlanAction], listings: [String: [CloudEntry]],
                             movies: Bool, tv: Bool) -> [Event] {
            let byGroup = Dictionary(grouping: videoActions(actions), by: \.groupId)
            var entries: [String: CloudEntry] = [:]
            for parent in Set(actions.compactMap(\.parentId)) {
                for file in listings[parent] ?? [] where !file.isDir { entries[file.fileId] = file }
            }
            var events: [Scanner.MergeEvent] = []
            for group in groups where !group.needsManualMatchReview {
                guard let id = group.tmdbId, id > 0, group.kind == "movie" || group.kind == "tv" else { continue }
                let work = ID(kind: group.kind, tmdbID: id)
                var target = work
                var reason: String?
                var versionSeason: Int?
                var addedSeasons: [Int] = []
                if movies, group.kind == "movie", let collection = group.collectionId, collection > 0 {
                    target = collections[collection] ?? work
                    collections[collection] = target
                    if members.insert(work).inserted && target != work { reason = group.title }
                }
                for file in byGroup[group.id] ?? [] {
                    guard let fid = file.fileId, !file.done, file.op != "unmatched", file.duplicateEvidence == nil,
                          files.insert(fid).inserted else { continue }
                    let isShow = group.kind == "tv"
                    let season = file.metadataSeason ?? file.season
                    let episode = file.metadataEpisode ?? file.episode
                    if isShow {
                        guard let season, season >= 0 else { continue }
                        if seasons[work, default: []].insert(season).inserted,
                           seasons[work, default: []].count > 1, tv {
                            addedSeasons.append(season)
                        }
                        guard episode != nil, VarietyTag.parse(file.oldName) == nil else { continue }
                    }
                    let item = File(action: file, releaseDirectory: group.folderName)
                    let slot = Slot(work: work, season: season, episode: episode,
                                    part: EditionParser.parseStackPart(item.stem)?.index)
                    if let entry = entries[fid],
                       let key = ContentDigest.normalize(algorithm: entry.hashAlgorithm, hash: entry.contentHash),
                       !digests[slot, default: []].insert(key.algorithm + ":" + key.digest).inserted { continue }
                    let spec = specification(for: item)
                    guard specs[slot, default: []].insert(spec.values).inserted,
                          specs[slot, default: []].count > 1,
                          signalled[work, default: []].insert(spec.values).inserted else { continue }
                    let label = spec.label(formats: [])
                    if reason == nil {
                        reason = label.isEmpty ? "新版本" : label
                        versionSeason = isShow ? season : nil
                    }
                }
                for season in addedSeasons {
                    events.append(.init(target: target, incoming: work, title: group.title,
                                        poster: group.posterPath, detail: season == 0 ? "特别篇" : "第 \(season) 季",
                                        season: season))
                }
                if let reason, addedSeasons.isEmpty {
                    events.append(.init(target: target, incoming: work, title: group.title,
                                        poster: group.posterPath, detail: reason, season: versionSeason, isVersion: target == work))
                }
            }
            return events
        }
    }

    struct File: Identifiable {
        let id: String
        let fileId: String
        let groupId: String
        let sourceName: String
        let targetName: String
        let releaseDirectory: String
        let sourceFolder: String?
        let sourcePath: String
        let isBdmvDirectory: Bool
        let numberingNote: String?

        init(action: PlanAction, releaseDirectory: String, sourcePath: String = "") {
            id = action.id
            fileId = action.fileId ?? action.id
            groupId = action.groupId
            sourceName = action.oldName.isEmpty ? action.newName : action.oldName
            targetName = action.newName.isEmpty ? sourceName : action.newName
            self.releaseDirectory = releaseDirectory
            sourceFolder = action.parentId ?? action.folderPath
            self.sourcePath = sourcePath
            isBdmvDirectory = false
            numberingNote = action.note?.contains("TMDB 核对") == true ? action.note : nil
        }

        init(source: String, folder: String) {
            id = source
            fileId = source
            groupId = ""
            sourceName = source
            targetName = source
            releaseDirectory = folder
            sourceFolder = nil
            sourcePath = ""
            isBdmvDirectory = false
            numberingNote = nil
        }

        init(disc group: PlanGroup) {
            id = "bdmv:\(group.id)"
            fileId = group.folderId ?? id
            groupId = group.id
            sourceName = group.folderName
            targetName = group.folderNewName ?? group.folderName
            releaseDirectory = ""
            sourceFolder = group.folderId
            sourcePath = group.folderPath ?? group.folderName
            isBdmvDirectory = true
            numberingNote = nil
        }

        var stem: String {
            isBdmvDirectory ? sourceName : MediaParser.stripKnownMediaExt(sourceName)
        }
    }

    struct Version: Identifiable {
        struct ID: Hashable {
            let specification: [String]
            let sourceFolder: String?
            let copy: Int
        }

        let id: ID
        let label: String
        let compactLabel: String
        let items: [File]
        let partCount: Int

        func menuTitle(isEpisode: Bool) -> String {
            if isEpisode { return "\(label) - \(partCount) 集" }
            return items.count > 1 ? "\(label) - \(items.count) 个文件" : label
        }
    }

    struct MoviePreview {
        let files: [File]
        let versions: [Version]
    }

    private enum Feature: Int, CaseIterable {
        case resolution, dynamicRange, container, source, framing, frameRate, audio, edition

        static let displayOrder: [Feature] = [.resolution, .dynamicRange, .source, .framing, .frameRate, .audio, .container, .edition]

        var unmarkedLabel: String {
            switch self {
            case .resolution: "分辨率未标注"
            case .dynamicRange: "动态范围未标注"
            case .container: "格式未标注"
            case .source: "片源未标注"
            case .framing: "画幅未标注"
            case .frameRate: "帧率未标注"
            case .audio: "音轨未标注"
            case .edition: "版本未标注"
            }
        }
    }

    private struct Specification: Hashable {
        let values: [String]

        subscript(_ feature: Feature) -> String { values[feature.rawValue] }
        func label(formats: [String]) -> String {
            Feature.displayOrder.map { feature in
                feature == .container && !formats.isEmpty ? formats.joined(separator: " / ") : self[feature]
            }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    private struct Entry {
        let file: File
        let part: String
        var format = ""
        var episodes: [Int] = []

        struct CopySlot: Hashable {
            let part: String
            let format: String
        }

        var copySlot: CopySlot { CopySlot(part: part, format: format) }
    }

    private struct Candidate {
        let specification: Specification
        let sourceFolder: String?
        let copy: Int
        let files: [File]
        let partCount: Int
        var formats: [String] = []
        var menuSpecification: Specification?
    }

    private static let codecRules = rules([
        ("H.265", #"(?:H|X)[ ._-]*265|HEVC"#),
        ("H.264", #"(?:H|X)[ ._-]*264|AVC"#),
        ("AV1", #"AV[ ._-]*1"#), ("VP9", #"VP[ ._-]*9"#)
    ])
    private static let depthRules = rules(["8", "10", "12"].map { ($0 + "bit", $0 + "[ ._-]*bits?") })
    private static let sourceRules = rules([
        ("非蓝光", #"NON[ ._-]*BLU[ ._-]*RAY|非蓝光"#),
        ("WEB-DL", #"WEB[ ._-]*DL"#),
        ("WEBRip", #"WEB[ ._-]*RIP"#),
        ("BluRay", #"BLU[ ._-]*RAY|BD[ ._-]*(?:RIP|REMUX)|BRRIP|蓝光"#),
        ("HDTV", #"HDTV"#),
        ("DVD", #"DVD(?:[ ._-]*RIP)?"#),
    ])
    private static let framingRules = rules([
        ("非 IMAX", #"NON[ ._-]*IMAX|非[ ._-]*IMAX"#),
        ("IMAX Enhanced", #"IMAX[ ._-]+Enhanced"#),
        ("IMAX", #"IMAX"#),
        ("Open Matte", #"OPEN[ ._-]+MATTE|满屏版"#),
        ("宽银幕", #"WIDESCREEN|宽银幕"#),
    ])
    private static let languageRules = rules([
        ("国语", #"国语|国配|普通话|国粤(?:双语)?|MANDARIN"#),
        ("粤语", #"粤语|粤配|国粤(?:双语)?|CANTONESE"#),
        ("英语", #"英语|英配|ENGLISH[ ._-]*AUDIO"#),
        ("日语", #"日语|日配|JAPANESE[ ._-]*AUDIO"#),
        ("韩语", #"韩语|韩配|KOREAN[ ._-]*AUDIO"#),
        ("原声", #"原声(?:音轨)?"#),
    ])
    private static let numberedAudio = try? NSRegularExpression(pattern: #"(?i)(?<![a-z0-9])([1-9]\d?)[ ._-]*(?:audios?|音轨)(?![a-z0-9])"#)
    private static let audioCountRules = rules([
        ("多音轨", #"多音轨|MULTI[ ._-]*AUDIO"#),
        ("双音轨", #"双音轨|双语|DUAL[ ._-]*AUDIO"#),
    ])
    private static let remuxRules = rules([("REMUX", #"REMUX|BDREMUX|重封装"#)])
    private static let otherResolution = try? NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9])\d{3,4}[pi](?![A-Za-z0-9])"#)
    private static let aspectRatio = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9])[1-3]\.\d{1,2}:1(?![0-9])"#)

    private static func rules(_ pairs: [(String, String)]) -> [(String, NSRegularExpression)] {
        pairs.compactMap { label, pattern in
            let regex = try? NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9])(?:\#(pattern))(?![A-Za-z0-9])"#)
            return regex.map { (label, $0) }
        }
    }

    private static func match(_ regex: NSRegularExpression?, in text: String) -> String? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let result = regex?.firstMatch(in: text, range: range),
              let matched = Range(result.range, in: text) else { return nil }
        return String(text[matched])
    }

    struct EpisodeRow: Identifiable {
        let id: String
        var files: [PlanAction]

        var hasParts: Bool {
            files.contains { !(VarietyTag.parse($0.oldName)?.part ?? "").isEmpty }
        }

        var partsOnly: Bool {
            let tags = files.compactMap { VarietyTag.parse($0.oldName) }
            return tags.count == files.count && tags.allSatisfy { !$0.part.isEmpty }
                && Set(tags.map(\.part)).count == files.count && Set(tags.map(\.edition)).count == 1
                && Set(tags.map(\.issue)).count == 1
        }

        var countText: String {
            if partsOnly { return "\(files.count) 段" }
            return hasParts ? "\(files.count) 个文件" : "\(files.count) 个版本"
        }
    }

    static func compactLabelsByActionID(in versions: [Version]) -> [String: String] {
        var labels: [String: String] = [:]
        for version in versions {
            for file in version.items {
                labels[file.id] = version.compactLabel
            }
        }
        return labels
    }

    // 输入沿用季内文件的排列顺序，同一集的不同文件跟随该集第一次出现的位置。
    static func rowsByEpisode(_ items: [PlanAction], episodeKey: (PlanAction) -> String) -> [EpisodeRow] {
        var rows: [EpisodeRow] = []
        var indexByEpisode: [String: Int] = [:]
        for item in items {
            let key = episodeKey(item)
            if let index = indexByEpisode[key] {
                rows[index].files.append(item)
            } else {
                indexByEpisode[key] = rows.count
                rows.append(EpisodeRow(id: key, files: [item]))
            }
        }
        for index in rows.indices where rows[index].files.count > 1 && rows[index].hasParts {
            rows[index].files.sort { a, b in
                let left = VarietyTag.parse(a.oldName), right = VarietyTag.parse(b.oldName)
                let l = (left?.edition ?? "", left?.partOrder ?? 0)
                let r = (right?.edition ?? "", right?.partOrder ?? 0)
                return l < r
            }
        }
        return rows
    }

    private final class ParsedRange {
        let value: EpisodeRangeParser.ParsedEpisodes?
        init(_ name: String) { value = EpisodeRangeParser.parse(name) }
    }
    private static let recentRanges: NSCache<NSString, ParsedRange> = {
        let cache = NSCache<NSString, ParsedRange>()
        cache.countLimit = 1024
        return cache
    }()

    static func coveredEpisodes(source: String, target: String, primary: Int, season: Int?) -> [Int] {
        func matching(_ name: String) -> [Int]? {
            guard !name.isEmpty else { return nil }
            let key = name as NSString
            let parsed: ParsedRange
            if let hit = recentRanges.object(forKey: key) {
                parsed = hit
            } else {
                parsed = ParsedRange(name)
                recentRanges.setObject(parsed, forKey: key)
            }
            guard let range = parsed.value, range.primaryEpisode == primary,
                  range.season == nil || season == nil || range.season == season else { return nil }
            return range.episodes
        }
        // 源文件的 E01E03 不等于生成文件名的 E01-E03。仅采用与当前季集编号一致的范围。
        return matching(source) ?? (source == target ? nil : matching(target)) ?? [primary]
    }

    private static func hasEpisodeOverlap(_ rows: [EpisodeRow], season: Int, episode: (PlanAction) -> Int?) -> Bool {
        var seen = Set<EpisodeMapping.EpisodeKey>()
        for row in rows {
            let complementary = row.files.count > 1 && row.partsOnly
            var segments = Set<EpisodeMapping.EpisodeKey>()
            for file in row.files where file.op != "unmatched" {
                guard let primary = file.metadataEpisode ?? episode(file), primary > 0 else { continue }
                let number = file.metadataSeason ?? season
                for ep in coveredEpisodes(source: file.oldName, target: file.newName, primary: primary, season: number) {
                    let slot = EpisodeMapping.EpisodeKey(season: number, episode: ep)
                    if complementary { segments.insert(slot) }
                    else if !seen.insert(slot).inserted { return true }
                }
            }
            if segments.contains(where: { !seen.insert($0).inserted }) { return true }
        }
        return false
    }

    /// 只在不同规格的散集能无缺口、无重叠地覆盖已知集数时合并。
    /// 完整版本、同规格副本及不能安全拆开的连集均保留给原有流程。
    static func complementarySeason(_ files: [PlanAction], folder: String, expected: ClosedRange<Int>,
                                    useMetadata: Bool = false) -> Set<String>? {
        complementPlan(files, folder: folder, expected: expected, useMetadata: useMetadata)?.selected
    }

    struct ComplementPlan {
        let selected: Set<String>
        let extras: Set<String>
    }

    static func complementPlan(_ files: [PlanAction], folder: String, expected: ClosedRange<Int>,
                               useMetadata: Bool = false, preferred: Set<String> = [],
                               resident: Set<String> = []) -> ComplementPlan? {
        func season(_ file: PlanAction) -> Int? { useMetadata ? file.metadataSeason ?? file.season : file.season }
        guard files.count > 1, expected.lowerBound > 0, expected.upperBound < Int.max,
              Set(files.compactMap(season)).count <= 1 else { return nil }
        struct Cohort: Hashable {
            let spec: Specification
            let parent: String?
        }
        struct Clip {
            let id: String
            let name: String
            let range: ClosedRange<Int>
            let cohort: Cohort
        }
        var clips = [Clip]()
        var coverage: [Cohort: Set<Int>] = [:]
        for file in files {
            guard let number = useMetadata ? file.metadataEpisode ?? file.episode : file.episode,
                  file.op != "unmatched",
                  VarietyTag.parse(file.oldName) == nil else { return nil }
            let numbers = coveredEpisodes(source: file.oldName, target: file.newName, primary: number, season: season(file))
            guard let end = numbers.last, expected.contains(number), expected.contains(end), end >= number,
                  numbers == Array(number...end) else { return nil }
            let spec = specification(for: File(action: file, releaseDirectory: folder), ignoreExtension: true)
            let cohort = Cohort(spec: spec, parent: file.parentId)
            coverage[cohort, default: []].formUnion(numbers)
            clips.append(Clip(id: file.fileId ?? file.id, name: file.oldName, range: number...end, cohort: cohort))
        }
        guard coverage.count > 1, coverage.values.allSatisfy({ $0.count < expected.count }),
              Set(clips.flatMap(\.range)).count == expected.count else { return nil }
        // 优先使用主目录里能从第一集开始覆盖最多集的版本，保留未供片的独立版本。
        let anchors = Set(clips.filter { $0.range.contains(expected.lowerBound) }.map(\.cohort))
        let preferredCohorts = Set(clips.filter { preferred.contains($0.id) }.map(\.cohort))
        let residentCohorts = Set(clips.filter { resident.contains($0.id) }.map(\.cohort))
        // 从末集回推可达的边界，避免贪心选中一个连集后无法接上下一段。
        var next: [Int: Clip] = [:]
        let starts = Dictionary(grouping: clips, by: { $0.range.lowerBound })
        for start in expected.reversed() {
            let choices = (starts[start] ?? []).filter { $0.range.upperBound == expected.upperBound || next[$0.range.upperBound + 1] != nil }
            next[start] = choices.min {
                let left = $0.cohort, right = $1.cohort
                if preferredCohorts.contains(left) != preferredCohorts.contains(right) { return preferredCohorts.contains(left) }
                let a = coverage[left]?.count ?? 0, b = coverage[right]?.count ?? 0
                // 两版都从第一集起时优先选覆盖多的。只有一版在季目录且另一版补头时，保留季目录的重叠集。
                if anchors.contains(left), anchors.contains(right), a != b { return a > b }
                if residentCohorts.contains(left) != residentCohorts.contains(right) { return residentCohorts.contains(left) }
                if anchors.contains(left) != anchors.contains(right) { return anchors.contains(left) }
                if a != b { return a > b }
                if $0.cohort.spec[.resolution] != $1.cohort.spec[.resolution] {
                    return $0.cohort.spec[.resolution].compare($1.cohort.spec[.resolution], options: .numeric) == .orderedDescending
                }
                // 同一规格使用固定的来源顺序，避免各集交替取自两个版本。
                return (left.parent ?? "", left.spec.values.joined(), $0.name, $0.id)
                    < (right.parent ?? "", right.spec.values.joined(), $1.name, $1.id)
            }
        }
        var start = expected.lowerBound
        var kept = Set<String>()
        while let clip = next[start] {
            kept.insert(clip.id)
            start = clip.range.upperBound + 1
        }
        guard start > expected.upperBound else { return nil }
        // 只看实际供片的父目录，不扩大到同一剧的兄弟目录。缺少目录身份时仅按已参与的规格处理。
        let participants = Set(clips.filter { kept.contains($0.id) }.map(\.cohort))
        let parents = Set(participants.compactMap(\.parent))
        let extras = Set(clips.filter { clip in
            !kept.contains(clip.id) && (clip.cohort.parent.map(parents.contains) ?? participants.contains(clip.cohort))
        }.map(\.id))
        return ComplementPlan(selected: kept, extras: extras)
    }

    private static func applying(_ result: ComplementPlan, to items: [PlanAction]) -> [PlanAction] {
        items.compactMap { item in
            let id = item.fileId ?? item.id
            guard !result.extras.contains(id) else { return nil }
            var copy = item
            if result.selected.contains(id) { copy.complemented = true }
            return copy
        }
    }

    static func episodeVersions(
        for items: [PlanAction],
        releaseDirName: String,
        expectedEpisodes: ClosedRange<Int>? = nil,
        complement: Bool = true,
        episodeKey: (PlanAction) -> String
    ) -> [Version] {
        guard items.count > 1 else { return [] }
        // 同一期分段在一行中按上、中、下展开，不能拆成整季的“副本”菜单。
        if items.contains(where: { VarietyTag.parse($0.oldName) != nil }) {
            let releases = Dictionary(grouping: items, by: episodeKey)
            if releases.values.contains(where: { $0.count > 1 && $0.contains { VarietyTag.parse($0.oldName) != nil } }) {
                return []
            }
        }
        let combined = items.filter { $0.complemented == true }
        if !combined.isEmpty {
            let independent = items.filter { $0.complemented != true }
            guard !independent.isEmpty else { return [] }
            func release(_ files: [PlanAction], label: String) -> Version {
                Version(id: .init(specification: [label], sourceFolder: files.first?.parentId, copy: 0),
                    label: label, compactLabel: label,
                    items: files.map { File(action: $0, releaseDirectory: releaseDirName) },
                    partCount: Set(files.map(episodeKey)).count)
            }
            var other = episodeVersions(for: independent, releaseDirName: releaseDirName, complement: false, episodeKey: episodeKey)
            if other.isEmpty {
                let label = extractedLabel(independent[0], folder: releaseDirName)
                other = [release(independent, label: label.isEmpty ? "版本 2" : label)]
            }
            return [release(combined, label: "互补版")] + other
        }
        if complement, let expectedEpisodes, let match = complementPlan(items, folder: releaseDirName, expected: expectedEpisodes) {
            let kept = applying(match, to: items)
            return episodeVersions(for: kept, releaseDirName: releaseDirName, complement: false, episodeKey: episodeKey)
        }
        var entriesBySpec: [Specification: [Entry]] = [:]
        var detailsByFile: [String: Specification] = [:]
        for action in items {
            let file = File(action: action, releaseDirectory: releaseDirName)
            let ext = (file.sourceName as NSString).pathExtension.lowercased()
            let details = specification(for: file, ignoreExtension: true)
            let spec = Specification(values: Feature.allCases.map { feature in
                if feature == .dynamicRange && details[feature].isEmpty { return "SDR" }
                return details[feature]
            })
            let primary = action.episode ?? MediaParser.parse(file.sourceName, folderHint: releaseDirName).episode
            let numbers = primary.map {
                coveredEpisodes(source: file.sourceName, target: file.targetName, primary: $0, season: action.season)
            } ?? []
            let entry = Entry(file: file, part: episodeKey(action), format: MediaParser.videoExts.contains(ext) ? ext.uppercased() : "", episodes: numbers)
            entriesBySpec[spec, default: []].append(entry)
            detailsByFile[file.id] = details
        }
        var candidates: [Candidate] = []
        for (spec, entries) in entriesBySpec {
            let formats = Dictionary(grouping: entries, by: \.format)
            let canCombine: Bool
            if complement, formats.count > 1, let expectedEpisodes {
                let numbers = entries.flatMap(\.episodes)
                canCombine = entries.allSatisfy { !$0.episodes.isEmpty }
                    && numbers.count == expectedEpisodes.count && Set(numbers).count == numbers.count
                    && numbers.allSatisfy(expectedEpisodes.contains)
            } else {
                canCombine = false
            }
            let sets = canCombine ? [entries] : Array(formats.values)
            for set in sets {
                let splitByFolder = !complement || Dictionary(grouping: set, by: \.copySlot).values.contains {
                    Set($0.compactMap { $0.file.sourceFolder }).count > 1
                }
                for (folder, files) in Dictionary(grouping: set, by: { splitByFolder ? $0.file.sourceFolder : nil }) {
                    for var candidate in partition(files, spec: spec, source: folder) {
                        let details = candidate.files.compactMap { detailsByFile[$0.id] }
                        candidate.menuSpecification = Specification(values: Feature.allCases.map { feature in
                            let values = Set(details.map { $0[feature] })
                            return values.count == 1 ? values.first ?? "" : ""
                        })
                        candidates.append(candidate)
                    }
                }
            }
        }
        return candidates.count > 1 ? labeledVersions(candidates) : []
    }

    static func pendingActionsByGroup(in plan: ScrapePlan) -> [String: [PlanAction]] {
        let submitted = Set(plan.submittedActionIds ?? [])
        return Dictionary(grouping: plan.actions.lazy.filter { !$0.isSurplusEpisode && !submitted.contains($0.id) }, by: \.groupId)
    }

    /// 已完成卡片从保留的扫描计划识别版本，仅纳入已整理成功的片源。
    static func libraryBadges(in sources: [PreviewWorkspaceScope.CardSource]) async -> Set<PreviewWorkspaceScope.Work.ID> {
        var result = Set<PreviewWorkspaceScope.Work.ID>()
        for source in sources where source.plan.actions.contains(where: \.done) {
            guard !Task.isCancelled else { return [] }
            let plan = source.plan
            let organized = plan.actions.filter {
                $0.done && $0.error == nil && ($0.op == "rename" || $0.op == "move")
                    && ($0.kind == "file" || $0.kind == "folder")
            }
            guard !organized.isEmpty else { continue }
            let videos = videoActions(organized)
            let copies = Set(plan.actions.compactMap { $0.duplicateEvidence?.candidate.fileId })
            let verified = DuplicateRetentionPlanner.verifiedVideos(in: plan, includingHistory: true)
            var seen = Set<DuplicateRetentionPlanner.VideoKey>()
            let distinct = videos.filter {
                guard let id = $0.fileId else { return true }
                guard !copies.contains(id) else { return false }
                return verified[id].map { seen.insert($0.key).inserted } ?? true
            }
            let byGroup = Dictionary(grouping: distinct + organized.filter { $0.kind == "folder" }, by: \.groupId)
            var finished = plan
            finished.groups = plan.groups.filter { byGroup[$0.id] != nil && !$0.needsManualMatchReview }
            let movies = moviePreviews(plan: finished, actionsByGroup: byGroup)
            for group in finished.groups {
                guard !Task.isCancelled else { return [] }
                let actions = byGroup[group.id] ?? []
                let hasVersions: Bool
                switch group.kind {
                case "tv":
                    hasVersions = seasonBuckets(actions, folder: group.folderName, grouped: source.grouped, complement: source.plan.policySnapshot?.defaults.episodeFileComplement ?? true)
                        .contains(where: \.hasMultiVersion)
                case "movie":
                    hasVersions = (movies[group.id]?.versions.count ?? 0) > 1
                case "collection":
                    hasVersions = collectionInfo(actions, folder: group.folderName).multipleVersions
                default:
                    hasVersions = false
                }
                if hasVersions { result.insert(.init(plan: plan.id, group: group.id)) }
            }
        }
        return result
    }

    /// 电影合集按实际成员的 TMDB 身份计算。只在同一部内判断版本，避免把续集和分盘当成版本。
    static func collectionInfo(_ actions: [PlanAction], folder: String) -> (count: Int, multipleVersions: Bool, singleID: Int?) {
        var members = Set<Int>()
        var files: [Int: [File]] = [:]
        for action in actions where action.kind == "folder" && action.mediaKind == "movie" && action.fileId != nil {
            if let id = action.tmdbId, id > 0 { members.insert(id) }
        }
        for action in videoActions(actions) {
            guard action.op != "unmatched", let id = action.tmdbId, id > 0 else { continue }
            members.insert(id)
            files[id, default: []].append(File(action: action, releaseDirectory: folder))
        }
        let multi = files.values.contains { $0.count > 1 && movieVersions($0).count > 1 }
        return (members.count, multi, members.count == 1 ? members.first : nil)
    }

    struct SeasonBucket: Identifiable {
        let season: Int
        let items: [PlanAction]
        let rows: [PreviewVersions.EpisodeRow]
        var uniqueEpisodes: Int { rows.count - pendingCount }
        let pendingCount: Int
        let inlineVariety: Bool
        let hasMultiVersion: Bool
        let mixedFormats: Bool
        let expected: ClosedRange<Int>?
        let versions: [PreviewVersions.Version]
        var id: Int { season }
        var label: String { season < 0 ? "季号待确认" : (season == 0 ? "特别篇" : "第 \(season) 季") }
        var countLabel: String {
            if pendingCount > 0 { return "\(uniqueEpisodes) 集 · \(pendingCount) 待确认" }
            if items.count > uniqueEpisodes {
                return "\(uniqueEpisodes) 集 · \(items.count) 文件"
            }
            return "\(items.count)"
        }
    }

    static func fileOrder(_ a: PlanAction, _ b: PlanAction) -> Bool {
        let ea = a.episode ?? Int.max, eb = b.episode ?? Int.max
        if ea != eb { return ea < eb }
        let na = a.newName.isEmpty ? a.oldName : a.newName
        let nb = b.newName.isEmpty ? b.oldName : b.newName
        return na.localizedStandardCompare(nb) == .orderedAscending
    }

    /// 账号预览、识别结果和详情常连续请求同一组视频。目录名仅用于定位，
    /// 必须逐项核对操作（含勾选、重命名、顺序）和互补策略。已有 TMDB 范围时单独计算。
    private final class SeasonIndex {
        let videos: [PlanAction]
        let complement: Bool
        let buckets: [SeasonBucket]

        init(videos: [PlanAction], complement: Bool, buckets: [SeasonBucket]) {
            self.videos = videos
            self.complement = complement
            self.buckets = buckets
        }
    }

    private static let recentSeasons: NSCache<NSString, SeasonIndex> = {
        let cache = NSCache<NSString, SeasonIndex>()
        cache.countLimit = 16
        cache.totalCostLimit = 1024
        return cache
    }()

    static func seasonBuckets(_ actions: [PlanAction], folder: String, grouped: Bool, complement: Bool = true,
                              expectedEpisodeRange: (Int) -> ClosedRange<Int>? = { _ in nil }) -> [SeasonBucket] {
        let videos = videoActions(actions)
        let cacheKey = folder as NSString
        let reusable = grouped && videos.count > 1 && videos.count <= 512
        if reusable, let entry = recentSeasons.object(forKey: cacheKey),
           entry.complement == complement, entry.videos == videos,
           entry.buckets.allSatisfy({ $0.items.count < 2 || expectedEpisodeRange($0.season) == nil }) {
            return entry.buckets
        }
        // Resolve missing numbers once per file, never inside the sort comparator.
        var seasons: [Int: [PlanAction]] = [:]
        var keys: [String: (episode: Int, label: String)] = [:]
        for action in videos {
            let pending = action.op == "unmatched" && action.blocked != nil
            let name = action.oldName.isEmpty ? action.newName : action.oldName
            let parsed = !pending && (action.season == nil || action.episode == nil)
                ? MediaParser.parse(name, folderHint: folder) : nil
            let season = action.season ?? parsed?.season ?? (pending ? -1 : 1)
            if !pending, let episode = action.episode ?? parsed?.episode {
                keys[action.fileId ?? action.id] = (episode, String(format: "S%02dE%02d", season, episode))
            }
            seasons[season, default: []].append(action)
        }
        func key(_ action: PlanAction) -> String {
            let id = action.fileId ?? action.id
            return keys[id]?.label ?? id
        }
        var usedExpectedRange = false
        let buckets = seasons.keys.sorted().map { season in
            var items = (seasons[season] ?? []).sorted(by: fileOrder)
            let range = items.count > 1 ? expectedEpisodeRange(season) : nil
            if range != nil { usedExpectedRange = true }
            if complement, let range, !items.contains(where: { $0.complemented == true }),
               let match = complementPlan(items, folder: folder, expected: range) {
                items = applying(match, to: items)
            }
            let rows = PreviewVersions.rowsByEpisode(items, episodeKey: key)
            let pending = items.lazy.filter { $0.op == "unmatched" && $0.blocked != nil }.count
            let variety = rows.contains { $0.files.count > 1 && $0.files.contains { VarietyTag.parse($0.oldName) != nil } }
            // 文件规格只用于拆分真实版本，不能凭不同规格把互补的集数拆成多个版本。
            let overlap = items.count > 1 && hasEpisodeOverlap(rows, season: season) {
                keys[$0.fileId ?? $0.id]?.episode
            }
            let separate = !complement && season > 0 && items.count > 1
            // 单集待确认不影响其他已识别分集的版本标签。待确认项不参与版本推断和勾选。
            let needsLabels = !variety && (separate || (overlap && (grouped || rows.count < items.count)))
            let identified = pending == 0 ? items : items.filter { $0.op != "unmatched" }
            // TMDB counts only affect whether a mixed-format season can be joined.
            let mixed = needsLabels && Set(identified.lazy.map {
                (($0.oldName.isEmpty ? $0.newName : $0.oldName) as NSString).pathExtension.lowercased()
            }).count > 1
            let expected = mixed ? range : nil
            let versions = needsLabels
                ? PreviewVersions.episodeVersions(for: identified, releaseDirName: folder,
                                                 expectedEpisodes: expected, complement: complement, episodeKey: key)
                : []
            let multi = overlap || (separate && versions.count > 1)
            return SeasonBucket(season: season, items: items, rows: rows, pendingCount: pending,
                                inlineVariety: variety, hasMultiVersion: multi, mixedFormats: mixed,
                                expected: expected, versions: versions)
        }
        if reusable, !usedExpectedRange {
            recentSeasons.setObject(SeasonIndex(videos: videos, complement: complement, buckets: buckets),
                                    forKey: cacheKey, cost: videos.count)
        }
        return buckets
    }

    static func moviePreviews(plan: ScrapePlan, actionsByGroup: [String: [PlanAction]]) -> [String: MoviePreview] {
        let movies = plan.groups.filter { $0.kind == "movie" && ($0.tmdbId ?? 0) > 0 }
        var result: [String: MoviePreview] = [:]
        for peers in Dictionary(grouping: movies, by: \.tmdbId).values {
            var seen = Set<String>()
            let filesByGroup = peers.map { group in
                let actions = actionsByGroup[group.id] ?? []
                let children = group.folderId.flatMap { plan.scanListings?[$0] } ?? []
                let isBdmv = StandardNaming.isBdmvRoot(directChildDirNames: children.filter(\.isDir).map(\.fileName))
                    || group.note?.hasPrefix("BDMV 原盘") == true
                    || actions.contains { $0.note?.hasPrefix("BDMV 原盘") == true }
                let files = videoActions(actions).map {
                    File(action: $0, releaseDirectory: group.folderName, sourcePath: group.folderPath ?? group.folderName)
                } + (isBdmv ? [File(disc: group)] : [])
                return (group.id, files)
            }
            let files = filesByGroup.flatMap(\.1).filter { seen.insert($0.fileId).inserted }
            let versions = files.count > 1 ? movieVersions(files) : []
            for (groupId, files) in filesByGroup {
                result[groupId] = MoviePreview(files: files, versions: files.isEmpty ? [] : versions)
            }
        }
        return result
    }

    static func inventoryNames(_ actions: [PlanAction]) -> [String] {
        videoActions(actions).map {
            "\($0.metadataSeason ?? $0.season ?? -1):\($0.metadataEpisode ?? $0.episode ?? -1):\($0.oldName.lowercased())"
        }.sorted()
    }

    static func videoActions(_ actions: [PlanAction]) -> [PlanAction] {
        var preferred: [String: PlanAction] = [:]
        var order: [String] = []
        for action in actions where action.kind == "file" || action.op == "unmatched" {
            let id = action.fileId ?? action.id
            if let current = preferred[id] {
                if current.op != "rename" && action.op == "rename" { preferred[id] = action }
            } else {
                preferred[id] = action
                order.append(id)
            }
        }
        return order.compactMap { preferred[$0] }
    }

    fileprivate struct SourceSignature: Hashable {
        let name: String
        let media: Int?
        let season: Int?
        let episode: Int?
        let features: [String]

        init(_ action: PlanAction, folder: String) {
            name = action.oldName.lowercased()
            media = action.tmdbId
            season = action.metadataSeason ?? action.season
            episode = action.metadataEpisode ?? action.episode
            features = PreviewVersions.specification(for: File(action: action, releaseDirectory: folder)).values
        }
    }

    fileprivate static func movieVersions(_ files: [File]) -> [Version] {
        let candidates = Dictionary(grouping: files, by: \.groupId).flatMap { groupId, files in
            let parts = files.map { file in (file, EditionParser.parseStackPart(file.stem)) }
            return Dictionary(grouping: parts, by: { $0.1?.type ?? "" }).flatMap { type, parts -> [Candidate] in
                let entries = parts.map { file, part in Entry(file: file, part: String(part?.index ?? 0)) }
                let source = "\(groupId)|\(type)"
                if !type.isEmpty, Set(entries.map(\.part)).count == entries.count {
                    let specs = entries.map { specification(for: $0.file) }
                    let commonValues = Feature.allCases.map { feature in
                        let known = Set(specs.map { $0[feature] }.filter { !$0.isEmpty })
                        return known.count == 1 ? known.first ?? "" : ""
                    }
                    let ordered = entries.sorted { (Int($0.part) ?? 0) < (Int($1.part) ?? 0) }
                    return [Candidate(specification: Specification(values: commonValues), sourceFolder: source,
                                      copy: 0, files: ordered.map(\.file), partCount: ordered.count)]
                }
                return Dictionary(grouping: entries, by: { specification(for: $0.file) }).flatMap { spec, entries in
                    partition(entries, spec: spec, source: source)
                }
            }
        }
        return candidates.count > 1 ? labeledVersions(candidates, prioritizeDiscFormat: true) : []
    }

    /// 命名模板未包含版本差异时，只给同一作品、同一目标的不同规格补上标签。
    static func distinctBase(_ base: String, ext: String, original: String, folder: String,
                             media: Int, actions: [PlanAction]) -> String {
        let target = (base + ext).lowercased()
        guard let first = actions.last(where: { $0.tmdbId == media && $0.kind == "file" &&
            $0.op != "move" && $0.newName.lowercased() == target && $0.oldName != original }) else { return base }
        let prior = specification(for: File(action: first, releaseDirectory: folder))
        let current = specification(for: File(source: original, folder: folder))
        let different = Feature.displayOrder.filter { current[$0] != prior[$0] }
        let suffix = different.map { current[$0].isEmpty ? $0.unmarkedLabel : current[$0] }.joined(separator: " ")
        return suffix.isEmpty ? base : base + " - " + suffix.replacingOccurrences(of: "/", with: "·")
    }

    static func extractedLabel(_ action: PlanAction, folder: String) -> String {
        specification(for: File(action: action, releaseDirectory: folder)).label(formats: [])
    }

    private static func specification(for file: File, ignoreExtension: Bool = false) -> Specification {
        let stem = file.stem
        let directory = file.releaseDirectory
        let fileInfo = StandardNaming.parseVersion(fileStem: stem)
        let info = directory.isEmpty ? fileInfo : StandardNaming.parseVersion(fileStem: stem, releaseDirName: directory)
        func firstMatch(_ rules: [(String, NSRegularExpression)], in text: String) -> String? {
            rules.first { match($0.1, in: text) != nil }?.0
        }
        func labels(_ rules: [(String, NSRegularExpression)], in text: String) -> String {
            rules.compactMap { match($0.1, in: text) == nil ? nil : $0.0 }.joined(separator: "/")
        }
        func resolution(_ info: StandardNaming.VersionInfo, in text: String) -> String? {
            if info.confirmReason == "分辨率标注互相矛盾" { return "" }
            return info.resolution.isEmpty ? match(otherResolution, in: text)?.lowercased() : info.resolution
        }
        let size = resolution(fileInfo, in: stem)
            ?? resolution(StandardNaming.parseVersion(fileStem: directory), in: directory) ?? ""
        let source = firstMatch(sourceRules, in: stem) ?? firstMatch(sourceRules, in: directory) ?? ""
        let framing = firstMatch(framingRules, in: stem) ?? match(aspectRatio, in: stem)
            ?? firstMatch(framingRules, in: directory) ?? match(aspectRatio, in: directory) ?? ""
        let ext = (file.sourceName as NSString).pathExtension.lowercased()
        let hasFormat = MediaParser.videoExts.contains(ext)
        let taggedBdmv = !hasFormat && (stem.range(of: #"(?i)(?<![a-z0-9])BDMV(?![a-z0-9])"#, options: .regularExpression) != nil)
        let container = file.isBdmvDirectory || taggedBdmv ? "BDMV" : (hasFormat && !ignoreExtension ? ext.uppercased() : "")
        let fileLanguage = labels(languageRules, in: stem)
        let language = fileLanguage.isEmpty ? labels(languageRules, in: directory) : fileLanguage
        func audioCount(_ text: String) -> String? {
            if let result = numberedAudio?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let range = Range(result.range(at: 1), in: text) { return "\(text[range])音轨" }
            return firstMatch(audioCountRules, in: text)
        }
        let trackCount = audioCount(stem) ?? audioCount(directory) ?? ""
        let fileTracks = StandardNaming.previewAudioTracks(in: stem)
        let tracks = fileTracks.isEmpty ? StandardNaming.previewAudioTracks(in: directory) : fileTracks
        let audio = [language, tracks, trackCount].filter { !$0.isEmpty }.joined(separator: " ")
        let fileEdition = EditionParser.parseEditions(stem)
        let edition = fileEdition.displayLabel.isEmpty ? EditionParser.parseEditions(directory) : fileEdition
        let editionLabels = edition.editions.filter { !$0.hasPrefix("IMAX") && $0 != "Open Matte" }
            + (edition.threeD.map { [$0] } ?? [])
        let remux = firstMatch(remuxRules, in: stem) ?? firstMatch(remuxRules, in: directory) ?? ""
        let codec = firstMatch(codecRules, in: stem) ?? firstMatch(codecRules, in: directory) ?? ""
        let depth = firstMatch(depthRules, in: stem) ?? firstMatch(depthRules, in: directory) ?? ""
        let release = (editionLabels + [remux, info.uhd, codec, depth]).filter {
            !$0.isEmpty && !($0 == "UHD" && size == "2160p")
        }.joined(separator: " ")
        return Specification(values: [size, info.hdr, container, source, framing, info.fps, audio, release])
    }

    private static func partition(_ entries: [Entry], spec: Specification, source: String?) -> [Candidate] {
        var copyByFile: [String: Int] = [:]
        var occupied: [Set<String>] = []
        func parts(_ entry: Entry) -> [String] {
            entry.episodes.isEmpty ? [entry.part] : entry.episodes.map { "episode:\($0)" }
        }
        let sorted = entries.sorted {
            if $0.file.sourceName != $1.file.sourceName { return $0.file.sourceName < $1.file.sourceName }
            return $0.file.fileId < $1.file.fileId
        }
        for entry in sorted {
            let keys = parts(entry)
            let copy = occupied.firstIndex { $0.isDisjoint(with: keys) } ?? occupied.count
            if copy == occupied.count { occupied.append([]) }
            occupied[copy].formUnion(keys)
            copyByFile[entry.file.fileId] = copy
        }
        return Dictionary(grouping: entries, by: { copyByFile[$0.file.fileId] ?? 0 }).map { copy, entries in
            Candidate(specification: spec, sourceFolder: source, copy: copy, files: entries.map(\.file),
                      partCount: Set(entries.flatMap(parts)).count, formats: Set(entries.map(\.format).filter { !$0.isEmpty }).sorted())
        }
    }

    private static func labeledVersions(_ candidates: [Candidate], prioritizeDiscFormat: Bool = false) -> [Version] {
        let grouped = Dictionary(grouping: candidates, by: \.specification)
        var compactLabels: [Specification: String] = [:]
        func distinguish(_ specs: [Specification], features: [Feature], prefix: [Feature]) {
            guard specs.count > 1 else {
                if let spec = specs.first {
                    let containerFirst = prioritizeDiscFormat && ["BDMV", "ISO"].contains(spec[.container])
                    let fields = containerFirst ? [.container] + Feature.displayOrder.filter { $0 != .container } : Feature.displayOrder
                    compactLabels[spec] = fields.filter(prefix.contains).compactMap { feature -> String? in
                        let value = spec[feature]
                        if feature == .source && value.isEmpty { return nil }
                        return value.isEmpty ? feature.unmarkedLabel : value
                    }.joined(separator: " · ")
                }
                return
            }
            let varying = features.filter { feature in Set(specs.map { $0[feature] }).count > 1 }
            // Use a known difference before inferring anything from an absent tag.
            let feature = varying.first { feature in Set(specs.map { $0[feature] }.filter { !$0.isEmpty }).count > 1 }
                ?? varying.first
            guard let feature else { return }
            let remaining = features.filter { $0 != feature }
            for matching in Dictionary(grouping: specs, by: { $0[feature] }).values {
                distinguish(matching, features: remaining, prefix: prefix + [feature])
            }
        }
        if prioritizeDiscFormat {
            distinguish(Array(grouped.keys), features: Feature.allCases, prefix: [])
            for format in ["BDMV", "ISO"] {
                let discs = grouped.keys.filter { $0[.container] == format }
                distinguish(discs, features: Feature.allCases.filter { $0 != .container }, prefix: [.container])
            }
        } else if Set(grouped.keys.map { [$0[.dynamicRange], $0[.frameRate], $0[.resolution], $0[.audio]] }).count < grouped.count {
            distinguish(Array(grouped.keys), features: Feature.allCases, prefix: [])
        } else {
            for spec in grouped.keys {
                let hdr = spec[.dynamicRange]
                if grouped.count > 1, grouped.keys.allSatisfy({
                    $0[.frameRate] == spec[.frameRate] && $0[.resolution] == spec[.resolution] && $0[.audio] == spec[.audio]
                }) {
                    compactLabels[spec] = hdr
                    continue
                }
                let needsSDR = hdr == "SDR" && grouped.keys.contains {
                    $0[.dynamicRange] != hdr && $0[.frameRate] == spec[.frameRate]
                        && $0[.resolution] == spec[.resolution] && $0[.audio] == spec[.audio]
                }
                let signature = [hdr == "SDR" && !needsSDR ? "" : hdr, spec[.frameRate]].filter { !$0.isEmpty }
                let peers = grouped.keys.filter { $0[.dynamicRange] == hdr && $0[.frameRate] == spec[.frameRate] }
                var labels = peers.count < grouped.count ? signature : []
                let sameResolution = peers.filter { $0[.resolution] == spec[.resolution] }
                if sameResolution.count < peers.count, !spec[.resolution].isEmpty { labels.append(spec[.resolution]) }
                if sameResolution.count > 1, !spec[.audio].isEmpty { labels.append(spec[.audio]) }
                if labels.isEmpty {
                    if !signature.isEmpty { labels = signature }
                    else if !spec[.resolution].isEmpty { labels = [spec[.resolution]] }
                    else if !spec[.audio].isEmpty { labels = [spec[.audio]] }
                }
                compactLabels[spec] = labels.joined(separator: " · ")
            }
        }
        return grouped.flatMap { spec, copies in
            let ordered = copies.sorted {
                if $0.sourceFolder != $1.sourceFolder { return ($0.sourceFolder ?? "") < ($1.sourceFolder ?? "") }
                if $0.formats != $1.formats { return $0.formats.lexicographicallyPrecedes($1.formats) }
                return $0.copy < $1.copy
            }
            return ordered.enumerated().map { index, candidate in
                let label = (candidate.menuSpecification ?? spec).label(formats: candidate.formats)
                let full = label.isEmpty ? "规格未识别" : label
                let extra = ordered.count > 1 ? "副本 \(index + 1)" : ""
                let compact = compactLabels[spec] ?? ""
                let short = [compact, extra].filter { !$0.isEmpty }.joined(separator: " · ")
                // Episode suffixes are menu details. Movie formats already belong to the specification.
                let buttonFallback = prioritizeDiscFormat ? spec.label(formats: []) : ""
                let buttonTitle = buttonFallback.isEmpty ? "规格未识别" : buttonFallback
                return Version(
                    id: Version.ID(specification: spec.values + candidate.formats, sourceFolder: candidate.sourceFolder, copy: candidate.copy),
                    label: extra.isEmpty ? full : "\(full) · \(extra)",
                    compactLabel: short.isEmpty ? buttonTitle : short,
                    items: candidate.files, partCount: candidate.partCount
                )
            }
        }.sorted { lhs, rhs in
            if lhs.partCount != rhs.partCount { return lhs.partCount > rhs.partCount }
            if lhs.label != rhs.label { return lhs.label < rhs.label }
            return (lhs.items.first?.id ?? "") < (rhs.items.first?.id ?? "")
        }
    }
}

/// A display-only sequence. Never sort or renumber the plan's executable actions.
enum CollectionDetailSequence {
    struct Film {
        let key: String
        let tmdbId: Int?
        let files: [PlanAction]
        let title: String?
        let sortTitle: String
        let year: Int?
        let date: String?
        var part: Int?

        var id: String { "movie-\(key)" }
        func tabTitle(at index: Int) -> String {
            part.map { "第 \($0) 部" } ?? "第 \(index + 1) 项"
        }
    }

    private struct Hint {
        let title: String
        let year: Int
        let date: String?
    }

    private static let identityStamp = try? NSRegularExpression(
        pattern: #"\s*[（(]((?:18|19|20|21)[0-9]{2})(?:-([0-9]{2})-([0-9]{2}))?[）)]\s*\{tmdb-([1-9][0-9]*)\}"#,
        options: .caseInsensitive
    )
    private static let collectionSuffix = #"\s*(?:[（(]\s*(?:系列|合集|collection)\s*[）)]|系列|合集|\s+collection)\s*$"#
    private static let partSuffix = #"^\s*(?:第\s*)?([1-9][0-9]?)\s*(?:部\s*)?(?=$|[:：])"#
    private static let locale = Locale(identifier: "en_US_POSIX")

    static func films(in group: PlanGroup, files: [PlanAction]) -> [Film] {
        guard group.kind == "collection" else { return [] }
        let stems = Set([group.title, group.collectionName ?? ""].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: collectionSuffix, with: "", options: [.regularExpression, .caseInsensitive])
        }.filter { !$0.isEmpty })

        let grouped = Dictionary(grouping: files.filter { $0.groupId == group.id }) { file in
            if let mid = file.tmdbId, mid > 0 { return "tmdb-\(mid)" }
            if let target = file.destLabel, !target.isEmpty { return "target:\(target)" }
            return "action:\(file.id)"
        }

        var films = grouped.map { key, copies in
            let mid = copies.first?.tmdbId.flatMap { $0 > 0 ? $0 : nil }
            let names = Set(copies.flatMap { [$0.newName, DrivePaths.nameOf($0.destLabel ?? "")] })
            let hints = mid.map { id in names.compactMap { hint(in: $0, identity: id) } } ?? []
            let title = hints.map(\.title).sorted(by: before).first
            let years = Set(hints.map(\.year))
            let year = years.count == 1 ? years.first : nil
            let dates = Set(hints.compactMap(\.date))
            let ordinals = Set(hints.flatMap { hint in stems.compactMap { part(in: hint.title, stem: $0) } })
            let fallbackTitle = copies.map { $0.newName.isEmpty ? $0.oldName : $0.newName }.sorted(by: before).first ?? ""
            return Film(key: key, tmdbId: mid, files: copies, title: title, sortTitle: title ?? fallbackTitle,
                        year: year, date: year != nil && dates.count == 1 ? dates.first : nil,
                        part: ordinals.count == 1 ? ordinals.first : nil)
        }

        // An unnumbered title is only called part 1 when the matching part 2 anchors it.
        let bases = films.indices.filter { i in
            guard let title = films[i].title else { return false }
            return stems.contains { $0.caseInsensitiveCompare(title) == .orderedSame }
        }
        if bases.count == 1, let year = films[bases[0]].year {
            let anchor = films.filter { film in
                film.part == 2 && film.year.map { $0 > year } == true
                    && stems.contains { stem in
                        stem.caseInsensitiveCompare(films[bases[0]].title ?? "") == .orderedSame
                            && film.title.flatMap { part(in: $0, stem: stem) } == 2
                    }
            }
            if anchor.count == 1 { films[bases[0]].part = 1 }
        }
        let counts = Dictionary(grouping: films.compactMap(\.part), by: { $0 }).mapValues(\.count)
        for i in films.indices where films[i].part.map({ counts[$0] != 1 }) == true { films[i].part = nil }

        let datedYears = Set(Dictionary(grouping: films, by: { $0.year ?? Int.max }).compactMap { year, items in
            items.allSatisfy { $0.date != nil } ? year : nil
        })
        return films.sorted { left, right in
            let ly = left.year ?? Int.max, ry = right.year ?? Int.max
            if ly != ry { return ly < ry }
            if datedYears.contains(ly), let l = left.date, let r = right.date, l != r { return l < r }
            if left.part != right.part { return (left.part ?? Int.max) < (right.part ?? Int.max) }
            if left.sortTitle != right.sortTitle { return before(left.sortTitle, right.sortTitle) }
            return left.key < right.key   // Equal evidence: identity is only a stable tie-breaker.
        }
    }

    static func index(in pageIDs: [String], selectedID: String?) -> Int {
        selectedID.flatMap { pageIDs.firstIndex(of: $0) } ?? 0
    }

    private static func before(_ l: String, _ r: String) -> Bool {
        let order = l.compare(r, options: [.caseInsensitive, .numeric], locale: locale)
        return order == .orderedSame ? l < r : order == .orderedAscending
    }

    private static func hint(in name: String, identity: Int) -> Hint? {
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        guard let m = identityStamp?.firstMatch(in: name, range: range),
              let whole = Range(m.range, in: name), let id = Range(m.range(at: 4), in: name),
              Int(name[id]) == identity,
              let y = Range(m.range(at: 1), in: name), let year = Int(name[y]) else { return nil }
        let title = name[..<whole.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let date: String?
        if let mRange = Range(m.range(at: 2), in: name), let dRange = Range(m.range(at: 3), in: name),
           let month = Int(name[mRange]), let day = Int(name[dRange]) {
            let components = DateComponents(calendar: Calendar(identifier: .gregorian), year: year, month: month, day: day)
            guard components.isValidDate else { return nil }
            date = "\(name[y])-\(name[mRange])-\(name[dRange])"
        } else {
            date = nil
        }
        return Hint(title: title, year: year, date: date)
    }

    private static func part(in title: String, stem: String) -> Int? {
        guard let prefix = title.range(of: stem, options: [.anchored, .caseInsensitive]),
              let token = title[prefix.upperBound...].range(of: partSuffix, options: .regularExpression) else { return nil }
        return Int(title[token].filter(\.isASCII).filter(\.isNumber))
    }
}

/// Resolves names for the conflict sheet from the plan that produced the warning.
struct ConflictLocations {
    let actions: [String: PlanAction]
    let groups: [String: PlanGroup]
    private let provider: ProviderKind?
    private let listings: [String: [CloudEntry]]
    private var folders: [String: (name: String, parent: String)] = [:]
    private var paths: [String: String] = [:]

    init(plan: ScrapePlan) {
        provider = ProviderKind(rawValue: plan.provider)
        actions = Dictionary(plan.actions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        groups = Dictionary(plan.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        listings = plan.scanListings ?? [:]
        for (parent, entries) in listings {
            for folder in entries where folder.isDir {
                folders[folder.fileId] = (folder.fileName, parent)
            }
        }
        // Old plans may still have a folder rename or work directory even without its listing.
        for action in plan.actions where action.op == "rename" && action.kind == "folder" && !action.oldName.isEmpty {
            if let id = action.fileId, let parent = action.parentId, folders[id] == nil {
                folders[id] = (action.oldName, parent)
            }
        }
        for group in plan.groups {
            guard let id = group.folderId else { continue }
            if let path = group.folderPath, !path.isEmpty {
                paths[id] = path
            } else if folders[id] == nil, !group.folderName.isEmpty {
                if let parent = plan.scanParents?[id] {
                    folders[id] = (group.folderName, parent)
                } else {
                    paths[id] = group.folderName
                }
            }
        }
        for root in plan.roots where !root.name.isEmpty {
            if let parent = root.parentId, !root.name.contains("/"), folders[root.folderId] == nil {
                folders[root.folderId] = (root.name, parent)
            }
            if root.name.hasPrefix("/") { paths[root.folderId] = root.name }
            else if folders[root.folderId] == nil, paths[root.folderId] == nil {
                paths[root.folderId] = root.name
            }
        }
    }

    private func directory(_ id: String?) -> String? {
        guard var current = id else { return nil }
        var names: [String] = []
        var seen = Set<String>()
        var base: String?
        while seen.insert(current).inserted {
            if current == provider?.rootId {
                base = "/"
                break
            }
            if provider?.idsArePaths == true, current.hasPrefix("/") { base = current; break }
            if let path = paths[current] { base = path; break }
            guard let folder = folders[current] else { break }
            names.append(folder.name)
            current = folder.parent
        }
        return Self.join(base, children: names.reversed())
    }

    private static func join(_ base: String?, children: [String]) -> String? {
        guard !children.isEmpty else { return base }
        let prefix = base ?? "…"
        return (prefix.hasSuffix("/") ? prefix : prefix + "/") + children.joined(separator: "/")
    }

    func source(_ action: PlanAction) -> (name: String, parent: String?, isFolder: Bool) {
        let entry = action.parentId.flatMap { listings[$0] }?.first { $0.fileId == action.fileId }
        let isFolder = entry?.isDir ?? (action.kind == "folder" || action.kind == LibraryDestination.kind
                                        || action.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove)
        let group = groups[action.groupId]
        let knownItem = isFolder || provider?.idsArePaths == true ? directory(action.fileId) : nil
        let name = entry?.fileName ?? knownItem.map(DrivePaths.nameOf) ?? (action.oldName.isEmpty ? action.newName : action.oldName)
        var parent = directory(action.parentId)
        if parent == nil, let path = knownItem, path.hasPrefix("/"), path != "/" {
            parent = DrivePaths.parentOf(path)
        }
        // Older actions sometimes stored the work's path as a fallback for a different parent.
        if parent == nil, let path = action.folderPath, !path.isEmpty,
           path != group?.folderPath || action.parentId == group?.folderId && action.parentId != nil {
            parent = path
        }
        return (name, parent, isFolder)
    }

    func destination(_ action: PlanAction) -> String? {
        var current = action
        var children: [String] = []
        var seen = Set<String>()
        while true {
            let label = current.destLabel.flatMap { value -> String? in
                guard !value.isEmpty, value != current.destRef,
                      provider?.idsArePaths == true || value != current.destParentId else { return nil }
                return value
            }
            if let label, label.hasPrefix("/") { return Self.join(label, children: children.reversed()) }
            guard let ref = current.destRef else {
                let id = current.destParentId ?? current.parentId
                var base = directory(id)
                if base == nil, id != nil, id == current.parentId, current.op != "mkdir" {
                    base = source(current).parent
                }
                return Self.join(base ?? label, children: children.reversed())
            }
            guard seen.insert(ref).inserted, let mkdir = actions[ref], mkdir.op == "mkdir" else {
                return Self.join(label, children: children.reversed())
            }
            children.append(mkdir.newName)
            current = mkdir
        }
    }
}

/// 扫描完成页使用同一账号的预览卡片，统计范围只包含本次写入的计划涉及的作品。
struct ScanCompletionReport: Sendable {
    struct Item: Identifiable, Sendable {
        let id: PreviewWorkspaceScope.Work.ID
        let title: String
        let poster: String?
        let badge: String
        let detail: String
    }

    let total: Int
    let recognized: Int
    let ready: Int
    let pending: Int
    let attention: [Item]
    let covers: [Item]

    var allClear: Bool { total > 0 && ready == total && attention.isEmpty }
    var summary: String {
        if total == 0 { return "没有待预览的作品" }
        if allClear { return "\(ready) 部全部可直接整理" }
        if pending > 0 { return "\(ready) 部可直接整理，\(pending) 部待你确认" }
        if ready == 0 { return "暂无已勾选的整理操作" }
        return "\(ready) 部可直接整理"
    }

    static func build(for plan: ScrapePlan, peers: [ScrapePlan], grouped: Bool) async -> Self {
        let plans = [plan] + peers.filter {
            $0.id != plan.id && $0.accountId == plan.accountId && $0.provider == plan.provider
                && $0.scanBinding == plan.scanBinding
        }
        let cards = PreviewWorkspaceScope.cards(in: plans).filter { $0.sources.contains { $0.id.plan == plan.id } }
        let included = Set(cards.flatMap { $0.sources.map(\.id.plan) })
        let inputs = plans.filter { included.contains($0.id) }.map { PreviewWorkspaceScope.CardSource(plan: $0, grouped: grouped) }
        let info = await PreviewWorkspaceScope.CardSource.details(for: cards, in: inputs)
        let executable = Set(ExecutionEngine.executableActionIds(plan: plan))
        let selected = Set(plan.actions.lazy.filter { executable.contains($0.id) }.map(\.groupId))
        let pendingActions = PreviewVersions.pendingActionsByGroup(in: plan)
        let reserved = Set(plan.submittedActionIds ?? [])
        let conflicts = Set(ConflictDetector.detect(in: plan.actions.filter { !$0.done && !reserved.contains($0.id) })
            .flatMap(\.actionIds))
        var recognized = 0, ready = 0, pending = 0
        var reviews: [Item] = [], versions: [Item] = [], covers: [Item] = []
        for card in cards {
            if Task.isCancelled { break }
            let group = card.primary.group
            let local = card.sources.filter { $0.id.plan == plan.id }
            let actions = local.flatMap { pendingActions[$0.id.group] ?? [] }
            let issue = actions.first { $0.op == "unmatched" || $0.blocked != nil || conflicts.contains($0.id) }
            let duplicate = info[card.id]?.duplicateSets.first
            let review = group.needsManualMatchReview || issue != nil || duplicate != nil
            let actionable = !review && local.contains { selected.contains($0.id.group) }
            if group.kind != "unmatched" { recognized += 1 }
            if actionable { ready += 1 }
            if review { pending += 1 }
            let data = info[card.id]
            let heading = PreviewWorkspaceScope.CardHeading(title: group.title, year: group.year, poster: group.posterPath,
                kind: group.kind, info: data, metadata: nil)
            let name = heading.title.isEmpty ? group.folderName : heading.title
            let isVersion = data?.multipleVersions == true
            let skipped = local.compactMap { work -> String? in
                if case let .skipped(reason) = work.group.archiveScanStatus { return reason }
                return nil
            }.first
            let detail: String
            let badge: String
            if let duplicate {
                badge = duplicate.verified ? "重复" : "疑似重复"
                detail = "\(duplicate.ids.count) 份片源，请在待手动识别中选择保留哪一份"
            } else if review {
                badge = "待确认"
                detail = group.confirmReasons.first ?? issue?.blocked ?? (issue.map { conflicts.contains($0.id) } == true
                    ? "需要确认命名冲突" : "需要确认匹配结果")
            } else if let skipped {
                badge = "归档提示"
                detail = skipped
            } else {
                badge = isVersion ? "多版本" : (data?.unverifiedCopies == true ? "同名待核实" : (data?.hasCopies == true ? "重复视频" : ""))
                let files = data?.scannedFiles?.count ?? PreviewVersions.videoActions(actions).count
                detail = "\(card.sources.count) 个来源 · \(files) 个文件"
            }
            let item = Item(id: card.id, title: name, poster: heading.poster, badge: badge, detail: detail)
            covers.append(item)
            if review || skipped != nil { reviews.append(item) }
            else if !badge.isEmpty { versions.append(item) }
        }
        return Self(total: cards.count, recognized: recognized, ready: ready, pending: pending,
                    attention: reviews + versions, covers: reviews.isEmpty && versions.isEmpty ? covers : [])
    }
}

/// 只给轮播窗口提供可见索引，跨越末尾时仍保留原作品身份。
enum ScanPosterWindow {
    static let capacity = 4
    enum Motion { case still, floating, scrolling }

    static func motion(count: Int, enabled: Bool) -> Motion {
        guard enabled && count > 0 else { return .still }
        return count > capacity ? .scrolling : .floating
    }

    static func indices(count: Int, start: Int) -> [Int] {
        guard count > 0 else { return [] }
        let first = (start % count + count) % count
        return (0..<min(count, capacity)).map { (first + $0) % count }
    }
}
