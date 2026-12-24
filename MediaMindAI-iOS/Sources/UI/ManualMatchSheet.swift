import SwiftUI
import UIKit

/// 文件按原计划的作用域传递，展示名称不作为重规划的标识。
struct MatchTargetGroup: Identifiable, Sendable {
    struct FileItem: Identifiable, Sendable {
        let id: String
        let name: String
    }

    let id: String
    let folderPath: String
    let folderName: String
    let files: [FileItem]
    let kind: String
    let fallbackTitle: String
    let suggestedSeason: Int?
    let multipleSeasons: Bool
    let suggestedEpisode: Int?

    static func readSources(_ groups: [Self]) async -> [String: ManualMatchFacts] {
        var result: [String: ManualMatchFacts] = [:]
        for group in groups {
            if Task.isCancelled { break }
            result[group.id] = ManualMatchFacts(folder: group.folderName, files: group.files.map(\.name),
                                                sourceKind: group.kind)
        }
        return result
    }
}

private struct GroupInputState {
    var season = ""
    var episode = ""
    var seriesIndex = ""
    var year = ""
}

private enum MatchInk {
    static let panel = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
        ? .secondarySystemBackground : UIColor(red: 0.957, green: 0.949, blue: 0.941, alpha: 1) })
    static let green = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
        ? .systemGreen : UIColor(red: 0.10, green: 0.42, blue: 0.22, alpha: 1) })
    static let orange = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
        ? .systemOrange : UIColor(red: 168/255, green: 84/255, blue: 16/255, alpha: 1) })
    static let warningPanel = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.20, green: 0.14, blue: 0.08, alpha: 1)
        : UIColor(red: 253/255, green: 243/255, blue: 232/255, alpha: 1) })
}

struct ManualMatchSheet: View {
    let targets: [MatchTargetGroup]
    let scoped: Bool
    @Binding var applying: Bool
    @Binding var applyError: String?
    let onApply: (MatchInfo, [GroupMatchOverride]) -> Void

    @Environment(\.dismiss) private var dismiss
    @ReduceDecorativeMotion private var reduceMotion
    @State private var facts: [String: ManualMatchFacts] = [:]
    @State private var query = ""
    @State private var kind = "movie"
    @State private var year = ""
    @State private var busy = false
    @State private var lookupMessage: String?
    @State private var searched = false
    @State private var results: [MatchInfo] = []
    @State private var selected: MatchInfo?
    @State private var groupInputs: [String: GroupInputState] = [:]
    @State private var fileSeriesInputs: [String: String] = [:]
    @State private var seasons: [ManualSeason] = []
    @State private var loadingSeasons = false
    @State private var seasonRequest = UUID()
    @State private var inspecting: MatchTargetGroup?
    @State private var confirmingTypeChange = false
    private enum SearchField: Hashable { case title, year }
    @FocusState private var editing: SearchField?

    init(targets: [MatchTargetGroup], scoped: Bool, applying: Binding<Bool>, applyError: Binding<String?>,
         onApply: @escaping (MatchInfo, [GroupMatchOverride]) -> Void) {
        self.targets = targets
        self.scoped = scoped
        _applying = applying
        _applyError = applyError
        self.onApply = onApply
    }

    private var typeConflict: String? {
        guard let selected else { return nil }
        for group in targets {
            if let source = facts[group.id],
               let reason = ManualMatchCheck.typeConflict(source: source, candidate: selected) {
                return reason
            }
        }
        return nil
    }

    private var singleFile: Bool { targets.count == 1 && targets.first?.files.count == 1 }
    private var firstFacts: ManualMatchFacts? { targets.first.flatMap { facts[$0.id] } }
    private var isTV: Bool { kind == "tv" }
    private var sourceYear: Int? { firstFacts?.year }
    private var canSearch: Bool {
        !busy && !applying && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (year.isEmpty || year.count == 4)
    }

    private func usesSeason(_ group: MatchTargetGroup) -> Bool {
        !group.files.isEmpty && !group.multipleSeasons && facts[group.id]?.mixed != true
    }

    private var validInputs: Bool {
        guard selected != nil, !busy, !loadingSeasons, !applying else { return false }
        return targets.allSatisfy { group in
            let input = groupInputs[group.id] ?? GroupInputState()
            if isTV {
                if usesSeason(group) {
                    if facts[group.id]?.inferredFromNumbers == true && input.season.isEmpty { return false }
                    if !seasons.isEmpty && !seasons.contains(where: { $0.number == Int(input.season) }) { return false }
                    if !input.season.isEmpty && !(0...99).contains(Int(input.season) ?? -1) { return false }
                }
                return !singleFile || input.episode.isEmpty || (Int(input.episode) ?? 0) > 0
            }
            return (input.year.isEmpty || input.year.count == 4)
                && (input.seriesIndex.isEmpty || (Int(input.seriesIndex) ?? 0) > 0)
                && group.files.allSatisfy { file in
                    let text = fileSeriesInputs[file.id] ?? ""
                    return text.isEmpty || (Int(text) ?? 0) > 0
                }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if facts.isEmpty {
                        ProgressView("正在读取来源信息…").frame(maxWidth: .infinity)
                    } else {
                        ForEach(targets) { group in
                            if let source = facts[group.id] { sourceCard(group, source) }
                        }
                        searchControls
                        searchResults
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom, spacing: 0) { footer }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("修正匹配信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.foregroundStyle(MatchInk.orange).disabled(applying)
                }
            }
            .onChange(of: query) { _, _ in clearSearchResults() }
            .onChange(of: year) { _, _ in clearSearchResults() }
            .alert("来源与所选作品类型不同", isPresented: $confirmingTypeChange) {
                Button("返回核对", role: .cancel) {}
                Button("仍然匹配") { confirmSelection() }
            } message: {
                Text((typeConflict ?? "") + "确定要按当前选择重新规划吗？")
            }
            .task { await prepare() }
            .viewRequest($busy, perform: runSearch)
            .task(id: seasonRequest) { await loadSeasons() }
            .sheet(item: $inspecting) { group in originalFiles(group) }
        }
    }

    private func sourceCard(_ group: MatchTargetGroup, _ source: ManualMatchFacts) -> some View {
        let title = source.title.isEmpty ? "片名未知" : source.title
        let sourceIsTV = source.kind.map { $0 == "tv" } ?? isTV
        let amount = sourceIsTV && !source.episodes.isEmpty && !source.mixed
            ? "共 \(source.episodes.count) 集" : "\(source.fileCount) 个文件"
        return VStack(alignment: .leading, spacing: 4) {
            Text("要匹配的文件").font(.caption).foregroundStyle(.secondary)
            Text([title, source.episodeLabel].compactMap { $0 }.joined(separator: " · "))
                .font(.callout.weight(.semibold)).lineLimit(2)
            Text("来源年份 \(source.year.map(String.init) ?? "未知") · \(amount)")
                .font(.footnote).foregroundStyle(.secondary)
            Button { editing = nil; inspecting = group } label: {
                HStack(spacing: 5) {
                    Text(sourceIsTV ? "查看原目录" : "查看原文件名")
                    Image(systemName: "chevron.right").font(.caption.bold())
                }
                .font(.footnote.weight(.medium)).foregroundStyle(MatchInk.orange)
            }
            .buttonStyle(.plain).disabled(applying)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(MatchInk.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private func originalFiles(_ group: MatchTargetGroup) -> some View {
        NavigationStack {
            List {
                Section("原目录") {
                    Text(verbatim: group.folderPath.isEmpty ? "未记录目录" : group.folderPath)
                }
                Section("原文件名 · \(group.files.count) 个文件") {
                    ForEach(group.files) { file in
                        Text(verbatim: file.name.isEmpty ? "未记录原文件名" : file.name)
                    }
                }
            }
            .textSelection(.enabled)
            .navigationTitle("来源信息").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { inspecting = nil } }
            }
        }
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            SettingSegments("类型", selection: Binding(get: { kind }, set: switchKind), values: ["tv", "movie"]) {
                $0 == "tv" ? "剧集 / 综艺" : "电影"
            }
            .disabled(busy || applying)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    titleField.frame(minWidth: 100)
                    yearField.frame(width: isTV ? 94 : 80)
                    searchButton
                }
                VStack(spacing: 8) {
                    titleField
                    HStack(spacing: 8) { yearField; searchButton }
                }
            }
            Text(searchHint).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var searchHint: String {
        if !year.isEmpty && year.count != 4 { return "请输入四位年份，或清空年份搜索" }
        if isTV, firstFacts?.inferredFromNumbers == true { return "搜索词取自目录名，文件开头的连续数字作为集号" }
        if isTV { return "已自动去掉季号和发布站点信息" }
        return sourceYear == nil ? "已自动去掉发布站点信息" : "已自动去掉发布站点信息，年份取自来源文件"
    }

    private var titleField: some View {
        TextField("片名或作品编号", text: $query)
            .focused($editing, equals: .title).submitLabel(.search)
            .onSubmit { startSearch() }
            .modifier(MatchFieldStyle()).disabled(busy || applying)
    }

    private var yearField: some View {
        TextField(isTV ? "首播年份" : "上映年份", text: numeric($year, limit: 4))
            .accessibilityLabel(isTV ? "首播年份" : "上映年份")
            .keyboardType(.numberPad).focused($editing, equals: .year)
            .modifier(MatchFieldStyle()).disabled(busy || applying)
    }

    private var searchButton: some View {
        Button(action: startSearch) {
            HStack(spacing: 6) {
                if busy { ProgressView().tint(.black) }
                else { Image(systemName: "magnifyingglass") }
                Text("搜索")
            }
            .font(.subheadline.bold()).fixedSize()
            .padding(.horizontal, 15).frame(minHeight: 44)
            .foregroundStyle(.black).background(MMTheme.actionOrange, in: Capsule())
        }
        .buttonStyle(.plain).disabled(!canSearch).opacity(canSearch || busy ? 1 : 0.45)
    }

    @ViewBuilder private var searchResults: some View {
        if !results.isEmpty {
            Text("搜索结果（TMDB），请选择").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                .padding(.top, 4)
            ForEach(results, id: \.id) { hit in
                resultRow(hit)
                if (isTV || results.count > 2) && selected?.id == hit.id { correction(hit) }
            }
            if !isTV, results.count <= 2, let selected { correction(selected) }
        } else if busy {
            ProgressView("正在搜索 TMDB…").frame(maxWidth: .infinity).padding(.vertical)
        } else {
            Text(lookupMessage ?? (searched ? "没有找到匹配结果，请核对片名、类型或编号。" : "支持片名、TMDB 数字编号、IMDb 的 tt 编号或 tvdb-编号。"))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func resultRow(_ info: MatchInfo) -> some View {
        let picked = selected?.id == info.id
        let release = info.year.isEmpty ? "年份未知" : info.year
        return Button {
            guard !picked else { return }
            AppHaptics.selectionChanged()
            select(info)
        } label: {
            HStack(spacing: 12) {
                poster(info, width: 52, height: 72)
                VStack(alignment: .leading, spacing: 4) {
                    Text(info.title).font(.callout.bold()).foregroundStyle(.primary)
                    Text("\(isTV ? "剧集 · 首播" : "电影 · 上映") \(release) · TMDB \(String(info.id))")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if isTV {
                        if !info.overview.isEmpty {
                            Text(info.overview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    } else { movieYearBadge(info) }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                if isTV {
                    SelectionCircleMark(selected: picked).font(.title3)
                } else {
                    Image(systemName: picked ? "circle.inset.filled" : "circle")
                        .font(.title3).foregroundStyle(picked ? MMTheme.accent : .secondary)
                }
            }
            .padding(12)
            .background(picked ? MMTheme.accent.opacity(0.10) : Color(uiColor: .systemBackground),
                        in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16)
                .strokeBorder(picked ? MMTheme.accent : Color(uiColor: .separator).opacity(0.5), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(picked ? .isSelected : [])
        .disabled(applying || busy)
    }

    private func movieYearBadge(_ hit: MatchInfo) -> some View {
        let known = sourceYear != nil && Int(hit.year) != nil
        let same = known && Int(hit.year) == sourceYear
        let color: Color = !known ? .secondary : (same ? MatchInk.green : MatchInk.orange)
        let label = !known ? "年份待核实" : (same ? "年份一致" : "年份不符 · 来源 \(sourceYear.map(String.init) ?? "")")
        return Text(label).font(.caption).foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 2).background(color.opacity(0.12), in: Capsule())
    }

    private func poster(_ hit: MatchInfo, width: CGFloat, height: CGFloat) -> some View {
        TmdbImageView(url: hit.posterPath.flatMap { AppSettings.shared.imageUrl(path: $0, size: "w185") },
                      placeholderSystemName: hit.kind == "tv" ? "tv" : "film", allowRetry: false,
                      fadeOnLoad: true, cardThumbnail: true)
            .id(hit.posterPath ?? "\(hit.kind)-\(hit.id)")
            .frame(width: width, height: height).clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func correction(_ hit: MatchInfo) -> some View {
        if isTV && loadingSeasons {
            ProgressView("正在读取 TMDB 分季信息…").frame(maxWidth: .infinity)
        } else {
            if isTV && seasons.isEmpty {
                HStack {
                    Text("暂未取得 TMDB 分季信息，可手动填写季号。")
                    Spacer()
                    Button("重试") { loadingSeasons = true; seasonRequest = UUID() }.disabled(applying)
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(targets) { group in
                if let source = facts[group.id] {
                    if targets.count > 1 {
                        Text(source.title + (source.episodeLabel.map { " · " + $0 } ?? ""))
                            .font(.subheadline.bold()).padding(.top, 6)
                    }
                    if isTV {
                        if usesSeason(group) {
                            seasonPicker(group)
                            if source.inferredFromNumbers, let number = Int(groupInputs[group.id]?.season ?? "") {
                                let range = String(format: "S%02dE01 – S%02dE%02d", number, number, source.episodes.count)
                                Text(group.kind == "movie" ? "确认后将替换原电影计划，按 \(range) 整理。" : "确认后按 \(range) 整理。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        } else if group.multipleSeasons || source.mixed {
                            Text("包含多季，保留各文件的季号。如需改季，请从对应季进入手动识别。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    MatchComparisonView(check: ManualMatchCheck(source: source, candidate: hit,
                        selectedSeason: seasons.first { $0.number == Int(groupInputs[group.id]?.season ?? "") }))
                    if isTV && singleFile {
                        DisclosureGroup("修正集号") {
                            TextField("集号留空时按原文件名识别", text: numeric(input(group, \.episode), limit: 5))
                                .modifier(MatchFieldStyle()).keyboardType(.numberPad)
                        }
                        .font(.footnote)
                    } else if !isTV && scoped {
                        movieOptions(group)
                    }
                }
            }
            .disabled(applying)
        }
    }

    private func input(_ group: MatchTargetGroup, _ path: WritableKeyPath<GroupInputState, String>) -> Binding<String> {
        Binding(get: { groupInputs[group.id]?[keyPath: path] ?? "" },
                set: { groupInputs[group.id, default: GroupInputState()][keyPath: path] = $0; applyError = nil })
    }

    private func numeric(_ text: Binding<String>, limit: Int) -> Binding<String> {
        Binding(get: { text.wrappedValue }, set: { text.wrappedValue = String($0.filter(\.isNumber).prefix(limit)) })
    }

    private func seasonPicker(_ group: MatchTargetGroup) -> some View {
        let binding = input(group, \.season)
        let current = Int(binding.wrappedValue)
        return VStack(alignment: .leading, spacing: 9) {
            Text("对应第几季").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
            if seasons.isEmpty {
                TextField("季号（0 为特别篇）", text: numeric(binding, limit: 2))
                    .keyboardType(.numberPad).modifier(MatchFieldStyle())
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(seasons) { season in
                                let picked = current == season.number
                                Button {
                                    guard !picked else { return }
                                    AppHaptics.selectionChanged()
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                        binding.wrappedValue = String(season.number)
                                    }
                                } label: {
                                    Text(season.label).font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 16).frame(minHeight: 42)
                                        .foregroundStyle(picked ? Color.black : Color.primary)
                                        .background(picked ? MMTheme.actionOrange : MatchInk.panel, in: Capsule())
                                }
                                .buttonStyle(.plain).id(season.number)
                                .accessibilityAddTraits(picked ? .isSelected : [])
                            }
                        }
                    }
                    .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
                }
                if current == nil {
                    Text("请从 TMDB 返回的季中选择。").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.top, 4)
    }

    private func movieOptions(_ group: MatchTargetGroup) -> some View {
        DisclosureGroup("系列电影分配（选填）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TextField("整组第几部", text: numeric(input(group, \.seriesIndex), limit: 2))
                    TextField("指定年份", text: numeric(input(group, \.year), limit: 4))
                }
                if group.files.count > 1 {
                    Text("留空自动匹配，或为每个文件指定系列序号。").foregroundStyle(.secondary)
                    ForEach(group.files) { file in
                        HStack {
                            Text(verbatim: file.name).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                            TextField("第几部", text: numeric(Binding(
                                get: { fileSeriesInputs[file.id] ?? "" },
                                set: { fileSeriesInputs[file.id] = $0; applyError = nil }
                            ), limit: 2))
                                .frame(width: 82)
                        }
                    }
                }
            }
            .textFieldStyle(.roundedBorder).keyboardType(.numberPad)
        }
        .font(.footnote)
    }

    private var confirmTitle: String {
        if applying { return "重新规划中…" }
        guard let selected else { return "请选择匹配结果" }
        let prefix = "确认匹配：" + selected.title
        if !isTV { return selected.year.isEmpty ? prefix : prefix + " (\(selected.year))" }
        let picks = Set(targets.compactMap { Int(groupInputs[$0.id]?.season ?? "") })
        if picks.count == 1, let number = picks.first, targets.allSatisfy({ usesSeason($0) }) {
            return prefix + (number == 0 ? " · 特别篇" : " · 第 \(number) 季")
        }
        if targets.count > 1 { return prefix + " · \(targets.count) 组" }
        return prefix
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if let applyError, !applyError.isEmpty {
                Text(applyError).font(.footnote).foregroundStyle(.red)
            }
            HStack(spacing: 12) {
                if let selected { poster(selected, width: 40, height: 56) }
                Button {
                    editing = nil
                    if typeConflict != nil { confirmingTypeChange = true }
                    else { confirmSelection() }
                } label: {
                    Text(confirmTitle).font(.body.bold()).multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .foregroundStyle(validInputs ? Color.black : .secondary)
                        .background(validInputs ? MMTheme.actionOrange : MatchInk.panel, in: Capsule())
                }
                .buttonStyle(.plain).disabled(!validInputs)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(Color(uiColor: .systemBackground))
    }

    private func prepare() async {
        guard facts.isEmpty else { return }
        let loaded = await MatchTargetGroup.readSources(targets)
        guard !Task.isCancelled, let first = targets.first, let source = loaded[first.id] else { return }
        facts = loaded
        query = source.title.isEmpty ? ManualMatchFacts.cleanTitle(first.fallbackTitle, season: source.season) : source.title
        kind = (source.kind ?? first.kind) == "tv" ? "tv" : "movie"
        year = isTV ? "" : (source.year.map(String.init) ?? "")
        for group in targets {
            let episode = singleFile ? group.suggestedEpisode : nil
            groupInputs[group.id] = GroupInputState(episode: episode.map(String.init) ?? "")
        }
    }

    private func switchKind(_ newValue: String) {
        guard kind != newValue else { return }
        kind = newValue
        year = isTV ? "" : (sourceYear.map(String.init) ?? "")
        clearSearchResults()
    }

    private func clearSearchResults() {
        selected = nil
        seasons = []
        loadingSeasons = false
        seasonRequest = UUID()
        results = []
        lookupMessage = nil
        applyError = nil
        searched = false
    }

    private func startSearch() {
        guard canSearch else { return }
        editing = nil
        clearSearchResults()
        busy = true
    }

    private func select(_ hit: MatchInfo) {
        selected = hit
        seasons = []
        applyError = nil
        loadingSeasons = hit.kind == "tv"
        seasonRequest = UUID()
    }

    private func loadSeasons() async {
        guard let hit = selected, hit.kind == "tv", loadingSeasons else { return }
        let request = seasonRequest
        let response = await TmdbClient.shared.manualSeasons(showID: hit.id) ?? []
        guard !Task.isCancelled, seasonRequest == request, selected?.id == hit.id, isTV else { return }
        seasons = response
        for group in targets {
            let choice = usesSeason(group) ? facts[group.id]?.preferredSeason(in: response, suggested: group.suggestedSeason, show: hit) : nil
            groupInputs[group.id, default: GroupInputState()].season = choice.map(String.init) ?? ""
        }
        loadingSeasons = false
    }

    @MainActor
    private func runSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !applying else { return }
        lookupMessage = nil
        selected = nil
        results = []
        defer { if !Task.isCancelled { searched = true } }

        if let externalID = ManualExternalID(query: trimmed) {
            let match = await externalID.match(kind: kind, client: .shared)
            guard !Task.isCancelled else { return }
            guard let hit = match else {
                lookupMessage = "未查到此编号对应的作品，请核对编号或稍后重试。"
                return
            }
            guard hit.kind == kind else {
                let category = hit.kind == "tv" ? "剧集 / 综艺" : "电影"
                lookupMessage = "此编号对应《\(hit.title)》，请切换到「\(category)」后搜索。"
                return
            }
            results = [hit]
            select(hit)
            return
        }

        // 支持直接输入纯数字或 tmdb-12345 精确反查
        let lower = trimmed.lowercased()
        let directIdStr: String?
        if lower.hasPrefix("tmdb-") || lower.hasPrefix("tmdb:") || lower.hasPrefix("tmdb=") {
            directIdStr = String(lower.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        } else if trimmed.allSatisfy(\.isNumber) && trimmed.count >= 2 {
            directIdStr = trimmed
        } else {
            directIdStr = nil
        }

        if let idStr = directIdStr, let tmdbId = Int(idStr), tmdbId > 0 {
            let hit = (kind == "tv") ? await TmdbClient.shared.tvDetails(id: tmdbId) : await TmdbClient.shared.movieDetails(id: tmdbId)
            guard !Task.isCancelled else { return }
            if let hit {
                results = [hit]
                select(hit)
                return
            }
        }

        let yearInt = year.count == 4 ? Int(year) : nil
        let matches = (kind == "tv")
            ? await TmdbClient.shared.searchTv(query: trimmed, year: yearInt)
            : await TmdbClient.shared.searchMovie(query: trimmed, year: yearInt)
        guard !Task.isCancelled else { return }
        if isTV, let source = firstFacts, let chapter = source.chapter, trimmed == source.title,
           !matches.contains(where: { InstallmentHint.key($0.title) == InstallmentHint.key(chapter.specialTitle) }) {
            let extra = await TmdbClient.shared.searchTv(query: chapter.specialTitle, year: yearInt)
            guard !Task.isCancelled else { return }
            results = matches + extra.filter { hit in
                InstallmentHint.key(hit.title) == InstallmentHint.key(chapter.specialTitle) && !matches.contains { $0.id == hit.id }
            }
        } else {
            results = isTV ? matches : (firstFacts?.rankedMovies(matches) ?? matches)
        }
        if results.count == 1, let only = results.first { select(only) }
    }

    private func confirmSelection() {
        guard validInputs, let chosen = selected else { return }
        let overrides = targets.compactMap { group -> GroupMatchOverride? in
            let input = groupInputs[group.id] ?? GroupInputState()
            let season = isTV && usesSeason(group) ? Int(input.season) : nil
            let episode = isTV && singleFile ? Int(input.episode) : nil
            // 整部重识别保留目录、策略和归档，仅明确改季或改集时切到文件级重规划。
            let changedSeason = season != nil && (season != group.suggestedSeason || season != facts[group.id]?.season)
            let changedEpisode = episode != nil && episode != group.suggestedEpisode
            guard scoped || changedSeason || changedEpisode else { return nil }
            var fileMap: [String: Int] = [:]
            if !isTV {
                for file in group.files { fileMap[file.id] = Int(fileSeriesInputs[file.id] ?? "") }
            }
            return GroupMatchOverride(key: group.id, actionIds: group.files.map(\.id),
                                      season: season, episode: episode, year: isTV ? "" : input.year,
                                      seriesIndex: isTV ? nil : Int(input.seriesIndex), fileSeriesIndices: fileMap)
        }
        onApply(chosen, overrides)
    }
}

private struct MatchFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.subheadline).padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(uiColor: .separator).opacity(0.65)))
    }
}

private struct MatchComparisonView: View {
    let check: ManualMatchCheck
    @Environment(\.dynamicTypeSize) private var dynamicType

    private var typeConflict: Bool { check.rows.contains(where: \.typeConflict) }

    private var panel: Color {
        if typeConflict { return Color.red.opacity(0.09) }
        if check.differenceCount > 0 { return MatchInk.warningPanel }
        return check.consistent ? MatchInk.green.opacity(0.09) : MatchInk.panel
    }

    private var headingColor: Color {
        if typeConflict { return .red }
        if check.differenceCount > 0 { return MatchInk.orange }
        return check.consistent ? MatchInk.green : .primary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(check.heading, systemImage: check.consistent ? "checkmark" : "info.circle")
                .font(.footnote.bold()).foregroundStyle(headingColor)
            ForEach(check.rows) { row in
                comparisonRow(row)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private func comparisonRow(_ row: ManualMatchCheck.Row) -> some View {
        let warning = row.reason != nil
        let ink: Color = row.typeConflict ? .red : (warning ? MatchInk.orange : .primary)
        let layout = dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                layout {
                    Text(row.id).fontWeight(.regular).frame(minWidth: 40, alignment: .leading)
                    Text("来源 \(row.source ?? "未知")").frame(maxWidth: .infinity, alignment: .leading)
                    Text("TMDB \(row.remote ?? "未知")").frame(maxWidth: .infinity, alignment: .leading)
                }
                if warning {
                    Image(systemName: "exclamationmark.triangle.fill").font(.caption).accessibilityHidden(true)
                }
            }
            .font(.footnote.weight(warning ? .bold : .regular))
            if let reason = row.reason {
                Text(reason).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(ink)
        .accessibilityElement(children: .combine)
    }
}

struct ManualMatchSourceView: View {
    let group: PlanGroup
    let actions: [PlanAction]
    let source: @Sendable () -> ManualMatchSource
    @State private var evidence: ManualMatchEvidence?
    @State private var showingFiles = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private struct Input: Equatable {
        let group: PlanGroup
        let actions: [PlanAction]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let evidence {
                VStack(spacing: 8) {
                    ForEach(evidence.rows, id: \.label) { row in
                        let layout = typeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                        layout {
                            Text("\(row.label) · \(row.origin)")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: row.value ?? "待确认")
                                .fontWeight(.semibold)
                                .foregroundStyle(row.value == nil ? MMTheme.accent : Color.primary)
                                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .combine)
                    }
                }
                .font(.footnote)
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))

                ForEach(evidence.notes, id: \.text) { row in
                    Text(verbatim: row.text)
                        .font(.caption)
                        .foregroundStyle(row.differs ? MMTheme.accent : Color.secondary)
                        .padding(.top, 4)
                }

                if !evidence.names.isEmpty {
                    Text("文件示例")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 12)
                        .padding(.bottom, 5)
                    ForEach(evidence.examples.indices, id: \.self) { index in
                        Divider()
                        example(evidence.examples[index])
                    }
                    Divider()
                    Button {
                        showingFiles = true
                    } label: {
                        HStack {
                            Text("查看全部 \(evidence.names.count) 个文件")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption2).accessibilityHidden(true)
                        }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(MMTheme.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .sheet(isPresented: $showingFiles) {
                        OriginalFileList(names: evidence.names)
                            .presentationDetents([.fraction(0.76), .large])
                            .presentationDragIndicator(.hidden)
                    }
                }
            } else {
                ProgressView("正在读取识别依据")
                    .frame(maxWidth: .infinity, minHeight: 300)
            }
        }
        .task(id: Input(group: group, actions: actions)) {
            let result = await Self.read(source, group: group)
            guard !Task.isCancelled else { return }
            evidence = result
        }
    }

    // 文件名解析和排序只在展开或来源变化时执行，不占用主线程。
    private nonisolated static func read(_ source: @Sendable () -> ManualMatchSource, group: PlanGroup) async -> ManualMatchEvidence {
        ManualMatchEvidence(source: source(), kind: group.kind, candidate: group.reviewCandidate)
    }

    private func example(_ name: String) -> some View {
        let label = name.isEmpty ? "原文件名不可用" : name
        let digits = label.prefix(while: { $0.isNumber })
        var text = AttributedString(label)
        if (1...3).contains(digits.count), let range = text.range(of: String(digits)) {
            text[range].swiftUI.font = Font.footnote.bold()
            text[range].swiftUI.foregroundColor = Color.primary
        }
        return Text(text)
            .foregroundStyle(.secondary)
            .font(.footnote)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .accessibilityLabel(Text(verbatim: label))
    }
}

private struct OriginalFileList: View {
    let names: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("全部 \(names.count) 个文件")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("关闭") { dismiss() }
                    .font(.body)
                    .foregroundStyle(MMTheme.accent)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .padding(.top, 10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(names.indices, id: \.self) { index in
                        Text(verbatim: names[index].isEmpty ? "原文件名不可用" : names[index])
                            .font(.footnote)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 13)
                        Divider()
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .presentationBackground(Color(uiColor: .secondarySystemGroupedBackground))
    }
}

/// 剧集集序策略与 TMDB 剧集组选择器。
public struct EpisodeStrategySheet: View {
    public let current: EpisodeStrategy
    public let applying: Bool
    public let error: String?
    public let episodeGroups: [TmdbEpisodeGroupSummary]
    public let selectedEpisodeGroupId: String?
    public let onConfirm: (EpisodeStrategy) -> Void
    public let onSelectEpisodeGroup: ((String?) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var picked: EpisodeStrategy

    public init(
        current: EpisodeStrategy,
        applying: Bool = false,
        error: String? = nil,
        episodeGroups: [TmdbEpisodeGroupSummary] = [],
        selectedEpisodeGroupId: String? = nil,
        onConfirm: @escaping (EpisodeStrategy) -> Void,
        onSelectEpisodeGroup: ((String?) -> Void)? = nil
    ) {
        self.current = current
        self.applying = applying
        self.error = error
        self.episodeGroups = episodeGroups
        self.selectedEpisodeGroupId = selectedEpisodeGroupId
        self.onConfirm = onConfirm
        self.onSelectEpisodeGroup = onSelectEpisodeGroup
        self._picked = State(initialValue: current)
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(EpisodeStrategy.allCases, id: \.self) { option in
                        Button {
                            if option != picked {
                                picked = option
                                AppHaptics.selectionChanged()
                                onConfirm(option)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(option.label)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(option.detailDescription)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                SelectionCircleMark(selected: picked == option)
                            }
                            .padding(.vertical, 4)
                        }
                        .disabled(applying)
                    }
                } header: {
                    Text("剧集编号策略")
                }

                if !episodeGroups.isEmpty, let onSelectEpisodeGroup {
                    Section("剧集组（TMDB Episode Groups）") {
                        Button {
                            if selectedEpisodeGroupId != nil { AppHaptics.selectionChanged() }
                            onSelectEpisodeGroup(nil)
                        } label: {
                            HStack {
                                Text("默认播出顺序").foregroundStyle(.primary)
                                Spacer()
                                SelectionCircleMark(selected: selectedEpisodeGroupId == nil, showsOutline: false)
                            }
                        }
                        .disabled(applying)

                        ForEach(episodeGroups, id: \.id) { grp in
                            Button {
                                if selectedEpisodeGroupId != grp.id { AppHaptics.selectionChanged() }
                                onSelectEpisodeGroup(grp.id)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(grp.name).foregroundStyle(.primary)
                                        if grp.groupCount > 0 || grp.episodeCount > 0 {
                                            Text("\(grp.groupCount) 组 · \(grp.episodeCount) 集")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    SelectionCircleMark(selected: selectedEpisodeGroupId == grp.id, showsOutline: false)
                                }
                            }
                            .disabled(applying)
                        }
                    }
                }

                Section {
                    Text(error ?? (applying ? "正在重新生成当前剧集的预览…" : "点选后立即重新生成当前剧集的预览，不会立即修改云盘。拆分与合并需要完整的 TMDB 季集信息。"))
                        .font(.caption)
                        .foregroundStyle(error == nil ? Color.secondary : Color.red)
                }
            }
            .onChange(of: current) { _, newVal in
                picked = newVal
            }
            .onChange(of: error) { _, newErr in
                if newErr != nil {
                    picked = current
                }
            }
            .softTopScrollEdge()
            .navigationTitle("切换剧集策略")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(applying)
                }
            }
        }
    }
}
