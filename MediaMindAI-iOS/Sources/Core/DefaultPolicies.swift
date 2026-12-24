import Foundation

/// 1:1 复刻自 Android `DefaultPolicies.kt` + `NfoFields.kt`：
/// 全局默认与作品调整。旧任务覆盖仍可解码，兼容已保存的计划与执行记录。

public struct MediaDefaults: Codable, Hashable, Sendable {
    public var nfo: Bool
    public var poster: Bool
    public var fanart: Bool
    public var logo: Bool

    public init(nfo: Bool = true, poster: Bool = true, fanart: Bool = true, logo: Bool = true) {
        self.nfo = nfo
        self.poster = poster
        self.fanart = fanart
        self.logo = logo
    }

    func applying(_ override: MediaPolicyOverride?) -> MediaDefaults {
        MediaDefaults(nfo: override?.nfo ?? nfo, poster: override?.poster ?? poster,
                      fanart: override?.fanart ?? fanart, logo: override?.logo ?? logo)
    }

    func diffOverride(from base: MediaDefaults) -> MediaPolicyOverride {
        MediaPolicyOverride(nfo: nfo != base.nfo ? nfo : nil, poster: poster != base.poster ? poster : nil,
                            fanart: fanart != base.fanart ? fanart : nil, logo: logo != base.logo ? logo : nil)
    }
}

/// 电影与剧集分别保存差量；未修改的素材开关继续继承上层。
public struct MediaPolicyOverride: Codable, Hashable, Sendable {
    public var nfo: Bool?
    public var poster: Bool?
    public var fanart: Bool?
    public var logo: Bool?

    public init(nfo: Bool? = nil, poster: Bool? = nil, fanart: Bool? = nil, logo: Bool? = nil) {
        self.nfo = nfo; self.poster = poster; self.fanart = fanart; self.logo = logo
    }
}

/// 单类影视（电影 / 剧集）的文件与文件夹命名偏好；默认值严格对齐 Android 定版命名规范。
public struct MediaNamingPrefs: Codable, Hashable, Sendable {
    public static let defaultTvQuality = ["HDR", "HDR10", "HDR10+", "HDRVivid", "DV", "EDR", "SDR"]
    public static let defaultMovieQuality = ["HDR", "HDR10", "HDR10+", "HDRVivid", "DV", "EDR", "SDR", "UHD", "BluRay"]

    // 文件名偏好
    public var fileTmdbEnabled: Bool
    public var fileTmdbStyle: String // "{tmdb-id}" | "[tmdb-id]" | "[tmdbid=id]" | "tmdb-id"
    public var fileSeparator: String
    public var fileYearEnabled: Bool
    public var fileYearStyle: String // "(year)" | "[year]" | "year"
    public var fileLanguage: String // "chinese" | "english" | "bilingual" | "none"
    public var keepExtraInfo: Bool
    public var keepResolution: Bool
    public var keepQuality: Bool
    public var keepFps: Bool
    public var keepAudio: Bool
    public var defaultSdrWhenMissing: Bool
    public var qualityTokens: [String]

    // 文件夹命名偏好
    public var folderMatchFileName: Bool
    public var folderTmdbEnabled: Bool
    public var folderTmdbStyle: String
    public var folderSeparator: String
    public var folderYearEnabled: Bool
    public var folderYearStyle: String
    public var folderLanguage: String

    public init(
        fileTmdbEnabled: Bool = true,
        fileTmdbStyle: String = "{tmdb-id}",
        fileSeparator: String = " ",
        fileYearEnabled: Bool = true,
        fileYearStyle: String = "(year)",
        fileLanguage: String = "chinese",
        keepExtraInfo: Bool = true,
        keepResolution: Bool = true,
        keepQuality: Bool = true,
        keepFps: Bool = true,
        keepAudio: Bool = true,
        defaultSdrWhenMissing: Bool = false,
        qualityTokens: [String] = MediaNamingPrefs.defaultMovieQuality,
        folderMatchFileName: Bool = true,
        folderTmdbEnabled: Bool = true,
        folderTmdbStyle: String = "{tmdb-id}",
        folderSeparator: String = " ",
        folderYearEnabled: Bool = true,
        folderYearStyle: String = "(year)",
        folderLanguage: String = "chinese"
    ) {
        self.fileTmdbEnabled = fileTmdbEnabled
        self.fileTmdbStyle = fileTmdbStyle
        self.fileSeparator = fileSeparator
        self.fileYearEnabled = fileYearEnabled
        self.fileYearStyle = fileYearStyle
        self.fileLanguage = fileLanguage
        self.keepExtraInfo = keepExtraInfo
        self.keepResolution = keepResolution
        self.keepQuality = keepQuality
        self.keepFps = keepFps
        self.keepAudio = keepAudio
        self.defaultSdrWhenMissing = defaultSdrWhenMissing
        self.qualityTokens = qualityTokens
        self.folderMatchFileName = folderMatchFileName
        self.folderTmdbEnabled = folderTmdbEnabled
        self.folderTmdbStyle = folderTmdbStyle
        self.folderSeparator = folderSeparator
        self.folderYearEnabled = folderYearEnabled
        self.folderYearStyle = folderYearStyle
        self.folderLanguage = folderLanguage
    }

    public static func movieDefault() -> MediaNamingPrefs {
        MediaNamingPrefs(
            fileTmdbEnabled: true, fileTmdbStyle: "{tmdb-id}", fileSeparator: " ",
            fileYearEnabled: true, fileYearStyle: "(year)", fileLanguage: "chinese",
            keepExtraInfo: true, keepResolution: true, keepQuality: true, keepFps: true, keepAudio: true,
            defaultSdrWhenMissing: false, qualityTokens: defaultMovieQuality,
            folderMatchFileName: true, folderTmdbEnabled: true, folderTmdbStyle: "{tmdb-id}",
            folderSeparator: " ", folderYearEnabled: true, folderYearStyle: "(year)", folderLanguage: "chinese"
        )
    }

    public static func tvDefault() -> MediaNamingPrefs {
        MediaNamingPrefs(
            fileTmdbEnabled: true, fileTmdbStyle: "{tmdb-id}", fileSeparator: " ",
            fileYearEnabled: false, fileYearStyle: "(year)", fileLanguage: "chinese",
            keepExtraInfo: true, keepResolution: true, keepQuality: true, keepFps: true, keepAudio: true,
            defaultSdrWhenMissing: false, qualityTokens: defaultTvQuality,
            folderMatchFileName: true, folderTmdbEnabled: true, folderTmdbStyle: "{tmdb-id}",
            folderSeparator: " ", folderYearEnabled: true, folderYearStyle: "(year)", folderLanguage: "chinese"
        )
    }

    public func effectiveFolderLanguage() -> String {
        folderMatchFileName ? fileLanguage : folderLanguage
    }

    public func fileOptions() -> StandardNaming.FileOptions {
        StandardNaming.FileOptions(
            keepExtraInfo: keepExtraInfo,
            keepResolution: keepResolution,
            keepQuality: keepQuality,
            keepFps: keepFps,
            keepAudio: keepAudio,
            defaultSdrWhenMissing: defaultSdrWhenMissing,
            qualityTokens: qualityTokens,
            tmdbEnabled: fileTmdbEnabled,
            tmdbStyle: fileTmdbStyle,
            separator: fileSeparator,
            yearEnabled: fileYearEnabled,
            yearStyle: fileYearStyle
        )
    }

    public func resolveTitle(lang: String, zh: String, en: String, orig: String) -> String {
        switch lang {
        case "english": return en.isEmpty ? zh : en
        case "bilingual": return (en.isEmpty || en.caseInsensitiveCompare(zh) == .orderedSame) ? zh : "\(zh) \(en)"
        case "none": return orig.isEmpty ? zh : orig
        default: return zh
        }
    }

    public func previewFolder(isTv: Bool, renameFolders: Bool) -> String {
        let origFolder = isTv ? "The.First.Frost.S01.2160p.HDRVivid" : "The.Wandering.Earth.2019.2160p.UHD.Blu-ray"
        guard renameFolders else { return origFolder }
        let title = resolveTitle(
            lang: effectiveFolderLanguage(),
            zh: isTv ? "难哄" : "流浪地球",
            en: isTv ? "The First Frost" : "The Wandering Earth",
            orig: isTv ? "The First Frost" : "The.Wandering.Earth"
        )
        return StandardNaming.folderName(title: title, year: isTv ? "2025" : "2019", tmdbId: isTv ? 250060 : 535167, prefs: self)
    }

    public func previewFile(isTv: Bool, renameFiles: Bool, fullFileSeparator: Bool = true) -> String {
        let origFile = isTv
            ? "The.First.Frost.S01E01.2160p.60fps.HDRVivid.DDP.5.1.mkv"
            : "The.Wandering.Earth.2019.2160p.24fps.UHD.Blu-ray.TrueHD.7.1.mkv"
        guard renameFiles else { return origFile }
        let (stem, ext) = MediaParser.splitNameExt(origFile)
        let title = resolveTitle(
            lang: fileLanguage,
            zh: isTv ? "难哄" : "流浪地球",
            en: isTv ? "The First Frost" : "The Wandering Earth",
            orig: isTv ? "The First Frost" : "The.Wandering.Earth"
        )
        if isTv {
            return StandardNaming.episodeFileBase(
                title: title, season: 1, episode: 1, tmdbId: 250060,
                fileStem: stem, options: fileOptions(), year: "2025", fullFileSeparator: fullFileSeparator
            ) + ext
        } else {
            return StandardNaming.movieFileBase(
                title: title, year: "2019", tmdbId: 535167,
                fileStem: stem, options: fileOptions(), fullFileSeparator: fullFileSeparator
            ) + ext
        }
    }
}

public enum SurplusFileHandling: String, Codable, Sendable {
    case leaveInPlace, retention
}

enum SeriesMergeMode: String, CaseIterable, Sendable {
    case both = "电影和剧集"
    case movies = "仅电影"
    case shows = "仅剧集"
    case off = "关闭"
}

/// 第 1 层：全局默认策略（对标 Android `DefaultPolicies`）。
public struct DefaultPolicies: Codable, Hashable, Sendable {
    public var organizeEnabled: Bool = true
    public var scrapeEnabled: Bool = true
    public var renameFiles: Bool = true
    public var renameFolders: Bool = true
    public var seasonFolders: Bool = true
    public var mergeSeries: Bool = true
    public var mergeMovieSeries: Bool = true
    public var mergeTvSeries: Bool = true
    // 沿用原有的三个存储字段，旧版关闭总开关后保留的子项不会自行生效。
    var seriesMergeMode: SeriesMergeMode {
        get {
            guard mergeSeries else { return .off }
            if mergeMovieSeries { return mergeTvSeries ? .both : .movies }
            return mergeTvSeries ? .shows : .off
        }
        set {
            mergeSeries = newValue != .off
            mergeMovieSeries = newValue == .both || newValue == .movies
            mergeTvSeries = newValue == .both || newValue == .shows
        }
    }
    public var episodeFileComplement: Bool = true
    public private(set) var surplusFileHandling: SurplusFileHandling = .retention
    public var episodeStrategy: String = EpisodeStrategy.original.rawValue
    public var fullScrape: Bool = false
    public var imageQuality: ImageQualityOption = .standard
    public var movieNaming: MediaNamingPrefs = .movieDefault()
    public var tvNaming: MediaNamingPrefs = .tvDefault()
    public var movie: MediaDefaults = MediaDefaults(nfo: true, poster: true, fanart: false, logo: false)
    public var tv: MediaDefaults = MediaDefaults(nfo: true, poster: true, fanart: false, logo: false)
    public var seasonPoster: Bool = true
    public var episodeNfo: Bool = true
    public var episodeThumb: Bool = false
    public var adaptiveDirectory: Bool = false
    public var adaptiveTargetDirId: String = ""
    public var adaptiveTargetDirPath: String = ""
    public var adaptiveTargetAccountId: String?
    public var autoMoveConfirmedDuplicates: Bool = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case organizeEnabled, scrapeEnabled, renameFiles, renameFolders, seasonFolders
        case mergeSeries, mergeMovieSeries, mergeTvSeries, episodeFileComplement, surplusFileHandling, episodeStrategy, fullScrape, imageQuality
        case movieNaming, tvNaming, movie, tv
        case seasonPoster, episodeNfo, episodeThumb
        case adaptiveDirectory, adaptiveTargetDirId, adaptiveTargetDirPath, adaptiveTargetAccountId, autoMoveConfirmedDuplicates
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.organizeEnabled = try c.decodeIfPresent(Bool.self, forKey: .organizeEnabled) ?? true
        self.scrapeEnabled = try c.decodeIfPresent(Bool.self, forKey: .scrapeEnabled) ?? true
        self.renameFiles = try c.decodeIfPresent(Bool.self, forKey: .renameFiles) ?? true
        self.renameFolders = try c.decodeIfPresent(Bool.self, forKey: .renameFolders) ?? true
        self.seasonFolders = try c.decodeIfPresent(Bool.self, forKey: .seasonFolders) ?? true
        self.mergeSeries = try c.decodeIfPresent(Bool.self, forKey: .mergeSeries) ?? true
        self.mergeMovieSeries = try c.decodeIfPresent(Bool.self, forKey: .mergeMovieSeries) ?? true
        self.mergeTvSeries = try c.decodeIfPresent(Bool.self, forKey: .mergeTvSeries) ?? true
        // 旧总开关关闭时两个独立开关都从关闭开始，避免误启另一项。
        if !mergeSeries { mergeMovieSeries = false; mergeTvSeries = false }
        self.episodeFileComplement = try c.decodeIfPresent(Bool.self, forKey: .episodeFileComplement) ?? true
        self.episodeStrategy = try c.decodeIfPresent(String.self, forKey: .episodeStrategy) ?? EpisodeStrategy.original.rawValue
        self.fullScrape = try c.decodeIfPresent(Bool.self, forKey: .fullScrape) ?? false
        self.imageQuality = try c.decodeIfPresent(ImageQualityOption.self, forKey: .imageQuality) ?? .standard
        self.movieNaming = try c.decodeIfPresent(MediaNamingPrefs.self, forKey: .movieNaming) ?? .movieDefault()
        self.tvNaming = try c.decodeIfPresent(MediaNamingPrefs.self, forKey: .tvNaming) ?? .tvDefault()
        self.movie = try c.decodeIfPresent(MediaDefaults.self, forKey: .movie) ?? MediaDefaults(nfo: true, poster: true, fanart: false, logo: false)
        self.tv = try c.decodeIfPresent(MediaDefaults.self, forKey: .tv) ?? MediaDefaults(nfo: true, poster: true, fanart: false, logo: false)
        self.seasonPoster = try c.decodeIfPresent(Bool.self, forKey: .seasonPoster) ?? true
        self.episodeNfo = try c.decodeIfPresent(Bool.self, forKey: .episodeNfo) ?? true
        self.episodeThumb = try c.decodeIfPresent(Bool.self, forKey: .episodeThumb) ?? false
        self.adaptiveDirectory = try c.decodeIfPresent(Bool.self, forKey: .adaptiveDirectory) ?? false
        self.adaptiveTargetDirId = try c.decodeIfPresent(String.self, forKey: .adaptiveTargetDirId) ?? ""
        self.adaptiveTargetDirPath = try c.decodeIfPresent(String.self, forKey: .adaptiveTargetDirPath) ?? ""
        self.adaptiveTargetAccountId = try c.decodeIfPresent(String.self, forKey: .adaptiveTargetAccountId)
        self.autoMoveConfirmedDuplicates = try c.decodeIfPresent(Bool.self, forKey: .autoMoveConfirmedDuplicates) ?? false
    }
}

public struct ArchiveTargetDirectory: Codable, Hashable, Sendable {
    public let folderId: String
    public let displayPath: String

    static let duplicateRetentionRestriction = "「重复保留区」及其子目录不能设为归档目录。"

    var isInDuplicateRetentionZone: Bool {
        Self.isDuplicateRetentionPath(displayPath)
            || (folderId.hasPrefix("/") && Self.isDuplicateRetentionPath(folderId))
    }

    private static func isDuplicateRetentionPath(_ path: String) -> Bool {
        path.split(separator: "/", maxSplits: 1).first.map(String.init) == RetentionZoneEngine.rootDir
    }

    public init(folderId: String, displayPath: String) {
        self.folderId = folderId
        self.displayPath = displayPath
    }
}

public extension DefaultPolicies {
    func withArchiveTarget(_ target: ArchiveTargetDirectory?, accountId: String) -> Self {
        var copy = self
        copy.adaptiveDirectory = target != nil
        copy.adaptiveTargetDirId = target?.folderId ?? ""
        copy.adaptiveTargetDirPath = target?.displayPath ?? ""
        copy.adaptiveTargetAccountId = copy.adaptiveDirectory ? accountId : nil
        return copy
    }

    func hasArchiveTarget(for accountId: String) -> Bool {
        let target = ArchiveTargetDirectory(folderId: adaptiveTargetDirId, displayPath: adaptiveTargetDirPath)
        return organizeEnabled && adaptiveDirectory && !accountId.isEmpty && adaptiveTargetAccountId == accountId
            && (!adaptiveTargetDirId.isEmpty || adaptiveTargetDirPath == "/") && !target.isInDuplicateRetentionZone
    }

    /// 设置首页「整理与命名策略」右侧状态摘要：重命名与整理 / 只重命名 / 只整理 / 已关闭。
    var organizeSummaryLabel: String {
        guard organizeEnabled else { return "已关闭" }
        let hasRename = renameFiles || renameFolders
        let hasOrganize = seasonFolders || adaptiveDirectory
        switch (hasRename, hasOrganize) {
        case (true, true): return "重命名与整理"
        case (true, false): return "只重命名"
        case (false, true): return "只整理"
        case (false, false): return "已关闭"
        }
    }

    /// 将策略覆盖合并到基准副本。
    func applying(_ override: PolicyOverride?) -> DefaultPolicies {
        guard let ov = override else { return self }
        var out = self
        if let v = ov.organizeEnabled { out.organizeEnabled = v }
        if let v = ov.scrapeEnabled { out.scrapeEnabled = v }
        if let v = ov.renameFiles { out.renameFiles = v }
        if let v = ov.renameFolders { out.renameFolders = v }
        if let v = ov.seasonFolders { out.seasonFolders = v }
        if let v = ov.mergeSeries { out.mergeSeries = v }
        if let v = ov.mergeMovieSeries { out.mergeMovieSeries = v }
        if let v = ov.mergeTvSeries { out.mergeTvSeries = v }
        if let v = ov.episodeStrategy { out.episodeStrategy = v }
        if let v = ov.fullScrape { out.fullScrape = v }
        if let v = ov.imageQuality { out.imageQuality = v }
        if let v = ov.movieNaming { out.movieNaming = v }
        if let v = ov.tvNaming { out.tvNaming = v }
        if let v = ov.writeNfo { out.movie.nfo = v; out.tv.nfo = v }
        if let v = ov.downloadPoster { out.movie.poster = v; out.tv.poster = v }
        if let v = ov.downloadFanart { out.movie.fanart = v; out.tv.fanart = v }
        if let v = ov.downloadClearlogo { out.movie.logo = v; out.tv.logo = v }
        out.movie = out.movie.applying(ov.movieAssets)
        out.tv = out.tv.applying(ov.tvAssets)
        if let v = ov.seasonPoster { out.seasonPoster = v }
        if let v = ov.episodeNfo { out.episodeNfo = v }
        if let v = ov.downloadEpisodeThumb { out.episodeThumb = v }
        if let v = ov.adaptiveDirectory { out.adaptiveDirectory = v }
        if let v = ov.adaptiveTargetDirId { out.adaptiveTargetDirId = v }
        if let v = ov.adaptiveTargetDirPath { out.adaptiveTargetDirPath = v }
        if ov.adaptiveTargetDirId != nil || ov.adaptiveTargetDirPath != nil { out.adaptiveTargetAccountId = nil }
        if let v = ov.autoMoveConfirmedDuplicates { out.autoMoveConfirmedDuplicates = v }
        return out
    }

    /// 计算相对上层基准策略的差量覆写，仅记录本层级修改过的差异项。
    func diffOverride(from base: DefaultPolicies) -> PolicyOverride {
        var ov = PolicyOverride()
        if organizeEnabled != base.organizeEnabled { ov.organizeEnabled = organizeEnabled }
        if scrapeEnabled != base.scrapeEnabled { ov.scrapeEnabled = scrapeEnabled }
        if renameFiles != base.renameFiles { ov.renameFiles = renameFiles }
        if renameFolders != base.renameFolders { ov.renameFolders = renameFolders }
        if seasonFolders != base.seasonFolders { ov.seasonFolders = seasonFolders }
        if mergeSeries != base.mergeSeries { ov.mergeSeries = mergeSeries }
        if mergeMovieSeries != base.mergeMovieSeries { ov.mergeMovieSeries = mergeMovieSeries }
        if mergeTvSeries != base.mergeTvSeries { ov.mergeTvSeries = mergeTvSeries }
        if episodeStrategy != base.episodeStrategy { ov.episodeStrategy = episodeStrategy }
        if fullScrape != base.fullScrape { ov.fullScrape = fullScrape }
        if imageQuality != base.imageQuality { ov.imageQuality = imageQuality }
        if movieNaming != base.movieNaming { ov.movieNaming = movieNaming }
        if tvNaming != base.tvNaming { ov.tvNaming = tvNaming }
        let movieDiff = movie.diffOverride(from: base.movie)
        let tvDiff = tv.diffOverride(from: base.tv)
        if movieDiff != MediaPolicyOverride() { ov.movieAssets = movieDiff }
        if tvDiff != MediaPolicyOverride() { ov.tvAssets = tvDiff }
        if seasonPoster != base.seasonPoster { ov.seasonPoster = seasonPoster }
        if episodeNfo != base.episodeNfo { ov.episodeNfo = episodeNfo }
        if episodeThumb != base.episodeThumb { ov.downloadEpisodeThumb = episodeThumb }
        if adaptiveDirectory != base.adaptiveDirectory { ov.adaptiveDirectory = adaptiveDirectory }
        if adaptiveTargetDirId != base.adaptiveTargetDirId { ov.adaptiveTargetDirId = adaptiveTargetDirId }
        if adaptiveTargetDirPath != base.adaptiveTargetDirPath { ov.adaptiveTargetDirPath = adaptiveTargetDirPath }
        if autoMoveConfirmedDuplicates != base.autoMoveConfirmedDuplicates { ov.autoMoveConfirmedDuplicates = autoMoveConfirmedDuplicates }
        return ov
    }
}

/// 作品覆盖与旧任务覆盖使用的存储结构。nil 字段继承基准规则。
public struct PolicyOverride: Codable, Hashable, Sendable {
    public var renameOnly: Bool?
    public var organizeEnabled: Bool?
    public var scrapeEnabled: Bool?
    public var renameFiles: Bool?
    public var renameFolders: Bool?
    public var seasonFolders: Bool?
    public var mergeSeries: Bool?
    public var mergeMovieSeries: Bool?
    public var mergeTvSeries: Bool?
    public var episodeStrategy: String?
    public var fullScrape: Bool?
    public var imageQuality: ImageQualityOption?
    public var movieNaming: MediaNamingPrefs?
    public var tvNaming: MediaNamingPrefs?
    public var writeNfo: Bool?
    public var downloadPoster: Bool?
    public var downloadFanart: Bool?
    public var downloadClearlogo: Bool?
    public var seasonPoster: Bool?
    public var episodeNfo: Bool?
    public var downloadEpisodeThumb: Bool?
    public var adaptiveDirectory: Bool?
    public var adaptiveTargetDirId: String?
    public var adaptiveTargetDirPath: String?
    public var autoMoveConfirmedDuplicates: Bool?
    public var movieAssets: MediaPolicyOverride?
    public var tvAssets: MediaPolicyOverride?

    public init(
        organizeEnabled: Bool? = nil,
        scrapeEnabled: Bool? = nil,
        renameFiles: Bool? = nil,
        renameFolders: Bool? = nil,
        seasonFolders: Bool? = nil,
        mergeSeries: Bool? = nil,
        mergeMovieSeries: Bool? = nil,
        mergeTvSeries: Bool? = nil,
        episodeStrategy: String? = nil,
        fullScrape: Bool? = nil,
        imageQuality: ImageQualityOption? = nil,
        movieNaming: MediaNamingPrefs? = nil,
        tvNaming: MediaNamingPrefs? = nil,
        writeNfo: Bool? = nil,
        downloadPoster: Bool? = nil,
        downloadFanart: Bool? = nil,
        downloadClearlogo: Bool? = nil,
        seasonPoster: Bool? = nil,
        episodeNfo: Bool? = nil,
        downloadEpisodeThumb: Bool? = nil,
        adaptiveDirectory: Bool? = nil,
        adaptiveTargetDirId: String? = nil,
        adaptiveTargetDirPath: String? = nil,
        autoMoveConfirmedDuplicates: Bool? = nil,
        movieAssets: MediaPolicyOverride? = nil,
        tvAssets: MediaPolicyOverride? = nil,
        renameOnly: Bool? = nil
    ) {
        self.renameOnly = renameOnly
        self.organizeEnabled = organizeEnabled
        self.scrapeEnabled = scrapeEnabled
        self.renameFiles = renameFiles
        self.renameFolders = renameFolders
        self.seasonFolders = seasonFolders
        self.mergeSeries = mergeSeries
        self.mergeMovieSeries = mergeMovieSeries
        self.mergeTvSeries = mergeTvSeries
        self.episodeStrategy = episodeStrategy
        self.fullScrape = fullScrape
        self.imageQuality = imageQuality
        self.movieNaming = movieNaming
        self.tvNaming = tvNaming
        self.writeNfo = writeNfo
        self.downloadPoster = downloadPoster
        self.downloadFanart = downloadFanart
        self.downloadClearlogo = downloadClearlogo
        self.seasonPoster = seasonPoster
        self.episodeNfo = episodeNfo
        self.downloadEpisodeThumb = downloadEpisodeThumb
        self.adaptiveDirectory = adaptiveDirectory
        self.adaptiveTargetDirId = adaptiveTargetDirId
        self.adaptiveTargetDirPath = adaptiveTargetDirPath
        self.autoMoveConfirmedDuplicates = autoMoveConfirmedDuplicates
        self.movieAssets = movieAssets
        self.tvAssets = tvAssets
    }
}

/// Keeps the work editor's editable choices separate from older overrides. The plan
/// still encodes a flat PolicyOverride so existing saved execution approvals remain valid.
struct FilmOverride: Equatable, Sendable {
    private var assets: PolicyOverride
    var renameOnly: Bool
    let legacyOverride: PolicyOverride?

    init(_ stored: PolicyOverride? = nil) {
        var legacy = stored ?? PolicyOverride()
        renameOnly = legacy.renameOnly == true
        legacy.renameOnly = nil
        assets = PolicyOverride(scrapeEnabled: legacy.scrapeEnabled, fullScrape: legacy.fullScrape, seasonPoster: legacy.seasonPoster,
            episodeNfo: legacy.episodeNfo, downloadEpisodeThumb: legacy.downloadEpisodeThumb,
            movieAssets: legacy.movieAssets, tvAssets: legacy.tvAssets)
        legacy.scrapeEnabled = nil
        legacy.fullScrape = nil
        legacy.seasonPoster = nil
        legacy.episodeNfo = nil
        legacy.downloadEpisodeThumb = nil
        legacy.movieAssets = nil
        legacy.tvAssets = nil
        legacyOverride = legacy == PolicyOverride() ? nil : legacy
    }

    var policy: PolicyOverride? {
        var combined = legacyOverride ?? PolicyOverride()
        combined.renameOnly = renameOnly ? true : nil
        combined.scrapeEnabled = assets.scrapeEnabled
        combined.fullScrape = assets.fullScrape
        combined.seasonPoster = assets.seasonPoster
        combined.episodeNfo = assets.episodeNfo
        combined.downloadEpisodeThumb = assets.downloadEpisodeThumb
        combined.movieAssets = assets.movieAssets
        combined.tvAssets = assets.tvAssets
        return combined == PolicyOverride() ? nil : combined
    }

    mutating func updateAssets(_ updated: DefaultPolicies, baseline: DefaultPolicies, isTv: Bool) {
        let previous = baseline.applying(policy)
        let inherited = baseline.applying(legacyOverride)
        if previous.fullScrape != updated.fullScrape {
            assets.fullScrape = updated.fullScrape == inherited.fullScrape ? nil : updated.fullScrape
        }
        if previous.scrapeEnabled != updated.scrapeEnabled {
            assets.scrapeEnabled = updated.scrapeEnabled == inherited.scrapeEnabled ? nil : updated.scrapeEnabled
        }
        if isTv {
            if previous.seasonPoster != updated.seasonPoster {
                assets.seasonPoster = updated.seasonPoster == inherited.seasonPoster ? nil : updated.seasonPoster
            }
            if previous.episodeNfo != updated.episodeNfo {
                assets.episodeNfo = updated.episodeNfo == inherited.episodeNfo ? nil : updated.episodeNfo
            }
            if previous.episodeThumb != updated.episodeThumb {
                assets.downloadEpisodeThumb = updated.episodeThumb == inherited.episodeThumb ? nil : updated.episodeThumb
            }
        }
        let before = isTv ? previous.tv : previous.movie
        let after = isTv ? updated.tv : updated.movie
        guard before != after else { return }
        let desired = after.diffOverride(from: isTv ? inherited.tv : inherited.movie)
        var media = (isTv ? assets.tvAssets : assets.movieAssets) ?? MediaPolicyOverride()
        if before.nfo != after.nfo { media.nfo = desired.nfo }
        if before.poster != after.poster { media.poster = desired.poster }
        if before.fanart != after.fanart { media.fanart = desired.fanart }
        if before.logo != after.logo { media.logo = desired.logo }
        let override = media == MediaPolicyOverride() ? nil : media
        if isTv {
            assets.tvAssets = override
        } else {
            assets.movieAssets = override
        }
    }
}

/// 合并后的生效策略快照（由 `PolicyResolver` 按 影片级 > 任务级 > 全局级 解析生成）。
public struct EffectivePolicy: Hashable, Sendable {
    public let organizeEnabled: Bool
    public let scrapeEnabled: Bool
    public let renameFiles: Bool
    public let renameFolders: Bool
    public let seasonFolders: Bool
    public let mergeSeries: Bool
    public let mergeMovieSeries: Bool
    public let mergeTvSeries: Bool
    public let fullScrape: Bool
    public let imageQuality: ImageQualityOption
    public let naming: MediaNamingPrefs
    public let writeNfo: Bool
    public let downloadPoster: Bool
    public let downloadFanart: Bool
    public let downloadClearlogo: Bool
    public let downloadEpisodeThumb: Bool
    public let seasonPoster: Bool
    public let episodeNfo: Bool
    public let sourceLayer: String // "影片策略" | "任务策略" | "全局策略"
}

extension EffectivePolicy {
    func allowsArtwork(_ action: PlanAction) -> Bool {
        guard scrapeEnabled, fullScrape || action.artworkScanState?.alreadyPresent != true else { return false }
        switch action.kind {
        case "movie_nfo", "tvshow_nfo": return writeNfo
        case "episode_nfo": return episodeNfo
        case "clearlogo": return downloadClearlogo
        case "image":
            let name = action.newName.lowercased()
            if ExistingAssets.imageRole(of: name) == "background" { return downloadFanart }
            if action.episode != nil { return downloadEpisodeThumb }
            if name.contains("season") && name.contains("poster") { return seasonPoster }
            return downloadPoster
        default: return true
        }
    }
}

/// 三级策略优先级解析器：影片/分组策略（Layer 3） > 任务/计划策略（Layer 2） > 全局默认策略（Layer 1）。
public enum PolicyResolver {
    public static func resolve(
        isTv: Bool,
        global: DefaultPolicies,
        task: PolicyOverride? = nil,
        film: PolicyOverride? = nil
    ) -> EffectivePolicy {
        let baseMedia = isTv ? global.tv : global.movie
        let baseNaming = isTv ? global.tvNaming : global.movieNaming
        let taskNaming = isTv ? task?.tvNaming : task?.movieNaming
        let filmNaming = isTv ? film?.tvNaming : film?.movieNaming
        let taskMedia = isTv ? task?.tvAssets : task?.movieAssets
        let filmMedia = isTv ? film?.tvAssets : film?.movieAssets

        let sourceLayer: String
        if film != nil { sourceLayer = "影片策略" }
        else if task != nil { sourceLayer = "任务策略" }
        else { sourceLayer = "全局策略" }

        return EffectivePolicy(
            organizeEnabled: film?.organizeEnabled ?? task?.organizeEnabled ?? global.organizeEnabled,
            scrapeEnabled: film?.scrapeEnabled ?? task?.scrapeEnabled ?? global.scrapeEnabled,
            renameFiles: film?.renameFiles ?? task?.renameFiles ?? global.renameFiles,
            renameFolders: film?.renameFolders ?? task?.renameFolders ?? global.renameFolders,
            seasonFolders: film?.seasonFolders ?? task?.seasonFolders ?? global.seasonFolders,
            mergeSeries: film?.mergeSeries ?? task?.mergeSeries ?? global.mergeSeries,
            mergeMovieSeries: (film?.mergeSeries ?? task?.mergeSeries ?? global.mergeSeries) && (film?.mergeMovieSeries ?? task?.mergeMovieSeries ?? global.mergeMovieSeries),
            mergeTvSeries: (film?.mergeSeries ?? task?.mergeSeries ?? global.mergeSeries) && (film?.mergeTvSeries ?? task?.mergeTvSeries ?? global.mergeTvSeries),
            fullScrape: film?.fullScrape ?? task?.fullScrape ?? global.fullScrape,
            imageQuality: film?.imageQuality ?? task?.imageQuality ?? global.imageQuality,
            naming: filmNaming ?? taskNaming ?? baseNaming,
            writeNfo: filmMedia?.nfo ?? film?.writeNfo ?? taskMedia?.nfo ?? task?.writeNfo ?? baseMedia.nfo,
            downloadPoster: filmMedia?.poster ?? film?.downloadPoster ?? taskMedia?.poster ?? task?.downloadPoster ?? baseMedia.poster,
            downloadFanart: filmMedia?.fanart ?? film?.downloadFanart ?? taskMedia?.fanart ?? task?.downloadFanart ?? baseMedia.fanart,
            downloadClearlogo: filmMedia?.logo ?? film?.downloadClearlogo ?? taskMedia?.logo ?? task?.downloadClearlogo ?? baseMedia.logo,
            downloadEpisodeThumb: film?.downloadEpisodeThumb ?? task?.downloadEpisodeThumb ?? global.episodeThumb,
            seasonPoster: film?.seasonPoster ?? task?.seasonPoster ?? global.seasonPoster,
            episodeNfo: film?.episodeNfo ?? task?.episodeNfo ?? global.episodeNfo,
            sourceLayer: sourceLayer
        )
    }

    /// 仅更新仍可编辑的作品操作。读取旧计划时仍支持其任务策略。
    public static func applyOverrides(to plan: ScrapePlan, global: DefaultPolicies, groupIds: Set<String>? = nil,
                                      replanOrganization: Bool = true) -> ScrapePlan {
        var out = plan
        let reserved = Set(plan.submittedActionIds ?? [])
        let fullFileSeparator = plan.policySnapshot?.fullFileSeparator == true
        let suffixes = replanOrganization ? SeriesMerger.separateSuffixes(in: plan) : [:]
        // 本循环只就地改写，级联关闭也保留操作的数量和顺序。分集素材在循环结束后统一追加。
        let indices = Dictionary(grouping: plan.actions.indices, by: { plan.actions[$0].groupId })
        for gIdx in out.groups.indices {
            let group = out.groups[gIdx]
            guard groupIds?.contains(group.id) ?? true else { continue }
            guard group.kind == "movie" || group.kind == "tv" || group.kind == "collection" else { continue }
            let isTv = group.kind == "tv"
            let isCollection = group.kind == "collection"
            let eff = resolve(isTv: isTv, global: global, task: out.taskPolicy, film: group.policyOverride)
            let fileOpts = eff.naming.fileOptions()
            let positions = indices[group.id] ?? []
            let local = positions.map { out.actions[$0] }
            let retained: Set<String> = group.episodeResolution == nil ? [] : Set(local.compactMap { $0.duplicateEvidence?.candidate.fileId })
            let titles = eff.naming.titles(for: group)
            let wasSelected = groupIds == nil || (!group.confirmRequired && positions.contains { index in
                let action = plan.actions[index]
                return action.selected && action.op != "delete" && action.kind != "cleanup"
                    && PlanSelection.executable(action) && !reserved.contains(action.id)
            })

            let hasCollectionMkdir = replanOrganization && local.contains(where: {
                $0.op == "mkdir" && $0.mediaKind == "collection"
            })
            let targetFolder: String = {
                guard replanOrganization else { return group.folderName }
                if local.contains(where: { $0.archiveVideoId != nil }) {
                    return group.folderName
                }
                if group.standaloneSeason != nil {
                    return local.first {
                        $0.op == "rename" && $0.kind == "folder"
                            && $0.fileId == group.folderId && $0.season != nil && eff.seasonFolders
                    }?.newName ?? group.folderName
                }
                if isCollection {
                    // 合卡保留了第一部的目录，逐部归档时不能把它重命名为合集。
                    if group.collectionId != nil && !hasCollectionMkdir {
                        return local.first {
                            $0.kind == "folder" && $0.op == "rename"
                                && $0.fileId == group.folderId && $0.mediaKind == "movie"
                        }?.newName ?? group.folderName
                    }
                    let cid = group.collectionId ?? group.tmdbId ?? 0
                    return cid > 0
                        ? MediaParser.buildCollectionName(name: group.title, collectionId: cid, appendTag: eff.naming.folderTmdbEnabled)
                        : group.title
                }
                let base = StandardNaming.folderName(title: titles.folder, year: group.year, tmdbId: group.tmdbId, prefs: eff.naming, installment: group.folderInstallment)
                return base + (eff.mergeTvSeries ? "" : suffixes[group.id] ?? "")
            }()
            if replanOrganization {
                let moveFiles = isTv && local.contains { $0.protectsSourceTree }
                out.groups[gIdx].folderNewName = (!moveFiles && eff.organizeEnabled && eff.renameFolders && targetFolder != group.folderName) ? targetFolder : nil
            }

            // 重算命名策略时也要沿用扫描时的差异后缀，否则原本能区分的版本会重新撞名。
            var videoTargets: [String: PlanAction] = [:]
            var disabledMkdirIds: [String] = []
            var disabledSeasonIds: [String] = []
            for aIdx in positions where !out.actions[aIdx].done && !reserved.contains(out.actions[aIdx].id) {
                let act = out.actions[aIdx]
                if group.episodeResolution?.permits(act) == false ||
                    (act.kind == "file" && act.fileId.map(retained.contains) == true) {
                    out.actions[aIdx].enabled = false
                    out.actions[aIdx].selected = false
                    continue
                }
                let maySelect = wasSelected && (groupIds == nil || (!act.enabled || act.selected))
                if act.op == "artwork" {
                    let enabled = eff.allowsArtwork(act)
                    out.actions[aIdx].enabled = enabled
                    out.actions[aIdx].selected = enabled && maySelect
                    if var scan = act.artworkScanState, act.artworkRenderConfig == nil {
                        if scan.alreadyPresent && !eff.fullScrape && act.enabled {
                            scan.selectionBeforeSkipping = act.selected
                        } else if enabled, let selection = scan.selectionBeforeSkipping {
                            out.actions[aIdx].selected = maySelect && selection
                            scan.selectionBeforeSkipping = nil
                        }
                        out.actions[aIdx].artworkScanState = scan
                        out.actions[aIdx].replaceExisting = eff.fullScrape
                    } else if !eff.fullScrape && act.artworkRenderConfig == nil {
                        out.actions[aIdx].replaceExisting = false
                    }
                    continue
                }
                guard replanOrganization else { continue }
                if act.kind == "file" && act.op == "skip" {
                    videoTargets[act.newName.lowercased()] = act
                }
                if hasCollectionMkdir && act.op == "mkdir" && act.mediaKind == "collection" {
                    // 合集目录与首部的单片目录是两项不同操作。
                    if isCollection { out.actions[aIdx].newName = targetFolder }
                    let enableFolder = eff.organizeEnabled && eff.mergeMovieSeries
                    out.actions[aIdx].enabled = enableFolder
                    out.actions[aIdx].selected = enableFolder && maySelect
                    if !enableFolder { disabledMkdirIds.append(act.id) }
                } else if act.op == "rename" && act.kind == "folder" {
                    if act.fileId == group.folderId && act.season == nil && !isCollection {
                        out.actions[aIdx].newName = targetFolder
                    }
                    let enableFolder = eff.organizeEnabled && eff.renameFolders && (act.season == nil || eff.seasonFolders)
                    out.actions[aIdx].enabled = enableFolder
                    out.actions[aIdx].selected = enableFolder && maySelect
                    if act.season != nil && !enableFolder { disabledSeasonIds.append(act.id) }
                } else if act.isMovieCollectionMemberMove {
                    out.actions[aIdx].enabled = eff.organizeEnabled && eff.mergeMovieSeries
                    out.actions[aIdx].selected = eff.organizeEnabled && eff.mergeMovieSeries && maySelect
                    if !isCollection, act.fileId == group.folderId {
                        out.actions[aIdx].newName = eff.renameFolders ? targetFolder : group.folderName
                    }
                } else if act.op == "move" && act.archiveVideoId != nil {
                    out.actions[aIdx].enabled = eff.organizeEnabled
                    out.actions[aIdx].selected = eff.organizeEnabled && maySelect
                } else if isTv && (act.season != nil || act.protectsSourceTree) && act.kind != AdaptiveDirectoryPlanner.kindAdaptiveMove && ((act.op == "mkdir" && act.kind == "folder") || (act.op == "move" && act.kind != "folder")) {
                    let enableSeason = eff.organizeEnabled && eff.seasonFolders
                    out.actions[aIdx].enabled = enableSeason
                    out.actions[aIdx].selected = enableSeason && maySelect
                    if !enableSeason { disabledSeasonIds.append(act.id) }
                } else if act.op == "rename" && act.kind == "file" {
                    if !isCollection {
                        let (oldStem, ext) = MediaParser.splitNameExt(act.oldName)
                        let recomputed: String
                        if isTv {
                            let pm = MediaParser.parse(act.oldName, folderHint: group.folderName)
                            let version = act.fileId.flatMap { group.episodeResolution?.labels[$0] }
                            recomputed = StandardNaming.episodeFileBase(
                                title: titles.file,
                                season: act.season ?? pm.season ?? 1,
                                episode: act.episode ?? pm.episode ?? 1,
                                episodeEnd: pm.episodeEnd,
                                tmdbId: group.tmdbId,
                                fileStem: oldStem,
                                releaseDirName: group.folderName,
                                options: fileOpts,
                                year: group.year,
                                fullFileSeparator: fullFileSeparator
                            ) + (version.map { " - " + $0 } ?? "") + ext
                        } else {
                            recomputed = StandardNaming.movieFileBase(
                                title: titles.file,
                                year: group.year,
                                tmdbId: group.tmdbId,
                                fileStem: oldStem,
                                releaseDirName: group.folderName,
                                options: fileOpts,
                                fullFileSeparator: fullFileSeparator
                            ) + ext
                        }
                        if let prior = videoTargets[recomputed.lowercased()], let media = act.tmdbId {
                            let base = MediaParser.splitNameExt(recomputed).stem
                            let distinct = PreviewVersions.distinctBase(base, ext: ext, original: act.oldName,
                                folder: group.folderName, media: media, actions: [prior])
                            let separate = isTv && prior.parentId != act.parentId && distinct == base &&
                                MediaParser.splitNameExt(act.newName).stem.hasSuffix(" - 版本 2")
                            out.actions[aIdx].newName = distinct + (separate ? " - 版本 2" : "") + ext
                        } else {
                            out.actions[aIdx].newName = recomputed
                        }
                        videoTargets[out.actions[aIdx].newName.lowercased()] = out.actions[aIdx]
                    }
                    let enableFile = eff.organizeEnabled && eff.renameFiles
                    out.actions[aIdx].enabled = enableFile
                    out.actions[aIdx].selected = enableFile && maySelect
                }
            }
            let cascadeDisable = disabledMkdirIds + disabledSeasonIds
            if !cascadeDisable.isEmpty {
                out = PlanSelection.setEnabled(plan: out, ids: cascadeDisable, enabled: false)
            }
        }
        return EpisodeAssets.applyingPolicies(to: out, global: global, groupIds: groupIds)
    }
}

public struct NfoFieldSelection: Codable, Hashable, Sendable {
    public var title: Bool = true
    public var originalTitle: Bool = true
    public var year: Bool = true
    public var rating: Bool = true
    public var plot: Bool = true
    public var aired: Bool = true
    public var tmdbId: Bool = true
    public var season: Bool = true
    public var episode: Bool = true

    public init() {}
}

public enum NfoFields {
    /// 根据用户勾选的 NFO 字段精细过滤 XML 标签（对标 Android NfoFields.filter）。
    public static func filter(xml: String, selection: NfoFieldSelection) -> String {
        var out = xml
        let rules: [(Bool, String)] = [
            (selection.title, "title"),
            (selection.originalTitle, "originaltitle"),
            (selection.year, "year"),
            (selection.rating, "rating"),
            (selection.plot, "plot"),
            (selection.aired, "aired"),
            (selection.aired, "premiered"),
            (selection.tmdbId, "tmdbid"),
            (selection.season, "season"),
            (selection.episode, "episode"),
        ]
        for (keep, tag) in rules where !keep {
            if let rx = try? NSRegularExpression(pattern: #"\s*<\#(tag)>[\s\S]*?</\#(tag)>"#) {
                let r = NSRange(out.startIndex..<out.endIndex, in: out)
                out = rx.stringByReplacingMatches(in: out, range: r, withTemplate: "")
            }
        }
        return out
    }
}

// 命名翻译随计划保存，改策略或离线重算时不改变识别页标题。
protocol NamingTitleSource {
    var title: String { get }
    var originalTitle: String? { get }
    var originalLanguage: String? { get }
    var titleTranslations: [String: String]? { get }
}

extension PlanGroup: NamingTitleSource {}

extension MatchInfo: NamingTitleSource {
    var namingPrefs: MediaNamingPrefs? {
        kind == "tv" ? StandardNaming.scopedTvPrefs : StandardNaming.scopedMoviePrefs
    }

    var fileTitle: String { namingPrefs?.titles(for: self).file ?? title }
    var folderTitle: String { namingPrefs?.titles(for: self).folder ?? title }
}

extension MediaNamingPrefs {
    func titles(for source: some NamingTitleSource) -> (file: String, folder: String) {
        let original = source.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let zh = source.titleTranslations?["zh"] ?? source.title
        let en = source.titleTranslations?["en"] ?? (source.originalLanguage == "en" ? original : "")
        let file = resolveTitle(lang: fileLanguage, zh: zh, en: en, orig: original)
        let folder = folderMatchFileName ? file : resolveTitle(lang: folderLanguage, zh: zh, en: en, orig: original)
        return (file, folder)
    }
}
