// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AgentKit
import AIKit
import Domain
import Foundation
import LocalCatalog
import SecurityKit
import Testing

// MARK: - Test doubles

/// Records every AgentBridge call so tests can assert on side effects without a real player/server.
class MockAgentBridge: AgentBridge, @unchecked Sendable {
    let activeServerIDValue: ServerID?
    var enabledServerIDs: Set<ServerID>?
    private(set) var playedTracks: [GlobalID] = []
    private(set) var serverPlayedTracks: [GlobalID] = []
    private(set) var likedTracks: [GlobalID] = []
    private(set) var removedServers: [ServerID] = []
    private(set) var deletedPlaylists: [GlobalID] = []
    private(set) var addedToPlaylist: [(GlobalID, [GlobalID])] = []
    private(set) var createdPlaylistNames: [String] = []
    private(set) var replacedQueues: [[GlobalID]] = []
    private(set) var randomLimits: [Int] = []
    private(set) var clearedQueueCount = 0

    /// 播放类工具的统一返回（默认 true；置 false 可模拟「目标不在目录」）。
    var playResult: Bool = true
    var mutationResult: AgentMutationResult = .confirmed("ok")
    var playlistAddResult: AgentMutationResult = .confirmed("ok")
    var serverMutationResult: AgentMutationResult = .confirmed("ok")
    /// 服务器在线流播回退的返回（默认 true）。
    var serverPlayResult: Bool = true
    var testConnectionResult: Bool = true

    private func mutation(_ defaultSummary: String) -> AgentMutationResult {
        mutationResult.state == .confirmed ? .confirmed(defaultSummary) : mutationResult
    }

    init(activeServerID: ServerID? = nil) { self.activeServerIDValue = activeServerID }

    var activeServerID: ServerID? { activeServerIDValue }
    /// 可配置的歌词状态（默认 unknown）。
    var lyricsStateValue: AgentLyricsState = .unknown
    func lyricsState(for globalID: GlobalID) async -> AgentLyricsState { lyricsStateValue }

    func currentTrack() -> Track? { nil }
    func currentQueue() -> [Track] { [] }

    func playTrack(globalID: GlobalID) async -> Bool { playedTracks.append(globalID); return playResult }
    func playServerTrack(globalID: GlobalID) async -> Bool { serverPlayedTracks.append(globalID); return serverPlayResult }
    func playAlbum(globalID: GlobalID) async -> Bool { playResult }
    func playPlaylist(globalID: GlobalID) async -> Bool { playResult }
    func playRandom(limit: Int) -> AgentMutationResult {
        randomLimits.append(limit)
        return mutation("已开始随机播放")
    }
    func pause() -> AgentMutationResult { mutation("已暂停") }
    func resume() -> AgentMutationResult { mutation("已继续") }
    func seek(seconds: TimeInterval) -> AgentMutationResult { mutation("已定位到 \(Int(seconds)) 秒") }
    func next() -> AgentMutationResult { mutation("下一首") }
    func previous() -> AgentMutationResult { mutation("上一首") }
    func setShuffle(_ enabled: Bool) -> AgentMutationResult { mutation("已设置随机播放") }
    func setRepeatMode(_ mode: RepeatMode) -> AgentMutationResult { mutation("已设置循环模式") }
    func setPlaybackRate(_ rate: Float) -> AgentMutationResult { mutation("播放速度已设为 \(rate)x") }
    func setSleepTimer(mode: String, minutes: TimeInterval) -> AgentMutationResult { mutation("已设置睡眠定时") }
    func cancelSleepTimer() -> AgentMutationResult { mutation("已取消睡眠定时") }
    func getSleepTimer() async -> (mode: String, remaining: TimeInterval) { ("off", 0) }
    func addToQueue(globalID: GlobalID) async -> AgentMutationResult { mutation("已加入队列") }
    func playNext(globalID: GlobalID) async -> AgentMutationResult { mutation("已设为下一首") }
    func playNext(globalIDs: [GlobalID]) async -> AgentMutationResult { mutation("已按顺序设为下一首") }
    func replaceQueue(globalIDs: [GlobalID]) async -> AgentMutationResult { replacedQueues.append(globalIDs); return mutation("已替换队列") }
    func removeFromQueue(at index: Int) async -> AgentMutationResult { mutation("已移除队列歌曲") }
    func reorderQueue(from: Int, to: Int) async -> AgentMutationResult { mutation("已调整队列顺序") }
    func clearQueue() async -> AgentMutationResult { clearedQueueCount += 1; return mutation("已清空队列") }
    func shuffleRemaining() async -> AgentMutationResult { mutation("已随机剩余队列") }
    func saveQueueAsPlaylist(name: String) async -> AgentMutationResult {
        createdPlaylistNames.append(name)
        return mutation("已保存为歌单：\(name)")
    }

    func createPlaylist(name: String) -> GlobalID? {
        createdPlaylistNames.append(name)
        return GlobalID(serverID: "local", remoteID: UUID().uuidString)
    }
    func renamePlaylist(globalID: GlobalID, name: String) async -> AgentMutationResult { mutation("已重命名歌单") }
    func addTracksToPlaylist(playlistGID: GlobalID, trackGIDs: [GlobalID]) async -> AgentMutationResult {
        addedToPlaylist.append((playlistGID, trackGIDs))
        return playlistAddResult
    }
    func removeTracksFromPlaylist(playlistGID: GlobalID, atIndices: [Int]) async -> AgentMutationResult { mutation("已移除歌单歌曲") }
    func reorderPlaylist(playlistGID: GlobalID, from: Int, to: Int) async -> AgentMutationResult { mutation("已调整歌单顺序") }
    func duplicatePlaylist(playlistGID: GlobalID) async -> AgentMutationResult { mutation("已复制歌单") }
    func mergePlaylists(sourceGIDs: [GlobalID], into name: String) async -> AgentMutationResult { mutation("已合并歌单") }
    func deletePlaylist(globalID: GlobalID) async -> AgentMutationResult { deletedPlaylists.append(globalID); return mutation("已删除歌单") }

    func likeTrack(globalID: GlobalID) -> AgentMutationResult { likedTracks.append(globalID); return mutation("已收藏") }
    func unlikeTrack(globalID: GlobalID) -> AgentMutationResult { mutation("已取消收藏") }
    func favoriteAlbum(globalID: GlobalID) -> AgentMutationResult { mutation("已收藏专辑") }
    func unfavoriteAlbum(globalID: GlobalID) -> AgentMutationResult { mutation("已取消收藏专辑") }
    func favoriteArtist(globalID: GlobalID) -> AgentMutationResult { mutation("已收藏艺术家") }
    func unfavoriteArtist(globalID: GlobalID) -> AgentMutationResult { mutation("已取消收藏艺术家") }
    func setRating(globalID: GlobalID, rating: Int) -> AgentMutationResult { mutation("已评分") }
    func clearRating(globalID: GlobalID) -> AgentMutationResult { mutation("已清除评分") }

    var serverSearchResultsValue: [Track] = []
    func listServers() -> [ServerAccount] { [] }
    func getActiveServer() -> ServerAccount? { nil }
    func serverSearch(query: String, limit: Int) -> [Track] { serverSearchResultsValue }
    func testServerConnection(serverID: ServerID) async -> Bool { testConnectionResult }
    func addServer(displayName: String, baseURL: String, username: String, token: String) async -> AgentMutationResult { serverMutationResult }
    func updateServer(serverID: ServerID, displayName: String?, baseURL: String?, username: String?, token: String?) async -> AgentMutationResult { serverMutationResult }
    func switchServer(serverID: ServerID) -> AgentMutationResult { serverMutationResult }
    func refreshLibrary() -> AgentMutationResult { mutation("已触发刷新") }
    func getSyncStatus() async -> [CatalogSyncStatus] { [] }
    func removeServer(serverID: ServerID) -> AgentMutationResult { removedServers.append(serverID); return mutation("已删除服务器") }
}

/// Returns queued ACTION responses once, then a closing message, so the LLM loop terminates.
private final class ScriptedAIProvider: AIProvider, @unchecked Sendable {
    private var remaining: [String]
    private let closing: String
    /// 记录每次收到的完整请求，供测试断言消息角色与内容。
    private(set) var requests: [AICompletionRequest] = []

    init(actionBatches: [String], closing: String = "已处理完成。") {
        self.remaining = actionBatches
        self.closing = closing
    }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "scripted", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async -> AICompletionResponse {
        requests.append(request)
        let content = remaining.isEmpty ? closing : remaining.removeFirst()
        return AICompletionResponse(model: request.model, content: content)
    }

    /// 流式路径与 `complete` 语义一致：取下一个内容块，分几段 delta 推送，
    /// 让 AgentRunner 走真实的流式收尾逻辑（文本 ACTION 协议）。
    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                requests.append(request)
                let content = remaining.isEmpty ? closing : remaining.removeFirst()
                continuation.yield(.started(model: request.model))
                let chunks = Self.splitForStreaming(content)
                for chunk in chunks {
                    continuation.yield(.answerDelta(chunk))
                }
                continuation.yield(.completed)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 把一段文本拆成几段增量，模拟真实 SSE 的逐块输出。
    fileprivate static func splitForStreaming(_ content: String) -> [String] {
        guard content.count > 2 else { return [content] }
        let mid = content.index(content.startIndex, offsetBy: content.count / 2)
        return [String(content[..<mid]), String(content[mid...])]
    }
}

private struct ThrowingAIProvider: AIProvider {
    enum Failure: Error { case unavailable }
    func testConnection() async throws -> AIConnectionResult { throw Failure.unavailable }
    func complete(_ request: AICompletionRequest) async throws -> AICompletionResponse { throw Failure.unavailable }
    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in continuation.finish(throwing: Failure.unavailable) }
    }
}

private actor EmittedCollector {
    private(set) var messages: [AgentChatMessage] = []
    func record(_ message: AgentChatMessage) { messages.append(message) }
    func all() -> [AgentChatMessage] { messages }
    func containsText(_ substring: String) -> Bool {
        messages.contains { message in
            message.messages.contains { item in
                if case let .text(text) = item { return text.contains(substring) }
                return false
            }
        }
    }
    func containsError(_ substring: String) -> Bool {
        messages.contains { message in
            message.messages.contains { item in
                if case let .error(text) = item { return text.contains(substring) }
                return false
            }
        }
    }
    func containsAnyError() -> Bool {
        messages.contains { message in
            message.messages.contains { item in
                if case .error = item { return true }
                return false
            }
        }
    }
}

private actor ActionRecorder {
    private(set) var records: [AgentActionRecord] = []
    func add(_ record: AgentActionRecord) { records.append(record) }
    func all() -> [AgentActionRecord] { records }
    func containsTool(_ name: String) -> Bool { records.contains { $0.toolName == name } }
}

private actor ConfirmationProbe {
    let policy: Bool
    private(set) var calls: Int = 0
    private(set) var lastTool: String?
    init(policy: Bool) { self.policy = policy }
    func decide(_ pending: PendingConfirmation) -> Bool {
        calls += 1
        lastTool = pending.toolName
        return policy
    }
}

// MARK: - Helpers

private func makeStore() throws -> LocalCatalogStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return try LocalCatalogStore(url: dir.appendingPathComponent("catalog.sqlite"))
}

private func makeTrack(serverID: ServerID, remoteID: String, title: String) -> Track {
    Track(
        id: TrackID(rawValue: remoteID),
        serverID: serverID,
        albumID: AlbumID(rawValue: "\(remoteID)-album"),
        artistID: ArtistID(rawValue: "\(remoteID)-artist"),
        title: title,
        artistName: "Artist \(serverID.rawValue)",
        albumTitle: "Album \(serverID.rawValue)",
        duration: 200
    )
}

private func seed(_ store: LocalCatalogStore, _ tracks: [Track]) async throws {
    guard let serverID = tracks.first?.serverID else { return }
    let session = try await store.beginSync(serverID: serverID, mode: .full)
    try await store.stageTracks(tracks, session: session)
    try await store.completeSync(session, completedAt: .now)
}

// MARK: - 协议级多轮工具调用网络桩

/// 以真实 URLSession / OpenAICompatibleProvider 跑 Agent 循环，同时记录每一轮
/// 请求体。与逐个 UI 用例相比，它能在一次会话内验证多轮工具回灌的协议形状。
private final class AgentProtocolMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct Stub: Sendable {
        let data: Data
        let headers: [String: String]

        init(data: Data, headers: [String: String] = ["Content-Type": "text/event-stream"]) {
            self.data = data
            self.headers = headers
        }
    }

    private static let state = State()

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var stubs: [Stub] = []
        private var capturedRequests: [URLRequest] = []

        func reset(stubs: [Stub]) {
            lock.lock()
            self.stubs = stubs
            capturedRequests = []
            lock.unlock()
        }

        func next(for request: URLRequest) -> Stub? {
            lock.lock()
            defer { lock.unlock() }
            capturedRequests.append(materialized(request))
            guard !stubs.isEmpty else { return nil }
            return stubs.removeFirst()
        }

        func requests() -> [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return capturedRequests
        }

        private func materialized(_ request: URLRequest) -> URLRequest {
            guard request.httpBody == nil, let stream = request.httpBodyStream else { return request }
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 1_024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(buffer, count: count)
            }
            var copy = request
            copy.httpBodyStream = nil
            copy.httpBody = body
            return copy
        }
    }

    static func reset(stubs: [Stub]) { state.reset(stubs: stubs) }
    static var requests: [URLRequest] { state.requests() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let stub = Self.state.next(for: request), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: stub.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("OpenAI protocols: one-session multi-round Agent tool loop", .serialized)
struct OpenAIProtocolAgentLoopTests {
    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AgentProtocolMockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeProvider(apiPath: String) -> OpenAICompatibleProvider {
        OpenAICompatibleProvider(
            configuration: AIProviderConfiguration(
                name: "protocol-loop",
                baseURL: URL(string: "https://example.invalid")!,
                apiPath: apiPath,
                model: "protocol-loop-model",
                supportsToolCalling: true
            ),
            credentialVault: InMemoryCredentialVault(),
            session: makeSession()
        )
    }

    private func requestObject(_ request: URLRequest) throws -> [String: Any] {
        let body = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private func runThreeRoundToolChain(
        apiPath: String,
        stubs: [AgentProtocolMockURLProtocol.Stub]
    ) async throws -> (requests: [[String: Any]], collector: EmittedCollector) {
        AgentProtocolMockURLProtocol.reset(stubs: stubs)
        let store = try makeStore()
        let collector = EmittedCollector()
        await AgentRunner.run(
            userText: "查询资料库后检查当前播放状态",
            provider: makeProvider(apiPath: apiPath),
            model: "protocol-loop-model",
            bridge: MockAgentBridge(),
            catalog: store,
            context: .init(serverID: "test-server"),
            confirm: { _ in true },
            emit: { await collector.record($0) }
        )
        return (try AgentProtocolMockURLProtocol.requests.map(requestObject), collector)
    }

    /// Chat Completions：同一 Agent 会话内连续 two tools → final；最后一轮的
    /// SSE JSON 被拆成两段 data 行，覆盖标准 SSE 多行事件的回归。
    @Test func chatCompletionsReplaysTwoToolResultsInOneSession() async throws {
        let first = """
        data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"chat-call-1\",\"type\":\"function\",\"function\":{\"name\":\"library_get_summary\",\"arguments\":\"{}\"}}]}}]}

        data: [DONE]
        """
        let second = """
        data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"chat-call-2\",\"type\":\"function\",\"function\":{\"name\":\"playback_get_state\",\"arguments\":\"{}\"}}]}}]}

        data: [DONE]
        """
        let final = """
        event: message
        data: {\"choices\":[{\"delta\":{\"content\":\"协议链路已完成\"},\"finish_reason\":\"stop\",\"extra\":
        data: true}]}
        """
        let outcome = try await runThreeRoundToolChain(
            apiPath: "/v1/chat/completions",
            stubs: [.init(data: Data(first.utf8)), .init(data: Data(second.utf8)), .init(data: Data(final.utf8))]
        )

        #expect(outcome.requests.count == 3)
        #expect(await outcome.collector.containsText("协议链路已完成"))
        let secondMessages = try #require(outcome.requests[1]["messages"] as? [[String: Any]])
        #expect(secondMessages.contains { ($0["tool_call_id"] as? String) == "chat-call-1" })
        let thirdMessages = try #require(outcome.requests[2]["messages"] as? [[String: Any]])
        #expect(thirdMessages.contains { ($0["tool_call_id"] as? String) == "chat-call-1" })
        #expect(thirdMessages.contains { ($0["tool_call_id"] as? String) == "chat-call-2" })
    }

    /// 原生 Responses：同一 Agent 会话内连续 two function_call → final，并确认
    /// function_call_output 使用 Responses 所需的 call_id。
    @Test func responsesAPIReplaysTwoFunctionOutputsInOneSession() async throws {
        let first = """
        event: response.output_item.done
        data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"resp-call-1\",\"name\":\"library_get_summary\",\"arguments\":\"{}\"}}

        data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\"}}
        """
        let second = """
        event: response.output_item.done
        data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"resp-call-2\",\"name\":\"playback_get_state\",\"arguments\":\"{}\"}}

        data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r2\"}}
        """
        let final = """
        event: response.output_text.delta
        data: {\"type\":\"response.output_text.delta\",\"delta\":\"Responses 协议链路已完成\",\"extra\":
        data: true}

        data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r3\"}}
        """
        let outcome = try await runThreeRoundToolChain(
            apiPath: "/v1/responses",
            stubs: [.init(data: Data(first.utf8)), .init(data: Data(second.utf8)), .init(data: Data(final.utf8))]
        )

        #expect(outcome.requests.count == 3)
        #expect(await outcome.collector.containsText("Responses 协议链路已完成"))
        let secondInput = try #require(outcome.requests[1]["input"] as? [[String: Any]])
        #expect(secondInput.contains { ($0["type"] as? String) == "function_call" && ($0["call_id"] as? String) == "resp-call-1" })
        #expect(secondInput.contains { ($0["type"] as? String) == "function_call_output" && ($0["call_id"] as? String) == "resp-call-1" })
        let thirdInput = try #require(outcome.requests[2]["input"] as? [[String: Any]])
        #expect(thirdInput.contains { ($0["type"] as? String) == "function_call_output" && ($0["call_id"] as? String) == "resp-call-1" })
        #expect(thirdInput.contains { ($0["type"] as? String) == "function_call_output" && ($0["call_id"] as? String) == "resp-call-2" })
    }
}

// MARK: - Tool validation

@Test("Tool validation: missing required parameter fails")
func toolValidationMissingParameter() async throws {
    let store = try makeStore()
    let bridge = MockAgentBridge()
    let result = await AgentToolkit.execute(
        ToolCall(name: "searchTracks", arguments: [:]),
        bridge: bridge,
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success == false)
    #expect(result.summary.contains("缺少参数"))
}

@Test("Tool validation: invalid numeric parameter fails")
func toolValidationInvalidParameter() async throws {
    let store = try makeStore()
    let bridge = MockAgentBridge()
    let result = await AgentToolkit.execute(
        ToolCall(name: "seek", arguments: ["seconds": "abc"]),
        bridge: bridge,
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success == false)
    #expect(result.summary.contains("非法"))
}

// MARK: - Track ID authenticity

@Test("Track ID authenticity: malformed ID is rejected")
func trackIDAuthenticityRejectsMalformed() async throws {
    let store = try makeStore()
    try await seed(store, [makeTrack(serverID: "test-server", remoteID: "real-1", title: "Real One")])
    let bridge = MockAgentBridge()
    let result = await AgentToolkit.execute(
        ToolCall(name: "playTrack", arguments: ["trackID": "not-a-valid-gid"]),
        bridge: bridge,
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success == false)
    #expect(result.summary.contains("不真实或不存在"))
}

@Test("Track ID authenticity: 本地目录没有但服务器有 → 在线流播回退（不再要求先同步）")
func trackIDAuthenticityFallsBackToServerStreaming() async throws {
    let store = try makeStore()
    try await seed(store, [makeTrack(serverID: "test-server", remoteID: "real-1", title: "Real One")])
    let bridge = MockAgentBridge()
    let gid = GlobalID(serverID: "test-server", remoteID: "does-not-exist-locally")
    let result = await AgentToolkit.execute(
        ToolCall(name: "playTrack", arguments: ["trackID": gid.description]),
        bridge: bridge,
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success)
    #expect(result.summary.contains("服务器在线流播"))
    #expect(bridge.serverPlayedTracks == [gid])
}

@Test("Track ID authenticity: real ID plays")
func trackIDAuthenticityAcceptsReal() async throws {
    let store = try makeStore()
    try await seed(store, [makeTrack(serverID: "test-server", remoteID: "real-1", title: "Real One")])
    let bridge = MockAgentBridge()
    let gid = GlobalID(serverID: "test-server", remoteID: "real-1")
    let result = await AgentToolkit.execute(
        ToolCall(name: "playTrack", arguments: ["trackID": gid.description]),
        bridge: bridge,
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success)
    #expect(await bridge.playedTracks.contains(gid))
}

// MARK: - Read-only playlist

@Test("Read-only playlist: mutation is rejected")
func readOnlyPlaylistRejectsMutation() async throws {
    let store = try makeStore()
    let track = makeTrack(serverID: "test-server", remoteID: "real-1", title: "Real One")
    try await seed(store, [track])
    let playlist = Playlist(id: "pl-ro", serverID: "test-server", name: "只读歌单", trackIDs: [])
    try await store.upsertPlaylist(playlist, serverID: "test-server", isReadOnly: true)
    let bridge = MockAgentBridge()
    let plGID = GlobalID(serverID: "test-server", remoteID: "pl-ro")
    let trackGID = GlobalID(serverID: "test-server", remoteID: "real-1")
    let result = await AgentToolkit.execute(
        ToolCall(name: "addTracksToPlaylist", arguments: ["playlistID": plGID.description, "trackIDs": trackGID.description]),
        bridge: bridge,
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success == false)
    #expect(result.summary.contains("只读歌单"))
    #expect(await bridge.addedToPlaylist.isEmpty)
}

@Test("Read-only playlist: normal playlist accepts tracks")
func normalPlaylistAcceptsTracks() async throws {
    let store = try makeStore()
    let track = makeTrack(serverID: "test-server", remoteID: "real-1", title: "Real One")
    try await seed(store, [track])
    let playlist = Playlist(id: "pl-rw", serverID: "test-server", name: "可写歌单", trackIDs: [])
    try await store.upsertPlaylist(playlist, serverID: "test-server", isReadOnly: false)
    let bridge = MockAgentBridge()
    let plGID = GlobalID(serverID: "test-server", remoteID: "pl-rw")
    let trackGID = GlobalID(serverID: "test-server", remoteID: "real-1")
    let result = await AgentToolkit.execute(
        ToolCall(name: "addTracksToPlaylist", arguments: ["playlistID": plGID.description, "trackIDs": trackGID.description]),
        bridge: bridge,
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success)
    #expect(await bridge.addedToPlaylist.contains { $0.0 == plGID })
}

// MARK: - Agent playlist queries

/// 用户问「有多少个歌单」时走 listPlaylists 工具，直接读 SQLite。
/// 只要服务器同步时把歌单写入 SQLite，工具就返回真实数量（此前恒为 0）。
@Test("Agent listPlaylists returns real count after server sync persisted playlists")
func agentListPlaylistsReturnsRealCount() async throws {
    let store = try makeStore()
    let serverID: ServerID = "test-server"
    try await seed(store, [makeTrack(serverID: serverID, remoteID: "t1", title: "Song 1")])
    // 模拟服务器同步把 3 个歌单写入 SQLite（含顺序）。
    try await store.upsertPlaylist(Playlist(id: "pl-a", serverID: serverID, name: "我的收藏", trackIDs: [TrackID(rawValue: "t1")]), serverID: serverID)
    try await store.upsertPlaylist(Playlist(id: "pl-b", serverID: serverID, name: "通勤", trackIDs: []), serverID: serverID)
    try await store.upsertPlaylist(Playlist(id: "pl-c", serverID: serverID, name: "深夜", trackIDs: []), serverID: serverID)

    let bridge = MockAgentBridge()
    let result = await AgentToolkit.execute(
        ToolCall(name: "listPlaylists", arguments: [:]),
        bridge: bridge,
        catalog: store,
        serverID: serverID
    )
    #expect(result.success)
    #expect(result.summary.contains("3"))
}

@Test("Agent library_get_playlist returns bounded pages and continuation facts")
func agentGetPlaylistPaginatesLargePlaylist() async throws {
    let store = try makeStore()
    let serverID: ServerID = "test-server"
    let tracks = (0..<250).map { index in
        makeTrack(serverID: serverID, remoteID: "page-\(index)", title: "Page Song \(index)")
    }
    try await seed(store, tracks)
    try await store.upsertPlaylist(
        Playlist(
            id: "pl-page",
            serverID: serverID,
            name: "分页歌单",
            trackIDs: tracks.map(\.id)
        ),
        serverID: serverID
    )

    let bridge = MockAgentBridge()
    let firstPage = await AgentToolkit.execute(
        ToolCall(
            name: "library_get_playlist",
            arguments: [
                "playlistID": "test-server:pl-page",
                "offset": "0",
                "limit": "200",
            ]
        ),
        bridge: bridge,
        catalog: store,
        serverID: serverID
    )

    #expect(firstPage.success)
    #expect(firstPage.facts["playlist.totalCount"] == "250")
    #expect(firstPage.facts["playlist.offset"] == "0")
    #expect(firstPage.facts["playlist.returnedCount"] == "200")
    #expect(firstPage.facts["playlist.nextOffset"] == "200")
    #expect(firstPage.facts["playlist.hasMore"] == "true")
    if case let .playlistProposal(_, cards)? = firstPage.payload {
        #expect(cards.count == 200)
        #expect(cards.first?.globalID.description == "test-server:page-0")
        #expect(cards.last?.globalID.description == "test-server:page-199")
    } else {
        Issue.record("library_get_playlist 应返回分页 playlistProposal payload")
    }

    let secondPage = await AgentToolkit.execute(
        ToolCall(
            name: "library_get_playlist",
            arguments: [
                "playlistID": "test-server:pl-page",
                "offset": "200",
                "limit": "200",
            ]
        ),
        bridge: bridge,
        catalog: store,
        serverID: serverID
    )

    #expect(secondPage.success)
    #expect(secondPage.facts["playlist.offset"] == "200")
    #expect(secondPage.facts["playlist.returnedCount"] == "50")
    #expect(secondPage.facts["playlist.nextOffset"] == "250")
    #expect(secondPage.facts["playlist.hasMore"] == "false")
}

// MARK: - LLM 消息角色（HTTP 400 回归）

/// 工具执行结果必须用合法角色（user）回传，不能使用 role: .tool——
/// 本 Agent 不是原生 function calling，无 tool_calls 的 tool 消息会被 OpenAI 兼容 API 拒绝（HTTP 400）。
@Test("Tool results are sent back as user role, never tool role")
func toolResultsUseUserRole() async throws {
    let store = try makeStore()
    let track = makeTrack(serverID: "test-server", remoteID: "zz-1", title: "ZZSong")
    try await seed(store, [track])
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()

    let provider = ScriptedAIProvider(
        actionBatches: [
            #"ACTION: {"tool":"getFavorites","args":{}}"#,
            "完成。",
        ]
    )

    await AgentRunner.run(
        userText: "我的收藏",
        provider: provider,
        model: "scripted-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )

    #expect(provider.requests.count >= 2)
    // 第二轮请求必须包含「（工具执行结果）」的 user 消息，且不存在 role == .tool 的消息。
    let second = provider.requests[1]
    #expect(second.messages.contains { $0.role == .user && $0.content.contains("（工具执行结果）") })
    #expect(second.messages.contains { $0.role == .tool } == false)
}

// MARK: - 服务器在线搜索

@Test("server_search returns server tracks as cards (HTTP path)")
func serverSearchReturnsServerTracks() async throws {
    let store = try makeStore()
    let bridge = MockAgentBridge()
    // 服务器返回一首本地目录里没有的歌。
    bridge.serverSearchResultsValue = [
        Track(
            id: TrackID(rawValue: "remote-1"),
            serverID: "test-server",
            albumID: "remote-album",
            artistID: "remote-artist",
            title: "以父之名",
            artistName: "周杰伦",
            albumTitle: "叶惠美",
            duration: 348
        )
    ]
    let result = await AgentToolkit.execute(
        ToolCall(name: "server_search", arguments: ["query": "以父之名"]),
        bridge: bridge,
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success)
    #expect(result.summary.contains("1"))
    // 结果必须带真实卡片（供 UI 展示 + 模型拿到歌曲清单）。
    if case let .trackCards(cards) = result.payload {
        #expect(cards.count == 1)
        #expect(cards.first?.title == "以父之名")
        #expect(cards.first?.globalID == GlobalID(serverID: "test-server", remoteID: "remote-1"))
    } else {
        Issue.record("server_search 应返回歌曲卡片")
    }
}


@Test("Provider failure does not silently switch an explicit music request to offline execution")
func providerFailureDoesNotSwitchProtocol() async throws {
    let store = try makeStore()
    let track = makeTrack(serverID: "test-server", remoteID: "zz-1", title: "ZZPlayUnique")
    try await seed(store, [track])
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let gid = GlobalID(serverID: "test-server", remoteID: "zz-1")
    await AgentRunner.run(
        userText: "播放 ZZPlayUnique",
        provider: ThrowingAIProvider(),
        model: "scripted-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )
    #expect(!(await bridge.playedTracks.contains(gid)))
    // Provider 失败不切离线协议；AI Assistant 直接报告不可用。
    #expect(await collector.containsAnyError())
}

// MARK: - Agent 主循环（多轮 Tool Calling）

@Test("Large tool batches are not truncated by a fixed cumulative step cap")
func largeToolBatchHasNoFixedStepCap() async throws {
    let store = try makeStore()
    let tracks = (1...320).map { makeTrack(serverID: "test-server", remoteID: "t-\($0)", title: "Song \($0)") }
    try await seed(store, tracks)
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    // 一批返回 305 个 ACTION：Agent 只按单轮/单工具超时停止，不再按累计数量截断。
    let actions = (1...305).map { "ACTION: {\"tool\":\"playTrack\",\"args\":{\"trackID\":\"test-server:t-\($0)\"}}" }
        .joined(separator: "\n")
    let provider = ScriptedAIProvider(actionBatches: [actions])
    await AgentRunner.run(
        userText: "批量播放",
        provider: provider,
        model: "scripted-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )
    #expect(await bridge.playedTracks.count == 305)
    #expect(await collector.containsText("任务执行步骤异常过多，已暂停") == false)
}

@Test("Loop continues through 12+ tool steps and reaches final answer")
func loopContinuesPastTenToolSteps() async throws {
    let store = try makeStore()
    let tracks = (1...20).map { makeTrack(serverID: "test-server", remoteID: "s-\($0)", title: "Song \($0)") }
    try await seed(store, tracks)
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    // 12 个独立批次，每个批次 1 个工具调用：验证不会在第 3/5/8 步固定停止。
    let batches = (1...12).map { "ACTION: {\"tool\":\"playTrack\",\"args\":{\"trackID\":\"test-server:s-\($0)\"}}" }
    let provider = ScriptedAIProvider(actionBatches: batches, closing: "已按顺序播放完毕。")
    await AgentRunner.run(
        userText: "连续播放",
        provider: provider,
        model: "scripted-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )
    #expect(await bridge.playedTracks.count == 12)
    #expect(await collector.containsText("已按顺序播放完毕"))
    #expect(await collector.containsText("任务执行步骤异常过多，已暂停") == false)
}

/// 原生 function calling 的脚本化 Provider：前 N 轮返回 tool_calls，之后返回最终文本。
private final class NativeToolAIProvider: AIProvider, @unchecked Sendable {
    private var remaining: [AIToolCall]
    private let closing: String
    private(set) var requests: [AICompletionRequest] = []
    var supportsToolCalling: Bool { true }

    init(toolCalls: [AIToolCall], closing: String = "已处理完成。") {
        self.remaining = toolCalls
        self.closing = closing
    }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "native", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async -> AICompletionResponse {
        requests.append(request)
        guard !remaining.isEmpty else {
            return AICompletionResponse(model: request.model, content: closing, finishReason: "stop")
        }
        let calls = remaining
        remaining = []
        return AICompletionResponse(model: request.model, content: "", finishReason: "tool_calls", toolCalls: calls)
    }

    /// 流式路径与 `complete` 语义一致：有工具调用时逐个产出 `.toolCall`，
    /// 否则把 closing 文本分段 delta 推送，走真实流式收尾。
    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                requests.append(request)
                continuation.yield(.started(model: request.model))
                guard !remaining.isEmpty else {
                    for chunk in Self.splitForStreaming(closing) {
                        continuation.yield(.answerDelta(chunk))
                    }
                    continuation.yield(.completed)
                    continuation.finish()
                    return
                }
                let calls = remaining
                remaining = []
                for call in calls {
                    continuation.yield(.toolCall(call))
                }
                continuation.yield(.completed)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func splitForStreaming(_ content: String) -> [String] {
        guard content.count > 2 else { return [content] }
        let mid = content.index(content.startIndex, offsetBy: content.count / 2)
        return [String(content[..<mid]), String(content[mid...])]
    }
}

@Test("Native tool calling: tool results feed back as .tool with matching tool_call_id")
func nativeToolCallingAssociatesResults() async throws {
    let store = try makeStore()
    try await seed(store, [makeTrack(serverID: "test-server", remoteID: "n-1", title: "Native Song")])
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let gid = GlobalID(serverID: "test-server", remoteID: "n-1")
    let provider = NativeToolAIProvider(toolCalls: [
        AIToolCall(id: "call-1", name: "playTrack", arguments: "{\"trackID\":\"\(gid.description)\"}"),
    ])
    await AgentRunner.run(
        userText: "播放一首歌",
        provider: provider,
        model: "native-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )
    #expect(await bridge.playedTracks.contains(gid))
    #expect(await collector.containsText("已处理完成"))
    // 第二轮请求必须包含 role == .tool 且 tool_call_id 与 call-1 严格配对。
    let second = provider.requests[1]
    let toolMessage = second.messages.first { $0.role == .tool && $0.toolCallID == "call-1" }
    #expect(toolMessage != nil)
    #expect(toolMessage?.content.contains("成功") == true)
}

// MARK: - 流式输出

/// 只输出分段文本的流式 Provider（无工具调用）。
private final class StreamingTextAIProvider: AIProvider, @unchecked Sendable {
    private let chunks: [String]
    init(chunks: [String]) { self.chunks = chunks }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "stream", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async -> AICompletionResponse {
        AICompletionResponse(model: request.model, content: chunks.joined())
    }

    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(.started(model: request.model))
                for chunk in chunks {
                    continuation.yield(.answerDelta(chunk))
                }
                continuation.yield(.completed)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// 先流式输出文本、再产出原生工具调用的 Provider（native 模式）。
private final class StreamingToolCallAIProvider: AIProvider, @unchecked Sendable {
    private let calls: [AIToolCall]
    private let closing: String
    private(set) var requests: [AICompletionRequest] = []
    var supportsToolCalling: Bool { true }

    init(toolCalls: [AIToolCall], closing: String = "已处理完成。") {
        self.calls = toolCalls
        self.closing = closing
    }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "stream-tool", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async -> AICompletionResponse {
        AICompletionResponse(model: request.model, content: closing)
    }

    /// 第一轮：分段 delta 文本 + 逐个 `.toolCall`；后续轮次：只输出 closing 文本。
    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                requests.append(request)
                continuation.yield(.started(model: request.model))
                let first = requests.count == 1
                if first {
                    for chunk in ["好的，我", "来搜索这首歌。"] {
                        continuation.yield(.answerDelta(chunk))
                    }
                    for call in calls {
                        continuation.yield(.toolCall(call))
                    }
                } else {
                    for chunk in ScriptedAIProvider.splitForStreaming(closing) {
                        continuation.yield(.answerDelta(chunk))
                    }
                }
                continuation.yield(.completed)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// 流式过程中途失败的 Provider：先推一小段文本，再抛错误。
private final class StreamErrorAIProvider: AIProvider, @unchecked Sendable {
    let detail: String
    init(detail: String = "测试错误") { self.detail = detail }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "stream-error", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async throws -> AICompletionResponse {
        throw AIProviderError.malformedResponse(detail: detail, retryable: false)
    }

    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(.started(model: request.model))
                continuation.yield(.answerDelta("部分"))
                continuation.finish(throwing: AIProviderError.malformedResponse(detail: detail, retryable: false))
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// First streams only reasoning, then mirrors the real compatibility repair
/// path: the first non-stream completion has no answer and the repair request
/// returns a final user-facing answer.
private final class ReasoningThenAnswerRepairAIProvider: AIProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var completionRequests: [AICompletionRequest] = []
    private let emitsReasoning: Bool

    init(emitsReasoning: Bool = true) {
        self.emitsReasoning = emitsReasoning
    }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "reasoning-repair", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async -> AICompletionResponse {
        let attempt = lock.withLock { () -> Int in
            completionRequests.append(request)
            return completionRequests.count
        }
        if attempt == 1 {
            return AICompletionResponse(
                model: request.model,
                content: "",
                reasoning: emitsReasoning ? "内部分析" : nil
            )
        }
        return AICompletionResponse(model: request.model, content: "这是面向用户的最终答案。")
    }

    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.started(model: request.model))
            if emitsReasoning {
                continuation.yield(.reasoningDelta("内部分析"))
            }
            continuation.yield(.completed)
            continuation.finish()
        }
    }

    func recordedCompletionRequests() -> [AICompletionRequest] {
        lock.withLock { completionRequests }
    }
}

private final class LongReasoningAnswerAIProvider: AIProvider, @unchecked Sendable {
    let answer: String
    let reasoning: String

    init(answer: String, reasoning: String) {
        self.answer = answer
        self.reasoning = reasoning
    }

    func testConnection() async -> AIConnectionResult {
        AIConnectionResult(latency: 0, model: "long-answer", message: "ready")
    }

    func complete(_ request: AICompletionRequest) async -> AICompletionResponse {
        AICompletionResponse(model: request.model, content: answer, reasoning: reasoning)
    }

    func stream(_ request: AICompletionRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.started(model: request.model))
            continuation.yield(.reasoningDelta(reasoning))
            continuation.yield(.answerDelta(answer))
            continuation.yield(.completed)
            continuation.finish()
        }
    }
}

@Test("Streaming: deltas are emitted and finalized into the final text")
func streamingEmitsDeltasAndFinalizes() async {
    let store = try! makeStore()
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let provider = StreamingTextAIProvider(chunks: ["你", "好，", "已完成。"])

    await AgentRunner.run(
        userText: "测试流式",
        provider: provider,
        model: "stream-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )

    let all = await collector.all()
    // 每个 delta 都以 .streaming 增量发出。
    let streamed = all.flatMap(\.messages).filter { if case .streaming = $0 { return true } else { return false } }
    #expect(streamed.count == 3)
    // 收尾时产出最终文本。
    #expect(await collector.containsText("你好，已完成。"))
}

@Test("Streaming: reasoning stays separate and empty answer triggers a disabled-reasoning repair")
func reasoningOnlyStreamRepairsFinalAnswerWithoutMixingChannels() async {
    let store = try! makeStore()
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let provider = ReasoningThenAnswerRepairAIProvider()

    await AgentRunner.run(
        userText: "测试思考与正文分离",
        provider: provider,
        model: "reasoning-repair",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )

    let all = await collector.all()
    let emitted = all.flatMap(\.messages)
    #expect(emitted.contains { if case .reasoning("内部分析") = $0 { return true }; return false })
    #expect(emitted.contains { if case let .streaming(text) = $0 { return text.contains("内部分析") }; return false } == false)
    #expect(await collector.containsText("这是面向用户的最终答案。"))

    let requests = provider.recordedCompletionRequests()
    #expect(requests.count == 2)
    if let repair = requests.last {
        #expect(repair.tools == nil)
        #expect(repair.toolChoice == AIToolChoice.none)
        #expect(repair.reasoning?.mode == .disabled)
    } else {
        Issue.record("缺少最终回答修复请求")
    }
}

@Test("Streaming: long music appreciation answer survives beside reasoning")
func longAnswerRemainsCompleteWhenReasoningIsPresent() async {
    let store = try! makeStore()
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let answer = """
    ## 《路过人间》鉴赏
    ### 【已核验事实】
    本地曲目资料已核验。
    ### 【模型分析】
    """ + String(repeating: "这首歌的旋律与人声形成细腻的层次。", count: 360) + """
    ### 【我的私人数据】
    暂无可用的私人播放数据。
    ### 【大众评价】
    暂无可核验的大众评价数据。
    """
    let provider = LongReasoningAnswerAIProvider(
        answer: answer,
        reasoning: "先核对歌曲信息，再整理可展示的鉴赏内容。"
    )
    var initialState = AgentTaskState(intent: .musicAppreciation, goal: "鉴赏当前歌曲")
    initialState.facts["appreciation.metadata"] = "available"
    initialState.facts["appreciation.lyrics"] = "unavailable"
    initialState.facts["appreciation.community"] = "unavailable"

    await AgentRunner.run(
        userText: "鉴赏当前歌曲",
        provider: provider,
        model: "long-answer",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: "路过人间", queueCount: 0),
        intent: .musicAppreciation,
        initialTaskState: initialState,
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )

    let emitted = await collector.all()
        .flatMap(\.messages)
    #expect(emitted.contains { item in
        if case let .reasoning(value) = item {
            return value == "先核对歌曲信息，再整理可展示的鉴赏内容。"
        }
        return false
    })
    #expect(emitted.contains { item in
        if case let .streaming(value) = item { return value == answer }
        return false
    })
    #expect(await collector.containsText(answer))
    #expect(answer.count > 5_000)
}

@Test("Streaming: no visible model output also triggers final-answer repair")
func emptyStreamRepairsFinalAnswer() async {
    let store = try! makeStore()
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let provider = ReasoningThenAnswerRepairAIProvider(emitsReasoning: false)

    await AgentRunner.run(
        userText: "测试空回答修复",
        provider: provider,
        model: "reasoning-repair",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )

    #expect(await collector.containsText("这是面向用户的最终答案。"))
    #expect(provider.recordedCompletionRequests().count == 2)
}

@Test("Streaming: tool calls collected from stream are executed and loop continues")
func streamingToolCallsExecuteAndFinalize() async throws {
    let store = try makeStore()
    try await seed(store, [makeTrack(serverID: "test-server", remoteID: "s-1", title: "Stream Song")])
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let gid = GlobalID(serverID: "test-server", remoteID: "s-1")
    let provider = StreamingToolCallAIProvider(toolCalls: [
        AIToolCall(id: "call-s", name: "playTrack", arguments: "{\"trackID\":\"\(gid.description)\"}"),
    ])

    await AgentRunner.run(
        userText: "播放流式歌曲",
        provider: provider,
        model: "stream-tool-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )

    // 流式过程中收集到的 tool call 被真实执行。
    #expect(await bridge.playedTracks.contains(gid))
    // 第二轮请求把 tool 结果以 role == .tool + tool_call_id 回灌。
    let second = provider.requests[1]
    let toolMessage = second.messages.first { $0.role == .tool && $0.toolCallID == "call-s" }
    #expect(toolMessage != nil)
    // 最终回答仍然出现（流式 delta 已被定型为最终文本）。
    #expect(await collector.containsText("已处理完成。"))
}

@Test("Streaming: 普通聊天中途失败不会降级为本地音乐搜索")
func streamingErrorDoesNotDegradeOrdinaryChatToMusicSearch() async {
    let store = try! makeStore()
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let provider = StreamErrorAIProvider(detail: "测试错误")

    await AgentRunner.run(
        userText: "测试失败",
        provider: provider,
        model: "stream-error-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )

    let emitted = await collector.all()
    let errors = emitted.flatMap(\.messages).compactMap { item -> String? in
        if case let .error(value) = item { return value }
        return nil
    }.joined(separator: "\n")
    #expect(errors.contains("AI Provider 请求失败"))
    #expect(errors.contains("测试错误"))
    #expect(!errors.contains("ACTION"))
    #expect(await collector.containsText("本地未找到匹配的歌曲") == false)
}


@Test("Tool failure does not terminate the Agent loop")
func toolFailureDoesNotTerminate() async throws {
    let store = try makeStore()
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    // 第一个工具调用指向不存在的工具（会得到失败结果），随后模型给出最终回答。
    let provider = ScriptedAIProvider(actionBatches: [
        "ACTION: {\"tool\":\"not_a_real_tool\",\"args\":{}}",
        "没有找到相关工具，已改为直接回答。",
    ])
    await AgentRunner.run(
        userText: "测试失败恢复",
        provider: provider,
        model: "scripted-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        intent: .conversation,
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )
    // 工具失败后 Agent 继续下一轮并得到最终回答，而不是整个任务终止。
    #expect(await collector.containsText("没有找到相关工具"))
    #expect(provider.requests.count >= 2)
}

// MARK: - 上下文管理

@Test("ContextManager trims conversation and preserves system + pairing")
func contextManagerTrimsConversation() {
    var messages: [AIMessage] = [AIMessage(role: .system, content: "system")]
    for index in 0..<100 {
        messages.append(AIMessage(role: .user, content: "user-\(index)"))
        messages.append(AIMessage(role: .assistant, content: "assistant-\(index)"))
    }
    // 末尾补一条 .tool 消息：裁剪后不能以 .tool 开头（会失去配对）。
    messages.append(AIMessage(role: .tool, content: "tool-result", toolCallID: "call-x"))
    let trimmed = ContextManager.trim(messages, maxMessages: 12)
    #expect(trimmed.count == 12)
    #expect(trimmed.first?.role == .system)
    #expect(trimmed.first?.content == "system")
    // 不应以 .tool 开头。
    #expect(trimmed[1].role != .tool)
}

@Test("ContextManager truncates oversized tool results")
func contextManagerTruncatesToolResult() {
    let long = String(repeating: "a", count: 5_000)
    let truncated = ContextManager.truncateToolResult(long, limit: 100)
    #expect(truncated.count < long.count)
    #expect(truncated.contains("截断"))
}

// MARK: - 动态工具加载

@Test("ToolSelector loads playlist + recommendation tools for playlist requests")
func toolSelectorLoadsPlaylistTools() {
    let selected = ToolSelector.select(for: "从我的歌单随机推荐一首", all: AgentToolRegistry.all)
    let names = Set(selected.map(\.name))
    #expect(names.contains("library_get_playlist"))
    #expect(names.contains("recommend_by_constraints"))
    #expect(names.contains("library_search"))
}

@Test("ToolSelector loads diagnostics tools for 'why did playback stop'")
func toolSelectorLoadsDiagnosticsTools() {
    let selected = ToolSelector.select(for: "为什么刚才停止播放", all: AgentToolRegistry.all)
    let names = Set(selected.map(\.name))
    #expect(names.contains("diagnostics_playback"))
    #expect(names.contains("diagnostics_get_recent_errors"))
}

@Test("ToolSelector exposes app device stats and maintenance tools")
func toolSelectorExposesAppDeviceStatsAndMaintenanceTools() {
    let appTools = Set(ToolSelector.select(for: "检查 Siri、网络和音频输出", all: AgentToolRegistry.all).map(\.name))
    #expect(appTools.contains("ios_siri_get_status"))
    #expect(appTools.contains("device_get_network_status"))
    #expect(appTools.contains("device_get_audio_route"))

    let statsTools = Set(ToolSelector.select(for: "查看收听统计和缓存状态", all: AgentToolRegistry.all).map(\.name))
    #expect(statsTools.contains("stats_get_listening_summary"))
    #expect(statsTools.contains("cache_get_status"))

    let maintenanceTools = Set(ToolSelector.select(for: "查找重复歌曲和封面问题", all: AgentToolRegistry.all).map(\.name))
    #expect(maintenanceTools.contains("library_find_duplicates"))
    #expect(maintenanceTools.contains("library_find_broken_artwork"))

    let recentTools = Set(ToolSelector.select(for: "最近添加了什么歌", all: AgentToolRegistry.all).map(\.name))
    #expect(recentTools.contains("library_get_recently_added"))
}

@Test("ToolSelector never exceeds a bounded tool set")
func toolSelectorIsBounded() {
    let selected = ToolSelector.select(for: "下一首", all: AgentToolRegistry.all)
    // §6.1 常用工具（查询/推荐/播放/队列/歌单/收藏/服务器/歌词/公开资料）常驻 schema，
    // 基础工具集约 60 个；仍远小于全量注册表（200+），旧别名统一映射回 canonical 不重复占位。
    #expect(selected.count <= 80)
    #expect(selected.count < AgentToolRegistry.all.count)
}

/// 八项功能验收请求：每个请求都必须选到完成该任务所需的关键工具。
@Test("ToolSelector covers the five explosion-acceptance requests")
func toolSelectorCoversFiveAcceptanceRequests() {
    let cases: [(String, Set<String>)] = [
        ("播放七里香。", ["library_search", "playback_play_song"]),
        ("我有哪些歌单？", ["playlist_list"]),
        ("从我的歌单随机推荐一首。", ["library_get_playlist", "recommend_by_constraints"]),
        ("挑选 20 首比较火的中文歌，列入清单，顺序播放。", ["library_select_tracks", "queue_replace"]),
        ("从深夜、伤感、女声三个标签里选 20 首，排除最近一周听过的，建立播放队列。", ["library_select_tracks", "queue_replace"]),
    ]
    for (text, required) in cases {
        let selected = ToolSelector.select(for: text, all: AgentToolRegistry.all)
        let names = Set(selected.map(\.name))
        for tool in required {
            #expect(names.contains(tool), "请求「\(text)」应包含工具 \(tool)")
        }
    }
}

@Test("ToolSelector covers the eight functional acceptance requests")
func toolSelectorCoversEightRequests() {
    let cases: [(String, String)] = [
        ("下一首。", "playback_next"),
        ("播放七里香。", "library_search"),
        ("我有哪些歌单？", "playlist_list"),
        ("从我的歌单随机推荐一首。", "recommend_by_constraints"),
        ("从收藏里面找五首最近没有听过的歌。", "library_get_starred"),
        ("从深夜、伤感、女声标签里面选十首并建立队列。", "library_get_tracks_by_genre"),
        ("把刚才推荐的前三首加入我的通勤歌单。", "playlist_add_songs"),
        ("为什么刚才停止播放？", "diagnostics_playback"),
    ]
    for (text, expectedTool) in cases {
        let selected = ToolSelector.select(for: text, all: AgentToolRegistry.all)
        let names = Set(selected.map(\.name))
        #expect(names.contains(expectedTool), "请求「\(text)」应包含工具 \(expectedTool)")
    }
}

// MARK: - 删除服务器是高影响的本地配置清理

@Test("Delete server requires visible confirmation")
func deleteServerRequiresVisibleConfirmation() async throws {
    let store = try makeStore()
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let provider = ScriptedAIProvider(actionBatches: ["ACTION: {\"tool\":\"removeServer\",\"args\":{\"serverID\":\"srv-x\"}}"])
    let probe = ConfirmationProbe(policy: true)
    await AgentRunner.run(
        userText: "删除服务器",
        provider: provider,
        model: "scripted-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { await probe.decide($0) },
        emit: { await collector.record($0) },
        log: { _ in }
    )
    // 删除服务器会移除一整套连接配置，属于高影响本地变更；确认由
    // ToolLoop 的可见 confirmation policy 触发，避免内部授权文案泄漏给用户。
    #expect(await bridge.removedServers.contains(ServerID(rawValue: "srv-x")))
    #expect(await probe.calls == 1)
}


// MARK: - 全工具逐个验证

/// 逐个执行注册表里的每一个工具：不允许出现「未知工具」路径或崩溃。
/// 参数缺失返回「缺少参数」、系统工具在无 systemService 时返回「系统服务不可用」都算正常。
@Test("Every registered tool dispatches to a real implementation")
func allRegisteredToolsDispatch() async throws {
    let store = try makeStore()
    let track = makeTrack(serverID: "test-server", remoteID: "all-1", title: "All Song")
    try await seed(store, [track])
    let bridge = MockAgentBridge()
    for descriptor in AgentToolRegistry.all {
        let result = await AgentToolkit.executeV2(
            ToolCall(name: descriptor.name, arguments: [:]),
            bridge: bridge,
            catalog: store,
            serverID: "test-server",
            systemService: nil
        )
        #expect(result.call.name == descriptor.name)
        #expect(result.summary.contains("未知工具") == false, "工具 \(descriptor.name) 未接通实现")
    }
}

// MARK: - 音乐清单只在最终回答时展示

@Test("Music cards are buffered and shown only with the final answer")
func cardsBufferedUntilFinalAnswer() async throws {
    let store = try makeStore()
    let tracks = (1...3).map { makeTrack(serverID: "test-server", remoteID: "fav-\($0)", title: "Fav \($0)") }
    try await seed(store, tracks)
    let bridge = MockAgentBridge()
    // 先把歌曲标为收藏，让 getFavorites 返回真实清单。
    for index in 1...3 {
        let gid = GlobalID(serverID: "test-server", remoteID: "fav-\(index)")
        try await store.setFavorite(gid, value: true)
    }
    let collector = EmittedCollector()
    let provider = ScriptedAIProvider(actionBatches: [
        "ACTION: {\"tool\":\"library_search\",\"args\":{\"query\":\"Fav\"}}",
        "已为你列出收藏。",
    ])
    await AgentRunner.run(
        // 复合请求应走模型 loop，避免 deterministic direct-read fast path
        // 在测试 Provider 介入前直接完成。
        userText: "搜索我的收藏，然后列出结果",
        provider: provider,
        model: "scripted-model",
        bridge: bridge,
        catalog: store,
        context: .init(
            serverID: "test-server",
            currentTrackTitle: nil,
            queueCount: 0,
            allowsFavoritesAndRatings: true
        ),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )
    // 只应在整轮结束时出现一次歌曲清单，且随后是最终文本回答。
    let all = await collector.all()
    let cardCount = all.reduce(into: 0) { count, message in
        for item in message.messages {
            if case .trackCards = item { count += 1 }
        }
    }
    #expect(cardCount == 1)
    #expect(all.last?.messages.contains { if case .text = $0 { return true } else { return false } } == true)
}

// MARK: - 上下文 token 预算裁剪

@Test("ContextManager trims by token budget and keeps system")
func contextManagerTrimsByTokens() {
    var messages: [AIMessage] = [AIMessage(role: .system, content: "system")]
    for index in 0..<80 {
        messages.append(AIMessage(role: .user, content: "u-\(index)"))
        messages.append(AIMessage(role: .assistant, content: "a-\(index)"))
    }
    // 预算很小：只保留 system + 末尾少量消息。
    let trimmed = ContextManager.trimByTokens(messages, maxTokens: 200)
    #expect(trimmed.first?.role == .system)
    #expect(trimmed.first?.content == "system")
    #expect(trimmed.count < messages.count)
    // 大预算：全部保留（未达到上限）。
    let allKept = ContextManager.trimByTokens(messages, maxTokens: 10_000)
    #expect(allKept.count == messages.count)
}

@Test("ContextManager 始终保留当前用户问题，放不下时明确拒绝发送")
func contextManagerPreservesCurrentUserOrRejectsBudget() {
    let system = AIMessage(role: .system, content: "system prompt")
    let currentUser = AIMessage(role: .user, content: "请播放这首当前歌曲")
    let budget = ContextManager.estimatedTokens(system) + ContextManager.estimatedTokens(currentUser)

    #expect(ContextManager.canFitCurrentUser([system, currentUser], userText: currentUser.content, maxTokens: budget))
    let trimmed = ContextManager.trimByTokens([system, AIMessage(role: .assistant, content: "旧回复"), currentUser], maxTokens: budget, preservingUserText: currentUser.content)
    #expect(trimmed.contains(currentUser))
    #expect(!ContextManager.canFitCurrentUser([system, currentUser], userText: currentUser.content, maxTokens: budget - 1))
}

@Test("ContextManager 先预留当前用户问题，再填充其后的工具历史")
func contextManagerReservesCurrentUserBeforeNewerHistory() {
    let system = AIMessage(role: .system, content: "system")
    let currentUser = AIMessage(role: .user, content: "请把这首歌加入歌单")
    let newerToolResult = AIMessage(role: .assistant, content: String(repeating: "tool-result ", count: 40))
    let budget = ContextManager.estimatedTokens(system) + ContextManager.estimatedTokens(newerToolResult)

    let trimmed = ContextManager.trimByTokens(
        [system, currentUser, newerToolResult],
        maxTokens: budget,
        preservingUserText: currentUser.content
    )

    #expect(trimmed.contains(currentUser))
    #expect(!trimmed.contains(newerToolResult))
}

@Test("ContextManager 不得保留失去 assistant tool_call 的 tool result")
func contextManagerKeepsNativeToolCallsAtomically() {
    let system = AIMessage(role: .system, content: "system")
    let currentUser = AIMessage(role: .user, content: "请继续处理")
    let call = AIToolCall(
        id: "call-long",
        name: "library_search",
        arguments: String(repeating: "x", count: 2_000)
    )
    let assistantCall = AIMessage(role: .assistant, content: "", toolCalls: [call])
    let toolResult = AIMessage(role: .tool, content: "找到 1 首", toolCallID: call.id, name: call.name)
    let budget = ContextManager.estimatedTokens(system) + ContextManager.estimatedTokens(currentUser) + ContextManager.estimatedTokens(toolResult)

    let trimmed = ContextManager.trimByTokens(
        [system, currentUser, assistantCall, toolResult],
        maxTokens: budget,
        preservingUserText: currentUser.content
    )

    #expect(trimmed == [system, currentUser])
    #expect(!trimmed.contains(toolResult))
}

@Test("修改型工具的部分副作用标记为不可自动重试")
func indeterminateMutationResultCarriesRetryBlock() async throws {
    let store = try makeStore()
    let serverID: ServerID = "test-server"
    let playlist = Playlist(id: "pl", serverID: serverID, name: "通勤", trackIDs: [])
    let track = makeTrack(serverID: serverID, remoteID: "t1", title: "歌")
    try await store.upsertPlaylist(playlist, serverID: serverID)
    try await seed(store, [track])
    let bridge = MockAgentBridge(activeServerID: serverID)
    bridge.playlistAddResult = .indeterminate("已添加 1/2 首")

    let result = await AgentToolkit.executeV2(
        ToolCall(name: "playlist_add_songs", arguments: ["playlistID": "test-server:pl", "trackIDs": "test-server:t1"]),
        bridge: bridge,
        catalog: store,
        serverID: serverID,
        systemService: nil
    )

    #expect(!result.success)
    #expect(result.hasIndeterminateSideEffect)
    #expect(result.summary.contains("结果未知"))
}

@Test("服务器修改失败不会伪装成工具成功")
func serverMutationFailureIsNotSuccessful() async throws {
    let store = try makeStore()
    let bridge = MockAgentBridge()
    bridge.serverMutationResult = .failed("原生设置未提交")

    let add = await AgentToolkit.execute(
        ToolCall(name: "addServer", arguments: ["displayName": "NAS", "baseURL": "https://music.example"]),
        bridge: bridge,
        catalog: store,
        serverID: nil
    )
    let update = await AgentToolkit.execute(
        ToolCall(name: "updateServer", arguments: ["serverID": "s"]),
        bridge: bridge,
        catalog: store,
        serverID: nil
    )
    let switched = await AgentToolkit.execute(
        ToolCall(name: "switchServer", arguments: ["serverID": "s"]),
        bridge: bridge,
        catalog: store,
        serverID: nil
    )

    #expect(!add.success)
    #expect(!update.success)
    #expect(!switched.success)
}

// MARK: - 任务工作集（防工具调用爆炸）

@Test("WorkingSet: identical query is cached and counted as a duplicate")
func workingSetCachesIdenticalQuery() {
    var ws = AgentTaskWorkingSet(targetQueueCount: 20)
    let args = ["query": "周杰伦", "limit": "30"]
    let first = ws.tryReuse(tool: "library_search", args: args)
    #expect(first == nil)
    ws.recordExecution(tool: "library_search", args: args, resultText: "结果A")
    let second = ws.tryReuse(tool: "library_search", args: args)
    #expect(second == "结果A")
    #expect(ws.cacheHits == 1)
    #expect(ws.executedCalls == 1)
}

@Test("WorkingSet: 写操作超时后禁止相同参数自动重试")
func workingSetBlocksIndeterminateWriteRetry() {
    var ws = AgentTaskWorkingSet()
    let args = ["trackIDs": #"["s:1","s:2"]"#]
    ws.recordIndeterminateSideEffect(tool: "queue_replace", args: args)
    #expect(ws.sideEffectBlockReason(tool: "queue_replace", args: args)?.contains("结果未知") == true)
    #expect(ws.sideEffectBlockReason(tool: "queue_replace", args: ["trackIDs": #"["s:3"]"#]) == nil)
}

@Test("WorkingSet: no-new-results streak is diagnostic-only, never blocks search")
func workingSetNoNewResultsIsDiagnosticOnly() {
    var ws = AgentTaskWorkingSet(targetQueueCount: 20)
    let gid = GlobalID(serverID: "test-server", remoteID: "x")
    // 第一次有候选：streak 归零。
    ws.observeCandidates([gid])
    #expect(ws.noNewResultsStreak == 0)
    // 连续空结果：streak 递增（仅统计），不产生任何停止标志。
    for _ in 0..<(AgentTaskWorkingSet.noNewResultsLimit + 5) {
        ws.observeCandidates([])
    }
    #expect(ws.noNewResultsStreak >= AgentTaskWorkingSet.noNewResultsLimit + 5)
}

@Test("WorkingSet: queued songs tracking is diagnostic-only")
func workingSetQueuedTrackingIsDiagnostic() {
    var ws = AgentTaskWorkingSet(targetQueueCount: 20)
    let ids = (1...20).map { GlobalID(serverID: "test-server", remoteID: "q-\($0)") }
    ws.noteQueued(ids)
    #expect(ws.queuedSongIDs.count == 20)
}

@Test("WorkingSet: diagnostic summary is non-empty and counts tools")
func workingSetDiagnosticSummary() {
    var ws = AgentTaskWorkingSet(targetQueueCount: 20)
    ws.recordExecution(tool: "library_search", args: ["query": "周杰伦"], resultText: "ok")
    _ = ws.tryReuse(tool: "library_search", args: ["query": "周杰伦"])
    ws.observeCandidates([GlobalID(serverID: "s", remoteID: "1")])
    let summary = ws.diagnosticSummary
    #expect(summary.contains("library_search"))
    #expect(summary.contains("缓存命中 1 次"))
    #expect(summary.contains("唯一候选歌曲 1 首"))
}

// MARK: - 集合查询 library_select_tracks

private struct FixedCommunityMusicService: AgentExternalMusicService {
    func enrich(track: Track, globalID: GlobalID) async -> AgentExternalMusicResult {
        AgentExternalMusicResult(
            identity: ExternalMusicIdentity(
                globalTrackID: globalID,
                recordingMBID: "recording-evidence",
                releaseGroupMBID: "release-group-evidence",
                matchConfidence: 1,
                matchMethod: .embeddedRecordingMBID
            ),
            metrics: CommunityMusicMetrics(globalTrackID: globalID, values: [
                CommunityMusicMetric(
                    source: .musicBrainz,
                    entityID: "recording-evidence",
                    rating: 4.4,
                    ratingCount: 12,
                    status: .available
                ),
                CommunityMusicMetric(
                    source: .critiqueBrainz,
                    entityID: "release-group-evidence",
                    rating: 4.1,
                    ratingCount: 7,
                    reviewCount: 3,
                    status: .available
                ),
                CommunityMusicMetric(
                    source: .listenBrainz,
                    entityID: "release-group-evidence",
                    listenCount: 1234,
                    listenerCount: 321,
                    status: .available
                ),
            ])
        )
    }
}

@Test("music_appreciate 严格区分事实、私人数据与大众评价")
func musicAppreciateUsesEvidenceBoundaries() async throws {
    let store = try makeStore()
    var track = makeTrack(serverID: "test-server", remoteID: "appreciate-1", title: "Evidence Song")
    track.artistName = "Evidence Artist"
    track.albumTitle = "Evidence Album"
    track.isFavorite = true
    track.rating = 4
    track.genres = ["Jazz"]
    try await seed(store, [track])
    try await store.recordPlay(GlobalID(serverID: "test-server", remoteID: "appreciate-1"), completed: true)

    let result = await AgentToolkit.execute(
        ToolCall(name: "music_appreciate", arguments: ["trackID": "test-server:appreciate-1"]),
        bridge: MockAgentBridge(activeServerID: "test-server"),
        catalog: store,
        serverID: "test-server",
        allowsFavoritesAndRatings: true
    )

    #expect(result.success)
    #expect(result.facts["appreciation.metadata"] == "available")
    #expect(result.facts["appreciation.privateData"] == "available")
    #expect(result.facts["appreciation.community"] == "unavailable")
    #expect(result.evidence.contains { $0.source == .localCatalog })
    #expect(result.evidence.contains { $0.source == .derivedLocalStatistic })
    if case let .text(text) = result.payload {
        #expect(text.contains("【已核验事实】"))
        #expect(text.contains("【我的私人数据】"))
        #expect(text.contains("暂无可核验的大众评价数据。"))
        #expect(!text.contains("大众普遍认为"))
        #expect(!text.contains("广受好评"))
    } else {
        Issue.record("music_appreciate 应返回结构化鉴赏底稿")
    }
}

@Test("music_appreciate 将三个外部来源分别转换为可追溯 Evidence")
func musicAppreciateUsesProviderSpecificCommunityEvidence() async throws {
    let store = try makeStore()
    let track = makeTrack(serverID: "test-server", remoteID: "external-evidence", title: "Evidence Song")
    try await seed(store, [track])

    let result = await AgentToolkit.execute(
        ToolCall(name: "music_appreciate", arguments: ["trackID": "test-server:external-evidence"]),
        bridge: MockAgentBridge(activeServerID: "test-server"),
        catalog: store,
        serverID: "test-server",
        externalMusicService: FixedCommunityMusicService(),
        allowsFavoritesAndRatings: true
    )

    #expect(result.success)
    #expect(result.facts["appreciation.community"] == "available")
    #expect(result.evidence.contains { $0.source == .musicBrainz && $0.entityID == "recording-evidence" })
    #expect(result.evidence.contains { $0.source == .critiqueBrainz && $0.entityID == "release-group-evidence" })
    #expect(result.evidence.contains { $0.source == .listenBrainz && $0.entityID == "release-group-evidence" })
    if case let .text(text) = result.payload {
        #expect(text.contains("MusicBrainz"))
        #expect(text.contains("CritiqueBrainz"))
        #expect(text.contains("ListenBrainz"))
        #expect(!text.contains("综合"))
    } else {
        Issue.record("应输出来源分离的鉴赏底稿")
    }
}

@Test("library_select_tracks filters and sorts by popularity proxy")
func librarySelectTracksFiltersAndSorts() async throws {
    let store = try makeStore()
    let tracks = [
        with(makeTrack(serverID: "test-server", remoteID: "s1", title: "中文热歌一")) {
            $0.language = "中文"; $0.isFavorite = true
            $0.streamURL = URL(string: "https://example.com/s1.mp3")
        },
        with(makeTrack(serverID: "test-server", remoteID: "s2", title: "中文冷门二")) {
            $0.language = "中文"
            $0.streamURL = URL(string: "https://example.com/s2.mp3")
        },
        with(makeTrack(serverID: "test-server", remoteID: "s3", title: "English Song")) {
            $0.language = "英语"
            $0.streamURL = URL(string: "https://example.com/s3.mp3")
        },
    ]
    try await seed(store, tracks)
    // 给 s1 记 5 次播放，让热度代理把它排到最前。
    for _ in 0..<5 {
        try await store.recordPlay(GlobalID(serverID: "test-server", remoteID: "s1"), completed: true)
    }
    let result = await AgentToolkit.execute(
        ToolCall(name: "library_select_tracks", arguments: ["languages": "中文", "limit": "10", "sort": "popularityProxy"]),
        bridge: MockAgentBridge(),
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success)
    if case let .trackCards(cards) = result.payload {
        // 语言过滤后只应包含中文歌曲。
        #expect(cards.allSatisfy { ["中文热歌一", "中文冷门二"].contains($0.title) })
        // 播放次数多的排最前。
        #expect(cards.first?.title == "中文热歌一")
    } else {
        Issue.record("library_select_tracks 应返回歌曲卡片")
    }
}

@Test("library_select_tracks falls back to popularity candidates when language tags missing")
func librarySelectTracksLanguageFallback() async throws {
    let store = try makeStore()
    let tracks = (1...6).map { index in
        with(makeTrack(serverID: "test-server", remoteID: "n-\(index)", title: "候选 \(index)")) {
            $0.streamURL = URL(string: "https://example.com/n\(index).mp3")
        }
    }
    try await seed(store, tracks)
    // 语言字段全为空（未写内嵌语言标签）：不应返回空，而应按热度返回候选供模型语义判断。
    let result = await AgentToolkit.execute(
        ToolCall(name: "library_select_tracks", arguments: ["languages": "中文", "limit": "10"]),
        bridge: MockAgentBridge(),
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success)
    if case let .trackCards(cards) = result.payload {
        #expect(cards.count == 6)
    } else {
        Issue.record("语言标签缺失时应按热度返回候选")
    }
}

// MARK: - 循环级：重复搜索不会爆炸

@Test("Loop blocks repeated identical searches and still finishes")
func loopBlocksRepeatedSearches() async throws {
    let store = try makeStore()
    try await seed(store, [makeTrack(serverID: "test-server", remoteID: "jay-1", title: "周杰伦 七里香")])
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    // 模型连续 4 次调用完全相同的 library_search，然后给出最终回答。
    let provider = ScriptedAIProvider(actionBatches: [
        "ACTION: {\"tool\":\"library_search\",\"args\":{\"query\":\"周杰伦\"}}",
        "ACTION: {\"tool\":\"library_search\",\"args\":{\"query\":\"周杰伦\"}}",
        "ACTION: {\"tool\":\"library_search\",\"args\":{\"query\":\"周杰伦\"}}",
        "ACTION: {\"tool\":\"library_search\",\"args\":{\"query\":\"周杰伦\"}}",
        "完成。",
    ])
    await AgentRunner.run(
        userText: "找周杰伦的歌",
        provider: provider,
        model: "scripted-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )
    // 不应触发保护上限暂停，任务正常完成。
    #expect(await collector.containsText("任务执行步骤异常过多") == false)
    #expect(await collector.containsText("完成") == true)
    // 重复搜索走缓存并给出信息性提示（不再硬性停止搜索）。
    let lastRequest = provider.requests.last
    #expect(lastRequest?.messages.contains { $0.content.contains("（提示）同一搜索已执行") } == true)
}

@Test("Loop allows multiple queue replacements with different args")
func loopAllowsMultipleQueueReplacements() async throws {
    let store = try makeStore()
    let first = makeTrack(serverID: "test-server", remoteID: "queue-1", title: "第一首")
    let second = makeTrack(serverID: "test-server", remoteID: "queue-2", title: "第二首")
    try await seed(store, [first, second])
    let bridge = MockAgentBridge()
    let collector = EmittedCollector()
    let provider = ScriptedAIProvider(actionBatches: [
        "ACTION: {\"tool\":\"queue_replace\",\"args\":{\"trackIDs\":\"test-server:queue-1\"}}",
        "ACTION: {\"tool\":\"queue_replace\",\"args\":{\"trackIDs\":\"test-server:queue-2\"}}",
        "已完成。",
    ])
    await AgentRunner.run(
        userText: "建立一个播放队列",
        provider: provider,
        model: "scripted-model",
        bridge: bridge,
        catalog: store,
        context: .init(serverID: "test-server", currentTrackTitle: nil, queueCount: 0),
        confirm: { _ in true },
        emit: { await collector.record($0) }
    )
    // 不同参数的 queue_replace 不再受“每任务一次”互斥保护。
    #expect(bridge.replacedQueues.count == 2)
    #expect(await collector.containsText("已完成"))
}

/// 链式修改 Track 的测试辅助。
private func with(_ track: Track, _ mutate: (inout Track) -> Void) -> Track {
    var copy = track
    mutate(&copy)
    return copy
}


// MARK: - 曲库分类索引（Agent 按需读取）

@Test("CatalogIndex aggregates artists/albums/genres/languages/years without lyrics or artwork")
func catalogIndexAggregatesCategories() async throws {
    let store = try makeStore()
    let tracks = [
        with(makeTrack(serverID: "test-server", remoteID: "i1", title: "中文歌")) { $0.language = "中文"; $0.genres = ["流行"]; $0.year = 2020; $0.streamURL = URL(string: "https://e.com/1") },
        with(makeTrack(serverID: "test-server", remoteID: "i2", title: "英文歌")) { $0.language = "英语"; $0.genres = ["摇滚"]; $0.year = 2021; $0.streamURL = URL(string: "https://e.com/2") },
        with(makeTrack(serverID: "test-server", remoteID: "i3", title: "另一首")) { $0.language = "中文"; $0.genres = ["流行", "民谣"]; $0.year = 2020; $0.streamURL = URL(string: "https://e.com/3") },
    ]
    try await seed(store, tracks)
    let index = try await store.makeCatalogIndex(serverID: "test-server")
    #expect(index.songCount == 3)
    #expect(index.artistCount == 3)
    #expect(index.albumCount == 3)
    #expect(index.genres.first(where: { $0.name == "流行" })?.songCount == 2)
    #expect(index.languages.first(where: { $0.language == "中文" })?.songCount == 2)
    #expect(index.years.first(where: { $0.year == 2020 })?.songCount == 2)
}

@Test("library_get_catalog_index returns compact category text")
func catalogIndexToolReturnsText() async throws {
    let store = try makeStore()
    try await seed(store, [
        with(makeTrack(serverID: "test-server", remoteID: "c1", title: "中文歌")) { $0.language = "中文"; $0.genres = ["流行"]; $0.streamURL = URL(string: "https://e.com/1") },
    ])
    let result = await AgentToolkit.execute(
        ToolCall(name: "library_get_catalog_index", arguments: ["category": "genres"]),
        bridge: MockAgentBridge(),
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success)
    if case let .text(text) = result.payload {
        #expect(text.contains("流行"))
    } else {
        Issue.record("应返回文本")
    }
}

@Test("library_get_catalog_tracks filters by category and returns song metadata lines")
func catalogTracksToolFiltersByCategory() async throws {
    let store = try makeStore()
    try await seed(store, [
        with(makeTrack(serverID: "test-server", remoteID: "t1", title: "七里香")) { $0.artistName = "周杰伦"; $0.streamURL = URL(string: "https://e.com/1") },
        with(makeTrack(serverID: "test-server", remoteID: "t2", title: "晴天")) { $0.artistName = "周杰伦"; $0.streamURL = URL(string: "https://e.com/2") },
        with(makeTrack(serverID: "test-server", remoteID: "t3", title: "十年")) { $0.artistName = "陈奕迅"; $0.streamURL = URL(string: "https://e.com/3") },
    ])
    let result = await AgentToolkit.execute(
        ToolCall(name: "library_get_catalog_tracks", arguments: ["category": "artist", "value": "周杰伦", "limit": "10"]),
        bridge: MockAgentBridge(),
        catalog: store,
        serverID: "test-server"
    )
    #expect(result.success)
    if case let .text(text) = result.payload {
        #expect(text.contains("七里香"))
        #expect(text.contains("晴天"))
        #expect(text.contains("十年") == false)
        #expect(text.contains("https://") == false)  // 不泄露流地址
    } else {
        Issue.record("应返回文本")
    }
}

@Test("ToolSelector exposes catalog index tools for recommendation requests")
func toolSelectorExposesCatalogIndexTools() {
    let selected = ToolSelector.select(for: "推荐几首适合深夜的歌", all: AgentToolRegistry.all)
    let names = Set(selected.map(\.name))
    #expect(names.contains("library_get_catalog_index"))
    #expect(names.contains("library_get_catalog_tracks"))
}
