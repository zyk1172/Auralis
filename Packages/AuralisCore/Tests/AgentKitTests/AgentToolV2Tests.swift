// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AgentKit
import AIKit
import Domain
import Foundation
import LocalCatalog
import Testing

// MARK: - Test doubles

/// 固定返回值的 AgentSystemService，用于验证系统工具执行与路由。
private final class StubSystemService: AgentSystemService, @unchecked Sendable {
    func appContext() async -> AgentAppContext {
        AgentAppContext(page: "home", serverName: "Test Server", currentTrackTitle: "Song A",
                        playbackState: "playing", queueCount: 3, isShuffled: false, repeatMode: "off",
                        networkType: "wifi", isOffline: false, hasPendingTask: false)
    }
    func openPage(_ page: String) async -> Bool { true }
    func featureStatus() async -> AgentFeatureStatus { AgentFeatureStatus(backgroundAudioEnabled: true, siriEnabled: true) }
    func listServers() async -> [AgentServerInfo] { [AgentServerInfo(id: "srv", displayName: "Test", host: "music.example")] }
    func currentServer() async -> AgentServerInfo? { AgentServerInfo(id: "srv", displayName: "Test", host: "music.example", serverType: "navidrome", serverVersion: "0.54") }
    func testServerConnection() async -> AgentConnectionTestResult { AgentConnectionTestResult(success: true, latencyMs: 12, serverType: "navidrome", serverVersion: "0.54") }
    func serverCapabilities() async -> AgentCapabilitiesSummary { AgentCapabilitiesSummary(supportsStructuredLyrics: true, supportsSonicSimilarity: true) }
    func syncStatus() async -> AgentSyncStatus { AgentSyncStatus(isRunning: false, mode: "incremental", lastCompletedAt: .now, lastProcessedCount: 120, isStale: false) }
    func networkStatus() async -> AgentNetworkStatus { AgentNetworkStatus(networkType: "wifi", isOffline: false, isServerReachable: true, isConstrained: false) }
    func audioRoute() async -> AgentAudioRoute { AgentAudioRoute(outputName: "耳机", outputType: "headphones") }
    func storageStatus() async -> AgentStorageStatus { AgentStorageStatus(offlineAudioBytes: 0, offlineAudioCount: 3, freeBytes: 1024 * 1024 * 1024) }
    func lyrics(for globalID: GlobalID) async -> AgentLyricsResult {
        AgentLyricsResult(hasLyrics: true, isSynced: true, lineCount: 1, plainText: "绝密歌词正文")
    }
    func downloadOffline(globalID: GlobalID) async -> Bool { true }
    func cacheStatus() async -> AgentCacheStatus { AgentCacheStatus(offlineAudioBytes: 1024 * 1024, offlineAudioCount: 3) }
    func nowPlayingStatus() async -> AgentNowPlayingStatus { AgentNowPlayingStatus(title: "A", artist: "B", consistentWithApp: true) }
    func recentlyAdded(days: Int, limit: Int) async -> [TrackCard] { [] }
    func mostPlayed(limit: Int) async -> [TrackCard] { [] }
    func brokenArtwork(limit: Int) async -> [String] { [] }
    func staleCache(limit: Int) async -> [String] { [] }
    func topItems(kind: String, limit: Int) async -> [AgentTopItem] { [AgentTopItem(name: "周杰伦", value: 8)] }
    func formatDistribution() async -> [AgentFormatCount] { [AgentFormatCount(format: "flac", count: 3)] }
    func recommendByMood(_ mood: String, limit: Int) async -> AgentRecommendationResult {
        AgentRecommendationResult(mood: mood, tracks: [])
    }
    func recommendByConstraints(_ constraints: AgentRecommendationConstraints) async -> AgentRecommendationResult {
        AgentRecommendationResult(mood: "组合约束", tracks: [])
    }
    func diagnosticsReport() async -> String { "Auralis 诊断报告（脱敏）\n- 状态：idle" }
    func listeningSummary() async -> AgentListeningSummary { AgentListeningSummary(totalPlays: 10, uniqueTracks: 4, totalFavorites: 2) }
    func playbackDiagnostics() async -> AgentPlaybackDiagnostics { AgentPlaybackDiagnostics(state: "playing", mediaSource: "server", audioSessionActive: true, queueValid: true, isPlaying: true) }
    func recentErrors(limit: Int) async -> [AgentErrorRecord] { [] }

    // 音乐下载（MoviePilot）可配置桩
    var musicSearchOverride: AgentMusicSearchResult?
    var musicDownloadOverride: AgentMusicDownloadResult?
    var musicTasksOverride: [AgentMusicTask]?
    var musicHistoryOverride: AgentMusicHistoryResult?
    func musicSearch(artist: String?, album: String?, albumAliases: [String], keyword: String?, year: Int?, limit: Int, preferLossless: Bool, minSeeders: Int, kind: String?) async -> AgentMusicSearchResult {
        musicSearchOverride ?? AgentMusicSearchResult(configured: false, message: "音乐下载（MoviePilot）未配置")
    }
    func musicDownload(ref: String?, siteID: Int?, index: Int?, magnet: String?, title: String?, maxSizeGB: Double?, verifySong: String?, verifyArtist: String?) async -> AgentMusicDownloadResult {
        musicDownloadOverride ?? AgentMusicDownloadResult(configured: false, message: "音乐下载（MoviePilot）未配置")
    }
    func musicTasks(status: String?) async -> [AgentMusicTask] {
        musicTasksOverride ?? []
    }
    func musicHistory() async -> AgentMusicHistoryResult {
        musicHistoryOverride ?? AgentMusicHistoryResult(configured: false)
    }
}

/// V2 文本协议测试专用模型桩：模拟 OpenAI 兼容端未启用原生 tools 时的 ACTION 回合。
private final class IndexScriptedProvider: AIProvider, @unchecked Sendable {
    private var batches: [String]
    init(_ batches: [String]) { self.batches = batches }
    func testConnection() async -> AIConnectionResult { AIConnectionResult(latency: 0, model: "scripted", message: "ready") }
    func complete(_ request: AICompletionRequest) async -> AICompletionResponse {
        AICompletionResponse(model: request.model, content: batches.isEmpty ? "已处理完成" : batches.removeFirst())
    }
    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.started(model: request.model))
            continuation.yield(.answerDelta(batches.isEmpty ? "已处理完成" : batches.removeFirst()))
            continuation.yield(.completed)
            continuation.finish()
        }
    }
}

/// 覆盖真机使用的 OpenAI 原生 function calling：参数中的 items 是数组而不是
/// 预先转义的 JSON 字符串。
private final class NativeIndexProvider: AIProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [AIToolCall]
    private var recordedRequests: [AICompletionRequest] = []
    var supportsToolCalling: Bool { true }

    init(calls: [AIToolCall]) { self.calls = calls }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "native-index", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async -> AICompletionResponse {
        record(request)
        if !calls.isEmpty {
            let call = calls.removeFirst()
            return AICompletionResponse(model: request.model, content: "", finishReason: "tool_calls", toolCalls: [call])
        }
        return AICompletionResponse(model: request.model, content: "索引已完成。", finishReason: "stop")
    }

    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        record(request)
        return AsyncThrowingStream<AIStreamEvent, Error> { continuation in
            continuation.yield(.started(model: request.model))
            if !calls.isEmpty {
                let call = calls.removeFirst()
                continuation.yield(.toolCall(call))
            } else {
                continuation.yield(.answerDelta("索引已完成。"))
            }
            continuation.yield(.completed)
            continuation.finish()
        }
    }

    func requests() -> [AICompletionRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    private func record(_ request: AICompletionRequest) {
        lock.lock()
        recordedRequests.append(request)
        lock.unlock()
    }
}

/// A native-tool provider that deliberately returns ordinary text for the
/// classification turn.  It models gateways such as MiMo that may not honor
/// a named tool choice: the Runtime must still validate the JSON and perform
/// its private write transition itself.
private final class NativeJSONIndexProvider: AIProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [String]
    private var recordedRequests: [AICompletionRequest] = []
    var supportsToolCalling: Bool { true }
    let capabilities = ModelCapabilities(
        supportsToolCalling: true,
        supportsParallelTools: true,
        supportsToolChoice: true,
        supportsStrictSchema: true,
        toolMode: .openAIChat
    )

    init(responses: [String]) { self.responses = responses }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "native-json-index", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async -> AICompletionResponse {
        record(request)
        return AICompletionResponse(model: request.model, content: nextResponse())
    }

    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        record(request)
        let response = nextResponse()
        return AsyncThrowingStream { continuation in
            continuation.yield(.started(model: request.model))
            continuation.yield(.answerDelta(response))
            continuation.yield(.completed)
            continuation.finish()
        }
    }

    func requests() -> [AICompletionRequest] {
        lock.lock(); defer { lock.unlock() }
        return recordedRequests
    }

    private func nextResponse() -> String {
        lock.lock(); defer { lock.unlock() }
        return responses.isEmpty ? "索引已完成。" : responses.removeFirst()
    }

    private func record(_ request: AICompletionRequest) {
        lock.lock(); defer { lock.unlock() }
        recordedRequests.append(request)
    }
}

/// 先模拟 Provider 已经用同一原生协议重试失败，再在工作流恢复请求中继续。
private final class TransientNativeIndexProvider: AIProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [String]
    private var failuresRemaining: Int
    private var recordedRequests: [AICompletionRequest] = []

    let capabilities = ModelCapabilities(
        maxContextTokens: 32_000,
        maxOutputTokens: 4_096,
        supportsToolCalling: true,
        supportsParallelTools: true,
        supportsToolChoice: true,
        supportsStrictSchema: true,
        supportsStreaming: true,
        toolMode: .openAIChat
    )

    var supportsToolCalling: Bool { true }

    init(responses: [String], failures: Int = 2) {
        self.responses = responses
        self.failuresRemaining = failures
    }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "transient-native-index", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async throws -> AICompletionResponse {
        record(request)
        return nextResponse(model: request.model)
    }

    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        let result = nextStreamResult(request)
        return AsyncThrowingStream<AIStreamEvent, Error> { continuation in
            switch result {
            case let .failure(error):
                continuation.finish(throwing: error)
            case let .text(text):
                continuation.yield(.started(model: request.model))
                continuation.yield(.answerDelta(text))
                continuation.yield(.completed)
                continuation.finish()
            case .final:
                continuation.yield(.started(model: request.model))
                continuation.yield(.answerDelta("索引已完成。"))
                continuation.yield(.completed)
                continuation.finish()
            }
        }
    }

    func requests() -> [AICompletionRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    private enum StreamResult {
        case failure(Error)
        case text(String)
        case final
    }

    private func nextStreamResult(_ request: AICompletionRequest) -> StreamResult {
        lock.lock()
        defer { lock.unlock() }
        recordedRequests.append(request)
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            return .failure(AIProviderError.httpStatus(500))
        }
        guard !responses.isEmpty else { return .final }
        return .text(responses.removeFirst())
    }

    private func nextResponse(model: String) -> AICompletionResponse {
        lock.lock()
        defer { lock.unlock() }
        return AICompletionResponse(model: model, content: responses.isEmpty ? "索引已完成。" : responses.removeFirst(), finishReason: "stop")
    }

    private func record(_ request: AICompletionRequest) {
        lock.lock()
        recordedRequests.append(request)
        lock.unlock()
    }
}

private actor IndexResultCollector {
    private var texts: [String] = []
    func record(_ message: AgentChatMessage) {
        texts += message.messages.compactMap {
            switch $0 {
            case let .text(value): value
            case let .error(value): value
            case let .toolProgress(step): step
            case let .streaming(value): value
            default: nil
            }
        }
    }
    func contains(_ text: String) -> Bool { texts.contains { $0.contains(text) } }
    func allTexts() -> [String] { texts }
}

// MARK: - Helpers

private func makeV2Store() throws -> LocalCatalogStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return try LocalCatalogStore(url: dir.appendingPathComponent("catalog.sqlite"))
}

private func makeV2Track(serverID: ServerID, remoteID: String, title: String) -> Track {
    Track(
        id: TrackID(rawValue: remoteID), serverID: serverID,
        albumID: AlbumID(rawValue: "\(remoteID)-album"),
        artistID: ArtistID(rawValue: "\(remoteID)-artist"),
        title: title, artistName: "Artist \(serverID.rawValue)",
        albumTitle: "Album \(serverID.rawValue)", duration: 200
    )
}

private func seedV2(_ store: LocalCatalogStore, _ tracks: [Track]) async throws {
    guard let serverID = tracks.first?.serverID else { return }
    let session = try await store.beginSync(serverID: serverID, mode: .full)
    try await store.stageTracks(tracks, session: session)
    try await store.completeSync(session, completedAt: .now)
}

// MARK: - v2 工具执行

#if false
// Superseded by RecommendationIndexSkillRuntimeTests. These legacy model-tool
// fixtures intentionally lack Runtime-generated batch identity and must not
// exercise the retired public batch/write protocol.
@Test("legacy Recommendation Index model-tool path")
func recommendationIndexTextAgentRoundTrip() async throws {
    let store = try makeV2Store()
    let serverID: ServerID = "test-server"
    try await seedV2(store, [makeV2Track(serverID: serverID, remoteID: "v2-index-1", title: "Night Piano")])
    let gid = GlobalID(serverID: serverID, remoteID: "v2-index-1")
    let classification = RecommendationIndexClassification(
        id: gid.description,
        moods: ["平静"], scenes: ["深夜"], energy: 2,
        tempo: 2, acousticness: 5, danceability: 1,
        vocals: ["器乐"], textures: ["钢琴"], styles: ["轻音乐"], confidence: 0.96
    )
    let itemsJSON = String(decoding: try JSONEncoder().encode([classification]), as: UTF8.self)
    let provider = IndexScriptedProvider([
        // The model provides classification data only.  The Runtime owns the
        // write_batch transition and executes it after structural validation.
        itemsJSON,
    ])
    let collector = IndexResultCollector()
    await AgentRunner.run(
        userText: "构建推荐索引 V2，只处理一批",
        provider: provider,
        model: "scripted-model",
        bridge: MockAgentBridge(activeServerID: serverID),
        catalog: store,
        context: .init(serverID: serverID, currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )
    let status = try await store.recommendationIndexStatus(serverID: serverID)
    #expect(status.indexedTracks == 1)
    #expect(status.pendingTracks == 0)
    #expect(try await store.recommendationIndexTrackIDs(serverID: serverID, query: "深夜") == [gid])
    #expect(await collector.contains("推荐索引 V2 已完成"))
}

@Test("原生工具调用可用结构化数组写入 V2（固定维度）")
func recommendationIndexNativeStructuredWrite() async throws {
    let store = try makeV2Store()
    let serverID: ServerID = "native-index-server"
    try await seedV2(store, [makeV2Track(serverID: serverID, remoteID: "native-1", title: "Chamber Night")])
    let gid = GlobalID(serverID: serverID, remoteID: "native-1")
    let arguments: [String: Any] = [
        "items": [[
            "id": gid.description,
            "moods": ["平静"],
            "scenes": ["深夜"],
            "energy": 2,
            "tempo": 2,
            "acousticness": 5,
            "danceability": 1,
            "vocals": ["器乐"],
            "textures": ["弦乐组"],
            "styles": ["古典"],
            "confidence": 0.94,
        ]],
    ]
    let argumentData = try JSONSerialization.data(withJSONObject: arguments)
    let provider = NativeJSONIndexProvider(responses: [
        String(decoding: argumentData, as: UTF8.self),
    ])
    let collector = IndexResultCollector()

    await AgentRunner.run(
        userText: "开始索引 V2",
        provider: provider,
        model: "native-index-model",
        bridge: MockAgentBridge(activeServerID: serverID),
        catalog: store,
        context: .init(serverID: serverID, currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )

    let status = try await store.recommendationIndexStatus(serverID: serverID)
    #expect(status.pendingTracks == 0)
    let fixed = try await store.readRecommendationIndex(serverID: serverID, dimension: "instrument", value: "弦乐组")
    #expect(fixed.map(\.track.id) == [gid.description])
    #expect(await collector.contains("tool_search") == false)
    #expect(provider.requests().first?.toolChoice == .auto)
    #expect(provider.requests().allSatisfy { request in
        !(request.tools?.contains { $0.name == "library_index_v2_next_batch" || $0.name == "library_index_v2_write_batch" } ?? false)
    })

    let definitions = ToolSelector.toolDefinitions(
        from: AgentToolRegistry.all.filter { $0.name == "library_index_v2_write_batch" },
        strict: true,
        activeSkillID: "recommendation-index-v2"
    )
    #expect(definitions.isEmpty)
}

@Test("模型重复调用内部 write_batch 时受控失败且不会写入")
func recommendationIndexRejectsModelOwnedWriteCalls() async throws {
    let store = try makeV2Store()
    let serverID: ServerID = "malformed-index-server"
    try await seedV2(store, [makeV2Track(serverID: serverID, remoteID: "malformed-1", title: "Recover Me")])
    let gid = GlobalID(serverID: serverID, remoteID: "malformed-1")
    let arguments = try JSONSerialization.data(withJSONObject: ["items": [
        ["id": gid.description, "moods": ["平静"], "scenes": ["深夜"], "energy": 2,
         "tempo": 2, "acousticness": 5, "danceability": 1, "vocals": ["器乐"],
         "textures": ["钢琴"], "styles": ["轻音乐"], "confidence": 0.9],
    ]])
    let collector = IndexResultCollector()
    let provider = NativeIndexProvider(calls: [
        .init(id: "bad-write", name: "library_index_v2_write_batch", arguments: #"{"items":[{"id":"malformed-index-server:malformed-1"}"#),
        .init(id: "good-write", name: "library_index_v2_write_batch", arguments: String(decoding: arguments, as: UTF8.self)),
    ])
    await AgentRunner.run(
        userText: "构建推荐索引 V2", provider: provider, model: "native-index-model",
        bridge: MockAgentBridge(activeServerID: serverID), catalog: store,
        context: .init(serverID: serverID, currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true }, emit: { await collector.record($0) }
    )
    let status = try await store.recommendationIndexStatus(serverID: serverID)
    #expect(status.pendingUniqueTracks == 1)
    #expect(await collector.contains("模型尝试调用 Runtime 内部步骤"))
    #expect(await collector.contains("连续无效"))
    #expect(provider.requests().count == 3)
    let malformedTranscriptCalls = provider.requests()
        .flatMap { $0.messages.flatMap { $0.toolCalls ?? [] } }
        .filter { call in
            if case .string = call.arguments { return true }
            return false
        }
    #expect(malformedTranscriptCalls.isEmpty)
}

@Test("V2 原生 Provider 500 后从工作流检查点恢复，不重复已写入批次")
func recommendationIndexTransientProviderFailureRecovers() async throws {
    let store = try makeV2Store()
    let serverID: ServerID = "transient-provider-index-server"
    let tracks = (0..<8).map {
        makeV2Track(serverID: serverID, remoteID: "transient-\($0)", title: "Transient \($0)")
    }
    try await seedV2(store, tracks)

    func classification(for id: String) -> RecommendationIndexClassification {
        RecommendationIndexClassification(
            id: id,
            moods: ["平静"], scenes: ["深夜"], energy: 2,
            tempo: 2, acousticness: 5, danceability: 1,
            vocals: ["器乐"], textures: ["钢琴"], styles: ["轻音乐"], confidence: 0.94
        )
    }

    let ids = tracks.map { GlobalID(serverID: serverID, remoteID: $0.id.rawValue).description }
    let firstItems = ids.prefix(4).map(classification)
    let secondItems = ids.suffix(4).map(classification)
    let provider = TransientNativeIndexProvider(responses: [
        String(decoding: try JSONEncoder().encode(["items": firstItems]), as: UTF8.self),
        String(decoding: try JSONEncoder().encode(["items": secondItems]), as: UTF8.self),
    ])
    let collector = IndexResultCollector()

    await AgentRunner.run(
        userText: "构建推荐索引 V2",
        provider: provider,
        model: "transient-native-index",
        bridge: MockAgentBridge(activeServerID: serverID),
        catalog: store,
        context: .init(serverID: serverID, currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )

    let status = try await store.recommendationIndexStatus(serverID: serverID)
    let didResumeOnSameProtocol = await collector.contains("保持原协议恢复")
    #expect(status.pendingUniqueTracks == 0)
    #expect(didResumeOnSameProtocol)
    #expect(provider.requests().count >= 4) // 两次同协议 500 重试 + 两个恢复后的分类回合
}

#endif

@Test("1000 首 Recommendation Index 分片在一次模拟截断后仍可从 pending 完成")
func recommendationIndexThousandTrackRecovery() async throws {
    let store = try makeV2Store()
    let serverID: ServerID = "thousand-index-server"
    try await seedV2(store, (0..<1_000).map { makeV2Track(serverID: serverID, remoteID: "track-\($0)", title: "Track \($0)") })
    var limit = 24
    var batchNumber = 0
    while true {
        let batch = try await store.nextRecommendationIndexBatch(serverID: serverID, limit: limit)
        if batch.tracks.isEmpty { break }
        batchNumber += 1
        // 第七批模拟 function arguments 被截断：不写库、缩批，再从 pending 重取。
        if batchNumber == 7 {
            limit = 12
            continue
        }
        let items = batch.tracks.map {
            RecommendationIndexClassification(
                id: $0.id, moods: ["平静"], scenes: ["深夜"], energy: 3,
                tempo: 2, acousticness: 4, danceability: 2, vocals: ["器乐"],
                textures: ["钢琴"], styles: ["轻音乐"], confidence: 0.9
            )
        }
        #expect(try await store.writeRecommendationIndex(items, serverID: serverID) == items.count)
    }
    let status = try await store.recommendationIndexStatus(serverID: serverID)
    #expect(status.pendingTracks == 0)
        #expect(status.pendingUniqueTracks == 0)
    #expect(status.pendingUniqueTracks == 0)
}

@Test("v2 playback_play_song executes through bridge")
func v2PlaySong() async throws {
    let store = try makeV2Store()
    try await seedV2(store, [makeV2Track(serverID: "test-server", remoteID: "v2-1", title: "V2Song")])
    let bridge = MockAgentBridge(activeServerID: "test-server")
    let gid = GlobalID(serverID: "test-server", remoteID: "v2-1")
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "playback_play_song", arguments: ["trackID": gid.description]),
        bridge: bridge, catalog: store, serverID: "test-server", systemService: nil
    )
    #expect(result.success)
    #expect(await bridge.playedTracks.contains(gid))
}

@Test("v2 queue_play_next inserts after current")
func v2QueuePlayNext() async throws {
    let store = try makeV2Store()
    try await seedV2(store, [makeV2Track(serverID: "test-server", remoteID: "v2-1", title: "V2Song")])
    let bridge = MockAgentBridge(activeServerID: "test-server")
    let gid = GlobalID(serverID: "test-server", remoteID: "v2-1")
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "queue_play_next", arguments: ["trackID": gid.description]),
        bridge: bridge, catalog: store, serverID: "test-server", systemService: nil
    )
    #expect(result.success)
}

@Test("v2 favorite_set toggles song favorite")
func v2FavoriteSet() async throws {
    let store = try makeV2Store()
    try await seedV2(store, [makeV2Track(serverID: "test-server", remoteID: "v2-1", title: "V2Song")])
    let bridge = MockAgentBridge(activeServerID: "test-server")
    let gid = GlobalID(serverID: "test-server", remoteID: "v2-1")
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "favorite_set", arguments: ["targetType": "song", "targetID": gid.description, "value": "true"]),
        bridge: bridge, catalog: store, serverID: "test-server", systemService: nil,
        allowsFavoritesAndRatings: true
    )
    #expect(result.success)
    #expect(await bridge.likedTracks.contains(gid))
}

@Test("v2 playback_set_repeat parses mode")
func v2SetRepeat() async throws {
    let store = try makeV2Store()
    let bridge = MockAgentBridge()
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "playback_set_repeat", arguments: ["mode": "one"]),
        bridge: bridge, catalog: store, serverID: nil, systemService: nil
    )
    #expect(result.success)
}

@Test("v2 library_search returns track cards")
func v2LibrarySearch() async throws {
    let store = try makeV2Store()
    try await seedV2(store, [makeV2Track(serverID: "test-server", remoteID: "v2-1", title: "七里香")])
    let bridge = MockAgentBridge(activeServerID: "test-server")
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "library_search", arguments: ["query": "七里香", "kind": "song"]),
        bridge: bridge, catalog: store, serverID: "test-server", systemService: nil
    )
    #expect(result.success)
    if case let .trackCards(cards) = result.payload {
        #expect(cards.first?.title == "七里香")
    } else {
        Issue.record("expected track cards payload")
    }
}

@Test("v2 library_search empty result is explicit success")
func v2LibrarySearchEmptyResultIsExplicit() async throws {
    let store = try makeV2Store()
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "library_search", arguments: ["query": "曲库里不存在的歌曲", "kind": "song"]),
        bridge: MockAgentBridge(activeServerID: "test-server"),
        catalog: store,
        serverID: "test-server",
        systemService: nil
    )
    #expect(result.success)
    #expect(result.summary == "未找到匹配结果")
    if case let .text(message) = result.payload {
        #expect(message.contains("未找到"))
    } else {
        Issue.record("expected explicit empty-search text payload")
    }
}

// MARK: - 系统服务工具

@Test("v2 app_get_context uses system service")
func v2AppContext() async throws {
    let store = try makeV2Store()
    let bridge = MockAgentBridge()
    let system = StubSystemService()
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "app_get_context", arguments: [:]),
        bridge: bridge, catalog: store, serverID: nil, systemService: system
    )
    #expect(result.success)
    #expect(result.summary.contains("Test Server"))
}

@Test("歌曲详情不在收藏/评分权限关闭时外发个人状态，修改权限另由 Runtime 授权")
func v2FavoriteAndRatingPrivacyGate() async throws {
    let store = try makeV2Store()
    let serverID: ServerID = "s"
    var track = makeV2Track(serverID: serverID, remoteID: "private-track", title: "Private Track")
    track.isFavorite = true
    track.rating = 5
    try await seedV2(store, [track])
    let call = ToolCall(
        name: "library_get_song",
        arguments: ["trackID": .string("s:private-track")]
    )

    let hidden = await AgentToolkit.executeV2(
        call,
        bridge: MockAgentBridge(activeServerID: serverID),
        catalog: store,
        serverID: serverID,
        systemService: nil,
        allowsFavoritesAndRatings: false
    )
    let hiddenText = if case let .text(value) = hidden.payload { value } else { "" }
    #expect(hidden.success)
    #expect(!hiddenText.contains("已收藏"))
    #expect(!hiddenText.contains("评分 5"))

    let visible = await AgentToolkit.executeV2(
        call,
        bridge: MockAgentBridge(activeServerID: serverID),
        catalog: store,
        serverID: serverID,
        systemService: nil,
        allowsFavoritesAndRatings: true
    )
    let visibleText = if case let .text(value) = visible.payload { value } else { "" }
    #expect(visible.success)
    #expect(visibleText.contains("已收藏"))
    #expect(visibleText.contains("评分 5"))

    // Disclosure permission must not block a trusted executor after the
    // Runtime has already authorized the explicit mutation request.
    let trustedBridge = MockAgentBridge(activeServerID: serverID)
    let trustedMutation = await AgentToolkit.executeV2(
        ToolCall(
            name: "favorite_set",
            arguments: ["targetType": "song", "targetID": "s:private-track", "value": "true"]
        ),
        bridge: trustedBridge,
        catalog: store,
        serverID: serverID,
        systemService: nil,
        allowsFavoritesAndRatings: false
    )
    #expect(trustedMutation.success)
    #expect(await trustedBridge.likedTracks.contains(GlobalID(serverID: serverID, remoteID: "private-track")))

    // A model run needs authorization from the original request, independently
    // of whether the result can be disclosed to the provider.
    let mutationCall = ToolCall(
        name: "favorite_set",
        arguments: ["targetType": "song", "targetID": "s:private-track", "value": "true"]
    )
    let missingAuthorization = await ToolRuntime.execute(
        mutationCall,
        bridge: MockAgentBridge(activeServerID: serverID),
        catalog: store,
        serverID: serverID,
        systemService: nil,
        privacyPermissions: AIPrivacyPermissions(),
        authorizationContext: SideEffectAuthorizationContext(originalUserRequest: "播放这首歌"),
        executionLease: ToolExecutionLease(runID: UUID(), sessionID: UUID(), generation: 1)
    )
    #expect(!missingAuthorization.success)
    #expect(missingAuthorization.failure?.code == "operation_not_authorized")

    let authorizedBridge = MockAgentBridge(activeServerID: serverID)
    let authorization = SideEffectAuthorizationContext(originalUserRequest: "收藏这首歌")
    #expect(authorization.allowedOperations.contains(.favoriteSet))
    let authorizedMutation = await ToolRuntime.execute(
        mutationCall,
        bridge: authorizedBridge,
        catalog: store,
        serverID: serverID,
        systemService: nil,
        privacyPermissions: AIPrivacyPermissions(),
        authorizationContext: authorization,
        executionLease: ToolExecutionLease(runID: UUID(), sessionID: UUID(), generation: 1)
    )
    #expect(authorizedMutation.success)
    #expect(await authorizedBridge.likedTracks.contains(GlobalID(serverID: serverID, remoteID: "private-track")))
}

@Test("lyrics_get 在系统工具层遵守正文隐私开关")
func v2LyricsPrivacyGate() async throws {
    let store = try makeV2Store()
    let bridge = MockAgentBridge(activeServerID: "s")
    let system = StubSystemService()
    let call = ToolCall(name: "lyrics_get", arguments: ["trackID": "srv:t1"])

    let hidden = await AgentToolkit.executeV2(
        call,
        bridge: bridge,
        catalog: store,
        serverID: ServerID(rawValue: "s"),
        systemService: system,
        allowsLyrics: false
    )
    #expect(hidden.success)
    #expect(hidden.summary.contains("按隐私设置隐藏"))
    #expect(!hidden.summary.contains("绝密歌词正文"))

    let visible = await AgentToolkit.executeV2(
        call,
        bridge: bridge,
        catalog: store,
        serverID: ServerID(rawValue: "s"),
        systemService: system,
        allowsLyrics: true
    )
    #expect(visible.success)
    #expect(visible.summary.contains("绝密歌词正文"))
}

@Test("隐私关闭时历史读取与个人筛选仍在本地执行")
func v2PersonalStateToolsRemainLocallyExecutable() async throws {
    let store = try makeV2Store()
    try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "Private Song")])
    try await store.setFavorite(GlobalID(serverID: "s", remoteID: "1"), value: true)
    let bridge = MockAgentBridge(activeServerID: "s")

    var permissions = AIPrivacyPermissions()
    permissions.allowsMetadata = true

    let recent = await AgentToolkit.executeV2(
        ToolCall(name: "library_get_recently_played", arguments: ["limit": "5"]),
        bridge: bridge,
        catalog: store,
        serverID: "s",
        systemService: nil,
        privacyPermissions: permissions
    )
    #expect(recent.success)

    let favoriteFilter = await AgentToolkit.executeV2(
        ToolCall(name: "library_select_tracks", arguments: ["favoritesOnly": "true"]),
        bridge: bridge,
        catalog: store,
        serverID: "s",
        systemService: nil,
        privacyPermissions: permissions
    )
    #expect(favoriteFilter.success)

    let historySort = await AgentToolkit.executeV2(
        ToolCall(name: "library_select_tracks", arguments: ["sort": "recentlyPlayed"]),
        bridge: bridge,
        catalog: store,
        serverID: "s",
        systemService: nil,
        privacyPermissions: permissions
    )
    #expect(historySort.success)

    try await store.setDisliked(GlobalID(serverID: "s", remoteID: "1"), value: true)
    let personalStateHidden = await AgentToolkit.executeV2(
        ToolCall(name: "library_select_tracks", arguments: ["limit": "5", "sort": "title"]),
        bridge: bridge,
        catalog: store,
        serverID: "s",
        systemService: nil,
        privacyPermissions: permissions
    )
    #expect(personalStateHidden.success)
    if case let .trackCards(cards)? = personalStateHidden.payload {
        #expect(cards.contains { $0.globalID.remoteID == "1" })
    } else {
        #expect(Bool(false), "隐私关闭时仍应返回不受个人状态影响的候选")
    }

    var metadataPermissions = AIPrivacyPermissions()
    metadataPermissions.allowsMetadata = false
    let hiddenSummary = await AgentToolkit.executeV2(
        ToolCall(name: "library_get_summary", arguments: [:]),
        bridge: bridge,
        catalog: store,
        serverID: "s",
        systemService: nil,
        privacyPermissions: metadataPermissions
    )
    #expect(hiddenSummary.success)
}

@Test("元数据关闭时 queue_get 与 result_present_tracks 仍本地执行")
func v2MetadataDoesNotBlockQueueAndPresentation() async throws {
    let store = try makeV2Store()
    try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "t1", title: "Queue Track")])
    let bridge = MockAgentBridge(activeServerID: "s")
    var permissions = AIPrivacyPermissions()
    permissions.allowsMetadata = false

    let queueDescriptor = try #require(AgentToolRegistry.descriptor(for: "queue_get"))
    #expect(queueDescriptor.requiredDisclosureCategories.contains(.metadata))
    let queue = await AgentToolkit.executeV2(
        ToolCall(name: "queue_get"),
        bridge: bridge,
        catalog: store,
        serverID: "s",
        systemService: nil,
        privacyPermissions: permissions
    )
    #expect(queue.success)

    let presentationDescriptor = try #require(AgentToolRegistry.descriptor(for: "result_present_tracks"))
    #expect(presentationDescriptor.requiredDisclosureCategories.contains(.metadata))
    let presentation = await AgentToolkit.executeV2(
        ToolCall(name: "result_present_tracks", arguments: ["trackIDs": .array([.string("s:t1")])]),
        bridge: bridge,
        catalog: store,
        serverID: "s",
        systemService: nil,
        privacyPermissions: permissions
    )
    #expect(presentation.success)
}

@Test("v2 server_test_connection reports real result")
func v2ServerTestConnection() async throws {
    let store = try makeV2Store()
    let bridge = MockAgentBridge()
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "server_test_connection", arguments: ["serverID": "srv"]),
        bridge: bridge, catalog: store, serverID: nil, systemService: nil
    )
    #expect(result.success)
    #expect(result.summary.contains("连接成功"))
    #expect(!result.summary.contains("token"))
    #expect(!result.summary.contains("http"))
}

@Test("server_test_connection 的失败不能伪装成工具成功")
func serverTestConnectionReportsFailure() async throws {
    let store = try makeV2Store()
    let bridge = MockAgentBridge(activeServerID: "active-server")
    bridge.testConnectionResult = false
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "server_test_connection", arguments: ["serverID": "other-server"]),
        bridge: bridge,
        catalog: store,
        serverID: ServerID(rawValue: "active-server"),
        systemService: nil
    )
    #expect(!result.success)
    #expect(result.summary.contains("other-server"))
}

@Test("v2 system tool without service returns unavailable")
func v2SystemToolWithoutService() async throws {
    let store = try makeV2Store()
    let bridge = MockAgentBridge()
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "cache_get_status", arguments: [:]),
        bridge: bridge, catalog: store, serverID: nil, systemService: nil
    )
    #expect(result.success == false)
    #expect(result.summary.contains("系统服务不可用"))
}

@Test("v2 diagnostics_playback returns diagnostics")
func v2Diagnostics() async throws {
    let store = try makeV2Store()
    let bridge = MockAgentBridge()
    let system = StubSystemService()
    let result = await AgentToolkit.executeV2(
        ToolCall(name: "diagnostics_playback", arguments: [:]),
        bridge: bridge, catalog: store, serverID: nil, systemService: system
    )
    #expect(result.success)
    #expect(result.summary.contains("状态"))
}

// MARK: - 队列 v2 工具

@Suite("队列 v2 工具")
struct QueueV2Tests {
    @Test("queue_replace 直接执行，queue_clear 由高风险策略标记确认")
    func confirmationAndExecution() async throws {
        let store = try makeV2Store()
        let tracks = [
            makeV2Track(serverID: "s", remoteID: "1", title: "A"),
            makeV2Track(serverID: "s", remoteID: "2", title: "B"),
        ]
        try await seedV2(store, tracks)
        let bridge = MockAgentBridge(activeServerID: "s")

        // 普通队列变更可直接执行；清空整个队列属于高影响操作，由
        // ToolLoop 在进入执行前展示确认。底层 registry 执行器本身只负责
        // 执行已经通过上层确认的调用。
        #expect(AgentToolRegistry.descriptor(for: "queue_replace")?.confirmationPolicy == Optional(ToolConfirmationPolicy.none))
        #expect(AgentToolRegistry.descriptor(for: "queue_clear")?.confirmationPolicy.requiresExplicitUserApproval == true)
        #expect(AgentToolRegistry.descriptor(for: "queue_clear")?.permission == .destructive)

        let clear = await AgentToolkit.executeV2(
            ToolCall(name: "queue_clear", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(clear.success)

        let replace = await AgentToolkit.executeV2(
            ToolCall(name: "queue_replace", arguments: [
                "trackIDs": .array([.string("s:1"), .string("s:2")]),
            ]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(replace.success)
        #expect(bridge.replacedQueues.last == [GlobalID(serverID: "s", remoteID: "1"), GlobalID(serverID: "s", remoteID: "2")])
    }

    @Test("queue_save_as_playlist 调用 bridge 创建歌单")
    func saveAsPlaylist() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "A")])
        let bridge = MockAgentBridge(activeServerID: "s")

        let result = await AgentToolkit.executeV2(
            ToolCall(name: "queue_save_as_playlist", arguments: ["name": "我的队列"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(bridge.createdPlaylistNames.contains("我的队列"))
    }

    @Test("queue_move 调用 bridge 调整顺序")
    func moveQueue() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "A")])
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "queue_move", arguments: ["from": "0", "to": "1"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("调整"))
    }

    @Test("queue_move 仅在 bridge 确认成功后才报告成功")
    func moveQueueReportsBridgeFailure() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        bridge.mutationResult = .failed("队列下标无效，未调整顺序")

        let result = await AgentToolkit.executeV2(
            ToolCall(name: "queue_move", arguments: ["from": "0", "to": "1"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )

        #expect(!result.success)
        #expect(result.summary.contains("未调整"))
    }

    @Test("queue_shuffle_remaining 调用 bridge")
    func shuffleRemaining() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "A")])
        let bridge = MockAgentBridge(activeServerID: "s")

        let result = await AgentToolkit.executeV2(
            ToolCall(name: "queue_shuffle_remaining", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
    }
}

@Suite("推荐工具")
struct RecommendToolTests {
    @Test("recommend_by_mood 走系统服务并返回结果")
    func recommendByMood() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()

        let result = await AgentToolkit.executeV2(
            ToolCall(name: "recommend_by_mood", arguments: ["mood": "深夜", "limit": "5"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("深夜"))
    }

    @Test("recommend_by_mood 缺少 mood 参数返回参数错误")
    func recommendByMoodRequiresMood() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()

        let result = await AgentToolkit.executeV2(
            ToolCall(name: "recommend_by_mood", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(!result.success)
    }
}

@Suite("睡眠定时 / 约束推荐 / 智能队列 / 诊断导出")
struct AgentP1GTests {
    @Test("playback_set_sleep_timer 调用 bridge 并返回成功")
    func setSleepTimer() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_set_sleep_timer", arguments: ["mode": "afterMinutes", "minutes": "30"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
    }

    @Test("playback_get_sleep_timer 返回状态")
    func getSleepTimer() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_get_sleep_timer", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("睡眠定时"))
    }

    @Test("recommend_by_constraints 走系统服务")
    func recommendByConstraints() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "A")])
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "recommend_by_constraints", arguments: ["favoritesOnly": "true", "limit": "5"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system,
            allowsFavoritesAndRatings: true
        )
        #expect(result.success)
    }

    @Test("smart_queue_generate 只返回预览，不替换队列")
    func smartQueuePreview() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "A")])
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "smart_queue_generate", arguments: ["limit": "5"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("预览"))
    }

    @Test("diagnostics_export_report 返回脱敏报告")
    func exportReport() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "diagnostics_export_report", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("诊断报告"))
    }
}

@Suite("统计工具")
struct StatsToolTests {
    @Test("stats_get_top_items 走系统服务")
    func topItems() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "stats_get_top_items", arguments: ["kind": "artist", "limit": "5"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system,
            privacyPermissions: {
                var permissions = AIPrivacyPermissions()
                permissions.allowsPlaybackHistory = true
                return permissions
            }()
        )
        #expect(result.success)
        #expect(result.summary.contains("最常听"))

        var metadataHidden = AIPrivacyPermissions()
        metadataHidden.allowsMetadata = false
        metadataHidden.allowsPlaybackHistory = true
        let hidden = await AgentToolkit.executeV2(
            ToolCall(name: "stats_get_top_items", arguments: ["kind": "artist", "limit": "5"]),
            bridge: bridge,
            catalog: store,
            serverID: ServerID(rawValue: "s"),
            systemService: system,
            privacyPermissions: metadataHidden
        )
        #expect(hidden.success)
        #expect(hidden.summary.contains("最常听"))
    }

    @Test("stats_get_format_distribution 走系统服务")
    func formatDistribution() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "stats_get_format_distribution", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
    }

    @Test("stats_get_storage_distribution 走系统服务")
    func storageDistribution() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "stats_get_storage_distribution", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
    }

    @Test("playback_set_speed 调用 bridge")
    func setSpeed() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_set_speed", arguments: ["rate": "1.25"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("1.25"))
    }
}

@Suite("资料库维护工具")
struct MaintenanceToolTests {
    @Test("library_find_duplicates 报告同名同艺人疑似重复")
    func findDuplicates() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [
            makeV2Track(serverID: "s", remoteID: "1", title: "七里香"),
            makeV2Track(serverID: "s", remoteID: "2", title: "七里香"),
        ])
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "library_find_duplicates", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("疑似重复"))
    }

    @Test("library_find_metadata_issues 报告缺年份/流派/封面")
    func findMetadataIssues() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "无元数据")])
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "library_find_metadata_issues", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("缺少年份"))
    }

    @Test("library_find_unplayable 报告无流地址且未离线")
    func findUnplayable() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "无地址")])
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "library_find_unplayable", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("尚未缓存播放地址"))
    }
}

@Suite("封面/缓存维护工具")
struct ArtworkCacheMaintenanceTests {
    @Test("library_find_broken_artwork 走系统服务")
    func brokenArtwork() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "library_find_broken_artwork", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("封面"))
    }

    @Test("library_find_stale_cache 走系统服务")
    func staleCache() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "library_find_stale_cache", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("缓存"))
    }
}

@Suite("控制中心对比工具")
struct NowPlayingDiagnosticsTests {
    @Test("diagnostics_now_playing 走系统服务并报告一致性")
    func nowPlaying() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "diagnostics_now_playing", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("控制中心"))
    }
}

@Suite("播放随机 / 系统集成状态工具")
struct PlaybackRandomAndSystemToolsTests {
    @Test("playback_play_random 将 limit 原样传给 bridge")
    func playRandom() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "A")])
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_play_random", arguments: ["limit": "10"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("随机"))
        #expect(bridge.randomLimits == [10])
    }

    @Test("playback_play_random 未指定数量时默认 24 首")
    func playRandomDefaultsToTwentyFour() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "A")])
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_play_random", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(bridge.randomLimits == [24])
    }

    @Test("ios_siri_get_status 走系统服务")
    func siriStatus() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "ios_siri_get_status", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("Siri"))
    }

    @Test("ios_shortcuts_list 列出快捷指令")
    func shortcutsList() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "ios_shortcuts_list", arguments: [:]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("快捷指令"))
    }
}

@Suite("最近添加 / 最常播放工具")
struct RecentlyAddedAndMostPlayedTests {
    @Test("library_get_recently_added 走系统服务")
    func recentlyAdded() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "library_get_recently_added", arguments: ["days": "30", "limit": "5"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("添加"))
    }

    @Test("library_get_most_played 走系统服务")
    func mostPlayed() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "library_get_most_played", arguments: ["limit": "5"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system,
            privacyPermissions: {
                var permissions = AIPrivacyPermissions()
                permissions.allowsPlaybackHistory = true
                return permissions
            }()
        )
        #expect(result.success)
        #expect(result.summary.contains("最常播放"))
    }
}

@Suite("GlobalID 服务器归属校验")
struct GlobalIDServerScopeTests {
    @Test("跨服务器 GlobalID 被拒绝（旧会话 ID 失效）")
    func rejectsCrossServerID() async throws {
        let store = try makeV2Store()
        // 当前服务器 s 有 1 首；另一台服务器 other 也有 1 首（同 remoteID）。
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "CurrentServer")])
        try await seedV2(store, [makeV2Track(serverID: "other", remoteID: "1", title: "OtherServer")])
        let bridge = MockAgentBridge(activeServerID: "s")

        // 用 other:1 播放，当前活跃服务器是 s → 必须拒绝。
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_play_song", arguments: ["trackID": "other:1"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(!result.success)

        // 当前服务器 s:1 → 正常成功。
        let ok = await AgentToolkit.executeV2(
            ToolCall(name: "playback_play_song", arguments: ["trackID": "s:1"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(ok.success)
    }
}

@Suite("音乐下载（MoviePilot）工具")
struct MusicDownloadToolTests {
    private func makeStoreAndBridge() throws -> (LocalCatalogStore, MockAgentBridge) {
        (try makeV2Store(), MockAgentBridge(activeServerID: "s"))
    }

    @Test("未配置时搜索返回明确提示")
    func searchNotConfigured() async throws {
        let (store, bridge) = try makeStoreAndBridge()
        let system = StubSystemService()
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "music_download", arguments: ["action": "search", "artist": "周杰伦", "album": "魔杰座"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(!result.success)
        #expect(result.summary.contains("未配置"))
    }

    @Test("搜索命中专辑时返回候选与 album_matched_any")
    func searchWithCandidates() async throws {
        let (store, bridge) = try makeStoreAndBridge()
        let system = StubSystemService()
        system.musicSearchOverride = AgentMusicSearchResult(
            configured: true,
            keyword: "周杰伦 魔杰座",
            total: 2,
            albumMatchedAny: true,
            droppedVideo: 1,
            candidates: [
                AgentMusicCandidate(index: 1, ref: "abc1234:1", siteName: "QueenMusic", title: "周杰伦 - 魔杰座 FLAC", qualityLabel: "无损", quality: 90, relevance: 100, albumMatched: true, size: "612.0 MB", seeders: 88),
                AgentMusicCandidate(index: 2, ref: "def5678:2", siteName: "MTeam", title: "Jay Chou - Capricorn FLAC", qualityLabel: "无损", quality: 90, relevance: 70, albumMatched: true, size: "600.0 MB", seeders: 40),
            ]
        )
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "music_download", arguments: ["action": "search", "artist": "周杰伦", "album": "魔杰座", "album_aliases": "Capricorn"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("2 条候选"))
        let text = result.payloadText
        #expect(text.contains("已命中目标专辑"))
        #expect(text.contains("ref=abc1234:1"))
        #expect(text.contains("无损"))
    }

    @Test("专辑未命中时提示不可自动下载")
    func searchAlbumNotMatched() async throws {
        let (store, bridge) = try makeStoreAndBridge()
        let system = StubSystemService()
        system.musicSearchOverride = AgentMusicSearchResult(
            configured: true, total: 3, albumMatchedAny: false, candidates: [
                AgentMusicCandidate(index: 1, ref: "abc1234:1", siteName: "S", title: "某资源 FLAC", quality: 90, relevance: 50, albumMatched: false),
            ]
        )
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "music_download", arguments: ["action": "search", "artist": "周杰伦", "album": "魔杰座"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.payloadText.contains("未确认命中目标专辑"))
    }

    @Test("下载成功/失败结果格式化")
    func downloadFormats() async throws {
        let (store, bridge) = try makeStoreAndBridge()
        let system = StubSystemService()
        system.musicDownloadOverride = AgentMusicDownloadResult(configured: true, success: true, hash: "a1b2c3d4", savePath: "/downloads/Music/魔杰座", status: "downloading")
        let ok = await AgentToolkit.executeV2(
            ToolCall(name: "music_download", arguments: ["action": "download", "ref": "abc1234:1"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(ok.success)
        #expect(ok.summary.contains("已开始下载"))

        system.musicDownloadOverride = AgentMusicDownloadResult(configured: true, success: false, message: "下载种子内容为空")
        let fail = await AgentToolkit.executeV2(
            ToolCall(name: "music_download", arguments: ["action": "download", "ref": "abc1234:1"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(!fail.success)
        #expect(fail.summary.contains("下载种子内容为空"))
    }

    @Test("任务查询格式化")
    func tasksFormats() async throws {
        let (store, bridge) = try makeStoreAndBridge()
        let system = StubSystemService()
        system.musicTasksOverride = [AgentMusicTask(hash: "h1", title: "周杰伦 - 魔杰座", site: "QueenMusic", state: "downloading", progress: 45.2)]
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "music_download", arguments: ["action": "tasks"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("1 个"))
        #expect(result.payloadText.contains("45"))
    }
}

private extension ToolResult {
    /// 提取回传给模型的文本载荷（测试辅助）。
    var payloadText: String {
        if case let .text(value) = payload { return value }
        return ""
    }
}

@Suite("播放工具失败上报与服务器流播回退")
struct PlaybackToolFailureTests {
    @Test("本地播放失败时自动回退到服务器在线流播（流媒体播放不要求先同步/下载）")
    func playSongFallsBackToServerStreaming() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "七里香")])
        let bridge = MockAgentBridge(activeServerID: "s")
        bridge.playResult = false
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_play_song", arguments: ["trackID": "s:1"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("开始播放"))
        #expect(result.summary.contains("服务器在线流播"))
        #expect(bridge.serverPlayedTracks.count == 1)
    }

    @Test("本地目录没有、服务器也拿不到时返回失败并给出可操作指引")
    func playSongReportsFailureWhenBothFail() async throws {
        let store = try makeV2Store()
        let bridge = MockAgentBridge(activeServerID: "s")
        bridge.serverPlayResult = false
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_play_song", arguments: ["trackID": "s:1"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(!result.success)
        #expect(result.summary.contains("未找到该歌曲"))
        #expect(result.summary.contains("server_search"))
        #expect(bridge.playedTracks.isEmpty)
        #expect(bridge.serverPlayedTracks.count == 1)
    }

    @Test("本地目录尚未同步时，按服务器 ID 直接流播（不需要先下载/同步）")
    func playSongStreamsServerTrackNotInCatalog() async throws {
        let store = try makeV2Store()
        // 不 seed 任何曲目：trackID 只存在于服务器（模拟 server_search 找到但本地目录没有）。
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_play_song", arguments: ["trackID": "s:remote-9"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("服务器在线流播"))
        #expect(bridge.playedTracks.isEmpty)
        #expect(bridge.serverPlayedTracks == [GlobalID(serverID: "s", remoteID: "remote-9")])
    }

    @Test("播放目标存在时正常返回开始播放")
    func playSongSucceeds() async throws {
        let store = try makeV2Store()
        try await seedV2(store, [makeV2Track(serverID: "s", remoteID: "1", title: "七里香")])
        let bridge = MockAgentBridge(activeServerID: "s")
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "playback_play_song", arguments: ["trackID": "s:1"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: nil
        )
        #expect(result.success)
        #expect(result.summary.contains("开始播放"))
        #expect(bridge.playedTracks.count == 1)
    }
}

@Suite("音乐下载历史工具")
struct MusicDownloadHistoryTests {
    @Test("history 返回下载历史")
    func historyFormats() async throws {
        let (store, bridge) = try makeV2StoreAndBridge()
        let system = StubSystemService()
        system.musicHistoryOverride = AgentMusicHistoryResult(
            configured: true,
            liveAvailable: true,
            tasks: [AgentMusicTask(hash: "h1", title: "周杰伦 - 魔杰座", state: "completed", progress: 100)]
        )
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "music_download", arguments: ["action": "history"]),
            bridge: bridge, catalog: store, serverID: ServerID(rawValue: "s"), systemService: system
        )
        #expect(result.success)
        #expect(result.summary.contains("下载历史"))
        #expect(result.payloadText.contains("completed"))
    }

    private func makeV2StoreAndBridge() throws -> (LocalCatalogStore, MockAgentBridge) {
        (try makeV2Store(), MockAgentBridge(activeServerID: "s"))
    }
}

@Suite("Assistant enabled catalog sources")
struct AssistantCatalogSourceTests {
    @Test("Canonical search, entity resolution, summary and recent history use the enabled sources")
    func searchAndSummary() async throws {
        let store = try makeV2Store()
        let primary = makeV2Track(serverID: "primary", remoteID: "shared", title: "PrimaryUnique")
        let secondary = makeV2Track(serverID: "secondary", remoteID: "shared", title: "SecondaryUnique")
        let local = makeV2Track(serverID: LocalCatalogOverlay.localServerID, remoteID: "shared", title: "LocalUnique")
        let disabled = makeV2Track(serverID: "disabled", remoteID: "shared", title: "DisabledUnique")
        for track in [primary, secondary, local, disabled] {
            try await seedV2(store, [track])
        }
        try await store.recordPlay(secondary.globalID, completed: true)
        try await store.recordPlay(disabled.globalID, completed: true)
        let bridge = MockAgentBridge(activeServerID: "primary")
        bridge.enabledServerIDs = ["primary", "secondary"]
        for name in ["library_search", "library_resolve_entity"] {
            for track in [primary, secondary, local] {
                let result = await AgentToolkit.executeV2(
                    ToolCall(name: name, arguments: ["query": .string(track.title), "kind": .string("song")]),
                    bridge: bridge, catalog: store, serverID: "primary", systemService: nil
                )
                if case let .trackCards(cards) = result.payload {
                    #expect(cards.map(\.globalID) == [track.globalID])
                } else {
                    Issue.record("Expected \(name) to find \(track.globalID)")
                }
            }
        }

        let summary = await AgentToolkit.executeV2(
            ToolCall(name: "library_get_summary"), bridge: bridge, catalog: store, serverID: "primary", systemService: nil
        )
        #expect(summary.summary.contains("3 首歌曲"))
        let history = await AgentToolkit.executeV2(
            ToolCall(name: "library_get_recently_played", arguments: ["limit": .number(1)]),
            bridge: bridge, catalog: store, serverID: "primary", systemService: nil
        )
        if case let .trackCards(cards) = history.payload {
            #expect(cards.map(\.globalID) == [secondary.globalID])
        } else {
            Issue.record("Disabled history must not fill the result limit")
        }

        bridge.enabledServerIDs = []
        let localOnly = await AgentToolkit.executeV2(
            ToolCall(name: "library_search", arguments: [
                "query": .string("PrimaryUnique SecondaryUnique DisabledUnique LocalUnique"), "kind": .string("song"),
            ]),
            bridge: bridge, catalog: store, serverID: nil, systemService: nil
        )
        if case let .trackCards(cards) = localOnly.payload {
            #expect(cards.map(\.globalID) == [local.globalID])
        } else {
            Issue.record("Expected to find local files after disconnecting every server")
        }
    }

    @Test("Semantic grounding and indexed recommendations include non-default sources and exclude disabled sources")
    func recommendations() async throws {
        let store = try makeV2Store()
        let secondary = makeV2Track(serverID: "secondary", remoteID: "shared", title: "SecondaryUnique")
        let local = makeV2Track(serverID: LocalCatalogOverlay.localServerID, remoteID: "shared", title: "LocalUnique")
        let disabled = makeV2Track(serverID: "disabled", remoteID: "shared", title: "DisabledUnique")
        for track in [secondary, local, disabled] {
            try await seedV2(store, [track])
            _ = try await store.writeRecommendationIndex([
                .init(id: track.globalID.description, moods: ["mood.calm"], confidence: 0.9),
            ], serverID: track.serverID)
        }
        let bridge = MockAgentBridge(activeServerID: "primary")
        bridge.enabledServerIDs = ["primary", "secondary"]
        let semantic = ToolCall(name: "recommendation_ground_candidates", arguments: [
            "candidates": .array([secondary, disabled].map { .object(["title": .string($0.title), "artist": .string($0.artistName)]) }),
            "preferTags": .array([.string("mood.calm")]), "targetCount": .number(2),
        ])
        let tagged = ToolCall(name: "recommend_by_tags", arguments: ["preferTags": .array([.string("mood.calm")])])
        for call in [semantic, tagged] {
            let result = await AgentToolkit.executeV2(call, bridge: bridge, catalog: store, serverID: "primary", systemService: nil)
            if case let .trackCards(cards) = result.payload {
                #expect(Set(cards.map(\.globalID)) == [secondary.globalID, local.globalID])
            } else {
                Issue.record("Expected eligible track cards from \(call.name)")
            }
        }
        let result = await AgentToolkit.executeV2(semantic, bridge: bridge, catalog: store, serverID: "primary", systemService: nil)
        #expect(result.facts["recommendation.collision.matched"] == "1")
        #expect(result.facts["recommendation.collision.tag_supplemented"] == "1")
    }

    @Test("Favorite predicates keep song cards local when favorite disclosure is disabled")
    func favoritePredicates() async throws {
        let store = try makeV2Store()
        let favorite = makeV2Track(serverID: "primary", remoteID: "favorite", title: "MusicSample Favorite")
        let other = makeV2Track(serverID: "primary", remoteID: "other", title: "MusicSample Other")
        try await seedV2(store, [favorite, other])
        try await store.setFavorite(favorite.globalID, value: true)
        let bridge = MockAgentBridge(activeServerID: "primary")
        let calls = [
            ToolCall(name: "library_search", arguments: ["query": .string("MusicSample"), "onlyFavorites": .string("yes")]),
            ToolCall(name: "library_select_tracks", arguments: ["favoritesOnly": .bool(true)]),
        ]
        for call in calls {
            let result = await AgentToolkit.executeV2(call, bridge: bridge, catalog: store, serverID: "primary", systemService: nil)
            if case let .trackCards(cards) = result.payload {
                #expect(cards.map(\.globalID) == [favorite.globalID])
            } else {
                Issue.record("Local matching must still be available")
            }
            let descriptor = try #require(AgentToolRegistry.descriptor(for: call.name))
            let permissions = AIPrivacyPermissions()
            #expect(ToolPrivacyPolicy.missingDisclosureCategories(
                for: descriptor, payload: result.payload, call: result.call, permissions: permissions
            ) == [.favoritesAndRatings])
        }
    }
}
