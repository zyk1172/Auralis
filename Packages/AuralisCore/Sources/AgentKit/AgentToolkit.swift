// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AIKit
import Domain
import Foundation
import LocalCatalog

/// 执行 Agent 工具调用的引擎。
///
/// 职责：参数校验、Track ID 真实性校验、按风险分级执行本地操作，返回结构化结果。
/// 可逆操作直接执行；不可逆操作的可见确认由 ToolLoop 负责，本类不再维护第二套授权门。
public struct AgentToolkit {
    /// 兼容入口。所有调用都转交注册表的唯一执行路径；这里不再自行查表或分流。
    /// - Parameters:
    ///   - call: 工具调用（名称 + 字符串参数）。
    ///   - bridge: 播放/服务器/标注桥接。
    ///   - catalog: 本地目录。
    ///   - serverID: 当前活动服务器，用于多服务器隔离与存在性校验。
    public static func execute(
        _ call: ToolCall,
        bridge: AgentBridge,
        catalog: LocalCatalogStore,
        serverID: ServerID?,
        externalMusicService: (any AgentExternalMusicService)? = nil,
        privacyPermissions: AIPrivacyPermissions? = nil,
        allowsLyrics: Bool = false,
        allowsFavoritesAndRatings: Bool = false
    ) async -> ToolResult {
        await AgentToolRegistry.execute(
            call,
            bridge: bridge,
            catalog: catalog,
            serverID: serverID,
            systemService: nil,
            externalMusicService: externalMusicService,
            privacyPermissions: privacyPermissions,
            allowsLyrics: allowsLyrics,
            allowsFavoritesAndRatings: allowsFavoritesAndRatings
        )
    }

    /// 保留给既有调用方的兼容别名；与 `execute` 最终进入同一个注册表执行路径。
    public static func executeV2(
        _ call: ToolCall,
        bridge: AgentBridge,
        catalog: LocalCatalogStore,
        serverID: ServerID?,
        systemService: (any AgentSystemService)?,
        externalMusicService: (any AgentExternalMusicService)? = nil,
        privacyPermissions: AIPrivacyPermissions? = nil,
        allowsLyrics: Bool = false,
        allowsFavoritesAndRatings: Bool = false
    ) async -> ToolResult {
        await AgentToolRegistry.execute(
            call,
            bridge: bridge,
            catalog: catalog,
            serverID: serverID,
            systemService: systemService,
            externalMusicService: externalMusicService,
            privacyPermissions: privacyPermissions,
            allowsLyrics: allowsLyrics,
            allowsFavoritesAndRatings: allowsFavoritesAndRatings
        )
    }

    /// 仅供 AgentToolRegistry 调用的已解析执行入口，避免再次查表或再次分流。
    static func executeRegistered(
        _ call: ToolCall,
        descriptor: ToolDescriptor,
        bridge: AgentBridge,
        catalog: LocalCatalogStore,
        serverID: ServerID?,
        externalMusicService: (any AgentExternalMusicService)?,
        privacyPermissions: AIPrivacyPermissions? = nil,
        allowsLyrics: Bool,
        allowsFavoritesAndRatings: Bool = false,
        recommendationIndexExecutionRegistry: RecommendationIndexExecutionRegistry = RecommendationIndexExecutionRegistry()
    ) async -> ToolResult {
        var resolvedPrivacy = privacyPermissions ?? AIPrivacyPermissions()
        if privacyPermissions == nil {
            resolvedPrivacy.allowsLyrics = allowsLyrics
            resolvedPrivacy.allowsFavoritesAndRatings = allowsFavoritesAndRatings
        }
        do {
            return try await dispatch(
                call,
                descriptor: descriptor,
                bridge: bridge,
                catalog: catalog,
                serverID: serverID,
                externalMusicService: externalMusicService,
                privacyPermissions: resolvedPrivacy,
                recommendationIndexExecutionRegistry: recommendationIndexExecutionRegistry
            )
        } catch {
            return ToolResult(
                call: call,
                permission: descriptor.permission,
                success: false,
                summary: "执行失败：\(error.localizedDescription)"
            )
        }
    }

    // MARK: - Dispatch

    private static func dispatch(
        _ call: ToolCall,
        descriptor: ToolDescriptor,
        bridge: AgentBridge,
        catalog: LocalCatalogStore,
        serverID: ServerID?,
        externalMusicService: (any AgentExternalMusicService)?,
        privacyPermissions: AIPrivacyPermissions,
        recommendationIndexExecutionRegistry: RecommendationIndexExecutionRegistry
    ) async throws -> ToolResult {
        let legacyServerScope = serverID.map { Set([$0]) }
        let enabledServerScope = await bridge.enabledServerIDs ?? legacyServerScope
        let enabledServerIDs = enabledServerScope ?? []
        let catalogSources = enabledServerIDs.union([LocalCatalogOverlay.localServerID])
        let orderedCatalogSources = catalogSources.sorted { $0.rawValue < $1.rawValue }
        let allowsMetadata = privacyPermissions.allowsMetadata
        let allowsHistory = privacyPermissions.allowsPlaybackHistory
        let allowsLyrics = privacyPermissions.allowsLyrics
        let allowsFavoritesAndRatings = privacyPermissions.allowsFavoritesAndRatings
        if RecommendationIndexToolService.handles(call.name) {
            return try await RecommendationIndexToolService.execute(
                call,
                descriptor: descriptor,
                catalog: catalog,
                serverID: serverID,
                executionRegistry: recommendationIndexExecutionRegistry
            )
        }
        switch call.name {
        // MARK: Catalog reads
        case "recommend_by_tags":
            return try await TagRecommendationTool.execute(call, descriptor: descriptor, catalog: catalog, serverIDs: orderedCatalogSources)
        case "recommendation_ground_candidates":
            return try await SemanticCollisionRecommendation.execute(
                call,
                descriptor: descriptor,
                catalog: catalog,
                serverIDs: orderedCatalogSources
            )
        case "searchTracks":
            let q = try require(call, "q")
            let list = try await catalog.unifiedSearchTracks(query: q, enabledServerIDs: enabledServerIDs)
            return .ok(call, descriptor, "找到 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
        case "searchAlbums":
            let q = try require(call, "q")
            let list = try await catalog.unifiedSearchAlbums(query: q, enabledServerIDs: enabledServerIDs)
            return .ok(call, descriptor, "找到 \(list.count) 张专辑", .albumCards(list.map { AlbumCard(globalID: $0.globalID, title: $0.title, artistName: $0.artistName) }))
        case "searchArtists":
            let q = try require(call, "q")
            let list = try await catalog.unifiedSearchArtists(query: q, enabledServerIDs: enabledServerIDs)
            let cards = list.prefix(30).map {
                ArtistCard(globalID: $0.globalID, name: $0.name, albumCount: $0.albumCount)
            }
            return .ok(call, descriptor, "找到 \(list.count) 位艺术家", .artistCards(Array(cards)))
        case "getTrack":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            guard let track = try await catalog.getTrack(gid) else {
                return .fail(call, descriptor, "单曲不存在")
            }
            return .ok(call, descriptor, track.title, .text("\(track.title) · \(track.artistName)"))
        case "getAlbum":
            let gid = try await requireAlbumID(call, "albumID", catalog: catalog, serverScope: enabledServerScope)
            guard let album = try await catalog.getAlbum(gid) else { return .fail(call, descriptor, "专辑不存在") }
            return .ok(call, descriptor, "已获取专辑", .albumCards([AlbumCard(globalID: gid, title: album.title, artistName: album.artistName)]))
        case "getArtist":
            let gid = try await requireArtistID(call, "artistID", catalog: catalog, serverScope: enabledServerScope)
            guard let artist = try await catalog.getArtist(gid) else { return .fail(call, descriptor, "艺术家不存在") }
            return .ok(call, descriptor, "已获取艺术家", .artistCards([ArtistCard(globalID: gid, name: artist.name, albumCount: artist.albumCount)]))
        case "getFavorites":
            let list = try await catalog.unifiedFavorites(enabledServerIDs: enabledServerIDs)
            return .ok(call, descriptor, "收藏 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
        case "getRecentHistory":
            let limit = (try? intParam(call, "limit")) ?? 50
            let list = try await catalog.getRecentHistory(serverIDs: catalogSources, limit: max(1, limit))
            return .ok(call, descriptor, "最近播放 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
        case "getLeastPlayed", "library_get_least_played":
            let limit = (try? intParam(call, "limit")) ?? 50
            let list = try await catalog.getLeastPlayed(serverIDs: catalogSources, limit: max(1, limit))
            return .ok(call, descriptor, "最少播放 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
        case "getDownloadedTracks", "library_get_downloaded":
            let list = try await catalog.getDownloadedTracks().filter { catalogSources.contains($0.globalID.serverID) }
            return .ok(call, descriptor, "已下载 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
        case "getSimilarTracks":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            let list = try await catalog.getSimilarTracks(gid)
            return .ok(call, descriptor, "相似 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
        case "getCurrentTrack":
            if let track = await bridge.currentTrack() {
                return .ok(call, descriptor, track.title, .text("\(track.title) · \(track.artistName)"))
            }
            return .ok(call, descriptor, "当前无播放", .text("当前没有正在播放的歌曲"))
        case "getCurrentQueue":
            let queue = await bridge.currentQueue()
            return .ok(call, descriptor, "队列 \(queue.count) 首", .text("队列共 \(queue.count) 首"))

        // MARK: 最终展示协议
        case "result_present_tracks":
            let gids = try await requireTrackIDs(call, "trackIDs", catalog: catalog, serverScope: enabledServerScope)
            var resolvedCards: [TrackCard] = []
            for id in gids {
                if let track = try? await catalog.getTrack(id) {
                    resolvedCards.append(TrackCard.from(track))
                }
            }
            let cards = resolvedCards
            let kind = call.optionalString("kind")?.lowercased()
            if kind == "disambiguation" {
                return .ok(call, descriptor, "已列出 \(cards.count) 个匹配供选择", .trackCards(cards), presentationRole: .disambiguation)
            }
            return .ok(call, descriptor, "已确定最终展示 \(cards.count) 首", .trackCards(cards), presentationRole: .finalResult)

        // MARK: Playback
        case "playTrack":
            let gid = try parsePlaybackTrackID(call, "trackID", serverScope: enabledServerScope)
            let localTrack = try? await catalog.getTrack(gid)
            let detail = allowsMetadata ? localTrack.map { "\($0.title) · \($0.artistName)" } ?? "在线曲目" : "已开始播放"
            // 本地目录没有这首歌时直接走服务器在线流播，不要求先同步/下载。
            // 必须在这里分流：playTrackWithReceipt 的默认顺序是先本地播放器，
            // 只要本地播放器对任意 ID 都返回成功，服务器回退就永远不会发生。
            guard localTrack != nil else {
                let payload: AgentMessage = .actionPreview(title: "播放", detail: detail)
                if await bridge.playServerTrack(globalID: gid) {
                    return mutationToolResult(call, descriptor, .confirmed("开始播放（服务器在线流播）"), payload: payload)
                }
                return mutationToolResult(
                    call,
                    descriptor,
                    .failed("未找到该歌曲：服务器上也没有这首歌；请先用 server_search 确认可播放的曲目"),
                    payload: payload
                )
            }
            return mutationToolResult(call, descriptor, await bridge.playTrackWithReceipt(globalID: gid), payload: .actionPreview(title: "播放", detail: detail))
        case "playAlbum":
            let gid = try await requireAlbumID(call, "albumID", catalog: catalog, serverScope: enabledServerScope)
            let album = try? await catalog.getAlbum(gid)
            let detail = allowsMetadata
                ? album.map { "\($0.title) · \($0.artistName)" } ?? "专辑"
                : "已开始播放专辑"
            return mutationToolResult(call, descriptor, await bridge.playAlbumWithReceipt(globalID: gid), payload: .actionPreview(title: "播放专辑", detail: detail))
        case "playPlaylist":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            let playlistName = (try? await catalog.getPlaylist(gid))??.0.name ?? "歌单"
            let detail = allowsMetadata ? playlistName : "已开始播放歌单"
            return mutationToolResult(call, descriptor, await bridge.playPlaylistWithReceipt(globalID: gid), payload: .actionPreview(title: "播放歌单", detail: detail))
        case "pause":
            return mutationToolResult(call, descriptor, await bridge.pause())
        case "resume":
            return mutationToolResult(call, descriptor, await bridge.resume())
        case "seek":
            let seconds = try doubleParam(call, "seconds")
            return mutationToolResult(call, descriptor, await bridge.seek(seconds: seconds))
        case "next":
            return mutationToolResult(call, descriptor, await bridge.next())
        case "previous":
            return mutationToolResult(call, descriptor, await bridge.previous())
        case "addToQueue":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.addToQueue(globalID: gid))
        case "playNext":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.playNext(globalID: gid))
        case "replaceQueue":
            let gids = try await requireTrackIDs(call, "trackIDs", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.replaceQueue(globalIDs: gids))
        case "removeFromQueue", "queue_remove":
            let index = try intParam(call, "index")
            return mutationToolResult(call, descriptor, await bridge.removeFromQueue(at: index))
        case "reorderQueue":
            let from = try intParam(call, "from")
            let to = try intParam(call, "to")
            return mutationToolResult(call, descriptor, await bridge.reorderQueue(from: from, to: to))
        case "clearQueue":
            return mutationToolResult(call, descriptor, await bridge.clearQueue())

        // MARK: Playlist
        case "listPlaylists", "playlist_list":
            let list = try await catalog.listPlaylists().filter { enabledServerIDs.contains($0.globalID.serverID) }
            if list.isEmpty {
                return .ok(call, descriptor, "歌单 0 个", .text("当前没有歌单"))
            }
            // 名字后带 GlobalPlaylistID（格式「服务器ID:歌单ID」），供 playback_play_playlist 等直接使用。
            let limit = min(max((try? intParam(call, "limit")) ?? 100, 1), 100)
            let cards = list.prefix(limit).map {
                PlaylistCard(
                    globalID: $0.globalID,
                    name: $0.name,
                    trackCount: $0.trackIDs.count,
                    isReadOnly: $0.isReadOnly
                )
            }
            return .ok(call, descriptor, "歌单 \(list.count) 个", .playlistCards(Array(cards)))
        case "getPlaylist":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            guard let (playlist, tracks) = try await catalog.getPlaylist(gid) else {
                return .fail(call, descriptor, "歌单不存在")
            }
            return .ok(call, descriptor, playlist.name, .playlistProposal(name: playlist.name, tracks: tracks.map { TrackCard.from(CatalogTrackSummary(globalID: GlobalID(serverID: gid.serverID, remoteID: $0.id.rawValue), title: $0.title, artistName: $0.artistName, albumTitle: $0.albumTitle, duration: $0.duration, isFavorite: $0.isFavorite, userRating: 0, isDownloaded: false)) }))
        case "createPlaylist":
            let name = try require(call, "name")
            return await createPlaylistToolResult(
                call,
                descriptor: descriptor,
                name: name,
                bridge: bridge,
                catalog: catalog
            )
        case "renamePlaylist", "playlist_rename":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            let name = try require(call, "name")
            return mutationToolResult(call, descriptor, await bridge.renamePlaylist(globalID: gid, name: name))
        case "addTracksToPlaylist":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            try await requireReadOnlyPlaylist(gid, catalog: catalog)
            let gids = try await requireTrackIDs(call, "trackIDs", catalog: catalog, serverScope: enabledServerScope)
            return await addTracksToPlaylistToolResult(
                call,
                descriptor: descriptor,
                playlistGID: gid,
                trackGIDs: gids,
                bridge: bridge,
                catalog: catalog
            )
        case "removeTracksFromPlaylist", "playlist_remove_songs":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            try await requireReadOnlyPlaylist(gid, catalog: catalog)
            let indices = try intsParam(call, "indices")
            return mutationToolResult(call, descriptor, await bridge.removeTracksFromPlaylist(playlistGID: gid, atIndices: indices))
        case "reorderPlaylist", "playlist_move":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            try await requireReadOnlyPlaylist(gid, catalog: catalog)
            let from = try intParam(call, "from")
            let to = try intParam(call, "to")
            return mutationToolResult(call, descriptor, await bridge.reorderPlaylist(playlistGID: gid, from: from, to: to))
        case "duplicatePlaylist", "playlist_duplicate":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.duplicatePlaylist(playlistGID: gid))
        case "mergePlaylists", "playlist_merge":
            let gids = try await requirePlaylistIDs(call, "sourceIDs", catalog: catalog, serverScope: enabledServerScope)
            let name = try require(call, "name")
            return mutationToolResult(call, descriptor, await bridge.mergePlaylists(sourceGIDs: gids, into: name))
        case "deletePlaylist", "playlist_delete":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            let resolved = try await catalog.getPlaylist(gid)
            guard let playlist = resolved?.0 else {
                return .fail(call, descriptor, "歌单不存在，未执行删除")
            }
            let mutation = await bridge.deletePlaylist(globalID: gid)
            guard mutation.succeeded else {
                return mutationToolResult(call, descriptor, mutation)
            }
            // The bridge's confirmed state means the connector verified remote
            // deletion. Re-read the local canonical store so the Runtime fact
            // covers both halves instead of trusting the mutation prose.
            let locallyDeleted = ((try? await catalog.getPlaylist(gid)) ?? nil) == nil
            guard locallyDeleted else {
                return .fail(call, descriptor, "服务器已删除，但本地目录仍能读取歌单；请刷新后核验")
            }
            return .ok(
                call,
                descriptor,
                "已删除歌单「\(playlist.name)」",
                facts: [
                    "playlist.deleted.verified": "true",
                    "playlist.deleted.globalID": gid.description,
                    "playlist.deleted.name": playlist.name,
                    "playlist.deleted.trackCount": String(playlist.trackIDs.count),
                ]
            )

        // MARK: Annotation
        case "likeTrack":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.likeTrack(globalID: gid))
        case "unlikeTrack":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.unlikeTrack(globalID: gid))
        case "favoriteAlbum":
            let gid = try await requireAlbumID(call, "albumID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.favoriteAlbum(globalID: gid))
        case "unfavoriteAlbum":
            let gid = try await requireAlbumID(call, "albumID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.unfavoriteAlbum(globalID: gid))
        case "favoriteArtist":
            let gid = try await requireArtistID(call, "artistID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.favoriteArtist(globalID: gid))
        case "unfavoriteArtist":
            let gid = try await requireArtistID(call, "artistID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.unfavoriteArtist(globalID: gid))
        case "setRating":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            let rating = try intParam(call, "rating")
            return mutationToolResult(call, descriptor, await bridge.setRating(globalID: gid, rating: min(max(rating, 1), 5)))
        case "clearRating":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.clearRating(globalID: gid))
        case "rating_set":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            // value 是 integer schema；intParam 优先 call.int（原生 number 4.0 → 4），
            // 避免走字符串投影 "4.0" 导致 Int 失败而误判为清除评分。
            let value = try intParam(call, "value")
            if value > 0 {
                return mutationToolResult(call, descriptor, await bridge.setRating(globalID: gid, rating: min(max(value, 1), 5)))
            }
            return mutationToolResult(call, descriptor, await bridge.clearRating(globalID: gid))
        case "preference_set_disliked":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            let value = try boolParam(call, "value")
            guard ToolExecutionContext.permitsMutationCommit else {
                return .fail(call, descriptor, "所属 AI 运行已取消，未修改偏好")
            }
            try await catalog.setDisliked(gid, value: value, source: "agent")
            return .ok(
                call,
                descriptor,
                value ? "已标记不喜欢；不会再出现在自动推荐中，但仍可搜索与显式点播" : "已取消不喜欢"
            )
        case "library_get_disliked":
            let limit = min(max((try? intParam(call, "limit")) ?? 50, 1), 200)
            let tracks = try await catalog.dislikedTracks(serverIDs: catalogSources, limit: limit)
            guard !tracks.isEmpty else {
                return .ok(call, descriptor, "没有标记不喜欢的歌曲", .text("当前没有歌曲被标记为不喜欢。"))
            }
            let text = "不喜欢 \(tracks.count) 首：" + tracks.prefix(20)
                .map { "《\($0.title)》-\($0.artistName)" }
                .joined(separator: "、")
            return .ok(call, descriptor, text, .trackCards(tracks.map(TrackCard.from)))
        case "music_get_public_evidence":
            let rawTrackID = call.optionalString("trackID")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let track: Track
            if let rawTrackID, !rawTrackID.isEmpty {
                let gid = try parsePlaybackTrackID(call, "trackID", serverScope: enabledServerScope)
                guard let found = try await catalog.getTrack(gid) else {
                    return .fail(call, descriptor, "找不到歌曲；请先用 library_search 获取真实 trackID")
                }
                track = found
            } else if let current = await bridge.currentTrack() {
                track = current
            } else {
                return .fail(call, descriptor, "当前没有正在播放的歌曲；请传入 trackID")
            }
            let gid = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
            guard let externalMusicService else {
                return .fail(call, descriptor, "公开音乐资料服务不可用")
            }
            let refresh = (try? boolParam(call, "refresh")) ?? false
            let result = await externalMusicService.enrich(track: track, globalID: gid, forceRefresh: refresh)
            let text = Self.publicEvidenceBrief(result: result)
            var evidence = Self.communityEvidence(from: result)
            let hasCommunityEvidence = !evidence.isEmpty
            if !hasCommunityEvidence {
                evidence.append(AgentEvidence(
                    source: .localCatalog,
                    provenance: "tool:music_get_public_evidence",
                    confidence: 1,
                    entityID: gid.description,
                    claim: "暂无可核验的大众评价数据。"
                ))
            }
            return .ok(
                call,
                descriptor,
                hasCommunityEvidence ? "已获取公开音乐资料证据" : "暂无公开音乐资料证据",
                .text(text),
                facts: ["publicEvidence.community": hasCommunityEvidence ? "available" : "unavailable"],
                evidence: evidence
            )

        // MARK: Server
        case "listServers":
            let servers = await bridge.listServers()
            return .ok(call, descriptor, "服务器 \(servers.count) 个", .text(servers.map { $0.displayName }.joined(separator: "、")))
        case "getActiveServer":
            if let server = await bridge.getActiveServer() {
                return .ok(call, descriptor, server.displayName, .text(server.displayName))
            }
            return .ok(call, descriptor, "未连接服务器", .text("当前未连接服务器"))
        case "testServerConnection":
            let sid = try requireServerID(call, "serverID")
            let ok = await bridge.testServerConnection(serverID: sid)
            return ok
                ? .ok(call, descriptor, "连接成功")
                : .fail(call, descriptor, "连接失败：服务器无响应、凭据失效或目标不存在")
        case "addServer":
            let name = try require(call, "displayName")
            let url = try require(call, "baseURL")
            // token 不进入模型；实际凭据由原生表单采集。
            return mutationToolResult(call, descriptor, await bridge.addServer(displayName: name, baseURL: url, username: "", token: ""))
        case "updateServer":
            let sid = try requireServerID(call, "serverID")
            return mutationToolResult(call, descriptor, await bridge.updateServer(serverID: sid, displayName: nil, baseURL: nil, username: nil, token: nil))
        case "switchServer", "server_switch":
            let sid = try requireServerID(call, "serverID")
            return mutationToolResult(call, descriptor, await bridge.switchServer(serverID: sid))
        case "refreshLibrary":
            return mutationToolResult(call, descriptor, await bridge.refreshLibrary())
        case "getSyncStatus":
            let statuses = await bridge.getSyncStatus()
            return .ok(call, descriptor, "同步状态 \(statuses.count) 个", .text(statuses.map { "\($0.serverID.rawValue): \($0.isRunning ? "同步中" : "空闲")" }.joined(separator: "；")))
        case "removeServer", "server_remove":
            let sid = try requireServerID(call, "serverID")
            return mutationToolResult(call, descriptor, await bridge.removeServer(serverID: sid))

        // MARK: 规范命名工具

        // 本地库查询
        case "library_get_summary":
            // CatalogIndex is the authoritative entity-count source. Its
            // aggregation keys are Global IDs, so same-named artists or
            // albums remain distinct entities instead of being merged by
            // display text.
            let index = try await catalog.makeCatalogIndex(serverIDs: catalogSources)
            let favoriteText = allowsFavoritesAndRatings
                ? "、\(try await catalog.unifiedFavorites(enabledServerIDs: enabledServerIDs).count) 首收藏"
                : ""
            return .ok(call, descriptor, "\(index.songCount) 首歌曲、\(index.artistCount) 位艺术家、\(index.albumCount) 张专辑\(favoriteText)",
                       .text("\(index.songCount) 首歌曲 · \(index.artistCount) 位艺术家 · \(index.albumCount) 张专辑\(favoriteText)"))
        case "library_get_artists":
            let limit = min(max((try? intParam(call, "limit")) ?? 100, 1), 500)
            let artists = try await catalog.allArtists(serverID: nil)
                .filter { catalogSources.contains($0.serverID) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            guard !artists.isEmpty else {
                return .ok(call, descriptor, "艺术家 0 位", .text("当前资料库没有艺术家"))
            }
            let cards = artists.prefix(limit).map {
                ArtistCard(
                    globalID: GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue),
                    name: $0.name,
                    albumCount: $0.albumCount
                )
            }
            return .ok(call, descriptor, "艺术家 \(cards.count) 位", .artistCards(cards))
        case "library_get_albums":
            let limit = min(max((try? intParam(call, "limit")) ?? 100, 1), 500)
            let albums = try await catalog.allAlbums(serverID: nil)
                .filter { catalogSources.contains($0.serverID) }
                .sorted {
                    let titleOrder = $0.title.localizedCaseInsensitiveCompare($1.title)
                    return titleOrder == .orderedSame
                        ? $0.artistName.localizedCaseInsensitiveCompare($1.artistName) == .orderedAscending
                        : titleOrder == .orderedAscending
                }
            let cards = albums.prefix(limit).map {
                AlbumCard(
                    globalID: GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue),
                    title: $0.title,
                    artistName: $0.artistName
                )
            }
            if cards.isEmpty {
                return .ok(call, descriptor, "专辑 0 张", .text("当前资料库没有专辑"))
            }
            return .ok(call, descriptor, "专辑 \(cards.count) 张", .albumCards(cards))
        case "library_search":
            let query = try require(call, "query")
            let limit = (try? intParam(call, "limit")) ?? 30
            let kind = (try? require(call, "kind"))?.lowercased() ?? "all"
            let onlyFavorites = (try? boolParam(call, "onlyFavorites")) ?? false
            let onlyOffline = (try? boolParam(call, "onlyOffline")) ?? false
            let safeLimit = min(max(limit, 1), 100)
            var tracks = try await catalog.unifiedSearchTracks(query: query, enabledServerIDs: enabledServerIDs)
            if onlyFavorites { tracks = tracks.filter(\.isFavorite) }
            if onlyOffline { tracks = tracks.filter(\.isDownloaded) }
            if kind == "song" || kind == "all" {
                var fullTracks: [Track] = []
                for summary in tracks {
                    if let track = try await catalog.getTrack(summary.globalID) {
                        fullTracks.append(track)
                    }
                }
                let list = Array(TrackQuality.deduplicatedPreferringQuality(fullTracks).prefix(safeLimit))
                if !list.isEmpty {
                    return .ok(call, descriptor, "歌曲 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
                }
            }
            if kind == "album" || kind == "all" {
                let albums = try await catalog.unifiedSearchAlbums(query: query, enabledServerIDs: enabledServerIDs)
                if !albums.isEmpty {
                    return .ok(call, descriptor, "专辑 \(albums.count) 张", .albumCards(albums.prefix(safeLimit).map { AlbumCard(globalID: $0.globalID, title: $0.title, artistName: $0.artistName) }))
                }
            }
            if kind == "artist" || kind == "all" {
                let artists = try await catalog.unifiedSearchArtists(query: query, enabledServerIDs: enabledServerIDs)
                if !artists.isEmpty {
                    return .ok(call, descriptor, "艺术家 \(artists.count) 位", .artistCards(artists.prefix(safeLimit).map {
                        ArtistCard(globalID: $0.globalID, name: $0.name, albumCount: $0.albumCount)
                    }))
                }
            }
            if kind == "playlist" || kind == "all" {
                let playlists = try await catalog.listPlaylists().filter { enabledServerIDs.contains($0.globalID.serverID) }
                let hits = playlists.filter { $0.name.localizedCaseInsensitiveContains(query) }
                if !hits.isEmpty {
                    return .ok(call, descriptor, "歌单 \(hits.count) 个", .playlistCards(hits.prefix(safeLimit).map {
                        PlaylistCard(globalID: $0.globalID, name: $0.name, trackCount: $0.trackIDs.count, isReadOnly: $0.isReadOnly)
                    }))
                }
            }
            return .ok(
                call,
                descriptor,
                "未找到匹配结果",
                .text("音乐库中未找到与「\(query)」匹配的内容。")
            )
        case "library_resolve_entity":
            let query = try require(call, "query")
            let kind = (try? require(call, "kind"))?.lowercased() ?? "all"
            let limit = min(max((try? intParam(call, "limit")) ?? 5, 1), 20)
            if kind == "song" || kind == "track" || kind == "all" {
                let summaries = try await catalog.unifiedSearchTracks(query: query, enabledServerIDs: enabledServerIDs)
                var tracks: [Track] = []
                for summary in summaries.prefix(limit) {
                    if let track = try await catalog.getTrack(summary.globalID) {
                        tracks.append(track)
                    }
                }
                if !tracks.isEmpty {
                    return .ok(call, descriptor, "解析到歌曲 \(tracks.count) 首", .trackCards(tracks.map(TrackCard.from)))
                }
            }
            if kind == "album" || kind == "all" {
                let albums = try await catalog.unifiedSearchAlbums(query: query, enabledServerIDs: enabledServerIDs)
                if !albums.isEmpty {
                    return .ok(call, descriptor, "解析到专辑 \(min(albums.count, limit)) 张", .albumCards(albums.prefix(limit).map { AlbumCard(globalID: $0.globalID, title: $0.title, artistName: $0.artistName) }))
                }
            }
            if kind == "artist" || kind == "all" {
                let artists = try await catalog.unifiedSearchArtists(query: query, enabledServerIDs: enabledServerIDs)
                if !artists.isEmpty {
                    return .ok(call, descriptor, "解析到艺术家 \(min(artists.count, limit)) 位", .artistCards(artists.prefix(limit).map {
                        ArtistCard(globalID: $0.globalID, name: $0.name, albumCount: $0.albumCount)
                    }))
                }
            }
            if kind == "playlist" || kind == "all" {
                let playlists = try await catalog.listPlaylists().filter { enabledServerIDs.contains($0.globalID.serverID) }
                let hits = playlists.filter { $0.name.localizedCaseInsensitiveContains(query) }
                if !hits.isEmpty {
                    return .ok(call, descriptor, "解析到歌单 \(min(hits.count, limit)) 个", .playlistCards(hits.prefix(limit).map {
                        PlaylistCard(globalID: $0.globalID, name: $0.name, trackCount: $0.trackIDs.count, isReadOnly: $0.isReadOnly)
                    }))
                }
            }
            return .fail(call, descriptor, "没有解析到匹配的实体")
        case "library_get_songs_batch":
            let gids = try await requireTrackIDs(call, "trackIDs", catalog: catalog, serverScope: enabledServerScope)
            var tracks: [Track] = []
            for gid in gids {
                if let track = try await catalog.getTrack(gid) { tracks.append(track) }
            }
            return .ok(call, descriptor, "批量读取歌曲 \(tracks.count) 首", .trackCards(tracks.map(TrackCard.from)))
        case "library_select_tracks":
            // 集合查询：一次完成 筛选 + 排序 + 去重 + 限量，避免模型逐个歌手搜索凑数。
            let limit = min(max((try? intParam(call, "limit")) ?? 50, 1), 100)
            let languages = try listParam(call, "languages")
            let genres = try listParam(call, "genres")
            let artists = try listParam(call, "artists")
            let yearFrom = try? intParam(call, "yearFrom")
            let yearTo = try? intParam(call, "yearTo")
            let favoritesOnly = (try? boolParam(call, "favoritesOnly")) ?? false
            let excludeRecentlyPlayed = (try? boolParam(call, "excludeRecentlyPlayed")) ?? false
            let recentDays = (try? intParam(call, "recentDays")) ?? 7
            let excludeTrackIDs = try listParam(call, "excludeTrackIDs")
            // playableOnly 已弃用（deprecated）：不因瞬时未缓存 streamURL 排除可播放歌曲。
            _ = (try? boolParam(call, "playableOnly")) ?? false
            let sort = (try? require(call, "sort"))?.lowercased() ?? "popularityProxy"
            var tracks = try await catalog.unifiedTracks(enabledServerIDs: enabledServerIDs)
            // Favorite filtering is a local query predicate, not an external
            // disclosure permission. `allTracks` materializes the track
            // payload and therefore does not include the separate favorites
            // table; always load the local IDs so an explicit favoritesOnly
            // request works even when the Provider is not allowed to receive
            // favorites/ratings.
            let favoriteIDs = Set((try? await catalog.unifiedFavorites(enabledServerIDs: enabledServerIDs))?.map(\.globalID) ?? [])
            let gidOf: (Track) -> GlobalID = { GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue) }
            if favoritesOnly {
                tracks = tracks.filter { $0.isFavorite || favoriteIDs.contains(gidOf($0)) }
            }
            if !genres.isEmpty {
                tracks = tracks.filter { track in
                    track.genres.contains { genre in
                        genres.contains { $0.localizedCaseInsensitiveContains(genre) || genre.localizedCaseInsensitiveContains($0) }
                    }
                }
            }
            if !artists.isEmpty {
                tracks = tracks.filter { track in
                    artists.contains { $0.localizedCaseInsensitiveContains(track.artistName) || track.artistName.localizedCaseInsensitiveContains($0) }
                }
            }
            if let yearFrom { tracks = tracks.filter { ($0.year ?? 0) >= yearFrom } }
            if let yearTo { tracks = tracks.filter { ($0.year ?? 9999) <= yearTo } }
            // playableOnly 不再按瞬时 streamURL 过滤：Auralis 播放时会向服务器刷新/在线流播，
            // streamURL == nil 不表示不可播放。真正“不可播放”需要服务器实体/刷新失败等证据。
            if !excludeTrackIDs.isEmpty {
                let excluded = Set(excludeTrackIDs)
                tracks = tracks.filter {
                    !excluded.contains(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue).description)
                }
            }

            // 语言过滤：语言字段缺失时（内嵌标签未写 language）不硬性排除，
            // 回退为“热度优先的候选”，让模型从真实候选中做语义选择，而不是逐个歌手搜索。
            var languageNote = ""
            if !languages.isEmpty {
                let filtered = tracks.filter { track in
                    guard let language = track.language, !language.isEmpty else { return false }
                    return languages.contains { Self.languageMatches($0, language) }
                }
                if !filtered.isEmpty {
                    // 有语言标签：严格按语言过滤（即使数量少也不混入其他语言）。
                    tracks = filtered
                } else {
                    // 完全没有语言标签：不硬性排除，按热度返回候选供模型语义判断。
                    languageNote = "（未检测到语言标签，已按热度返回候选，请按歌曲名/艺术家判断语言）"
                }
            }

            // 热度代理只读取当前获准的个人维度。关闭历史时不查询播放统计，
            // 也不让最近播放影响过滤、排序或候选集合。
            let popularity = allowsHistory
                ? (try? await catalog.popularityScores().filter { catalogSources.contains($0.key.serverID) }) ?? [:]
                : [:]
            let recentIDs = allowsHistory
                ? (try? await catalog.getRecentHistory(serverIDs: catalogSources, limit: 500))?.map(\.globalID) ?? []
                : []
            let recentRank = Dictionary(uniqueKeysWithValues: recentIDs.enumerated().map { ($0.element, $0.offset) })

            if excludeRecentlyPlayed {
                let cutoff = Date().addingTimeInterval(-Double(max(recentDays, 1)) * 86400)
                tracks = tracks.filter { track in
                    guard let pop = popularity[gidOf(track)] else { return true }
                    return pop.lastPlayedAt.map { $0 < cutoff } ?? true
                }
            }

            // Hard Exclusion：只有获准发送收藏/评分时，自动选歌才应用“不喜欢”
            // 过滤。关闭该权限时，私人状态不能通过候选集合间接影响模型。
            if allowsFavoritesAndRatings {
                tracks = await excludingDisliked(tracks, catalog: catalog)
            }

            // No personal permission means this score is constant; the
            // deterministic title tie-break below then becomes the only
            // ordering signal visible to the model.
            func proxyScore(_ track: Track) -> Int {
                let gid = gidOf(track)
                var score = 0
                if allowsHistory {
                    let pop = popularity[gid]
                    let recencyWeight = recentRank[gid].map { max(0, 20 - $0 / 20) } ?? 0
                    score += (pop?.playCount ?? 0) * 3 + recencyWeight
                }
                if allowsFavoritesAndRatings {
                    score += favoriteIDs.contains(gid) ? 2 : 0
                    score += (track.rating ?? 0) / 2
                }
                return score
            }

            switch sort {
            case "favorites":
                tracks.sort { (favoriteIDs.contains(gidOf($0)) ? 1 : 0, $0.title) > (favoriteIDs.contains(gidOf($1)) ? 1 : 0, $1.title) }
            case "recentlyplayed":
                tracks.sort { (recentRank[gidOf($0)] ?? Int.max) < (recentRank[gidOf($1)] ?? Int.max) }
            case "title":
                tracks.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            case "random":
                tracks.shuffle()
            default:
                // Track 模型暂无稳定 addedAt 时间戳：recentlyAdded 不再伪造成随机，
                // 回退到热度代理排序；真正的“最近添加”由 library_get_recently_added 提供。
                tracks.sort { proxyScore($0) > proxyScore($1) }
            }

            tracks = TrackQuality.deduplicatedPreferringQuality(tracks)
            let selected = Array(tracks.prefix(limit))
            guard !selected.isEmpty else {
                return .fail(call, descriptor, "没有符合条件（\([languages.isEmpty ? "" : "语言=" + languages.joined(separator: "/"), genres.isEmpty ? "" : "流派=" + genres.joined(separator: "/"), artists.isEmpty ? "" : "艺术家=" + artists.joined(separator: "/")].filter { !$0.isEmpty }.joined(separator: "，"))）的歌曲")
            }
            let cards = selected.map { track in
                TrackCard(
                    globalID: gidOf(track),
                    title: track.title,
                    artistName: track.artistName,
                    albumTitle: track.albumTitle,
                    duration: track.duration,
                    // The local predicate may use the favorite table even
                    // when external disclosure is disabled, but the
                    // provider-facing card must not reveal that private bit.
                    isFavorite: allowsFavoritesAndRatings
                        && (track.isFavorite || favoriteIDs.contains(gidOf(track)))
                )
            }
            let detail = selected.prefix(40).map { track -> String in
                let pop = popularity[gidOf(track)]
                var parts = ["《\(track.title)》-\(track.artistName)（\(gidOf(track).description)）"]
                if let year = track.year { parts.append("\(year)年") }
                if let language = track.language, !language.isEmpty { parts.append("\(language)") }
                if allowsHistory, let pop {
                    parts.append("播放\(pop.playCount)次")
                }
                if allowsFavoritesAndRatings, track.isFavorite { parts.append("收藏") }
                return parts.joined(separator: "·")
            }.joined(separator: "；")
            let summary = "候选 \(selected.count) 首（\(sort == "popularityProxy" ? "按本地热度代理排序" : sort)）\(languageNote)；\(detail)"
            return .ok(call, descriptor, summary, .trackCards(cards))

        case "library_get_song":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            guard let track = try await catalog.getTrack(gid) else { return .fail(call, descriptor, "单曲不存在") }
            let downloaded = (try? await catalog.getDownloadedTracks(serverID: gid.serverID).contains { $0.globalID == gid }) ?? false
            return .ok(call, descriptor, track.title, .text(Self.songDetailLine(
                track,
                downloaded: downloaded,
                allowsFavoritesAndRatings: allowsFavoritesAndRatings
            )))
        case "music_appreciate":
            let rawTrackID = call.optionalString("trackID")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let track: Track
            if let rawTrackID, !rawTrackID.isEmpty {
                let gid = try parsePlaybackTrackID(call, "trackID", serverScope: enabledServerScope)
                guard let found = try await catalog.getTrack(gid) else {
                    return .fail(call, descriptor, "找不到要鉴赏的歌曲；请先用 library_search 获取真实 trackID")
                }
                track = found
            } else if let current = await bridge.currentTrack() {
                track = current
            } else {
                return .fail(call, descriptor, "当前没有正在播放的歌曲；请先播放歌曲，或先用 library_search 找到歌曲后传入 trackID")
            }

            let gid = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
            let popularity = allowsHistory
                ? (try? await catalog.popularityScores(serverID: track.serverID))?[gid]
                : nil
            let downloaded = (try? await catalog.getDownloadedTracks(serverID: track.serverID).contains { $0.globalID == gid }) ?? false
            let isDisliked = allowsFavoritesAndRatings
                ? (try? await catalog.isDisliked(gid)) ?? false
                : false
            let external = await externalMusicService?.enrich(track: track, globalID: gid)
            // 真实歌词状态：有歌词 / 已确认无歌词 / 尚未确认；隐私不允许发送正文时
            // 报告 availableButPrivate，绝不把“有歌词”硬编码成 unavailable。
            let rawLyricsState = await bridge.lyricsState(for: gid)
            let lyricsState: AgentLyricsState = rawLyricsState == .available && !allowsLyrics ? .availableButPrivate : rawLyricsState
            let text = Self.appreciationBrief(
                track: track,
                globalID: gid,
                popularity: popularity,
                downloaded: downloaded,
                isDisliked: isDisliked,
                allowsHistory: allowsHistory,
                allowsFavoritesAndRatings: allowsFavoritesAndRatings,
                lyricsState: lyricsState,
                external: external
            )
            let hasCommunityEvidence = external?.metrics.hasCommunityEvidence == true
            var evidence = [
                AgentEvidence(
                    source: .localCatalog,
                    provenance: "tool:music_appreciate",
                    confidence: 1,
                    entityID: gid.description,
                    claim: "已从本地目录核验《\(track.title)》的曲目元数据。"
                ),
            ]
            if allowsHistory {
                evidence.append(AgentEvidence(
                    source: .derivedLocalStatistic,
                    provenance: "localCatalog:authorized-user-state",
                    confidence: 1,
                    entityID: gid.description,
                    claim: "本地播放数据：播放 \(popularity?.playCount ?? 0) 次。",
                    requiredDisclosureCategories: [.playbackHistory]
                ))
            }
            if allowsFavoritesAndRatings {
                evidence.append(AgentEvidence(
                    source: .derivedLocalStatistic,
                    provenance: "localCatalog:authorized-user-state",
                    confidence: 1,
                    entityID: gid.description,
                    claim: "本地偏好数据：\(track.isFavorite ? "已收藏" : "未收藏")\(track.rating.map { "，个人评分 \($0)/5" } ?? "")\(isDisliked ? "，已标记不喜欢" : "")。",
                    requiredDisclosureCategories: [.favoritesAndRatings]
                ))
            }
            if let external {
                evidence.append(contentsOf: Self.communityEvidence(from: external))
            }
            return .ok(
                call,
                descriptor,
                "已准备《\(track.title)》的鉴赏素材",
                .text(text),
                facts: [
                    "appreciation.metadata": "available",
                    "appreciation.lyrics": lyricsState.rawValue,
                    "appreciation.privateData": (allowsHistory || allowsFavoritesAndRatings) ? "available" : "hidden",
                    "appreciation.community": hasCommunityEvidence ? "available" : "unavailable",
                ],
                evidence: evidence
            )
        case "library_get_album":
            let gid = try await requireAlbumID(call, "albumID", catalog: catalog, serverScope: enabledServerScope)
            guard let album = try await catalog.getAlbum(gid) else { return .fail(call, descriptor, "专辑不存在") }
            let tracks = try await catalog.tracksForAlbum(gid)
            return .ok(call, descriptor, album.title, .text("\(album.title) · \(album.artistName) · \(tracks.count) 首"))
        case "library_get_artist":
            let gid = try await requireArtistID(call, "artistID", catalog: catalog, serverScope: enabledServerScope)
            guard let artist = try await catalog.getArtist(gid) else { return .fail(call, descriptor, "艺术家不存在") }
            let tracks = try await catalog.tracksForArtist(gid)
            return .ok(call, descriptor, artist.name, .text("\(artist.name) · \(tracks.count) 首歌曲"))
        case "library_get_playlist":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            guard let (playlist, tracks) = try await catalog.getPlaylist(gid) else { return .fail(call, descriptor, "歌单不存在") }
            let offset = max((try? intParam(call, "offset")) ?? 0, 0)
            let limit = min(max((try? intParam(call, "limit")) ?? 50, 1), 200)
            let total = tracks.count
            let safeOffset = min(offset, total)
            let page = Array(tracks.dropFirst(safeOffset).prefix(limit))
            let returned = page.count
            let nextOffset = safeOffset + returned
            let hasMore = nextOffset < total
            let cards = page.map { track in
                TrackCard.from(CatalogTrackSummary(
                    globalID: GlobalID(serverID: gid.serverID, remoteID: track.id.rawValue),
                    title: track.title,
                    artistName: track.artistName,
                    albumTitle: track.albumTitle,
                    duration: track.duration,
                    isFavorite: track.isFavorite,
                    userRating: 0,
                    isDownloaded: false
                ))
            }
            return .ok(
                call,
                descriptor,
                "歌单「\(playlist.name)」共 \(total) 首；本批返回 \(returned) 首，offset=\(safeOffset)，nextOffset=\(nextOffset)，hasMore=\(hasMore)",
                .playlistProposal(name: playlist.name, tracks: cards),
                facts: [
                    "playlist.totalCount": "\(total)",
                    "playlist.offset": "\(safeOffset)",
                    "playlist.returnedCount": "\(returned)",
                    "playlist.nextOffset": "\(nextOffset)",
                    "playlist.hasMore": hasMore ? "true" : "false",
                ]
            )
        case "library_get_recently_played":
            let limit = (try? intParam(call, "limit")) ?? 20
            let list = try await catalog.getRecentHistory(serverIDs: catalogSources, limit: min(max(limit, 1), 100))
            return .ok(call, descriptor, "最近播放 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
        case "library_get_starred":
            let list = try await catalog.unifiedFavorites(enabledServerIDs: enabledServerIDs)
            return .ok(call, descriptor, "收藏 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
        case "library_get_random_songs":
            let limit = (try? intParam(call, "limit")) ?? 10
            let summaries = try await catalog.allTrackSummaries().filter { catalogSources.contains($0.globalID.serverID) }
            let all = allowsFavoritesAndRatings
                ? await excludingDislikedSummaries(summaries, catalog: catalog)
                : summaries
            let sample = Array(all.shuffled().prefix(min(max(limit, 1), 50)))
            return .ok(call, descriptor, "随机 \(sample.count) 首", .trackCards(sample.map(TrackCard.from)))
        case "library_get_similar_songs":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            let list = try await catalog.getSimilarTracks(gid)
            return .ok(call, descriptor, "相似 \(list.count) 首", .trackCards(list.map(TrackCard.from)))
        case "library_get_genres":
            // 流派来自服务器返回的曲目标签（Navidrome 的 getGenres/曲目 genre 字段），
            // 本地按曲目聚合统计；显示名用中文翻译（GenreLocalization）。
            let limit = min(max((try? intParam(call, "limit")) ?? 30, 1), 100)
            let tracks = try await catalog.unifiedTracks(enabledServerIDs: enabledServerIDs)
            var counts: [String: Int] = [:]
            for track in tracks {
                for genre in track.genres {
                    let key = genre.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty else { continue }
                    counts[key, default: 0] += 1
                }
            }
            let sorted = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            guard !sorted.isEmpty else {
                return .fail(call, descriptor, "资料库暂无流派（服务器可能未在音乐文件内写入内嵌流派标签，需在 Navidrome 重新扫描）")
            }
            let text = "共 \(sorted.count) 个流派（歌曲数降序）：" + sorted.prefix(limit)
                .map { "\(GenreLocalization.displayName(for: $0.key)) \($0.value) 首" }
                .joined(separator: "、")
            return .ok(call, descriptor, "\(sorted.count) 个流派", .text(text))
        case "library_get_tracks_by_genre":
            let genre = try require(call, "genre").trimmingCharacters(in: .whitespacesAndNewlines)
            let limit = min(max((try? intParam(call, "limit")) ?? 20, 1), 50)
            let tracks = try await catalog.unifiedTracks(enabledServerIDs: enabledServerIDs)
            let hits = tracks.filter { track in
                track.genres.contains { $0.localizedCaseInsensitiveCompare(genre) == .orderedSame }
            }
            guard !hits.isEmpty else {
                return .fail(call, descriptor, "没有找到属于「\(GenreLocalization.displayName(for: genre))」的歌曲")
            }
            let cards = hits.prefix(limit).map(TrackCard.from)
            return .ok(call, descriptor, "「\(GenreLocalization.displayName(for: genre))」\(hits.count) 首", .trackCards(cards))
        case "library_get_catalog_index":
            // 曲库分类索引：让模型快速了解曲库构成（歌手/专辑/流派/语言/年代），只含元数据。
            let category = (try? require(call, "category"))?.lowercased() ?? "overview"
            let index = try await catalog.makeCatalogIndex(serverIDs: catalogSources)
            let text: String
            switch category {
            case "artists":
                text = "曲库共 \(index.artistCount) 位艺术家（按歌曲数降序）：" + index.artists.prefix(200)
                    .map { "\($0.name)（\($0.songCount) 首/\($0.albumCount) 张）" }.joined(separator: "、")
            case "albums":
                text = "曲库共 \(index.albumCount) 张专辑：" + index.albums.prefix(200)
                    .map { "《\($0.title)》-\($0.artist)\($0.year.map { "（\($0)）" } ?? "")（\($0.songCount) 首）" }.joined(separator: "、")
            case "genres":
                text = "曲库共 \(index.genres.count) 个流派（歌曲数降序）：" + index.genres.prefix(200)
                    .map { "\(GenreLocalization.displayName(for: $0.name))（\($0.songCount) 首）" }.joined(separator: "、")
            case "languages":
                text = "曲库语言分布：" + (index.languages.isEmpty ? "未写入语言标签" : index.languages.prefix(100)
                    .map { "\($0.language)（\($0.songCount) 首）" }.joined(separator: "、"))
            case "years":
                text = "曲库年代分布：" + (index.years.isEmpty ? "无年份信息" : index.years.prefix(100)
                    .map { "\($0.year) 年（\($0.songCount) 首）" }.joined(separator: "、"))
            default:
                text = "曲库共 \(index.songCount) 首歌曲、\(index.artistCount) 位艺术家、\(index.albumCount) 张专辑、\(index.genres.count) 个流派、\(index.languages.count) 种语言。可调用 library_get_catalog_index(category=artists/albums/genres/languages/years) 查看明细。"
            }
            return .ok(call, descriptor, text.prefix(2000).description, .text(text))
        case "library_get_catalog_tracks":
            // 按分类取歌曲清单（artist/album/genre/language/year/favorites/recent/popular/all），
            // 只含元数据（无歌词/海报），供模型按需注入对话后做推荐。
            let category = (try? require(call, "category"))?.lowercased() ?? "all"
            let value = call.optionalString("value")
            let limit = (try? intParam(call, "limit")) ?? 100
            let lines = try await catalog.catalogTracks(
                serverIDs: catalogSources, category: category, value: value, limit: limit
            )
            guard !lines.isEmpty else {
                return .fail(call, descriptor, "该分类下没有歌曲（category=\(category)\(value.map { ", value=\($0)" } ?? "")）")
            }
            func lineText(_ t: CatalogTrackLine) -> String {
                var parts = ["\(t.id)｜《\(t.title)》-\(t.artist)-\(t.album)"]
                if let year = t.year { parts.append("\(year)年") }
                if let language = t.language, !language.isEmpty { parts.append(language) }
                if !t.genres.isEmpty { parts.append(t.genres.prefix(2).map(GenreLocalization.displayName(for:)).joined(separator: "/")) }
                parts.append("\(t.duration)秒")
                if allowsHistory, t.playCount > 0 { parts.append("播放\(t.playCount)次") }
                if allowsFavoritesAndRatings, t.isFavorite { parts.append("收藏") }
                if allowsFavoritesAndRatings, let rating = t.rating { parts.append("评分\(rating)") }
                return parts.joined(separator: "·")
            }
            let text = "「\(category)」\(lines.count) 首：" + lines.map(lineText).joined(separator: "；")
            return .ok(call, descriptor, "「\(category)」\(lines.count) 首", .text(text))

        case "library_find_duplicates":
            let limit = min(max((try? intParam(call, "limit")) ?? 10, 1), 50)
            let all = try await catalog.allTrackSummaries().filter { catalogSources.contains($0.globalID.serverID) }
            var groups: [String: [CatalogTrackSummary]] = [:]
            for summary in all {
                let key = "\(summary.artistName.localizedLowercase)|\(summary.title.localizedLowercase)"
                groups[key, default: []].append(summary)
            }
            let duplicates = groups.values.filter { $0.count > 1 }.prefix(limit)
            let text = duplicates.isEmpty
                ? "未发现疑似重复歌曲"
                : "疑似重复 \(duplicates.count) 组：" + duplicates.map { "《\($0[0].title)》×\($0.count)" }.joined(separator: "、")
            return .ok(call, descriptor, text, .text(text))
        case "library_find_metadata_issues":
            let limit = min(max((try? intParam(call, "limit")) ?? 10, 1), 50)
            let tracks = try await catalog.unifiedTracks(enabledServerIDs: enabledServerIDs)
            var issues: [String] = []
            for track in tracks {
                if track.artistName.trimmingCharacters(in: .whitespaces).isEmpty { issues.append("缺少艺术家：《\(track.title)》") }
                if track.albumTitle.trimmingCharacters(in: .whitespaces).isEmpty { issues.append("缺少专辑：《\(track.title)》") }
                if track.year == nil { issues.append("缺少年份：《\(track.title)》") }
                if track.genres.isEmpty { issues.append("缺少流派：《\(track.title)》") }
                if track.artworkKey == nil { issues.append("缺少封面：《\(track.title)》") }
                if track.duration <= 0 || track.duration > 7200 { issues.append("异常时长：《\(track.title)》") }
            }
            // 同一艺术家存在多个名称写法（按归一化名称分组，同组多种写法即报告）。
            var artistWritings: [String: Set<String>] = [:]
            for track in tracks {
                let normalized = Self.normalizedArtistName(track.artistName)
                guard !normalized.isEmpty else { continue }
                artistWritings[normalized, default: []].insert(track.artistName)
            }
            let multiWritings = artistWritings.filter { $0.value.count > 1 }
            for (_, writings) in multiWritings.prefix(limit) {
                issues.append("艺术家写法不一致：" + writings.sorted().joined(separator: " / "))
            }
            let text = issues.isEmpty
                ? "未发现元数据问题"
                : "发现 \(issues.count) 个问题：" + issues.prefix(limit).joined(separator: "；")
            return .ok(call, descriptor, text, .text(text))
        case "library_find_unplayable":
            let limit = min(max((try? intParam(call, "limit")) ?? 10, 1), 50)
            let tracks = try await catalog.unifiedTracks(enabledServerIDs: enabledServerIDs)
            let downloaded = Set(try await catalog.getDownloadedTracks().filter { catalogSources.contains($0.globalID.serverID) }.map(\.globalID))
            // streamURL == nil 只表示“本地尚未缓存播放地址”，不代表不可播放：
            // App 播放时会向服务器刷新 / 在线流播。这里明确区分，不用“危险歌曲”误导用户。
            let missing = tracks.filter {
                $0.streamURL == nil
                    && !downloaded.contains(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue))
            }.prefix(limit)
            let text = missing.isEmpty
                ? "所有歌曲都有已缓存的播放地址或已离线"
                : "以下 \(missing.count) 首尚未缓存播放地址（播放时 App 会向服务器刷新/在线流播，通常仍可播放）：" + missing.map { "《\($0.title)》" }.joined(separator: "、")
            return .ok(call, descriptor, text, .text(text))
        case "smart_queue_generate":
            // 只返回队列预览，不替换当前队列；由 queue_replace 直接应用（permissive runtime 无需二次确认）。
            let limit = min(max((try? intParam(call, "limit")) ?? 20, 1), 100)
            let all = try await catalog.unifiedTracks(enabledServerIDs: enabledServerIDs)
            let recent = allowsHistory
                ? Set(try await catalog.getRecentHistory(serverIDs: catalogSources, limit: 50).map(\.globalID))
                : []
            let base = allowsFavoritesAndRatings
                ? await excludingDisliked(all, catalog: catalog)
                : all
            let candidates = TrackQuality.deduplicatedPreferringQuality(base.filter {
                !allowsHistory || !recent.contains(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue))
            })
            let picks = candidates.shuffled().prefix(limit)
            let text = "智能队列预览 \(picks.count) 首（确认后再替换队列）"
            return .ok(call, descriptor, text, .trackCards(picks.map(TrackCard.from)))

        // 播放
        case "playback_get_state":
            if let track = await bridge.currentTrack() {
                let queue = await bridge.currentQueue()
                return .ok(call, descriptor, "\(track.title) · 队列 \(queue.count) 首", .text("\(track.title) · \(track.artistName) · 队列 \(queue.count) 首"))
            }
            return .ok(call, descriptor, "当前无播放", .text("当前没有正在播放的歌曲"))
        case "playback_play_song":
            let gid = try parsePlaybackTrackID(call, "trackID", serverScope: enabledServerScope)
            // 与 playTrack 一致：本地目录没有该 ID 时直接走服务器在线流播回退。
            guard (try? await catalog.getTrack(gid)) != nil else {
                if await bridge.playServerTrack(globalID: gid) {
                    return mutationToolResult(call, descriptor, .confirmed("开始播放（服务器在线流播）"))
                }
                return mutationToolResult(
                    call,
                    descriptor,
                    .failed("未找到该歌曲：服务器上也没有这首歌；请先用 server_search 确认可播放的曲目")
                )
            }
            return mutationToolResult(call, descriptor, await bridge.playTrackWithReceipt(globalID: gid))
        case "playback_play_album":
            let gid = try await requireAlbumID(call, "albumID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.playAlbumWithReceipt(globalID: gid))
        case "playback_play_artist":
            let gid = try await requireArtistID(call, "artistID", catalog: catalog, serverScope: enabledServerScope)
            let summaries = try await catalog.tracksForArtist(gid)
            let gids = summaries.map(\.globalID)
            guard !gids.isEmpty else { return .fail(call, descriptor, "该艺术家没有可播放的歌曲") }
            return mutationToolResult(call, descriptor, await bridge.replaceQueue(globalIDs: gids))
        case "playback_play_random":
            let limit = min(max((try? intParam(call, "limit")) ?? 24, 1), 200)
            return mutationToolResult(call, descriptor, await bridge.playRandom(limit: limit))
        case "playback_play_playlist":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.playPlaylistWithReceipt(globalID: gid))
        case "playback_pause":
            return mutationToolResult(call, descriptor, await bridge.pause())
        case "playback_resume":
            return mutationToolResult(call, descriptor, await bridge.resume())
        case "playback_next":
            return mutationToolResult(call, descriptor, await bridge.next())
        case "playback_previous":
            return mutationToolResult(call, descriptor, await bridge.previous())
        case "playback_seek":
            let seconds = try doubleParam(call, "seconds")
            return mutationToolResult(call, descriptor, await bridge.seek(seconds: seconds))
        case "playback_set_speed":
            let rate = Float(try doubleParam(call, "rate"))
            return mutationToolResult(call, descriptor, await bridge.setPlaybackRate(rate))
        case "playback_set_sleep_timer":
            let mode = try require(call, "mode")
            let minutes = (try? doubleParam(call, "minutes")) ?? 30
            return mutationToolResult(call, descriptor, await bridge.setSleepTimer(mode: mode, minutes: minutes))
        case "playback_cancel_sleep_timer":
            return mutationToolResult(call, descriptor, await bridge.cancelSleepTimer())
        case "playback_get_sleep_timer":
            let (mode, remaining) = await bridge.getSleepTimer()
            let text = "睡眠定时：\(mode) · 剩余 \(Int(remaining)) 秒"
            return .ok(call, descriptor, text, .text(text))
        case "playback_set_shuffle":
            let enabled = try boolParam(call, "enabled")
            return mutationToolResult(call, descriptor, await bridge.setShuffle(enabled))
        case "playback_set_repeat":
            let modeRaw = try require(call, "mode").lowercased()
            let mode: RepeatMode
            switch modeRaw {
            case "off": mode = .off
            case "all", "queue", "list": mode = .all
            case "one", "single": mode = .one
            default: throw AgentToolError.invalidParameter("mode", modeRaw)
            }
            return mutationToolResult(call, descriptor, await bridge.setRepeatMode(mode))

        // 队列
        case "queue_get":
            let queue = await bridge.currentQueue()
            return .ok(call, descriptor, "队列 \(queue.count) 首", .text(queue.prefix(30).map(\.title).joined(separator: "、")))
        case "queue_append":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.addToQueue(globalID: gid))
        case "queue_append_many":
            let gids = try await requireTrackIDs(call, "trackIDs", catalog: catalog, serverScope: enabledServerScope)
            var completed = 0
            for gid in gids {
                let result = await bridge.addToQueue(globalID: gid)
                guard result.state == .confirmed else {
                    return ToolResult(
                        call: call,
                        permission: descriptor.permission,
                        success: false,
                        summary: "已追加 \(completed)/\(gids.count) 首，第 \(completed + 1) 首\(result.state.statusText)：\(result.summary)",
                        // Earlier confirmed appends cannot be rolled back here;
                        // report partial mutation even if the failing bridge
                        // response itself was a deterministic failure.
                        hasIndeterminateSideEffect: completed > 0 || result.state == .indeterminate || result.state == .submitted,
                        mutationReceipt: result.state
                    )
                }
                completed += 1
            }
            return mutationToolResult(call, descriptor, .confirmed("已确认追加 \(completed) 首到队列"))
        case "queue_play_next":
            let gid = try await requireTrackID(call, "trackID", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.playNext(globalID: gid))
        case "queue_play_next_many":
            let gids = try await requireTrackIDs(call, "trackIDs", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.playNext(globalIDs: gids))
        case "queue_replace":
            let gids = try await requireTrackIDs(call, "trackIDs", catalog: catalog, serverScope: enabledServerScope)
            return mutationToolResult(call, descriptor, await bridge.replaceQueue(globalIDs: gids))
        case "queue_clear":
            return mutationToolResult(call, descriptor, await bridge.clearQueue())
        case "queue_move":
            let from = try intParam(call, "from")
            let to = try intParam(call, "to")
            return mutationToolResult(call, descriptor, await bridge.reorderQueue(from: from, to: to))
        case "queue_shuffle_remaining":
            return mutationToolResult(call, descriptor, await bridge.shuffleRemaining())
        case "queue_save_as_playlist":
            let name = try require(call, "name")
            return mutationToolResult(call, descriptor, await bridge.saveQueueAsPlaylist(name: name))

        // 收藏 / 歌单
        case "favorite_set":
            let type = try require(call, "targetType").lowercased()
            let value = try boolParam(call, "value")
            switch type {
            case "song":
                let gid = try await requireTrackID(call, "targetID", catalog: catalog, serverScope: enabledServerScope)
                return mutationToolResult(call, descriptor, value ? await bridge.likeTrack(globalID: gid) : await bridge.unlikeTrack(globalID: gid))
            case "album":
                let gid = try await requireAlbumID(call, "targetID", catalog: catalog, serverScope: enabledServerScope)
                return mutationToolResult(call, descriptor, value ? await bridge.favoriteAlbum(globalID: gid) : await bridge.unfavoriteAlbum(globalID: gid))
            case "artist":
                let gid = try await requireArtistID(call, "targetID", catalog: catalog, serverScope: enabledServerScope)
                return mutationToolResult(call, descriptor, value ? await bridge.favoriteArtist(globalID: gid) : await bridge.unfavoriteArtist(globalID: gid))
            default: throw AgentToolError.invalidParameter("targetType", type)
            }
        case "playlist_create":
            let name = try require(call, "name")
            return await createPlaylistToolResult(
                call,
                descriptor: descriptor,
                name: name,
                bridge: bridge,
                catalog: catalog
            )
        case "playlist_add_songs":
            let gid = try await requirePlaylistID(call, "playlistID", catalog: catalog, serverScope: enabledServerScope)
            try await requireReadOnlyPlaylist(gid, catalog: catalog)
            let gids = try await requireTrackIDs(call, "trackIDs", catalog: catalog, serverScope: enabledServerScope)
            return await addTracksToPlaylistToolResult(
                call,
                descriptor: descriptor,
                playlistGID: gid,
                trackGIDs: gids,
                bridge: bridge,
                catalog: catalog
            )

        // MARK: 规范服务器工具

        case "server_list":
            let servers = await bridge.listServers()
            let lines = servers.map { "\($0.displayName)（ID \($0.id.rawValue)）" }
            return .ok(call, descriptor, "服务器 \(servers.count) 个", .text(lines.isEmpty ? "尚未配置服务器" : lines.joined(separator: "、")))
        case "server_get_current":
            if let server = await bridge.getActiveServer() {
                return .ok(call, descriptor, server.displayName, .text("当前服务器：\(server.displayName)（ID \(server.id.rawValue)）"))
            }
            return .ok(call, descriptor, "未连接服务器", .text("当前未连接服务器"))
        case "server_test_connection":
            let sid = try requireServerID(call, "serverID")
            let ok = await bridge.testServerConnection(serverID: sid)
            guard ok else {
                return .fail(call, descriptor, "服务器 \(sid.rawValue) 无响应或凭据失效，请检查网络与登录状态")
            }
            return .ok(call, descriptor, "连接成功", .text("服务器 \(sid.rawValue) 可达"))
        case "server_get_capabilities":
            if let server = await bridge.getActiveServer() {
                return .ok(call, descriptor, "当前服务器：\(server.displayName)", .text("当前服务器：\(server.displayName)（ID \(server.id.rawValue)）。能力以实际连接检测结果为准，可执行 server_test_connection 验证连通性。"))
            }
            return .ok(call, descriptor, "未连接服务器", .text("当前未连接服务器，无法检测能力"))
        case "server_sync_status":
            let statuses = await bridge.getSyncStatus()
            if statuses.isEmpty {
                return .ok(call, descriptor, "无同步记录", .text("还没有同步记录，可先连接服务器再同步音乐库。"))
            }
            let lines = statuses.map { status in
                var line = "\(status.serverID.rawValue): \(status.isRunning ? "同步中" : "空闲")"
                if let at = status.lastCompletedAt {
                    line += " · 上次完成 \(at.formatted(date: .abbreviated, time: .shortened))"
                }
                return line
            }
            return .ok(call, descriptor, "同步状态 \(statuses.count) 个", .text(lines.joined(separator: "；")))
        case "server_sync_start":
            // 触发增量同步（同步音乐库），属于修改型操作。
            return mutationToolResult(call, descriptor, await bridge.refreshLibrary())
        case "server_search":
            // 服务器在线搜索（HTTP）：本地目录没有时，实时向服务器查询歌曲信息。
            let query = try require(call, "query")
            let limit = (try? intParam(call, "limit")) ?? 20
            let tracks = await bridge.serverSearch(query: query, limit: min(max(limit, 1), 50))
            guard !tracks.isEmpty else {
                return .fail(call, descriptor, "服务器上未找到匹配的歌曲：\(query)")
            }
            let cards = tracks.prefix(30).map { track in
                TrackCard(
                    globalID: GlobalID(serverID: track.serverID, remoteID: track.id.rawValue),
                    title: track.title,
                    artistName: track.artistName,
                    albumTitle: track.albumTitle,
                    duration: track.duration,
                    isFavorite: track.isFavorite
                )
            }
            return .ok(call, descriptor, "服务器找到 \(tracks.count) 首", .trackCards(cards))

        default:
            return .fail(call, descriptor, "未实现的工具")
        }
    }

    // MARK: - Param helpers

    private static func serverIDMatches(_ gid: GlobalID, _ serverScope: Set<ServerID>?) -> Bool {
        gid.serverID == LocalCatalogOverlay.localServerID || (serverScope?.contains(gid.serverID) ?? true)
    }

    private static func require(_ call: ToolCall, _ key: String) throws -> String {
        guard let value = call.optionalString(key), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentToolError.missingParameter(key)
        }
        return value
    }

    /// 多值参数解析：native function calling 传 JSON 数组，文本 ACTION 传逗号字符串。
    private static func listParam(_ call: ToolCall, _ key: String) throws -> [String] {
        guard let raw = call.jsonText(key), !raw.isEmpty else { return [] }
        if let data = raw.data(using: .utf8),
           let array = try? JSONSerialization.jsonObject(with: data) as? [String] {
            return array.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func mutationToolResult(
        _ call: ToolCall, _ descriptor: ToolDescriptor, _ result: AgentMutationResult, payload: AgentMessage? = nil
    ) -> ToolResult {
        let unverified = result.state == .submitted || result.state == .indeterminate
        return ToolResult(
            call: call,
            permission: descriptor.permission,
            success: result.succeeded,
            summary: unverified ? "\(result.state.statusText)：\(result.summary)" : result.summary,
            payload: result.succeeded ? payload : nil,
            presentationRole: result.succeeded ? descriptor.defaultPresentationRole : .none,
            hasIndeterminateSideEffect: unverified || result.hasPartialSideEffect,
            mutationReceipt: result.state
        )
    }

    /// 语言匹配：支持「中文」「zh」「cmn」「Chinese」等常见写法，子串包含即可。
    private static func languageMatches(_ want: String, _ actual: String) -> Bool {
        let a = want.trimmingCharacters(in: .whitespaces).lowercased()
        let b = actual.trimmingCharacters(in: .whitespaces).lowercased()
        if a == b { return true }
        if a.contains(b) || b.contains(a) { return true }
        let aliases: [String: Set<String>] = [
            "中文": ["zh", "cmn", "chinese", "mandarin", "zh-cn", "zh-hans", "zh-hant"],
            "粤语": ["yue", "cantonese"],
            "英语": ["en", "english"],
            "日语": ["ja", "japanese"],
            "韩语": ["ko", "korean"],
        ]
        for (name, set) in aliases where a.contains(name) || name.contains(a) {
            if set.contains(b) || b.contains(name) || name.contains(b) { return true }
        }
        return false
    }

    private static func intParam(_ call: ToolCall, _ key: String) throws -> Int {
        if let value = try? call.int(key) {
            return value
        }
        let raw = try require(call, key)
        guard let value = Int(raw) else { throw AgentToolError.invalidParameter(key, raw) }
        return value
    }

    /// 整型数组参数：优先 JSON 数组（native），兼容逗号字符串（文本 ACTION）。
    private static func intsParam(_ call: ToolCall, _ key: String) throws -> [Int] {
        let raw = try require(call, key)
        if let data = raw.data(using: .utf8),
           let array = try? JSONSerialization.jsonObject(with: data) as? [Int] {
            return array
        }
        if let data = raw.data(using: .utf8),
           let strings = try? JSONSerialization.jsonObject(with: data) as? [String] {
            return try strings.map { piece in
                guard let value = Int(piece.trimmingCharacters(in: .whitespaces)) else {
                    throw AgentToolError.invalidParameter(key, piece)
                }
                return value
            }
        }
        return try raw.split(separator: ",").map { piece in
            guard let value = Int(piece.trimmingCharacters(in: .whitespaces)) else {
                throw AgentToolError.invalidParameter(key, String(piece))
            }
            return value
        }
    }

    private static func boolParam(_ call: ToolCall, _ key: String) throws -> Bool {
        guard let raw = call.optionalString(key)?.lowercased() else {
            throw AgentToolError.missingParameter(key)
        }
        switch raw {
        case "true", "1", "yes", "on": return true
        case "false", "0", "no", "off": return false
        default: throw AgentToolError.invalidParameter(key, raw)
        }
    }

    private static func doubleParam(_ call: ToolCall, _ key: String) throws -> Double {
        let raw = try require(call, key)
        guard let value = Double(raw) else { throw AgentToolError.invalidParameter(key, raw) }
        return value
    }

    /// 播放专用的宽松解析：只校验 GlobalID 格式与当前服务器归属，不要求本地目录已存在。
    /// 本地目录没有时由桥接层走「服务器在线流播」回退（播放是流媒体，不要求先同步/下载）。
    private static func parsePlaybackTrackID(_ call: ToolCall, _ key: String, serverScope: Set<ServerID>?) throws -> GlobalID {
        let raw = try require(call, key)
        guard let gid = GlobalID(raw), serverIDMatches(gid, serverScope) else {
            throw AgentToolError.invalidTrackID(raw)
        }
        return gid
    }

    private static func requireTrackID(_ call: ToolCall, _ key: String, catalog: LocalCatalogStore, serverScope: Set<ServerID>?) async throws -> GlobalID {
        let raw = try require(call, key)
        guard let gid = GlobalID(raw),
              serverIDMatches(gid, serverScope),
              let _ = try await catalog.getTrack(gid)
        else {
            throw AgentToolError.invalidTrackID(raw)
        }
        return gid
    }

    private static func requireAlbumID(_ call: ToolCall, _ key: String, catalog: LocalCatalogStore, serverScope: Set<ServerID>?) async throws -> GlobalID {
        let raw = try require(call, key)
        guard let gid = GlobalID(raw),
              serverIDMatches(gid, serverScope),
              let _ = try await catalog.getAlbum(gid)
        else {
            throw AgentToolError.invalidEntityID(key, raw)
        }
        return gid
    }

    private static func requireArtistID(_ call: ToolCall, _ key: String, catalog: LocalCatalogStore, serverScope: Set<ServerID>?) async throws -> GlobalID {
        let raw = try require(call, key)
        guard let gid = GlobalID(raw),
              serverIDMatches(gid, serverScope),
              let _ = try await catalog.getArtist(gid)
        else {
            throw AgentToolError.invalidEntityID(key, raw)
        }
        return gid
    }

    private static func requirePlaylistID(_ call: ToolCall, _ key: String, catalog: LocalCatalogStore, serverScope: Set<ServerID>?) async throws -> GlobalID {
        let raw = try require(call, key)
        guard let gid = GlobalID(raw),
              serverIDMatches(gid, serverScope),
              try await catalog.listPlaylists().contains(where: { $0.globalID == gid }) else {
            throw AgentToolError.invalidEntityID(key, raw)
        }
        return gid
    }

    private static func requireTrackIDs(_ call: ToolCall, _ key: String, catalog: LocalCatalogStore, serverScope: Set<ServerID>?) async throws -> [GlobalID] {
        let values = try listParam(call, key)
        guard !values.isEmpty else { throw AgentToolError.missingParameter(key) }
        var result: [GlobalID] = []
        for trimmed in values {
            guard let gid = GlobalID(trimmed),
                  serverIDMatches(gid, serverScope),
                  try await catalog.getTrack(gid) != nil
            else {
                throw AgentToolError.invalidTrackID(trimmed)
            }
            result.append(gid)
        }
        return result
    }

    private static func requirePlaylistIDs(_ call: ToolCall, _ key: String, catalog: LocalCatalogStore, serverScope: Set<ServerID>?) async throws -> [GlobalID] {
        let values = try listParam(call, key)
        guard !values.isEmpty else { throw AgentToolError.missingParameter(key) }
        let playlists = try await catalog.listPlaylists()
        return try values.map { trimmed -> GlobalID in
            guard let gid = GlobalID(trimmed), serverIDMatches(gid, serverScope), playlists.contains(where: { $0.globalID == gid }) else {
                throw AgentToolError.invalidEntityID(key, trimmed)
            }
            return gid
        }
    }

    private static func requireServerID(_ call: ToolCall, _ key: String) throws -> ServerID {
        let raw = try require(call, key)
        return ServerID(rawValue: raw)
    }

    /// 单曲详情摘要：名称/艺术家/专辑/时长/年份/格式/码率/收藏/评分/离线状态。
    /// 艺术家名称归一化（大小写/全半角/空白折叠），用于检测同一艺术家的多种写法。
    private static func normalizedArtistName(_ name: String) -> String {
        name
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined()
    }

    private static func songDetailLine(
        _ track: Track,
        downloaded: Bool,
        allowsFavoritesAndRatings: Bool
    ) -> String {
        var parts: [String] = ["\(track.title) · \(track.artistName) · \(track.albumTitle)"]
        if track.duration > 0 { parts.append("\(Int(track.duration)) 秒") }
        if let year = track.year { parts.append("\(year) 年") }
        if let codec = track.sourceInfo.codec, !codec.isEmpty { parts.append("格式 \(codec)") }
        if let bitRate = track.sourceInfo.bitRate, bitRate > 0 { parts.append("\(bitRate) kbps") }
        if allowsFavoritesAndRatings {
            parts.append(track.isFavorite ? "已收藏" : "未收藏")
            if let rating = track.rating { parts.append("评分 \(rating)") }
        }
        parts.append(downloaded ? "已离线" : "未离线")
        return parts.joined(separator: " · ")
    }

    /// 给模型的鉴赏事实底稿。它不包含歌词、播放地址或任何外网声称，避免把推断伪装成事实。
    private static func appreciationBrief(
        track: Track,
        globalID: GlobalID,
        popularity: TrackPopularity?,
        downloaded: Bool,
        isDisliked: Bool,
        allowsHistory: Bool,
        allowsFavoritesAndRatings: Bool,
        lyricsState: AgentLyricsState,
        external: AgentExternalMusicResult?
    ) -> String {
        var audio: [String] = []
        if let codec = track.sourceInfo.normalizedCodec { audio.append("编码 \(codec)") }
        if let bitDepth = track.sourceInfo.bitDepth, bitDepth > 0 { audio.append("\(bitDepth)-bit") }
        if let sampleRate = track.sourceInfo.sampleRate, sampleRate > 0 { audio.append("\(sampleRate) Hz") }
        if let bitRate = track.sourceInfo.bitRate, bitRate > 0 { audio.append("\(bitRate) bps") }
        if let channels = track.sourceInfo.channelCount, channels > 0 { audio.append("\(channels) 声道") }

        var lines = [
            "【已核验事实】",
            "- 曲目：\(track.title) · \(track.artistName) · 《\(track.albumTitle)》",
            "- 曲目 ID：\(globalID.description)",
            "- 时长：\(Int(track.duration)) 秒\(track.year.map { " · \($0) 年" } ?? "")",
            "- 流派：\(track.genres.isEmpty ? "未标注" : track.genres.joined(separator: " / "))\(track.language.map { " · \($0)" } ?? "")",
            "- 音源：\(audio.isEmpty ? "服务器未提供编码/规格" : audio.joined(separator: " · "))\(downloaded ? " · 已离线" : "")",
            "",
            "【我的私人数据】",
            (allowsHistory || allowsFavoritesAndRatings)
                ? "- " + [
                    allowsHistory ? "本机播放 \(popularity?.playCount ?? 0) 次" : nil,
                    allowsFavoritesAndRatings ? "\(track.isFavorite ? "已收藏" : "未收藏")\(track.rating.map { " · 个人评分 \($0)/5" } ?? "")\(isDisliked ? " · 已标记不喜欢" : "")" : nil,
                ].compactMap { $0 }.joined(separator: " · ")
                : "- 本机私人数据已按隐私设置隐藏",
            "",
            "【大众评价】",
        ]
        let communityLines = external.map(Self.communityBrief) ?? []
        lines.append(contentsOf: communityLines.isEmpty ? ["暂无可核验的大众评价数据。"] : communityLines)
        let lyricsLine: String
        switch lyricsState {
        case .available:
            lyricsLine = "- 歌词可用：可以引用真实歌词内容进行分析。"
        case .availableButPrivate:
            lyricsLine = "- 歌词存在，但当前隐私设置不允许发送歌词正文；不得编造或猜测歌词内容。"
        case .unavailable:
            lyricsLine = "- 已确认无歌词（服务器未提供）；不得编造歌词内容。"
        case .unknown:
            lyricsLine = "- 歌词状态尚未确认；不得编造歌词内容。"
        }
        lines.append(contentsOf: [
            "",
            "【模型分析边界】",
            "- 可以基于上述元数据给出专业的聆听分析，但必须明确这是模型分析。",
            lyricsLine,
            "- 不得编造创作背景、调性、BPM、和声、榜单、奖项、平台评分、评论来源或引语；没有真实大众 Evidence 时不得声称“广受赞誉/普遍认为/乐迷一致认为”。"
        ])
        return lines.joined(separator: "\n")
    }

    private static func communityBrief(_ result: AgentExternalMusicResult) -> [String] {
        result.metrics.values.compactMap { metric in
            guard metric.status == .available else { return nil }
            switch metric.source {
            case .musicBrainz:
                guard let rating = metric.rating, let count = metric.ratingCount else { return nil }
                return "- MusicBrainz：评分 \(rating)/5（\(count) 票）"
            case .critiqueBrainz:
                var values: [String] = []
                if let rating = metric.rating, let count = metric.ratingCount {
                    values.append("评分 \(rating)/5（\(count) 票）")
                }
                if let reviews = metric.reviewCount { values.append("\(reviews) 篇评论") }
                return values.isEmpty ? nil : "- CritiqueBrainz：" + values.joined(separator: " · ")
            case .listenBrainz:
                guard let listens = metric.listenCount else { return nil }
                var text = "- ListenBrainz：\(listens) 次收听"
                if let listeners = metric.listenerCount { text += " · \(listeners) 位听众" }
                return text
            }
        }
    }

    /// 公开音乐资料证据摘要：身份 + 各来源真实指标 + 少量评论摘要（如可用）。
    private static func publicEvidenceBrief(result: AgentExternalMusicResult) -> String {
        var lines: [String] = []
        if let identity = result.identity {
            var parts: [String] = []
            if let id = identity.recordingMBID { parts.append("recording MBID \(id.prefix(8))…") }
            if let id = identity.releaseGroupMBID { parts.append("release-group MBID \(id.prefix(8))…") }
            if let isrc = identity.isrc, !isrc.isEmpty { parts.append("ISRC \(isrc)") }
            if !parts.isEmpty { lines.append("身份：" + parts.joined(separator: " · ")) }
        }
        let community = communityBrief(result)
        lines.append(contentsOf: community.isEmpty ? ["暂无可核验的大众评价数据。"] : community)
        return lines.joined(separator: "\n")
    }

    private static func communityEvidence(from result: AgentExternalMusicResult) -> [AgentEvidence] {
        result.metrics.values.compactMap { metric in
            guard metric.status == .available else { return nil }
            let source: AgentEvidenceSource = switch metric.source {
            case .musicBrainz: .musicBrainz
            case .critiqueBrainz: .critiqueBrainz
            case .listenBrainz: .listenBrainz
            }
            guard let claim = communityBrief(AgentExternalMusicResult(
                identity: result.identity,
                metrics: CommunityMusicMetrics(globalTrackID: result.metrics.globalTrackID, values: [metric])
            )).first else { return nil }
            return AgentEvidence(
                source: source,
                provenance: "external:\(metric.source.rawValue)",
                confidence: 1,
                fetchedAt: metric.fetchedAt,
                entityID: metric.entityID,
                claim: claim
            )
        }
    }

    /// Hard Exclusion 辅助：从自动推荐候选里移除“不喜欢”的歌曲。
    private static func excludingDisliked(
        _ tracks: [Track],
        catalog: LocalCatalogStore
    ) async -> [Track] {
        guard !tracks.isEmpty else { return tracks }
        let disliked = (try? await catalog.dislikedTrackIDs()) ?? []
        guard !disliked.isEmpty else { return tracks }
        return tracks.filter {
            !disliked.contains(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue))
        }
    }

    private static func excludingDislikedSummaries(
        _ summaries: [CatalogTrackSummary],
        catalog: LocalCatalogStore
    ) async -> [CatalogTrackSummary] {
        guard !summaries.isEmpty else { return summaries }
        let disliked = (try? await catalog.dislikedTrackIDs()) ?? []
        guard !disliked.isEmpty else { return summaries }
        return summaries.filter { !disliked.contains($0.globalID) }
    }

    /// 创建歌单后立即把服务器确认的实体写入 Agent 使用的 canonical store。
    ///
    /// `AgentBridge` 的生产实现会更新 AppModel，但 Agent 查询使用的是独立的
    /// `LocalCatalogStore`。如果这里不做 write-through，紧接着的
    /// `playlist_add_songs` 会把刚创建的真实 ID 错判为不存在。远程创建成功而本地
    /// 写入或回读失败时必须报告不可确定副作用，禁止上层自动重试创建。
    private static func createPlaylistToolResult(
        _ call: ToolCall,
        descriptor: ToolDescriptor,
        name: String,
        bridge: AgentBridge,
        catalog: LocalCatalogStore
    ) async -> ToolResult {
        let (createdID, mutation) = await bridge.createPlaylistWithReceipt(name: name)
        guard mutation.succeeded, let gid = createdID else { return mutationToolResult(call, descriptor, mutation) }
        let verifiedName = mutation.verifiedPlaylist?.name ?? name

        let card = PlaylistCard(
            globalID: gid,
            name: verifiedName,
            trackCount: 0,
            isReadOnly: false
        )
        let remoteFacts = [
            "playlist.created.globalID": gid.description,
            "playlist.created.remoteConfirmed": "true",
        ]

        do {
            try await catalog.upsertPlaylist(
                mutation.verifiedPlaylist ?? Playlist(
                    id: PlaylistID(rawValue: gid.remoteID),
                    serverID: gid.serverID,
                    name: verifiedName,
                    trackIDs: []
                ),
                serverID: gid.serverID
            )
            let summaries = try await catalog.listPlaylists(serverID: gid.serverID)
            guard summaries.contains(where: { $0.globalID == gid }) else {
                throw AgentToolError.invalidEntityID("playlistID", gid.description)
            }
        } catch {
            return ToolResult(
                call: call,
                permission: descriptor.permission,
                success: false,
                summary: "服务器已创建歌单「\(verifiedName)」，但本地目录更新失败；禁止自动重复创建，请先同步并核验。",
                payload: .playlistCards([card]),
                facts: remoteFacts,
                presentationRole: descriptor.defaultPresentationRole,
                hasIndeterminateSideEffect: true,
                mutationReceipt: .confirmed
            )
        }

        return .ok(
            call,
            descriptor,
            "已创建歌单",
            .playlistCards([card]),
            facts: remoteFacts.merging([
                "playlist.created.verifiedLocalWriteThrough": "true",
            ]) { _, newValue in newValue },
            mutationReceipt: .confirmed
        )
    }

    /// 对服务器确认的加歌做本地 write-through，并在写入后回读确认。
    /// 服务器已经成功时，本地同步失败不能映射为普通可重试错误，否则会重复加歌。
    private static func addTracksToPlaylistToolResult(
        _ call: ToolCall,
        descriptor: ToolDescriptor,
        playlistGID: GlobalID,
        trackGIDs: [GlobalID],
        bridge: AgentBridge,
        catalog: LocalCatalogStore
    ) async -> ToolResult {
        let mutation = await bridge.addTracksToPlaylist(
            playlistGID: playlistGID,
            trackGIDs: trackGIDs
        )
        switch mutation.state {
        case .submitted, .failed, .indeterminate:
            return mutationToolResult(call, descriptor, mutation)
        case .confirmed:
            let remoteFacts = [
                "playlist.add.remoteConfirmed": "true",
                "playlist.add.globalID": playlistGID.description,
                "playlist.add.count": "\(trackGIDs.count)",
            ]
            do {
                let updatedPlaylist: Playlist
                if let verified = mutation.verifiedPlaylist {
                    updatedPlaylist = verified
                } else {
                    guard var (existing, _) = try await catalog.getPlaylist(playlistGID) else {
                        throw AgentToolError.invalidEntityID("playlistID", playlistGID.description)
                    }
                    existing.trackIDs.append(contentsOf: trackGIDs.map { TrackID(rawValue: $0.remoteID) })
                    existing.modifiedAt = .now
                    updatedPlaylist = existing
                }
                try await catalog.upsertPlaylist(
                    updatedPlaylist,
                    serverID: playlistGID.serverID,
                    isReadOnly: updatedPlaylist.isReadOnly
                )

                let persisted = try await catalog.listPlaylists(serverID: playlistGID.serverID)
                    .first(where: { $0.globalID == playlistGID })
                guard persisted?.trackIDs.map(\.remoteID) == updatedPlaylist.trackIDs.map(\.rawValue) else {
                    throw AgentToolError.invalidEntityID("playlistID", playlistGID.description)
                }
            } catch {
                return ToolResult(
                    call: call,
                    permission: descriptor.permission,
                    success: false,
                    summary: "服务器已确认歌曲加入歌单，但本地目录更新失败；禁止自动重复添加，请同步后核验。",
                    facts: remoteFacts,
                    presentationRole: descriptor.defaultPresentationRole,
                    hasIndeterminateSideEffect: true,
                    mutationReceipt: .confirmed
                )
            }

            return .ok(
                call,
                descriptor,
                "已添加 \(trackGIDs.count) 首",
                facts: remoteFacts.merging([
                    "playlist.add.verifiedLocalWriteThrough": "true",
                ]) { _, newValue in newValue },
                mutationReceipt: .confirmed
            )
        }
    }

    private static func requireReadOnlyPlaylist(_ gid: GlobalID, catalog: LocalCatalogStore) async throws {
        let playlists = try await catalog.listPlaylists()
        guard let playlist = playlists.first(where: { $0.globalID == gid }) else {
            throw AgentToolError.invalidEntityID("playlistID", gid.description)
        }
        guard !playlist.isReadOnly else {
            throw AgentToolError.readOnlyPlaylist(gid.description)
        }
    }
}

public enum AgentToolError: Error, LocalizedError, Sendable {
    case missingParameter(String)
    case invalidParameter(String, String)
    case invalidTrackID(String)
    case invalidEntityID(String, String)
    case readOnlyPlaylist(String)

    public var errorDescription: String? {
        switch self {
        case let .missingParameter(key): "缺少参数：\(key)"
        case let .invalidParameter(key, value): "参数 \(key) 非法：\(value)"
        case let .invalidTrackID(value): "Track ID 不真实或不存在：\(value)"
        case let .invalidEntityID(key, value): "\(key) 不真实或不存在：\(value)"
        case let .readOnlyPlaylist(value): "只读歌单禁止修改：\(value)"
        }
    }
}

extension ToolResult {
    static func ok(
        _ call: ToolCall,
        _ descriptor: ToolDescriptor,
        _ summary: String,
        _ payload: AgentMessage? = nil,
        facts: [String: String] = [:],
        evidence: [AgentEvidence] = [],
        presentationRole: ToolPresentationRole? = nil,
        trustLevel: AIContentTrustLevel = .trustedTool,
        mutationReceipt: AgentMutationResult.State? = nil
    ) -> ToolResult {
        ToolResult(
            call: call,
            permission: descriptor.permission,
            success: true,
            summary: summary,
            payload: payload,
            facts: facts,
            evidence: evidence,
            presentationRole: presentationRole ?? descriptor.defaultPresentationRole,
            trustLevel: trustLevel,
            mutationReceipt: mutationReceipt
        )
    }

    static func fail(_ call: ToolCall, _ descriptor: ToolDescriptor, _ summary: String) -> ToolResult {
        ToolResult(call: call, permission: descriptor.permission, success: false, summary: summary)
    }
}
