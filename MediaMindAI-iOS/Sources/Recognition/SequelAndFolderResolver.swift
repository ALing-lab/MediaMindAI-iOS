import Foundation

/// 续集编号消歧与父目录上下文解析（1:1 移植自 Android SequelDisambiguator.kt + FolderContextResolver.kt）。
public enum SequelDisambiguator {
    private static let romanMap: [String: Int] = [
        "XII": 12, "XI": 11, "IX": 9, "X": 10, "VIII": 8, "VII": 7,
        "VI": 6, "IV": 4, "V": 5, "III": 3, "II": 2,
    ]
    private static let trailingRomanRx = try! NSRegularExpression(
        pattern: #"(?<=\s)(XII|XI|IX|X|VIII|VII|VI|IV|V|III|II)(?=$|[\s:：\-·\(\[])"#
    )
    private static let partWordMap: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
    ]
    private static let partWordRx = try! NSRegularExpression(
        pattern: #"(?i)\b(?:part|pt\.?)\s+(1[0-5]|[1-9]|one|two|three|four|five|six|seven|eight|nine|ten)\b"#
    )
    private static let zhNumMap: [String: Int] = [
        "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
        "十": 10, "十一": 11, "十二": 12, "十三": 13, "十四": 14, "十五": 15,
    ]

    /// 提取片名中的续集序号（如 `死神来了2` / `Iron Man III` / `第3部` -> 2 / 3 / 3）。

    /// 将片名中的罗马数字与中文序号统一归一化为阿拉伯数字，便于续集精确匹配。
    public static func normalizeNumerals(_ text: String) -> String {
        var out = text
        let romans: [(String, String)] = [
            ("XII", "12"), ("XI", "11"), ("IX", "9"), ("VIII", "8"), ("VII", "7"),
            ("VI", "6"), ("IV", "4"), ("III", "3"), ("II", "2"), ("X", "10"), ("V", "5"),
        ]
        for (r, d) in romans {
            out = out.replacingOccurrences(of: "(?<=\\s)\(r)(?=\\s|$|[.,:\\-])", with: d, options: .regularExpression)
        }
        let cnMap: [(String, String)] = [
            ("第十二部", "12"), ("第十一部", "11"), ("第十部", "10"), ("第九部", "9"),
            ("第八部", "8"), ("第七部", "7"), ("第六部", "6"), ("第五部", "5"),
            ("第四部", "4"), ("第三部", "3"), ("第二部", "2"), ("第一部", "1"),
        ]
        for (c, d) in cnMap {
            out = out.replacingOccurrences(of: c, with: d)
        }
        return out
    }

    public static func extractSequelNumber(_ title: String) -> Int? {
        let t = TitleDeobfuscator.clean(title)
        let full = NSRange(t.startIndex..<t.endIndex, in: t)
        if let rx = try? NSRegularExpression(pattern: #"第\s*(1[0-5]|[1-9]|十[一二三四五]|[一二两三四五六七八九十])\s*[部集辑]"#),
           let m = rx.firstMatch(in: t, range: full),
           let r = Range(m.range(at: 1), in: t) {
            let tok = String(t[r])
            if let n = Int(tok) { return n }
            if let n = zhNumMap[tok] { return n }
        }
        if let m = partWordRx.firstMatch(in: t, range: full),
           let r = Range(m.range(at: 1), in: t) {
            let tok = String(t[r]).lowercased()
            if let n = Int(tok) { return n }
            if let n = partWordMap[tok] { return n }
        }
        if let rx = try? NSRegularExpression(pattern: #"(?:^|\s|[^\d])(1[0-5]|[2-9])(?:\s*$|\s*[：:\(\[])"#),
           let m = rx.firstMatch(in: t, range: full),
           let r = Range(m.range(at: 1), in: t),
           let n = Int(t[r]) {
            return n
        }
        if let m = trailingRomanRx.firstMatch(in: t, range: full),
           let r = Range(m.range(at: 1), in: t),
           let val = romanMap[String(t[r])] {
            return val
        }
        return nil
    }

    /// 对候选列表应用续集序号与年份加权打分（避免《死神来了2》误匹配到《死神来了》第一部）。
    public static func scoreCandidate(query: String, queryYear: Int?, candidate: MatchInfo) -> Double {
        let parts = TmdbClient.splitQuery(query)
        let queryParts = parts.isEmpty ? [query] : parts
        let candNames = [candidate.title, candidate.originalTitle ?? ""].filter { !$0.isEmpty }
        var score = 0.0
        for q in queryParts {
            for n in candNames {
                score = max(score, MediaParser.titleSimilarityScore(q, n))
            }
        }
        let cjkParts = queryParts.filter { TmdbClient.hasCjk($0) }
        if !cjkParts.isEmpty {
            var cjkBest = 0.0
            for q in cjkParts {
                for n in candNames {
                    cjkBest = max(cjkBest, MediaParser.titleSimilarityScore(q, n))
                }
            }
            if cjkBest >= 85 {
                score += 30
            } else if !candNames.contains(where: { TmdbClient.hasCjk($0) }) {
                score -= 18
            }
        }
        let qSeq = extractSequelNumber(query)
        let cSeq = extractSequelNumber(candidate.title) ?? candidate.originalTitle.flatMap { extractSequelNumber($0) }
        if let qSeq {
            if cSeq == qSeq { score += 18 }
            else if cSeq == nil && qSeq > 1 {
                if candidate.kind != "tv" { score -= 22 }
            }
            else if cSeq != nil && cSeq != qSeq { score -= 28 }
        } else if let cSeq, cSeq > 1 {
            score -= 12
        }
        if let qy = queryYear, let cy = Int(candidate.year) {
            let diff = abs(qy - cy)
            if diff == 0 { score += 15 }
            else if diff == 1 { score += 6 }
            else if diff >= 3 { score -= 18 }
        }
        return score
    }
}

public enum FolderContextResolver {
    private static let genericFolderNames: Set<String> = [
        "电影", "剧集", "电视剧", "动漫", "动画", "综艺", "纪录片", "影视", "下载", "未整理",
        "movies", "movie", "tv", "shows", "series", "anime", "downloads", "media", "video", "videos", "4k", "1080p",
    ]

    public static func isGenericContainer(_ name: String) -> Bool {
        genericFolderNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// 结合父目录与祖先目录链补全文件缺少的片名/季号/年份（如 `权力的游戏 (2011)/Season 2/01.mkv`）。
    public static func enrich(parsed: ParsedMedia, folderName: String, ancestors: [String]) -> ParsedMedia {
        var title = parsed.cleanTitle
        var year = parsed.year
        var season = parsed.season
        var tmdbId = parsed.tmdbId
        var imdbId = parsed.imdbId

        let chain = [folderName] + ancestors.reversed()
        for dir in chain where !isGenericContainer(dir) {
            let dp = MediaParser.parse(dir)
            if season == nil, let s = dp.season { season = s }
            if year == nil, let y = dp.year { year = y }
            if tmdbId == nil, let tid = dp.tmdbId { tmdbId = tid }
            if imdbId == nil, let iid = dp.imdbId { imdbId = iid }
            // 若文件名本身只有集数（如 "01" / "E01" / "S01E01"），借用有意义的父目录名作为片名
            let isBareEp = (title.allSatisfy(\.isNumber) && parsed.year == nil)
                || title.range(of: #"(?i)^(?:S\d{1,3}(?:[ ._-]*E\d{1,4})?|EP?[ ._-]*\d{1,4})(?:$|[ ._-])"#, options: .regularExpression) != nil
            if isBareEp && !dp.cleanTitle.isEmpty && !dp.cleanTitle.lowercased().hasPrefix("season") && MediaParser.seasonFromName(dir) == nil {
                title = dp.cleanTitle
            }
        }
        return ParsedMedia(
            rawName: parsed.rawName,
            cleanTitle: title,
            year: year,
            season: season,
            episode: parsed.episode,
            episodeEnd: parsed.episodeEnd,
            isTvHint: parsed.isTvHint || season != nil,
            imdbId: imdbId,
            tmdbId: tmdbId,
            tvdbId: parsed.tvdbId,
            resolution: parsed.resolution,
            edition: parsed.edition
        )
    }
}

/// 有些发行版把每一篇都从 S01 编起。仅在同名节目、篇名和季表相互印证时换算。
struct SeasonChapter: Sendable {
    private static let pattern = try! NSRegularExpression(pattern: #"^([\p{Han}0-9]{2,})\s*[·：:]\s*([\p{Han}0-9]{2,}篇)(?:\s|$)"#)
    private static let countPattern = try! NSRegularExpression(pattern: #"全\s*(\d{1,3})\s*[集期]"#)
    let series: String
    let label: String
    let total: Int?
    var specialTitle: String { series + "·特别篇" }

    init?(_ parsed: ParsedMedia) {
        let text = parsed.cleanTitle as NSString
        guard let m = Self.pattern.firstMatch(in: parsed.cleanTitle, range: NSRange(location: 0, length: text.length)) else { return nil }
        series = text.substring(with: m.range(at: 1))
        label = text.substring(with: m.range(at: 2))
        guard label != "特别篇" else { return nil }
        let raw = parsed.rawName as NSString
        total = Self.countPattern.firstMatch(in: parsed.rawName, range: NSRange(location: 0, length: raw.length))
            .flatMap { Int(raw.substring(with: $0.range(at: 1))) }
    }

    func season(in rows: [ManualSeason], show: MatchInfo, year: Int?, count: Int? = nil) -> Int? {
        let names = [show.title, show.originalTitle ?? ""].map(InstallmentHint.key)
        let special = names.contains(InstallmentHint.key(specialTitle))
        guard special || names.contains(series) else { return nil }
        let candidates = rows.filter { $0.number > 0 && (year == nil || $0.year == year) }
        let named = candidates.filter {
            let key = InstallmentHint.key($0.name)
            return key == label || key == series + label
        }
        if named.count == 1 { return named[0].number }
        // 通用季名没有篇名信息，须核实特别篇标题、唯一播出年份和整季集数。
        guard special, year != nil, candidates.count == 1, let row = candidates.first,
              let expected = total ?? count, expected > 1, row.count == expected else { return nil }
        let generic = row.name.isEmpty || ScannerTreeEngine.seasonOfDir(row.name) == row.number
        return generic ? row.number : nil
    }
}

/// 只在已知媒体类型的匹配路径中解释尾号，避免把片名里的数字当作集号。
struct InstallmentHint {
    private static let suffix = try! NSRegularExpression(
        pattern: #"(?:第\s*([0-9一二两三四五六七八九十]{1,3})\s*[季部]|(?<=[\p{Han}\s._-])([1-9]\d?|[二两三四五六七八九十]|十[一二三四五六七八九]))\s*$"#)
    private static let punctuation = CharacterSet.alphanumerics.inverted

    let title: String
    let base: String
    let number: Int?
    let year: Int?
    let explicit: Bool
    let chapter: SeasonChapter?

    static func key(_ text: String) -> String {
        text.lowercased().components(separatedBy: punctuation).joined()
    }

    init(_ parsed: ParsedMedia) {
        let text = parsed.cleanTitle
        chapter = text.contains("篇") ? SeasonChapter(parsed) : nil
        title = text
        year = parsed.year
        let season = parsed.season ?? MediaParser.seasonFromName(parsed.rawName)
        var root = text
        var ordinal: Int?
        var marked = false
        if let m = Self.suffix.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(m.range, in: text) {
            marked = m.range(at: 1).location != NSNotFound
            let token = (text as NSString).substring(with: m.range(at: marked ? 1 : 2))
            let prefix = text[..<range.lowerBound].trimmingCharacters(in: Self.punctuation)
            let value = Int(token) ?? MediaParser.parseChineseCardinal(token)
            // 「伍六七」和「一九四二」等连续数字是片名的一部分。
            let followsNumber = text[..<range.lowerBound].last?.isNumber == true
            if marked || (prefix.count >= 2 && !followsNumber && (season == nil || season == value)) {
                ordinal = value
                root = prefix
            }
        }
        explicit = marked || season != nil
        number = season ?? ordinal
        base = root
    }

    func matches(_ hit: MatchInfo) -> Bool {
        let key = Self.key(base)
        let names = [hit.title, hit.originalTitle ?? "", hit.titleTranslations?["en"] ?? "", hit.titleTranslations?["zh"] ?? ""]
        return !key.isEmpty && names.contains { Self.key($0) == key }
    }

    // 单独的季名必须与 TMDB 完整季名或「整剧名 + 季名」相同。
    func namedSeason(in seasons: [ManualSeason], show: MatchInfo) -> Int? {
        let keys = TmdbClient.splitQuery(title).map(Self.key)
        let names = [show.title, show.originalTitle ?? ""].map(Self.key)
        guard let key = keys.first, !key.isEmpty, !names.contains(key) else { return nil }
        let hits = seasons.filter { item in
            guard item.number > 0, item.name.count >= 2 else { return false }
            let label = Self.key(item.name)
            return !label.isEmpty && (keys.contains(label) || names.contains { $0 + label == key || $0 + "之" + label == key })
        }
        return hits.count == 1 ? hits[0].number : nil
    }

    /// 剧名只出现在上一级目录时，子目录的序号必须在该剧季表中存在。
    func seasonDirectory(in seasons: [ManualSeason], show: MatchInfo) -> Int? {
        if let named = namedSeason(in: seasons, show: show) { return named }
        let token = title.trimmingCharacters(in: .whitespaces)
        let ordinal = base.isEmpty ? number : (Int(token) ?? MediaParser.parseChineseCardinal(token))
        guard let ordinal, (1...99).contains(ordinal), seasons.contains(where: { $0.number == ordinal }) else { return nil }
        return ordinal
    }

    func season(in seasons: [ManualSeason], show: MatchInfo, inferYear: Bool = true) -> Int? {
        if let chapter, number == nil || number == 1,
           let mapped = chapter.season(in: seasons, show: show, year: year) { return mapped }
        if explicit { return number }
        if let number, matches(show) { return number }
        if let names = bilingual, let ordinal = names.ordinal, seasons.contains(where: { $0.number == ordinal }),
           [show.title, show.originalTitle ?? "", show.titleTranslations?["zh"] ?? ""].contains(where: names.matchesChinese) {
            return ordinal
        }
        if let named = namedSeason(in: seasons, show: show) { return named }
        guard inferYear, let year, year != Int(show.year) else { return nil }
        let hits = seasons.filter { $0.number > 0 && $0.year == year }
        return hits.count == 1 ? hits[0].number : nil
    }
}

extension InstallmentHint {
    /// 只拆明确的汉字与拉丁字母双标题。分隔符可省略，不把片名中的数字或单个字母当成译名。
    struct BilingualTitle {
        let chinese: String
        let english: String
        let ordinal: Int?

        private static let pattern = try! NSRegularExpression(
            pattern: #"^(?:([\p{Han}0-9 ·：:-]+?)\s*([A-Za-z][A-Za-z0-9 &'’:-]*)|([A-Za-z][A-Za-z0-9 &'’:-]*?)\s*([\p{Han}][\p{Han}0-9 ·：:-]*))$"#)

        init?(_ title: String, season: Int?) {
            let text = title as NSString
            guard let m = Self.pattern.firstMatch(in: title, range: NSRange(location: 0, length: text.length)) else { return nil }
            let forward = m.range(at: 1).location != NSNotFound
            var zh = text.substring(with: m.range(at: forward ? 1 : 4)).trimmingCharacters(in: punctuation)
            let en = text.substring(with: m.range(at: forward ? 2 : 3)).trimmingCharacters(in: punctuation)
            var installment: Int?
            if let suffix = InstallmentHint.suffix.firstMatch(in: zh, range: NSRange(zh.startIndex..., in: zh)),
               let range = Range(suffix.range, in: zh) {
                let index = suffix.range(at: 1).location == NSNotFound ? 2 : 1
                let token = (zh as NSString).substring(with: suffix.range(at: index))
                let head = zh[..<range.lowerBound].trimmingCharacters(in: punctuation)
                if head.count >= 2, head.last?.isNumber != true,
                   let value = Int(token) ?? MediaParser.parseChineseCardinal(token), season == nil || season == value {
                    zh = head
                    installment = value
                }
            }
            guard zh.filter({ $0.isLetter }).count >= 2, en.filter({ $0.isLetter }).count >= 3,
                  !FolderContextResolver.isGenericContainer(zh) else { return nil }
            chinese = TitleDeobfuscator.traditionalToSimplified(zh)
            english = en
            ordinal = installment
        }

        func matchesChinese(_ name: String) -> Bool {
            InstallmentHint.key(TitleDeobfuscator.traditionalToSimplified(name)) == InstallmentHint.key(chinese)
        }
    }

    var bilingual: BilingualTitle? {
        guard chapter == nil, TmdbClient.hasCjk(base) else { return nil }
        return BilingualTitle(base, season: number)
    }

    /// 文件名和目录名指向同一个中文标题时，优先采用季号和年份更完整的来源。
    static func bilingualSource(_ parsed: [ParsedMedia]) -> (index: Int, hint: InstallmentHint)? {
        var best: (index: Int, hint: InstallmentHint, title: String, rank: Int)?
        for (index, part) in parsed.enumerated() {
            if part.tmdbId != nil || part.imdbId != nil || part.tvdbId != nil { return nil }
            let hint = InstallmentHint(part)
            guard let names = hint.bilingual else { continue }
            let rank = (hint.number != nil || names.ordinal != nil ? 2 : 0) + (hint.year == nil ? 0 : 1)
            if let best, best.title != names.chinese || best.rank >= rank { continue }
            best = (index, hint, names.chinese, rank)
        }
        return best.map { ($0.index, $0.hint) }
    }

    /// 同名外文剧即使有同年同季，也不能只凭英文名通过。中文季名可由该季的官方名称佐证。
    private func verifiedBilingual(_ names: BilingualTitle, provider: any ScannerTmdbProvider,
                                   search: (String) async -> [MatchInfo]) async -> MatchInfo? {
        let english = Self.key(names.english)
        var checked = Set<Int>()
        for query in [names.chinese, names.english] {
            guard await ScanPauseGate.canContinue() else { return nil }
            let candidates = await search(query)
            var matches: [(hit: MatchInfo, both: Bool)] = []
            for var hit in candidates.prefix(5) where hit.kind == "tv" {
                guard await ScanPauseGate.canContinue() else { return nil }
                let titles = [hit.title, hit.originalTitle ?? ""]
                var chineseMatch = titles.contains(where: names.matchesChinese)
                var englishMatch = titles.contains { Self.key($0) == english }
                // 中文检索的模糊命中不逐一请求译名。英文候选没有中文证据时再查官方译名。
                guard chineseMatch || query == names.english, checked.insert(hit.id).inserted else { continue }
                if !chineseMatch {
                    var translations = hit.titleTranslations ?? [:]
                    if translations.isEmpty { translations = await provider.titleTranslations(kind: "tv", id: hit.id) }
                    chineseMatch = names.matchesChinese(translations["zh"] ?? "")
                    englishMatch = englishMatch || Self.key(translations["en"] ?? "") == english
                    guard chineseMatch || englishMatch else { continue }
                    hit.titleTranslations = translations
                }
                let rows = await provider.seasons(showId: hit.id)
                let selected = season(in: rows, show: hit)
                let row = rows.first { $0.number == selected }
                if (number != nil || names.ordinal != nil) && row == nil { continue }
                if let year, Int(hit.year) != year, row?.year != year { continue }
                guard chineseMatch || (englishMatch && names.matchesChinese(row?.name ?? "")) else { continue }
                matches.append((hit, englishMatch))
            }
            if matches.count == 1 { return matches[0].hit }
            if matches.count > 1 {
                let exact = matches.filter(\.both)
                return exact.count == 1 ? exact[0].hit : nil
            }
        }
        return nil
    }

    /// 用整剧名或中英别名检索，不能把分季年份当成整剧首播年的硬筛选。
    var showQueries: [String] {
        if let bilingual { return [bilingual.chinese, bilingual.english] }
        if let chapter { return [chapter.series + "·" + chapter.label, chapter.specialTitle, chapter.series] }
        let parts = TmdbClient.splitQuery(base)
        var queries = parts.count > 1 ? Array(parts.dropFirst().reversed()) : parts
        if let separator = base.firstIndex(where: { "·：:之".contains($0) }) {
            queries.append(String(base[..<separator]))
        }
        var seen = Set<String>()
        return queries.filter {
            $0.count >= 2 && seen.insert($0).inserted && !FolderContextResolver.isGenericContainer($0)
                && $0.range(of: #"(?i)^(?:s\d{1,2})?(?:ep?\d{1,4})?$"#, options: .regularExpression) == nil
        }
    }

    func verifiedShow(provider: any ScannerTmdbProvider, search: (String) async -> [MatchInfo]) async -> MatchInfo? {
        if let bilingual { return await verifiedBilingual(bilingual, provider: provider, search: search) }
        guard number != nil || year != nil || base.contains(where: { "·：:之".contains($0) }) else { return nil }
        for query in showQueries.prefix(3) {
            guard await ScanPauseGate.canContinue() else { return nil }
            let candidates = await search(query)
            let key = Self.key(query)
            for var hit in candidates.prefix(3) {
                guard await ScanPauseGate.canContinue() else { return nil }
                let titles = [hit.title, hit.originalTitle ?? ""]
                if !titles.contains(where: { Self.key($0) == key }) {
                    guard !TmdbClient.hasCjk(query), TmdbClient.hasCjk(hit.title) else { continue }
                    let translations = await provider.titleTranslations(kind: "tv", id: hit.id)
                    guard let english = translations["en"], Self.key(english) == key else { continue }
                    hit.titleTranslations = translations
                }
                let seasons = await provider.seasons(showId: hit.id)
                if let chapter, query == chapter.specialTitle || query == chapter.series {
                    guard let mapped = chapter.season(in: seasons, show: hit, year: year),
                          number == nil || number == 1 || number == mapped else { continue }
                    return hit
                }
                let selected = season(in: seasons, show: hit, inferYear: false)
                if number != nil && selected == nil { continue }
                if let selected {
                    guard let row = seasons.first(where: { $0.number == selected }) else { continue }
                    if let year, year != Int(hit.year), let aired = row.year, year != aired { continue }
                    return hit
                }
                if let year, seasons.contains(where: { $0.number > 0 && $0.year == year }) { return hit }
            }
        }
        return nil
    }
}
