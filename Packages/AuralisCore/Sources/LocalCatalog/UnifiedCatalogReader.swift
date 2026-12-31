// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import Domain
import Foundation

extension LocalCatalogStore {
    /// User-facing reads include explicitly enabled servers and true local files.
    public func unifiedSearchAll(query: String, activeServerID: ServerID?) throws -> LocalCatalogSearchResults {
        try unifiedSearchAll(query: query, enabledServerIDs: Set([activeServerID].compactMap { $0 }))
    }

    public func unifiedSearchAll(query: String, enabledServerIDs: Set<ServerID>) throws -> LocalCatalogSearchResults {
        let all = try searchAll(query: query, serverID: nil)
        let sources = enabledServerIDs.union([LocalCatalogOverlay.localServerID])
        return LocalCatalogSearchResults(
            tracks: all.tracks.filter { sources.contains($0.globalID.serverID) },
            albums: all.albums.filter { sources.contains($0.globalID.serverID) },
            artists: all.artists.filter { sources.contains($0.globalID.serverID) }
        )
    }

    public func unifiedSearchTracks(query: String, activeServerID: ServerID?) throws -> [CatalogTrackSummary] {
        try unifiedSearchTracks(query: query, enabledServerIDs: Set([activeServerID].compactMap { $0 }))
    }

    public func unifiedSearchTracks(query: String, enabledServerIDs: Set<ServerID>) throws -> [CatalogTrackSummary] {
        let sources = enabledServerIDs.union([LocalCatalogOverlay.localServerID])
        return try searchTracks(query: query).filter { sources.contains($0.globalID.serverID) }
    }

    public func unifiedSearchAlbums(query: String, activeServerID: ServerID?) throws -> [CatalogAlbumSummary] {
        try unifiedSearchAlbums(query: query, enabledServerIDs: Set([activeServerID].compactMap { $0 }))
    }

    public func unifiedSearchAlbums(query: String, enabledServerIDs: Set<ServerID>) throws -> [CatalogAlbumSummary] {
        let sources = enabledServerIDs.union([LocalCatalogOverlay.localServerID])
        return try searchAlbums(query: query).filter { sources.contains($0.globalID.serverID) }
    }

    public func unifiedSearchArtists(query: String, activeServerID: ServerID?) throws -> [CatalogArtistSummary] {
        try unifiedSearchArtists(query: query, enabledServerIDs: Set([activeServerID].compactMap { $0 }))
    }

    public func unifiedSearchArtists(query: String, enabledServerIDs: Set<ServerID>) throws -> [CatalogArtistSummary] {
        let sources = enabledServerIDs.union([LocalCatalogOverlay.localServerID])
        return try searchArtists(query: query).filter { sources.contains($0.globalID.serverID) }
    }

    public func unifiedTracks(activeServerID: ServerID?) throws -> [Track] {
        try unifiedTracks(enabledServerIDs: Set([activeServerID].compactMap { $0 }))
    }

    public func unifiedTracks(enabledServerIDs: Set<ServerID>) throws -> [Track] {
        let sources = enabledServerIDs.union([LocalCatalogOverlay.localServerID]).sorted { $0.rawValue < $1.rawValue }
        return try TrackQuality.deduplicatedPreferringQuality(sources.flatMap { try allTracks(serverID: $0) })
    }

    public func unifiedAlbums(activeServerID: ServerID?) throws -> [Album] {
        let local = try allAlbums(serverID: LocalCatalogOverlay.localServerID)
        guard let activeServerID, activeServerID != LocalCatalogOverlay.localServerID else { return local }
        return try allAlbums(serverID: activeServerID) + local
    }

    public func unifiedArtists(activeServerID: ServerID?) throws -> [Artist] {
        let local = try allArtists(serverID: LocalCatalogOverlay.localServerID)
        guard let activeServerID, activeServerID != LocalCatalogOverlay.localServerID else { return local }
        return try allArtists(serverID: activeServerID) + local
    }

    public func unifiedFavorites(activeServerID: ServerID?) throws -> [CatalogTrackSummary] {
        try unifiedFavorites(enabledServerIDs: Set([activeServerID].compactMap { $0 }))
    }

    public func unifiedFavorites(enabledServerIDs: Set<ServerID>) throws -> [CatalogTrackSummary] {
        let sources = enabledServerIDs.union([LocalCatalogOverlay.localServerID])
        return try getFavorites().filter { sources.contains($0.globalID.serverID) }
    }
}

extension Track {
    public var globalID: GlobalID { GlobalID(serverID: serverID, remoteID: id.rawValue) }
}

extension Album {
    public var globalID: GlobalID { GlobalID(serverID: serverID, remoteID: id.rawValue) }
}

extension Artist {
    public var globalID: GlobalID { GlobalID(serverID: serverID, remoteID: id.rawValue) }
}

extension Playlist {
    public var globalID: GlobalID { GlobalID(serverID: serverID, remoteID: id.rawValue) }
}
