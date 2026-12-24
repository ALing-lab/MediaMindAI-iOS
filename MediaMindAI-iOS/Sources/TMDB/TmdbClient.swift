import Foundation
import CryptoKit

public struct MatchInfo: Codable, Hashable, Sendable {
    public let kind: String // "movie" | "tv"
    public let id: Int
    public let title: String
    public var originalTitle: String?
    public var originalLanguage: String?
    public var titleTranslations: [String: String]?
    public let year: String
    public let posterPath: String?
    public let backdropPath: String?
    public let overview: String
    public let rating: Double?
    public let collectionId: Int?
    public let collectionName: String?
    public let collectionPosterPath: String?
    public let genreIds: [Int]?

    public init(
        kind: String,
        id: Int,
        title: String,
        year: String = "",
        posterPath: String? = nil,
        backdropPath: String? = nil,
        originalTitle: String? = nil,
        overview: String = "",
        rating: Double? = nil,
        collectionId: Int? = nil,
        collectionName: String? = nil,
        collectionPosterPath: String? = nil,
        genreIds: [Int]? = nil,
        originalLanguage: String? = nil,
        titleTranslations: [String: String]? = nil
    ) {
        self.kind = kind
        self.id = id
        self.title = title
        self.originalTitle = originalTitle
        self.originalLanguage = originalLanguage
        self.titleTranslations = titleTranslations
        self.year = year
        self.posterPath = posterPath
        self.backdropPath = backdropPath
        self.overview = overview
        self.rating = rating
        self.collectionId = collectionId
        self.collectionName = collectionName
        self.collectionPosterPath = collectionPosterPath
        self.genreIds = genreIds
    }
}

/// 只保留详情首屏需要的字段，列表与详情共用同一条 TMDB 响应。
struct TmdbDetailPreview: Sendable, Equatable {
    let expanded: [String]
    let compact: [String]
    let seasonPosters: [Int: String]
}

/// 制片国家／地区只来自同一条 TMDB 详情的 production_countries。
enum TmdbProductionRegions {
    enum Presentation: Sendable { case compact, expanded }

    private struct Detail: Decodable {
        struct Country: Decodable {
            let code: String?
            private enum CodingKeys: String, CodingKey { case code = "iso_3166_1" }

            init(from decoder: Decoder) throws {
                let item = try? decoder.container(keyedBy: CodingKeys.self)
                code = try? item?.decode(String.self, forKey: .code)
            }
        }

        struct Season: Decodable {
            let number: Int?
            let poster: String?
            private enum CodingKeys: String, CodingKey { case number = "season_number", poster = "poster_path" }

            init(from decoder: Decoder) throws {
                let item = try? decoder.container(keyedBy: CodingKeys.self)
                number = try? item?.decode(Int.self, forKey: .number)
                poster = try? item?.decode(String.self, forKey: .poster)
            }
        }

        let id: Int
        let countries: [Country]
        let seasons: [Season]
        private enum CodingKeys: String, CodingKey { case id, seasons, countries = "production_countries" }

        init(from decoder: Decoder) throws {
            let item = try decoder.container(keyedBy: CodingKeys.self)
            id = try item.decode(Int.self, forKey: .id)
            countries = (try? item.decode([Country].self, forKey: .countries)) ?? []
            seasons = (try? item.decode([Season].self, forKey: .seasons)) ?? []
        }
    }

    private static let regionCodes = Set(Locale.Region.isoRegions.map(\.identifier))
    private static let language = Locale(identifier: "zh-Hans")
    private static let preferredNames = ["CN": "中国大陆", "TW": "中国台湾", "HK": "中国香港", "MO": "中国澳门"]

    static func displayNames(in data: Data, expectedID: Int, presentation: Presentation) -> [String] {
        guard let preview = preview(in: data, expectedID: expectedID) else { return [] }
        return presentation == .expanded ? preview.expanded : preview.compact
    }

    static func preview(in data: Data, expectedID: Int) -> TmdbDetailPreview? {
        guard expectedID > 0, let detail = try? JSONDecoder().decode(Detail.self, from: data),
              detail.id == expectedID else { return nil }
        var posters: [Int: String] = [:]
        for season in detail.seasons {
            guard let number = season.number, number >= 0, let path = season.poster,
                  !path.isEmpty, posters[number] == nil else { continue }
            posters[number] = path
        }
        var seen = Set<String>()
        let verified = detail.countries.compactMap { row -> (code: String, name: String)? in
            guard let code = row.code?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                  code.utf8.count == 2, regionCodes.contains(code), seen.insert(code).inserted,
                  let name = preferredNames[code] ?? language.localizedString(forRegionCode: code),
                  !name.isEmpty, name != code else { return nil }
            return (code, name)
        }
        let names = verified.map(\.name)
        // 「多国」只由确有依据的不同国家组触发，不把中国不同地区当作多国。
        let chinese = verified.filter { preferredNames[$0.code] != nil }
        let otherCount = verified.count - chinese.count
        let compact: [String]
        if otherCount > 1 || (otherCount == 1 && !chinese.isEmpty) { compact = ["多国合拍"] }
        else if chinese.count > 1 && chinese.contains(where: { $0.code == "CN" }) { compact = ["中国"] }
        else { compact = names }
        return TmdbDetailPreview(expanded: names, compact: compact, seasonPosters: posters)
    }
}

public struct SeasonMeta: Codable, Sendable {
    public let seasonNumber: Int
    public let name: String
    public let airDate: String
    public let overview: String
    public let posterPath: String?
}

public struct EpisodeMeta: Codable, Sendable {
    public let seasonNumber: Int
    public let episodeNumber: Int
    public let name: String
    public let airDate: String
    public let overview: String
    public let stillPath: String?
}

/// TMDB 剧集组概览项（`/tv/{id}/episode_groups`）。
public struct TmdbEpisodeGroupSummary: Codable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let type: Int
    public let groupCount: Int
    public let episodeCount: Int

    public init(id: String, name: String, type: Int = 0, groupCount: Int = 0, episodeCount: Int = 0) {
        self.id = id
        self.name = name
        self.type = type
        self.groupCount = groupCount
        self.episodeCount = episodeCount
    }
}

/// 1:1 逐行复刻自 Android `TmdbClient.kt`（641 行）：
/// - 二级缓存：1024 条内存 LRU + 7 天磁盘缓存（`Caches/tmdb/<sha1>.json`，每 100 次写入自动裁剪至 600 文件）
/// - Singleflight 在途去重 + 256 条 5 分钟搜索空结果负缓存
/// - `TmdbRequestPacer` 80ms API 节流 + HTTP 429 全局冷却
/// - 自动识别 v4 Bearer Token（含 2 个点）与 v3 `api_key`
/// - 双官方域名自动回退（`api.tmdb.org` ↔ `api.themoviedb.org`）+ 30 秒连接熔断
/// - `scoreMovie` / `scoreTv` 融合评分、`yearCandidates`、`zhTitle` 多地区中文回退、`findByImdbId`/`findByTvdbId`、`episodeFromSeasonBatch`、`collectionParts`/`collectionPoster`、`test`/`testImage`
public actor TmdbClient {
    public static let shared = TmdbClient()

    public static let imageTestPath = "/t/p/w92/9gk7adHYeDvHkCSEqAvQNLV5Uge.jpg"
    private static let cacheDays: TimeInterval = 7 * 86_400
    private static let maxMemCache = 1024
    private static let maxNegCache = 256
    private static let negTtlSeconds: TimeInterval = 5 * 60
    private static let maxDiskCacheFiles = 600

    private static let featuretteRegex = try! NSRegularExpression(
        pattern: #"花絮|幕后|特辑|制作|纪录|featurette|making[ -]?of|behind[ -]the[ -]scenes|visual (?:effects|journey)|assembling|a visual|\bwired\b|\bspecial\b|road to|：.*之路"#,
        options: [.caseInsensitive]
    )
    private static let cjkRegex = try! NSRegularExpression(pattern: #"[\u4e00-\u9fff]"#)

    private struct MemCacheEntry {
        let data: Data
        let diskMtime: TimeInterval
        var lastAccess: UInt64
    }

    // 与原 LRU 同步淘汰。同步读取只取不可变值，锁内不做文件访问和 JSON 解码。
    private final class DetailIndex: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (preview: TmdbDetailPreview, expires: TimeInterval)] = [:]

        func lookup(_ key: String) -> TmdbDetailPreview? {
            lock.withLock {
                guard let entry = entries[key], entry.expires > Date().timeIntervalSince1970 else { return nil }
                return entry.preview
            }
        }

        func insert(_ data: Data, key: String, expires: TimeInterval) {
            guard key.hasPrefix("/tv/") || key.hasPrefix("/movie/"),
                  let path = key.split(separator: "?", maxSplits: 1).first,
                  let id = Int(path.dropFirst(key.hasPrefix("/tv/") ? 4 : 7)) else { return }
            let preview = TmdbProductionRegions.preview(in: data, expectedID: id)
            lock.withLock { entries[key] = preview.map { ($0, expires) } }
        }

        func remove(_ key: String) { lock.withLock { entries[key] = nil } }
        func clear() { lock.withLock { entries.removeAll() } }
    }

    private let detailIndex = DetailIndex()
    private let customSession: URLSession?
    private let cacheDir: URL
    private var memCache: [String: MemCacheEntry] = [:]
    private var accessCounter: UInt64 = 0
    private var negSearchCache: [String: Date] = [:]
    private enum GetOutcome { case ok(Data), notFound, transientError }
    private var inFlight: [String: (UUID, Task<Data?, Error>)] = [:]
    private var diskWrites = 0

    /// 连接失败熔断：30 秒内快速失败，避免每个目录重复等连接超时。
    private var failUntil: Date = .distantPast
    private var failMsg: String?
    /// 官方首选连不上时自动切换到的另一个官方域名。
    private var autoBase: String?

    public init(session: URLSession? = nil, cacheDirectory: URL? = nil) {
        self.customSession = session
        self.cacheDir = cacheDirectory ?? AppDirs.tmdbCacheDir
    }

    // MARK: - 1. 缓存管理与故障熔断重置

    public func resetFailures() {
        failUntil = .distantPast
        failMsg = nil
        autoBase = nil
        negSearchCache.removeAll()
    }

    @discardableResult
    public func clearCache() -> Bool {
        clearMemoryCache()
        resetFailures()
        return AppDirs.clearFiles(in: cacheDir) { $0.pathExtension == "json" }
    }

    public func clearMemoryCache() {
        detailIndex.clear()
        memCache.removeAll()
        negSearchCache.removeAll()
    }

    private func isNegativeCached(_ key: String) -> Bool {
        guard let ts = negSearchCache[key] else { return false }
        if Date().timeIntervalSince(ts) < Self.negTtlSeconds { return true }
        negSearchCache.removeValue(forKey: key)
        return false
    }

    private func markNegative(_ key: String) {
        if negSearchCache.count >= Self.maxNegCache, let oldest = negSearchCache.min(by: { $0.value < $1.value })?.key {
            negSearchCache.removeValue(forKey: oldest)
        }
        negSearchCache[key] = Date()
    }

    private func cacheFileURL(for cacheKey: String) -> URL {
        let hash = Insecure.SHA1.hash(data: Data(cacheKey.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent("\(hash).json")
    }

    private func putMemCache(key: String, data: Data, diskMtime: TimeInterval) {
        accessCounter &+= 1
        if memCache.count >= Self.maxMemCache, let victim = memCache.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
            memCache.removeValue(forKey: victim)
            detailIndex.remove(victim)
        }
        detailIndex.insert(data, key: key, expires: diskMtime + Self.cacheDays)
        memCache[key] = MemCacheEntry(data: data, diskMtime: diskMtime, lastAccess: accessCounter)
    }

    private func pruneDiskCacheIfNeeded() {
        diskWrites += 1
        guard diskWrites % 100 == 0 else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-Self.cacheDays)
        var alive: [(URL, Date)] = []
        for url in files where url.pathExtension == "json" {
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: url)
            } else {
                alive.append((url, mtime))
            }
        }
        if alive.count > Self.maxDiskCacheFiles {
            let sorted = alive.sorted { $0.1 < $1.1 }
            for (url, _) in sorted.prefix(alive.count - Self.maxDiskCacheFiles) {
                try? fm.removeItem(at: url)
            }
        }
    }

    private nonisolated func localizedQuery(_ query: [String: String]) -> [String: String] {
        guard query["language"] == nil else { return query }
        var full = query
        let lang = AppSettings.shared.tmdbLanguage
        full["language"] = lang.isEmpty ? "zh-CN" : lang
        return full
    }

    private nonisolated func cacheKey(path: String, query: [String: String]) -> String {
        path + "?" + query
            .filter { $0.key != "api_key" }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "&")
    }

    private func cachedData(cacheKey: String, file: URL, now: Date, freshSince: Date? = nil) -> Data? {
        let minTs = freshSince?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude
        let diskMtime: TimeInterval? = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970)

        // 1. 内存 LRU 快速命中（校验磁盘 mtime 一致）
        if let mtime = diskMtime, mtime >= minTs, now.timeIntervalSince1970 - mtime < Self.cacheDays {
            if var hit = memCache[cacheKey], abs(hit.diskMtime - mtime) < 0.001 {
                accessCounter &+= 1
                hit.lastAccess = accessCounter
                memCache[cacheKey] = hit
                return hit.data
            }
            // 2. 磁盘缓存命中并回填内存 LRU
            if let diskData = try? Data(contentsOf: file), !diskData.isEmpty {
                putMemCache(key: cacheKey, data: diskData, diskMtime: mtime)
                return diskData
            }
        } else if diskMtime == nil, let hit = memCache[cacheKey], hit.diskMtime >= minTs, now.timeIntervalSince1970 - hit.diskMtime < Self.cacheDays {
            accessCounter &+= 1
            var updated = hit
            updated.lastAccess = accessCounter
            memCache[cacheKey] = updated
            return hit.data
        }
        return nil
    }

    private nonisolated func detailKey(kind: String, id: Int) -> String? {
        guard id > 0, kind == "movie" || kind == "tv" else { return nil }
        return cacheKey(path: "/\(kind)/\(id)", query: localizedQuery([:]))
    }

    nonisolated func memoryDetailPreview(kind: String, id: Int) -> TmdbDetailPreview? {
        detailKey(kind: kind, id: id).flatMap { detailIndex.lookup($0) }
    }

    /// 详情界面只读已在本机的同身份资料，不调用 GET，也不需要设置密钥。
    func cachedDetailPreview(kind: String, id: Int) -> TmdbDetailPreview? {
        guard let key = detailKey(kind: kind, id: id),
              cachedData(cacheKey: key, file: cacheFileURL(for: key), now: Date()) != nil else { return nil }
        return detailIndex.lookup(key)
    }

    func cachedProductionRegions(kind: String, id: Int, presentation: TmdbProductionRegions.Presentation) -> [String] {
        guard let preview = cachedDetailPreview(kind: kind, id: id) else { return [] }
        return presentation == .expanded ? preview.expanded : preview.compact
    }

    // MARK: - 2. 官方双域名回退、Bearer/api_key 自动识别与核心 GET

    private func activeConfig() -> TmdbNetConfig {
        let cfg = AppSettings.shared.tmdbNetConfig
        if cfg.apiHttpProblem() != nil {
            var safe = cfg
            safe.apiBase = TmdbNetConfig.altApi
            return safe
        }
        return cfg
    }

    private func candidateBases(for cfg: TmdbNetConfig) -> [String] {
        let official: Set<String> = [TmdbNetConfig.defaultApi, TmdbNetConfig.altApi]
        if let auto = autoBase, official.contains(cfg.apiBase) {
            return [auto]
        }
        if cfg.apiBase == TmdbNetConfig.altApi {
            return [TmdbNetConfig.altApi, TmdbNetConfig.defaultApi]
        }
        if cfg.apiBase == TmdbNetConfig.defaultApi {
            return [TmdbNetConfig.defaultApi, TmdbNetConfig.altApi]
        }
        return [cfg.apiBase]
    }

    private static func isConnectOrTimeoutError(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorNotConnectedToInternet,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorTimedOut,
            NSURLErrorSecureConnectionFailed,
            NSURLErrorServerCertificateUntrusted,
        ].contains(ns.code)
    }

    private static func netReason(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "域名解析失败"
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
                return "TLS 握手失败（可能被拦截）"
            case NSURLErrorTimedOut:
                return "请求超时"
            case NSURLErrorCannotConnectToHost, NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "连接超时 / 被拒绝"
            default:
                break
            }
        }
        return error.localizedDescription
    }

    public static func connectHelp(host: String, why: String) -> String {
        "无法连接 TMDB（\(host)）：\(why)。请开启代理，或在「设置 › TMDB 网络」填写 TMDB 代理或反代地址"
    }

    private func fetchApi(path: String, query: [String: String], bypassCache: Bool = false) async throws -> (statusCode: Int, data: Data) {
        let rawKey = KeychainStore.tmdbApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawKey.isEmpty else {
            throw DriveError.unauthorized("未设置 TMDB API 密钥")
        }
        let cleanKey = rawKey.hasPrefix("Bearer ") ? String(rawKey.dropFirst(7)).trimmingCharacters(in: .whitespaces) : rawKey
        let isBearer = cleanKey.filter { $0 == "." }.count == 2
        let cfg = activeConfig()
        let bases = candidateBases(for: cfg)

        var lastError: Error?
        var lastHost = ""
        for base in bases {
            let trimmedBase = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard var comps = URLComponents(string: "\(trimmedBase)\(path)") else { continue }
            var items = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            if !isBearer {
                items.insert(URLQueryItem(name: "api_key", value: cleanKey), at: 0)
            }
            comps.queryItems = items
            guard let url = comps.url else { continue }
            lastHost = url.host ?? trimmedBase

            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 25
            if bypassCache { req.cachePolicy = .reloadIgnoringLocalCacheData }
            req.setValue("MediaMindAI/\(UpdateChecker.currentVersion)", forHTTPHeaderField: "User-Agent")
            if isBearer {
                req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
            }

            try await TmdbRequestPacer.shared.acquire(isImage: false)
            let activeSession: URLSession
            if let custom = customSession {
                activeSession = custom
            } else {
                activeSession = await TmdbNet.shared.session(for: cfg)
            }
            do {
                let (data, resp) = try await activeSession.data(for: req)
                let httpResp = resp as? HTTPURLResponse
                let status = httpResp?.statusCode ?? 0
                if status == 429 {
                    await TmdbRequestPacer.shared.record429(retryAfter: httpResp?.value(forHTTPHeaderField: "Retry-After"))
                }
                if base != cfg.apiBase && autoBase == nil {
                    autoBase = base
                    await NetLog.shared.line("TMDB", "官方地址连不上，已自动改用 \(lastHost)")
                }
                return (status, data)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw CancellationError()
            } catch {
                lastError = error
                await NetLog.shared.error("TMDB", "\(lastHost) \(Self.netReason(error))")
                if !Self.isConnectOrTimeoutError(error) { break }
            }
        }

        let err = lastError ?? DriveError.network("无法连接 TMDB")
        let hostDesc = bases.count > 1 ? "api.tmdb.org / api.themoviedb.org" : lastHost
        let msg = Self.connectHelp(host: hostDesc, why: Self.netReason(err))
        if Self.isConnectOrTimeoutError(err) {
            failUntil = Date().addingTimeInterval(30)
            failMsg = msg
        }
        throw DriveError.network(msg)
    }

    public func get(path: String, query: [String: String] = [:], freshSince: Date? = nil) async -> Data? {
        if case let .ok(data) = await getOutcome(path: path, query: query, freshSince: freshSince) {
            return data
        }
        return nil
    }

    private func getOutcome(path: String, query: [String: String] = [:], freshSince: Date? = nil) async -> GetOutcome {
        let apiKey = KeychainStore.tmdbApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { return .transientError }

        let full = localizedQuery(query)
        let cacheKey = cacheKey(path: path, query: full)
        let now = Date()
        let cp = cacheFileURL(for: cacheKey)
        if let data = cachedData(cacheKey: cacheKey, file: cp, now: now, freshSince: freshSince) {
            return .ok(data)
        }

        // 熔断期内快速返回瞬时错误，避免误写负缓存
        if now < failUntil {
            return .transientError
        }

        // 3. Singleflight 在途去重
        if let existing = inFlight[cacheKey]?.1 {
            do {
                if let data = try await existing.value {
                    return .ok(data)
                }
                return .notFound
            } catch {
                return .transientError
            }
        }

        let task = Task<Data?, Error> { [self] in
            let (status, data) = try await self.fetchApi(path: path, query: full)
            guard (200...299).contains(status) else {
                if status == 401 {
                    await NetLog.shared.error("TMDB", "TMDB API 密钥无效（HTTP 401），请在 TMDB 网络设置中重新填写")
                } else {
                    await NetLog.shared.error("TMDB", "\(path) HTTP \(status)")
                }
                if status != 404 {
                    throw DriveError.api(code: status, message: "TMDB HTTP \(status)")
                }
                return nil
            }
            return data
        }
        let token = UUID()
        inFlight[cacheKey] = (token, task)

        defer {
            if inFlight[cacheKey]?.0 == token {
                inFlight.removeValue(forKey: cacheKey)
            }
        }
        do {
            guard let data = try await task.value else { return .notFound }
            var savedMtime = Date().timeIntervalSince1970
            if let text = String(data: data, encoding: .utf8) {
                try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                try? AtomicFileIO.writeText(text, to: cp)
                if let m = try? cp.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970 {
                    savedMtime = m
                }
                pruneDiskCacheIfNeeded()
            }
            putMemCache(key: cacheKey, data: data, diskMtime: savedMtime)
            return .ok(data)
        } catch {
            return .transientError
        }
    }

    // MARK: - 3. 连通性与图片测试

    public func testConnectivity() async -> Bool {
        if case .success = await test() { return true }
        return false
    }

    /// 1:1 复刻 Android `TmdbClient.test()`：测试 `/configuration` 并返回中文耗时说明。
    public func test() async -> Result<String, Error> {
        resetFailures()
        let started = DispatchTime.now().uptimeNanoseconds
        do {
            let (status, _) = try await fetchApi(path: "/configuration", query: [:], bypassCache: true)
            let ms = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            let cfg = activeConfig()
            let usedBase = autoBase ?? cfg.apiBase
            let host = URL(string: usedBase)?.host ?? usedBase
            let via = autoBase != nil ? "（首选地址不通，已自动改用另一个官方地址）" : ""
            switch status {
            case 200:
                return .success("连接成功：\(host) · \(ms)ms\(via)")
            case 401:
                return .failure(DriveError.unauthorized("已连上 \(host)，但 TMDB API 密钥无效（HTTP 401）"))
            default:
                return .failure(DriveError.api(code: status, message: "\(host) 返回 HTTP \(status)（\(ms)ms），如使用反代请检查地址"))
            }
        } catch {
            return .failure(error)
        }
    }

    /// 1:1 复刻 Android `TmdbClient.testImage()`：下载测试海报并报告可用图片主机与耗时。
    public func testImage() async -> Result<String, Error> {
        let started = DispatchTime.now().uptimeNanoseconds
        let cfg = activeConfig()
        let url = TmdbNetConfig.defaultImage + Self.imageTestPath
        do {
            let bytes = try await TmdbNet.shared.downloadImageWithFallback(urlStr: url, config: cfg, session: customSession, bypassCache: true)
            let ms = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            let pref = await TmdbNet.shared.preferredImageBase ?? cfg.imageBase
            let host = URL(string: pref)?.host ?? pref
            return .success("图片正常：\(host) · \(ms)ms（\(bytes.count) B）")
        } catch {
            return .failure(error)
        }
    }

    // MARK: - 4. 融合搜索、评分排序与多地区中文名回退

    public nonisolated static func yearCandidates(_ year: String?) -> [String?] {
        guard let trimmed = year?.trimmingCharacters(in: .whitespacesAndNewlines),
              let y = Int(trimmed), trimmed.count == 4 else {
            return [nil]
        }
        return [trimmed, "\(y + 1)", "\(y - 1)", nil]
    }

    public nonisolated static func splitQuery(_ query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var out: [String] = [trimmed]
        let hasCjk = cjkRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) != nil
        if hasCjk {
            let parts = trimmed.components(separatedBy: CharacterSet(charactersIn: " /|·:：-"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 2 }
            let cjkPart = parts.filter { cjkRegex.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil }.joined(separator: " ")
            let latinPart = parts.filter { cjkRegex.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) == nil }.joined(separator: " ")
            if !cjkPart.isEmpty && cjkPart != trimmed { out.append(cjkPart) }
            if latinPart.count >= 3 && latinPart != trimmed { out.append(latinPart) }
        }
        return out
    }

    public nonisolated static func scoreMovieRaw(_ item: [String: Any], parts: [String], year: String?) -> Double {
        let title = (item["title"] as? String) ?? ""
        let orig = (item["original_title"] as? String) ?? ""
        let rawNames = [title, orig].filter { !$0.isEmpty }
        var best = 0.0
        for q in parts {
            for n in rawNames {
                best = max(best, TitleScorer.titleSimilarityScore(q, n))
            }
        }
        var score = best
        let cjkParts = parts.filter { Self.hasCjk($0) }
        if !cjkParts.isEmpty {
            var cjkBest = 0.0
            for q in cjkParts {
                for n in rawNames {
                    cjkBest = max(cjkBest, TitleScorer.titleSimilarityScore(q, n))
                }
            }
            if cjkBest >= 85.0 {
                score += 35.0
            } else if !rawNames.contains(where: { Self.hasCjk($0) }) {
                score -= 20.0
            }
        }
        let ry = String(((item["release_date"] as? String) ?? "").prefix(4))
        let releaseYear = ry.count == 4 ? Int(ry) : nil
        let queryYear = year.flatMap { Int($0) }
        if let qy = queryYear, let ryi = releaseYear {
            let diff = abs(ryi - qy)
            switch diff {
            case 0: score += 40.0
            case 1: score += 15.0
            default: score -= 20.0
            }
        } else if let y = year, !y.isEmpty {
            score -= 10.0
        }
        let votes = (item["vote_count"] as? NSNumber)?.doubleValue ?? 0
        let popularity = (item["popularity"] as? NSNumber)?.doubleValue ?? 0
        score += 12.0 * log10(1.0 + votes) + 5.0 * log10(1.0 + popularity)
        if votes < 10 { score -= 20.0 }
        if (item["video"] as? Bool) == true { score -= 60.0 }
        let combined = "\(title) \(orig)"
        if featuretteRegex.firstMatch(in: combined, range: NSRange(location: 0, length: (combined as NSString).length)) != nil {
            score -= 60.0
        }
        return score
    }

    public nonisolated static func hasCjk(_ s: String) -> Bool {
        cjkRegex.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    public nonisolated static func scoreTvRaw(_ item: [String: Any], parts: [String], year: String?) -> Double {
        let name = (item["name"] as? String) ?? ""
        let orig = (item["original_name"] as? String) ?? ""
        let rawNames = [name, orig].filter { !$0.isEmpty }
        var best = 0.0
        for q in parts {
            for n in rawNames {
                best = max(best, TitleScorer.titleSimilarityScore(q, n))
            }
        }
        var score = best
        let cjkParts = parts.filter { Self.hasCjk($0) }
        if !cjkParts.isEmpty {
            var cjkBest = 0.0
            for q in cjkParts {
                for n in rawNames {
                    cjkBest = max(cjkBest, TitleScorer.titleSimilarityScore(q, n))
                }
            }
            if cjkBest >= 85.0 {
                score += 35.0
            } else if !rawNames.contains(where: { Self.hasCjk($0) }) {
                score -= 20.0
            }
        }
        let fy = String(((item["first_air_date"] as? String) ?? "").prefix(4))
        let firstYear = fy.count == 4 ? Int(fy) : nil
        let queryYear = year.flatMap { Int($0) }
        if let qy = queryYear, let fyi = firstYear {
            let diff = abs(fyi - qy)
            switch diff {
            case 0: score += 40.0
            case 1: score += 15.0
            default: score -= 20.0
            }
        } else if let y = year, !y.isEmpty {
            score -= 10.0
        }
        let votes = (item["vote_count"] as? NSNumber)?.doubleValue ?? 0
        let popularity = (item["popularity"] as? NSNumber)?.doubleValue ?? 0
        score += 10.0 * log10(1.0 + votes) + 5.0 * log10(1.0 + popularity)
        return score
    }

    private func searchMovieRaw(query: String, year: String?) async -> [[String: Any]] {
        let negKey = "m|\(query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())|\(year ?? "")"
        if isNegativeCached(negKey) { return [] }
        var params: [String: String] = ["query": query, "include_adult": "false"]
        if let y = year, !y.isEmpty { params["primary_release_year"] = y }
        switch await getOutcome(path: "/search/movie", query: params) {
        case .ok(let data):
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let results = obj["results"] as? [[String: Any]] else {
                return []
            }
            if results.isEmpty { markNegative(negKey) }
            return results
        case .notFound:
            markNegative(negKey)
            return []
        case .transientError:
            return []
        }
    }

    private func searchTvRaw(query: String, year: String?) async -> [[String: Any]] {
        let negKey = "t|\(query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())|\(year ?? "")"
        if isNegativeCached(negKey) { return [] }
        var params: [String: String] = ["query": query, "include_adult": "false"]
        if let y = year, !y.isEmpty { params["first_air_date_year"] = y }
        switch await getOutcome(path: "/search/tv", query: params) {
        case .ok(let data):
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let results = obj["results"] as? [[String: Any]] else {
                return []
            }
            if results.isEmpty { markNegative(negKey) }
            return results
        case .notFound:
            markNegative(negKey)
            return []
        case .transientError:
            return []
        }
    }

    /// 融合搜索电影：多拆分子串 + 年份候选 `[y, y+1, y-1, nil]` + 综合评分降序返回。
    public func searchMovie(query: String, year: Int? = nil) async -> [MatchInfo] {
        let yearStr = year.map { "\($0)" }
        let parts = Self.splitQuery(query)
        guard !parts.isEmpty else { return [] }

        var byId: [Int: [String: Any]] = [:]
        var orderedIds: [Int] = []

        func merge(_ batch: [[String: Any]]) {
            for item in batch {
                guard let id = item["id"] as? Int, id > 0 else { continue }
                if byId[id] == nil {
                    byId[id] = item
                    orderedIds.append(id)
                }
            }
        }

        for q in parts {
            merge(await searchMovieRaw(query: q, year: yearStr))
        }
        let rankedFirst = orderedIds.compactMap { byId[$0] }.sorted {
            Self.scoreMovieRaw($0, parts: parts, year: yearStr) > Self.scoreMovieRaw($1, parts: parts, year: yearStr)
        }
        let bestScore = rankedFirst.first.map { Self.scoreMovieRaw($0, parts: parts, year: yearStr) } ?? -1e9
        let yearOk = yearStr == nil || ((rankedFirst.first?["release_date"] as? String) ?? "").hasPrefix(yearStr!)
        if !(rankedFirst.first != nil && yearOk && bestScore >= 135.0) {
            for y in Self.yearCandidates(yearStr).dropFirst() {
                for q in parts {
                    merge(await searchMovieRaw(query: q, year: y))
                }
            }
        }

        let ranked = orderedIds.compactMap { byId[$0] }.sorted {
            Self.scoreMovieRaw($0, parts: parts, year: yearStr) > Self.scoreMovieRaw($1, parts: parts, year: yearStr)
        }
        var out: [MatchInfo] = []
        out.reserveCapacity(ranked.count)
        for item in ranked {
            if let info = parseSearchItem(item, kind: "movie") {
                out.append(info)
            }
        }
        if ranked.count >= 2 && out.count >= 2 {
            let s1 = Self.scoreMovieRaw(ranked[0], parts: parts, year: yearStr)
            let s2 = Self.scoreMovieRaw(ranked[1], parts: parts, year: yearStr)
            if AiCandidateReranker.shouldRerank(topScore: s1, secondScore: s2),
               let picked = await AiCandidateReranker.rerank(rawName: query, kind: "movie", candidates: out),
               let idx = out.firstIndex(where: { $0.id == picked.id }), idx > 0 {
                let chosen = out.remove(at: idx)
                out.insert(chosen, at: 0)
            }
        }
        if let first = out.first {
            let zh = await zhTitle(kind: "movie", id: first.id, title: first.title)
            if zh != first.title {
                out[0] = MatchInfo(
                    kind: first.kind, id: first.id, title: zh, year: first.year,
                    posterPath: first.posterPath, backdropPath: first.backdropPath,
                    originalTitle: first.originalTitle, overview: first.overview,
                    rating: first.rating, collectionId: first.collectionId,
                    collectionName: first.collectionName, collectionPosterPath: first.collectionPosterPath,
                    genreIds: first.genreIds,
                    originalLanguage: first.originalLanguage
                )
            }
        }
        return out
    }

    /// 融合搜索剧集：多拆分子串 + 年份候选 `[y, y+1, y-1, nil]` + 综合评分降序返回。
    public func searchTv(query: String, year: Int? = nil) async -> [MatchInfo] {
        let yearStr = year.map { "\($0)" }
        let parts = Self.splitQuery(query)
        guard !parts.isEmpty else { return [] }

        var byId: [Int: [String: Any]] = [:]
        var orderedIds: [Int] = []

        func merge(_ batch: [[String: Any]]) {
            for item in batch {
                guard let id = item["id"] as? Int, id > 0 else { continue }
                if byId[id] == nil {
                    byId[id] = item
                    orderedIds.append(id)
                }
            }
        }

        for q in parts {
            merge(await searchTvRaw(query: q, year: yearStr))
        }
        let rankedFirst = orderedIds.compactMap { byId[$0] }.sorted {
            Self.scoreTvRaw($0, parts: parts, year: yearStr) > Self.scoreTvRaw($1, parts: parts, year: yearStr)
        }
        let bestScore = rankedFirst.first.map { Self.scoreTvRaw($0, parts: parts, year: yearStr) } ?? -1e9
        let yearOk = yearStr == nil || ((rankedFirst.first?["first_air_date"] as? String) ?? "").hasPrefix(yearStr!)
        let queryHasCjk = parts.contains(where: { Self.hasCjk($0) })
        let topHasCjk = rankedFirst.first.map {
            Self.hasCjk(($0["name"] as? String) ?? "") || Self.hasCjk(($0["original_name"] as? String) ?? "")
        } ?? false
        if !(rankedFirst.first != nil && yearOk && bestScore >= 110.0 && (!queryHasCjk || topHasCjk)) {
            for y in Self.yearCandidates(yearStr).dropFirst() {
                for q in parts {
                    merge(await searchTvRaw(query: q, year: y))
                }
                let bestNow = orderedIds.compactMap { byId[$0] }
                    .map { Self.scoreTvRaw($0, parts: parts, year: yearStr) }
                    .max() ?? -1e9
                if bestNow >= 110.0 { break }
            }
        }

        let ranked = orderedIds.compactMap { byId[$0] }.sorted {
            Self.scoreTvRaw($0, parts: parts, year: yearStr) > Self.scoreTvRaw($1, parts: parts, year: yearStr)
        }
        var out: [MatchInfo] = []
        out.reserveCapacity(ranked.count)
        for item in ranked {
            if let info = parseSearchItem(item, kind: "tv") {
                out.append(info)
            }
        }
        if ranked.count >= 2 && out.count >= 2 {
            let s1 = Self.scoreTvRaw(ranked[0], parts: parts, year: yearStr)
            let s2 = Self.scoreTvRaw(ranked[1], parts: parts, year: yearStr)
            if AiCandidateReranker.shouldRerank(topScore: s1, secondScore: s2),
               let picked = await AiCandidateReranker.rerank(rawName: query, kind: "tv", candidates: out),
               let idx = out.firstIndex(where: { $0.id == picked.id }), idx > 0 {
                let chosen = out.remove(at: idx)
                out.insert(chosen, at: 0)
            }
        }
        if let first = out.first {
            let zh = await zhTitle(kind: "tv", id: first.id, title: first.title)
            if zh != first.title {
                out[0] = MatchInfo(
                    kind: first.kind, id: first.id, title: zh, year: first.year,
                    posterPath: first.posterPath, backdropPath: first.backdropPath,
                    originalTitle: first.originalTitle, overview: first.overview,
                    rating: first.rating, collectionId: first.collectionId,
                    collectionName: first.collectionName, collectionPosterPath: first.collectionPosterPath,
                    genreIds: first.genreIds,
                    originalLanguage: first.originalLanguage
                )
            }
        }
        return out
    }

    /// 标题不含汉字时，查询 `/translations` 按 `CN → SG → TW → HK` 回退官方中文名。
    public func zhTitle(kind: String, id: Int, title: String) async -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return title }
        let lang = AppSettings.shared.tmdbLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lang.isEmpty || lang.hasPrefix("zh") else { return trimmed }
        if Self.cjkRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) != nil {
            return trimmed
        }
        let titles = await titleTranslations(kind: kind, id: id)
        return titles["zh"] ?? trimmed
    }

    func titleTranslations(kind: String, id: Int) async -> [String: String] {
        let seg = kind == "tv" ? "tv" : "movie"
        guard let data = await get(path: "/\(seg)/\(id)/translations", query: [:]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = obj["translations"] as? [[String: Any]] else { return [:] }
        var names = [String: String]()
        for item in list {
            guard let lang = item["iso_639_1"] as? String, lang == "zh" || lang == "en",
                  let region = item["iso_3166_1"] as? String, let fields = item["data"] as? [String: Any],
                  let name = (fields[kind == "tv" ? "name" : "title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            names[lang + region] = name
            if names[lang] == nil { names[lang] = name }
        }
        let zh = names["zhCN"] ?? names["zhSG"] ?? names["zhTW"] ?? names["zhHK"] ?? names["zh"]
        let en = names["enUS"] ?? names["enGB"] ?? names["en"]
        return ["zh": zh, "en": en].compactMapValues { $0 }
    }

    // MARK: - 5. 详情、季集批量拉取、剧集组、合集与外部 ID 反查

    public func movieDetails(id: Int) async -> MatchInfo? {
        guard let data = await get(path: "/movie/\(id)"),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let rawTitle = (obj["title"] as? String) ?? (obj["original_title"] as? String) ?? ""
        let title = await zhTitle(kind: "movie", id: id, title: rawTitle)
        let year = String(((obj["release_date"] as? String) ?? "").prefix(4))
        let col = obj["belongs_to_collection"] as? [String: Any]
        return MatchInfo(
            kind: "movie",
            id: id,
            title: title,
            year: year,
            posterPath: obj["poster_path"] as? String,
            backdropPath: obj["backdrop_path"] as? String,
            originalTitle: obj["original_title"] as? String,
            overview: obj["overview"] as? String ?? "",
            rating: obj["vote_average"] as? Double,
            collectionId: col?["id"] as? Int,
            collectionName: col?["name"] as? String,
            collectionPosterPath: col?["poster_path"] as? String,
            genreIds: (obj["genres"] as? [[String: Any]])?.compactMap { $0["id"] as? Int },
            originalLanguage: obj["original_language"] as? String
        )
    }

    public func tvDetails(id: Int) async -> MatchInfo? {
        guard let data = await get(path: "/tv/\(id)"),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let rawTitle = (obj["name"] as? String) ?? (obj["original_name"] as? String) ?? ""
        let title = await zhTitle(kind: "tv", id: id, title: rawTitle)
        let year = String(((obj["first_air_date"] as? String) ?? "").prefix(4))
        return MatchInfo(
            kind: "tv",
            id: id,
            title: title,
            year: year,
            posterPath: obj["poster_path"] as? String,
            backdropPath: obj["backdrop_path"] as? String,
            originalTitle: obj["original_name"] as? String,
            overview: obj["overview"] as? String ?? "",
            rating: obj["vote_average"] as? Double,
            genreIds: (obj["genres"] as? [[String: Any]])?.compactMap { $0["id"] as? Int },
            originalLanguage: obj["original_language"] as? String
        )
    }

    public func tvSeasonEpisodeCounts(id: Int) async -> (seasons: Int, episodes: Int)? {
        guard let inventory = await tvEpisodeInventory(id: id), inventory.seasons > 0, inventory.episodes > 0 else { return nil }
        return (inventory.seasons, inventory.episodes)
    }

    func tvEpisodeInventory(id: Int) async -> (seasons: Int, episodes: Int, counts: [Int: Int])? {
        guard let data = await get(path: "/tv/\(id)"),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var counts: [Int: Int] = [:]
        for season in obj["seasons"] as? [[String: Any]] ?? [] {
            if let number = season["season_number"] as? Int, let count = season["episode_count"] as? Int, count > 0 {
                counts[number] = count
            }
        }
        return (obj["number_of_seasons"] as? Int ?? 0, obj["number_of_episodes"] as? Int ?? 0, counts)
    }

    public func seasonMeta(tvId: Int, season: Int) async -> SeasonMeta? {
        guard let data = await get(path: "/tv/\(tvId)/season/\(season)"),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return Self.seasonInfo(obj, season: season)
    }

    private static func seasonInfo(_ obj: [String: Any], season: Int) -> SeasonMeta {
        return SeasonMeta(
            seasonNumber: season,
            name: obj["name"] as? String ?? "第 \(season) 季",
            airDate: obj["air_date"] as? String ?? "",
            overview: obj["overview"] as? String ?? "",
            posterPath: obj["poster_path"] as? String
        )
    }

    /// 综艺核对只用整季缓存，不为缺失的每个期号另外发一次单集请求。
    func varietyEpisodes(tvId: Int, season: Int) async -> [EpisodeMeta] {
        guard let data = await get(path: "/tv/\(tvId)/season/\(season)"),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let episodes = obj["episodes"] as? [[String: Any]] else { return [] }
        return episodes.compactMap { row in
            guard let ep = row["episode_number"] as? Int, ep > 0,
                  (row["season_number"] as? Int ?? season) == season else { return nil }
            return EpisodeMeta(seasonNumber: season, episodeNumber: ep, name: row["name"] as? String ?? "",
                airDate: row["air_date"] as? String ?? "", overview: "", stillPath: nil)
        }
    }

    struct SeasonPreview: Sendable {
        let info: SeasonMeta?
        var episodes: [Int: EpisodeMeta]
    }

    /// 同一季只解码一次，多版本只保留请求的集号。条目缺失时仍可回退单集接口。
    static func decodeSeasonPreview(_ data: Data?, season: Int, requested: Set<Int>) -> SeasonPreview {
        guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return SeasonPreview(info: nil, episodes: [:])
        }
        var episodes: [Int: EpisodeMeta] = [:]
        for row in obj["episodes"] as? [[String: Any]] ?? [] {
            guard let number = row["episode_number"] as? Int, requested.contains(number), episodes[number] == nil else { continue }
            episodes[number] = episodeInfo(row, season: season, episode: number)
            if episodes.count == requested.count { break }
        }
        return SeasonPreview(info: seasonInfo(obj, season: season), episodes: episodes)
    }

    func seasonPreview(tvId: Int, season: Int, requested: Set<Int>) async -> SeasonPreview {
        let path = "/tv/\(tvId)/season/\(season)"
        let data = await get(path: path)
        var result = Self.decodeSeasonPreview(data, season: season, requested: requested)
        for episode in requested.sorted() where result.episodes[episode] == nil {
            guard !Task.isCancelled else { break }
            if let data = await get(path: "\(path)/episode/\(episode)"),
               let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result.episodes[episode] = Self.episodeInfo(row, season: season, episode: episode)
            }
        }
        return result
    }

    private static func episodeInfo(_ row: [String: Any], season: Int, episode: Int) -> EpisodeMeta {
        EpisodeMeta(seasonNumber: season, episodeNumber: episode,
                    name: row["name"] as? String ?? "第 \(episode) 集",
                    airDate: row["air_date"] as? String ?? "", overview: row["overview"] as? String ?? "",
                    stillPath: row["still_path"] as? String)
    }

    public func episodeFromSeasonBatch(tvId: Int, season: Int, episode: Int) async -> EpisodeMeta? {
        await seasonPreview(tvId: tvId, season: season, requested: [episode]).episodes[episode]
    }

    /// 拉取电影或剧集官方 ClearLogo 路径（优先中文，其次英文/无语言，按评分降序）。
    public func clearlogoPath(kind: String, id: Int) async -> String? {
        let seg = kind == "tv" ? "tv" : "movie"
        guard let data = await get(path: "/\(seg)/\(id)/images", query: ["include_image_language": "zh,en,null"]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let logos = obj["logos"] as? [[String: Any]] else { return nil }
        let sorted = logos.sorted { a, b in
            let la = (a["iso_639_1"] as? String) == "zh" ? 2 : ((a["iso_639_1"] as? String) == "en" ? 1 : 0)
            let lb = (b["iso_639_1"] as? String) == "zh" ? 2 : ((b["iso_639_1"] as? String) == "en" ? 1 : 0)
            if la != lb { return la > lb }
            return (a["vote_average"] as? Double ?? 0) > (b["vote_average"] as? Double ?? 0)
        }
        return sorted.compactMap { $0["file_path"] as? String }.first(where: { !$0.isEmpty })
    }

    /// 读取 TMDB 合集官方海报；若合集无图，自动回退为系列内最早有图电影的海报。
    public func collectionPoster(collectionId: Int) async -> String? {
        guard let data = await get(path: "/collection/\(collectionId)"),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let p = obj["poster_path"] as? String, !p.isEmpty { return p }
        let parts = obj["parts"] as? [[String: Any]] ?? []
        let sorted = parts.sorted {
            let y1 = Int(String(($0["release_date"] as? String ?? "").prefix(4))) ?? 9999
            let y2 = Int(String(($1["release_date"] as? String ?? "").prefix(4))) ?? 9999
            return y1 < y2
        }
        return sorted.compactMap { $0["poster_path"] as? String }.first(where: { !$0.isEmpty })
    }

    /// 合集没有部号字段。用完整上映日排序，缺日期、重复 ID 或同日无法确定顺序时保留原名。
    func collectionPosition(movieId: Int, collectionId: Int) async -> Int? {
        guard let data = await get(path: "/collection/\(collectionId)", query: [:]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let parts = obj["parts"] as? [[String: Any]] else { return nil }
        return Self.releasePosition(movieId: movieId, parts: parts)
    }

    static func releasePosition(movieId: Int, parts: [[String: Any]]) -> Int? {
        var dates: [Int: String] = [:]
        for part in parts {
            guard let id = part["id"] as? Int, id > 0, dates[id] == nil,
                  let date = part["release_date"] as? String,
                  date.range(of: #"^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$"#,
                             options: .regularExpression) != nil else { return nil }
            dates[id] = date
        }
        guard let date = dates[movieId], dates.values.filter({ $0 == date }).count == 1 else { return nil }
        return 1 + dates.values.filter { $0 < date }.count
    }

    public func collectionParts(collectionId: Int) async -> [MatchInfo] {
        guard let data = await get(path: "/collection/\(collectionId)", query: [:]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let parts = obj["parts"] as? [[String: Any]] else {
            return []
        }
        let colName = obj["name"] as? String
        let colPoster = obj["poster_path"] as? String
        let sorted = parts.sorted {
            let y1 = Int(String(($0["release_date"] as? String ?? "").prefix(4))) ?? 9999
            let y2 = Int(String(($1["release_date"] as? String ?? "").prefix(4))) ?? 9999
            return y1 < y2
        }
        return sorted.compactMap { item -> MatchInfo? in
            guard let id = item["id"] as? Int, id > 0,
                  let title = (item["title"] as? String) ?? (item["original_title"] as? String) else { return nil }
            let release = (item["release_date"] as? String) ?? ""
            return MatchInfo(
                kind: "movie",
                id: id,
                title: title,
                year: String(release.prefix(4)),
                posterPath: item["poster_path"] as? String,
                backdropPath: item["backdrop_path"] as? String,
                originalTitle: item["original_title"] as? String,
                overview: (item["overview"] as? String) ?? "",
                rating: item["vote_average"] as? Double,
                collectionId: collectionId,
                collectionName: colName,
                collectionPosterPath: colPoster,
                genreIds: item["genre_ids"] as? [Int],
                originalLanguage: item["original_language"] as? String
            )
        }
    }

    public func findByExternalId(_ externalId: String, source: String, preferKind: String? = nil) async -> MatchInfo? {
        guard let data = await get(path: "/find/\(externalId)", query: ["external_source": source]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let movie = (obj["movie_results"] as? [[String: Any]])?.first.flatMap { parseSearchItem($0, kind: "movie") }
        let tv = (obj["tv_results"] as? [[String: Any]])?.first.flatMap { parseSearchItem($0, kind: "tv") }
        if preferKind == "tv" { return tv ?? movie }
        return movie ?? tv
    }

    public func findByImdbId(_ imdbId: String, preferKind: String? = nil) async -> MatchInfo? {
        let clean = imdbId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard clean.hasPrefix("tt") else { return nil }
        return await findByExternalId(clean, source: "imdb_id", preferKind: preferKind)
    }

    public func findByTvdbId(_ tvdbId: Int) async -> MatchInfo? {
        guard tvdbId > 0 else { return nil }
        return await findByExternalId("\(tvdbId)", source: "tvdb_id", preferKind: "tv")
    }

    public func tvSeasonCounts(id: Int) async -> [Int: Int] {
        await tvEpisodeInventory(id: id)?.counts ?? [:]
    }

    public func tvEpisodeGroups(tvId: Int) async -> [TmdbEpisodeGroupSummary] {
        guard let data = await get(path: "/tv/\(tvId)/episode_groups", query: [:]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let results = obj["results"] as? [[String: Any]] else {
            return []
        }
        return results.compactMap { g in
            guard let id = g["id"] as? String, !id.isEmpty else { return nil }
            return TmdbEpisodeGroupSummary(
                id: id,
                name: (g["name"] as? String) ?? "",
                type: (g["type"] as? Int) ?? 0,
                groupCount: (g["group_count"] as? Int) ?? 0,
                episodeCount: (g["episode_count"] as? Int) ?? 0
            )
        }
    }

    public func tvEpisodeGroupDetails(groupId: String) async -> [[EpisodeMapping.EpisodeKey]] {
        guard let data = await get(path: "/tv/episode_group/\(groupId)", query: [:]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let groups = obj["groups"] as? [[String: Any]] else {
            return []
        }
        let sortedGroups = groups.sorted { ($0["order"] as? Int ?? 0) < ($1["order"] as? Int ?? 0) }
        return sortedGroups.map { g in
            let eps = (g["episodes"] as? [[String: Any]] ?? [])
                .sorted { ($0["order"] as? Int ?? 0) < ($1["order"] as? Int ?? 0) }
            return eps.compactMap { ep -> EpisodeMapping.EpisodeKey? in
                guard let s = ep["season_number"] as? Int, let e = ep["episode_number"] as? Int else { return nil }
                return EpisodeMapping.EpisodeKey(season: s, episode: e)
            }
        }
    }

    private func parseSearchItem(_ o: [String: Any], kind: String) -> MatchInfo? {
        guard let id = o["id"] as? Int, id > 0 else { return nil }
        let title = (kind == "movie" ? (o["title"] as? String ?? o["original_title"] as? String) : (o["name"] as? String ?? o["original_name"] as? String)) ?? ""
        let orig = kind == "movie" ? (o["original_title"] as? String) : (o["original_name"] as? String)
        let dateStr = (kind == "movie" ? o["release_date"] : o["first_air_date"]) as? String ?? ""
        return MatchInfo(
            kind: kind,
            id: id,
            title: title,
            year: String(dateStr.prefix(4)),
            posterPath: o["poster_path"] as? String,
            backdropPath: o["backdrop_path"] as? String,
            originalTitle: orig,
            overview: o["overview"] as? String ?? "",
            rating: o["vote_average"] as? Double,
            genreIds: o["genre_ids"] as? [Int],
            originalLanguage: o["original_language"] as? String
        )
    }
}

/// 使用剧集详情中每季独立的首播日期、集数。缺项不以整剧首播年或来源值代替。
public struct ManualSeason: Identifiable, Sendable, Codable, Hashable {
    let number: Int
    let year: Int?
    let count: Int?
    var name: String = ""
    public var id: Int { number }
    var label: String { number == 0 ? "特别篇" : "第 \(number) 季" }

    static func decode(_ data: Data, showID: Int) -> [Self]? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["id"] as? Int == showID, let items = object["seasons"] as? [[String: Any]] else { return nil }
        var seen = Set<Int>()
        return items.compactMap { item -> Self? in
            guard let number = item["season_number"] as? Int, (0...99).contains(number),
                  seen.insert(number).inserted else { return nil }
            let date = item["air_date"] as? String ?? ""
            let year = date.count >= 4 ? Int(date.prefix(4)) : nil
            let count = item["episode_count"] as? Int
            return Self(number: number, year: year, count: count.flatMap { $0 > 0 ? $0 : nil },
                        name: item["name"] as? String ?? "")
        }.sorted { $0.number < $1.number }
    }
}

extension TmdbClient {
    func manualSeasons(showID: Int) async -> [ManualSeason]? {
        guard let data = await get(path: "/tv/\(showID)"), !Task.isCancelled else { return nil }
        return ManualSeason.decode(data, showID: showID)
    }
}
