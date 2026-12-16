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
        standardSpec: Bool = false
    ) -> [String] {
        if group.kind == "unmatched" { return ["未能自动识别影视信息"] }
        var reasons = actions.compactMap { !$0.done && $0.op == "unmatched" ? $0.blocked : nil }
        let sourceHint = !group.folderName.isEmpty
            ? group.folderName
            : (actions.first(where: { $0.kind == "file" })?.oldName ?? "")

        let embeddedId = MediaParser.parse(sourceHint).tmdbId
        if let embeddedId, let tmdbId = group.tmdbId, embeddedId != tmdbId {
            reasons.append("原名称包含 TMDB \(embeddedId)，与当前匹配 TMDB \(tmdbId) 矛盾")
        }

        if let rx = yearRegex, let matchedYear = Int(group.year) {
            let title = removingIDTags(from: sourceHint)
            let matches = rx.matches(in: title, range: NSRange(title.startIndex..<title.endIndex, in: title))
            let sourceYears = Array(Set(matches.compactMap { m -> Int? in
                guard let r = Range(m.range(at: 1), in: title) else { return nil }
                return Int(title[r])
            })).sorted()
            if !sourceYears.isEmpty && !sourceYears.contains(where: { abs($0 - matchedYear) <= 1 }) {
                let yText = sourceYears.map(String.init).joined(separator: "/")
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
    func manualMatchSource(for group: PlanGroup, restrictedTo ids: Set<String>? = nil, identity: String? = nil) -> ManualMatchSource {
        let eligible = manualMatchActions(groupId: group.id).filter { ids?.contains($0.id) ?? true }
        var sampleAction: PlanAction?
        var sampleName: String?
        for action in eligible {
            let name: String?
            if action.op == "move" {
                // A move may already carry the planned rename. Only the scan records its source name.
                name = action.parentId.flatMap { parent in
                    scanListings?[parent]?.first { !$0.isDir && $0.fileId == action.fileId }?.fileName
                }
            } else {
                name = action.oldName
            }
            if let name, !name.isEmpty {
                sampleAction = action
                sampleName = name
                break
            }
        }
        if group.folderId == nil {
            // Loose media groups can use the proposed destination as their group folder name.
            let action = sampleAction ?? eligible.first
            var path = roots.first { $0.folderId == action?.parentId }?.name ?? ""
            if let parentPath = action?.folderPath, !parentPath.isEmpty, parentPath != group.folderPath {
                path = parentPath
            }
            let folderName = path.split(separator: "/").last.map(String.init) ?? ""
            return ManualMatchSource(id: identity ?? group.id, folderName: folderName, folderPath: path, sampleName: sampleName)
        }
        return ManualMatchSource(id: identity ?? group.id, folderName: group.folderName,
                                 folderPath: group.folderPath ?? group.folderName, sampleName: sampleName)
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
public struct ManualMatchSource: Identifiable {
    public let id: String
    let folderPath: String
    let sampleName: String?
    let folder: NameClues
    let file: NameClues?

    init(id: String, folderName: String, folderPath: String, sampleName: String?) {
        self.id = id
        self.folderPath = folderPath.isEmpty ? folderName : folderPath
        self.sampleName = sampleName
        self.folder = NameClues(folderName)
        self.file = sampleName.map(NameClues.init)
    }

    struct Comparison {
        let text: String
        let differs: Bool
    }

    struct NameClues {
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
