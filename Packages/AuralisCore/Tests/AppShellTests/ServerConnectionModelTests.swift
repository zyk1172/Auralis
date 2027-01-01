// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AgentKit
import AIKit
import Application
@testable import AppShell
import Domain
import Foundation
import LocalCatalog
import LyricsKit
import TestSupport
import Testing

private struct SuccessfulConnector: ServerConnecting {
    let result: ServerConnectionResult
    func connect(_ input: ServerConnectionInput) async throws -> ServerConnectionResult {
        #expect(!input.password.isEmpty)
        return result
    }
}

@Test("Successful connection replaces the empty catalog with server domain models")
@MainActor
func successfulConnectionSwitchesCatalog() async throws {
    let fixture = TestCatalogFactory.make()
    let account = ServerAccount(
        id: "test-server",
        displayName: "Test Library",
        baseURL: URL(string: "https://music.example.test")!,
        username: "listener",
        credentialReference: "test-credential"
    )
    let remoteTracks = Array(fixture.tracks.prefix(3)).map { track in
        Track(
            id: TrackID(rawValue: "remote-\(track.id.rawValue)"),
            serverID: account.id,
            albumID: track.albumID,
            artistID: track.artistID,
            title: track.title,
            artistName: track.artistName,
            albumTitle: track.albumTitle,
            duration: track.duration
        )
    }
    let result = ServerConnectionResult(
        account: account,
        capabilities: .init(supportsStructuredLyrics: true),
        artists: [],
        albums: [],
        tracks: remoteTracks,
        serverType: "test-server",
        serverVersion: "1.0"
    )
    let defaults = UserDefaults(suiteName: "auralis-single-server-\(UUID().uuidString)")!
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("auralis-single-\(UUID().uuidString).sqlite")
    let model = AuralisAppModel(connector: SuccessfulConnector(result: result), defaults: defaults, storeURL: url)
    await model.connect(to: .init(
        displayName: "Test Library",
        baseURL: account.baseURL!,
        username: "listener",
        password: "test-only-value"
    ))
    #expect(model.catalog.account.id == account.id)
    #expect(model.catalog.tracks.count == 3)
    #expect(model.serverCapabilities.supportsStructuredLyrics)
    guard case let .connected(_, serverType, _, trackCount) = model.serverConnectionState else {
        Issue.record("Expected a connected state")
        return
    }
    #expect(serverType == "test-server")
    #expect(trackCount == 3)
}

private actor MultiServerConnector: ServerConnecting {
    let results: [ServerConnectionResult]
    private(set) var renamed: [GlobalID] = []
    private(set) var ratings: [GlobalID: Int] = [:]
    private(set) var resolvedStreams: [GlobalID] = []
    private(set) var requestedDownloads: [GlobalID] = []
    private var offline: Set<ServerID> = []

    init(_ results: [ServerConnectionResult]) { self.results = results }

    func connect(_ input: ServerConnectionInput) async throws -> ServerConnectionResult {
        guard let match = results.first(where: { $0.account.displayName == input.displayName }) else {
            throw ServerConnectionError.serverUnavailable
        }
        return match
    }

    func restoreLastConnection() async throws -> ServerConnectionResult? { results.first }

    func restoreConnection(serverID: ServerID) async throws -> ServerConnectionResult? {
        results.first { $0.account.id == serverID }
    }

    func setOffline(_ serverID: ServerID) { offline.insert(serverID) }

    func serverSearch(query: String, limit: Int, serverID: ServerID) async throws -> [Track] {
        if offline.contains(serverID) { throw ServerConnectionError.serverUnavailable }
        return results.first { $0.account.id == serverID }?.tracks ?? []
    }

    func refreshStreamURL(serverID: ServerID, trackID: TrackID) async -> URL? {
        resolvedStreams.append(GlobalID(serverID: serverID, remoteID: trackID.rawValue))
        return URL(string: "https://music.example.test/\(serverID.rawValue)/stream")
    }

    func downloadURL(serverID: ServerID, trackID: TrackID) async -> URL? {
        requestedDownloads.append(GlobalID(serverID: serverID, remoteID: trackID.rawValue))
        return nil
    }

    func renamePlaylist(serverID: ServerID, playlistID: PlaylistID, name: String) async -> Bool {
        renamed.append(GlobalID(serverID: serverID, remoteID: playlistID.rawValue))
        return true
    }

    func setRating(serverID: ServerID, trackID: TrackID, rating: Int) async -> Bool {
        ratings[GlobalID(serverID: serverID, remoteID: trackID.rawValue)] = rating
        return true
    }
}

private func sampleServer(id: ServerID, title: String) -> ServerConnectionResult {
    let account = ServerAccount(id: id, displayName: title)
    let track = Track(
        id: "shared", serverID: id, albumID: "shared", artistID: "shared",
        title: "Song \(title)", artistName: "Artist \(title)", albumTitle: "Album \(title)", duration: 150
    )
    return ServerConnectionResult(
        account: account,
        capabilities: .init(),
        artists: [Artist(id: "shared", serverID: id, name: track.artistName, albumCount: 1)],
        albums: [Album(id: "shared", serverID: id, artistID: track.artistID, title: track.albumTitle, artistName: track.artistName)],
        tracks: [track],
        genres: [Genre(name: "Rock", songCount: 1)],
        playlists: [Playlist(id: "shared", serverID: id, name: title, trackIDs: [track.id])]
    )
}

@MainActor
private func multiServerModel(
    _ connector: MultiServerConnector,
    defaults: UserDefaults,
    engine: any PlaybackControlling = MultiServerPlaybackEngine()
) -> AuralisAppModel {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("auralis-multi-\(UUID().uuidString).sqlite")
    return AuralisAppModel(engine: engine, connector: connector, defaults: defaults, storeURL: url)
}

private actor MultiServerPlaybackEngine: PlaybackControlling {
    private(set) var played: Track?
    func state() -> PlaybackState { played == nil ? .idle : .playing }
    func play(track: Track) { played = track }
    func pause() {}
    func resume() {}
    func stop() { played = nil }
}

@Test("Enabled sources survive restart and old installations activate only their last server")
@MainActor
func multiServerSelectionPersists() async {
    let a = sampleServer(id: "a", title: "Alpha")
    let b = sampleServer(id: "b", title: "Beta")
    let connector = MultiServerConnector([a, b])
    let defaults = UserDefaults(suiteName: "auralis-multi-server-\(UUID().uuidString)")!
    defaults.set("b", forKey: "auralis.lastActiveServer")
    let model = multiServerModel(connector, defaults: defaults)
    await model.restorePersistedLibrary()
    #expect(model.catalog.enabledServerIDs == ["b"])

    #expect(await model.setServerEnabled(true, serverID: "a"))
    #expect(model.catalog.activeServerID == "b")
    #expect(model.catalog.enabledServerIDs == ["a", "b"])
    #expect(Set(model.catalog.tracks.map(\.globalID)) == Set([a.tracks[0].globalID, b.tracks[0].globalID]))
    #expect(model.catalog.genres.first { $0.name.lowercased() == "rock" }?.songCount == 2)

    let restored = multiServerModel(connector, defaults: defaults)
    await restored.restorePersistedLibrary()
    #expect(restored.catalog.enabledServerIDs == ["a", "b"])
    #expect(restored.catalog.activeServerID == "b")
    #expect(await restored.setServerEnabled(false, serverID: "b"))
    #expect(restored.catalog.activeServerID == "a")
    #expect(restored.catalog.tracks.map(\.serverID) == ["a"])
    #expect(await restored.setServerEnabled(false, serverID: "a"))

    let localOnly = multiServerModel(connector, defaults: defaults)
    await localOnly.restorePersistedLibrary()
    #expect(localOnly.catalog.enabledServerIDs.isEmpty)
    #expect(!localOnly.shouldPresentServerSetup)
    #expect(await localOnly.setServerEnabled(true, serverID: "b"))
    #expect(localOnly.catalog.tracks.map(\.serverID) == ["b"])
}

@Test("Matching remote IDs on enabled servers route writes, search and refresh to their source")
@MainActor
func multiServerRoutingUsesGlobalIdentity() async throws {
    let a = sampleServer(id: "a", title: "Alpha")
    let b = sampleServer(id: "b", title: "Beta")
    let c = sampleServer(id: "c", title: "Disabled")
    let connector = MultiServerConnector([a, b, c])
    let defaults = UserDefaults(suiteName: "auralis-multi-server-\(UUID().uuidString)")!
    let engine = MultiServerPlaybackEngine()
    let model = multiServerModel(connector, defaults: defaults, engine: engine)
    await model.restorePersistedLibrary()
    #expect(await model.setServerEnabled(true, serverID: "b"))
    model.queue = a.tracks + b.tracks
    model.currentTrack = a.tracks[0]

    let betaPlaylist = b.playlists[0].globalID
    #expect(await model.renamePlaylist(globalID: betaPlaylist, to: "Renamed"))
    #expect(await connector.renamed == [betaPlaylist])
    #expect(model.catalog.playlists.first { $0.globalID == a.playlists[0].globalID }?.name == "Alpha")
    #expect(model.catalog.playlists.first { $0.globalID == betaPlaylist }?.name == "Renamed")

    let betaTrack = b.tracks[0].globalID
    #expect(await model.setRating(globalID: betaTrack, rating: 4))
    #expect(await connector.ratings == [betaTrack: 4])
    #expect(model.currentTrack.globalID == a.tracks[0].globalID)
    #expect(model.currentTrack.rating == nil)
    #expect(!(await model.setRating(globalID: c.tracks[0].globalID, rating: 5)))

    let search = await model.searchOnServerAwaiting(query: "Song", limit: 10)
    #expect(Set(search.map(\.serverID)) == ["a", "b"])
    await connector.setOffline("a")
    let available = await model.searchOnServerAwaiting(query: "Song", limit: 10)
    #expect(available.map(\.serverID) == ["b"])

    let store = model.catalogCoordinator.store
    for result in [a, b, c] {
        let session = try await store.beginSync(serverID: result.account.id, mode: .full)
        try await store.stageTracks(result.tracks, session: session)
        try await store.completeSync(session, completedAt: .now)
    }
    let matches = try await store.unifiedSearchAll(query: "Song", enabledServerIDs: model.catalog.enabledServerIDs)
    #expect(Set(matches.tracks.map { $0.globalID.serverID }) == ["a", "b"])
    await model.refreshCatalogFromStore(serverID: "b")
    #expect(Set(model.catalog.tracks.map(\.serverID)) == ["a", "b"])
    model.selectAndPlay(b.tracks[0])
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while await engine.played == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await engine.played?.globalID == betaTrack)
    #expect(await connector.resolvedStreams.contains(betaTrack))
    model.selectAndPlay(a.tracks[0])
    let resumedDeadline = ContinuousClock.now.advanced(by: .seconds(2))
    while await engine.played?.globalID != a.tracks[0].globalID && ContinuousClock.now < resumedDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await model.setServerEnabled(false, serverID: "b"))
    #expect(await engine.played?.globalID == a.tracks[0].globalID)
    #expect(model.queue.map(\.serverID) == ["a"])
    #expect(model.currentTrack.globalID == a.tracks[0].globalID)
    await model.refreshCatalogFromStore(serverID: "b")
    #expect(model.catalog.tracks.map(\.serverID) == ["a"])
}

@Test("Assistant lyrics and offline downloads use the whole track identity")
@MainActor
func assistantMediaUsesGlobalIdentity() async throws {
    let primary = sampleServer(id: "media-primary", title: "Primary")
    let secondary = sampleServer(id: "media-secondary", title: "Secondary")
    let connector = MultiServerConnector([primary, secondary])
    let suiteName = "auralis-assistant-media-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let lyrics = LyricsDiskCache(directory: directory.appendingPathComponent("lyrics"))
    let model = AuralisAppModel(
        engine: MultiServerPlaybackEngine(), connector: connector,
        lyricsCache: lyrics, defaults: defaults, storeURL: directory.appendingPathComponent("catalog.sqlite")
    )
    await model.restorePersistedLibrary()
    #expect(await model.setServerEnabled(true, serverID: secondary.account.id))
    let primaryID = primary.tracks[0].globalID
    let secondaryID = secondary.tracks[0].globalID
    for (id, text) in [(primaryID, "Primary fixture"), (secondaryID, "Secondary fixture")] {
        let trackID = TrackID(rawValue: id.remoteID)
        let document = LyricsDocument(trackID: trackID, lines: [.init(text: text)], isSynced: false)
        await lyrics.store(document, forServer: id.serverID, trackID: trackID)
    }

    let service = AuralisSystemToolService(model: model, memoryStore: AgentMemoryStore(directory: directory))
    let bridge = AuralisAgentBridge(model: model, coordinator: model.catalogCoordinator)
    let store = model.catalogCoordinator.store
    for (gid, line) in [(primaryID, "Primary fixture"), (secondaryID, "Secondary fixture")] {
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "lyrics_get", arguments: ["trackID": .string(gid.description)]),
            bridge: bridge, catalog: store, serverID: primaryID.serverID, systemService: service, allowsLyrics: true
        )
        #expect(result.success)
        #expect(result.summary.contains(line))
    }

    let runID = UUID()
    let download = await ToolRuntime.execute(
        ToolCall(name: "media_download_offline", arguments: ["trackID": .string(secondaryID.description)]),
        bridge: bridge, catalog: store, serverID: primaryID.serverID, systemService: service,
        authorizationContext: SideEffectAuthorizationContext(originalUserRequest: "离线下载这首歌"),
        executionLease: ToolExecutionLease(runID: runID, sessionID: runID, generation: 0)
    )
    #expect(download.success)
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while await connector.requestedDownloads.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await connector.requestedDownloads == [secondaryID])
    #expect(await model.setServerEnabled(false, serverID: secondaryID.serverID))
    #expect(!(await service.lyrics(for: secondaryID).hasLyrics))
    #expect(!(await service.downloadOffline(globalID: secondaryID)))
}
