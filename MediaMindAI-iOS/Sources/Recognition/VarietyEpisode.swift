import Foundation

/// 节目期数、播出集号、分段与版本是四个独立信息。只读取期号附近的标记，不搜索整段剧情。
struct VarietyTag: Hashable, Sendable {
    let issue: Int?
    let edition: String
    let part: String

    var label: String { (issue.map { "第\($0)期" } ?? "") + edition + part }
    var isBonus: Bool { ["加更", "未播", "花絮", "番外", "先导片", "特辑"].contains(edition) }
    var isCut: Bool { ["纯享版", "去广告版", "加长版", "完整版"].contains(edition) }
    var partOrder: Int { ["", "上", "中", "下"].firstIndex(of: part) ?? 4 }

    static let explicit = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9])S(\d{1,3})[._\sx-]*E(\d{1,4})(?!\d)"#
    )
    private static let issueRx = try! NSRegularExpression(pattern: #"第\s*([0-9零一二三四五六七八九十百两]{1,4})\s*期"#)
    private static let partRx = try! NSRegularExpression(
        pattern: #"^([上中下])(?:半场|半期|集|篇|部|段)?(?=$|[\s._:：,，、·\-()（）【】\[\]]|纯享|加更|正片|未播|完整版|去广告|无广告|加长)"#
    )
    private static let roles = [
        ("未播花絮", "未播"), ("未播", "未播"), ("加更", "加更"), ("纯享", "纯享版"),
        ("无广告", "去广告版"), ("去广告", "去广告版"), ("加长版", "加长版"), ("完整版", "完整版"),
        ("花絮", "花絮"), ("先导片", "先导片"), ("番外", "番外"), ("特辑", "特辑"), ("正片", "")
    ]
    private static let separators = CharacterSet(charactersIn: " ._-:：·、,，()（）[]【】\t")
    private static let dateRx = try! NSRegularExpression(pattern: #"(?<!\d)((?:19|20)\d\d)[年._-]?(0[1-9]|1[0-2])[月._-]?(0[1-9]|[12]\d|3[01])(?!\d)"#)

    static func date(_ raw: String) -> String? {
        guard raw.contains("20") || raw.contains("19") else { return nil }
        let matches = dateRx.matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
        guard matches.count == 1, let m = matches.first else { return nil }
        let parts = (1...3).map { (raw as NSString).substring(with: m.range(at: $0)) }
        guard let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              EpisodeRangeParser.isValidCalendarDate(year: year, month: month, day: day) else { return nil }
        return parts.joined(separator: "-")
    }

    static func removingDate(from raw: String) -> String {
        dateRx.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: " ")
    }

    // 电影也可能有加长版、完整版或先导片，单凭这些标记不能改变媒体类型。
    static func suggestsTV(_ raw: String) -> Bool {
        guard let tag = parse(raw) else { return false }
        return tag.issue != nil || !["加长版", "完整版", "先导片"].contains(tag.edition)
    }

    static func needsEpisodeReview(_ raw: String) -> Bool {
        parse(raw) != nil || date(raw) != nil
    }

    static func parse(_ raw: String) -> Self? {
        guard raw.contains("期") || raw.contains("加更") || raw.contains("纯享") || raw.contains("純享")
                || raw.contains("未播") || raw.contains("广告") || raw.contains("廣告")
                || raw.contains("加长版") || raw.contains("加長版") || raw.contains("完整版")
                || raw.contains("先导片") || raw.contains("先導片") else { return nil }
        let text = raw.folding(options: .widthInsensitive, locale: nil)
            .replacingOccurrences(of: "純", with: "纯").replacingOccurrences(of: "廣", with: "广")
            .replacingOccurrences(of: "無", with: "无").replacingOccurrences(of: "長", with: "长")
            .replacingOccurrences(of: "導", with: "导")
        let full = NSRange(text.startIndex..., in: text)
        let match = issueRx.firstMatch(in: text, range: full)
        var issue: Int?
        var tail: String
        if let match {
            let number = (text as NSString).substring(with: match.range(at: 1))
            issue = Int(number) ?? MediaParser.parseChineseCardinal(number)
            guard (issue ?? 0) > 0 else { return nil }
            tail = (text as NSString).substring(from: NSMaxRange(match.range))
        } else {
            // 无期号时只接受独立的综艺标记，不把片名中偶然出现的字样当作版本。
            guard let marker = text.range(of: #"(?:^|[ ._\-（(【\[])(?:加更|纯享|未播|无广告|去广告|(?:加长版|完整版|先导片)(?=[上中下]?(?:$|[\s._:：,，、·\-()（）【】\[\]])))"#, options: .regularExpression) else { return nil }
            tail = String(text[marker.lowerBound...])
        }
        var part = "", edition = ""
        for _ in 0..<2 {
            tail = tail.trimmingCharacters(in: separators)
            if part.isEmpty, let m = partRx.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)) {
                part = (tail as NSString).substring(with: m.range(at: 1))
                tail = (tail as NSString).substring(from: NSMaxRange(m.range))
            } else if edition.isEmpty, let tag = roles.first(where: { tail.hasPrefix($0.0) }) {
                edition = tag.1
                tail = String(tail.dropFirst(tag.0.count))
                if tail.hasPrefix("版") { tail.removeFirst() }
            } else {
                break
            }
        }
        guard issue != nil || !edition.isEmpty else { return nil }
        return Self(issue: issue, edition: edition, part: part)
    }
}

/// 每个作品按需读取相关季的播出表。没有明确依据时不把期号当集号，也不自动塞进 S00。
enum VarietyEpisodes {
    struct Decision: Sendable {
        let season: Int?
        let episode: Int?
        let note: String
        var suggestedEpisode: Int? = nil
        var pending: Bool { episode == nil }

        func review(_ file: CloudEntry, parent: String?, gid: String, show: Int, flags: inout [String]) -> PlanAction {
            let reason = "「\(file.fileName)」\(note)"
            flags.append(reason)
            return PlanAction(id: String(UUID().uuidString.prefix(8)), op: "unmatched", groupId: gid,
                fileId: file.fileId, parentId: parent, oldName: file.fileName, newName: "",
                destParentId: nil, destRef: nil, kind: "file", mediaKind: "tv", tmdbId: show,
                season: season, episode: suggestedEpisode, artworkUrl: nil, selected: false, enabled: false,
                blocked: reason, done: false, error: nil, note: note)
        }
    }

    static let manualNote = "手动指定季集"
    private struct Source {
        let id: String
        let tag: VarietyTag
        let date: String?
        let season: Int?
        let explicit: Int?
        var label: String { tag.label.isEmpty ? (date ?? "") : tag.label }
    }
    private struct Airing {
        let meta: EpisodeMeta
        let tag: VarietyTag?
    }
    private struct Slot: Hashable {
        let season: Int
        let episode: Int
    }
    private struct SeriesPart: Hashable {
        let slot: Slot
        let issue: Int
        let edition: String
    }

    static func resolve(_ files: [CloudEntry], hints: [String: Int], show: Int,
                        tmdb: any ScannerTmdbProvider) async -> [String: Decision] {
        var inputs = [Source]()
        var used = Set<Slot>()
        var parts = [SeriesPart: [Source]]()
        guard files.contains(where: { VarietyTag.needsEpisodeReview($0.fileName) }) else { return [:] }
        for file in files {
            let stem = MediaParser.splitNameExt(file.fileName).0
            let match = VarietyTag.explicit.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem))
            let s = match.flatMap { Int((stem as NSString).substring(with: $0.range(at: 1))) }
            let e = match.flatMap { Int((stem as NSString).substring(with: $0.range(at: 2))) }
            if let s, let e { used.insert(Slot(season: s, episode: e)) }
            let marker = VarietyTag.parse(stem)
            if marker == nil && e != nil && !stem.contains("期") { continue }
            let date = VarietyTag.date(stem)
            guard marker != nil || date != nil else { continue }
            // 去掉日期再取季集，避免「第20220602期」落为第 2022 季第 602 集。
            let numbered = date == nil ? stem : VarietyTag.removingDate(from: stem)
            let parsed = MediaParser.parse(numbered)
            guard parsed.episodeEnd == nil else { continue }
            if marker == nil, !stem.contains("期"), parsed.season != nil, parsed.episode != nil { continue }
            let tag = marker ?? VarietyTag(issue: nil, edition: "", part: "")
            let input = Source(id: file.fileId, tag: tag, date: date,
                season: s ?? parsed.season ?? MediaParser.seasonFromName(numbered) ?? hints[file.fileId],
                explicit: e ?? (parsed.season == nil ? nil : parsed.episode))
            inputs.append(input)
            if let s, let e, let issue = tag.issue, !tag.part.isEmpty {
                let key = SeriesPart(slot: Slot(season: s, episode: e), issue: issue, edition: tag.edition)
                parts[key, default: []].append(input)
            }
        }

        let counts = inputs.contains { $0.season == nil } ? await tmdb.seasonCounts(showId: show) : [:]
        let regular = counts.keys.filter { $0 > 0 && (counts[$0] ?? 0) > 0 }
        let onlySeason = regular.count == 1 ? regular.first : nil
        var catalog = [Int: [Airing]]()
        func entries(_ season: Int) async -> [Airing] {
            if let cached = catalog[season] { return cached }
            let rows = await tmdb.varietyEpisodes(showId: show, season: season)
            let mapped = rows.filter { $0.seasonNumber == season && $0.episodeNumber > 0 }
                .map { Airing(meta: $0, tag: VarietyTag.parse($0.name)) }
            catalog[season] = mapped
            return mapped
        }
        var result: [String: Decision] = [:]
        for file in inputs {
            guard let season = file.season ?? onlySeason else {
                result[file.id] = Decision(season: nil, episode: nil, note: "无法确定所属季，请指定季集。")
                continue
            }
            if let number = file.explicit {
                result[file.id] = Decision(season: season, episode: number, note: "综艺 · \(file.label) · 文件名编号")
                continue
            }
            if file.tag.issue == nil && file.date == nil {
                result[file.id] = Decision(season: season, episode: nil, note: "仅有版本标记，缺少期号或日期，请指定季集。")
                continue
            }
            let rows = await entries(season)
            var choices = candidates(for: file, in: rows)
            if choices.isEmpty, season > 0, file.tag.isBonus, !rows.isEmpty {
                // S00 汇集多个播出季，需要节目季或播出日作交叉核对。
                let specials = await entries(0).filter {
                    MediaParser.seasonFromName($0.meta.name) == season || (file.date != nil && file.date == $0.meta.airDate)
                }
                choices = candidates(for: file, in: specials)
            }
            if choices.count == 1, let hit = choices.first {
                result[file.id] = Decision(season: hit.seasonNumber, episode: hit.episodeNumber, note: "综艺 · \(file.label) · TMDB 播出表")
            } else {
                let why = choices.isEmpty ? "播出表未能核实" : "播出表有多个候选"
                result[file.id] = Decision(season: season, episode: nil, note: "\(why)「\(file.label)」，请指定季集。")
            }
        }

        // 不同段写了同一个 E 号时，必须能在播出表中同时定位各段才可以自动纠错。
        for (key, group) in parts where Set(group.map { $0.tag.part }).count > 1 {
            let s = key.slot.season, e = key.slot.episode
            let rows = await entries(s)
            let matches = group.map { file in rows.filter { $0.tag == file.tag }.map(\.meta.episodeNumber) }
            let numbers = matches.compactMap { $0.count == 1 ? $0.first : nil }
            if numbers.count == group.count, Set(numbers).count == group.count, numbers.contains(e),
               numbers.allSatisfy({ $0 == e || !used.contains(Slot(season: s, episode: $0)) }) {
                for (file, number) in zip(group, numbers) where number != e {
                    let note = String(format: "综艺 · %@ · TMDB 核对 S%02dE%02d → S%02dE%02d", file.label, s, e, s, number)
                    result[file.id] = Decision(season: s, episode: number, note: note)
                }
                continue
            }
            let sameIssue = rows.filter { $0.tag?.issue == key.issue && $0.tag?.edition == key.edition }
            if sameIssue.count == 1, sameIssue.first?.tag?.part == "", sameIssue.first?.meta.episodeNumber == e { continue }
            let ordered = group.sorted { $0.tag.partOrder < $1.tag.partOrder }
            let gap = ordered.first?.tag.part == "上" && ordered.last?.tag.part == "下"
                && Set(ordered.map { $0.tag.part }).count == ordered.count
                && used.contains(Slot(season: s, episode: e + ordered.count))
                && (1..<ordered.count).allSatisfy { !used.contains(Slot(season: s, episode: e + $0)) }
            guard gap || !sameIssue.isEmpty else { continue }
            for (i, file) in ordered.enumerated() where i > 0 {
                let proposed = gap && sameIssue.isEmpty ? e + i : nil
                let suggestion = proposed.map { String(format: "，建议核对 S%02dE%02d", s, $0) } ?? ""
                result[file.id] = Decision(season: s, episode: nil,
                    note: "与同一期其他分段集号相同\(suggestion)。请确认同集分段或指定正确集号。", suggestedEpisode: proposed)
            }
        }
        return result
    }

    private static func candidates(for file: Source, in rows: [Airing]) -> [EpisodeMeta] {
        if file.tag.issue == nil, let date = file.date {
            let aired = rows.filter { $0.meta.airDate == date }
            // 仅凭日期不能在同日多集里猜上、下集。版本标记明确时优先取同版。
            if file.tag.label.isEmpty { return aired.map(\.meta) }
            let exact = aired.filter { $0.tag?.edition == file.tag.edition && $0.tag?.part == file.tag.part }
            if !exact.isEmpty || !file.tag.isCut { return exact.map(\.meta) }
            return aired.filter {
                ($0.tag?.edition ?? "").isEmpty && ($0.tag?.part ?? "") == file.tag.part
            }.map(\.meta)
        }
        let same = rows.filter { $0.tag?.issue == file.tag.issue && $0.tag != nil }
        let exact = same.filter { $0.tag == file.tag }
        var pool = exact
        if pool.isEmpty, !file.tag.isBonus, file.tag.issue != nil {
            let samePart = same.filter { $0.tag?.part == file.tag.part && $0.tag?.edition == "" }
            if file.tag.isCut && !samePart.isEmpty {
                pool = samePart
            } else if !file.tag.part.isEmpty && !same.contains(where: { $0.tag?.part != "" && $0.tag?.edition == file.tag.edition }) {
                pool = same.filter { $0.tag?.part == "" && ($0.tag?.edition == file.tag.edition || $0.tag?.edition == "") }
            }
        }
        if let date = file.date {
            if pool.isEmpty && same.isEmpty && !file.tag.isBonus {
                pool = rows.filter { $0.tag == nil && $0.meta.airDate == date }
            } else {
                let dated = pool.filter { $0.meta.airDate == date }
                if file.tag.issue == nil || !dated.isEmpty || pool.contains(where: { !$0.meta.airDate.isEmpty }) { pool = dated }
            }
        }
        return pool.map(\.meta)
    }
}
