// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import DesignSystem
import Domain
import LocalCatalog
import SwiftUI
import ThemeEngine
#if os(iOS)
import UIKit
#endif

/// 统一搜索：歌曲 / 专辑 / 艺术家 / 歌单分类结果 + 搜索历史。
/// 全部基于本地持久化资料库，离线可用；服务器在线搜索在后续阶段接入。
struct SearchView: View {
    private struct LocalResults {
        var songs: [Track] = []
        var albums: [Album] = []
        var artists: [Artist] = []
        var playlists: [Playlist] = []

        var isEmpty: Bool {
            songs.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty
        }
    }

    @ObservedObject var model: AuralisAppModel
    let theme: BuiltInTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var browseTransitionNamespace
    @State private var query = ""
    /// 防抖后的查询词：输入停顿约 150ms 后才真正过滤，避免大资料库逐键全量扫描。
    @State private var debouncedQuery = ""
    /// 搜索页可能运行在助手自己的 sheet NavigationStack 中。详情必须由当前
    /// NavigationStack 持有，不能写到被 sheet 遮住的根导航状态。
    @State private var browseDestination: BrowseDestination?

    private func matches(_ text: String, needle: String) -> Bool {
        text.localizedLowercase.contains(needle)
    }

    private var needle: String { debouncedQuery.localizedLowercase.trimmingCharacters(in: .whitespaces) }

    private var hasCurrentServerResults: Bool {
        !model.serverSearchResults.isEmpty
            && model.serverSearchQuery.localizedLowercase.trimmingCharacters(in: .whitespaces) == needle
    }

    /// 每次 body 计算只扫描各集合一次。旧实现通过多个 computed property 在空态判断和
    /// 列表构建时重复全库过滤，万首资料库输入一个字符会执行多轮相同主线程扫描。
    private func localResults() -> LocalResults {
        let query = needle
        guard !query.isEmpty else { return LocalResults() }
        return LocalResults(
            songs: model.catalog.tracks.filter {
                matches($0.title, needle: query)
                    || matches($0.artistName, needle: query)
                    || matches($0.albumTitle, needle: query)
            },
            albums: model.catalog.albums.filter {
                matches($0.title, needle: query) || matches($0.artistName, needle: query)
            },
            artists: model.catalog.artists.filter { matches($0.name, needle: query) },
            playlists: model.catalog.playlists.filter { matches($0.name, needle: query) }
        )
    }

    private struct SearchScope: Equatable {
        let query: String
        let servers: Set<ServerID>
    }

    var body: some View {
        let results = localResults()
        VStack(spacing: 0) {
            searchField
            content(results: results)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.colorTokens.background.color)
        .navigationDestination(item: $browseDestination) { destination in
            BrowseDetailSheet(
                destination: destination,
                model: model,
                theme: theme,
                showsCloseButton: false
            )
            .auralisZoomNavigationTransition(
                sourceID: IOSBrowseTransitionID(destination),
                in: browseTransitionNamespace,
                reduceMotion: reduceMotion
            )
        }
        .task(id: SearchScope(query: query, servers: model.catalog.enabledServerIDs)) {
            // 新查询开始时立即取消/隐藏旧的在线结果；网络响应还会在 Model 层
            // 通过 generation + server 校验，双重防止 A 的迟到响应污染 B。
            model.clearServerSearch()
            // 防抖：输入停顿后再更新实际过滤词；清空立即生效。
            guard !query.isEmpty else {
                debouncedQuery = ""
                return
            }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            debouncedQuery = query
        }
    }

    private var searchField: some View {
        HStack(spacing: AuralisSpacing.small) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(theme.colorTokens.secondaryText.color)
            TextField(String(localized: "歌曲、专辑、艺术家或歌单", bundle: .module), text: $query)
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .onSubmit {
                    model.recordSearch(query)
                    dismissSearchKeyboard()
                }
            if !query.isEmpty {
                Button {
                    query = ""
                    debouncedQuery = ""
                    model.clearServerSearch()
                    dismissSearchKeyboard()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .foregroundStyle(theme.colorTokens.secondaryText.color)
                .buttonStyle(HapticPlainButtonStyle())
                .accessibilityLabel(String(localized: "清除搜索", bundle: .module))
                .frame(minWidth: 44, minHeight: 44)
            }
        }
        .padding(AuralisSpacing.medium)
        .background(theme.colorTokens.surface.color)
        .clipShape(RoundedRectangle(cornerRadius: AuralisSpacing.medium, style: .continuous))
        .padding(.horizontal, AuralisSpacing.large)
        .padding(.top, AuralisSpacing.large)
        .padding(.bottom, AuralisSpacing.small)
    }

    @ViewBuilder
    private func content(results: LocalResults) -> some View {
        if query.isEmpty {
            recentSearches
        } else if results.isEmpty {
            if model.isServerSearching {
                ProgressView { Text(String(localized: "正在服务器搜索…", bundle: .module)) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !hasCurrentServerResults {
                VStack(spacing: AuralisSpacing.medium) {
                    AuralisEmptyState(
                        icon: "music.note.list",
                        title: String(localized: "本地没有匹配结果", bundle: .module),
                        message: String(localized: "本地持久化资料库中没有同时匹配歌曲、专辑、艺术家或歌单的内容。可以尝试在服务器上在线搜索。", bundle: .module),
                        actionTitle: String(localized: "清除搜索", bundle: .module),
                        colors: theme.colorTokens
                    ) { query = "" }
                    Button {
                        model.searchOnServer(query)
                    } label: {
                        Label(String(localized: "在线搜索服务器", bundle: .module), systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .buttonStyle(HapticBorderedButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                resultList(results: results)
            }
        } else {
            resultList(results: results)
        }
    }

    /// 搜索历史：点击回填、可一键清空。
    @ViewBuilder
    private var recentSearches: some View {
        if model.recentSearches.isEmpty {
            AuralisEmptyState(
                icon: "magnifyingglass",
                title: String(localized: "搜索你的音乐库", bundle: .module),
                message: String(localized: "输入歌曲、专辑、艺术家或歌单名称，Auralis 会在本地持久化资料库中匹配（离线可用）。", bundle: .module),
                colors: theme.colorTokens
            )
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: AuralisSpacing.medium) {
                    HStack {
                        Text(String(localized: "最近搜索", bundle: .module)).font(.headline)
                        Spacer()
                        Button(String(localized: "清除", bundle: .module)) { model.clearSearchHistory() }
                            .font(.caption)
                            .buttonStyle(HapticPlainButtonStyle())
                            .accessibilityLabel(String(localized: "清除搜索历史", bundle: .module))
                    }
                    .padding(.horizontal, AuralisSpacing.large)
                    .padding(.top, AuralisSpacing.medium)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: AuralisSpacing.small)], alignment: .leading, spacing: AuralisSpacing.small) {
                        ForEach(model.recentSearches, id: \.self) { term in
                            Button {
                                query = term
                                debouncedQuery = term
                                model.recordSearch(term)
                            } label: {
                                Label(term, systemImage: "clock")
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .buttonStyle(HapticBorderedButtonStyle())
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, AuralisSpacing.large)
                }
            }
        }
    }

    private func resultList(results: LocalResults) -> some View {
        List {
            if hasCurrentServerResults {
                Section(String(localized: "服务器在线结果", bundle: .module)) {
                    ForEach(model.serverSearchResults, id: \.globalID) { track in
                        Button {
                                model.recordSearch(query)
                                // 在线搜索结果形成自己的播放上下文，下一首按当前搜索结果推进。
                                model.playTrack(track, in: model.serverSearchResults)
                        } label: {
                            TrackRow(track: track, isCurrent: track.isSame(as: model.currentTrack), theme: theme)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(HapticPlainButtonStyle())
                        .accessibilityLabel(String(localized: "播放《\(track.title)》，艺术家 \(track.artistName)", bundle: .module))
                    }
                }
            }
            if !results.songs.isEmpty {
                Section(String(localized: "歌曲", bundle: .module)) {
                    ForEach(results.songs, id: \.globalID) { track in
                        Button {
                                model.recordSearch(query)
                                // 本地搜索结果同样建立队列上下文，避免播放页下一首无操作。
                                model.playTrack(track, in: results.songs)
                        } label: {
                            TrackRow(track: track, isCurrent: track.isSame(as: model.currentTrack), theme: theme)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(HapticPlainButtonStyle())
                        .accessibilityLabel(String(localized: "播放《\(track.title)》，艺术家 \(track.artistName)", bundle: .module))
                    }
                }
            }
            if !results.albums.isEmpty {
                Section(String(localized: "专辑", bundle: .module)) {
                    ForEach(results.albums, id: \.globalID) { album in
                        Button {
                            model.recordSearch(query)
                            browseDestination = .album(album)
                        } label: {
                            HStack(spacing: AuralisSpacing.medium) {
                                ArtworkView(title: album.title, artworkKey: album.artworkKey, colors: theme.colorTokens, size: 40, serverID: album.serverID, cornerRadius: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(album.title).font(.body).foregroundStyle(theme.colorTokens.primaryText.color).lineLimit(1)
                                    Text(album.artistName).font(.caption).foregroundStyle(theme.colorTokens.secondaryText.color).lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(theme.colorTokens.secondaryText.color)
                            }
                        }
                        .buttonStyle(HapticPlainButtonStyle())
                        .auralisMatchedTransitionSource(
                            id: IOSBrowseTransitionID.album(album),
                            in: browseTransitionNamespace
                        )
                    }
                }
            }
            if !results.artists.isEmpty {
                Section(String(localized: "艺术家", bundle: .module)) {
                    ForEach(results.artists, id: \.globalID) { artist in
                        Button {
                            model.recordSearch(query)
                            browseDestination = .artist(artist)
                        } label: {
                            HStack(spacing: AuralisSpacing.medium) {
                                Image(systemName: "person.crop.square")
                                    .font(.title3)
                                    .foregroundStyle(theme.colorTokens.secondaryText.color)
                                Text(artist.name)
                                    .foregroundStyle(theme.colorTokens.primaryText.color)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(theme.colorTokens.secondaryText.color)
                            }
                        }
                        .buttonStyle(HapticPlainButtonStyle())
                        .auralisMatchedTransitionSource(
                            id: IOSBrowseTransitionID.artist(artist),
                            in: browseTransitionNamespace
                        )
                    }
                }
            }
            if !results.playlists.isEmpty {
                Section(String(localized: "歌单", bundle: .module)) {
                    ForEach(results.playlists, id: \.globalID) { playlist in
                        Button {
                            model.recordSearch(query)
                            browseDestination = .playlist(playlist)
                        } label: {
                            HStack(spacing: AuralisSpacing.medium) {
                                Image(systemName: "music.note.list")
                                    .font(.title3)
                                    .foregroundStyle(theme.colorTokens.secondaryText.color)
                                Text(playlist.name)
                                    .foregroundStyle(theme.colorTokens.primaryText.color)
                                    .lineLimit(1)
                                Spacer()
                            }
                        }
                        .buttonStyle(HapticPlainButtonStyle())
                        .auralisMatchedTransitionSource(
                            id: IOSBrowseTransitionID.playlist(playlist),
                            in: browseTransitionNamespace
                        )
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func dismissSearchKeyboard() {
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }
}
