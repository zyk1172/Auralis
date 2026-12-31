// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#if os(macOS)
import DesignSystem
import Domain
import LocalCatalog
import SwiftUI
import ThemeEngine

// MARK: - Tile 焦点模型

/// Tile 内部可聚焦控件：primary=封面/主按钮，play=播放，more=更多。
/// 只要 Tile 内任意控件持有焦点，操作按钮就保持可见——避免 Tab 从主按钮
/// 移向播放/更多时，overlay 因主按钮失焦而被 SwiftUI 从视图树删除。
private enum MacTileFocus: Hashable {
    case primary
    case play
    case more
}

// MARK: - Playlist Artwork（真实 mosaic，去重封面）

/// 歌单封面：0 首 → 中性占位；1 首 → 单一封面；2 首 → 左右均分；
/// 3+ 首 → 2×2（取前 4 个不同 artworkKey）。整体统一圆角，避免小图胶囊感。
struct MacPlaylistArtwork: View {
    let playlist: Playlist
    /// 父层一次性算好的封面 key（最多 4 个，去重），滚动中不再解析歌单。
    let artworkKeys: [String]
    let theme: BuiltInTheme
    let size: CGFloat
    var cornerRadius: CGFloat = 10

    var body: some View {
        let keys = artworkKeys
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.quaternary)
            switch keys.count {
            case 0:
                Image(systemName: "music.note.list")
                    .font(.system(size: size * 0.28))
                    .foregroundStyle(.secondary)
            case 1:
                artworkCell(keys[0], cornerRadius: cornerRadius, cellSize: size)
            case 2:
                HStack(spacing: 2) {
                    artworkCell(keys[0], cornerRadius: 0, cellSize: cellHalf)
                    artworkCell(keys[1], cornerRadius: 0, cellSize: cellHalf)
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            default:
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2)], spacing: 2) {
                    ForEach(Array(keys.prefix(4)), id: \.self) { key in
                        artworkCell(key, cornerRadius: 0, cellSize: cellHalf)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(String(localized: "\(playlist.name) 封面", bundle: .module))
    }

    /// 2×2 马赛克每格尺寸（扣除 2pt 间距后的半格）。
    private var cellHalf: CGFloat { max(1, (size - 2) / 2) }

    /// 前 4 个不同 artworkKey（nil 视为同一占位，只取一次）。供父层与测试直接调用。
    @MainActor
    static func artworkKeys(playlist: Playlist, model: AuralisAppModel) -> [String] {
        artworkKeys(playlist: playlist, tracks: MacLibraryQuery.playlistTracks(playlist, model: model))
    }

    /// 基于已解析的歌曲列表计算封面 key（避免父层重复解析两遍歌单）。
    static func artworkKeys(playlist: Playlist, tracks: [Track]) -> [String] {
        var seen = Set<String>()
        var keys: [String] = []
        for track in tracks {
            let key = track.artworkKey ?? "__placeholder__"
            if seen.insert(key).inserted {
                keys.append(track.artworkKey ?? "")
                if keys.count >= 4 { break }
            }
        }
        return keys
    }

    private func artworkCell(_ key: String, cornerRadius: CGFloat, cellSize: CGFloat) -> some View {
        if key.isEmpty {
            return AnyView(
                ZStack {
                    RoundedRectangle(cornerRadius: 0).fill(.quaternary)
                    Image(systemName: "music.note").foregroundStyle(.secondary)
                }
            )
        }
        return AnyView(
            ArtworkView(
                title: playlist.name,
                artworkKey: key,
                colors: theme.colorTokens,
                size: cellSize,
                serverID: playlist.serverID,
                cornerRadius: cornerRadius
            )
        )
    }
}

// MARK: - Album Tile

struct MacAlbumTile: View {
    let album: Album
    let theme: BuiltInTheme
    var size: CGFloat = MacUIVisualTokens.Artwork.tileFallbackSize
    let onOpen: () -> Void
    var onPlay: (() -> Void)? = nil
    var moreActions: [MacMenuAction] = []

    @State private var isHovering = false
    @FocusState private var focusedControl: MacTileFocus?

    /// 操作按钮可见条件：鼠标 hover，或 Tile 内任意控件（主按钮/播放/更多）持有键盘焦点。
    private var showsActions: Bool { isHovering || focusedControl != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomTrailing) {
                Button {
                    onOpen()
                } label: {
                    ArtworkView(
                        title: album.title,
                        artworkKey: album.artworkKey,
                        colors: theme.colorTokens,
                        size: size,
                        serverID: album.serverID,
                        cornerRadius: MacUIVisualTokens.Artwork.cornerRadius
                    )
                    .shadow(color: .black.opacity(0.14), radius: 3, y: 1)
                    .contentShape(RoundedRectangle(cornerRadius: MacUIVisualTokens.Artwork.cornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .focused($focusedControl, equals: .primary)
                .help(String(localized: "打开专辑", bundle: .module))
                .accessibilityLabel(String(localized: "打开专辑", bundle: .module))
                .accessibilityAction(named: Text(String(localized: "播放", bundle: .module))) { onPlay?() }

                if showsActions {
                    HStack(spacing: 6) {
                        if let onPlay {
                            Button {
                                onPlay()
                            } label: {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 30, height: 30)
                                    .background(.thinMaterial, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .focused($focusedControl, equals: .play)
                            .help(String(localized: "播放", bundle: .module))
                            .accessibilityLabel(String(localized: "播放", bundle: .module))
                        }
                        if !moreActions.isEmpty {
                            Menu {
                                ForEach(moreActions) { action in
                                    Button(role: action.destructive ? .destructive : nil) {
                                        action.action()
                                    } label: {
                                        Label(action.title, systemImage: action.systemImage ?? "circle")
                                    }
                                    .disabled(action.disabled)
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 30, height: 30)
                                    .background(.thinMaterial, in: Circle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .focused($focusedControl, equals: .more)
                            .help(String(localized: "更多操作", bundle: .module))
                            .accessibilityLabel(String(localized: "更多操作", bundle: .module))
                        }
                    }
                    .padding(8)
                    .transition(.opacity)
                }
            }
            .frame(width: size, height: size)
            Button {
                onOpen()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(album.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    Text(album.artistName)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                .frame(width: size, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "打开专辑", bundle: .module))
            .accessibilityLabel(String(localized: "打开专辑", bundle: .module))
        }
        .frame(width: size, alignment: .leading)
        .onHover { isHovering = $0 }
        // 右键菜单提供与 hover「更多」等价的键盘/辅助功能路径。
        .contextMenu {
            if let onPlay {
                Button(String(localized: "播放", bundle: .module)) { onPlay() }
            }
            if !moreActions.isEmpty {
                Divider()
                ForEach(moreActions) { action in
                    Button(role: action.destructive ? .destructive : nil) {
                        action.action()
                    } label: {
                        Label(action.title, systemImage: action.systemImage ?? "circle")
                    }
                    .disabled(action.disabled)
                }
            }
        }
        .animation(.easeOut(duration: 0.16), value: showsActions)
    }
}

// MARK: - Artist Tile（有真实图用圆形，否则 mosaic / monogram）

struct MacArtistTile: View {
    let artist: Artist
    /// 父层一次性算好的代表专辑（无真实头像时拼 mosaic 用），滚动中不再查库。
    let representativeAlbums: [Album]
    let theme: BuiltInTheme
    var size: CGFloat = 150
    let onOpen: () -> Void
    var onPlay: (() -> Void)? = nil

    @State private var isHovering = false
    @FocusState private var focusedControl: MacTileFocus?

    /// 操作按钮可见条件：鼠标 hover，或 Tile 内任意控件持有键盘焦点。
    private var showsActions: Bool { isHovering || focusedControl != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomTrailing) {
                Button {
                    onOpen()
                } label: {
                    artistArtwork
                        .frame(width: size, height: size)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focused($focusedControl, equals: .primary)
                .help(String(localized: "打开艺术家", bundle: .module))
                .accessibilityLabel(String(localized: "打开艺术家", bundle: .module))
                .accessibilityAction(named: Text(String(localized: "随机播放", bundle: .module))) { onPlay?() }

                if showsActions, let onPlay {
                    Button {
                        onPlay()
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .background(.thinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .focused($focusedControl, equals: .play)
                    .padding(8)
                    .help(String(localized: "随机播放", bundle: .module))
                    .accessibilityLabel(String(localized: "随机播放", bundle: .module))
                    .transition(.opacity)
                }
            }
            Button {
                onOpen()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(artist.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    Text(String(localized: "\(artist.albumCount) 张专辑", bundle: .module))
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                .frame(width: size, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "打开艺术家", bundle: .module))
            .accessibilityLabel(String(localized: "打开艺术家", bundle: .module))
        }
        .frame(width: size, alignment: .leading)
        .onHover { isHovering = $0 }
        // 右键菜单提供键盘/辅助功能等价的播放入口。
        .contextMenu {
            if let onPlay {
                Button(String(localized: "随机播放", bundle: .module)) { onPlay() }
            }
        }
        .animation(.easeOut(duration: 0.16), value: showsActions)
    }

    @ViewBuilder
    private var artistArtwork: some View {
        if let key = artist.artworkKey {
            ArtworkView(title: artist.name, artworkKey: key, colors: theme.colorTokens, size: size, serverID: artist.serverID, cornerRadius: size / 2)
        } else if representativeAlbums.count >= 4 {
            let reps = Array(representativeAlbums.prefix(4))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2)], spacing: 2) {
                ForEach(reps) { album in
                    ArtworkView(title: album.title, artworkKey: album.artworkKey, colors: theme.colorTokens, size: size / 2, serverID: album.serverID, cornerRadius: 0)
                }
            }
            .clipShape(Circle())
        } else {
            ZStack {
                Circle().fill(.quaternary)
                Text(String(artist.name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.36, weight: .bold))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Playlist Tile

/// 歌单 Tile 的轻量 presentation 数据：父层一次性算好封面 key 与数量，
/// 滚动中不再重复解析 `playlist.trackIDs → trackByGlobalID → 去重 artwork → count`。
struct MacPlaylistTileData: Identifiable, Equatable {
    let playlist: Playlist
    let artworkKeys: [String]
    let trackCount: Int

    var id: GlobalID {
        GlobalID(serverID: playlist.serverID, remoteID: playlist.id.rawValue)
    }
}

struct MacPlaylistTile: View {
    let data: MacPlaylistTileData
    let theme: BuiltInTheme
    var size: CGFloat = MacUIVisualTokens.Artwork.tileFallbackSize
    let onOpen: () -> Void
    var onPlay: (() -> Void)? = nil
    var moreActions: [MacMenuAction] = []

    @State private var isHovering = false
    @FocusState private var focusedControl: MacTileFocus?

    /// 操作按钮可见条件：鼠标 hover，或 Tile 内任意控件持有键盘焦点。
    private var showsActions: Bool { isHovering || focusedControl != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomTrailing) {
                Button {
                    onOpen()
                } label: {
                    MacPlaylistArtwork(playlist: data.playlist, artworkKeys: data.artworkKeys, theme: theme, size: size)
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .focused($focusedControl, equals: .primary)
                .help(String(localized: "打开歌单", bundle: .module))
                .accessibilityLabel(String(localized: "打开歌单", bundle: .module))
                .accessibilityAction(named: Text(String(localized: "播放", bundle: .module))) { onPlay?() }

                if showsActions {
                    HStack(spacing: 6) {
                        if let onPlay {
                            Button {
                                onPlay()
                            } label: {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 30, height: 30)
                                    .background(.thinMaterial, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .focused($focusedControl, equals: .play)
                            .help(String(localized: "播放", bundle: .module))
                            .accessibilityLabel(String(localized: "播放", bundle: .module))
                        }
                        if !moreActions.isEmpty {
                            Menu {
                                ForEach(moreActions) { action in
                                    Button(role: action.destructive ? .destructive : nil) {
                                        action.action()
                                    } label: {
                                        Label(action.title, systemImage: action.systemImage ?? "circle")
                                    }
                                    .disabled(action.disabled)
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 30, height: 30)
                                    .background(.thinMaterial, in: Circle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .focused($focusedControl, equals: .more)
                            .help(String(localized: "更多操作", bundle: .module))
                            .accessibilityLabel(String(localized: "更多操作", bundle: .module))
                        }
                    }
                    .padding(8)
                    .transition(.opacity)
                }
            }
            Button {
                onOpen()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(data.playlist.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    Text(String(localized: "\(data.trackCount) 首", bundle: .module))
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                .frame(width: size, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "打开歌单", bundle: .module))
            .accessibilityLabel(String(localized: "打开歌单", bundle: .module))
        }
        .frame(width: size, alignment: .leading)
        .onHover { isHovering = $0 }
        // 右键菜单提供与 hover「更多」等价的键盘/辅助功能路径。
        .contextMenu {
            if let onPlay {
                Button(String(localized: "播放", bundle: .module)) { onPlay() }
            }
            if !moreActions.isEmpty {
                Divider()
                ForEach(moreActions) { action in
                    Button(role: action.destructive ? .destructive : nil) {
                        action.action()
                    } label: {
                        Label(action.title, systemImage: action.systemImage ?? "circle")
                    }
                    .disabled(action.disabled)
                }
            }
        }
        .animation(.easeOut(duration: 0.16), value: showsActions)
    }
}

// MARK: - Track Tile（Home 曲目货架）

struct MacTrackTile: View {
    let track: Track
    let theme: BuiltInTheme
    var size: CGFloat = 132
    let onOpen: () -> Void
    var onPlay: (() -> Void)? = nil
    var moreActions: [MacMenuAction] = []

    @State private var isHovering = false
    @FocusState private var focusedControl: MacTileFocus?

    /// 操作按钮可见条件：鼠标 hover，或 Tile 内任意控件持有键盘焦点。
    private var showsActions: Bool { isHovering || focusedControl != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomTrailing) {
                Button {
                    onOpen()
                } label: {
                    ArtworkView(
                        title: track.albumTitle,
                        artworkKey: track.artworkKey,
                        colors: theme.colorTokens,
                        size: size,
                        serverID: track.serverID,
                        cornerRadius: MacUIVisualTokens.Artwork.cornerRadius
                    )
                    .contentShape(RoundedRectangle(cornerRadius: MacUIVisualTokens.Artwork.cornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .focused($focusedControl, equals: .primary)
                .help(String(localized: "播放", bundle: .module))
                .accessibilityLabel(String(localized: "播放", bundle: .module))
                .accessibilityAction(named: Text(String(localized: "播放", bundle: .module))) { onPlay?() }

                if showsActions, let onPlay {
                    Button {
                        onPlay()
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .background(.thinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .focused($focusedControl, equals: .play)
                    .padding(8)
                    .help(String(localized: "播放", bundle: .module))
                    .accessibilityLabel(String(localized: "播放", bundle: .module))
                    .transition(.opacity)
                }
            }
            .frame(width: size, height: size)
            Button {
                onOpen()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    Text(track.artistName)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                .frame(width: size, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "播放", bundle: .module))
            .accessibilityLabel(String(localized: "播放", bundle: .module))
        }
        .frame(width: size, alignment: .leading)
        .onHover { isHovering = $0 }
        // 右键菜单提供键盘/辅助功能等价的播放入口。
        .contextMenu {
            if let onPlay {
                Button(String(localized: "播放", bundle: .module)) { onPlay() }
            }
        }
        .animation(.easeOut(duration: 0.16), value: showsActions)
    }
}

// MARK: - 通用菜单动作与 Section 头

/// 右键 / 更多菜单的单个动作。
struct MacMenuAction: Identifiable {
    let id = UUID()
    let title: String
    var systemImage: String? = nil
    var destructive = false
    var disabled = false
    let action: () -> Void
}

/// Section 头：左标题 + 右「查看全部」。
struct MacSectionHeader: View {
    let title: String
    var actionTitle: String? = String(localized: "查看全部", bundle: .module)
    var onAction: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: MacUIVisualTokens.Typography.sectionTitle, weight: .bold, design: .default))
            Spacer()
            if let onAction, let actionTitle {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.link)
                    .font(.body)
            }
        }
        .padding(.horizontal, 2)
    }
}
#endif
