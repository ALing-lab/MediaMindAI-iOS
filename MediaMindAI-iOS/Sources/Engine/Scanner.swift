import Foundation

/// 一次扫描及其结构化子任务共用同一个暂停点。仅暂停时分配等待者，不轮询。
public final class ScanPauseGate: @unchecked Sendable {
    @TaskLocal fileprivate static var current: ScanPauseGate?
    private let lock = NSLock()
    private var paused = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    public init() {}
    public var isPaused: Bool { lock.withLock { paused } }
    var hasWaiters: Bool { lock.withLock { !waiters.isEmpty } }

    public func pause() { lock.withLock { paused = true } }

    public func resume() {
        let pending = lock.withLock {
            paused = false
            defer { waiters = [:] }
            return waiters
        }
        for waiter in pending.values { waiter.resume() }
    }

    public func waitIfPaused(isolation: isolated (any Actor)? = #isolation) async throws {
        try Task.checkCancellation()
        while isPaused {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter in
                    // 取消或继续可能先于登记。锁内复核，由取走等待者的一方在锁外唤醒。
                    let queued = lock.withLock {
                        guard paused, !Task.isCancelled else { return false }
                        waiters[id] = waiter
                        return true
                    }
                    if !queued { waiter.resume() }
                }
            } onCancel: {
                self.lock.withLock { self.waiters.removeValue(forKey: id) }?.resume()
            }
            try Task.checkCancellation()
        }
    }

    static func checkpoint(isolation: isolated (any Actor)? = #isolation) async throws {
        if let current { try await current.waitIfPaused(isolation: isolation) }
        else { try Task.checkCancellation() }
    }

    /// 不抛错的识别器沿用取消时提前返回的约定，外层扫描统一抛出 CancellationError。
    static func canContinue() async -> Bool { (try? await checkpoint()) != nil }

    /// 切回主线程后再核实，避免在排队期间暂停却仍推送新作品或进度。
    @MainActor fileprivate static func publish<T: Sendable>(_ value: T, to handler: @MainActor @Sendable (T) -> Void) async throws {
        try await checkpoint()
        handler(value)
    }
}

/// 默认生产级 TMDB 扫描提供者（1:1 对标 Android `Scanner.RealTmdb`，融合 `TmdbClient` + `HybridRecognitionOrchestrator`）。
public struct RealScannerTmdbProvider: ScannerTmdbProvider {
    public let tmdb: TmdbClient
    public let ai: AiRecognizerClient

    public init(tmdb: TmdbClient = .shared, ai: AiRecognizerClient = .shared) {
        self.tmdb = tmdb
        self.ai = ai
    }

    public func show(names: [String], fixedId: Int?) async -> (MatchInfo?, Int) {
        if let fixedId, let hit = await tmdb.tvDetails(id: fixedId) {
            return (hit, 0)
        }
        let sources = names.map { MediaParser.parse($0) }
        // 文件名可能比目录多一个中文名。双语证据冲突时必须留待确认，不能再由单语重试抢先选中同名剧。
        if let (index, hint) = InstallmentHint.bilingualSource(sources) {
            let hit = await hint.verifiedShow(provider: self, search: { await tmdb.searchTv(query: $0) })
            return (hit, hit == nil ? -1 : index)
        }
        for (idx, raw) in names.enumerated() {
            guard await ScanPauseGate.canContinue() else { return (nil, -1) }
            let parsed = sources[idx]
            // 先执行无 AI 的常规解析 + TMDB 检索；仅在最后一个候选名允许触发一次 AI 兜底，避免多候选名重复扣预算
            let allowAi = (idx == names.count - 1)
            if let hit = await HybridRecognitionOrchestrator.resolve(
                rawName: raw,
                folderName: raw,
                expectedKind: "tv",
                allowAiFallback: allowAi,
                tmdb: tmdb,
                ai: ai
            ), hit.kind == "tv" {
                return (hit, idx)
            }
            guard await ScanPauseGate.canContinue() else { return (nil, -1) }
            let candidates = await tmdb.searchTv(query: parsed.cleanTitle, year: parsed.year)
            if let best = HybridRecognitionOrchestrator.rerankCandidates(
                query: parsed.cleanTitle,
                year: parsed.year,
                candidates: candidates
            ).first,
               SequelDisambiguator.scoreCandidate(query: parsed.cleanTitle, queryYear: parsed.year, candidate: best) >= 45 {
                return (best, idx)
            }
        }
        return (nil, -1)
    }

    public func movie(stem: String, fallbackNames: [String], fallbackId: Int?) async -> MatchInfo? {
        if let fallbackId, let hit = await tmdb.movieDetails(id: fallbackId) {
            return hit
        }
        let all = ([stem] + fallbackNames).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for (idx, raw) in all.enumerated() {
            guard await ScanPauseGate.canContinue() else { return nil }
            let parsed = MediaParser.parse(raw)
            let allowAi = (idx == all.count - 1)
            if let hit = await HybridRecognitionOrchestrator.resolve(
                rawName: raw,
                folderName: fallbackNames.first ?? raw,
                expectedKind: "movie",
                allowAiFallback: allowAi,
                tmdb: tmdb,
                ai: ai
            ), hit.kind == "movie" {
                return hit
            }
            guard await ScanPauseGate.canContinue() else { return nil }
            let candidates = await tmdb.searchMovie(query: parsed.cleanTitle, year: parsed.year)
            if let best = HybridRecognitionOrchestrator.rerankCandidates(
                query: parsed.cleanTitle,
                year: parsed.year,
                candidates: candidates
            ).first,
               SequelDisambiguator.scoreCandidate(query: parsed.cleanTitle, queryYear: parsed.year, candidate: best) >= 45 {
                if best.collectionId == nil, await ScanPauseGate.canContinue(), let detailed = await tmdb.movieDetails(id: best.id) {
                    return detailed
                }
                return best
            }
        }
        return nil
    }

    public func movieInfo(id: Int) async -> MatchInfo? {
        await tmdb.movieDetails(id: id)
    }

    public func collectionPosition(movieId: Int, collectionId: Int) async -> Int? {
        guard await ScanPauseGate.canContinue() else { return nil }
        return await tmdb.collectionPosition(movieId: movieId, collectionId: collectionId)
    }

    public func collectionOf(movieId: Int) async -> (Int, String)? {
        guard let detail = await tmdb.movieDetails(id: movieId),
              let cid = detail.collectionId, cid > 0 else { return nil }
        return (cid, detail.collectionName ?? "")
    }

    public func collectionPosterOf(movieId: Int, collectionId: Int) async -> String? {
        if let detail = await tmdb.movieDetails(id: movieId),
           detail.collectionId == collectionId,
           let p = detail.collectionPosterPath, !p.isEmpty {
            return p
        }
        guard await ScanPauseGate.canContinue() else { return nil }
        return await tmdb.collectionPoster(collectionId: collectionId)
    }

    public func titleTranslations(kind: String, id: Int) async -> [String: String] {
        guard await ScanPauseGate.canContinue() else { return [:] }
        return await tmdb.titleTranslations(kind: kind, id: id)
    }

    public func seasons(showId: Int) async -> [ManualSeason] {
        guard await ScanPauseGate.canContinue() else { return [] }
        return await tmdb.manualSeasons(showID: showId) ?? []
    }

    public func collectionParts(collectionId: Int) async -> [MatchInfo] {
        guard await ScanPauseGate.canContinue() else { return [] }
        return await tmdb.collectionParts(collectionId: collectionId)
    }

    public func seasonCounts(showId: Int) async -> [Int: Int] {
        guard await ScanPauseGate.canContinue() else { return [:] }
        return await tmdb.tvSeasonCounts(id: showId)
    }

    public func varietyEpisodes(showId: Int, season: Int) async -> [EpisodeMeta] {
        guard await ScanPauseGate.canContinue() else { return [] }
        return await tmdb.varietyEpisodes(tvId: showId, season: season)
    }

    public func episodeGroupMap(groupId: String) async -> [EpisodeMapping.Episode: EpisodeMapping.Episode] {
        let subs = await tmdb.tvEpisodeGroupDetails(groupId: groupId)
        return EpisodeStrategyMapper.groupMap(groups: subs)
    }
}

/// 目录按实际读取数、识别按源视频和原盘、核对按已完成的步骤计数。nil 表示总量仍未知。
public struct ScanStageProgress: Equatable, Sendable {
    public enum Stage: CaseIterable, Sendable { case reading, recognizing, checking }
    public typealias Handler = @MainActor @Sendable (Self) -> Void
    public let stage: Stage
    public let completed: Int
    public let total: Int?
    public var isComplete: Bool { total == completed }
}

/// 仅在有新数据时合并密集回调。首项及阶段切换即时发布。
private struct ScanProgressThrottle {
    private var next = ContinuousClock.now

    mutating func shouldPublish() -> Bool {
        let now = ContinuousClock.now
        guard now >= next else { return false }
        next = now + .milliseconds(100)
        return true
    }
}

/// 并发云盘目录扫描与刮削规划主入口（1:1 贯通 `ScannerTreeEngine` + `ScannerTvAndBdmv` + `ScannerMovieLooseAndArtwork` + `ScannerReplan` + `PlanStore`）。
public enum Scanner {
    public typealias ProgressHandler = @Sendable (String, Int) -> Void
    public typealias RecognitionHandler = @MainActor @Sendable (RecognizedWork) -> Void
    public static let maxRecursionDepth = 6

    /// A match is visible immediately, but cannot become executable until the whole
    /// inventory, policy and original plan revision have been checked and committed.
    public struct RecognizedWork: Identifiable, Hashable, Sendable {
        public enum Source: Hashable, Sendable {
            case folder(String, String, Int) // physical folder + media kind + metadata ID
            case file(String) // physical source, not a title or a TMDB ID
        }
        public struct Identity: Hashable, Sendable {
            public let kind: String
            public let tmdbID: Int
        }
        public let identity: Identity
        public let collectionID: Int?
        public let id: Source
        public let title: String
        public let year: String
        public let posterPath: String?
        public let sourceLabel: String
        public let fileId: String?
    }

    /// 仅传递已完成目录的简要识别结果，不把尚未提交的动作交给界面执行。
    public struct LiveResult: Sendable {
        let identity: RecognizedWork.Identity
        let title: String
        let poster: String?
        let year: String
        let files: Int
        let needsReview: Bool
        let canOrganize: Bool
        let parts: Int
        let seriesName: String?
        let multipleVersions: Bool

        static func rows(groups: [PlanGroup], actions: [PlanAction], events: [MergeEvent]) -> [Self] {
            let grouped = Dictionary(grouping: actions, by: \.groupId)
            let versions = Set(events.filter(\.isVersion).map(\.incoming))
            return groups.map { group in
                let items = grouped[group.id] ?? []
                let id = RecognizedWork.Identity(kind: group.kind, tmdbID: group.tmdbId ?? 0)
                let review = group.needsManualMatchReview || items.contains { $0.op == "unmatched" || $0.blocked != nil }
                    || !ManualConfirmation.evaluateGroup(group, actions: items).isEmpty
                let count = group.kind == "collection" ? PreviewVersions.collectionInfo(items, folder: group.folderName).count : 0
                return Self(identity: id, title: group.title, poster: group.posterPath, year: group.year,
                    files: PreviewVersions.videoActions(items).count, needsReview: review,
                    canOrganize: items.contains { $0.selected && PlanSelection.executable($0) },
                    parts: count, seriesName: group.collectionName, multipleVersions: versions.contains(id))
            }
        }
    }
    /// 按扫描会话累计，最近作品滚出屏幕后仍保留统计。待确认优先于可整理。
    struct LiveSummary {
        typealias ID = RecognizedWork.Identity
        struct Work {
            var files = 0
            var movies = Set<Int>()
            var needsReview = false
            var canOrganize = false
            var ready: Bool { canOrganize && !needsReview }
        }

        private var works: [ID: Work] = [:]
        private(set) var ready = 0
        private(set) var pending = 0

        func hasResult(for key: ID) -> Bool { works[key] != nil }

        @discardableResult
        mutating func record(_ row: LiveResult, as key: ID) -> Work {
            var work = Work(files: row.files, needsReview: row.needsReview, canOrganize: row.canOrganize)
            if row.identity.kind == "movie" { work.movies.insert(row.identity.tmdbID) }
            return add(work, to: key)
        }

        mutating func merge(_ incoming: ID, into target: ID) {
            guard incoming != target, let work = take(incoming) else { return }
            _ = add(work, to: target)
        }

        private mutating func take(_ key: ID) -> Work? {
            guard let work = works.removeValue(forKey: key) else { return nil }
            if work.ready { ready -= 1 }
            if work.needsReview { pending -= 1 }
            return work
        }

        private mutating func add(_ incoming: Work, to key: ID) -> Work {
            var work = incoming
            // 无 TMDB 身份的未匹配目录分别计数，不能都归为同一个 0 号作品。
            if key.tmdbID > 0 {
                if var previous = take(key) {
                    previous.files += work.files
                    previous.movies.formUnion(work.movies)
                    previous.needsReview = previous.needsReview || work.needsReview
                    previous.canOrganize = previous.canOrganize || work.canOrganize
                    work = previous
                }
                works[key] = work
            }
            if work.ready { ready += 1 }
            if work.needsReview { pending += 1 }
            return work
        }
    }

    public typealias LiveResultHandler = @MainActor @Sendable ([LiveResult]) -> Void

    public struct MergeEvent: Sendable, Equatable {
        public let target: RecognizedWork.Identity
        public let incoming: RecognizedWork.Identity
        public let title: String
        public let poster: String?
        public let detail: String
        public var season: Int? = nil
        var isVersion = false
    }
    public typealias MergeHandler = @MainActor @Sendable (MergeEvent) -> Void

    private struct RecognitionContext: Sendable {
        let handler: RecognitionHandler?
    }
    @TaskLocal private static var recognitionContext: RecognitionContext?

    static func didRecognize(_ match: MatchInfo, folder: CloudEntry, file: CloudEntry? = nil, distinctFile: Bool = false) async {
        guard !Task.isCancelled, let context = recognitionContext, let recognitionHandler = context.handler else { return }
        let id: RecognizedWork.Source
        if distinctFile, let file { id = .file(file.fileId) }
        else { id = .folder(folder.fileId, match.kind, match.id) }
        let work = RecognizedWork(identity: .init(kind: match.kind, tmdbID: match.id),
            collectionID: match.kind == "movie" ? match.collectionId : nil, id: id, title: match.title, year: match.year, posterPath: match.posterPath,
            sourceLabel: file?.fileName ?? folder.fileName, fileId: file?.fileId)
        try? await ScanPauseGate.publish(work, to: recognitionHandler)
    }

    public static func scan(
        roots: [PlanRoot],
        drive: any CloudDrive,
        tmdb: TmdbClient = .shared,
        ai: AiRecognizerClient = .shared,
        tmdbProvider: (any ScannerTmdbProvider)? = nil,
        organizedKeys: Set<String> = [],
        taskPolicy: PolicyOverride? = nil,
        globalPolicies: DefaultPolicies? = nil,
        policySnapshot: PlanPolicySnapshot? = nil,
        planAdaptiveArchive: Bool = true,
        fullDrive: Bool = false,
        preflightTmdb: Bool = false,
        persistResult: Bool = true,
        onProgress: ProgressHandler? = nil,
        onProcessed: (@MainActor @Sendable (Int) -> Void)? = nil,
        livePeers: [ScrapePlan] = [],
        onMerge: MergeHandler? = nil,
        onResults: LiveResultHandler? = nil,
        onRecognition: RecognitionHandler? = nil
    ) async throws -> ScrapePlan {
        try await HybridRecognitionOrchestrator.withScanBudget {
        let captured = policySnapshot ?? .capture(defaults: globalPolicies, accountId: drive.accountId)
        let global = captured.defaults
        let context = RecognitionContext(handler: onRecognition)
        return try await $recognitionContext.withValue(context) {
        let profile = DriveRateProfile.forDrive(drive)
        // 快照已有独立读目录任务，不等整批兄弟目录到齐才处理第一部。
        let prefetchWidth = drive is ScanSnapshotDrive ? 1 : max(2, min(8, profile.maxConcurrentReads))
        let rememberHistory = AppSettings.shared.rememberHistory
        let effMoviePrefs = PolicyResolver.resolve(isTv: false, global: global, task: taskPolicy).naming
        let effTvPrefs = PolicyResolver.resolve(isTv: true, global: global, task: taskPolicy).naming
        let defaultTvStrategy = EpisodeStrategy(rawValue: taskPolicy?.episodeStrategy ?? global.episodeStrategy) ?? .original
        return try await StandardNaming.withPlanNaming(movie: effMoviePrefs, tv: effTvPrefs,
            fullFileSeparator: captured.fullFileSeparator == true) {
        let fullScrape = taskPolicy?.fullScrape ?? global.fullScrape
        let provider: any ScannerTmdbProvider = tmdbProvider ?? RealScannerTmdbProvider(tmdb: tmdb, ai: ai)
        if preflightTmdb {
            try await ScanPauseGate.checkpoint()
            onProgress?("检查 TMDB 连接…", 0)
            if case .failure(let err) = await tmdb.test() {
                throw err
            }
        }
        let tvHooks = ScannerMovieLooseAndArtwork.makeTvAndBdmvHooks(
            drive: drive,
            tmdb: provider,
            fullScrape: fullScrape
        )

        var groups: [PlanGroup] = []
        var actions: [PlanAction] = []
        var flags: [String] = []
        var visited: Set<String> = []
        var dirPathMap: [String: String] = [:]
        var scannedCount = 0

        var effectiveRoots: [PlanRoot] = {
            if fullDrive || roots.isEmpty {
                return [PlanRoot(folderId: drive.rootId, name: "根目录", parentId: nil)]
            }
            return roots
        }()
        // 根作品目录不在子列表中，必须把已知／查询到的父目录传给外层改名规划。
        for index in effectiveRoots.indices where effectiveRoots[index].parentId == nil && effectiveRoots[index].folderId != drive.rootId {
            let root = effectiveRoots[index]
            if let parent = try await drive.parentIdOf(fileId: root.folderId) {
                effectiveRoots[index] = PlanRoot(folderId: root.folderId, name: root.name, parentId: parent)
            }
        }

        let mergeEnabled = taskPolicy?.mergeSeries ?? global.mergeSeries
        let mergeMovies = taskPolicy?.mergeMovieSeries ?? global.mergeMovieSeries
        let mergeTv = taskPolicy?.mergeTvSeries ?? global.mergeTvSeries
        var merges = PreviewVersions.LiveMerges()
        var groupCursor = 0, actionCursor = 0
        if onMerge != nil {
            for peer in livePeers where peer.accountId == drive.accountId && peer.provider == drive.kind.rawValue
                && peer.scanBinding == drive.approvalBinding {
                try await ScanPauseGate.checkpoint()
                let pending = PreviewVersions.pendingActionsByGroup(in: peer).values.flatMap { $0 }
                // 跨计划只种入同作品的版本与季信息。系列归并遵循当前计划的范围。
                _ = merges.ingest(groups: peer.groups, actions: pending, listings: peer.scanListings ?? [:],
                                  movies: false, tv: mergeEnabled && mergeTv)
            }
        }
        func didProcess(_ count: Int) async throws {
            if onMerge != nil || onResults != nil {
                let batchGroups = Array(groups.dropFirst(groupCursor))
                let batchActions = Array(actions.dropFirst(actionCursor))
                groupCursor = groups.count
                actionCursor = actions.count
                let listings = await (drive as? ScanSnapshotDrive)?.captured().listings ?? [:]
                let events = merges.ingest(groups: batchGroups, actions: batchActions, listings: listings,
                                           movies: mergeEnabled && mergeMovies, tv: mergeEnabled && mergeTv)
                if let onMerge {
                    for event in events { try await ScanPauseGate.publish(event, to: onMerge) }
                }
                if let onResults, !batchGroups.isEmpty {
                    let rows = LiveResult.rows(groups: batchGroups, actions: batchActions, events: events)
                    try await ScanPauseGate.publish(rows, to: onResults)
                }
            }
            if let onProcessed { try await ScanPauseGate.publish(count, to: onProcessed) }
        }

        func walkContainer(dir: CloudEntry, items: [CloudEntry], depth: Int) async throws -> Int {
            try await ScanPauseGate.checkpoint()
            guard visited.insert(dir.fileId).inserted else { return 0 }
            var seen = 0
            var taken = Set(items.map { $0.fileName.lowercased() })

            if items.contains(where: { ScannerTreeEngine.isVideo($0) }) {
                onProgress?("匹配散文件：\(dir.fileName)", scannedCount)
                let batch = await ScannerMovieLooseAndArtwork.planLooseFiles(
                    dir: dir,
                    items: items,
                    tmdb: provider,
                    fullScrape: fullScrape,
                    actions: &actions,
                    groups: &groups,
                    flags: &flags,
                    taken: &taken
                )
                seen += batch
                try await didProcess(batch)
            }

            let childDirs = items.filter { $0.isDir && !ScannerTreeEngine.ignoredDir($0.fileName) }
            for chunkStart in stride(from: 0, to: childDirs.count, by: prefetchWidth) {
                try await ScanPauseGate.checkpoint()
                let slice = Array(childDirs[chunkStart..<min(chunkStart + prefetchWidth, childDirs.count)])
                var prefetchedMap: [String: [CloudEntry]] = [:]
                if slice.count > 1 {
                    onProgress?("并发读取 \(slice.count) 个目录…", scannedCount + seen)
                    let fetched = try await withThrowingTaskGroup(of: (String, [CloudEntry]).self) { tg in
                        for d in slice {
                            tg.addTask { (d.fileId, try await drive.list(folderId: d.fileId)) }
                        }
                        var pairs: [(String, [CloudEntry])] = []
                        for try await pair in tg { pairs.append(pair) }
                        return pairs
                    }
                    for (fid, kids) in fetched { prefetchedMap[fid] = kids }
                }

                for d0 in slice {
                    try await ScanPauseGate.checkpoint()
                    var rememberedHint: MatchInfo? = nil
                    if rememberHistory {
                        let pathMode = drive.kind.idsArePaths
                        let rememberedGroup = await MainActor.run {
                            HistoryStore.shared.remembered(
                                accountId: drive.accountId,
                                pathIds: pathMode,
                                folderId: d0.fileId,
                                folderName: d0.fileName
                            )
                        }
                        if let hg = rememberedGroup {
                            rememberedHint = MatchInfo(
                                kind: hg.kind,
                                id: hg.tmdbId,
                                title: hg.title,
                                year: hg.year,
                                posterPath: hg.posterPath,
                                backdropPath: nil,
                                originalTitle: nil,
                                overview: "",
                                rating: nil,
                                genreIds: hg.genreIds
                            )
                            flags.append("「\(d0.fileName)」已复用历史匹配身份（TMDB \(hg.tmdbId)），仅核验缺失操作")
                        } else if organizedKeys.contains("\(drive.accountId)|\(d0.fileId)") {
                            if let rec = await MainActor.run(body: { HistoryStore.shared.records.first { $0.accountId == drive.accountId && $0.folderId == d0.fileId } }),
                               let hint = MediaParser.tmdbHint(d0.fileName),
                               let kind = hint.kind {
                                let parsedYear = MediaParser.parse(d0.fileName).year.map(String.init) ?? ""
                                rememberedHint = MatchInfo(kind: kind, id: hint.id, title: rec.matchedTitle, year: parsedYear, posterPath: nil, backdropPath: nil, originalTitle: nil, overview: "", rating: nil)
                                flags.append("「\(d0.fileName)」已复用历史匹配身份，仅核验缺失操作")
                            } else {
                                flags.append("「\(d0.fileName)」已在历史记录中整理过，自动跳过")
                                continue
                            }
                        }
                    }
                    let d = d0.parentFileId == nil
                        ? CloudEntry(fileId: d0.fileId, fileName: d0.fileName, isDir: true, size: d0.size, parentFileId: dir.fileId)
                        : d0
                    dirPathMap[d.fileId] = ScannerTreeEngine.joinDirPath(parent: dirPathMap[dir.fileId] ?? dir.fileName, name: d.fileName)
                    try await ScanPauseGate.checkpoint()
                    onProgress?("读取目录：\(d.fileName)", scannedCount + seen)
                    let kids: [CloudEntry]
                    if let cached = prefetchedMap[d.fileId] {
                        kids = cached
                    } else {
                        kids = try await drive.list(folderId: d.fileId)
                    }

                    if let seasonNum = ScannerTreeEngine.seasonOfDir(d.fileName) {
                        try await ScanPauseGate.checkpoint()
                        onProgress?("匹配季目录：\(d.fileName)", scannedCount + seen)
                        let batch = await ScannerMovieLooseAndArtwork.planDirAsShowOrMovie(
                            folder: d,
                            items: kids,
                            defaultSeason: seasonNum,
                            tmdb: provider,
                            visited: &visited,
                            actions: &actions,
                            groups: &groups,
                            flags: &flags,
                            parentFolderName: dir.fileName
                        )
                        seen += batch
                        try await didProcess(batch)
                        continue
                    }

                    let role = try await ScannerTreeEngine.classify(
                        dir: d,
                        kids: kids,
                        list: { fid in try await drive.list(folderId: fid) }
                    )
                    switch role {
                    case .title:
                        try await ScanPauseGate.checkpoint()
                        onProgress?("匹配 TMDB：\(d.fileName)", scannedCount + seen)
                        let batch = try await ScannerTvAndBdmv.planTitleFolder(
                            folder: d,
                            items: kids,
                            drive: drive,
                            tmdb: provider,
                            visited: &visited,
                            dirPathMap: &dirPathMap,
                            actions: &actions,
                            groups: &groups,
                            flags: &flags,
                            rootTaken: &taken,
                            remembered: rememberedHint,
                            strategy: defaultTvStrategy,
                            hooks: tvHooks
                        )
                        seen += batch
                        try await didProcess(batch)
                    case .container:
                        if depth < maxRecursionDepth {
                            seen += try await walkContainer(dir: d, items: kids, depth: depth + 1)
                        } else {
                            flags.append("「\(d.fileName)」目录层级太深，未继续扫描")
                        }
                    }
                }
            }
            return seen
        }

        for root in effectiveRoots {
            try await ScanPauseGate.checkpoint()
            onProgress?("扫描：\(root.name)", scannedCount)
            let groupStart = groups.count
            let items = try await drive.list(folderId: root.folderId)
            let cleanName = root.name.trimmingCharacters(in: CharacterSet(charactersIn: "/")).components(separatedBy: "/").last ?? root.name
            let rootEntry = CloudEntry(fileId: root.folderId, fileName: cleanName.isEmpty ? "根目录" : cleanName, isDir: true, parentFileId: root.parentId)
            if root.name.hasPrefix("/") {
                let trimmed = root.name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                dirPathMap[root.folderId] = trimmed.isEmpty ? "/" : "/\(trimmed)"
            } else if root.name == "根目录" {
                dirPathMap[root.folderId] = "/"
            } else {
                dirPathMap[root.folderId] = "/\(root.name.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
            }

            let role: ScannerRole
            if fullDrive || root.folderId == drive.rootId {
                role = .container
            } else {
                role = try await ScannerTreeEngine.classify(
                    dir: rootEntry,
                    kids: items,
                    list: { fid in try await drive.list(folderId: fid) }
                )
            }

            if role == .container {
                scannedCount += try await walkContainer(dir: rootEntry, items: items, depth: 0)
            } else {
                var rootTaken = Set<String>()
                let batch = try await ScannerTvAndBdmv.planTitleFolder(
                    folder: rootEntry,
                    items: items,
                    drive: drive,
                    tmdb: provider,
                    visited: &visited,
                    dirPathMap: &dirPathMap,
                    actions: &actions,
                    groups: &groups,
                    flags: &flags,
                    rootTaken: &rootTaken,
                    strategy: defaultTvStrategy,
                    hooks: tvHooks
                )
                scannedCount += batch
                try await didProcess(batch)
            }

            for i in groupStart..<groups.count {
                groups[i].sourceRootId = root.folderId
            }
        }

        try await ScanPauseGate.checkpoint()
        // 回填 folderPath 到每个 PlanGroup 与 PlanAction
        let rootNameById = Dictionary(effectiveRoots.map { ($0.folderId, dirPathMap[$0.folderId] ?? $0.name) }, uniquingKeysWith: { _, last in last })
        for i in groups.indices where (groups[i].folderPath ?? "").isEmpty {
            let g = groups[i]
            let resolved = g.folderId.flatMap { dirPathMap[$0] }
                ?? g.sourceRootId.map { ScannerTreeEngine.joinDirPath(parent: rootNameById[$0], name: g.folderName) }
                ?? (g.folderName.isEmpty ? nil : "/\(g.folderName)")
            groups[i].folderPath = resolved
        }
        let groupPathById = Dictionary(groups.map { ($0.id, $0.folderPath) }, uniquingKeysWith: { _, last in last })
        for i in actions.indices where (actions[i].folderPath ?? "").isEmpty {
            actions[i].folderPath = actions[i].parentId.flatMap { dirPathMap[$0] } ?? groupPathById[actions[i].groupId] ?? nil
        }

        if groups.isEmpty {
            flags.append("所选目录未发现可识别的视频文件")
        }

        var plan = ScrapePlan(
            id: String(UUID().uuidString.prefix(8).lowercased()),
            accountId: drive.accountId,
            provider: drive.kind.rawValue,
            createdAt: Date(),
            roots: effectiveRoots,
            groups: groups,
            actions: actions,
            flags: flags,
            taskPolicy: taskPolicy
        )

        plan.policySnapshot = captured
        let appendTag = (taskPolicy?.movieNaming ?? global.movieNaming).folderTmdbEnabled
        plan = SeriesMerger.separateSeasonPlans(in: plan)
        plan = try await complementingEpisodes(plan, provider: provider, drive: drive)
        plan = await numberingFolders(plan, provider: provider, global: global)
        if let snapshot = drive as? ScanSnapshotDrive { plan.scanListings = await snapshot.captured().listings }
        plan = SeriesMerger.mergeIfEnabled(plan, enabled: mergeEnabled, appendTag: appendTag, mergeMovies: mergeMovies, mergeTv: mergeTv).protectingSurplusFolders()
        plan.scanListings = nil
        if planAdaptiveArchive {
            plan = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: global.applying(taskPolicy), drive: drive)
        }
        plan = await DuplicateRetentionPlanner.apply(plan: plan, policies: global, drive: drive)
        plan = ManualConfirmation.applyGate(to: plan, standardSpec: false)
        plan.actions = PlanSelection.selectingReferencedCategories(in: plan.actions)
        plan = applyingScanSwitches(to: plan, global: global)
        plan = EpisodeAssets.applyingPolicies(to: plan, global: global)

        let conflicts = ConflictDetector.detect(in: plan.actions)
        for c in conflicts {
            plan.flags.append("⚠️ 命名冲突：目标文件「\(c.targetName)」存在 \(c.actionIds.count) 处重复，请在「识别结果」检查勾选")
        }

        // 原子持久化至独立 PlanStore
        try await ScanPauseGate.checkpoint()
        if persistResult { _ = try? PlanStore.shared.save(plan) }
        return plan
        }
        }
        }
    }

    /// 在各目录已识别、尚未合并移动目标时，统一核对同一批扫描的各季。只跳过整集，不拆分视频。
    private static func complementingEpisodes(_ plan: ScrapePlan, provider: any ScannerTmdbProvider,
                                             drive: any CloudDrive, only groupID: String? = nil) async throws -> ScrapePlan {
        guard plan.policySnapshot?.defaults.episodeFileComplement != false else { return plan }
        let shows = plan.groups.filter {
            $0.kind == "tv" && ($0.tmdbId ?? 0) > 0 && EpisodeStrategy(rawValue: $0.episodeStrategy) != nil &&
                $0.episodeGroupId == nil && $0.episodeResolution == nil && !$0.needsManualMatchReview &&
                $0.warn == nil && (groupID == nil || $0.id == groupID)
        }
        guard !shows.isEmpty else { return plan }
        let reserved = Set(plan.submittedActionIds ?? [])
        let byGroup = Dictionary(grouping: plan.actions, by: \.groupId)
        var skipped = Set<String>()
        var keeper: [String: String] = [:]
        var combined = Set<String>()
        var output = plan
        for (show, groups) in Dictionary(grouping: shows, by: \.tmdbId) {
            guard let show, Set(groups.map(\.episodeStrategy)).count == 1 else { continue }
            let local = groups.flatMap { byGroup[$0.id] ?? [] }
            guard !local.contains(where: { $0.done || reserved.contains($0.id) || $0.op == "unmatched" ||
                $0.archiveVideoId != nil || $0.duplicateEvidence != nil }) else { continue }
            let files = PreviewVersions.videoActions(local)
            let primary = SeriesMerger.orderedShows(groups, videos: files).first?.id
            let merging = (plan.taskPolicy?.mergeSeries ?? plan.policySnapshot?.defaults.mergeSeries ?? true)
                && (plan.taskPolicy?.mergeTvSeries ?? plan.policySnapshot?.defaults.mergeTvSeries ?? true)
            let preferred = Set(files.filter { merging && $0.groupId == primary }.compactMap(\.fileId))
            let moving = Set(local.filter { $0.op == "move" }.compactMap(\.fileId))
            let resident = Set(files.filter { !moving.contains($0.fileId ?? "") }.compactMap(\.fileId))
            var counts: [Int: Int]?
            // 用 TMDB 播出季集核对完整性。合季后不能把 S01、S02 当作同一季比较；
            // 拆季保留总集号时也要用该季内的集号。写入计划的仍是用户选择的目标编号。
            for (number, season) in Dictionary(grouping: files, by: { $0.metadataSeason ?? $0.season }) {
                guard let number, number > 0, season.count > 1, season.allSatisfy({ file in
                    guard let id = file.fileId, file.episode != nil, EpisodeConflictReview.suffix(id).isEmpty else { return false }
                    if groups.first?.episodeStrategy == EpisodeStrategy.original.rawValue {
                        return file.metadataSeason == nil && file.metadataEpisode == nil
                    }
                    guard file.metadataSeason != nil, file.metadataEpisode != nil else { return false }
                    // 连集在改号后可能跨季，无法按整文件确认覆盖时保留全部。
                    return (EpisodeRangeParser.parse(file.oldName)?.episodes.count ?? 0) <= 1
                }) else { continue }
                // 无重叠的散集原本就不需要去掉操作，避免为每个普通季额外请求 TMDB。
                guard Set(season.compactMap({ $0.metadataEpisode ?? $0.episode })).count < season.count ||
                        season.contains(where: { EpisodeRangeParser.parse($0.oldName) != nil }) else { continue }
                let sets = Dictionary(grouping: season, by: \.groupId).values.map { PreviewVersions.inventoryNames($0) }
                guard Set(sets).count == sets.count else { continue }
                try await ScanPauseGate.checkpoint()
                if counts == nil { counts = await provider.seasonCounts(showId: show) }
                guard let count = counts?[number], count > 0,
                      let match = PreviewVersions.complementPlan(season, folder: "", expected: 1...count,
                        useMetadata: true, preferred: preferred, resident: resident) else { continue }
                let extras = match.extras
                guard let owner = season.first(where: { match.selected.contains($0.fileId ?? "") })?.groupId else { continue }
                combined.formUnion(match.selected)
                for id in extras { keeper[id] = owner }
                skipped.formUnion(extras)
            }
        }
        guard !combined.isEmpty else { return plan }
        var removed = Set<String>()
        var empty = Set<String>()
        var surplus: [String: [SurplusFile]] = [:]
        var listings: [String: [CloudEntry]] = [:]
        for group in shows {
            let local = byGroup[group.id] ?? []
            let videos = PreviewVersions.videoActions(local)
            let extras = videos.filter { skipped.contains($0.fileId ?? "") }
            guard !extras.isEmpty else { continue }
            let links = PreviewWorkspaceScope.VersionOption.linked(videos, in: local)
            if extras.count == videos.count { empty.insert(group.id) }
            for action in local where empty.contains(group.id) || links[action.id].map(skipped.contains) == true ||
                action.op == "delete" || action.kind == "cleanup" { removed.insert(action.id) }
            // 缺失原件证据时禁用整项移动，不能绕过核验。
            for file in extras {
                guard let id = file.fileId else { continue }
                var saved: CloudEntry?
                if let parent = file.parentId {
                    if listings[parent] == nil { listings[parent] = try await drive.list(folderId: parent) }
                    let matches = listings[parent]?.filter { $0.fileId == id && $0.fileName == file.oldName } ?? []
                    if matches.count == 1, let entry = matches.first, !entry.isDir, entry.size > 0,
                       ScanPlanUpdater.sameSource(entry, entry, paths: drive.kind.idsArePaths) { saved = entry }
                }
                let owner = empty.contains(group.id) ? keeper[id] ?? group.id : group.id
                surplus[owner, default: []].append(SurplusFile(fileId: id, name: file.oldName,
                    parent: file.parentId, path: file.folderPath, season: file.season, evidence: saved))
            }
        }
        output.actions.removeAll { removed.contains($0.id) }
        for i in output.actions.indices where output.actions[i].kind == "file" && combined.contains(output.actions[i].fileId ?? "") {
            output.actions[i].complemented = true
        }
        for group in shows {
            guard let files = surplus[group.id] else { continue }
            output.actions.append(.surplusSummary(groupId: group.id, tmdbId: group.tmdbId, files: files, retain: true))
        }
        output.groups.removeAll { empty.contains($0.id) }
        let actions = Dictionary(grouping: output.actions, by: \.groupId)
        for i in output.groups.indices {
            output.groups[i].actionIds = (actions[output.groups[i].id] ?? []).map(\.id)
        }
        return output.protectingSurplusFolders()
    }

    private static func applyingScanSwitches(to plan: ScrapePlan, global: DefaultPolicies,
                                             actionIds: Set<String>? = nil) -> ScrapePlan {
        var disableIds: [String] = []
        // 同一批次共用电影、剧集的默认策略，只有设置过作品策略的组需要单独解析。
        let movie = PolicyResolver.resolve(isTv: false, global: global, task: plan.taskPolicy)
        let series = PolicyResolver.resolve(isTv: true, global: global, task: plan.taskPolicy)
        var policies: [String: EffectivePolicy] = [:]
        for group in plan.groups where policies[group.id] == nil {
            let isTV = group.kind == "tv"
            policies[group.id] = group.policyOverride.map {
                PolicyResolver.resolve(isTv: isTV, global: global, task: plan.taskPolicy, film: $0)
            } ?? (isTV ? series : movie)
        }
        var current: String?
        var eff = movie
        for a in plan.actions where (actionIds?.contains(a.id) ?? true) {
            if current != a.groupId {
                current = a.groupId
                eff = policies[a.groupId] ?? movie
            }
            if a.op == "rename" && a.kind == "file" && (!eff.organizeEnabled || !eff.renameFiles) {
                disableIds.append(a.id)
            } else if a.op == "rename" && a.kind == "folder" && (!eff.organizeEnabled || !eff.renameFolders) {
                disableIds.append(a.id)
            } else if (!eff.organizeEnabled || !eff.seasonFolders) && (a.season != nil || a.isSurplusEpisode) && a.archiveVideoId == nil && a.kind != AdaptiveDirectoryPlanner.kindAdaptiveMove && ((a.op == "mkdir" && a.kind == "folder") || (a.op == "rename" && a.kind == "folder") || (a.op == "move" && a.kind != "folder")) {
                disableIds.append(a.id)
            } else if actionIds == nil && a.op == "artwork" && !eff.allowsArtwork(a) {
                disableIds.append(a.id)
            }
        }
        guard !disableIds.isEmpty else { return plan }
        var updated = PlanSelection.setEnabled(plan: plan, ids: disableIds, enabled: false)
        if let actionIds {
            for i in updated.actions.indices where !actionIds.contains(updated.actions[i].id) {
                updated.actions[i] = plan.actions[i]
            }
        }
        return updated
    }

    private static func applyingReplanSwitches(to updated: ScrapePlan, original: ScrapePlan, global: DefaultPolicies) -> ScrapePlan {
        let previousIds = Set(original.actions.map(\.id))
        let fresh = updated.actions.filter { !previousIds.contains($0.id) }
        let filtered = applyingScanSwitches(to: updated, global: global, actionIds: Set(fresh.map(\.id)))
        var resolved = PolicyResolver.applyOverrides(to: filtered, global: global, groupIds: Set(fresh.map(\.groupId)), replanOrganization: false)
        let disabledDirs = Set(filtered.actions.filter { $0.op == "mkdir" && !$0.enabled && !$0.done }.map(\.id))
        for i in resolved.actions.indices where !previousIds.contains(resolved.actions[i].id)
            && (resolved.actions[i].sourceDirectoryRef ?? resolved.actions[i].destRef).map({ disabledDirs.contains($0) }) == true {
            resolved.actions[i].enabled = false
            resolved.actions[i].selected = false
        }
        // 手动重匹配和继承历史策略都可能重新生成同名目标。只复核本次冲突的作品。
        let conflicts = Set(fresh.filter { $0.op == "unmatched" && $0.blocked != nil }.map(\.groupId))
        return conflicts.isEmpty ? resolved : ManualConfirmation.applyGate(to: resolved, groupIds: conflicts)
    }

    static func restoringKeeper(_ keeper: String, in edited: ScrapePlan, original: ScrapePlan,
                                drive: any CloudDrive) async throws -> ScrapePlan {
        guard let group = edited.groups.first(where: { $0.id == keeper }),
              case .skipped("归档目录已有同名作品") = group.archiveScanStatus,
              let policies = edited.policySnapshot?.defaults.applying(edited.taskPolicy) else { return edited }
        guard edited.accountId == drive.accountId, edited.provider == drive.kind.rawValue,
              edited.scanBinding == nil || edited.scanBinding == drive.approvalBinding else {
            throw DriveError.invalidInput("账号已变化，请重新扫描")
        }
        return await restoringArchive(in: edited, original: original, replacedGroup: group,
                                      policies: policies, drive: drive)
    }

    private static func restoringArchive(
        in updated: ScrapePlan, original: ScrapePlan, replacedGroup: PlanGroup? = nil,
        refreshing: Set<String> = [], policies: DefaultPolicies, drive: any CloudDrive
    ) async -> ScrapePlan {
        guard updated.hasConfiguredArchiveTarget else { return updated }
        let oldIds = Set(original.actions.map(\.id))
        let originalGroups = Set(original.groups.map(\.id))
        let freshGroups = Set(updated.actions.filter { !oldIds.contains($0.id) }.map(\.groupId))
        let reserved = Set(original.submittedActionIds ?? [])
        let previousMoves = original.actions.filter {
            $0.groupId == replacedGroup?.id && $0.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove
        }
        let deselectedFolders = Set(previousMoves.filter { !$0.selected && replacedGroup?.awaitingSeasonYearConfirmation != true }.compactMap(\.fileId))
        let previousChoices = original.actions.filter {
            $0.groupId == replacedGroup?.id && PlanSelection.executable($0) && $0.kind != "cleanup" && $0.op != "delete"
        }
        let workWasDeselected = replacedGroup?.awaitingSeasonYearConfirmation != true && !previousChoices.isEmpty && previousChoices.allSatisfy { !$0.selected }

        let archiveDrive = ScanSnapshotDrive(drive)
        var result = updated
        for group in updated.groups where group.kind == "movie" || group.kind == "tv" || group.kind == "collection" {
            let sameFolder = replacedGroup?.folderId != nil && replacedGroup?.folderId == group.folderId
            // A file/season edit can leave a shared source folder with its original group.
            // Only rebuild the archive for the replaced folder or for a new work.
            guard refreshing.contains(group.id) || (sameFolder && (freshGroups.contains(group.id) || group.id == replacedGroup?.id))
                || (freshGroups.contains(group.id) && (!originalGroups.contains(group.id) || group.id == replacedGroup?.id))
            else { continue }
            guard !result.actions.contains(where: { $0.groupId == group.id && ($0.done || reserved.contains($0.id)) }) else { continue }
            let sourceParent = sameFolder ? previousMoves.first { $0.fileId == group.folderId }?.parentId : nil
            result = await AdaptiveDirectoryPlanner.apply(plan: result, policies: policies, drive: archiveDrive,
                replacingGroupId: group.id, previousSourceParent: sourceParent)
            for index in result.actions.indices where result.actions[index].groupId == group.id {
                let action = result.actions[index]
                let isMove = action.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove
                let isFolder = action.op == "mkdir" && action.note?.hasPrefix("自适应目录：") == true
                let seasonRename = action.op == "rename" && action.archiveTargetAccountId != nil
                if (workWasDeselected && (sameFolder || !refreshing.contains(group.id))) || (group.confirmRequired && (isMove || isFolder || seasonRename))
                    || (sameFolder && (isMove || seasonRename) && action.fileId.map(deselectedFolders.contains) == true) {
                    result.actions[index].selected = false
                }
            }
        }
        result.actions = PlanSelection.selectingReferencedCategories(in: result.actions, reserved: reserved)
        return result
    }

    /// 旧扫描可能把带码率的季目录和直属散集拆成多张卡。最后一张纠正后，
    /// 只在整棵作品目录与待处理片源一一对应时，交回整剧规划器。
    private static func versionShowPlan(_ plan: ScrapePlan, correcting old: PlanGroup,
                                        to info: MatchInfo, drive: ScanSnapshotDrive) async throws -> ScrapePlan? {
        guard info.kind == "tv", info.id > 0, let child = old.folderId,
              ScannerTreeEngine.versionSeason(old.folderName) != nil,
              plan.accountId == drive.accountId, plan.provider == drive.kind.rawValue,
              plan.scanBinding?.isEmpty != false || plan.scanBinding == drive.approvalBinding,
              let parent = plan.scanParents?[child] ?? old.sourceRootId, parent != drive.rootId,
              let source = old.sourceRootId,
              plan.roots.contains(where: { $0.folderId == source }),
              ScanPlanUpdater.contains(parent, root: source, parents: plan.scanParents ?? [:], paths: drive.kind.idsArePaths)
        else { return nil }
        let root = plan.roots.first { $0.folderId == parent }
        let listed = plan.scanParents?[parent].flatMap { plan.scanListings?[$0] }?
            .first { $0.isDir && $0.fileId == parent }
        guard let name = listed?.fileName ?? root?.name.split(separator: "/").last.map(String.init),
              let tag = MediaParser.tmdbHint(name), tag.kind == "tv", tag.id == info.id else { return nil }

        let contents = try await drive.list(folderId: parent)
        let seasons = contents.filter(\.isDir)
        guard seasons.contains(where: { $0.fileId == child && $0.fileName == old.folderName }),
              seasons.allSatisfy({ ScannerTreeEngine.versionSeason($0.fileName) != nil }) else { return nil }
        let folders = Set(seasons.map(\.fileId)).union([parent])
        let sources = plan.actions.filter {
            $0.kind == "file" && $0.op != "move" && $0.parentId.map(folders.contains) == true
        }
        let ids = Set(sources.map(\.groupId))
        let members = plan.groups.filter { ids.contains($0.id) }
        let submitted = Set(plan.submittedActionIds ?? [])
        let actions = plan.actions.filter { ids.contains($0.groupId) }
        guard plan.submittedSourceIds.isDisjoint(with: sources.compactMap(\.fileId)),
              ids.contains(old.id), ids.count > 1, members.count == ids.count,
              members.allSatisfy({ group in
                  group.sourceRootId == old.sourceRootId && group.policyOverride == old.policyOverride
                      && group.episodeGroupId == nil && group.episodeStrategy == "original"
                      && (group.id == old.id || (group.kind == "tv" && group.tmdbId == info.id && !group.needsManualMatchReview))
              }), !actions.contains(where: {
                  $0.done || submitted.contains($0.id) || $0.archiveVideoId != nil || $0.kind == LibraryDestination.kind
                      || $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate || $0.blocked != nil
                      || ($0.kind == "file" && $0.parentId.map(folders.contains) != true)
                      || (PlanSelection.executable($0) && !$0.selected && $0.op != "delete" && $0.kind != "cleanup")
              }) else { return nil }

        var videos = contents.filter(ScannerTreeEngine.isVideo)
        for season in seasons {
            let files = try await drive.list(folderId: season.fileId)
            guard !files.contains(where: \.isDir) else { return nil }
            videos += files.filter(ScannerTreeEngine.isVideo)
        }
        let byID = Dictionary(grouping: sources, by: \.fileId)
        guard sources.count == videos.count, Set(videos.map(\.fileId)).count == videos.count,
              videos.allSatisfy({ video in
                  guard let rows = byID[video.fileId], rows.count == 1, let row = rows.first else { return false }
                  return row.oldName == video.fileName && (video.parentFileId == nil || row.parentId == video.parentFileId)
              }) else { return nil }

        var result = plan
        var work = old
        work.folderId = parent
        work.folderName = name
        work.folderPath = root?.name ?? old.folderPath.map { ($0 as NSString).deletingLastPathComponent }
        work.archiveScanStatus = nil
        result.groups.removeAll { ids.contains($0.id) }
        result.groups.append(work)
        result.actions.removeAll { ids.contains($0.groupId) && $0.groupId != old.id }
        return result
    }

    /// 纠正同剧的另一个作品目录时，先合并季目录，再为最终主目录安排一次归档。
    /// 重扫要等各目录的匹配和选择全部回放完毕再合并，避免中途丢失待处理的分组。
    /// 等全部目录识别完才决定是否为单季或单部。相同作品的多个版本只计一次。
    static func numberingFolders(_ plan: ScrapePlan, provider: any ScannerTmdbProvider,
                                 global: DefaultPolicies, matching match: MatchInfo? = nil, refreshing: Set<String> = []) async -> ScrapePlan {
        let groups = Dictionary(plan.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seasons: [Int: Set<Int>] = [:]
        var movies: [Int: Set<Int>] = [:]
        for group in plan.groups {
            guard let id = group.tmdbId, id > 0 else { continue }
            if group.kind == "movie", let collection = group.collectionId, collection > 0 {
                movies[collection, default: []].insert(id)
            } else if let season = group.standaloneSeason {
                seasons[id, default: []].insert(season)
            }
        }
        for row in PreviewVersions.videoActions(plan.actions) {
            guard let group = groups[row.groupId], group.kind == "tv", let id = group.tmdbId,
                  let season = row.metadataSeason ?? row.season else { continue }
            seasons[id, default: []].insert(season)
        }

        let reserved = Set(plan.submittedActionIds ?? [])
        let rows = Dictionary(grouping: plan.actions.indices, by: { plan.actions[$0].groupId })
        var positions: [Int: Int] = [:]
        var out = plan
        for i in plan.groups.indices {
            let group = plan.groups[i]
            guard let id = group.tmdbId, id > 0, match == nil || refreshing.contains(group.id) || (match?.kind == group.kind && match?.id == id),
                  let local = rows[group.id], !local.contains(where: {
                      let a = plan.actions[$0]
                      return a.done || reserved.contains(a.id) || a.protectsSourceTree
                  }) else { continue }
            let isTV = group.kind == "tv"
            let prefs = PolicyResolver.resolve(isTv: isTV, global: global, task: plan.taskPolicy, film: group.policyOverride).naming
            let title = prefs.titles(for: group).folder
            var number: Int?
            if isTV, let set = seasons[id], set.count == 1, let season = set.first, season > 1 {
                number = season
            } else if group.kind == "movie", let collection = group.collectionId, movies[collection]?.count == 1,
                      SequelDisambiguator.extractSequelNumber(title) == nil {
                if positions[collection] == nil {
                    positions[collection] = await provider.collectionPosition(movieId: id, collectionId: collection) ?? 0
                }
                if let position = positions[collection], position > 1 { number = position }
            }
            guard number != group.folderInstallment else { continue }
            out.groups[i].folderInstallment = number
            guard group.standaloneSeason == nil else { continue }
            let target = StandardNaming.folderName(title: title, year: group.year, tmdbId: id, prefs: prefs, installment: number)
            if let folder = group.folderId {
                guard let index = local.first(where: {
                    let a = plan.actions[$0]
                    return a.fileId == folder && a.kind == "folder" && a.season == nil && ["rename", "skip"].contains(a.op)
                }) else { continue }
                let a = plan.actions[index]
                guard a.blocked == nil, a.newName != target else { continue }
                let same = target == a.oldName
                out.actions[index] = PlanAction(id: a.id, op: same ? "skip" : "rename", groupId: a.groupId,
                    fileId: folder, parentId: a.parentId, oldName: a.oldName, newName: target, destParentId: nil, destRef: nil,
                    kind: "folder", mediaKind: group.kind, tmdbId: id, season: nil, episode: nil, artworkUrl: nil,
                    selected: a.selected, enabled: a.enabled, done: false, error: nil,
                    note: same ? "文件夹已是目标名" : nil, folderPath: a.folderPath)
                out.groups[i].folderNewName = same ? nil : target
                for j in local where plan.actions[j].fileId == folder && plan.actions[j].isVersionArchiveFolderMove {
                    out.actions[j].newName = target
                }
            } else if group.kind == "movie" {
                // 散落电影只调整本次新建的目录，已有目录按真实 ID 复用。
                for j in local {
                    let a = plan.actions[j]
                    if a.kind == "folder", a.op == "mkdir", a.mediaKind == "movie", a.tmdbId == id {
                        out.actions[j].newName = target
                    }
                    if a.destRef != nil, a.destLabel == group.folderName { out.actions[j].destLabel = target }
                }
                if local.contains(where: { plan.actions[$0].destRef != nil }) { out.groups[i].folderName = target }
            }
        }
        return out
    }

    /// 旧草稿没有保存已核实的季表。只为同剧、单季、仅年份存疑的兄弟目录补证，
    /// 未取得该季日期时仍交给原有归并校验，不放宽冲突检测。
    private static func restoringSeasonEvidence(in plan: ScrapePlan, show: MatchInfo,
                                                provider: any ScannerTmdbProvider) async -> ScrapePlan {
        let siblings = plan.groups.indices.filter {
            let group = plan.groups[$0]
            return group.kind == "tv" && group.tmdbId == show.id && group.folderId != nil && group.standaloneSeason == nil
        }
        guard siblings.count > 1 else { return plan }
        var result = plan
        var seasons: [ManualSeason]?
        for i in siblings {
            let group = plan.groups[i]
            guard group.matchedSeason == nil, group.confidence != "手动", !group.needsManualMatchReview,
                  group.warn == nil, group.confidence != "低" else { continue }
            let reasons = ManualConfirmation.evaluateGroup(group, actions: [])
            guard reasons.count == 1, reasons[0].hasPrefix("原名称年份（") else { continue }
            let files = PreviewVersions.videoActions(plan.actions.filter { $0.groupId == group.id && $0.kind == "file" })
            let numbers = Set(files.compactMap { $0.metadataSeason ?? $0.season })
            guard numbers.count == 1, let number = numbers.first, number > 0 else { continue }
            if seasons == nil { seasons = await provider.seasons(showId: show.id) }
            guard let season = seasons?.first(where: { $0.number == number }), season.year != nil else { continue }
            result.groups[i].matchedSeason = season
        }
        return result
    }

    private static func finishReplan(_ updated: ScrapePlan, original: ScrapePlan, replaced: PlanGroup?,
                                     info: MatchInfo, global: DefaultPolicies, drive: any CloudDrive,
                                     provider: any ScannerTmdbProvider, planAdaptiveArchive: Bool) async -> ScrapePlan {
        let policy = global.applying(original.taskPolicy)
        let show = info.kind == "tv" && replaced?.folderId != nil ? info.id : nil
        var result = SeriesMerger.separateSeasonPlans(in: updated)
        let currentIDs = Set(updated.actions.map(\.id))
        let changed = Set(original.actions.filter {
            ($0.kind == "file" || $0.op == "unmatched") && !currentIDs.contains($0.id)
        }.map(\.groupId))
        var collections = Set(original.groups.filter { changed.contains($0.id) }.compactMap(\.collectionId))
        if info.kind == "movie", let cid = info.collectionId { collections.insert(cid) }
        let previous = Set(original.actions.map(\.id))
        let fresh = Set(updated.actions.filter { $0.kind == "file" && !previous.contains($0.id) }.map(\.groupId))
        collections.formUnion(updated.groups.filter { fresh.contains($0.id) }.compactMap(\.collectionId))
        // 单文件纠正可能原地替换整部电影，分组 ID 未变也必须重新生成归档。
        var refresh = info.kind == "movie" ? changed.intersection(fresh) : Set<String>()
        if !collections.isEmpty && policy.mergeSeries && policy.mergeMovieSeries {
            let owners = Set((original.groups + updated.groups).filter {
                $0.collectionId.map(collections.contains) == true
            }.map(\.id))
            let submitted = Set(original.submittedActionIds ?? [])
            let protected = Set(original.actions.filter {
                $0.done || submitted.contains($0.id) || $0.kind == LibraryDestination.kind ||
                ($0.op == "move" && !$0.selected && !changed.contains($0.groupId))
            }.map(\.groupId))
            refresh.formUnion(owners)
            refresh.subtract(protected)
            result.actions.removeAll { a in
                guard refresh.contains(a.groupId), !a.done, !submitted.contains(a.id) else { return false }
                return a.isMovieCollectionMemberMove || (a.op == "mkdir" && a.mediaKind == "collection") ||
                    (a.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove && a.archiveTargetAccountId == original.accountId && !a.isVersionArchive)
            }
            for i in result.groups.indices where refresh.contains(result.groups[i].id) {
                let id = result.groups[i].id
                result.groups[i].actionIds = result.actions.filter { $0.groupId == id }.map(\.id)
            }
        }
        result = await numberingFolders(result, provider: provider, global: global, matching: info, refreshing: refresh)
        if planAdaptiveArchive || info.kind != "tv" {
            if show != nil, policy.mergeSeries, policy.mergeTvSeries {
                result = await restoringSeasonEvidence(in: result, show: info, provider: provider)
            }
            result = SeriesMerger.mergeIfEnabled(result, enabled: policy.mergeSeries,
                appendTag: policy.movieNaming.folderTmdbEnabled, mergeMovies: policy.mergeMovieSeries,
                mergeTv: policy.mergeTvSeries, correctingShow: show).protectingSurplusFolders()
        }
        if planAdaptiveArchive {
            result = await restoringArchive(in: result, original: original, replacedGroup: replaced, refreshing: refresh,
                                            policies: global, drive: drive)
            if let show { result.includeVacatedTVFolders(rootID: drive.rootId, onlyShow: show) }
        }
        let used = Set(result.actions.compactMap(\.destRef))
        let reserved = Set(original.submittedActionIds ?? [])
        result.actions.removeAll { $0.kind == AdaptiveDirectoryPlanner.kindCategoryMkdir && !$0.done &&
            !reserved.contains($0.id) && !used.contains($0.id) }
        return applyingReplanSwitches(to: result, original: original, global: global).applyingRenameOnly()
    }

    // MARK: - 手动重规划快捷入口（1:1 委托 ScannerReplan + ScannerMovieLooseAndArtwork）

    public static func replanGroup(
        plan: ScrapePlan,
        groupId: String,
        info: MatchInfo,
        drive: any CloudDrive,
        strategy: EpisodeStrategy? = nil,
        episodeGroupId: String? = nil,
        episodeGroupName: String? = nil,
        policyOverride: PolicyOverride? = nil,
        tmdbProvider: (any ScannerTmdbProvider)? = nil,
        planAdaptiveArchive: Bool = true
    ) async throws -> ScrapePlan {
        let plan = plan.withPolicySnapshot(.capture(accountId: plan.accountId)).consolidatingLegacyTaskPolicy()
            .restoringRenameOnlySelections()
        let global = plan.policySnapshot?.defaults ?? AppSettings.shared.policies
        let oldGroup = plan.groups.first(where: { $0.id == groupId })
        let filmOv = policyOverride ?? oldGroup?.policyOverride
        let effMovie = PolicyResolver.resolve(isTv: false, global: global, task: plan.taskPolicy, film: filmOv).naming
        let effTv = PolicyResolver.resolve(isTv: true, global: global, task: plan.taskPolicy, film: filmOv).naming
        let provider = tmdbProvider ?? RealScannerTmdbProvider()
        let effective = PolicyResolver.resolve(isTv: info.kind == "tv", global: global, task: plan.taskPolicy, film: filmOv)
        var input = plan
        var replanDrive: any CloudDrive = drive
        if planAdaptiveArchive, effective.mergeSeries, effective.mergeTvSeries, strategy == nil,
           episodeGroupId == nil, policyOverride == nil, filmOv?.renameOnly != true, let oldGroup {
            let snapshot = ScanSnapshotDrive(drive)
            if let combined = try await versionShowPlan(plan, correcting: oldGroup, to: info, drive: snapshot) {
                input = combined
                replanDrive = snapshot
            }
        }
        let hooks = ScannerMovieLooseAndArtwork.makeReplanHooks(drive: replanDrive, tmdb: provider, fullScrape: effective.fullScrape)
        return try await StandardNaming.withPlanNaming(movie: effMovie, tv: effTv,
            fullFileSeparator: plan.policySnapshot?.fullFileSeparator == true) {
            let replanned = try await ScannerReplan.replanGroup(
                plan: input, groupId: groupId, info: await provider.preparedForNaming(info), cloud: replanDrive,
                strategy: strategy, episodeGroupId: episodeGroupId, episodeGroupName: episodeGroupName,
                policyOverride: policyOverride, hooks: hooks
            )
            let updated = try await complementingEpisodes(replanned, provider: provider, drive: replanDrive, only: groupId)
            return await finishReplan(updated, original: plan, replaced: oldGroup, info: info,
                                      global: global, drive: drive, provider: provider, planAdaptiveArchive: planAdaptiveArchive)
        }
    }

    public static func replanFiles(
        plan: ScrapePlan,
        actionIds: [String],
        info: MatchInfo,
        drive: any CloudDrive,
        tmdbProvider: (any ScannerTmdbProvider)? = nil
    ) async throws -> ScrapePlan {
        let plan = plan.withPolicySnapshot(.capture(accountId: plan.accountId)).consolidatingLegacyTaskPolicy()
            .restoringRenameOnlySelections()
        let global = plan.policySnapshot?.defaults ?? AppSettings.shared.policies
        let effMovie = PolicyResolver.resolve(isTv: false, global: global, task: plan.taskPolicy).naming
        let effTv = PolicyResolver.resolve(isTv: true, global: global, task: plan.taskPolicy).naming
        let provider = tmdbProvider ?? RealScannerTmdbProvider()
        let hooks = ScannerMovieLooseAndArtwork.makeReplanHooks(drive: drive, tmdb: provider, fullScrape: global.fullScrape)
        return try await StandardNaming.withPlanNaming(movie: effMovie, tv: effTv,
            fullFileSeparator: plan.policySnapshot?.fullFileSeparator == true) {
            let updated = try await ScannerReplan.replanFiles(
                plan: plan, actionIds: actionIds, info: info, cloud: drive, hooks: hooks
            )
            return await finishReplan(updated, original: plan, replaced: nil, info: info,
                                      global: global, drive: drive, provider: provider, planAdaptiveArchive: true)
        }
    }

    /// 整目录纠正剧集或季号时一次替换旧计划，避免逐文件移出后留下电影目录和素材。单集、混放和多季仍逐文件处理。
    private static func verifiedSeasonFolder(plan: ScrapePlan, targets: [GroupMatchOverride],
                                             info: MatchInfo, drive: ScanSnapshotDrive) async throws -> (group: PlanGroup, season: Int)? {
        guard info.kind == "tv", info.id > 0, let season = targets.first?.season, (1...99).contains(season),
              targets.allSatisfy({ $0.season == season && ($0.year.isEmpty || $0.year == info.year) }),
              plan.accountId == drive.accountId, plan.provider == drive.kind.rawValue,
              plan.scanBinding?.isEmpty != false || plan.scanBinding == drive.approvalBinding else { return nil }
        let ids = targets.flatMap(\.actionIds)
        let requested = Set(ids)
        guard ids.count > 1, requested.count == ids.count,
              let first = plan.actions.first(where: { requested.contains($0.id) }),
              let group = plan.groups.first(where: { $0.id == first.groupId }),
              ["tv", "unmatched", "movie", "collection"].contains(group.kind), !group.id.hasPrefix("unmatched-dir-"),
              let folder = group.folderId, folder != drive.rootId, !folder.isEmpty,
              ScannerTreeEngine.seasonOfDir(group.folderName) == nil, !ScannerTreeEngine.isGenericDir(group.folderName),
              !ScannerTreeEngine.isCategoryDir(group.folderName), group.episodeGroupId == nil, group.episodeStrategy == "original",
              group.episodeResolution == nil, group.mergedTVRoots == nil, group.versionExcludedVideos?.isEmpty != false else { return nil }
        let obsolete = ScannerReplan.obsoleteMovieGroup(in: plan, for: group)
        guard !plan.groups.contains(where: { $0.id != group.id && $0.id != obsolete && $0.folderId == folder }) else { return nil }
        let files = plan.manualMatchActions(groupId: group.id)
        guard Set(files.map(\.id)) == requested,
              !plan.actions.contains(where: { $0.groupId == group.id && ($0.isSurplusEpisode ||
                  $0.kind == DuplicateRetentionPlanner.kindRetentionDuplicate || $0.archiveVideoId != nil) }) else { return nil }
        var names: [String: String] = [:]
        // 重扫会按单集回放旧编号。只有集号不变时才能把它们视作一次整季修改。
        var episodes: [String: Int] = [:]
        for target in targets where target.episode != nil {
            guard target.actionIds.count == 1, let id = target.actionIds.first else { return nil }
            episodes[id] = target.episode
        }
        let numbered = ScannerTvAndBdmv.numberedSeason(files.map(\.oldName))
        var sourceSeason: Int?
        for file in files {
            guard file.parentId == folder, let id = file.fileId, !id.isEmpty, names[id] == nil else { return nil }
            let episode: Int
            if let number = numbered[file.oldName] {
                episode = number
            } else {
                let stem = MediaParser.splitNameExt(file.oldName).0
                let parsed = MediaParser.parse(stem)
                guard let source = parsed.season, sourceSeason == nil || sourceSeason == source,
                      let number = parsed.episode, number > 0, !VarietyTag.needsEpisodeReview(stem),
                      ScannerTvAndBdmv.hasExplicitRegularEpisode(stem, season: source, episode: number) else { return nil }
                sourceSeason = source
                episode = number
            }
            guard episodes[file.id] == nil || episodes[file.id] == episode else { return nil }
            names[id] = file.oldName
        }
        // 使用同一份实时列表核对和规划，禁止把未选视频或子目录随整剧移走。
        let entries = try await drive.list(folderId: folder)
        let videos = entries.filter(ScannerTreeEngine.isVideo)
        guard !entries.contains(where: \.isDir), videos.count == names.count,
              Set(videos.map(\.fileId)).count == names.count, videos.allSatisfy({
                  names[$0.fileId] == $0.fileName && ($0.parentFileId == nil || $0.parentFileId == folder)
              }) else {
            // 不能在整季核验失败后退回逐文件匹配，让用户误以为已替换整部作品。
            if !numbered.isEmpty { throw ScannerReplanError.sourceVideoChanged }
            return nil
        }
        return (group, season)
    }

    public static func replanTargetGroups(
        plan: ScrapePlan,
        targets: [GroupMatchOverride],
        info: MatchInfo,
        drive: any CloudDrive,
        tmdbProvider: (any ScannerTmdbProvider)? = nil,
        planAdaptiveArchive: Bool = true
    ) async throws -> ScrapePlan {
        let plan = plan.withPolicySnapshot(.capture(accountId: plan.accountId)).consolidatingLegacyTaskPolicy()
            .restoringRenameOnlySelections()
        let global = plan.policySnapshot?.defaults ?? AppSettings.shared.policies
        let provider = tmdbProvider ?? RealScannerTmdbProvider()
        let snapshot = drive as? ScanSnapshotDrive ?? ScanSnapshotDrive(drive)
        let folder = try await verifiedSeasonFolder(plan: plan, targets: targets, info: info, drive: snapshot)
        let effMovie = PolicyResolver.resolve(isTv: false, global: global, task: plan.taskPolicy).naming
        let tv = PolicyResolver.resolve(isTv: true, global: global, task: plan.taskPolicy, film: folder?.group.policyOverride)
        let hooks = ScannerMovieLooseAndArtwork.makeReplanHooks(drive: snapshot, tmdb: provider,
            fullScrape: tv.fullScrape, manualSeason: folder?.season)
        return try await StandardNaming.withPlanNaming(movie: effMovie, tv: tv.naming,
            fullFileSeparator: plan.policySnapshot?.fullFileSeparator == true) {
            let updated: ScrapePlan
            if let folder {
                updated = try await ScannerReplan.replanGroup(plan: plan, groupId: folder.group.id,
                    info: info, cloud: snapshot, hooks: hooks)
            } else {
                updated = try await ScannerReplan.replanTargetGroups(
                    plan: plan, targets: targets, info: info, cloud: snapshot, tmdb: provider, hooks: hooks
                )
            }
            return await finishReplan(updated, original: plan, replaced: folder?.group, info: info,
                                      global: global, drive: snapshot, provider: provider, planAdaptiveArchive: planAdaptiveArchive)
        }
    }
}

// MARK: - 待执行扫描的范围更新（仅本地提交）
public struct ScanPolicyOption: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let snapshot: PlanPolicySnapshot
}
public struct ScanPolicyConflict: Error, Sendable {
    public let options: [ScanPolicyOption]
}

/// 单一读取者逐目录发布不可变列表。规划器等待所需目录，不发起第二次网盘请求。
public actor ScanSnapshotDrive: CloudDrive {
    public nonisolated let kind: ProviderKind
    public nonisolated let accountId: String
    public nonisolated let rootId: String
    public nonisolated let approvalBinding: String
    public nonisolated let isLanEndpoint: Bool
    public nonisolated let trashSupport: TrashSupport
    private let base: any CloudDrive
    private var listings: [String: [CloudEntry]] = [:]
    private var parents: [String: String] = [:]
    private var readCount = 0
    private var throttle = ScanProgressThrottle()
    public init(_ base: any CloudDrive) {
        self.base = base; kind = base.kind; accountId = base.accountId; rootId = base.rootId
        approvalBinding = base.approvalBinding; isLanEndpoint = base.isLanEndpoint; trashSupport = base.trashSupport
    }
    private var streaming = false
    private var streamFailure: Error?
    private var waiting: [String: [CheckedContinuation<Void, Error>]] = [:]

    fileprivate func beginStreaming() { streaming = true }

    private func finishStreaming(_ error: Error? = nil) {
        if streaming { streamFailure = error }
        streaming = false
        for pending in waiting.values {
            for waiter in pending {
                if let error { waiter.resume(throwing: error) }
                else { waiter.resume() }
            }
        }
        waiting.removeAll()
    }

    public func list(folderId: String) async throws -> [CloudEntry] {
        if let streamFailure { throw streamFailure }
        if streaming && listings[folderId] == nil {
            try await withCheckedThrowingContinuation { waiting[folderId, default: []].append($0) }
        }
        return try await fetch(folderId: folderId)
    }

    private func fetch(folderId: String) async throws -> [CloudEntry] {
        try await ScanPauseGate.checkpoint()
        if let cached = listings[folderId] { return cached }
        let entries = try await base.list(folderId: folderId)
        listings[folderId] = entries
        for entry in entries { parents[entry.fileId] = folderId }
        try await ScanPauseGate.checkpoint()
        return entries
    }
    public func parentIdOf(fileId: String) async throws -> String? {
        try await ScanPauseGate.checkpoint()
        if let parent = parents[fileId] { return parent }
        return try await base.parentIdOf(fileId: fileId)
    }
    public func read(roots: [PlanRoot]) async throws {
        _ = try await read(roots: roots, onStageProgress: nil)
    }
    @discardableResult
    fileprivate func read(roots: [PlanRoot], onStageProgress: ScanStageProgress.Handler?,
                          countSources: Bool = false) async throws -> (folders: Int, sources: Int) {
        do {
            let result = try await traverse(roots: roots, onStageProgress: onStageProgress, countSources: countSources)
            finishStreaming()
            return result
        } catch {
            finishStreaming(error)
            throw error
        }
    }

    private func traverse(roots: [PlanRoot], onStageProgress: ScanStageProgress.Handler?,
                          countSources: Bool) async throws -> (folders: Int, sources: Int) {
        var visited = Set<String>(), queue = roots.reversed().map { ($0.folderId, 0) }, count = 0
        var sources = 0
        for root in roots {
            if let parent = root.parentId { parents[root.folderId] = parent }
            var current = root.folderId, seen = Set<String>()
            while current != rootId && seen.insert(current).inserted {
                guard seen.count <= 128 else { throw DriveError.invalidInput("目录祖先链异常，旧计划未更新") }
                guard let parent = try await parentIdOf(fileId: current), parent != current else { break }
                parents[current] = parent; current = parent
            }
        }
        while !queue.isEmpty {
            try Task.checkCancellation()
            let (folder, depth) = queue.removeLast()
            guard visited.insert(folder).inserted else { continue }
            guard visited.count <= 2000 && depth <= 64 else { throw DriveError.invalidInput("扫描范围过大，请拆分目录；旧计划未更新") }
            let fresh = listings[folder] == nil
            let entries = try await fetch(folderId: folder)
            count += entries.count
            guard count <= 200_000 else { throw DriveError.invalidInput("扫描文件过多，请拆分目录；旧计划未更新") }
            if fresh, let onStageProgress {
                readCount += 1
                if throttle.shouldPublish() {
                    try await ScanPauseGate.publish(.init(stage: .reading, completed: readCount, total: nil), to: onStageProgress)
                }
            }
            for waiter in waiting.removeValue(forKey: folder) ?? [] { waiter.resume() }
            // 原盘由既有规划器整体保护，不读取其中的 Extras 等附属视频子树。
            let folders = entries.filter(\.isDir)
            if StandardNaming.isBdmvRoot(directChildDirNames: folders.map(\.fileName)) {
                sources += 1
                continue
            }
            if countSources, onStageProgress != nil {
                sources += entries.lazy.filter(ScannerTreeEngine.isVideo).count
            }
            // 与规划器保持相同的深度优先顺序，优先交齐当前作品的季目录。
            for child in folders.reversed() where !ScannerTreeEngine.ignoredDir(child.fileName) && !["BDMV", "CERTIFICATE"].contains(child.fileName.uppercased()) {
                queue.append((child.fileId, depth + 1))
            }
        }
        return (readCount, sources)
    }
    public func captured() -> (listings: [String: [CloudEntry]], parents: [String: String]) { (listings, parents) }
    public func overlay(_ historical: [String: [CloudEntry]], outside roots: [PlanRoot], graph: [String: String]) {
        let observedParents = parents
        for (folder, entries) in historical where !roots.contains(where: { ScanPlanUpdater.contains(folder, root: $0.folderId, parents: graph, paths: kind.idsArePaths) }) {
            // 不在本次读取范围内的子树保留旧快照，避免子目录扫描覆盖其他部分。
            if listings[folder] == nil {
                listings[folder] = entries.filter { entry in observedParents[entry.fileId].map { $0 == folder } ?? true }
            }
        }
        for (folder, entries) in listings { for entry in entries { parents[entry.fileId] = folder } }
        parents.merge(observedParents, uniquingKeysWith: { _, observed in observed })
    }
    public func rename(fileId: String, newName: String) async throws -> String { throw DriveError.unsupported("扫描快照禁止写入") }
    public func mkdir(parentId: String, name: String) async throws -> String { throw DriveError.unsupported("扫描快照禁止写入") }
    public func move(fileId: String, destParentId: String) async throws -> String { throw DriveError.unsupported("扫描快照禁止写入") }
    public func upload(parentId: String, name: String, data: Data) async throws -> UploadReceipt { throw DriveError.unsupported("扫描快照禁止写入") }
}

@MainActor private final class ScanRecognitionProgress {
    private let stage: ScanStageProgress.Handler?
    private let recognition: Scanner.RecognitionHandler?
    private let gate: ScanPauseGate?
    private var settled = 0, matched = 0, published = 0
    private var total: Int?
    private var throttle = ScanProgressThrottle()

    init(_ stage: ScanStageProgress.Handler?, _ recognition: Scanner.RecognitionHandler?, _ gate: ScanPauseGate?) {
        self.stage = stage
        self.recognition = recognition
        self.gate = gate
    }

    func setTotal(_ count: Int) {
        total = count
        stage?(.init(stage: .recognizing, completed: published, total: count > published ? count : nil))
    }

    func match(_ work: Scanner.RecognizedWork) {
        guard !Task.isCancelled else { return }
        recognition?(work)
        if work.fileId != nil { matched += 1; publish() }
    }

    func process(_ count: Int) {
        settled += count
        matched = 0
        publish()
    }

    private func publish() {
        let count = settled + matched
        guard !Task.isCancelled, gate?.isPaused != true, count > published,
              count < (total ?? Int.max), throttle.shouldPublish() else { return }
        published = count
        stage?(.init(stage: .recognizing, completed: count, total: total))
    }
}

public enum ScanPlanUpdater {
    /// A frozen provider namespace protects the old connection even if the account
    /// is edited while the operation is suspended at a network request.
    private struct Reservation {
        let namespace: String
        let writes: Bool
    }
    @MainActor private static var reservations: [String: Reservation] = [:]
    @MainActor private static var testReservations: [ObjectIdentifier: Set<String>] = [:]

    /// Scan and direct retention actions exclude ordinary execution on the same lane.
    @MainActor public static func isAccountScanning(_ accountId: String) -> Bool {
        if reservations[accountId] != nil { return true }
        guard !reservations.isEmpty else { return false }
        let namespace = ExecutionEngine.namespace(accountId)
        return reservations.values.contains { ExecutionEngine.namespacesOverlap($0.namespace, namespace) }
    }

    @MainActor static var hasExclusiveActivity: Bool { !reservations.isEmpty }

    @MainActor static func beginRetentionMaintenance(accountId: String) -> Bool {
        guard !isAccountScanning(accountId), !ExecutionEngine.shared.isExecuting(accountId: accountId),
              !TaskQueue.shared.items.contains(where: { ExecutionEngine.sameLane($0.accountId, accountId) }),
              !PlanAndTaskStore.shared.tasks.contains(where: {
                  $0.status == "paused" && ExecutionEngine.sameLane($0.accountId, accountId)
              }) else { return false }
        reservations[accountId] = Reservation(namespace: ExecutionEngine.namespace(accountId), writes: true)
        return true
    }

    @MainActor static func endExclusiveActivity(accountId: String) {
        reservations.removeValue(forKey: accountId)
        ExecutionEngine.shared.drainExecutionQueue()
    }

    public static func contains(_ id: String, root: String, parents: [String: String], paths: Bool) -> Bool {
        if id == root { return true }
        if paths {
            let prefix = root == "/" ? "/" : root.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if root == "/" { return id.hasPrefix("/") }
            return id.hasPrefix("/" + prefix + "/") || id.hasPrefix(prefix + "/")
        }
        var current = id, seen = Set<String>()
        while seen.insert(current).inserted, let parent = parents[current], parent != current {
            if parent == root { return true }; current = parent
        }
        return false
    }
    public static func overlap(_ a: [PlanRoot], _ b: [PlanRoot], parents: [String: String], paths: Bool) -> Bool {
        a.contains { left in b.contains { right in
            contains(left.folderId, root: right.folderId, parents: parents, paths: paths)
                || contains(right.folderId, root: left.folderId, parents: parents, paths: paths)
        } }
    }
    private static func files(_ listings: [String: [CloudEntry]]) -> [String: CloudEntry] {
        Dictionary(listings.values.flatMap { $0 }.filter { !$0.isDir && ScannerTreeEngine.isVideo($0) }.map { ($0.fileId, $0) }, uniquingKeysWith: { first, _ in first })
    }
    private static func fileIds(_ group: PlanGroup, plan: ScrapePlan) -> Set<String> {
        Set(plan.actions.filter { $0.groupId == group.id && $0.kind == "file" }.compactMap(\.fileId))
    }
    /// 合集开关改变时，卡片的类型和首部电影编号会变。逐文件核对电影身份，
    /// 禁止把第一部的手动匹配套用到整个合集，也不能绕过下面的原件校验。
    private static func sameMovieMembers(_ fresh: PlanGroup, in plan: ScrapePlan,
                                         previous: [(ScrapePlan, PlanGroup)], original: (String) -> String) -> Bool {
        guard let collection = fresh.collectionId, collection > 0,
              fresh.kind == "movie" || fresh.kind == "collection",
              previous.contains(where: { $0.1.kind != fresh.kind }),
              previous.allSatisfy({ old, group in
                  (group.kind == "movie" || group.kind == "collection") &&
                  group.collectionId == collection && group.confidence != "手动" && !group.needsManualMatchReview &&
                  group.policyOverride == previous.first?.1.policyOverride &&
                  old.policySnapshot?.defaults.seriesMergeMode != plan.policySnapshot?.defaults.seriesMergeMode
              }) else { return false }
        var ids: [String: Int] = [:]
        for (old, group) in previous {
            for action in PreviewVersions.videoActions(old.actions.filter { $0.groupId == group.id }) {
                guard let file = action.fileId, let id = action.tmdbId, id > 0,
                      ids[file] == nil || ids[file] == id else { return false }
                ids[file] = id
            }
        }
        let videos = PreviewVersions.videoActions(plan.actions.filter { $0.groupId == fresh.id })
        return !videos.isEmpty && videos.allSatisfy { action in
            guard let file = action.fileId, let id = action.tmdbId else { return false }
            return ids[original(file)] == id
        }
    }

    public static func sameSource(_ old: CloudEntry, _ new: CloudEntry, paths: Bool) -> Bool {
        guard old.isDir == new.isDir && old.size == new.size else { return false }
        if paths {
            let strong = old.etag.map { !$0.isEmpty && !$0.lowercased().hasPrefix("w/") && $0 == new.etag } ?? false
            let hash = old.contentHash.map { !$0.isEmpty && $0 == new.contentHash && old.hashAlgorithm == new.hashAlgorithm } ?? false
            if !strong && !hash { return false }
        }
        if let etag = old.etag, let other = new.etag, etag != other { return false }
        if let hash = old.contentHash, let other = new.contentHash, hash != other { return false }
        return true
    }
    @MainActor private static func activePlans(_ account: String, store: PlanAndTaskStore) -> [ScrapePlan] {
        let active = store.tasks.filter { $0.accountId == account && ["running", "paused"].contains($0.status) }
        let taskPlans = active.compactMap { run in run.executionSnapshot ?? store.plans.first(where: { $0.id == run.planId }) }
        let queueIds = Set(TaskQueue.shared.items.filter { $0.accountId == account }.map(\.planId))
        return taskPlans + store.plans.filter { queueIds.contains($0.id) }
    }
    @MainActor static func scanBlockReason(accountId: String) -> String? {
        ExecutionEngine.shared.isExecuting(accountId: accountId) ? "此云盘正在整理或回滚，请在任务结束后再扫描。" : nil
    }

    @MainActor private static func readAndRecognize(
        snapshot: ScanSnapshotDrive, roots: [PlanRoot], streaming: Bool,
        progress: ScanRecognitionProgress, onStageProgress: ScanStageProgress.Handler?,
        recognize: @escaping @Sendable () async throws -> ScrapePlan?
    ) async throws -> ((folders: Int, sources: Int), ScrapePlan?) {
        try await withThrowingTaskGroup(of: ScrapePlan?.self) { group in
            if streaming { group.addTask { try await recognize() } }
            let counts = try await snapshot.read(roots: roots, onStageProgress: onStageProgress, countSources: true)
            try await ScanPauseGate.checkpoint()
            guard streaming else { return (counts, nil) }
            onStageProgress?(.init(stage: .reading, completed: counts.folders, total: counts.folders))
            try await ScanPauseGate.checkpoint()
            progress.setTotal(counts.sources)
            return (counts, try await group.next() ?? nil)
        }
    }

    /// 返回前完成一次原子本地提交；任意取消、读取失败、修订冲突均不会替换旧卡片。
    @MainActor public static func scan(roots: [PlanRoot], drive: any CloudDrive, policyChoice: String? = nil,
                                      onProgress: Scanner.ProgressHandler? = nil, store injectedStore: PlanAndTaskStore? = nil,
                                      tmdbProvider: (any ScannerTmdbProvider)? = nil, preflightTmdb: Bool = true,
                                      expectedPolicy: PlanPolicySnapshot? = nil,
                                      pauseGate: ScanPauseGate? = nil,
                                      onStageProgress: ScanStageProgress.Handler? = nil,
                                      onMerge: Scanner.MergeHandler? = nil,
                                      onResults: Scanner.LiveResultHandler? = nil,
                                      onRecognition: Scanner.RecognitionHandler? = nil) async throws -> ScrapePlan {
        let store = injectedStore ?? PlanAndTaskStore.shared
        let domain = ObjectIdentifier(store)
        if injectedStore == nil {
            let namespace = ExecutionEngine.namespace(drive.accountId)
            // Different local accounts may overlap in read-only work, even if a
            // provider cannot prove they are on different server namespaces.
            // Both reservations still exclude any writes on that shared namespace.
            guard reservations[drive.accountId] == nil,
                  !reservations.values.contains(where: {
                      $0.writes && ExecutionEngine.namespacesOverlap($0.namespace, namespace)
                  }) else {
                throw DriveError.invalidInput("此网盘或同一连接正在扫描或处理保留区，请等待结束")
            }
            if let reason = scanBlockReason(accountId: drive.accountId) {
                throw DriveError.invalidInput(reason)
            }
            reservations[drive.accountId] = Reservation(namespace: namespace, writes: false)
        } else {
            guard testReservations[domain, default: []].insert(drive.accountId).inserted else {
                throw DriveError.invalidInput("此网盘账号已有扫描")
            }
        }
        defer {
            if injectedStore == nil {
                endExclusiveActivity(accountId: drive.accountId)
            } else {
                testReservations[domain]?.remove(drive.accountId)
                if testReservations[domain]?.isEmpty == true { testReservations.removeValue(forKey: domain) }
            }
        }
        return try await ScanPauseGate.$current.withValue(pauseGate) {
        try await HybridRecognitionOrchestrator.withScanBudget {
        let currentDefaults = PlanPolicySnapshot.capture(accountId: drive.accountId)
        let roots = roots.isEmpty ? [PlanRoot(folderId: drive.rootId, name: "根目录")] : roots
        let revision = try store.scanRevision(accountId: drive.accountId)
        let oldPlans = store.pendingPlans(accountId: drive.accountId)
        let snapshot = ScanSnapshotDrive(drive)
        try await ScanPauseGate.checkpoint()
        onProgress?("核对目录与文件变化…", 0)
        try await ScanPauseGate.checkpoint()
        onStageProgress?(.init(stage: .reading, completed: 0, total: nil))
        let initialPolicy = expectedPolicy ?? currentDefaults
        let streaming = !roots.isEmpty && activePlans(drive.accountId, store: store).isEmpty
        let progress = ScanRecognitionProgress(onStageProgress, onRecognition, pauseGate)
        if streaming { await snapshot.beginStreaming() }
        @Sendable func recognizeStream() async throws -> ScrapePlan? {
            guard streaming, let first = roots.first else { return nil }
            // 等待读取者建立根目录祖先链，避免重复查询父目录。
            _ = try await snapshot.list(folderId: first.folderId)
            return try await Scanner.scan(roots: roots, drive: snapshot, tmdbProvider: tmdbProvider,
                policySnapshot: initialPolicy, planAdaptiveArchive: false,
                preflightTmdb: preflightTmdb, persistResult: false, onProgress: onProgress,
                onProcessed: { progress.process($0) }, livePeers: oldPlans, onMerge: onMerge, onResults: onResults, onRecognition: { progress.match($0) })
        }
        let (initialCounts, draft) = try await readAndRecognize(
            snapshot: snapshot, roots: roots, streaming: streaming, progress: progress,
            onStageProgress: onStageProgress, recognize: recognizeStream)
        let fresh = await snapshot.captured()
        try await ScanPauseGate.checkpoint()
        var parents = fresh.parents
        let active = activePlans(drive.accountId, store: store)
        for plan in oldPlans + active {
            parents.merge(plan.scanParents ?? [:], uniquingKeysWith: { current, _ in current })
            for root in plan.roots { if let parent = root.parentId, parents[root.folderId] == nil { parents[root.folderId] = parent } }
        }
        lazy var newIds = Set(files(fresh.listings).keys)
        func overlaps(_ plan: ScrapePlan) -> Bool {
            if overlap(roots, plan.roots, parents: parents, paths: drive.kind.idsArePaths) { return true }
            return plan.actions.contains { !newIds.isDisjoint(with: $0.sourceIDs) }
        }
        guard !active.contains(where: overlaps) else { throw DriveError.invalidInput("扫描目录与正在执行、暂停或排队的任务重叠，请结束或取消该任务后重新扫描") }
        let affected = oldPlans.filter(overlaps)
        for plan in affected {
            if let binding = plan.scanBinding, !binding.isEmpty && binding != drive.approvalBinding {
                throw DriveError.invalidInput("原计划的账号绑定已变化，请取消旧计划后重新扫描")
            }
        }
        for old in affected {
            for root in roots {
                if let before = old.scanParents?[root.folderId], let after = fresh.parents[root.folderId], before != after {
                    throw DriveError.invalidInput("源目录位置已变化，请扫描新旧位置的共同父目录；旧计划未覆盖")
                }
            }
        }
        // Older plans cannot reconstruct historical global values. Preserve their original
        // actions until this explicit rescan, and use the current defaults only for that rescan.
        let choices = affected.map { plan in
            var snapshot = (plan.policySnapshot ?? currentDefaults).applying(plan.taskPolicy)
            let previous = snapshot.defaults
            let defaults = currentDefaults.defaults
            let targetWasClearedOrNeedsOwnership = previous.adaptiveDirectory
                && (!defaults.adaptiveDirectory || previous.adaptiveTargetAccountId != drive.accountId)
            let targetWasAdded = defaults.adaptiveDirectory && !previous.adaptiveDirectory
                && plan.taskPolicy?.adaptiveDirectory != false
            if targetWasClearedOrNeedsOwnership || targetWasAdded {
                let verifiedTarget = defaults.adaptiveDirectory
                    ? ArchiveTargetDirectory(folderId: defaults.adaptiveTargetDirId, displayPath: defaults.adaptiveTargetDirPath)
                    : nil
                snapshot = PlanPolicySnapshot(defaults: previous.withArchiveTarget(verifiedTarget, accountId: drive.accountId),
                                              nfoFields: snapshot.nfoFields, fullFileSeparator: snapshot.fullFileSeparator)
            }
            // 显式重扫刷新互补与归并，保留已提交任务、命名规则和显式任务覆盖。
            var scanning = snapshot.defaults
            scanning.episodeFileComplement = defaults.episodeFileComplement
            scanning.mergeSeries = plan.taskPolicy?.mergeSeries ?? defaults.mergeSeries
            scanning.mergeMovieSeries = plan.taskPolicy?.mergeMovieSeries ?? defaults.mergeMovieSeries
            scanning.mergeTvSeries = plan.taskPolicy?.mergeTvSeries ?? defaults.mergeTvSeries
            snapshot = PlanPolicySnapshot(defaults: scanning, nfoFields: snapshot.nfoFields,
                                          fullFileSeparator: snapshot.fullFileSeparator)
            return ScanPolicyOption(id: plan.id, title: "采用计划 \(plan.id) 的默认规则", snapshot: snapshot)
        }
        let currentChoice = ScanPolicyOption(id: "defaults", title: "采用当前全局默认策略",
            snapshot: currentDefaults)
        let selected: ScanPolicyOption
        if let first = choices.first, choices.dropFirst().contains(where: {
            $0.snapshot != first.snapshot
        }) {
            let options = choices + [currentChoice]
            guard let choice = options.first(where: { $0.id == policyChoice }) else {
                throw ScanPolicyConflict(options: options)
            }
            selected = choice
        } else {
            selected = choices.first ?? currentChoice
        }
        if let expectedPolicy, selected.snapshot != expectedPolicy {
            throw DriveError.invalidInput("选定的合并规则已变化，旧预览未更新，请重新扫描并确认")
        }
        var union = roots + affected.flatMap(\.roots)
        var seen = Set<String>()
        union = union.filter { seen.insert($0.folderId).inserted }
        let allRoots = union
        union = union.filter { candidate in !allRoots.contains { other in other.folderId != candidate.folderId && contains(candidate.folderId, root: other.folderId, parents: parents, paths: drive.kind.idsArePaths) } }
        guard !activePlans(drive.accountId, store: store).contains(where: { overlap(union, $0.roots, parents: parents, paths: drive.kind.idsArePaths) }) else {
            throw DriveError.invalidInput("合并后的范围与执行或排队任务重叠，旧计划未更新")
        }
        for old in affected {
            if !(old.executionRunIds ?? []).isEmpty && !old.roots.allSatisfy({ oldRoot in roots.contains { contains(oldRoot.folderId, root: $0.folderId, parents: parents, paths: drive.kind.idsArePaths) } }) {
                throw DriveError.invalidInput("此计划曾部分执行，请完整重扫原根目录以核实位置；旧卡片未变更")
            }
            guard let listing = old.scanListings else {
                // 对旧版没有目录快照的父计划，无法安全保留未扫描子树。
                if !old.roots.allSatisfy({ oldRoot in roots.contains { contains(oldRoot.folderId, root: $0.folderId, parents: parents, paths: drive.kind.idsArePaths) } }) {
                    throw DriveError.invalidInput("旧计划没有完整文件快照，请重新扫描其根目录后再更新子目录；旧卡片未变更")
                }
                continue
            }
            await snapshot.overlay(listing, outside: roots, graph: parents)
        }
        let counts = union == roots ? initialCounts :
            try await snapshot.read(roots: union, onStageProgress: onStageProgress, countSources: true)
        try await ScanPauseGate.checkpoint()
        if !streaming {
            onStageProgress?(.init(stage: .reading, completed: counts.folders, total: counts.folders))
        }
        try await ScanPauseGate.checkpoint()
        let reusable = streaming && roots == union && selected.snapshot == initialPolicy
        let planProgress = reusable ? progress : ScanRecognitionProgress(onStageProgress, onRecognition, pauseGate)
        if !reusable { planProgress.setTotal(counts.sources) }
        var plan: ScrapePlan
        if reusable, let draft {
            plan = draft
        } else {
            plan = try await Scanner.scan(roots: union, drive: snapshot, tmdbProvider: tmdbProvider,
                policySnapshot: selected.snapshot, planAdaptiveArchive: false,
                preflightTmdb: preflightTmdb && !streaming, persistResult: false, onProgress: onProgress,
                onProcessed: { planProgress.process($0) }, livePeers: oldPlans, onMerge: streaming ? nil : onMerge, onResults: streaming ? nil : onResults, onRecognition: { planProgress.match($0) })
        }
        guard !plan.flags.contains(where: { $0.contains("只扫描了前") || $0.contains("目录层级太深") }) else {
            throw DriveError.invalidInput("本次扫描未覆盖完整目录，请拆分目录；旧计划未更新")
        }
        let inventory = await snapshot.captured()
        let sourceListings = inventory.listings.filter { folder, _ in
            union.contains { contains(folder, root: $0.folderId, parents: inventory.parents, paths: drive.kind.idsArePaths) }
        }
        let newFiles = files(sourceListings)
        let plannedSources = Set(plan.actions.flatMap(\.sourceIDs))
        // 必须同时有原盘结构和对应作品分组，才认可为规划器有意保护的范围。
        let protectedDiscRoots = plan.groups.compactMap(\.folderId).filter { folder in
            guard let entries = sourceListings[folder] else { return false }
            return StandardNaming.isBdmvRoot(directChildDirNames: entries.filter(\.isDir).map(\.fileName))
        }
        let requiredSources = Set(newFiles.keys.filter { id in
            !protectedDiscRoots.contains { contains(id, root: $0, parents: inventory.parents, paths: drive.kind.idsArePaths) }
        })
        let missing = requiredSources.subtracting(plannedSources)
        if !missing.isEmpty {
            let sample = missing.compactMap { newFiles[$0]?.fileName }.min() ?? ""
            let label = sample.count > 60 ? "\(sample.prefix(57))…" : sample
            throw DriveError.invalidInput("部分源视频未进入识别计划（共 \(missing.count) 个，含「\(label)」），不能安全判断删除或合并，请核对后重扫，旧计划未更新")
        }
        try await ScanPauseGate.checkpoint()
        onStageProgress?(.init(stage: .recognizing, completed: counts.sources, total: counts.sources))
        @MainActor func checking(_ steps: Int) async throws {
            try await ScanPauseGate.checkpoint()
            onStageProgress?(.init(stage: .checking, completed: steps, total: 4))
            // 核对步骤大多同步执行，在步骤间让主线程处理暂停或取消。
            if let pauseGate {
                await Task.yield()
                try await pauseGate.waitIfPaused()
            }
        }
        try await checking(0)
        let allOldFiles = files(affected.reduce(into: [String: [CloudEntry]]()) { result, old in
            result.merge(old.scanListings ?? [:], uniquingKeysWith: { first, _ in first })
        })
        func digestKey(_ file: CloudEntry) -> String? {
            guard file.size > 0, let etag = file.etag, !etag.isEmpty, !etag.lowercased().hasPrefix("w/") else { return nil }
            return "\(file.size)|\(etag)"
        }
        let oldByDigest = Dictionary(grouping: allOldFiles.values.compactMap { file in digestKey(file).map { ($0, file.fileId) } }, by: { $0.0 })
        let newByDigest = Dictionary(grouping: newFiles.values.compactMap { file in digestKey(file).map { ($0, file.fileId) } }, by: { $0.0 })
        var originalIds: [String: String] = [:]
        for (key, old) in oldByDigest where old.count == 1 && newByDigest[key]?.count == 1 {
            if let new = newByDigest[key]?.first?.1 { originalIds[new] = old[0].1 }
        }
        func original(_ id: String) -> String { allOldFiles[id] != nil ? id : (originalIds[id] ?? id) }
        func operationKey(_ action: PlanAction, oldSource: Bool, context: ScrapePlan) -> String {
            if action.isSurplusEpisode {
                let ids = action.sourceIDs.map { oldSource ? $0 : original($0) }.sorted()
                return "surplus|\(action.op)|" + ids.map { "\($0.utf8.count):\($0)" }.joined()
            }
            let source = action.fileId.map { oldSource ? $0 : original($0) } ?? "parent:\(action.parentId ?? "")|tmdb:\(action.tmdbId ?? 0)"
            let destination = action.destParentId
                ?? action.destRef.flatMap { ref in context.actions.first(where: { $0.id == ref }).map { "\($0.parentId ?? "")/\($0.newName)" } }
                ?? action.destLabel ?? ""
            return "\(source)|\(action.op)|\(action.kind)|\(action.newName)|\(destination)"
        }
        try await checking(1) // 核对新旧文件身份
        var deselectedArchiveGroups = Set<String>()
        var deselectedArchiveFolders = Set<String>()
        let versionSelections = affected.map { VersionSelectionReplay($0) }
        let previousGroups = versionSelections.flatMap { selection in
            let old = selection.baseline
            let obsolete = Set(old.groups.compactMap { ScannerReplan.obsoleteMovieGroup(in: old, for: $0) })
            return old.groups.filter { !obsolete.contains($0.id) }.map { (old, $0) }
        }
        var replayedTV = false
        for freshGroup in plan.groups {
            try await ScanPauseGate.checkpoint()
            let ids = fileIds(freshGroup, plan: plan)
            let originals = Set(ids.map(original))
            let matches = previousGroups.filter { old, group in
                !fileIds(group, plan: old).isDisjoint(with: originals) || (group.folderId != nil && group.folderId == freshGroup.folderId)
            }
            guard let (_, oldGroup) = matches.first else {
                let ambiguous = ids.contains { id in
                    guard allOldFiles[id] == nil, let file = newFiles[id], let key = digestKey(file) else { return false }
                    return oldByDigest[key] != nil && originalIds[id] == nil
                }
                if ambiguous, let index = plan.groups.firstIndex(where: { $0.id == freshGroup.id }) {
                    plan.groups[index].confirmRequired = true
                    plan.groups[index].confirmReasons.append("同内容文件存在多个副本，不能可靠继承旧匹配，请确认")
                    for index in plan.actions.indices where plan.actions[index].groupId == freshGroup.id { plan.actions[index].selected = false }
                }
                continue
            }
            let regrouped = sameMovieMembers(freshGroup, in: plan, previous: matches, original: original)
            guard regrouped || matches.allSatisfy({ _, group in
                group.kind == oldGroup.kind && group.tmdbId == oldGroup.tmdbId && group.policyOverride == oldGroup.policyOverride
                    && group.episodeStrategy == oldGroup.episodeStrategy && group.episodeGroupId == oldGroup.episodeGroupId
            }) else { throw DriveError.invalidInput("多份旧作品的匹配或策略不同，需先在原任务中确认后重新扫描") }
            let common = ids.filter { allOldFiles[original($0)] != nil }
            let verified = !common.isEmpty && common.allSatisfy { id in
                guard let before = allOldFiles[original(id)], let after = newFiles[id] else { return false }
                return sameSource(before, after, paths: drive.kind.idsArePaths)
            }
            guard verified else {
                if let index = plan.groups.firstIndex(where: { $0.id == freshGroup.id }) {
                    plan.groups[index].confirmRequired = true
                    plan.groups[index].confirmReasons.append("源文件变化或旧快照不足，请重新确认识别与编号；原匹配：《\(oldGroup.title)》TMDB \(oldGroup.tmdbId.map(String.init) ?? "未知")，原策略：\(oldGroup.episodeStrategy)")
                    for index in plan.actions.indices where plan.actions[index].groupId == freshGroup.id { plan.actions[index].selected = false }
                }
                continue
            }
            let manualPrimary = oldGroup.confidence == "手动" &&
                (oldGroup.mergedTVRoots == nil || freshGroup.folderId == oldGroup.folderId)
            let manualSeason = freshGroup.folderId.map { oldGroup.manuallyMatchedTVFolders?.contains($0) == true } == true
            let manual = manualPrimary || manualSeason
            if regrouped || manual || (oldGroup.tmdbId == freshGroup.tmdbId && oldGroup.kind == freshGroup.kind) {
                if let index = plan.groups.firstIndex(where: { $0.id == freshGroup.id }) {
                    plan.groups[index].policyOverride = oldGroup.policyOverride
                    // Strategy replanning inherits its input's confidence. Carry forward the verified manual choice.
                    if manual { plan.groups[index].confidence = "手动" }
                }
                if !regrouped, let id = oldGroup.tmdbId, ["movie", "tv"].contains(oldGroup.kind),
                   manual || oldGroup.policyOverride != nil || oldGroup.episodeStrategy != "original" || oldGroup.episodeGroupId != nil {
                    if oldGroup.kind == "tv" { replayedTV = true }
                    let info = MatchInfo(kind: oldGroup.kind, id: id, title: oldGroup.title, year: oldGroup.year,
                        posterPath: oldGroup.posterPath, originalTitle: oldGroup.originalTitle, rating: oldGroup.rating, genreIds: oldGroup.genreIds,
                        originalLanguage: oldGroup.originalLanguage, titleTranslations: oldGroup.titleTranslations)
                    plan = try await Scanner.replanGroup(plan: plan, groupId: freshGroup.id, info: info, drive: snapshot,
                        strategy: EpisodeStrategy.fromId(oldGroup.episodeStrategy), episodeGroupId: oldGroup.episodeGroupId,
                        episodeGroupName: oldGroup.episodeGroupName, policyOverride: oldGroup.policyOverride, tmdbProvider: tmdbProvider, planAdaptiveArchive: false)
                }
                if matches.count == 1, let (previous, prior) = matches.first, let resolution = prior.episodeResolution,
                   resolution.labels.keys.allSatisfy(common.contains),
                   let current = plan.groups.first(where: { $0.id == freshGroup.id }) {
                    plan = try await EpisodeConflictReview.replay(plan: plan, group: current,
                        previous: previous, oldGroup: prior, drive: snapshot,
                        policies: selected.snapshot.defaults.applying(prior.policyOverride), provider: tmdbProvider)
                }
                plan = plan.restoringRenameOnlySelections()
                // 旧版命名冲突会强制取消整卡勾选。身份复核通过且冲突消失时，不把它当作用户选择。
                let resolvedNaming = !freshGroup.needsManualMatchReview && matches.allSatisfy { _, group in
                    group.confirmRequired && !group.confirmReasons.isEmpty &&
                        group.confirmReasons.allSatisfy { $0.hasPrefix("命名冲突：") }
                }
                if resolvedNaming { continue }
                let oldActions = matches.flatMap { old, group in
                    old.restoringRenameOnlySelections().actions.filter {
                        $0.groupId == group.id && (ExecutionEngine.execOps.contains($0.op) || $0.note == VarietyEpisodes.manualNote) && !$0.done
                    }
                }
                var numberedFiles = Set<String>()
                let numbering = plan.actions.compactMap { action -> GroupMatchOverride? in
                    guard let file = action.fileId, ids.contains(file), action.kind == "file", ["rename", "skip", "unmatched"].contains(action.op),
                          let old = oldActions.first(where: { $0.fileId == original(file) && $0.kind == "file" && ["rename", "skip"].contains($0.op) }),
                          let season = old.season, let episode = old.episode,
                          (old.season != action.season || old.episode != action.episode || old.note == VarietyEpisodes.manualNote),
                          numberedFiles.insert(file).inserted else { return nil }
                    // 未确认的建议永远不能在重扫时生效。旧版自动采用的期号也不能盖过新播出表。
                    if old.note != VarietyEpisodes.manualNote {
                        if action.op == "unmatched" { return nil }
                        if VarietyTag.needsEpisodeReview(action.oldName) && (!manual || old.note?.hasPrefix("综艺 ·") == true) { return nil }
                    }
                    // 旧扫描器给“纯享 / 加更”自动分配的 S00 编号不能当作用户手动改号继承。
                    if season == 0, old.note?.hasPrefix("特别篇 → S00E") == true,
                       oldGroup.episodeStrategy == "original", oldGroup.episodeGroupId == nil,
                       ScannerTvAndBdmv.hasExplicitRegularEpisode(action.oldName, season: action.season, episode: action.episode) {
                        return nil
                    }
                    return GroupMatchOverride(key: file, actionIds: [action.id], season: season, episode: episode, year: oldGroup.year)
                }
                if !numbering.isEmpty, let id = oldGroup.tmdbId, oldGroup.kind == "tv" {
                    let info = MatchInfo(kind: "tv", id: id, title: oldGroup.title, year: oldGroup.year, posterPath: oldGroup.posterPath,
                        originalTitle: oldGroup.originalTitle, genreIds: oldGroup.genreIds,
                        originalLanguage: oldGroup.originalLanguage, titleTranslations: oldGroup.titleTranslations)
                    plan = try await Scanner.replanTargetGroups(plan: plan, targets: numbering, info: info, drive: snapshot,
                        tmdbProvider: tmdbProvider, planAdaptiveArchive: false)
                    if plan.flags.contains(where: { $0.contains("批量识别未完成") }) { throw DriveError.invalidInput("原手动编号无法完整继承，旧任务未覆盖，请在原预览中核实") }
                }
                plan = plan.restoringRenameOnlySelections()
                // Artwork has no fileId. Match its target inside this verified work, including the parent mkdir.
                let skippedAssets = Set(matches.flatMap { old, group in
                    old.actions.filter {
                        $0.groupId == group.id && $0.op == "artwork" && !$0.done
                            && ((old.selectionBeforeRenameOnly(for: $0).enabled && !old.selectionBeforeRenameOnly(for: $0).selected)
                                || $0.artworkScanState?.selectionBeforeSkipping == false)
                            && !(old.submittedActionIds ?? []).contains($0.id)
                    }.map { operationKey($0, oldSource: true, context: old) }
                })
                if !skippedAssets.isEmpty {
                    let workIds = Set(plan.actions.filter { $0.fileId.map { ids.contains($0) } == true }.map(\.groupId))
                    let skippedIds = Set(plan.actions.filter {
                        $0.op == "artwork" && workIds.contains($0.groupId)
                            && skippedAssets.contains(operationKey($0, oldSource: false, context: plan))
                    }.map(\.id))
                    for i in plan.actions.indices where skippedIds.contains(plan.actions[i].id) {
                        plan.actions[i].selected = false
                        if !plan.actions[i].enabled && plan.actions[i].artworkScanState?.alreadyPresent == true {
                            plan.actions[i].artworkScanState?.selectionBeforeSkipping = false
                        }
                    }
                }
                let wholeDeselected = !oldActions.isEmpty && oldActions.allSatisfy { !$0.selected }
                for oldMove in oldActions where !oldMove.selected && (oldMove.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove
                    || (oldMove.archiveVideoId != nil && oldMove.op == "move" && oldMove.kind == "file")) {
                    if let folderId = oldMove.fileId { deselectedArchiveFolders.insert(folderId) }
                }
                for index in plan.actions.indices {
                    let action = plan.actions[index]
                    guard let file = action.fileId, ids.contains(file) else { continue }
                    if wholeDeselected || oldActions.contains(where: { $0.fileId == original(file) && $0.op == action.op && !$0.selected }) { plan.actions[index].selected = false }
                }
                if wholeDeselected {
                    let groupIds = Set(plan.actions.filter { $0.fileId.map { ids.contains($0) } ?? false }.map(\.groupId))
                    deselectedArchiveGroups.formUnion(groupIds)
                    for index in plan.actions.indices where groupIds.contains(plan.actions[index].groupId) { plan.actions[index].selected = false }
                }
            } else if let index = plan.groups.firstIndex(where: { $0.id == freshGroup.id }) {
                plan.groups[index].confirmRequired = true
                plan.groups[index].confirmReasons.append("新旧作品身份不同，请重新确认")
                for index in plan.actions.indices where plan.actions[index].groupId == freshGroup.id { plan.actions[index].selected = false }
            }
        }
        try await checking(2) // 核对作品匹配和原有选择
        let policy = selected.snapshot.defaults
        if replayedTV && policy.mergeSeries && policy.mergeTvSeries {
            plan.scanListings = sourceListings
            plan = SeriesMerger.mergeIfEnabled(plan, enabled: true, appendTag: policy.movieNaming.folderTmdbEnabled,
                                               mergeMovies: false, mergeTv: true).protectingSurplusFolders()
        }
        let unselected = Set(plan.actions.filter {
            !$0.selected && ($0.enabled || $0.artworkScanState?.alreadyPresent != true)
        }.map(\.id))
        plan = PolicyResolver.applyOverrides(to: plan, global: selected.snapshot.defaults)
        // Restored matches and episode mappings can replace a group's actions. Plan archive moves from the final groups.
        plan.scanParents = inventory.parents
        plan = await AdaptiveDirectoryPlanner.apply(plan: plan, policies: selected.snapshot.defaults, drive: snapshot)
        let requireConfirmation = Set(plan.groups.filter(\.confirmRequired).map(\.id))
        for index in plan.actions.indices {
            let action = plan.actions[index]
            let archiveDeselected = (action.kind == AdaptiveDirectoryPlanner.kindAdaptiveMove
                || (action.op == "rename" && action.archiveTargetAccountId != nil))
                && (deselectedArchiveGroups.contains(action.groupId) || action.fileId.map { deselectedArchiveFolders.contains($0) } == true)
            let incrementalDeselected = action.archiveVideoId.map {
                deselectedArchiveGroups.contains(action.groupId) || deselectedArchiveFolders.contains(original($0))
            } ?? false
            if unselected.contains(action.id) || requireConfirmation.contains(action.groupId) || archiveDeselected || incrementalDeselected {
                plan.actions[index].selected = false
            }
        }
        plan.actions = PlanSelection.selectingReferencedCategories(in: plan.actions)
        try await checking(3) // 核对归档和操作选择
        // 恢复后再核验账号和计划；核验、读取保留操作与提交之间不让出主线程。
        if injectedStore == nil, !drive.approvalBinding.isEmpty,
           drive.approvalBinding != AccountStore.shared.approvalBinding(for: drive.accountId) {
            throw DriveError.invalidInput("此网盘账号的凭据或连接地址已变化，旧预览未更新，请重新扫描")
        }
        guard try store.scanRevision(accountId: drive.accountId) == revision,
              !activePlans(drive.accountId, store: store).contains(where: { overlap(union, $0.roots, parents: parents, paths: drive.kind.idsArePaths) }) else {
            throw DriveError.invalidInput("扫描期间计划或执行状态已变化，旧计划未覆盖，请重新扫描")
        }
        let primary = affected.first
        var committed = ScrapePlan(id: primary?.id ?? plan.id, accountId: plan.accountId, provider: plan.provider,
            createdAt: primary?.createdAt ?? plan.createdAt, roots: plan.roots, groups: plan.groups, actions: plan.actions,
            flags: plan.flags, taskPolicy: plan.taskPolicy)
        committed.policySnapshot = plan.policySnapshot
        committed.reviewDisposition = "pending"
        committed.scanListings = sourceListings; committed.scanParents = inventory.parents; committed.scanBinding = drive.approvalBinding
        committed.includeVacatedTVFolders(rootID: drive.rootId)
        let oldFileIds = Set(affected.flatMap { files($0.scanListings ?? [:]).keys })
        committed.flags.append("扫描更新：新增 \(Set(newFiles.keys).subtracting(oldFileIds).count) 个视频，移除 \(oldFileIds.subtracting(newFiles.keys).count) 个视频，合并 \(affected.count) 个计划")
        // 依据源文件与操作角色迁移提交范围，不能依赖重新规划生成的随机动作 ID。
        var prior: [String: PlanAction] = [:]
        var priorIds = Set<String>()
        for old in affected {
            let reserved = store.reservedActionIds(planId: old.id)
            priorIds.formUnion(reserved)
            for action in old.actions where reserved.contains(action.id) { prior[operationKey(action, oldSource: true, context: old)] = action }
        }
        let reservedFileRoles = Set(prior.values.filter { $0.kind == "file" }.compactMap { action in action.fileId.map { "\($0)|\(action.op)|\(action.kind)" } })
        let unmodifiedPlan = committed
        var remapped: [String: String] = [:]
        var changedIntentGroups = Set<String>()
        for index in committed.actions.indices {
            if let old = prior[operationKey(committed.actions[index], oldSource: false, context: unmodifiedPlan)] {
                remapped[committed.actions[index].id] = old.id
                committed.actions[index] = committed.actions[index].withId(old.id)
                // 当前扫描仍需建目录，保留相同语义的历史 ID 供重试，但不套用旧完成状态。
                committed.actions[index].done = committed.actions[index].op == "mkdir" ? false : old.done
                committed.actions[index].selected = false
            } else {
                // 分类目录等动作使用固定 ID；更换目标库后不能仍命中旧提交范围与旧 WAL。
                if priorIds.contains(committed.actions[index].id) {
                    let oldId = committed.actions[index].id
                    let newId = "scan-\(UUID().uuidString.lowercased())"
                    remapped[oldId] = newId
                    committed.actions[index] = committed.actions[index].withId(newId)
                }
                if let file = committed.actions[index].fileId,
                   reservedFileRoles.contains("\(original(file))|\(committed.actions[index].op)|\(committed.actions[index].kind)") {
                    changedIntentGroups.insert(committed.actions[index].groupId)
                }
            }
        }
        for index in committed.groups.indices where changedIntentGroups.contains(committed.groups[index].id) {
            committed.groups[index].confirmRequired = true
            committed.groups[index].confirmReasons.append("原执行步骤的名称或目标已变化，请确认本次新操作；旧历史不会改写")
        }
        for index in committed.actions.indices where changedIntentGroups.contains(committed.actions[index].groupId) { committed.actions[index].selected = false }
        for index in committed.actions.indices {
            if let ref = committed.actions[index].sourceDirectoryRef { committed.actions[index].sourceDirectoryRef = remapped[ref] ?? ref }
            if let ref = committed.actions[index].destRef { committed.actions[index].destRef = remapped[ref] ?? ref }
        }
        for index in committed.groups.indices { committed.groups[index].actionIds = committed.groups[index].actionIds.map { remapped[$0] ?? $0 } }
        committed.submittedActionIds = priorIds.sorted()
        committed.executionRunIds = Array(Set(affected.flatMap { $0.executionRunIds ?? [] }))
        committed.scanPriorRunIds = committed.executionRunIds
        for selection in versionSelections { committed = selection.restoring(in: committed) }
        if selected.snapshot.defaults.autoMoveConfirmedDuplicates {
            let skip = Set(affected.map(\.id)).union(active.map(\.id))
            committed = DuplicateRetentionPlanner.checkingCopies(in: committed, against: oldPlans.filter { !skip.contains($0.id) })
        }
        let owners = Dictionary(grouping: committed.actions.filter { $0.kind == "file" && $0.fileId != nil }, by: { $0.fileId! })
        guard owners.values.allSatisfy({ Set($0.map(\.groupId)).count <= 1 }) else {
            throw DriveError.invalidInput("同一源视频被归入多个作品，请核实目录或匹配冲突；旧计划未覆盖")
        }
        guard Set(committed.actions.map(\.id)).count == committed.actions.count else {
            throw DriveError.invalidInput("合并后存在重复操作身份，请先处理原计划的目录冲突；旧卡片未覆盖")
        }
        committed = committed.applyingRenameOnly()
        try Task.checkCancellation()
        try store.commitScan(committed, replacing: Set(affected.map(\.id)))
        if !Task.isCancelled { onStageProgress?(.init(stage: .checking, completed: 4, total: 4)) }
        if injectedStore == nil { _ = try? PlanStore.shared.save(committed) }
        return committed
        }
        }
    }
}


extension ScrapePlan {
    /// 只处理本次归并腾空的目录。扫描时先证明所有子项都有去向，执行时再两次核对目录为空。
    mutating func includeVacatedTVFolders(rootID: String, onlyShow: Int? = nil) {
        guard let listings = scanListings else { return }
        let local = Dictionary(grouping: actions, by: \.groupId)
        for index in groups.indices {
            let group = groups[index]
            guard group.kind == "tv", onlyShow == nil || group.tmdbId == onlyShow,
                  !group.needsManualMatchReview, let rows = local[group.id],
                  group.mergedTVRoots != nil || rows.contains(where: \.protectsSourceTree) else { continue }
            let moves = rows.filter { $0.op == "move" && $0.enabled && $0.selected && $0.blocked == nil }
            var leaving = Set(moves.flatMap(\.sourceIDs))
            let departingSeasons = Set(moves.compactMap(\.sourceDirectoryRef))
            let destinations = Set(moves.compactMap(\.destParentId) + rows.filter {
                $0.op == "mkdir" && !departingSeasons.contains($0.id)
            }.compactMap(\.parentId))
            var visited = Set<String>()
            var folders = [SurplusFile]()
            func visit(_ root: PlanRoot, include: Bool) {
                let id = root.folderId
                guard id != rootID, visited.insert(id).inserted, !leaving.contains(id),
                      let contents = listings[id] else { return }
                for child in contents where child.isDir {
                    visit(PlanRoot(folderId: child.fileId, name: child.fileName, parentId: id), include: true)
                }
                guard include, !destinations.contains(id), !contents.isEmpty,
                      contents.allSatisfy({ leaving.contains($0.fileId) }),
                      let parent = root.parentId ?? scanParents?[id], parent != id,
                      !rows.contains(where: { $0.op == "rename" && $0.fileId == id && $0.selected }) else { return }
                let entry = CloudEntry(fileId: id, fileName: root.name, isDir: true, parentFileId: parent)
                folders.append(SurplusFile(fileId: id, name: root.name, parent: parent, path: nil, season: nil, evidence: entry))
                leaving.insert(id)
            }
            for root in group.mergedTVRoots ?? [] { visit(root, include: true) }
            if let id = group.folderId, rows.contains(where: \.protectsSourceTree) {
                visit(PlanRoot(folderId: id, name: group.folderName, parentId: scanParents?[id]),
                      include: moves.contains { $0.archiveVideoId != nil })
            }
            guard !folders.isEmpty else { continue }
            if let row = actions.firstIndex(where: { $0.groupId == group.id && $0.isSurplusEpisode }) {
                guard actions[row].isRetentionMove && actions[row].selected else { continue }
                let existing = Set(actions[row].surplusMembers.map(\.fileId))
                actions[row].surplusFiles?.append(contentsOf: folders.filter { !existing.contains($0.fileId) })
            } else {
                var summary = PlanAction.surplusSummary(groupId: group.id, tmdbId: group.tmdbId, files: folders, retain: true)
                summary.surplusFiles = folders // 子目录在父目录前，撤销时反序恢复。
                groups[index].actionIds.append(summary.id)
                actions.append(summary)
            }
            let ids = Set(folders.map(\.fileId))
            let obsolete = Set(rows.filter { $0.kind == "leftover" && ids.contains($0.fileId ?? "") }.map(\.id))
            if !obsolete.isEmpty {
                actions.removeAll { obsolete.contains($0.id) }
                groups[index].actionIds.removeAll { obsolete.contains($0) }
            }
        }
    }
}
