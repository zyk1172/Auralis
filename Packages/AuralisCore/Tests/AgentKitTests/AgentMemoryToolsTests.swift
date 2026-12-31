// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AgentKit
import AIKit
import Domain
import Foundation
import LocalCatalog
import Testing

// MARK: - Test double

/// 只实现记忆 / 技能能力的 AgentSystemService；其余方法走默认实现。
private final class MemoryStubSystemService: AgentSystemService, @unchecked Sendable {
    var memories: [AgentMemoryEntry] = []
    var skills: [AgentSkillEntry] = []
    var lastSavedSource: AgentMemorySource?
    var lastSavedCategory: AIPrivacyCategory?

    func agentMemories() async -> [AgentMemoryEntry] { memories }
    func saveMemory(key: String, value: String) async -> Bool {
        memories.removeAll { $0.key == key }
        memories.append(AgentMemoryEntry(key: key, value: value))
        return true
    }
    func saveMemory(
        key: String,
        value: String,
        source: AgentMemorySource,
        category: AIPrivacyCategory?,
        expiresAt: Date?
    ) async -> Bool {
        lastSavedSource = source
        lastSavedCategory = category
        memories.removeAll { $0.key == key }
        memories.append(AgentMemoryEntry(key: key, value: value, source: source, category: category, expiresAt: expiresAt))
        return true
    }
    func deleteMemory(key: String) async -> Bool {
        let before = memories.count
        memories.removeAll { $0.key == key }
        return memories.count != before
    }
    func clearMemories() async -> Int {
        let count = memories.count
        memories.removeAll()
        return count
    }
    func agentSkills() async -> [AgentSkillEntry] { skills }
    func createSkill(name: String, instructions: String) async -> AgentSkillEntry? {
        let entry = AgentSkillEntry(name: name, instructions: instructions)
        skills.removeAll { $0.name == name }
        skills.append(entry)
        return entry
    }
    func readSkill(name: String) async -> AgentSkillEntry? {
        skills.first { $0.name == name }
    }
    func deleteSkill(name: String) async -> Bool {
        let before = skills.count
        skills.removeAll { $0.name == name }
        return skills.count != before
    }

    // 其余协议方法：固定桩返回值（默认实现未覆盖的必需方法）
    func appContext() async -> AgentAppContext { AgentAppContext() }
    func openPage(_ page: String) async -> Bool { true }
    func featureStatus() async -> AgentFeatureStatus { AgentFeatureStatus() }
    func listServers() async -> [AgentServerInfo] { [] }
    func currentServer() async -> AgentServerInfo? { nil }
    func testServerConnection() async -> AgentConnectionTestResult { AgentConnectionTestResult(success: true) }
    func serverCapabilities() async -> AgentCapabilitiesSummary { AgentCapabilitiesSummary() }
    func syncStatus() async -> AgentSyncStatus { AgentSyncStatus() }
    func networkStatus() async -> AgentNetworkStatus { AgentNetworkStatus() }
    func audioRoute() async -> AgentAudioRoute { AgentAudioRoute() }
    func storageStatus() async -> AgentStorageStatus { AgentStorageStatus() }
    func lyrics(for globalID: GlobalID) async -> AgentLyricsResult { AgentLyricsResult() }
    func downloadOffline(globalID: GlobalID) async -> Bool { true }
    func cacheStatus() async -> AgentCacheStatus { AgentCacheStatus() }
    func nowPlayingStatus() async -> AgentNowPlayingStatus { AgentNowPlayingStatus(title: "", artist: "", consistentWithApp: true) }
    func brokenArtwork(limit: Int) async -> [String] { [] }
    func staleCache(limit: Int) async -> [String] { [] }
    func recentlyAdded(days: Int, limit: Int) async -> [TrackCard] { [] }
    func mostPlayed(limit: Int) async -> [TrackCard] { [] }
    func topItems(kind: String, limit: Int) async -> [AgentTopItem] { [] }
    func formatDistribution() async -> [AgentFormatCount] { [] }
    func recommendByMood(_ mood: String, limit: Int) async -> AgentRecommendationResult { AgentRecommendationResult(mood: mood, tracks: []) }
    func recommendByConstraints(_ constraints: AgentRecommendationConstraints) async -> AgentRecommendationResult { AgentRecommendationResult(mood: "约束", tracks: []) }
    func diagnosticsReport() async -> String { "诊断报告" }
    func listeningSummary() async -> AgentListeningSummary { AgentListeningSummary(totalPlays: 0, uniqueTracks: 0, totalFavorites: 0) }
    func playbackDiagnostics() async -> AgentPlaybackDiagnostics { AgentPlaybackDiagnostics(state: "idle", mediaSource: "local", audioSessionActive: true, queueValid: true, isPlaying: false) }
    func recentErrors(limit: Int) async -> [AgentErrorRecord] { [] }
}

@Suite("记忆与技能工具执行")
struct AgentMemoryToolsTests {
    @Test("memory_save 保存成功并给出摘要")
    func memorySaveTool() async {
        let service = MemoryStubSystemService()
        let result = await SystemToolExecutor.execute(
            ToolCall(name: "memory_save", arguments: ["key": "名字", "value": "小明"]),
            descriptor: AgentToolRegistry.descriptor(for: "memory_save")!,
            systemService: service
        )
        #expect(result.success)
        #expect(result.summary.contains("小明"))
        #expect(service.memories.count == 1)
    }

    @Test("memory_list 空记忆给出占位，非空时列出全部")
    func memoryListTool() async {
        let service = MemoryStubSystemService()
        let empty = await SystemToolExecutor.execute(
            ToolCall(name: "memory_list", arguments: [:]),
            descriptor: AgentToolRegistry.descriptor(for: "memory_list")!,
            systemService: service
        )
        #expect(empty.success)
        #expect(empty.summary.contains("还没有记住"))

        await service.saveMemory(key: "名字", value: "小明")
        let listed = await SystemToolExecutor.execute(
            ToolCall(name: "memory_list", arguments: [:]),
            descriptor: AgentToolRegistry.descriptor(for: "memory_list")!,
            systemService: service
        )
        #expect(listed.summary.contains("1 条"))
        guard case let .text(text)? = listed.payload else {
            Issue.record("memory_list 应有文本载荷")
            return
        }
        #expect(text.contains("名字"))
        #expect(text.contains("小明"))
    }

    @Test("memory_delete 删除指定记忆")
    func memoryDeleteTool() async {
        let service = MemoryStubSystemService()
        await service.saveMemory(key: "名字", value: "小明")
        let result = await SystemToolExecutor.execute(
            ToolCall(name: "memory_delete", arguments: ["key": "名字"]),
            descriptor: AgentToolRegistry.descriptor(for: "memory_delete")!,
            systemService: service
        )
        #expect(result.success)
        #expect(result.summary.contains("名字"))
        #expect(service.memories.isEmpty)
    }

    @Test("memory_clear 清空全部记忆")
    func memoryClearTool() async {
        let service = MemoryStubSystemService()
        await service.saveMemory(key: "a", value: "1")
        await service.saveMemory(key: "b", value: "2")
        let result = await SystemToolExecutor.execute(
            ToolCall(name: "memory_clear", arguments: [:]),
            descriptor: AgentToolRegistry.descriptor(for: "memory_clear")!,
            systemService: service
        )
        #expect(result.success)
        #expect(result.summary.contains("2 条"))
        #expect(service.memories.isEmpty)
    }

    @Test("skill_create 落盘并返回技能名")
    func skillCreateTool() async {
        let service = MemoryStubSystemService()
        let result = await SystemToolExecutor.execute(
            ToolCall(name: "skill_create", arguments: ["name": "夜跑歌单", "instructions": "每晚生成节奏稳定的歌"]),
            descriptor: AgentToolRegistry.descriptor(for: "skill_create")!,
            systemService: service
        )
        #expect(result.success)
        #expect(result.summary.contains("夜跑歌单"))
        #expect(service.skills.count == 1)
    }

    @Test("skill_list / skill_read / skill_delete")
    func skillReadListDeleteTools() async {
        let service = MemoryStubSystemService()
        _ = await service.createSkill(name: "夜跑", instructions: "节奏稳定，120 BPM 以上")

        let list = await SystemToolExecutor.execute(
            ToolCall(name: "skill_list", arguments: [:]),
            descriptor: AgentToolRegistry.descriptor(for: "skill_list")!,
            systemService: service
        )
        #expect(list.success)
        #expect(list.summary.contains("1 个"))

        let read = await SystemToolExecutor.execute(
            ToolCall(name: "skill_read", arguments: ["name": "夜跑"]),
            descriptor: AgentToolRegistry.descriptor(for: "skill_read")!,
            systemService: service
        )
        #expect(read.success)
        guard case let .text(instructions)? = read.payload else {
            Issue.record("skill_read 应有文本载荷")
            return
        }
        #expect(instructions.contains("120 BPM"))

        let missing = await SystemToolExecutor.execute(
            ToolCall(name: "skill_read", arguments: ["name": "不存在"]),
            descriptor: AgentToolRegistry.descriptor(for: "skill_read")!,
            systemService: service
        )
        #expect(!missing.success)

        let deleted = await SystemToolExecutor.execute(
            ToolCall(name: "skill_delete", arguments: ["name": "夜跑"]),
            descriptor: AgentToolRegistry.descriptor(for: "skill_delete")!,
            systemService: service
        )
        #expect(deleted.success)
        #expect(service.skills.isEmpty)
    }

    @Test("executeV2 把记忆工具路由到系统服务（SystemToolNames 覆盖）")
    func v2RoutingRoutesMemoryTools() async throws {
        let service = MemoryStubSystemService()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AgentMemoryTools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let catalog = try LocalCatalogStore(url: dir.appendingPathComponent("catalog.sqlite"))
        let result = await AgentToolkit.executeV2(
            ToolCall(name: "memory_save", arguments: ["key": "名字", "value": "小明"]),
            bridge: BridgeStub(),
            catalog: catalog,
            serverID: nil,
            systemService: service
        )
        #expect(result.success)
        #expect(service.memories.count == 1)

        // The measured model runtime receives the authorization derived
        // from the user's explicit memory request.
        let runID = UUID()
        let runtimeResult = await ToolRuntime.execute(
            ToolCall(name: "memory_save", arguments: [
                "key": .string("偏好"),
                "value": .string("喜欢周杰伦"),
            ]),
            bridge: BridgeStub(),
            catalog: catalog,
            serverID: nil,
            systemService: service,
            authorizationContext: SideEffectAuthorizationContext(originalUserRequest: "请记住我的偏好"),
            executionLease: ToolExecutionLease(runID: runID, sessionID: runID, generation: 0)
        )
        #expect(runtimeResult.success)
        #expect(service.memories.contains { $0.key == "偏好" && $0.value == "喜欢周杰伦" })
    }

    @Test("自然语言偏好请求都能发现 memory_save")
    func preferencePhrasesSelectMemorySave() {
        let requests = [
            "记住我喜欢周杰伦",
            "以后记住，我比较喜欢女声",
            "帮我记一下，我不喜欢古典音乐",
            "我一般晚上听歌",
            "把这个偏好记住",
        ]
        for text in requests {
            let semantics = AgentRequestSemantics.analyze(text)
            #expect(semantics.requestedOperations.contains(.memorySave), "「\(text)」应编译为 memorySave")
            let selected = ToolSelector.select(for: text, all: AgentToolRegistry.all)
            #expect(selected.contains { $0.name == "memory_save" }, "「\(text)」应发现 memory_save")
        }
    }
}

// MARK: - 最小桩

private struct BridgeStub: AgentBridge {
    var activeServerID: ServerID? { nil }
    func currentTrack() -> Track? { nil }
    func currentQueue() -> [Track] { [] }
    func playTrack(globalID: GlobalID) async -> Bool { true }
    func playServerTrack(globalID: GlobalID) async -> Bool { false }
    func playAlbum(globalID: GlobalID) async -> Bool { true }
    func playPlaylist(globalID: GlobalID) async -> Bool { true }
    func playRandom(limit: Int) -> AgentMutationResult { .confirmed("ok") }
    func pause() -> AgentMutationResult { .confirmed("已暂停") }
    func resume() -> AgentMutationResult { .confirmed("已继续") }
    func seek(seconds: TimeInterval) -> AgentMutationResult { .confirmed("已定位") }
    func next() -> AgentMutationResult { .confirmed("下一首") }
    func previous() -> AgentMutationResult { .confirmed("上一首") }
    func setShuffle(_ enabled: Bool) -> AgentMutationResult { .confirmed("已设置随机播放") }
    func setRepeatMode(_ mode: RepeatMode) -> AgentMutationResult { .confirmed("已设置循环模式") }
    func setPlaybackRate(_ rate: Float) -> AgentMutationResult { .confirmed("已设置播放速度") }
    func setSleepTimer(mode: String, minutes: TimeInterval) -> AgentMutationResult { .confirmed("已设置睡眠定时") }
    func cancelSleepTimer() -> AgentMutationResult { .confirmed("已取消睡眠定时") }
    func getSleepTimer() async -> (mode: String, remaining: TimeInterval) { ("off", 0) }
    func addToQueue(globalID: GlobalID) async -> AgentMutationResult { .confirmed("ok") }
    func playNext(globalID: GlobalID) async -> AgentMutationResult { .confirmed("ok") }
    func playNext(globalIDs: [GlobalID]) async -> AgentMutationResult { .confirmed("ok") }
    func replaceQueue(globalIDs: [GlobalID]) async -> AgentMutationResult { .confirmed("ok") }
    func removeFromQueue(at index: Int) async -> AgentMutationResult { .confirmed("ok") }
    func reorderQueue(from: Int, to: Int) async -> AgentMutationResult { .confirmed("ok") }
    func clearQueue() async -> AgentMutationResult { .confirmed("ok") }
    func shuffleRemaining() async -> AgentMutationResult { .confirmed("ok") }
    func saveQueueAsPlaylist(name: String) async -> AgentMutationResult { .confirmed("已保存队列") }
    func createPlaylist(name: String) -> GlobalID? { nil }
    func renamePlaylist(globalID: GlobalID, name: String) async -> AgentMutationResult { .confirmed("ok") }
    func addTracksToPlaylist(playlistGID: GlobalID, trackGIDs: [GlobalID]) async -> AgentMutationResult { .confirmed("ok") }
    func removeTracksFromPlaylist(playlistGID: GlobalID, atIndices: [Int]) async -> AgentMutationResult { .confirmed("ok") }
    func reorderPlaylist(playlistGID: GlobalID, from: Int, to: Int) async -> AgentMutationResult { .confirmed("ok") }
    func duplicatePlaylist(playlistGID: GlobalID) async -> AgentMutationResult { .confirmed("ok") }
    func mergePlaylists(sourceGIDs: [GlobalID], into name: String) async -> AgentMutationResult { .confirmed("ok") }
    func deletePlaylist(globalID: GlobalID) async -> AgentMutationResult { .confirmed("ok") }
    func likeTrack(globalID: GlobalID) -> AgentMutationResult { .confirmed("已收藏") }
    func unlikeTrack(globalID: GlobalID) -> AgentMutationResult { .confirmed("已取消收藏") }
    func favoriteAlbum(globalID: GlobalID) -> AgentMutationResult { .confirmed("已收藏专辑") }
    func unfavoriteAlbum(globalID: GlobalID) -> AgentMutationResult { .confirmed("已取消收藏专辑") }
    func favoriteArtist(globalID: GlobalID) -> AgentMutationResult { .confirmed("已收藏艺术家") }
    func unfavoriteArtist(globalID: GlobalID) -> AgentMutationResult { .confirmed("已取消收藏艺术家") }
    func setRating(globalID: GlobalID, rating: Int) -> AgentMutationResult { .confirmed("已评分") }
    func clearRating(globalID: GlobalID) -> AgentMutationResult { .confirmed("已清除评分") }
    func listServers() async -> [ServerAccount] { [] }
    func getActiveServer() async -> ServerAccount? { nil }
    func testServerConnection(serverID: ServerID) async -> Bool { true }
    func addServer(displayName: String, baseURL: String, username: String, token: String) async -> AgentMutationResult { .confirmed("ok") }
    func updateServer(serverID: ServerID, displayName: String?, baseURL: String?, username: String?, token: String?) async -> AgentMutationResult { .confirmed("ok") }
    func switchServer(serverID: ServerID) async -> AgentMutationResult { .confirmed("ok") }
    func refreshLibrary() async -> AgentMutationResult { .confirmed("已触发刷新") }
    func getSyncStatus() async -> [CatalogSyncStatus] { [] }
    func removeServer(serverID: ServerID) async -> AgentMutationResult { .confirmed("已删除服务器") }
}


// MARK: - 系统提示词人设 / 记忆 / 技能注入

@Suite("系统提示词：小猫人设 + 记忆 + 技能")
struct AgentSystemPromptTests {
    @Test("人设：名字叫小猫、病娇但克制，功能描述保留")
    func personaInjected() {
        let prompt = AgentRunner.systemPrompt(context: AgentRunner.Context(), tools: [], nativeToolCalling: true)
        #expect(prompt.contains("小猫"))
        #expect(prompt.contains("Navidrome / OpenSubsonic"))
        #expect(prompt.contains("在线流媒体"))
        #expect(prompt.contains("memory_save"))
    }

    @Test("索引内部工具不会进入文本协议提示词")
    func recommendationIndexInternalToolsAreHidden() {
        let selected = ToolSelector.select(
            for: "构建推荐索引",
            intent: .libraryManagement,
            policy: AgentTaskPolicy.policy(for: .libraryManagement),
            all: AgentToolRegistry.all,
            activeSkillID: "recommendation-index"
        )
        let prompt = AgentRunner.systemPrompt(context: AgentRunner.Context(), tools: selected, nativeToolCalling: false)
        #expect(prompt.contains("library_index_status"))
        // commit 只作为"不可见"规则文本出现，绝不能作为工具契约进入提示词。
        #expect(!prompt.contains("- recommendation_index_commit("), "commit 不得作为 ACTION 契约工具行")
        #expect(!prompt.contains("## ACTION 参数契约（仅本轮可用工具）\n- recommendation_index_commit"))
    }

    @Test("索引任务的后续短指令只保留公开状态工具")
    func recommendationIndexInternalToolsRemainHiddenForContinuation() {
        let selected = ToolSelector.select(
            for: "继续",
            intent: .libraryManagement,
            policy: AgentTaskPolicy.policy(for: .libraryManagement),
            all: AgentToolRegistry.all,
            activeSkillID: "recommendation-index"
        )
        let names = Set(selected.map(\.name))
        #expect(names.contains("library_index_status"))
        #expect(!names.contains("recommendation_index_commit"))
    }

    @Test("记忆与技能注入：列出已存记忆与技能名")
    func memoryAndSkillsInjected() {
        let context = AgentRunner.Context(
            memories: [AgentMemoryEntry(key: "名字", value: "小明", updatedAt: .now)],
            skills: [AgentSkillEntry(name: "夜跑歌单", instructions: "每晚 10 点生成节奏稳定的歌", createdAt: .now)]
        )
        let prompt = AgentRunner.systemPrompt(context: context, tools: [], nativeToolCalling: true)
        #expect(prompt.contains("关于主人"))
        #expect(prompt.contains("名字"))
        #expect(prompt.contains("小明"))
        #expect(prompt.contains("可用技能"))
        #expect(prompt.contains("夜跑歌单"))
    }

    @Test("记忆与技能注入有上下文上限，剩余内容按需查询")
    func memoryAndSkillContextIsBounded() {
        let memories = (0..<40).map { index in
            AgentMemoryEntry(
                key: "无关记忆\(index)",
                value: "内容\(index)",
                updatedAt: Date(timeIntervalSince1970: TimeInterval(index))
            )
        }
        let skills = (0..<20).map { index in
            AgentSkillEntry(
                name: "技能\(index)",
                instructions: "执行步骤 \(index)",
                createdAt: Date(timeIntervalSince1970: TimeInterval(index))
            )
        }
        let prompt = AgentRunner.systemPrompt(
            context: AgentRunner.Context(memories: memories, skills: skills),
            tools: [],
            nativeToolCalling: true
        )
        #expect(prompt.contains("另有 24 条记忆未注入"))
        #expect(prompt.contains("另有 12 个技能未注入"))
        #expect(!prompt.contains("无关记忆0"))
        #expect(prompt.contains("无关记忆39"))
    }

    @Test("无记忆 / 无技能时给出占位文案")
    func emptyMemoryAndSkillPlaceholders() {
        let prompt = AgentRunner.systemPrompt(context: AgentRunner.Context(), tools: [], nativeToolCalling: false)
        // 占位文案跟随 App 语言：zh-Hans 为中文，en 为英文，zh-Hant 为繁体
        let hasMemoryPlaceholder = prompt.contains("还没有记住关于主人的事情")
            || prompt.contains("還沒有記住")
            || prompt.contains("No memories yet")
        let hasSkillPlaceholder = prompt.contains("还没有创建技能")
            || prompt.contains("還沒有創建技能")
            || prompt.contains("No skills yet")
        #expect(hasMemoryPlaceholder, "prompt should contain memory placeholder in any supported language")
        #expect(hasSkillPlaceholder, "prompt should contain skill placeholder in any supported language")
    }
}


@Test("memory_search 按中文问题召回，不要求完整问题是记忆子串")
func memorySearchUnderstandsUnspacedQuery() async {
    let service = MemoryStubSystemService()
    service.memories = [
        AgentMemoryEntry(key: "运动习惯", value: "夜跑时听周杰伦"),
        AgentMemoryEntry(key: "午餐", value: "面条"),
    ]
    let result = await service.searchMemories(query: "帮我找适合夜跑的周杰伦歌曲")
    #expect(result.map(\.key) == ["运动习惯"])
    #expect(await service.searchMemories(query: "   ").isEmpty)
}
