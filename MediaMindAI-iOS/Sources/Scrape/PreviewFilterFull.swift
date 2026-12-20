import Foundation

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
        let primary: Work
        var sources: [Work]
        var id: Work.ID { primary.id }
    }

    /// 只合并可靠身份。来源自己的勾选、策略和操作 ID 始终独立。
    static func cards(in plans: [ScrapePlan]) -> [Card] {
        struct Identity: Hashable {
            let account: String
            let binding: String?
            let kind: String
            let media: Int
        }
        var index: [Identity: Int] = [:]
        var result: [Card] = []
        for plan in plans {
            let account = accountKey(provider: plan.provider, accountID: plan.accountId)
            for work in works(in: [plan]) {
                let group = work.group
                let media = group.kind == "collection" ? group.collectionId : group.tmdbId
                if !group.needsManualMatchReview, let media, media > 0, ["tv", "movie", "collection"].contains(group.kind) {
                    let key = Identity(account: account, binding: plan.scanBinding, kind: group.kind, media: media)
                    if let position = index[key] {
                        result[position].sources.append(work)
                        continue
                    }
                    index[key] = result.count
                }
                result.append(Card(primary: work, sources: [work]))
            }
        }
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
        let ready: [Work]
        let manual: [Work]
        let selected: Set<Work.ID>
        let readyCards: [Card]
        var selectedCardCount: Int {
            readyCards.filter { card in card.sources.contains { selected.contains($0.id) } }.count
        }
        private let categories: [Work.ID: String]
        private let animatedMovies: Set<Work.ID>

        init(_ drafts: [ScrapePlan]) {
            sources = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, $0) })
            var selection = Set<Work.ID>()
            var labels: [Work.ID: String] = [:]
            var animation = Set<Work.ID>()
            for draft in drafts {
                let ids = Set(ExecutionEngine.executableActionIds(plan: draft))
                for action in draft.actions where ids.contains(action.id) {
                    selection.insert(.init(plan: draft.id, group: action.groupId))
                }
                for group in draft.groups {
                    let id = Work.ID(plan: draft.id, group: group.id)
                    labels[id] = PreviewSectionGrouping.category(plan: draft, group: group)
                    if group.kind == "movie",
                       PreviewFilter.isAnimation(group, sourceName: PreviewSectionGrouping.source(plan: draft, group: group)?.name ?? "") {
                        animation.insert(id)
                    }
                }
            }
            let all = works(in: drafts).sorted {
                if $0.group.id == $1.group.id && $0.group.title == $1.group.title { return $0.id.plan < $1.id.plan }
                return PreviewSectionGrouping.ordered($0.group, $1.group)
            }
            categories = labels
            animatedMovies = animation
            manual = all.filter { $0.group.needsManualMatchReview }
            ready = all.filter { !$0.group.needsManualMatchReview }
            selected = selection.intersection(ready.map(\.id))
            let rank = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1.id, $0) })
            readyCards = cards(in: drafts).filter { !$0.primary.group.needsManualMatchReview }
                .sorted { rank[$0.id, default: 0] < rank[$1.id, default: 0] }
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
            let rows = isManual ? manual.map { Card(primary: $0, sources: [$0]) } : readyCards
            let matches = rows.compactMap { card -> Card? in
                let visible = card.sources.filter {
                    (isManual || category == nil || categories[$0.id] == category || (animation && animatedMovies.contains($0.id)))
                        && PreviewFilter.matches($0.group, query: query)
                }
                guard let first = visible.first else { return nil }
                return Card(primary: first, sources: visible)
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
                if count > 1 {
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

    struct CardInfo: Sendable {
        let status: String
        var count: Int = 0
        var multipleVersions = false
        var hasCopies = false
        var unverifiedCopies = false
        var scannedFiles: ScannedFiles?
        var lookup: CardLookup?
    }

    // 用计划快照和分组设置驱动计算。布局切换、滚动和扫描进度均不参与。
    struct CardSource: Equatable, Sendable {
        let plan: ScrapePlan
        let grouped: Bool

        func details() async -> [String: CardInfo] {
            let single = works(in: [plan]).map { Card(primary: $0, sources: [$0]) }
            let result = await Self.details(for: single, in: [self])
            return Dictionary(uniqueKeysWithValues: result.map { ($0.key.group, $0.value) })
        }

        static func details(for cards: [Card], in inputs: [Self]) async -> [Work.ID: CardInfo] {
            guard let grouped = inputs.first?.grouped else { return [:] }
            let combined = Set(cards.filter { $0.sources.count > 1 }.flatMap { $0.sources.map(\.id.plan) })
            var actions: [Work.ID: [PlanAction]] = [:]
            var stats: [Work.ID: ScannedFiles] = [:]
            var movies: [Work.ID: PreviewVersions.MoviePreview] = [:]
            var sizes: [String: [String: Int64]] = [:]
            var evidence: [String: [String: DuplicateRetentionPlanner.Video]] = [:]
            for input in inputs {
                guard !Task.isCancelled else { return [:] }
                let plan = input.plan
                let pending = PreviewVersions.pendingActionsByGroup(in: plan)
                let inventory = scannedFiles(in: plan)
                let releases = PreviewVersions.moviePreviews(plan: plan, actionsByGroup: pending)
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
                        for file in PreviewVersions.videoActions(local) {
                            guard let id = file.fileId, !omitted.contains(id) else { continue }
                            if !seen.insert(id).inserted { omitted.insert(id); continue }
                            let key = videos[id]?.key
                            if let key, !contents.insert(key).inserted { omitted.insert(id); continue }
                            // 同名同规格而缺少内容证据时，仅在版本统计中暂不重复计数。
                            guard card.sources.count > 1, !file.oldName.isEmpty else { continue }
                            let signature = PreviewVersions.SourceSignature(file, folder: source.group.folderName)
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
                fill(&info, group: group, items: items, grouped: grouped)
                if group.kind == "movie" {
                    info.multipleVersions = card.sources.count == 1 && !info.hasCopies
                        ? (movies[card.id]?.versions.count ?? 0) > 1
                        : versions.count > 1 && PreviewVersions.movieVersions(versions).count > 1
                }
                result[card.id] = info
            }
            return result
        }

        private static func fill(_ info: inout CardInfo, group: PlanGroup, items: [PlanAction], grouped: Bool) {
            switch group.kind {
            case "tv":
                let seasons = PreviewVersions.seasonBuckets(items, folder: group.folderName, grouped: grouped)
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
        guard !a.done else { return false }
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

        for a in plan.actions {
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

    public static func source(plan: ScrapePlan, group: PlanGroup) -> PlanRoot? {
        if let sid = group.sourceRootId, let hit = plan.roots.first(where: { $0.folderId == sid }) {
            return hit
        }
        let groupPaths: [String] = (group.folderId.map { [$0] } ?? []) + plan.actions.filter { $0.groupId == group.id }.flatMap { a in
            [a.fileId, a.parentId].compactMap { $0 }
        }
        let matched = plan.roots.filter { root in
            let prefix = "/" + root.folderId.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
            return groupPaths.contains { p in
                p == root.folderId || (root.folderId.hasPrefix("/") && p.hasPrefix(prefix))
            }
        }
        return matched.max(by: { $0.folderId.count < $1.folderId.count }) ?? (plan.roots.count == 1 ? plan.roots[0] : nil)
    }

    public static func category(plan: ScrapePlan, group: PlanGroup) -> String {
        let sourceName = source(plan: plan, group: group)?.name ?? ""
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
        if !bySource {
            return order.compactMap { type in
                let list = sorted.filter { category(plan: plan, group: $0) == type }
                return list.isEmpty ? nil : Section(key: "type:\(type)", title: type, groups: list)
            }
        }
        let grouped = Dictionary(grouping: sorted) { source(plan: plan, group: $0)?.folderId ?? "" }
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

/// 详情页按源文件名展示原编号，目标编号取自当前计划。
struct EpisodeNumberPreview: Equatable {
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
                                        poster: group.posterPath, detail: reason, season: versionSeason))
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

    private static let sourceRules = rules([
        ("非蓝光", #"NON[ ._-]*BLU[ ._-]*RAY|非蓝光"#),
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

    private static func coveredEpisodes(source: String, target: String, primary: Int, season: Int?) -> [Int] {
        func matching(_ name: String) -> [Int]? {
            guard !name.isEmpty, let range = EpisodeRangeParser.parse(name), range.primaryEpisode == primary,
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

    static func episodeVersions(
        for items: [PlanAction],
        releaseDirName: String,
        expectedEpisodes: ClosedRange<Int>? = nil,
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
        let fields: [Feature] = [.dynamicRange, .frameRate, .resolution, .audio]
        var entriesBySpec: [Specification: [Entry]] = [:]
        var detailsByFile: [String: Specification] = [:]
        for action in items {
            let file = File(action: action, releaseDirectory: releaseDirName)
            let ext = (file.sourceName as NSString).pathExtension.lowercased()
            let details = specification(for: file, ignoreExtension: true)
            let spec = Specification(values: Feature.allCases.map { feature in
                if feature == .dynamicRange && details[feature].isEmpty { return "SDR" }
                return fields.contains(feature) ? details[feature] : ""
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
            if formats.count > 1, let expectedEpisodes {
                let numbers = entries.flatMap(\.episodes)
                canCombine = entries.allSatisfy { !$0.episodes.isEmpty }
                    && numbers.count == expectedEpisodes.count && Set(numbers).count == numbers.count
                    && numbers.allSatisfy(expectedEpisodes.contains)
            } else {
                canCombine = false
            }
            let sets = canCombine ? [entries] : Array(formats.values)
            for set in sets {
                let splitByFolder = Dictionary(grouping: set, by: \.copySlot).values.contains {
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
        return Dictionary(grouping: plan.actions.lazy.filter { !submitted.contains($0.id) }, by: \.groupId)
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
                    hasVersions = seasonBuckets(actions, folder: group.folderName, grouped: source.grouped)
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

    static func seasonBuckets(_ actions: [PlanAction], folder: String, grouped: Bool,
                              expectedEpisodeRange: (Int) -> ClosedRange<Int>? = { _ in nil }) -> [SeasonBucket] {
        // Resolve missing numbers once per file, never inside the sort comparator.
        var seasons: [Int: [PlanAction]] = [:]
        var keys: [String: (episode: Int, label: String)] = [:]
        for action in PreviewVersions.videoActions(actions) {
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
        return seasons.keys.sorted().map { season in
            let items = (seasons[season] ?? []).sorted(by: fileOrder)
            let rows = PreviewVersions.rowsByEpisode(items, episodeKey: key)
            let pending = items.lazy.filter { $0.op == "unmatched" && $0.blocked != nil }.count
            let variety = rows.contains { $0.files.count > 1 && $0.files.contains { VarietyTag.parse($0.oldName) != nil } }
            // 文件规格只用于拆分真实版本，不能凭不同规格把互补的集数拆成多个版本。
            let multi = items.count > 1 && hasEpisodeOverlap(rows, season: season) {
                keys[$0.fileId ?? $0.id]?.episode
            }
            let needsLabels = multi && !variety && pending == 0 && (grouped || rows.count < items.count)
            // TMDB counts only affect whether a mixed-format season can be joined.
            let mixed = needsLabels && Set(items.lazy.map {
                (($0.oldName.isEmpty ? $0.newName : $0.oldName) as NSString).pathExtension.lowercased()
            }).count > 1
            let expected = mixed ? expectedEpisodeRange(season) : nil
            let versions = needsLabels
                ? PreviewVersions.episodeVersions(for: items, releaseDirName: folder,
                                                 expectedEpisodes: expected, episodeKey: key)
                : []
            return SeasonBucket(season: season, items: items, rows: rows, pendingCount: pending,
                                inlineVariety: variety, hasMultiVersion: multi, mixedFormats: mixed,
                                expected: expected, versions: versions)
        }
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
        let trackCount = firstMatch(audioCountRules, in: stem) ?? firstMatch(audioCountRules, in: directory) ?? ""
        let fileTracks = StandardNaming.previewAudioTracks(in: stem)
        let tracks = fileTracks.isEmpty ? StandardNaming.previewAudioTracks(in: directory) : fileTracks
        let audio = [language, tracks, trackCount].filter { !$0.isEmpty }.joined(separator: " ")
        let fileEdition = EditionParser.parseEditions(stem)
        let edition = fileEdition.displayLabel.isEmpty ? EditionParser.parseEditions(directory) : fileEdition
        let editionLabels = edition.editions.filter { !$0.hasPrefix("IMAX") && $0 != "Open Matte" }
            + (edition.threeD.map { [$0] } ?? [])
        let remux = firstMatch(remuxRules, in: stem) ?? firstMatch(remuxRules, in: directory) ?? ""
        let release = (editionLabels + [remux, info.uhd]).filter {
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
