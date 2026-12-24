import Foundation

/// 统一收口「待手动确认」安全门禁：
/// - 识别失败（unmatched）
/// - 原名称中的年份 / TMDB ID 与匹配结果矛盾
/// - 启用标准命名规范时，缺少分辨率来源依据或分辨率/HDR 标注矛盾
/// 待手动确认的作品自动取消执行勾选，禁止未经确认写入云盘。
public enum ManualConfirmation {
    private static let yearRegex = try? NSRegularExpression(pattern: #"(?<!\d)(19\d{2}|20\d{2})(?!\d)"#)

    // A four-digit database ID is not a release year.
    fileprivate static func removingIDTags(from name: String) -> String {
        name.replacingOccurrences(
            of: #"(?i)(?:(?:tv|movie)[. _-]+)?(?:tmdb|tvdb|douban|bangumi|bgm)(?:id)?[-_:=\s]*(?:(?:tv|movie|collection)[-_:=\s]+)?[0-9]+"#,
            with: "", options: .regularExpression)
    }

    public static func evaluateGroup(
        _ group: PlanGroup,
        actions: [PlanAction],
        standardSpec: Bool = false,
        checkYear: Bool = true
    ) -> [String] {
        if group.kind == "unmatched" { return [group.warn ?? "未能自动识别影视信息"] }
        var reasons = actions.compactMap { !$0.done && $0.op == "unmatched" ? $0.blocked : nil }
        let sourceHint = !group.folderName.isEmpty
            ? group.folderName
            : (actions.first(where: { $0.kind == "file" })?.oldName ?? "")

        let embeddedId = MediaParser.parse(sourceHint).tmdbId
        if let embeddedId, let tmdbId = group.tmdbId, embeddedId != tmdbId {
            reasons.append("原名称包含 TMDB \(embeddedId)，与当前匹配 TMDB \(tmdbId) 矛盾")
        }

        if checkYear, let rx = yearRegex, let matchedYear = Int(group.year) {
            let title = removingIDTags(from: sourceHint)
            let matches = rx.matches(in: title, range: NSRange(title.startIndex..<title.endIndex, in: title))
            let sourceYears = Array(Set(matches.compactMap { m -> Int? in
                guard let r = Range(m.range(at: 1), in: title) else { return nil }
                return Int(title[r])
            })).sorted()
            let yText = sourceYears.map(String.init).joined(separator: "/")
            if group.kind == "tv", let season = group.matchedSeason {
                // 来源允许使用整剧首播年或所选季的年份。季表缺日期时不拿首季年份误判。
                if let year = season.year, !sourceYears.isEmpty, !sourceYears.contains(year), !sourceYears.contains(matchedYear) {
                    reasons.append("原名称年份（\(yText)）与 TMDB 第 \(season.number) 季年份（\(year)）不符")
                }
            } else if !sourceYears.isEmpty && !sourceYears.contains(where: { abs($0 - matchedYear) <= 1 }) {
                reasons.append("原名称年份（\(yText)）与 TMDB 年份（\(matchedYear)）不符")
            }
        }

        if standardSpec {
            let fileActions = actions.filter { $0.kind == "file" && $0.op == "rename" && !$0.done }
            for a in fileActions {
                let (stem, _) = MediaParser.splitNameExt(a.oldName)
                let v = StandardNaming.parseVersion(fileStem: stem, releaseDirName: group.folderName.isEmpty ? nil : group.folderName)
                if v.needsConfirm, let r = v.confirmReason {
                    reasons.append("\(a.oldName)：\(r)")
                }
            }
        }

        var seen: Set<String> = []
        return reasons.filter { seen.insert($0).inserted }
    }

    public static func isPendingConfirmation(_ group: PlanGroup, actions: [PlanAction]) -> Bool {
        group.needsManualMatchReview || actions.contains(where: { !$0.done && $0.op == "unmatched" })
    }

    /// 为计划写入确认标记并自动取消待确认分组的执行勾选，阻止未经确认写入云盘。
    public static func applyGate(to plan: ScrapePlan, standardSpec: Bool = false, groupIds: Set<String>? = nil) -> ScrapePlan {
        let byGroup = Dictionary(grouping: plan.actions, by: \.groupId)
        var blockedGroups: Set<String> = []
        var nextGroups: [PlanGroup] = []

        for g in plan.groups {
            if let groupIds, !groupIds.contains(g.id) {
                nextGroups.append(g)
                continue
            }
            let acts = byGroup[g.id] ?? []
            let detected = evaluateGroup(g, actions: acts, standardSpec: standardSpec)
            var seen: Set<String> = []
            let allReasons = (g.confirmReasons + detected).filter { seen.insert($0).inserted }
            let needConfirm = g.needsManualMatchReview || !allReasons.isEmpty
            if needConfirm { blockedGroups.insert(g.id) }
            var copy = g
            copy.confirmRequired = needConfirm && g.kind != "unmatched"
            copy.confirmReasons = allReasons
            if copy.warn == nil, let firstReason = allReasons.first { copy.warn = firstReason }
            nextGroups.append(copy)
        }

        var out = plan
        out.groups = nextGroups
        guard !blockedGroups.isEmpty else { return out }
        out.actions = plan.actions.map { a in
            guard blockedGroups.contains(a.groupId) && !a.done && a.selected else { return a }
            var c = a
            c.selected = false
            return c
        }
        return out
    }
}

extension PlanGroup {
    var needsManualMatchReview: Bool { kind == "unmatched" || confirmRequired }

    // 年份待确认由系统整组取消勾选，手动确认后不能把它当成用户取消整理。
    var awaitingSeasonYearConfirmation: Bool {
        kind == "tv" && confirmRequired && !confirmReasons.isEmpty &&
            confirmReasons.allSatisfy { $0.hasPrefix("原名称年份（") }
    }

    var manualReviewReasons: [String] {
        var seen = Set<String>()
        return (confirmReasons + [warn].compactMap { $0 })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    var reviewCandidate: MatchInfo? {
        guard kind == "movie" || kind == "tv", let tmdbId, tmdbId > 0 else { return nil }
        return MatchInfo(kind: kind, id: tmdbId, title: title, year: year)
    }
}

extension ScrapePlan {
    func manualMatchSource(for group: PlanGroup, restrictedTo ids: Set<String>? = nil) -> ManualMatchSource {
        let eligible = manualMatchActions(groupId: group.id).filter { ids?.contains($0.id) ?? true }
        let names = manualSourceNames(for: eligible)
        let sample = names.firstIndex { !$0.isEmpty }.map { eligible[$0] }
        let folder = manualSourceFolder(for: group, sample: sample ?? eligible.first)
        return ManualMatchSource(id: group.id, folderName: folder.name, folderPath: folder.path, names: names)
    }

    // 移动动作可能携带计划名，识别依据和手动识别都只使用扫描快照中的原名。
    func manualSourceNames(for files: [PlanAction]) -> [String] {
        let parents = Set(files.lazy.filter { $0.op == "move" }.compactMap(\.parentId))
        var originals: [String: String] = [:]
        for parent in parents {
            for entry in scanListings?[parent] ?? [] where !entry.isDir {
                originals[entry.fileId] = entry.fileName
            }
        }
        return files.map { action in
            action.op == "move" ? (action.fileId.flatMap { originals[$0] } ?? "") : action.oldName
        }
    }

    func manualSourceFolder(for group: PlanGroup, sample action: PlanAction?) -> (name: String, path: String) {
        if group.folderId == nil {
            // 散片的作品目录名可能已经是计划目标，来源只能用扫描时的父目录。
            var path = roots.first { $0.folderId == action?.parentId }?.name ?? ""
            if let parentPath = action?.folderPath, !parentPath.isEmpty, parentPath != group.folderPath {
                path = parentPath
            }
            let folderName = path.split(separator: "/").last.map(String.init) ?? ""
            return (folderName, path)
        }
        let path = group.folderPath ?? ""
        return (group.folderName, path.isEmpty ? group.folderName : path)
    }
}

enum ManualExternalID: Equatable {
    case imdb(String)
    case tvdb(Int)

    init?(query: String) {
        let input = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var token = input
        if let url = URLComponents(string: input), let host = url.host {
            let parts = url.path.split(separator: "/")
            guard ["https", "http"].contains(url.scheme ?? ""),
                  ["imdb.com", "www.imdb.com", "m.imdb.com"].contains(host),
                  parts.count == 2, parts[0] == "title" else { return nil }
            token = String(parts[1])
        }
        if token.range(of: #"^tt[0-9]{7,10}$"#, options: .regularExpression) != nil {
            self = .imdb(token)
        } else if token == input,
                  token.range(of: #"^tvdb(?:id)?[-:= ]+[0-9]{1,9}$"#, options: .regularExpression) != nil,
                  let id = Int(token.drop(while: { !$0.isNumber })), id > 0 {
            self = .tvdb(id)
        } else {
            return nil
        }
    }

    func match(kind: String, client: TmdbClient) async -> MatchInfo? {
        switch self {
        case let .imdb(id): return await client.findByImdbId(id, preferKind: kind)
        case let .tvdb(id): return await client.findByExternalId(String(id), source: "tvdb_id", preferKind: kind)
        }
    }
}

/// 原名称中的线索仅用于人工核对，不参与候选排序或执行门禁。
public struct ManualMatchSource: Identifiable, Sendable {
    let folderName: String
    let names: [String]
    public let id: String
    let folderPath: String
    let sampleName: String?
    let folder: NameClues
    let file: NameClues?

    init(id: String, folderName: String, folderPath: String, sampleName: String?) {
        self.init(id: id, folderName: folderName, folderPath: folderPath, names: sampleName.map { [$0] } ?? [])
    }

    init(id: String, folderName: String, folderPath: String, names: [String]) {
        let sampleName = names.first { !$0.isEmpty }
        self.folderName = folderName
        self.names = names
        self.id = id
        self.folderPath = folderPath.isEmpty ? folderName : folderPath
        self.sampleName = sampleName
        self.folder = NameClues(folderName)
        self.file = sampleName.map(NameClues.init)
    }

    struct Comparison: Sendable {
        let text: String
        let differs: Bool
    }

    struct NameClues: Sendable {
        let parsed: ParsedMedia
        let episodeLabel: String?
        let tmdb: (kind: String?, id: Int)?

        let externalReferences: [Comparison]

        init(_ name: String) {
            let ids = ExternalIdExtractor.fromName(name)
            tmdb = ids.tmdbId.map { (ids.tmdbKind, $0) }
            externalReferences = [
                ids.imdbId.map { "来源 IMDb · \($0)" },
                ids.tvdbId.map { "来源 TVDB · tvdb-\($0)" }
            ].compactMap { $0 }.map { Comparison(text: $0, differs: false) }
            let title = ManualConfirmation.removingIDTags(from: name)
            let media = MediaParser.parse(title)
            parsed = media
            if let range = EpisodeRangeParser.parse(title), range.airDate == nil, !range.episodes.isEmpty {
                episodeLabel = EpisodeNumberPreview.code(season: range.season, episodes: range.episodes)
            } else {
                episodeLabel = media.episode.map { EpisodeNumberPreview.code(season: media.season, episodes: [$0]) }
            }
        }

        func compared(with candidate: MatchInfo?) -> [Comparison] {
            guard let candidate else {
                var clues: [String] = []
                if let year = parsed.year { clues.append("来源年份 · \(year)") }
                if let kind = tmdb?.kind { clues.append("来源类型 · " + (kind == "tv" ? "剧集" : "电影")) }
                if let id = tmdb?.id { clues.append("来源 TMDB · \(id)") }
                if let episodeLabel { clues.append("来源集号 · \(episodeLabel)") }
                return clues.map { Comparison(text: $0, differs: false) } + externalReferences
            }
            var rows: [Comparison] = []
            let candidateType = candidate.kind == "tv" ? "剧集" : "电影"
            if let year = parsed.year {
                if let candidateYear = Int(candidate.year) {
                    let differs = candidateYear != year
                    rows.append(.init(text: differs ? "来源年份 \(year)，候选 \(candidateYear)" : "年份一致 · \(year)", differs: differs))
                } else {
                    rows.append(.init(text: "来源年份 \(year)，候选年份未知", differs: false))
                }
            }
            if let tmdb {
                if let kind = tmdb.kind {
                    let sourceType = kind == "tv" ? "剧集" : "电影"
                    let differs = kind != candidate.kind
                    rows.append(.init(text: differs ? "来源类型为\(sourceType)，候选为\(candidateType)" : "类型一致 · \(sourceType)", differs: differs))
                }
                let differs = tmdb.id != candidate.id
                rows.append(.init(text: differs ? "来源 TMDB \(tmdb.id)，候选 \(candidate.id)" : "TMDB 编号一致 · \(tmdb.id)", differs: differs))
            }
            if let number = episodeLabel {
                let differs = candidate.kind == "movie"
                rows.append(.init(text: differs ? "来源含集号 \(number)，候选为电影" : "来源集号 · \(number)", differs: differs))
            }
            return rows + externalReferences
        }
    }
}

/// 原始片源线索和选中的数据库条目分开保存。改搜索框或换候选不会改变来源列。
struct ManualMatchFacts: Sendable {
    let title: String
    let year: Int?
    let kind: String?
    let seasons: Set<Int>
    let episodes: Set<Int>
    let fileCount: Int
    let inferredFromNumbers: Bool
    let titleFromFolder: Bool
    let seasonFromFile: Bool
    let chapter: SeasonChapter?
    var season: Int? { seasons.count == 1 ? seasons.first : nil }
    var mixed: Bool { seasons.count > 1 }

    init(folder: String, files: [String], sourceKind: String?) {
        let names = files.filter { !$0.isEmpty }
        let directory = ManualConfirmation.removingIDTags(from: folder)
        let sample = names.first.map { ManualConfirmation.removingIDTags(from: $0) } ?? ""
        let parsed = MediaParser.parse(sample)
        let folderHint = InstallmentHint(MediaParser.parse(directory))
        chapter = folderHint.chapter ?? SeasonChapter(parsed)
        let tvContext = sourceKind == "tv" || parsed.episode != nil
        let folderSeason = tvContext ? folderHint.number : MediaParser.seasonFromName(directory)
        var foundSeasons = Set<Int>(), foundEpisodes = Set<Int>()
        var fileSeasonFound = false
        // 同集多版本只算一集，连集文件按实际覆盖的集号计算。
        for name in names {
            if Task.isCancelled { break }
            let number: Int?
            if let range = EpisodeRangeParser.parse(name), range.airDate == nil {
                number = range.season ?? InstallmentHint(MediaParser.parse(name)).number
                foundEpisodes.formUnion(range.episodes)
            } else {
                let item = name == names.first ? parsed : MediaParser.parse(name)
                number = item.season ?? (tvContext ? InstallmentHint(item).number : nil)
                if let episode = item.episode { foundEpisodes.insert(episode) }
            }
            if number != nil { fileSeasonFound = true }
            if let season = number ?? folderSeason { foundSeasons.insert(season) }
        }
        if foundSeasons.isEmpty, let folderSeason { foundSeasons.insert(folderSeason) }
        let tagged = ExternalIdExtractor.fromName(names.first ?? "").tmdbKind ?? ExternalIdExtractor.fromName(folder).tmdbKind
        // 电影名中的 Special Edition 不能当作剧集特别篇。
        if (tagged ?? sourceKind) == "movie", foundEpisodes.isEmpty, foundSeasons == [0] {
            foundSeasons.removeAll()
        }
        let numbered = foundEpisodes.isEmpty ? ScannerTvAndBdmv.suspectedEpisodes(folder: folder, files: names) : [:]
        inferredFromNumbers = !numbered.isEmpty
        foundEpisodes.formUnion(numbered.values)
        let tv = !foundSeasons.isEmpty || !foundEpisodes.isEmpty
        kind = tagged ?? (tv ? "tv" : (["tv", "movie"].contains(sourceKind ?? "") ? sourceKind : nil))
        seasons = foundSeasons
        episodes = foundEpisodes
        fileCount = files.count
        year = parsed.year ?? MediaParser.parse(directory).year
        let season = foundSeasons.count == 1 ? foundSeasons.first : nil
        let fileTitle = Self.cleanTitle(sample, season: season)
        let folderTitle = Self.cleanTitle(directory, season: season)
        let useFolder = !folderTitle.isEmpty && !ScannerTreeEngine.isCategoryDir(folder)
            && (!numbered.isEmpty || fileTitle.isEmpty || (tv && folderTitle.range(of: #"\p{Han}"#, options: .regularExpression) != nil
                && fileTitle.range(of: #"\p{Han}"#, options: .regularExpression) == nil))
        titleFromFolder = useFolder
        seasonFromFile = fileSeasonFound
        title = useFolder ? folderTitle : fileTitle
    }

    static func cleanTitle(_ raw: String, season: Int?) -> String {
        let stripped = raw.replacingOccurrences(of: #"(?i)[【\[][^】\]]*(?:发布|www\.|\.com|\.net|\.org|全\s*\d+\s*集|杜比视界|国语音轨|繁英字幕|简繁字幕)[^】\]]*[】\]]"#,
            with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(?:第\s*[零一二两三四五六七八九十百\d]+\s*季|(?<![a-z0-9])(?:season|s)\s*\d{1,2}(?!\d)).*$"#,
                with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return "" }
        var result = TitleDeobfuscator.bestQuery(stripped).title
        if let season, season > 0 {
            let hint = InstallmentHint(MediaParser.parse(result))
            if hint.number == season { result = hint.base }
            else { result = result.replacingOccurrences(of: #"(?:[ ._-]+|(?<=\p{Han}))0*"# + String(season) + "$", with: "", options: .regularExpression) }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var episodeLabel: String? {
        guard !mixed else { return "多季" }
        if let first = episodes.min() { return EpisodeNumberPreview.code(season: season, episodes: [first]) }
        return season.map { String(format: "S%02d", $0) }
    }

    func preferredSeason(in available: [ManualSeason], suggested: Int?, show: MatchInfo? = nil) -> Int? {
        guard !mixed else { return nil }
        if let show, let chapter, season == nil || season == 1,
           let mapped = chapter.season(in: available, show: show, year: year, count: episodes.count) { return mapped }
        if season == nil {
            let key = InstallmentHint.key(title)
            let named = available.filter { $0.name.count >= 2 && key.hasSuffix(InstallmentHint.key($0.name)) }
            if named.count == 1 { return named.first?.number }
        }
        if let hint = season ?? suggested {
            return available.isEmpty || available.contains { $0.number == hint } ? hint : nil
        }
        let matching = available.filter { $0.year != nil && $0.year == year }
        if matching.count == 1 { return matching.first?.number }
        return available.count == 1 ? available.first?.number : nil
    }

    func rankedMovies(_ matches: [MatchInfo]) -> [MatchInfo] {
        guard let year else { return matches }
        return matches.filter { Int($0.year) == year } + matches.filter { Int($0.year) != year }
    }
}

/// 只解释原始文件，不用候选作品的年份或默认季号补全缺失线索。
struct ManualMatchEvidence: Sendable {
    struct Row: Sendable {
        let label: String
        let origin: String
        let value: String?
    }

    let rows: [Row]
    let notes: [ManualMatchSource.Comparison]
    let names: [String]
    var examples: [String] {
        guard names.count > 3 else { return names }
        return [names[0], names[1], names[names.count - 1]]
    }

    init(source: ManualMatchSource, kind: String, candidate: MatchInfo? = nil) {
        func notes(_ clues: ManualMatchSource.NameClues, origin: String) -> [ManualMatchSource.Comparison] {
            clues.compared(with: candidate).compactMap { row in
                guard row.differs || clues.tmdb != nil || clues.externalReferences.contains(where: { $0.text == row.text }) else { return nil }
                return .init(text: "\(origin) · \(row.text)", differs: row.differs)
            }
        }
        self.notes = notes(source.folder, origin: "文件夹名") + (source.file.map { notes($0, origin: "文件名") } ?? [])
        let facts = ManualMatchFacts(folder: source.folderName, files: source.names, sourceKind: kind)
        names = source.names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let show = facts.kind == "tv"
        var result = [
            Row(label: show ? "剧名" : "片名",
                origin: facts.title.isEmpty ? "未识别" : facts.titleFromFolder ? "来自文件夹名" : "来自文件名",
                value: facts.title.isEmpty ? nil : facts.title),
            Row(label: "年份", origin: facts.year == nil ? "未找到" : source.file?.parsed.year != nil ? "来自文件名" : "来自文件夹名",
                value: facts.year.map(String.init))
        ]
        if show {
            let episodes = facts.episodes
            let range: String?
            if episodes.isEmpty {
                range = nil
            } else if facts.mixed {
                range = "多季"
            } else if let first = episodes.min(), let last = episodes.max() {
                let start = String(format: "%02d", first)
                let end = String(format: "%02d", last)
                let status = last - first + 1 == episodes.count ? "连续" : "不连续"
                range = first == last ? start : "\(start)–\(end) · \(status)"
            } else {
                range = nil
            }
            result.append(Row(label: "集号", origin: range == nil ? "文件名中未见" :
                                facts.inferredFromNumbers ? "来自文件名开头" : "来自文件名", value: range))
            result.append(Row(label: "季号", origin: facts.seasons.isEmpty ? "文件名中未见" :
                                facts.seasonFromFile ? "来自文件名" : "来自文件夹名",
                              value: facts.mixed ? "多季" : facts.season.map { $0 == 0 ? "特别篇" : "第 \($0) 季" }))
        }
        rows = result
    }
}

struct ManualMatchCheck {
    struct Row: Identifiable {
        let id: String
        let source: String?
        let remote: String?
        let reason: String?
        var typeConflict: Bool { id == "类型" && reason != nil }
        var complete: Bool { source != nil && remote != nil }
    }
    let rows: [Row]
    var differenceCount: Int { rows.filter { $0.reason != nil }.count }
    var consistent: Bool { differenceCount == 0 && rows.allSatisfy(\.complete) }
    var heading: String {
        if differenceCount > 0 { return "有 \(differenceCount) 项不一致" }
        return consistent ? "信息匹配一致" : "部分信息待核实"
    }

    static func typeConflict(source: ManualMatchFacts, candidate: MatchInfo) -> String? {
        guard let kind = source.kind, kind != candidate.kind else { return nil }
        return kind == "tv" ? "来源是剧集，当前选的是电影，请核对作品类型。"
                            : "来源是电影，当前选的是剧集，请核对作品类型。"
    }

    init(source: ManualMatchFacts, candidate: MatchInfo, selectedSeason: ManualSeason? = nil) {
        func compare(_ name: String, _ lhs: String?, _ rhs: String?,
                     reason: (String, String) -> String) -> Row {
            let message: String?
            if let lhs, let rhs, lhs != rhs { message = reason(lhs, rhs) } else { message = nil }
            return Row(id: name, source: lhs, remote: rhs, reason: message)
        }
        let sourceYear = source.year.map(String.init)
        let type = Row(id: "类型", source: source.kind.map { $0 == "tv" ? "剧集" : "电影" },
                       remote: candidate.kind == "tv" ? "剧集" : "电影",
                       reason: Self.typeConflict(source: source, candidate: candidate))
        if candidate.kind == "tv" {
            let seasonCode = source.season.map { String(format: "S%02d", $0) }
            let seasonReason: String?
            if let seasonCode, let selectedSeason, source.season != selectedSeason.number {
                seasonReason = "来源标注为 \(seasonCode)，当前选的是\(selectedSeason.label)，请核对季号。"
            } else { seasonReason = nil }
            let season = Row(id: "季", source: seasonCode, remote: selectedSeason?.label, reason: seasonReason)
            let usesShowYear = sourceYear == candidate.year && selectedSeason?.number == source.season && (source.season ?? 0) > 1
            let year = usesShowYear ? Row(id: "年份", source: sourceYear, remote: selectedSeason?.year.map(String.init), reason: nil)
                : compare("年份", sourceYear, selectedSeason?.year.map(String.init)) {
                "来源是 \($0)，TMDB 这一季是 \($1)，可能选错了季。"
            }
            let count = compare("集数", source.episodes.isEmpty || source.mixed ? nil : "\(source.episodes.count) 集",
                                selectedSeason?.count.map { "\($0) 集" }) {
                "来源识别到 \($0)，TMDB 这一季有 \($1)，请检查是否缺集或分集方式不同。"
            }
            rows = (type.reason == nil ? [] : [type]) + [season, year, count]
        } else {
            let local = source.title.isEmpty ? nil : source.title
            let remote = candidate.title.isEmpty ? nil : candidate.title
            let differs = local != nil && remote != nil && TitleScorer.normalizeTitle(source.title) != TitleScorer.normalizeTitle(candidate.title)
            rows = [
                type,
                compare("年份", sourceYear, Int(candidate.year).map(String.init)) {
                    "来源是 \($0)，TMDB 上映年份是 \($1)，请核对是否选错了系列作品或版本。"
                },
                Row(id: "片名", source: local, remote: remote,
                    reason: differs ? "来源是《\(source.title)》，当前选的是《\(candidate.title)》，请核对别名或系列序号。" : nil)
            ]
        }
    }
}
