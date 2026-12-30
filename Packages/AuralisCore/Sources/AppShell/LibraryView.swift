// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import DesignSystem
import Domain
import LocalCatalog
import SwiftUI
import ThemeEngine

struct LibraryView: View {
    @ObservedObject var model: AuralisAppModel
    let theme: BuiltInTheme
    let browseTransitionNamespace: Namespace.ID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scope = LibraryScope.albums
    @State private var playlistTarget: Track?
    @State private var playlistToRename: Playlist?
    @State private var playlistRenameText = ""
    @State private var playlistToDelete: Playlist?
    @State private var recommendationCategories: [RecommendationIndexCategory] = []
    @State private var isLoadingRecommendationCategories = false
    @State private var recommendationCategoryError: String?

    init(
        model: AuralisAppModel,
        theme: BuiltInTheme,
        initialScope: LibraryScope = .albums,
        browseTransitionNamespace: Namespace.ID? = nil
    ) {
        self.model = model
        self.theme = theme
        self.browseTransitionNamespace = browseTransitionNamespace
        _scope = State(initialValue: initialScope)
    }

    var body: some View {
        // 音乐库的标题行与页内选择栏都属于固定 Chrome：
        // 它们不随内容滚动，也不依赖系统 NavigationBar，因此不会产生顶部大片空白
        // 或上滑后的 inline 小标题。
        VStack(spacing: 0) {
            libraryTopHeader

            libraryScopeNavigation
                .padding(.horizontal, IOSTopLevelChromeMetrics.horizontalPadding)
                .padding(.vertical, IOSTopLevelChromeMetrics.scopeVerticalPadding)

            Divider()

            scopeContent
                .id(scope)
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.colorTokens.background.color)
        .sheet(item: $playlistTarget) { track in
            AddToPlaylistSheet(model: model, theme: theme, track: track)
        }
        .alert(
            String(localized: "重命名歌单", bundle: .module),
            isPresented: Binding(
                get: { playlistToRename != nil },
                set: { if !$0 { playlistToRename = nil } }
            )
        ) {
            TextField(String(localized: "歌单名称", bundle: .module), text: $playlistRenameText)
            Button(String(localized: "保存", bundle: .module)) {
                guard let playlist = playlistToRename else { return }
                let name = playlistRenameText.trimmingCharacters(in: .whitespacesAndNewlines)
                playlistToRename = nil
                guard !name.isEmpty else { return }
                Task { _ = await model.renamePlaylist(globalID: playlist.globalID, to: name) }
            }
            Button(String(localized: "取消", bundle: .module), role: .cancel) {
                playlistToRename = nil
            }
        } message: {
            Text(String(localized: "修改将同步到服务器。", bundle: .module))
        }
        .confirmationDialog(
            playlistToDelete.map {
                String(localized: "删除歌单「\($0.name)」？", bundle: .module)
            } ?? String(localized: "删除歌单？", bundle: .module),
            isPresented: Binding(
                get: { playlistToDelete != nil },
                set: { if !$0 { playlistToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(String(localized: "删除", bundle: .module), role: .destructive) {
                guard let playlist = playlistToDelete else { return }
                playlistToDelete = nil
                Task { _ = await model.deletePlaylist(globalID: playlist.globalID) }
            }
            Button(String(localized: "取消", bundle: .module), role: .cancel) {
                playlistToDelete = nil
            }
        } message: {
            Text(String(localized: "服务器上的歌单也会被删除，此操作不可撤销。", bundle: .module))
        }
    }

    private var libraryTopHeader: some View {
        HStack(spacing: AuralisSpacing.medium) {
            Text(String(localized: "音乐库", bundle: .module))
                .font(.largeTitle.bold())
                .foregroundStyle(theme.colorTokens.primaryText.color)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)

            Button {
                model.selectTopLevelSection(.settings)
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(theme.colorTokens.accent.color)
                    .frame(
                        width: IOSLayoutMetrics.minimumTouchTargetHeight,
                        height: IOSLayoutMetrics.minimumTouchTargetHeight
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(HapticPlainButtonStyle())
            .accessibilityLabel(String(localized: "设置", bundle: .module))
        }
        .padding(.horizontal, IOSTopLevelChromeMetrics.horizontalPadding)
        .frame(height: IOSTopLevelChromeMetrics.titleOnlyHeight)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("auralis.library.header")
    }

    private var libraryScopeNavigation: some View {
        HStack(spacing: 2) {
            ForEach(LibraryScope.primaryCases) { item in
                Button {
                    selectScope(item)
                } label: {
                    Text(item.title)
                        .font(.subheadline.weight(scope == item ? .semibold : .regular))
                        .foregroundStyle(scope == item ? theme.colorTokens.accent.color : theme.colorTokens.primaryText.color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background {
                            if scope == item {
                                Capsule(style: .continuous)
                                    .fill(theme.colorTokens.surface.color)
                                    .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("auralis.library.scope.\(item.rawValue)")
            }

            Menu {
                Button {
                    selectScope(.genres)
                } label: {
                    Label(
                        String(localized: "流派", bundle: .module),
                        systemImage: scope == .genres ? "checkmark" : "music.quarternote.3"
                    )
                }
                Button {
                    selectScope(.categories)
                } label: {
                    Label(
                        String(localized: "分类", bundle: .module),
                        systemImage: scope == .categories ? "checkmark" : "square.grid.2x2"
                    )
                }
            } label: {
                HStack(spacing: 3) {
                    Text(String(localized: "更多", bundle: .module))
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .font(.subheadline.weight(isMoreScopeSelected ? .semibold : .regular))
                .foregroundStyle(isMoreScopeSelected ? theme.colorTokens.accent.color : theme.colorTokens.primaryText.color)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background {
                    if isMoreScopeSelected {
                        Capsule(style: .continuous)
                            .fill(theme.colorTokens.surface.color)
                            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel(
                isMoreScopeSelected
                    ? String(localized: "更多", bundle: .module) + " · " + scope.title
                    : String(localized: "更多", bundle: .module)
            )
            .accessibilityIdentifier("auralis.library.scope.more")
        }
        .padding(3)
        .background(Color.primary.opacity(0.06), in: Capsule(style: .continuous))
    }

    private var isMoreScopeSelected: Bool {
        scope == .genres || scope == .categories
    }

    private func selectScope(_ newScope: LibraryScope) {
        guard scope != newScope else { return }
        withAnimation(AuralisMotion.crossFade(reduceMotion: reduceMotion)) {
            scope = newScope
        }
        Haptics.selection()
    }

    @ViewBuilder
    private var scopeContent: some View {
        switch scope {
        case .tracks: trackList
        case .albums: albumGrid
        case .artists: artistList
        case .playlists: playlistGrid
        case .favorites: favoriteList
        case .genres: genreList
        case .categories: recommendationCategoryList
        }
    }

    private var trackList: some View {
        Group {
            if model.catalog.tracks.isEmpty {
                AuralisEmptyState(
                    icon: "music.note",
                    title: String(localized: "资料库还没有歌曲", bundle: .module),
                    message: String(localized: "连接服务器并同步后，这里会列出全部歌曲；也可以从「首页」先随机播放几首。", bundle: .module),
                    colors: theme.colorTokens
                )
            } else {
                List(model.catalog.tracks, id: \.globalID) { track in
                    Button {
                        // 直接点“歌曲”列表必须建立可继续播放的上下文。
                        // 之前这里只 selectAndPlay 单曲，队列可能只有当前一首，
                        // 播放页“下一首”因此看起来有按钮却无法切歌。
                        model.playTrack(track, in: model.catalog.tracks)
                    } label: {
                        TrackRow(track: track, isCurrent: track.isSame(as: model.currentTrack), isDownloaded: model.isDownloaded(track), theme: theme, source: model.sourceLabel(for: track.serverID))
                            .contentShape(Rectangle())
                    }
                        .buttonStyle(HapticPlainButtonStyle())
                        .accessibilityLabel(String(localized: "播放《\(track.title)》，艺术家 \(track.artistName)", bundle: .module))
                        .accessibilityIdentifier("auralis.library.track.\(track.id.rawValue)")
                        .contextMenu {
                            Button(String(localized: "立即播放", bundle: .module)) { model.playTrack(track, in: model.catalog.tracks) }
                            Button(String(localized: "下一首播放", bundle: .module)) { insertNext(track) }
                            Button(String(localized: "加入队列", bundle: .module)) {
                                // R05：queueStore.append 直调，不重建 entry UUID——
                                // 重复队列中当前项不会因追加而漂回第一个匹配。
                                model.appendToQueue(track)
                            }
                            Button(String(localized: "添加到歌单", bundle: .module)) { playlistTarget = track }
                            Divider()
                            if model.isDownloaded(track) {
                                Button(String(localized: "删除本地缓存", bundle: .module), role: .destructive) { model.removeDownload(track) }
                            } else if model.isDownloading(track) {
                                Button(String(localized: "取消下载", bundle: .module)) { model.cancelDownload(track) }
                            } else {
                                Button(String(localized: "下载到本地", bundle: .module)) { model.download(track) }
                            }
                            Divider()
                            Button(track.isFavorite ? String(localized: "取消收藏", bundle: .module) : String(localized: "收藏", bundle: .module)) { model.toggleFavorite(track) }
                        }
                }
                .listStyle(.plain)
                .accessibilityIdentifier("auralis.library.tracks")
                .reportsBottomDockScroll(source: .library)
            }
        }
    }

    private var albumGrid: some View {
        Group {
            if model.catalog.albums.isEmpty {
                AuralisEmptyState(
                    icon: "square.stack",
                    title: String(localized: "还没有专辑", bundle: .module),
                    message: String(localized: "当前资料库暂无专辑，可能需要同步或扫描音乐库。", bundle: .module),
                    colors: theme.colorTokens
                )
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 142), spacing: AuralisSpacing.medium)], spacing: AuralisSpacing.large) {
                        ForEach(model.catalog.albums, id: \.globalID) { album in
                            Button {
                                model.browseDestination = .album(album)
                            } label: {
                                VStack(alignment: .leading, spacing: AuralisSpacing.xSmall) {
                                    GeometryReader { geo in
                                        ArtworkView(title: album.title, artworkKey: album.artworkKey, colors: theme.colorTokens, size: max(geo.size.width, 1), serverID: album.serverID)
                                    }
                                    .aspectRatio(1, contentMode: .fit)
                                    .frame(minHeight: 1)
                                    Text(album.title).font(.headline).lineLimit(1)
                                    Text(album.artistName).font(.caption).foregroundStyle(theme.colorTokens.secondaryText.color).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .foregroundStyle(theme.colorTokens.primaryText.color)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(HapticCardButtonStyle())
                            .auralisMatchedTransitionSource(
                                id: IOSBrowseTransitionID.album(album),
                                in: browseTransitionNamespace
                            )
                            .accessibilityLabel(String(localized: "专辑《\(album.title)》，艺术家 \(album.artistName)", bundle: .module))
                            .contextMenu {
                                Button(String(localized: "播放全部", bundle: .module)) {
                                    let tracks = model.catalog.tracks.filter { $0.albumID == album.id }
                                    model.playTracks(tracks)
                                }
                                Button(model.isAlbumFavorite(album) ? String(localized: "取消收藏", bundle: .module) : String(localized: "收藏专辑", bundle: .module)) { model.toggleAlbumFavorite(album) }
                                Button(String(localized: "下载专辑", bundle: .module)) {
                                    model.downloadAll(model.catalog.tracks.filter { $0.albumID == album.id })
                                }
                            }
                        }
                    }
                    .padding()
                }
                .reportsBottomDockScroll(source: .library)
            }
        }
    }

    private var artistList: some View {
        Group {
            if model.catalog.artists.isEmpty {
                AuralisEmptyState(
                    icon: "person.2",
                    title: String(localized: "还没有艺术家", bundle: .module),
                    message: String(localized: "当前资料库暂无艺术家，可能需要同步或扫描音乐库。", bundle: .module),
                    colors: theme.colorTokens
                )
            } else {
                List(model.catalog.artists, id: \.globalID) { artist in
                    Button {
                        model.browseDestination = .artist(artist)
                    } label: {
                        HStack {
                            ArtworkView(title: artist.name, artworkKey: artist.artworkKey, colors: theme.colorTokens, size: 48, serverID: artist.serverID, cornerRadius: 24)
                            VStack(alignment: .leading) {
                                Text(artist.name).font(.headline)
                                Text(String(localized: "\(artist.albumCount) 张专辑", bundle: .module))
                                    .font(.caption)
                                    .foregroundStyle(theme.colorTokens.secondaryText.color)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(theme.colorTokens.primaryText.color)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HapticPlainButtonStyle())
                    .auralisMatchedTransitionSource(
                        id: IOSBrowseTransitionID.artist(artist),
                        in: browseTransitionNamespace
                    )
                    .accessibilityLabel(String(localized: "艺术家 \(artist.name)，\(artist.albumCount) 张专辑", bundle: .module))
                    .contextMenu {
                        Button(String(localized: "播放全部", bundle: .module)) {
                            model.playTracks(model.catalog.tracks.filter { $0.artistID == artist.id })
                        }
                        Button(model.isArtistFavorite(artist) ? String(localized: "取消收藏", bundle: .module) : String(localized: "收藏艺术家", bundle: .module)) { model.toggleArtistFavorite(artist) }
                        Button(String(localized: "下载全部", bundle: .module)) {
                            model.downloadAll(model.catalog.tracks.filter { $0.artistID == artist.id })
                        }
                    }
                }
                .listStyle(.plain)
                .reportsBottomDockScroll(source: .library)
            }
        }
    }

    /// 流派浏览：按服务器 getGenres 与曲目标签合并后的流派展示，卡片式、按实际歌曲数降序。
    /// 显示名使用中文翻译（GenreLocalization）；点击进入该流派歌曲列表。
    private var genreList: some View {
        Group {
            let genres = Self.sortedGenres(model)
            if genres.isEmpty {
                AuralisEmptyState(
                    icon: "music.quarternote.3",
                    title: String(localized: "还没有流派", bundle: .module),
                    message: String(localized: "服务器返回的流派（来自音乐文件内嵌标签）会显示在这里；连接并同步后即可按流派浏览。", bundle: .module),
                    colors: theme.colorTokens
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 150), spacing: AuralisSpacing.medium)],
                        spacing: AuralisSpacing.medium
                    ) {
                        ForEach(genres, id: \.genre.id) { item in
                            Button {
                                model.browseDestination = .genre(item.genre)
                            } label: {
                                VStack(alignment: .leading, spacing: AuralisSpacing.small) {
                                    HStack {
                                        Image(systemName: "music.quarternote.3")
                                            .font(.title3)
                                            .foregroundStyle(theme.colorTokens.accent.color)
                                        Spacer()
                                        Text("\(item.count)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(theme.colorTokens.secondaryText.color)
                                    }
                                    Text(GenreLocalization.displayName(for: item.genre.name))
                                        .font(.headline)
                                        .lineLimit(1)
                                        .foregroundStyle(theme.colorTokens.primaryText.color)
                                    Text(String(localized: "\(item.count) 首", bundle: .module))
                                        .font(.caption)
                                        .foregroundStyle(theme.colorTokens.secondaryText.color)
                                }
                                .padding(AuralisSpacing.medium)
                                .frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
                                .background(theme.colorTokens.surface.color)
                                .clipShape(RoundedRectangle(cornerRadius: AuralisRadius.medium, style: .continuous))
                            }
                            .buttonStyle(HapticCardButtonStyle())
                        }
                    }
                    .padding(AuralisSpacing.medium)
                }
                .reportsBottomDockScroll(source: .library)
            }
        }
        .task { model.refreshGenres() }
    }

    /// 聚合流派并按实际歌曲数降序（数量相同按名称排序）。
    private static func sortedGenres(_ model: AuralisAppModel) -> [(genre: Genre, count: Int)] {
        let items: [(genre: Genre, count: Int)] = model.catalog.genres.map { genre in
            (genre, model.tracks(for: genre).count)
        }
        return items.sorted { left, right in
            if left.count != right.count { return left.count > right.count }
            return left.genre.name.localizedStandardCompare(right.genre.name) == .orderedAscending
        }
    }

    /// AI 推荐索引的标签浏览。卡片尺寸、栅格和流派完全一致，区别仅在数据源是本地 SQLite 索引。
    private var recommendationCategoryList: some View {
        Group {
            if isLoadingRecommendationCategories && recommendationCategories.isEmpty {
                ProgressView { Text(String(localized: "正在读取本地分类…", bundle: .module)) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let recommendationCategoryError {
                AuralisEmptyState(
                    icon: "exclamationmark.triangle",
                    title: String(localized: "读取分类失败", bundle: .module),
                    message: recommendationCategoryError,
                    colors: theme.colorTokens
                )
            } else if recommendationCategories.isEmpty {
                AuralisEmptyState(
                    icon: "square.grid.2x2",
                    title: String(localized: "还没有分类", bundle: .module),
                    message: String(localized: "在设置的标签分类中启动后台任务，完成后可在这里浏览情绪、场景、风格等标签。", bundle: .module),
                    colors: theme.colorTokens
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 150), spacing: AuralisSpacing.medium)],
                        spacing: AuralisSpacing.medium
                    ) {
                        ForEach(recommendationCategories) { category in
                            Button {
                                openRecommendationCategory(category)
                            } label: {
                                VStack(alignment: .leading, spacing: AuralisSpacing.small) {
                                    HStack {
                                        Image(systemName: Self.categorySymbol(for: category.dimension))
                                            .font(.title3)
                                            .foregroundStyle(theme.colorTokens.accent.color)
                                        Spacer()
                                        Text("\(category.trackCount)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(theme.colorTokens.secondaryText.color)
                                    }
                                    Text(Self.categoryTitle(category))
                                        .font(.headline)
                                        .lineLimit(1)
                                        .foregroundStyle(theme.colorTokens.primaryText.color)
                                    Text(String(localized: "\(category.trackCount) 首", bundle: .module))
                                        .font(.caption)
                                        .foregroundStyle(theme.colorTokens.secondaryText.color)
                                }
                                .padding(AuralisSpacing.medium)
                                .frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
                                .background(theme.colorTokens.surface.color)
                                .clipShape(RoundedRectangle(cornerRadius: AuralisRadius.medium, style: .continuous))
                            }
                            .buttonStyle(HapticCardButtonStyle())
                        }
                    }
                    .padding(.horizontal, AuralisSpacing.medium)
                    .padding(.top, AuralisSpacing.medium)

                    Spacer().frame(height: AuralisSpacing.medium)
                }
                .reportsBottomDockScroll(source: .library)
            }
        }
        .task(id: model.tagClassificationRefreshID) { await loadRecommendationCategories() }
    }

    private func loadRecommendationCategories() async {
        guard let serverID = model.catalog.activeAccount?.id else {
            recommendationCategories = []
            return
        }
        isLoadingRecommendationCategories = true
        recommendationCategoryError = nil
        do {
            let loaded = try await model.catalogCoordinator.store.recommendationIndexCategories(
                serverID: serverID,
                dimensions: RecommendationIndex.fixedDimensions
            )
            guard model.catalog.activeAccount?.id == serverID, !Task.isCancelled else { return }
            recommendationCategories = loaded
        } catch {
            guard model.catalog.activeAccount?.id == serverID, !Task.isCancelled else { return }
            recommendationCategories = []
            recommendationCategoryError = String(localized: "读取分类失败：\(error.localizedDescription)", bundle: .module)
        }
        isLoadingRecommendationCategories = false
    }

    private func openRecommendationCategory(_ category: RecommendationIndexCategory) {
        // 路由只携带分类身份，详情页自行按需读取并处理失败，避免把一次性快照
        // 存进导航值（索引刷新后详情页会重新解析，读库失败也能展示错误与重试）。
        model.browseDestination = .recommendationCategory(category)
    }

    private static func categoryTitle(_ category: RecommendationIndexCategory) -> String {
        let dimension: String
        switch category.dimension {
        case "mood": dimension = String(localized: "情绪", bundle: .module)
        case "scene": dimension = String(localized: "场景", bundle: .module)
        case "theme": dimension = String(localized: "主题", bundle: .module)
        case "genre": dimension = String(localized: "类型", bundle: .module)
        case "style": dimension = String(localized: "风格", bundle: .module)
        case "vocal": dimension = String(localized: "人声", bundle: .module)
        case "instrument": dimension = String(localized: "乐器", bundle: .module)
        case "texture": dimension = String(localized: "质感", bundle: .module)
        case "rhythm": dimension = String(localized: "节奏", bundle: .module)
        case "energy": dimension = String(localized: "能量", bundle: .module)
        case "tempo": dimension = String(localized: "速度", bundle: .module)
        case "acousticness": dimension = String(localized: "原声感", bundle: .module)
        case "danceability": dimension = String(localized: "舞动性", bundle: .module)
        case "instrumentalness": dimension = String(localized: "器乐性", bundle: .module)
        case "liveness": dimension = String(localized: "现场感", bundle: .module)
        case "speechiness": dimension = String(localized: "人声密度", bundle: .module)
        case "valence": dimension = String(localized: "情感正负", bundle: .module)
        case "complexity": dimension = String(localized: "复杂度", bundle: .module)
        default: dimension = category.dimension
        }
        let suffix: String
        switch category.dimension {
        case "energy": suffix = "\(category.value)/10"
        case "tempo", "acousticness", "danceability", "instrumentalness", "liveness", "speechiness", "valence", "complexity": suffix = "\(category.value)/5"
        default: suffix = category.value
        }
        return "\(dimension) · \(suffix)"
    }

    private static func categorySymbol(for dimension: String) -> String {
        switch dimension {
        case "mood": "face.smiling"
        case "scene": "location"
        case "theme": "theatermasks"
        case "genre": "music.quarternote.3"
        case "style": "music.note.list"
        case "vocal": "mic"
        case "instrument": "pianokeys"
        case "texture": "waveform"
        case "rhythm": "metronome"
        case "energy": "bolt"
        case "tempo": "metronome"
        case "acousticness": "guitars"
        case "danceability": "figure.dance"
        case "instrumentalness": "waveform.path"
        case "liveness": "person.wave.2"
        case "speechiness": "text.bubble"
        case "valence": "face.smiling.inverse"
        case "complexity": "circle.grid.cross"
        default: "tag"
        }
    }

    /// 歌单封面：取歌单内第一首歌曲的封面（同一专辑多首歌曲共享封面）。
    private static func firstTrackArtworkKey(_ model: AuralisAppModel, _ playlist: Playlist) -> String? {
        guard let firstID = playlist.trackIDs.first else { return nil }
        return model.catalog.tracks.first { $0.id == firstID && $0.serverID == playlist.serverID }?.artworkKey
    }



    private var playlistGrid: some View {
        Group {
            if model.catalog.playlists.isEmpty {
                AuralisEmptyState(
                    icon: "music.note.list",
                    title: String(localized: "还没有歌单", bundle: .module),
                    message: String(localized: "在服务器上创建歌单后，这里会列出所有歌单。", bundle: .module),
                    colors: theme.colorTokens
                )
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 142), spacing: AuralisSpacing.medium)], spacing: AuralisSpacing.large) {
                        ForEach(model.catalog.playlists, id: \.globalID) { playlist in
                            Button {
                                model.browseDestination = .playlist(playlist)
                            } label: {
                                VStack(alignment: .leading, spacing: AuralisSpacing.xSmall) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: AuralisRadius.medium, style: .continuous)
                                            .fill(theme.colorTokens.surface.color)
                                            .aspectRatio(1, contentMode: .fit)
                                        if let coverKey = Self.firstTrackArtworkKey(model, playlist) {
                                            GeometryReader { geo in
                                                ArtworkView(title: playlist.name, artworkKey: coverKey, colors: theme.colorTokens, size: max(geo.size.width, 1), serverID: playlist.serverID)
                                            }
                                            .aspectRatio(1, contentMode: .fit)
                                            .frame(minHeight: 1)
                                            .clipShape(RoundedRectangle(cornerRadius: AuralisRadius.medium, style: .continuous))
                                        } else {
                                            Image(systemName: "music.note.list")
                                                .font(.system(size: 40))
                                                .foregroundStyle(theme.colorTokens.accent.color)
                                        }
                                    }
                                    Text(playlist.name).font(.headline).lineLimit(1)
                                    if let source = model.sourceLabel(for: playlist.serverID) {
                                        Text(source).font(.caption).foregroundStyle(theme.colorTokens.secondaryText.color)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .foregroundStyle(theme.colorTokens.primaryText.color)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(HapticCardButtonStyle())
                            .auralisMatchedTransitionSource(
                                id: IOSBrowseTransitionID.playlist(playlist),
                                in: browseTransitionNamespace
                            )
                            .accessibilityLabel(String(localized: "歌单《\(playlist.name)》", bundle: .module))
                            .contextMenu {
                                playlistManagementMenu(playlist)
                            }
                        }
                    }
                    .padding()
                }
                .reportsBottomDockScroll(source: .library)
            }
        }
    }

    @ViewBuilder
    private func playlistManagementMenu(_ playlist: Playlist) -> some View {
        Button {
            model.browseDestination = .playlist(playlist)
        } label: {
            Label(String(localized: "打开歌单", bundle: .module), systemImage: "rectangle.portrait.and.arrow.right")
        }

        Button {
            Task { _ = await model.duplicatePlaylist(globalID: playlist.globalID) }
        } label: {
            Label(String(localized: "复制歌单", bundle: .module), systemImage: "plus.square.on.square")
        }

        if playlist.isReadOnly {
            Divider()
            Button {} label: {
                Label(String(localized: "只读歌单", bundle: .module), systemImage: "lock")
            }
            .disabled(true)
        } else {
            Divider()
            Button {
                playlistRenameText = playlist.name
                playlistToRename = playlist
            } label: {
                Label(String(localized: "重命名", bundle: .module), systemImage: "pencil")
            }

            Button {
                Task { await model.removeDuplicateSongs(from: playlist.globalID) }
            } label: {
                Label(String(localized: "去重歌曲", bundle: .module), systemImage: "sparkles")
            }

            Divider()
            Button(role: .destructive) {
                playlistToDelete = playlist
            } label: {
                Label(String(localized: "删除歌单", bundle: .module), systemImage: "trash")
            }
        }
    }

    private var favoriteList: some View {
        Group {
            if model.favoriteTracks.isEmpty {
                AuralisEmptyState(
                    icon: "heart",
                    title: String(localized: "还没有收藏", bundle: .module),
                    message: String(localized: "在播放页或歌曲菜单中点心形收藏后，会出现在这里。", bundle: .module),
                    colors: theme.colorTokens
                )
            } else {
                List(model.favoriteTracks, id: \.globalID) { track in
                    Button {
                        // 收藏列表同样作为一个真实播放上下文，下一首沿收藏顺序推进。
                        model.playTrack(track, in: model.favoriteTracks)
                    } label: {
                        TrackRow(track: track, isCurrent: track.isSame(as: model.currentTrack), theme: theme)
                            .contentShape(Rectangle())
                    }
                        .buttonStyle(HapticPlainButtonStyle())
                        .accessibilityLabel(String(localized: "播放《\(track.title)》，艺术家 \(track.artistName)", bundle: .module))
                        .contextMenu {
                            Button(String(localized: "立即播放", bundle: .module)) { model.playTrack(track, in: model.favoriteTracks) }
                            Button(String(localized: "下一首播放", bundle: .module)) { insertNext(track) }
                            Button(track.isFavorite ? String(localized: "取消收藏", bundle: .module) : String(localized: "收藏", bundle: .module)) { model.toggleFavorite(track) }
                        }
                }
                .listStyle(.plain)
                .reportsBottomDockScroll(source: .library)
            }
        }
    }

    private func insertNext(_ track: Track) {
        // R05：playNext 语义 = 插到当前队列项之后（currentIndex nil 时插队首）。
        // 走 queueStore.playNext 直调，不触发 [Track] setter 重建 entry UUID，
        // 也不用 firstIndex(TrackID) 找当前项（重复歌曲会找错位置）。
        model.playNext(globalID: GlobalID(serverID: track.serverID, remoteID: track.id.rawValue))
    }
}

enum LibraryScope: String, CaseIterable, Identifiable {
    case albums, tracks, artists, playlists, favorites, genres, categories

    static let primaryCases: [LibraryScope] = [.albums, .tracks, .artists, .playlists, .favorites]

    var id: String { rawValue }
    var title: String {
        switch self {
        case .albums: String(localized: "专辑", bundle: .module)
        case .tracks: String(localized: "歌曲", bundle: .module)
        case .artists: String(localized: "艺术家", bundle: .module)
        case .playlists: String(localized: "歌单", bundle: .module)
        case .favorites: String(localized: "收藏", bundle: .module)
        case .genres: String(localized: "流派", bundle: .module)
        case .categories: String(localized: "分类", bundle: .module)
        }
    }
}

struct TrackRow: View {
    let track: Track
    let isCurrent: Bool
    var isDownloaded: Bool = false
    let theme: BuiltInTheme
    var source: String? = nil

    var body: some View {
        HStack(spacing: AuralisSpacing.medium) {
            ArtworkView(title: track.albumTitle, artworkKey: track.artworkKey, colors: theme.colorTokens, size: 48, serverID: track.serverID, cornerRadius: 10)
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? theme.colorTokens.accent.color : theme.colorTokens.primaryText.color)
                Text([track.artistName, track.albumTitle, source].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(theme.colorTokens.secondaryText.color)
                    .lineLimit(1)
            }
            Spacer()
            if isDownloaded {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(theme.colorTokens.success.color)
                    .accessibilityLabel(String(localized: "已下载", bundle: .module))
            }
            if track.isFavorite {
                Image(systemName: "heart.fill")
                    .foregroundStyle(theme.colorTokens.accent.color)
                    .accessibilityLabel(String(localized: "已收藏", bundle: .module))
            }
            Text(formatDuration(track.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(theme.colorTokens.secondaryText.color)
        }
        .padding(.vertical, 3)
    }
}

func formatDuration(_ value: TimeInterval) -> String {
    let seconds = max(0, Int(value))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}
