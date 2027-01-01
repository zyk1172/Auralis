// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Domain
import Foundation
import MusicLibrary
import Observability

extension LocalCatalogStore {
    // MARK: - Catalog queries (Agent + UI)

    /// 完整读取指定服务器目录，无静默数量上限。
    public func catalogSnapshot(serverID: ServerID) throws -> LocalCatalogSnapshot {
        let serverHash = StartupPerformanceTrace.redactedServerID(serverID.rawValue)

        let artistsStartedAt = ContinuousClock.now
        let artists = try allArtists(serverID: serverID)
        StartupPerformanceTrace.record(
            .restoreArtists,
            since: artistsStartedAt,
            metadata: .init(entityCount: artists.count, serverIDHash: serverHash)
        )

        let albumsStartedAt = ContinuousClock.now
        let albums = try allAlbums(serverID: serverID)
        StartupPerformanceTrace.record(
            .restoreAlbums,
            since: albumsStartedAt,
            metadata: .init(entityCount: albums.count, serverIDHash: serverHash)
        )

        let tracksStartedAt = ContinuousClock.now
        let tracks = try allTracks(serverID: serverID)
        StartupPerformanceTrace.record(
            .restoreTracks,
            since: tracksStartedAt,
            metadata: .init(entityCount: tracks.count, serverIDHash: serverHash)
        )

        return LocalCatalogSnapshot(artists: artists, albums: albums, tracks: tracks)
    }

    /// 单次 FTS MATCH 取得所有实体 ID，再分别物化轻量摘要。
    public func searchAll(query: String, serverID: ServerID? = nil) throws -> LocalCatalogSearchResults {
        let ids = try ftsGlobalIDs(matching: query)
        return LocalCatalogSearchResults(
            tracks: try fetchTrackSummaries(globalIDs: ids.tracks, serverID: serverID),
            albums: try fetchAlbumSummaries(globalIDs: ids.albums, serverID: serverID),
            artists: try fetchArtistSummaries(globalIDs: ids.artists, serverID: serverID)
        )
    }

    public func searchTracks(query: String, serverID: ServerID? = nil) throws -> [CatalogTrackSummary] {
        let (ids, _, _) = try ftsGlobalIDs(matching: query)
        return try fetchTrackSummaries(globalIDs: ids, serverID: serverID)
    }

    public func searchAlbums(query: String, serverID: ServerID? = nil) throws -> [CatalogAlbumSummary] {
        let (_, ids, _) = try ftsGlobalIDs(matching: query)
        return try fetchAlbumSummaries(globalIDs: ids, serverID: serverID)
    }

    public func searchArtists(query: String, serverID: ServerID? = nil) throws -> [CatalogArtistSummary] {
        let (_, _, ids) = try ftsGlobalIDs(matching: query)
        return try fetchArtistSummaries(globalIDs: ids, serverID: serverID)
    }

    /// 读取指定服务器的全部完整 Track（用于资料库维护 / 诊断，可限制数量）。
    public func allTracks(serverID: ServerID?, limit: Int? = nil) throws -> [Track] {
        // 服务器过滤下沉到 SQL（tracks 表有 server_id 列）：先 LIMIT 再在内存过滤，
        // 会导致第二台服务器在首台记录数 ≥ limit 时整段被截断。
        let rows: [[String: SQLiteValue]]
        if let serverID, let limit {
            rows = try db.query(
                "SELECT global_id, payload FROM tracks WHERE server_id = ? ORDER BY rowid LIMIT ?",
                [.text(serverID.rawValue), .integer(Int64(limit))]
            )
        } else if let serverID {
            rows = try db.query(
                "SELECT global_id, payload FROM tracks WHERE server_id = ? ORDER BY rowid",
                [.text(serverID.rawValue)]
            )
        } else if let limit {
            rows = try db.query(
                "SELECT global_id, payload FROM tracks ORDER BY rowid LIMIT ?",
                [.integer(Int64(limit))]
            )
        } else {
            rows = try db.query("SELECT global_id, payload FROM tracks ORDER BY rowid")
        }
        var result: [Track] = []
        for row in rows {
            guard let idString = row["global_id"]?.string,
                  let gid = GlobalID(idString),
                  let payload = row["payload"]?.string
            else { continue }
            if let serverID, gid.serverID != serverID { continue }
            if let track = try? decode(Track.self, payload) {
                result.append(track)
            }
        }
        return result
    }

    /// 指定服务器本地目录的曲目总数（轻量 COUNT，用于与网络曲目数比对，
    /// 判断是否需要在启动/回前台时重新拉取整库）。
    public func trackCount(serverID: ServerID) throws -> Int {
        let rows = try db.query(
            "SELECT COUNT(*) AS c FROM tracks WHERE server_id = ?",
            [.text(serverID.rawValue)]
        )
        return Int(rows.first?["c"]?.int ?? 0)
    }

    /// 读取指定服务器的全部完整 Album（用于资料库刷新 / 维护，可限制数量）。
    /// 与 allTracks 同风格：服务器过滤下沉到 SQL，避免多服务器在 LIMIT 时互相截断。
    public func allAlbums(serverID: ServerID?, limit: Int? = nil) throws -> [Album] {
        let rows: [[String: SQLiteValue]]
        if let serverID, let limit {
            rows = try db.query(
                "SELECT global_id, payload FROM albums WHERE server_id = ? ORDER BY rowid LIMIT ?",
                [.text(serverID.rawValue), .integer(Int64(limit))]
            )
        } else if let serverID {
            rows = try db.query(
                "SELECT global_id, payload FROM albums WHERE server_id = ? ORDER BY rowid",
                [.text(serverID.rawValue)]
            )
        } else if let limit {
            rows = try db.query(
                "SELECT global_id, payload FROM albums ORDER BY rowid LIMIT ?",
                [.integer(Int64(limit))]
            )
        } else {
            rows = try db.query("SELECT global_id, payload FROM albums ORDER BY rowid")
        }
        var result: [Album] = []
        for row in rows {
            guard let idString = row["global_id"]?.string,
                  let gid = GlobalID(idString),
                  let payload = row["payload"]?.string
            else { continue }
            if let serverID, gid.serverID != serverID { continue }
            if let album = try? decode(Album.self, payload) {
                result.append(album)
            }
        }
        return result
    }

    /// 读取指定服务器的全部完整 Artist（用于资料库刷新 / 维护，可限制数量）。
    /// 与 allTracks 同风格：服务器过滤下沉到 SQL，避免多服务器在 LIMIT 时互相截断。
    public func allArtists(serverID: ServerID?, limit: Int? = nil) throws -> [Artist] {
        let rows: [[String: SQLiteValue]]
        if let serverID, let limit {
            rows = try db.query(
                "SELECT global_id, payload FROM artists WHERE server_id = ? ORDER BY rowid LIMIT ?",
                [.text(serverID.rawValue), .integer(Int64(limit))]
            )
        } else if let serverID {
            rows = try db.query(
                "SELECT global_id, payload FROM artists WHERE server_id = ? ORDER BY rowid",
                [.text(serverID.rawValue)]
            )
        } else if let limit {
            rows = try db.query(
                "SELECT global_id, payload FROM artists ORDER BY rowid LIMIT ?",
                [.integer(Int64(limit))]
            )
        } else {
            rows = try db.query("SELECT global_id, payload FROM artists ORDER BY rowid")
        }
        var result: [Artist] = []
        for row in rows {
            guard let idString = row["global_id"]?.string,
                  let gid = GlobalID(idString),
                  let payload = row["payload"]?.string
            else { continue }
            if let serverID, gid.serverID != serverID { continue }
            if let artist = try? decode(Artist.self, payload) {
                result.append(artist)
            }
        }
        return result
    }

    public func getTrack(_ globalID: GlobalID) throws -> Track? {
        guard let payload = try trackPayload(globalID) else { return nil }
        return try decode(Track.self, payload)
    }

    /// Resolves a set of GlobalIDs in one SQLite read. The returned order and
    /// duplicate occurrences follow the input, so callers can use this for
    /// playlist/queue operations without turning one logical batch into N
    /// actor hops and N SQL statements.
    public func getTracks(_ globalIDs: [GlobalID]) throws -> [Track] {
        guard !globalIDs.isEmpty else { return [] }

        let identifiers = globalIDs.map(\.description)
        var byGlobalID: [String: Track] = [:]
        var offset = 0
        while offset < identifiers.count {
            let end = min(offset + 500, identifiers.count)
            let chunk = Array(identifiers[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let rows = try db.query(
                "SELECT global_id, payload FROM tracks WHERE global_id IN (\(placeholders))",
                chunk.map(SQLiteValue.text)
            )
            for row in rows {
                guard let globalID = row["global_id"]?.string,
                      let payload = row["payload"]?.string,
                      let track = try? decode(Track.self, payload)
                else { continue }
                byGlobalID[globalID] = track
            }
            offset = end
        }

        return globalIDs.compactMap { byGlobalID[$0.description] }
    }

    public func getAlbum(_ globalID: GlobalID) throws -> Album? {
        guard let payload = try albumPayload(globalID) else { return nil }
        return try decode(Album.self, payload)
    }

    public func getArtist(_ globalID: GlobalID) throws -> Artist? {
        guard let payload = try artistPayload(globalID) else { return nil }
        return try decode(Artist.self, payload)
    }

    public func getFavorites(serverID: ServerID? = nil) throws -> [CatalogTrackSummary] {
        let ids = try favoriteTrackIDs()
        return try fetchTrackSummaries(globalIDs: ids, serverID: serverID)
    }

    public func getRecentHistory(serverIDs: Set<ServerID>, limit: Int = 50) throws -> [CatalogTrackSummary] {
        try scopedHistory(serverIDs: serverIDs, limit: limit, order: "h.last_played DESC")
    }

    public func getRecentHistory(serverID: ServerID? = nil, limit: Int = 50) throws -> [CatalogTrackSummary] {
        let rows: [[String: SQLiteValue]]
        if let serverID {
            rows = try db.query(
                "SELECT global_id FROM play_history WHERE global_id LIKE ? ORDER BY last_played DESC LIMIT ?",
                [.text(serverID.rawValue + ":%"), .integer(Int64(limit))]
            )
        } else {
            rows = try db.query(
                "SELECT global_id FROM play_history ORDER BY last_played DESC LIMIT ?",
                [.integer(Int64(limit))]
            )
        }
        let ids = rows.compactMap { row -> GlobalID? in
            guard let idString = row["global_id"]?.string else { return nil }
            return GlobalID(idString)
        }
        return try fetchTrackSummaries(globalIDs: ids, serverID: serverID)
    }

    public func getLeastPlayed(serverIDs: Set<ServerID>, limit: Int = 50) throws -> [CatalogTrackSummary] {
        try scopedHistory(serverIDs: serverIDs, limit: limit, order: "h.play_count ASC, h.last_played ASC")
    }

    public func getLeastPlayed(serverID: ServerID? = nil, limit: Int = 50) throws -> [CatalogTrackSummary] {
        let rows: [[String: SQLiteValue]]
        if let serverID {
            rows = try db.query(
                "SELECT global_id FROM play_history WHERE global_id LIKE ? ORDER BY play_count ASC, last_played ASC LIMIT ?",
                [.text(serverID.rawValue + ":%"), .integer(Int64(limit))]
            )
        } else {
            rows = try db.query(
                "SELECT global_id FROM play_history ORDER BY play_count ASC, last_played ASC LIMIT ?",
                [.integer(Int64(limit))]
            )
        }
        let ids = rows.compactMap { row -> GlobalID? in
            guard let idString = row["global_id"]?.string else { return nil }
            return GlobalID(idString)
        }
        return try fetchTrackSummaries(globalIDs: ids, serverID: serverID)
    }

    private func scopedHistory(serverIDs: Set<ServerID>, limit: Int, order: String) throws -> [CatalogTrackSummary] {
        guard !serverIDs.isEmpty else { return [] }
        let placeholders = serverIDs.map { _ in "?" }.joined(separator: ", ")
        let ids = try db.query(
            """
            SELECT h.global_id FROM play_history h
            JOIN tracks t ON t.global_id = h.global_id
            WHERE t.server_id IN (\(placeholders))
            ORDER BY \(order), h.global_id LIMIT ?
            """,
            serverIDs.map { .text($0.rawValue) } + [.integer(Int64(limit))]
        ).compactMap { $0["global_id"]?.string.flatMap(GlobalID.init) }
        return try fetchTrackSummaries(globalIDs: ids)
    }

    public func getDownloadedTracks(serverID: ServerID? = nil) throws -> [CatalogTrackSummary] {
        let rows = try db.query("SELECT global_id FROM downloads WHERE state = ?", [.text(DownloadStateValue.cached.rawValue)])
        let ids = rows.compactMap { row -> GlobalID? in
            guard let idString = row["global_id"]?.string else { return nil }
            return GlobalID(idString)
        }
        return try fetchTrackSummaries(globalIDs: ids, serverID: serverID)
    }

    /// 相似曲目（自动发现候选）。默认硬排除“不喜欢”的歌曲；
    /// 用户显式查询相似时同样不推荐 disliked（产品语义：不喜欢 = 不主动推荐）。
    public func getSimilarTracks(_ globalID: GlobalID, limit: Int = 20) throws -> [CatalogTrackSummary] {
        guard let base = try getTrack(globalID) else { return [] }
        let disliked = try dislikedTrackIDs(serverID: base.serverID)
        let rows = try db.query(
            "SELECT global_id FROM tracks WHERE server_id = ? AND global_id != ? AND (artist_name = ? OR album_title = ?) LIMIT ?",
            [.text(base.serverID.rawValue), .text(globalID.description), .text(base.artistName), .text(base.albumTitle), .integer(Int64(limit * 4))]
        )
        let ids = rows.compactMap { row -> GlobalID? in
            guard let idString = row["global_id"]?.string, let gid = GlobalID(idString),
                  !disliked.contains(gid) else { return nil }
            return gid
        }
        // 保持行顺序；候选按 limit*4 截取后，batch 物化再精确截断到 limit。
        return try fetchTrackSummaries(globalIDs: ids, serverID: base.serverID).prefix(limit).map { $0 }
    }

    public func listPlaylists(serverID: ServerID? = nil) throws -> [CatalogPlaylistSummary] {
        let rows = try db.query("SELECT global_id, name, is_readonly, payload FROM playlists")
        return try rows.compactMap { row -> CatalogPlaylistSummary? in
            guard let idString = row["global_id"]?.string, let gid = GlobalID(idString),
                  let name = row["name"]?.string else { return nil }
            if let serverID, gid.serverID != serverID { return nil }
            let trackIDs = try playlistTrackIDs(gid)
            let isReadOnly = (row["is_readonly"]?.int ?? 0) == 1
            let modifiedAt: Date?
            if let payload = row["payload"]?.string,
               let playlist = try? decode(Playlist.self, payload) {
                modifiedAt = playlist.modifiedAt
            } else {
                modifiedAt = nil
            }
            return CatalogPlaylistSummary(
                globalID: gid,
                name: name,
                trackIDs: trackIDs,
                isReadOnly: isReadOnly,
                modifiedAt: modifiedAt
            )
        }
    }

    public func getPlaylist(_ globalID: GlobalID) throws -> (playlist: Playlist, tracks: [Track])? {
        guard let payload = try playlistPayload(globalID),
              let playlist = try? decode(Playlist.self, payload) else { return nil }
        let trackIDs = try playlistTrackIDs(globalID)
        let tracks = try trackIDs.compactMap { try getTrack($0) }
        return (playlist, tracks)
    }

    public func listServers() throws -> [ServerAccount] {
        let rows = try db.query("SELECT payload FROM servers")
        return rows.compactMap { row -> ServerAccount? in
            guard let payload = row["payload"]?.string else { return nil }
            return try? decode(ServerAccount.self, payload)
        }
    }

    public func server(localID: ServerID) throws -> ServerAccount? {
        try listServers().first { $0.id == localID }
    }

    public func allTrackSummaries(serverID: ServerID? = nil) throws -> [CatalogTrackSummary] {
        var sql = "SELECT global_id FROM tracks"
        var bindings: [SQLiteValue] = []
        if let serverID {
            sql += " WHERE server_id = ?"
            bindings = [.text(serverID.rawValue)]
        }
        let rows = try db.query(sql, bindings)
        let ids = rows.compactMap { row -> GlobalID? in
            guard let idString = row["global_id"]?.string else { return nil }
            return GlobalID(idString)
        }
        return try fetchTrackSummaries(globalIDs: ids, serverID: serverID)
    }

    public func tracksForAlbum(_ albumGID: GlobalID) throws -> [CatalogTrackSummary] {
        // R03：用真实 album_gid 外键关联，同名专辑（不同艺术家）不再串歌。
        let rows = try db.query(
            "SELECT global_id FROM tracks WHERE album_gid = ?",
            [.text(albumGID.description)]
        )
        let ids = rows.compactMap { row -> GlobalID? in
            guard let idString = row["global_id"]?.string else { return nil }
            return GlobalID(idString)
        }
        return try fetchTrackSummaries(globalIDs: ids, serverID: albumGID.serverID)
    }

    public func tracksForArtist(_ artistGID: GlobalID) throws -> [CatalogTrackSummary] {
        // R03：用真实 artist_gid 外键关联。
        let rows = try db.query(
            "SELECT global_id FROM tracks WHERE artist_gid = ?",
            [.text(artistGID.description)]
        )
        let ids = rows.compactMap { row -> GlobalID? in
            guard let idString = row["global_id"]?.string else { return nil }
            return GlobalID(idString)
        }
        return try fetchTrackSummaries(globalIDs: ids, serverID: artistGID.serverID)
    }

    public func syncStatus(for serverID: ServerID, isRunning: Bool = false, nextRetryAt: Date? = nil, staleAfter: TimeInterval = 60 * 60 * 24 * 7) -> CatalogSyncStatus {
        let rows = try? db.query("SELECT * FROM sync_meta WHERE server_id = ?", [.text(serverID.rawValue)])
        guard let row = rows?.first else {
            return CatalogSyncStatus(serverID: serverID, isRunning: isRunning, nextRetryAt: nextRetryAt)
        }
        let lastCompleted = row["last_completed_at"]?.double.map { Date(timeIntervalSince1970: $0) }
        let isStale = lastCompleted.map { Date().timeIntervalSince($0) > staleAfter } ?? true
        return CatalogSyncStatus(
            serverID: serverID,
            mode: row["mode"]?.string.flatMap { LibrarySyncMode(rawValue: $0) },
            isRunning: isRunning,
            isStale: isStale,
            lastCompletedAt: lastCompleted,
            lastProcessedCount: Int(row["last_processed_count"]?.int ?? 0),
            nextRetryAt: nextRetryAt
        )
    }

    // MARK: - Annotations

    public func setFavorite(_ globalID: GlobalID, value: Bool) throws {
        if value {
            try db.run(
                "INSERT INTO favorites (global_id, kind, value, updated_at) VALUES (?, 'track', 1, ?) ON CONFLICT(global_id) DO UPDATE SET value = 1, updated_at = excluded.updated_at",
                [.text(globalID.description), .real(Date().timeIntervalSince1970)]
            )
        } else {
            try db.run("DELETE FROM favorites WHERE global_id = ?", [.text(globalID.description)])
        }
    }

    /// 使用服务器 getStarred2 的完整结果原子替换某台服务器的单曲收藏，
    /// 防止本地历史收藏在服务器取消后永久残留。
    public func replaceFavoriteTracks(_ globalIDs: [GlobalID], serverID: ServerID) throws {
        try db.transaction {
            try db.run("DELETE FROM favorites WHERE kind = 'track' AND global_id LIKE ?", [.text(serverID.rawValue + ":%")])
            for id in Set(globalIDs) where id.serverID == serverID {
                try db.run(
                    "INSERT INTO favorites (global_id, kind, value, updated_at) VALUES (?, 'track', 1, ?)",
                    [.text(id.description), .real(Date().timeIntervalSince1970)]
                )
            }
        }
    }

    /// 读取指定服务器的全部本地评分（GlobalID → 0-5），供冷启动回填。
    public func ratings(serverID: ServerID) throws -> [GlobalID: Int] {
        let prefix = serverID.rawValue + ":"
        let rows = try db.query("SELECT global_id, value FROM ratings")
        var result: [GlobalID: Int] = [:]
        for row in rows {
            guard let idString = row["global_id"]?.string, idString.hasPrefix(prefix),
                  let gid = GlobalID(idString) else { continue }
            result[gid] = Int(row["value"]?.int ?? 0)
        }
        return result
    }

    public func setRating(_ globalID: GlobalID, rating: Int) throws {
        try db.run(
            "INSERT INTO ratings (global_id, value, updated_at) VALUES (?, ?, ?) ON CONFLICT(global_id) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
            [.text(globalID.description), .integer(Int64(rating)), .real(Date().timeIntervalSince1970)]
        )
    }

    public func clearRating(_ globalID: GlobalID) throws {
        try db.run("DELETE FROM ratings WHERE global_id = ?", [.text(globalID.description)])
    }

    public func recordPlay(_ globalID: GlobalID, completed: Bool) throws {
        let existing = try db.query("SELECT * FROM play_history WHERE global_id = ?", [.text(globalID.description)])
        if let row = existing.first {
            let count = Int(row["play_count"]?.int ?? 0) + 1
            let done = (row["completed"]?.int ?? 0) + (completed ? 1 : 0)
            try db.run(
                "UPDATE play_history SET last_played = ?, play_count = ?, completed = ? WHERE global_id = ?",
                [.real(Date().timeIntervalSince1970), .integer(Int64(count)), .integer(Int64(done)), .text(globalID.description)]
            )
        } else {
            try db.run(
                "INSERT INTO play_history (global_id, last_played, play_count, completed) VALUES (?, ?, 1, ?)",
                [.text(globalID.description), .real(Date().timeIntervalSince1970), .integer(completed ? 1 : 0)]
            )
        }
    }

    /// Marks a previously counted qualified play as completed without increasing
    /// its play count a second time.
    public func markPlayCompleted(_ globalID: GlobalID) throws {
        let existing = try db.query(
            "SELECT global_id FROM play_history WHERE global_id = ? LIMIT 1",
            [.text(globalID.description)]
        )
        if existing.isEmpty {
            try db.run(
                "INSERT INTO play_history (global_id, last_played, play_count, completed) VALUES (?, ?, 0, 1)",
                [.text(globalID.description), .real(Date().timeIntervalSince1970)]
            )
        } else {
            try db.run(
                "UPDATE play_history SET completed = completed + 1 WHERE global_id = ?",
                [.text(globalID.description)]
            )
        }
    }

    public func setDownloadState(_ globalID: GlobalID, state: DownloadStateValue, localPath: String? = nil) throws {
        try db.run(
            "INSERT INTO downloads (global_id, state, local_path, updated_at) VALUES (?, ?, ?, ?) ON CONFLICT(global_id) DO UPDATE SET state = excluded.state, local_path = excluded.local_path, updated_at = excluded.updated_at",
            [.text(globalID.description), .text(state.rawValue), localPath.map { .text($0) } ?? .null, .real(Date().timeIntervalSince1970)]
        )
    }

    public func setLyrics(_ globalID: GlobalID, _ lyrics: LyricsDocument) throws {
        let payload = try encode(lyrics)
        try db.run(
            "INSERT INTO lyrics (global_id, payload) VALUES (?, ?) ON CONFLICT(global_id) DO UPDATE SET payload = excluded.payload",
            [.text(globalID.description), .text(payload)]
        )
    }

    public func getLyrics(_ globalID: GlobalID) throws -> LyricsDocument? {
        guard let payload = try db.query("SELECT payload FROM lyrics WHERE global_id = ?", [.text(globalID.description)]).first?["payload"]?.string else { return nil }
        return try? decode(LyricsDocument.self, payload)
    }

    // MARK: - Playlists

    public func upsertPlaylist(_ playlist: Playlist, serverID: ServerID, isReadOnly: Bool = false) throws {
        let gid = GlobalID(serverID: serverID, remoteID: playlist.id.rawValue)
        let payload = try encode(playlist)
        try db.run(
            """
            INSERT INTO playlists (global_id, server_id, remote_id, name, is_readonly, payload, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(global_id) DO UPDATE SET name = excluded.name, is_readonly = excluded.is_readonly, payload = excluded.payload, updated_at = excluded.updated_at
            """,
            [.text(gid.description), .text(serverID.rawValue), .text(playlist.id.rawValue),
             .text(playlist.name), .integer(isReadOnly ? 1 : 0), .text(payload), .real(Date().timeIntervalSince1970)]
        )
        // getPlaylists（复数）只返回歌单壳、不含 entry：此时 playlist.trackIDs 为空。
        // 若本地已缓存该歌单的曲目（此前 getPlaylist 单数拉取过），保留旧缓存，
        // 避免「空壳」把已缓存曲目清空（Agent 的 getPlaylist 因此变成空壳歌单）。
        let existingCount = Int(try db.query(
            "SELECT COUNT(*) AS c FROM playlist_tracks WHERE playlist_gid = ?",
            [.text(gid.description)]
        ).first?["c"]?.int ?? 0)
        if !playlist.trackIDs.isEmpty || existingCount == 0 {
            try db.run("DELETE FROM playlist_tracks WHERE playlist_gid = ?", [.text(gid.description)])
            for (index, trackID) in playlist.trackIDs.enumerated() {
                let trackGID = GlobalID(serverID: serverID, remoteID: trackID.rawValue)
                try db.run(
                    "INSERT INTO playlist_tracks (playlist_gid, position, track_gid) VALUES (?, ?, ?)",
                    [.text(gid.description), .integer(Int64(index)), .text(trackGID.description)]
                )
            }
        }
    }

    public func setPlaylistTracks(_ playlistGID: GlobalID, trackGIDs: [GlobalID]) throws {
        try db.run("DELETE FROM playlist_tracks WHERE playlist_gid = ?", [.text(playlistGID.description)])
        for (index, trackGID) in trackGIDs.enumerated() {
            try db.run(
                "INSERT INTO playlist_tracks (playlist_gid, position, track_gid) VALUES (?, ?, ?)",
                [.text(playlistGID.description), .integer(Int64(index)), .text(trackGID.description)]
            )
        }
    }

    /// 删除单个本地歌单（连同其曲目关系），不触碰服务器数据。
    public func deletePlaylist(_ globalID: GlobalID) throws {
        try db.run("DELETE FROM playlist_tracks WHERE playlist_gid = ?", [.text(globalID.description)])
        try db.run("DELETE FROM playlists WHERE global_id = ?", [.text(globalID.description)])
    }

    // MARK: - Server cleanup

    /// 删除服务器后的本地清理：移除该服务器的全部记录与标注，不影响远程数据。
    public func purgeServer(_ serverID: ServerID) throws {
        let prefix = "\(serverID.rawValue):"
        try db.transaction {
            try db.run("DELETE FROM artists WHERE server_id = ?", [.text(serverID.rawValue)])
            try db.run("DELETE FROM albums WHERE server_id = ?", [.text(serverID.rawValue)])
            try db.run("DELETE FROM tracks WHERE server_id = ?", [.text(serverID.rawValue)])
            try db.run("DELETE FROM genres WHERE server_id = ?", [.text(serverID.rawValue)])
            try db.run("DELETE FROM playlists WHERE server_id = ?", [.text(serverID.rawValue)])
            try db.run("DELETE FROM playlist_tracks WHERE playlist_gid LIKE ?", [.text(prefix + "%")])
            try db.run("DELETE FROM servers WHERE server_id = ?", [.text(serverID.rawValue)])
            try db.run("DELETE FROM sync_meta WHERE server_id = ?", [.text(serverID.rawValue)])
            try db.run("DELETE FROM sync_checkpoints WHERE server_id = ?", [.text(serverID.rawValue)])
            let sessions = try db.query(
                "SELECT session_id FROM sync_sessions WHERE server_id = ?",
                [.text(serverID.rawValue)]
            ).compactMap { $0["session_id"]?.string }
            for sessionID in sessions {
                try db.run("DELETE FROM sync_staged_artists WHERE session_id = ?", [.text(sessionID)])
                try db.run("DELETE FROM sync_staged_albums WHERE session_id = ?", [.text(sessionID)])
                try db.run("DELETE FROM sync_staged_tracks WHERE session_id = ?", [.text(sessionID)])
            }
            try db.run("DELETE FROM sync_sessions WHERE server_id = ?", [.text(serverID.rawValue)])
            try db.run("DELETE FROM catalog_fts WHERE global_id LIKE ?", [.text(prefix + "%")])
            try db.run("DELETE FROM favorites WHERE global_id LIKE ?", [.text(prefix + "%")])
            try db.run("DELETE FROM ratings WHERE global_id LIKE ?", [.text(prefix + "%")])
            try db.run("DELETE FROM play_history WHERE global_id LIKE ?", [.text(prefix + "%")])
            try db.run("DELETE FROM downloads WHERE global_id LIKE ?", [.text(prefix + "%")])
            try db.run("DELETE FROM lyrics WHERE global_id LIKE ?", [.text(prefix + "%")])
            try db.run("DELETE FROM disliked_tracks WHERE server_id = ?", [.text(serverID.rawValue)])
        }
    }

    // MARK: - Private fetch helpers

    private func serverIDMatches(_ summary: CatalogTrackSummary, _ serverID: ServerID?) -> Bool {
        guard let serverID else { return true }
        return summary.globalID.serverID == serverID
    }

    private func trackSummary(_ gid: GlobalID) throws -> CatalogTrackSummary? {
        guard let payload = try trackPayload(gid),
              let track = try? decode(Track.self, payload) else { return nil }
        let isFavorite = try isFavorite(gid)
        let rating = Int(try db.query("SELECT value FROM ratings WHERE global_id = ?", [.text(gid.description)]).first?["value"]?.int ?? 0)
        let downloaded = try downloadState(gid) == .cached
        return CatalogTrackSummary(
            globalID: gid,
            title: track.title,
            artistName: track.artistName,
            albumTitle: track.albumTitle,
            duration: track.duration,
            isFavorite: isFavorite,
            userRating: rating,
            isDownloaded: downloaded
        )
    }

    /// 批处理：一次 IN + LEFT JOIN 取全部曲目摘要（favorites/ratings/downloads），
    /// 避免逐 gid 执行 4 次 SQL。分块防止 SQLite 变量数超限；结果保持传入顺序。
    private func fetchTrackSummaries(globalIDs: [GlobalID], serverID: ServerID? = nil) throws -> [CatalogTrackSummary] {
        guard !globalIDs.isEmpty else { return [] }
        let chunkSize = 200
        var summaries: [GlobalID: CatalogTrackSummary] = [:]
        for chunkStart in stride(from: 0, to: globalIDs.count, by: chunkSize) {
            let chunk = Array(globalIDs[chunkStart..<min(chunkStart + chunkSize, globalIDs.count)])
            let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
            let rows = try db.query(
                """
                SELECT
                    t.global_id AS gid,
                    t.payload AS payload,
                    COALESCE(f.value, 0) AS fav_value,
                    COALESCE(r.value, 0) AS rating_value,
                    COALESCE(d.state, '') AS download_state
                FROM tracks t
                LEFT JOIN favorites f ON f.global_id = t.global_id
                LEFT JOIN ratings r ON r.global_id = t.global_id
                LEFT JOIN downloads d ON d.global_id = t.global_id
                WHERE t.global_id IN (\(placeholders))
                """,
                chunk.map { .text($0.description) }
            )
            for row in rows {
                guard let gidString = row["gid"]?.string,
                      let gid = GlobalID(gidString),
                      let payload = row["payload"]?.string,
                      let track = try? decode(Track.self, payload) else { continue }
                summaries[gid] = CatalogTrackSummary(
                    globalID: gid,
                    title: track.title,
                    artistName: track.artistName,
                    albumTitle: track.albumTitle,
                    duration: track.duration,
                    isFavorite: (row["fav_value"]?.int ?? 0) == 1,
                    userRating: Int(row["rating_value"]?.int ?? 0),
                    isDownloaded: (row["download_state"]?.string ?? "") == DownloadStateValue.cached.rawValue
                )
            }
        }
        return globalIDs.compactMap { gid in
            guard let summary = summaries[gid], serverIDMatches(summary, serverID) else { return nil }
            return summary
        }
    }

    /// 批处理：专辑 payload 一次 IN 物化；songCount 一次 GROUP BY（按既有语义
    /// album_title + server_id 匹配 tracks），不再逐专辑执行 COUNT 查询。
    private func fetchAlbumSummaries(globalIDs: [GlobalID], serverID: ServerID? = nil) throws -> [CatalogAlbumSummary] {
        guard !globalIDs.isEmpty else { return [] }
        let chunkSize = 200
        var summaries: [GlobalID: CatalogAlbumSummary] = [:]
        for chunkStart in stride(from: 0, to: globalIDs.count, by: chunkSize) {
            let chunk = Array(globalIDs[chunkStart..<min(chunkStart + chunkSize, globalIDs.count)])
            var payloads: [GlobalID: (title: String, artistName: String)] = [:]
            let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
            let payloadRows = try db.query(
                "SELECT global_id, payload FROM albums WHERE global_id IN (\(placeholders))",
                chunk.map { .text($0.description) }
            )
            for row in payloadRows {
                guard let gidString = row["global_id"]?.string,
                      let gid = GlobalID(gidString),
                      let payload = row["payload"]?.string,
                      let album = try? decode(Album.self, payload) else { continue }
                payloads[gid] = (album.title, album.artistName)
            }
            if !payloads.isEmpty {
                // R03：songCount 用真实 album_gid 关联（新写入路径已保存实体外键），
                // 同名专辑（不同艺术家）不再互相串歌。album_gid 为 NULL 的存量行不计入。
                let gidPlaceholders = chunk.map { _ in "?" }.joined(separator: ", ")
                let countRows = try db.query(
                    "SELECT album_gid, COUNT(*) AS c FROM tracks WHERE album_gid IN (\(gidPlaceholders)) GROUP BY album_gid",
                    chunk.map { .text($0.description) }
                )
                var counts: [String: Int] = [:]
                for row in countRows {
                    guard let albumGID = row["album_gid"]?.string else { continue }
                    counts[albumGID] = Int(row["c"]?.int ?? 0)
                }
                for gid in chunk {
                    guard let (title, artistName) = payloads[gid] else { continue }
                    summaries[gid] = CatalogAlbumSummary(
                        globalID: gid,
                        title: title,
                        artistName: artistName,
                        songCount: counts[gid.description] ?? 0
                    )
                }
            }
        }
        return globalIDs.compactMap { gid in
            guard let summary = summaries[gid] else { return nil }
            if let serverID, gid.serverID != serverID { return nil }
            return summary
        }
    }

    /// 批处理：艺术家 payload 一次 IN 物化；albumCount 一次 GROUP BY（用真实
    /// albums.artist_gid 关联，R03），不再逐艺术家执行 COUNT 查询。
    private func fetchArtistSummaries(globalIDs: [GlobalID], serverID: ServerID? = nil) throws -> [CatalogArtistSummary] {
        guard !globalIDs.isEmpty else { return [] }
        let chunkSize = 200
        var summaries: [GlobalID: CatalogArtistSummary] = [:]
        for chunkStart in stride(from: 0, to: globalIDs.count, by: chunkSize) {
            let chunk = Array(globalIDs[chunkStart..<min(chunkStart + chunkSize, globalIDs.count)])
            var payloads: [GlobalID: String] = [:]
            let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
            let payloadRows = try db.query(
                "SELECT global_id, payload FROM artists WHERE global_id IN (\(placeholders))",
                chunk.map { .text($0.description) }
            )
            for row in payloadRows {
                guard let gidString = row["global_id"]?.string,
                      let gid = GlobalID(gidString),
                      let payload = row["payload"]?.string,
                      let artist = try? decode(Artist.self, payload) else { continue }
                payloads[gid] = artist.name
            }
            if !payloads.isEmpty {
                let gidPlaceholders = chunk.map { _ in "?" }.joined(separator: ", ")
                let countRows = try db.query(
                    "SELECT artist_gid, COUNT(*) AS c FROM albums WHERE artist_gid IN (\(gidPlaceholders)) GROUP BY artist_gid",
                    chunk.map { .text($0.description) }
                )
                var counts: [String: Int] = [:]
                for row in countRows {
                    guard let artistGID = row["artist_gid"]?.string else { continue }
                    counts[artistGID] = Int(row["c"]?.int ?? 0)
                }
                for gid in chunk {
                    guard let name = payloads[gid] else { continue }
                    summaries[gid] = CatalogArtistSummary(
                        globalID: gid,
                        name: name,
                        albumCount: counts[gid.description] ?? 0
                    )
                }
            }
        }
        return globalIDs.compactMap { gid in
            guard let summary = summaries[gid] else { return nil }
            if let serverID, gid.serverID != serverID { return nil }
            return summary
        }
    }

    private func isFavorite(_ gid: GlobalID) throws -> Bool {
        (try? db.query("SELECT value FROM favorites WHERE global_id = ?", [.text(gid.description)]).first?["value"]?.int) == 1
    }

    private func downloadState(_ gid: GlobalID) throws -> DownloadStateValue {
        guard let raw = try? db.query("SELECT state FROM downloads WHERE global_id = ?", [.text(gid.description)]).first?["state"]?.string,
              let state = DownloadStateValue(rawValue: raw) else { return .none }
        return state
    }

    private func trackPayload(_ gid: GlobalID) throws -> String? {
        try db.query("SELECT payload FROM tracks WHERE global_id = ?", [.text(gid.description)]).first?["payload"]?.string
    }

    private func albumPayload(_ gid: GlobalID) throws -> String? {
        try db.query("SELECT payload FROM albums WHERE global_id = ?", [.text(gid.description)]).first?["payload"]?.string
    }

    private func artistPayload(_ gid: GlobalID) throws -> String? {
        try db.query("SELECT payload FROM artists WHERE global_id = ?", [.text(gid.description)]).first?["payload"]?.string
    }

    private func playlistPayload(_ gid: GlobalID) throws -> String? {
        try db.query("SELECT payload FROM playlists WHERE global_id = ?", [.text(gid.description)]).first?["payload"]?.string
    }

    private func playlistTrackIDs(_ gid: GlobalID) throws -> [GlobalID] {
        let rows = try db.query(
            "SELECT track_gid FROM playlist_tracks WHERE playlist_gid = ? ORDER BY position ASC",
            [.text(gid.description)]
        )
        return rows.compactMap { row -> GlobalID? in
            guard let idString = row["track_gid"]?.string else { return nil }
            return GlobalID(idString)
        }
    }

    private func favoriteTrackIDs() throws -> [GlobalID] {
        let rows = try db.query("SELECT global_id FROM favorites WHERE kind = 'track' AND value = 1")
        return rows.compactMap { row -> GlobalID? in
            guard let idString = row["global_id"]?.string else { return nil }
            return GlobalID(idString)
        }
    }

    /// 热度代理：本地播放次数 + 最近播放时间（来自 play_history）。
    /// 私人音乐库没有互联网流行度，用「播放次数 / 收藏 / 评分 / 最近播放」作为候选排序依据。
    public func popularityScores(serverID: ServerID? = nil) throws -> [GlobalID: TrackPopularity] {
        let rows = try db.query("SELECT global_id, last_played, play_count FROM play_history")
        var result: [GlobalID: TrackPopularity] = [:]
        for row in rows {
            guard let idString = row["global_id"]?.string, let gid = GlobalID(idString) else { continue }
            if let serverID, gid.serverID != serverID { continue }
            let count = Int(row["play_count"]?.int ?? 0)
            var lastPlayedAt: Date?
            if let raw = row["last_played"]?.double, raw > 0 {
                lastPlayedAt = Date(timeIntervalSince1970: raw)
            }
            result[gid] = TrackPopularity(globalID: gid, playCount: count, lastPlayedAt: lastPlayedAt)
        }
        return result
    }

    // MARK: - 曲库分类索引（Agent 按需读取）

    /// 生成曲库索引：歌手 / 专辑 / 流派 / 语言 / 年代 / 收藏 / 最近播放 / 热门。
    /// 只含元数据（不含歌词、海报、流地址）。
    public func makeCatalogIndex(serverID: ServerID? = nil) throws -> CatalogIndex {
        try makeCatalogIndex(serverID: serverID, serverIDs: serverID.map { [$0] })
    }

    public func makeCatalogIndex(serverIDs: Set<ServerID>) throws -> CatalogIndex {
        try makeCatalogIndex(serverID: nil, serverIDs: serverIDs)
    }

    private func makeCatalogIndex(serverID: ServerID?, serverIDs: Set<ServerID>?) throws -> CatalogIndex {
        let (tracks, popularity, favoriteIDs, recent, downloaded) = try catalogIndexInput(serverIDs: serverIDs, historyLimit: 200)

        func line(_ track: Track) -> CatalogTrackLine {
            let gid = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
            return CatalogTrackLine(
                id: gid.description,
                title: track.title,
                artist: track.artistName,
                album: track.albumTitle,
                year: track.year,
                genres: track.genres,
                language: track.language,
                duration: Int(track.duration),
                isFavorite: track.isFavorite || favoriteIDs.contains(gid),
                rating: track.rating,
                playCount: popularity[gid]?.playCount ?? 0,
                isDownloaded: downloaded.contains(gid)
            )
        }

        func normalized(_ name: String) -> String {
            name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
                .lowercased().split(whereSeparator: { $0.isWhitespace }).joined()
        }

        // 歌手 / 专辑 / 流派 / 语言 / 年代 聚合
        var artistAgg: [String: (name: String, albums: Set<String>, songs: Int)] = [:]
        var albumAgg: [String: (title: String, artist: String, year: Int?, songs: Int)] = [:]
        var genreAgg: [String: Int] = [:]
        var langAgg: [String: Int] = [:]
        var yearAgg: [Int: Int] = [:]
        for track in tracks {
            // Entity identity is the server-qualified remote ID. Display
            // names are presentation only and may legitimately collide.
            let aKey = GlobalID(serverID: track.serverID, remoteID: track.artistID.rawValue).description
            let albumKey = GlobalID(serverID: track.serverID, remoteID: track.albumID.rawValue).description
            if artistAgg[aKey] == nil {
                artistAgg[aKey] = (name: track.artistName, albums: [], songs: 0)
            }
            artistAgg[aKey]!.albums.insert(albumKey)
            artistAgg[aKey]!.songs += 1

            if albumAgg[albumKey] == nil {
                albumAgg[albumKey] = (title: track.albumTitle, artist: track.artistName, year: track.year, songs: 0)
            }
            albumAgg[albumKey]!.songs += 1

            for genre in track.genres where !genre.trimmingCharacters(in: .whitespaces).isEmpty {
                genreAgg[genre, default: 0] += 1
            }
            if let language = track.language, !language.isEmpty {
                langAgg[language, default: 0] += 1
            }
            if let year = track.year {
                yearAgg[year, default: 0] += 1
            }
        }

        var artistEntries: [CatalogArtistIndexEntry] = []
        for entry in artistAgg.values {
            artistEntries.append(CatalogArtistIndexEntry(name: entry.name, albumCount: entry.albums.count, songCount: entry.songs))
        }
        let artists = artistEntries.sorted { a, b in
            a.songCount == b.songCount ? a.name < b.name : a.songCount > b.songCount
        }

        var albumEntries: [CatalogAlbumIndexEntry] = []
        for entry in albumAgg.values {
            albumEntries.append(CatalogAlbumIndexEntry(title: entry.title, artist: entry.artist, year: entry.year, songCount: entry.songs))
        }
        let albums = albumEntries.sorted { a, b in
            let ay = a.year ?? 9999
            let by = b.year ?? 9999
            return ay == by ? a.title < b.title : ay < by
        }

        var genreEntries: [CatalogGenreIndexEntry] = []
        for (name, count) in genreAgg {
            genreEntries.append(CatalogGenreIndexEntry(name: name, songCount: count))
        }
        let genres = genreEntries.sorted { a, b in
            a.songCount == b.songCount ? a.name < b.name : a.songCount > b.songCount
        }

        var languageEntries: [CatalogLanguageIndexEntry] = []
        for (language, count) in langAgg {
            languageEntries.append(CatalogLanguageIndexEntry(language: language, songCount: count))
        }
        let languages = languageEntries.sorted { a, b in
            a.songCount == b.songCount ? a.language < b.language : a.songCount > b.songCount
        }

        var yearEntries: [CatalogYearIndexEntry] = []
        for (year, count) in yearAgg {
            yearEntries.append(CatalogYearIndexEntry(year: year, songCount: count))
        }
        let years = yearEntries.sorted { $0.year < $1.year }

        let byID = Dictionary(uniqueKeysWithValues: tracks.map { (GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue).description, $0) })
        let recentLines = recent.compactMap { gid -> CatalogTrackLine? in byID[gid.description].map(line) }
        let favoritesLines = tracks.filter { $0.isFavorite || favoriteIDs.contains(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue)) }
            .sorted { $0.title < $1.title }.prefix(500).map(line)

        let recentRank = Dictionary(uniqueKeysWithValues: recent.enumerated().map { ($0.element, $0.offset) })
        let popularLines = tracks
            .sorted { lhs, rhs in
                let lg = GlobalID(serverID: lhs.serverID, remoteID: lhs.id.rawValue)
                let rg = GlobalID(serverID: rhs.serverID, remoteID: rhs.id.rawValue)
                func score(_ t: Track, _ gid: GlobalID) -> Int {
                    let recency = recentRank[gid].map { max(0, 20 - $0 / 20) } ?? 0
                    return (popularity[gid]?.playCount ?? 0) * 3
                        + ((t.isFavorite || favoriteIDs.contains(gid)) ? 2 : 0)
                        + (t.rating ?? 0) / 2 + recency
                }
                return score(lhs, lg) > score(rhs, rg)
            }
            .prefix(500)
            .map(line)

        return CatalogIndex(
            serverID: serverID?.rawValue,
            generatedAt: .now,
            songCount: tracks.count,
            artistCount: artists.count,
            albumCount: albums.count,
            artists: Array(artists.prefix(1000)),
            albums: Array(albums.prefix(1000)),
            genres: Array(genres.prefix(500)),
            languages: Array(languages.prefix(200)),
            years: Array(years.prefix(200)),
            favorites: favoritesLines,
            recent: recentLines,
            popular: popularLines
        )
    }

    private func catalogIndexInput(
        serverIDs: Set<ServerID>?, historyLimit: Int
    ) throws -> ([Track], [GlobalID: TrackPopularity], Set<GlobalID>, [GlobalID], Set<GlobalID>) {
        let tracks = try serverIDs.map { sources in
            try sources.sorted { $0.rawValue < $1.rawValue }.flatMap { try allTracks(serverID: $0) }
        } ?? allTracks(serverID: nil)
        func includes(_ id: GlobalID) -> Bool { serverIDs?.contains(id.serverID) ?? true }
        let popularity = try popularityScores().filter { includes($0.key) }
        let favorites = Set(try favoriteTrackIDs().filter(includes))
        let recent = try serverIDs.map { try getRecentHistory(serverIDs: $0, limit: historyLimit) }
            ?? getRecentHistory(limit: historyLimit)
        let downloads = Set(try getDownloadedTracks().map(\.globalID).filter(includes))
        return (tracks, popularity, favorites, recent.map(\.globalID), downloads)
    }

    /// 按分类取歌曲清单（供 Agent 按需注入对话）。
    /// category: artist / album / genre / language / year / favorites / recent / popular / all
    public func catalogTracks(
        serverID: ServerID? = nil,
        category: String,
        value: String? = nil,
        limit: Int = 100
    ) throws -> [CatalogTrackLine] {
        try catalogTracks(serverIDs: serverID.map { [$0] }, category: category, value: value, limit: limit)
    }

    public func catalogTracks(
        serverIDs: Set<ServerID>?,
        category: String,
        value: String? = nil,
        limit: Int = 100
    ) throws -> [CatalogTrackLine] {
        let safeLimit = min(max(limit, 1), 500)
        let (tracks, popularity, favoriteIDs, recent, downloaded) = try catalogIndexInput(serverIDs: serverIDs, historyLimit: 300)

        func line(_ track: Track) -> CatalogTrackLine {
            let gid = GlobalID(serverID: track.serverID, remoteID: track.id.rawValue)
            return CatalogTrackLine(
                id: gid.description, title: track.title, artist: track.artistName, album: track.albumTitle,
                year: track.year, genres: track.genres, language: track.language,
                duration: Int(track.duration),
                isFavorite: track.isFavorite || favoriteIDs.contains(gid),
                rating: track.rating,
                playCount: popularity[gid]?.playCount ?? 0,
                isDownloaded: downloaded.contains(gid)
            )
        }

        let normalized = { (s: String) -> String in
            s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
                .lowercased().split(whereSeparator: { $0.isWhitespace }).joined()
        }
        let needle = value.map(normalized) ?? ""

        var matched: [Track]
        switch category.lowercased() {
        case "artist":
            matched = tracks.filter { needle.isEmpty || normalized($0.artistName).contains(needle) }
        case "album":
            matched = tracks.filter { needle.isEmpty || normalized($0.albumTitle).contains(needle) }
        case "genre":
            matched = tracks.filter { needle.isEmpty || $0.genres.contains { normalized($0).contains(needle) || needle.contains(normalized($0)) } }
        case "language":
            matched = tracks.filter { needle.isEmpty || ($0.language.map { normalized($0).contains(needle) || needle.contains(normalized($0)) } ?? false) }
        case "year":
            let year = value.flatMap(Int.init)
            matched = tracks.filter { $0.year == year }
        case "favorites":
            matched = tracks.filter { $0.isFavorite || favoriteIDs.contains(GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue)) }
        case "recent":
            let byID = Dictionary(uniqueKeysWithValues: tracks.map { (GlobalID(serverID: $0.serverID, remoteID: $0.id.rawValue), $0) })
            return recent.compactMap { byID[$0].map(line) }.prefix(safeLimit).map { $0 }
        case "popular":
            let recentRank = Dictionary(uniqueKeysWithValues: recent.enumerated().map { ($0.element, $0.offset) })
            matched = tracks.sorted { lhs, rhs in
                let lg = GlobalID(serverID: lhs.serverID, remoteID: lhs.id.rawValue)
                let rg = GlobalID(serverID: rhs.serverID, remoteID: rhs.id.rawValue)
                func score(_ t: Track, _ gid: GlobalID) -> Int {
                    (popularity[gid]?.playCount ?? 0) * 3
                        + ((t.isFavorite || favoriteIDs.contains(gid)) ? 2 : 0)
                        + (t.rating ?? 0) / 2 + (recentRank[gid].map { max(0, 20 - $0 / 20) } ?? 0)
                }
                return score(lhs, lg) > score(rhs, rg)
            }
        default: // all
            matched = tracks
        }

        return matched.prefix(safeLimit).map(line)
    }
}
