// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.feature.assistant

import androidx.annotation.StringRes
import com.auralis.core.ai.AgentOperationContext
import com.auralis.core.ai.AgentOperationReceipt
import com.auralis.core.ai.AgentToolDescriptor
import com.auralis.core.ai.AgentToolRegistry
import com.auralis.core.ai.AiPrivacyCategory
import com.auralis.core.ai.SideEffectAuthorizationContext
import com.auralis.core.ai.ToolConfirmationPolicy
import com.auralis.core.ai.ToolExecutionFailure
import com.auralis.core.ai.ToolExecutionProfile
import com.auralis.core.ai.ToolSideEffect
import com.auralis.core.data.connector.PlaylistRemoteOperationException
import com.auralis.core.data.graph.AuralisGraph
import com.auralis.core.domain.Album
import com.auralis.core.domain.Artist
import com.auralis.core.domain.FavoriteKind
import com.auralis.core.domain.GlobalId
import com.auralis.core.domain.Playlist
import com.auralis.core.domain.PlaybackState
import com.auralis.core.domain.QueueEntry
import com.auralis.core.domain.QueueEntryId
import com.auralis.core.domain.ServerId
import com.auralis.core.domain.Track
import com.auralis.core.opensubsonic.OpenSubsonicClient
import com.auralis.core.opensubsonic.OpenSubsonicError
import com.auralis.core.opensubsonic.OpenSubsonicException
import com.auralis.core.domain.RecommendationIndexTaxonomy
import com.auralis.core.domain.TagRecommendationRanker
import com.auralis.core.playback.LocalPlaybackHost
import com.auralis.core.playback.PlaybackController
import com.auralis.core.playback.PlaybackNavigationResult
import com.auralis.core.playback.awaitPlaybackController
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import kotlin.math.abs

/**
 * AuralisAgentBridge 的 Android 等价物：把**真实可执行**的 canonical 工具登记进注册表。
 *
 * 原则（与 core:ai `AgentToolRegistry` 一致）：
 * - 每个工具都有真实 executor，直连 graph / 播放控制器 / 歌词 / 歌单协调器；
 * - 没有实现对应能力就不注册（不可调用即不可伪造）；
 * - 写操作由上层授权（consent），删除类工具带 Destructive 二次确认；
 * - 工具结果以结构化 JSON 文本回灌给模型。
 *
 * 工具命名与 Swift canonical 完全一致（见 audit/09-assistant.md §3）。
 */
class AssistantToolHost(
    private val graph: AuralisGraph,
) {
    private val registry = AgentToolRegistry()

    init {
        // The coordinator owns a single host; register the canonical tools at construction so
        // ordinary Assistant turns and capability discovery never run with an empty registry.
        registerTools()
    }

    private suspend fun activeServerId(): ServerId? =
        runCatching { graph.preferences.activeServerIdValue() }
            .getOrNull()
            ?.takeIf { it.isNotBlank() }
            ?.let { ServerId(it) }

    // ------------------------------------------------------------------
    // 引擎就绪（统一入口 awaitPlaybackController：真实启动播放服务并等待可用；
    // 超时抛异常由工具失败路径如实上报模型，不静默丢弃意图）
    // ------------------------------------------------------------------

    private suspend fun requireEngine(): PlaybackController = try {
        awaitPlaybackController(startService = { graph.startPlaybackService() }, timeoutMs = 30_000)
    } catch (timeout: TimeoutCancellationException) {
        currentCoroutineContext().ensureActive()
        throw ToolExecutionFailure("playback", "播放器未能启动，本次操作未执行。")
    }

    private suspend fun AgentOperationContext.playTracks(
        tracks: List<Track>,
        start: Int = 0,
        verifyQueue: Boolean = false,
        summary: String,
    ): AgentOperationReceipt = withContext(Dispatchers.Main.immediate) {
        val controller = requireEngine()
        val entries = tracks.map { QueueEntry.of(it) }
        submitted("播放操作已提交，正在核验目标曲目和播放状态。")
        controller.playQueue(entries, start)
        if (verifyQueue && controller.logicalQueueSnapshot().map { it.id } != entries.map { it.id }) {
            return@withContext AgentOperationReceipt.unknown("实际队列与预期不一致，请先查看当前队列。")
        }
        val receipt = awaitPlayback(controller, entries[start], summary)
        if (verifyQueue && !receipt.confirmed) {
            receipt.copy(summary = "已替换队列（${entries.size} 首）。${receipt.summary}", blocksRepeat = true)
        } else receipt
    }

    private suspend fun awaitPlayback(
        controller: PlaybackController,
        target: QueueEntry,
        summary: String,
        expectedState: PlaybackState? = PlaybackState.Playing,
        positionMs: Long? = null,
    ): AgentOperationReceipt {
        val snapshot = withTimeoutOrNull(if (positionMs != null || expectedState == PlaybackState.Paused) 30_000 else 60_000) {
            controller.playback.first { state ->
                val sameEntry = state.entry?.id == target.id
                val loaded = state.activeMediaEntryId == target.id
                val changedItem = state.activeMediaEntryId != null && !loaded && !sameEntry
                changedItem || (sameEntry && (state.state is PlaybackState.Failed ||
                    (loaded && (expectedState == null || state.state == expectedState) &&
                        (positionMs == null || abs(state.positionMs - positionMs) <= 1_000))))
            }
        }
        return when {
            snapshot == null -> AgentOperationReceipt.unknown("尚未收到目标曲目和播放状态或位置相符的回执。")
            snapshot.entry?.id != target.id -> AgentOperationReceipt.unknown("播放请求已被后续操作取代。")
            snapshot.state is PlaybackState.Failed -> AgentOperationReceipt.failed("播放器报告了该曲目的播放错误。")
            else -> AgentOperationReceipt.confirmed(summary)
        }
    }

    private suspend fun AgentOperationContext.navigate(forward: Boolean): AgentOperationReceipt = withContext(Dispatchers.Main.immediate) {
        val controller = requireEngine()
        val direction = if (forward) "下一首" else "上一首"
        submitted("切歌操作已提交，正在核验播放器状态。")
        when (val result = if (forward) controller.navigateForward() else controller.navigateBackward()) {
            is PlaybackNavigationResult.Selected -> awaitPlayback(controller, result.entry, "已切到$direction")
            is PlaybackNavigationResult.Restarted -> awaitPlayback(controller, result.entry, "已回到当前曲目的开头", null, 0)
            PlaybackNavigationResult.NoTarget -> AgentOperationReceipt.failed("当前没有可切换的$direction。")
            PlaybackNavigationResult.Failed -> AgentOperationReceipt.failed("播放器未能加载$direction。")
            PlaybackNavigationResult.Superseded -> AgentOperationReceipt.unknown("切歌请求已被后续操作取代。")
        }
    }

    private suspend fun AgentOperationContext.queueMutation(
        change: (PlaybackController, MutableList<QueueEntry>) -> String,
    ): AgentOperationReceipt = withContext(Dispatchers.Main.immediate) {
        val controller = requireEngine()
        val expected = controller.logicalQueueSnapshot().toMutableList()
        val summary = change(controller, expected)
        val applied = controller.logicalQueueSnapshot().map { it.id } == expected.map { it.id }
        submitted("队列操作已提交。")
        if (applied) AgentOperationReceipt.confirmed(summary)
        else AgentOperationReceipt.unknown("实际队列与预期不一致，请先查看当前队列。")
    }

    private fun requirePlaylistClient(serverId: ServerId): OpenSubsonicClient =
        graph.registry.client(serverId) ?: throw IllegalArgumentException("目标服务器当前未连接，歌单操作未提交")

    private suspend fun editablePlaylist(id: GlobalId): Playlist =
        graph.catalogRepository.playlist(id)?.takeUnless { it.isReadOnly }
            ?: throw IllegalArgumentException("找不到可编辑的歌单")

    private suspend fun readPlaylist(client: OpenSubsonicClient, id: GlobalId): Playlist? =
        client.playlist(id.remoteId)?.takeIf { it.globalId == id }

    private fun PlaylistRemoteOperationException.isRejection(): Boolean =
        !duringReadBack && when ((cause as? OpenSubsonicException)?.kind) {
            OpenSubsonicError.AuthenticationFailed, OpenSubsonicError.AuthorizationFailed,
            OpenSubsonicError.NotFound, is OpenSubsonicError.InvalidConfiguration -> true
            else -> false
        }

    private suspend fun AgentOperationContext.createVerifiedPlaylist(
        name: String,
        serverId: ServerId,
        tracks: List<String> = emptyList(),
        payload: ((Playlist) -> String)? = null,
    ): AgentOperationReceipt {
        require(name.isNotBlank()) { "歌单名称不能为空" }
        val client = requirePlaylistClient(serverId)
        submitted("创建歌单的操作已提交，正在核验服务器结果。")
        val created = try {
            graph.playlistActions.createPlaylist(name, serverId, tracks)
        } catch (error: PlaylistRemoteOperationException) {
            if (error.isRejection()) return AgentOperationReceipt.failed("服务器拒绝创建歌单。")
            null
        } ?: return AgentOperationReceipt.unknown("未取得可核验的新歌单，请先查询服务器歌单。")
        val actual = readPlaylist(client, created.globalId)
        return if (actual?.name == name && actual.trackIds.map { it.value } == tracks) {
            AgentOperationReceipt.confirmed("已创建歌单「${actual.name}」（${tracks.size} 首）", payload?.invoke(actual))
        } else AgentOperationReceipt.unknown("服务器回读未确认新歌单的名称或曲目，请先查询核验。")
    }

    private suspend fun AgentOperationContext.mutatePlaylist(
        write: suspend () -> Unit,
        verify: suspend () -> Boolean,
        summary: String,
    ): AgentOperationReceipt {
        submitted("歌单操作已提交，正在核验服务器结果。")
        try {
            write()
        } catch (error: PlaylistRemoteOperationException) {
            if (error.isRejection()) return AgentOperationReceipt.failed("服务器拒绝了本次歌单操作。")
        }
        return if (verify()) AgentOperationReceipt.confirmed(summary)
        else AgentOperationReceipt.unknown("服务器回读未确认歌单达到预期状态，请先查询核验。")
    }

    // ------------------------------------------------------------------
    // 参数解析（对齐 Swift 形状：globalID {serverID, remoteID} 等）
    // ------------------------------------------------------------------

    private fun Map<String, JsonElement>.string(key: String): String? =
        this[key]?.jsonPrimitive?.contentOrNull

    private fun Map<String, JsonElement>.int(key: String): Int? =
        this[key]?.jsonPrimitive?.contentOrNull?.toIntOrNull()

    private fun Map<String, JsonElement>.double(key: String): Double? =
        this[key]?.jsonPrimitive?.contentOrNull?.toDoubleOrNull()

    /** globalID 参数（接受 serverID/remoteID 或 serverId/remoteId 两种大小写）。 */
    private fun Map<String, JsonElement>.globalId(key: String = "globalID"): GlobalId {
        val node = this[key] ?: throw IllegalArgumentException("缺少参数 $key")
        val obj = node.jsonObject
        val server = obj["serverID"]?.jsonPrimitive?.contentOrNull
            ?: obj["serverId"]?.jsonPrimitive?.contentOrNull
            ?: throw IllegalArgumentException("globalID 缺少 serverID")
        val remote = obj["remoteID"]?.jsonPrimitive?.contentOrNull
            ?: obj["remoteId"]?.jsonPrimitive?.contentOrNull
            ?: throw IllegalArgumentException("globalID 缺少 remoteID")
        return GlobalId(ServerId(server), remote)
    }

    /** trackGIDs 数组条目：对象 {serverID,remoteID} 或 "server:remote" 字符串。 */
    private fun Map<String, JsonElement>.globalIdList(key: String): List<GlobalId> {
        val array = this[key]?.jsonArray ?: return emptyList()
        return array.map { el ->
            val obj = el.jsonObject
            val server = obj["serverID"]?.jsonPrimitive?.contentOrNull
                ?: obj["serverId"]?.jsonPrimitive?.contentOrNull
            val remote = obj["remoteID"]?.jsonPrimitive?.contentOrNull
                ?: obj["remoteId"]?.jsonPrimitive?.contentOrNull
            if (server != null && remote != null) {
                GlobalId(ServerId(server), remote)
            } else {
                GlobalId.parse(el.jsonPrimitive.content)
            }
        }
    }

    private fun intList(key: String, args: Map<String, JsonElement>): List<Int> =
        args[key]?.jsonArray?.mapNotNull { it.jsonPrimitive.contentOrNull?.toIntOrNull() } ?: emptyList()

    // ------------------------------------------------------------------
    // 汇总 JSON（结构化回灌给模型）
    // ------------------------------------------------------------------

    private fun trackSummaries(tracks: List<Track>, limit: Int): JsonObject = buildJsonObject {
        put("count", tracks.size)
        putJsonArray("items") {
            tracks.take(limit).forEach { t ->
                addJsonObject {
                    put("title", t.title)
                    put("artist", t.artistName)
                    put("album", t.albumTitle)
                    put("durationSeconds", t.durationSeconds)
                    putJsonObject("globalID") {
                        put("serverID", t.serverId.value)
                        put("remoteID", t.id.value)
                    }
                }
            }
        }
        if (tracks.size > limit) put("truncated", true)
    }

    private fun albumSummaries(albums: List<Album>, limit: Int): JsonObject = buildJsonObject {
        put("count", albums.size)
        putJsonArray("items") {
            albums.take(limit).forEach { a ->
                addJsonObject {
                    put("title", a.title)
                    put("artist", a.artistName)
                    put("year", a.year ?: 0)
                    putJsonObject("globalID") {
                        put("serverID", a.serverId.value)
                        put("remoteID", a.id.value)
                    }
                }
            }
        }
    }

    private fun artistSummaries(artists: List<Artist>, limit: Int): JsonObject = buildJsonObject {
        put("count", artists.size)
        putJsonArray("items") {
            artists.take(limit).forEach { a ->
                addJsonObject {
                    put("name", a.name)
                    put("albumCount", a.albumCount)
                    putJsonObject("globalID") {
                        put("serverID", a.serverId.value)
                        put("remoteID", a.id.value)
                    }
                }
            }
        }
    }

    private fun playlistSummaries(playlists: List<Playlist>, limit: Int): JsonObject = buildJsonObject {
        put("count", playlists.size)
        putJsonArray("items") {
            playlists.take(limit).forEach { p ->
                addJsonObject {
                    put("name", p.name)
                    put("trackCount", p.trackIds.size)
                    putJsonObject("globalID") {
                        put("serverID", p.serverId.value)
                        put("remoteID", p.id.value)
                    }
                }
            }
        }
    }

    // ------------------------------------------------------------------
    // 工具注册
    // ------------------------------------------------------------------

    fun registerTools() {
        // ================= ReadOnly =================
        ro("capabilities_get", "返回当前可调用的全部工具及其用途分类。", emptyParams()) { _ ->
            buildJsonObject {
                putJsonArray("tools") {
                    registry.descriptors().forEach { d ->
                        addJsonObject {
                            put("name", d.name)
                            put("description", d.description)
                            put("sideEffect", d.sideEffect.name)
                        }
                    }
                }
            }.toString()
        }

        ro("tool_search", "按关键词在工具目录中查找可用工具（含完整参数说明）。", """{"properties":{"query":{"type":"string","description":"关键词"}},"required":["query"],"type":"object"}""") { args ->
            val query = args.string("query") ?: ""
            buildJsonObject {
                putJsonArray("matches") {
                    registry.descriptors()
                        .filter { query.isBlank() || it.name.contains(query, true) || it.description.contains(query, true) }
                        .take(20)
                        .forEach { d ->
                            addJsonObject {
                                put("name", d.name)
                                put("description", d.description)
                            }
                        }
                }
            }.toString()
        }

        ro("library_index_status", "返回当前服务器的 Recommendation Index 覆盖状态；建立索引请直接说“建立推荐索引”。", emptyParams()) {
            val serverId = activeServerId() ?: throw IllegalArgumentException("没有已连接的服务器")
            val status = graph.recommendationIndex.status(serverId)
            buildJsonObject {
                put("ok", true)
                put("serverID", serverId.value)
                put("rulesVersion", status.rulesVersion)
                put("totalTracks", status.totalTracks)
                put("indexedTracks", status.indexedTracks)
                put("pendingTracks", status.pendingTracks)
            }.toString()
        }

        ro(
            "recommendation_category_tracks",
            "从已建立的本地 Recommendation Index 按固定分类返回歌曲；结果按分类置信度和标题稳定排序。",
            """{"properties":{"dimension":{"type":"string"},"tagID":{"type":"string"},"limit":{"type":"integer"}},"required":["dimension","tagID"],"type":"object"}""",
        ) { args ->
            val serverId = activeServerId() ?: throw IllegalArgumentException("没有已连接的服务器")
            val dimension = args.string("dimension")?.trim().orEmpty()
            val tagId = args.string("tagID")?.trim().orEmpty()
            if (dimension.isBlank() || tagId.isBlank()) throw IllegalArgumentException("dimension 和 tagID 不能为空")
            val limit = args.int("limit")?.coerceIn(1, 100) ?: 30
            val tracks = graph.recommendationIndex.tracksForCategory(serverId, dimension, tagId, limit)
            buildJsonObject {
                put("ok", true)
                put("serverID", serverId.value)
                put("category", "$dimension:$tagId")
                put("count", tracks.size)
                put("tracks", trackSummaries(tracks, limit))
            }.toString()
        }

        ro("recommendation_taxonomy_search", "搜索本地固定标签（TagID/名称），请用稳定ID构造多标签推荐。", """{"type":"object","properties":{"query":{"type":"string"},"limit":{"type":"integer"}},"required":["query"]}""") { args ->
            val query = args.string("query")?.trim().orEmpty()
            require(query.isNotEmpty()) { "query 不能为空" }
            buildJsonObject {
                putJsonArray("tags") {
                    RecommendationIndexTaxonomy.search(query, args.int("limit") ?: 12).forEach { tag ->
                            addJsonObject { put("id", tag.id); put("dimension", tag.dimension); put("displayName", tag.displayName) }
                        }
                }
            }.toString()
        }

        ro("recommend_by_tags", "指定本地标签推荐/撞库回退：多维标签与数值范围、置信度评分、录音去重、艺人/专辑多样性。标签未知或候选不足时如实说明，不随机凑数。", TagRecommendationArguments.schema) { args ->
            val serverId = activeServerId() ?: throw IllegalArgumentException("没有已连接的服务器")
            val query = TagRecommendationArguments.query(args, args.int("limit") ?: 20).validated()
            val picks = graph.recommendationIndex.recommendByTags(serverId, query)
            buildJsonObject {
                put("ok", true); put("source", "tag_index"); put("count", picks.size)
                put("shortfall", (query.limit - picks.size).coerceAtLeast(0))
                put("tracks", trackSummaries(picks.map { it.track }, query.limit))
                putJsonArray("matches") { picks.forEach { pick ->
                    addJsonObject {
                        put("trackID", pick.track.globalId.serialized); put("score", pick.score)
                        putJsonArray("matchedTags") { pick.matchedTags.forEach { add(kotlinx.serialization.json.JsonPrimitive(it)) } }
                    }
                } }
                put("hint", "分类是元数据推断，非音频实测；候选不足不会自动放宽硬约束。")
            }.toString()
        }

        ro(
            "recommendation_ground_candidates",
            "默认开放语义推荐：模型过采样生成title+artist候选，同时传意图preferTags；撞库不足自动按标签补足。includeTags/excludeTags/numericRanges在两阶段均为硬约束。用户指定标签推荐时直接用recommend_by_tags。",
            TagRecommendationArguments.collisionSchema("""{"properties":{"candidates":{"type":"array","minItems":1,"maxItems":200,"items":{"type":"object","properties":{"title":{"type":"string","minLength":1},"artist":{"type":"string"},"album":{"type":"string"}},"required":["title"],"additionalProperties":false}},"targetCount":{"type":"integer","minimum":1,"maximum":100},"maxPerArtist":{"type":"integer","minimum":1,"maximum":10}},"required":["candidates"],"type":"object"}"""),
        ) { args ->
            val serverId = activeServerId() ?: throw IllegalArgumentException("没有已连接的服务器")
            val candidates = args["candidates"]?.jsonArray?.mapNotNull { node ->
                val obj = runCatching { node.jsonObject }.getOrNull() ?: return@mapNotNull null
                val title = obj["title"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                if (title.isBlank()) return@mapNotNull null
                SemanticRecommendationCandidate(
                    title = title,
                    artist = obj["artist"]?.jsonPrimitive?.contentOrNull,
                    album = obj["album"]?.jsonPrimitive?.contentOrNull,
                )
            }.orEmpty()
            if (candidates.isEmpty()) throw IllegalArgumentException("candidates 至少需要一首有效候选")
            val targetCount = args.int("targetCount")?.coerceIn(1, 100) ?: 20
            val maxPerArtist = args.int("maxPerArtist")?.coerceIn(1, 10) ?: 2
            var tagQuery = TagRecommendationArguments.query(args, targetCount)
            if (tagQuery.hasIntent || tagQuery.hasHardTagConditions) tagQuery = tagQuery.validated()
            var allTracks = graph.catalogRepository.observeTracks(serverId).first().filterNot { it.globalId.serialized in tagQuery.excludedTrackIds }
            if (tagQuery.hasHardTagConditions) {
                val allowed = graph.recommendationIndex.recommendationCandidates(serverId, tagQuery.minimumConfidence)
                    .filter { TagRecommendationRanker.satisfiesHardConstraints(it, tagQuery) }.map { it.track.globalId }.toSet()
                allTracks = allTracks.filter { it.globalId in allowed }
            }
            val disliked = graph.catalogRepository.dislikedIds(serverId)
            val matched = SemanticCollisionMatcher.match(
                candidates = candidates,
                tracks = allTracks,
                disliked = disliked,
                targetCount = targetCount,
                maxPerArtist = maxPerArtist,
            )
            val grounded = TagRecommendationRanker.applyDiversityLimits(matched, tagQuery)
            val supplemented = if (grounded.size < targetCount && tagQuery.hasIntent)
                graph.recommendationIndex.recommendByTags(serverId, tagQuery.copy(limit = targetCount - grounded.size), grounded) else emptyList()
            val finalTracks = grounded + supplemented.map { it.track }
            buildJsonObject {
                put("ok", true)
                put("generatedCount", candidates.size)
                put("matchedCount", grounded.size)
                put("targetCount", targetCount)
                put("tagSupplementedCount", supplemented.size)
                put("returnedCount", finalTracks.size)
                put("fallbackNeeded", finalTracks.size < targetCount)
                put("tracks", trackSummaries(finalTracks, targetCount))
                if (finalTracks.size < targetCount) {
                    put("fallbackHint", "推荐不足：用 recommend_by_tags 明确多维意图，排除已展示ID；不要随机补足或放宽硬约束。")
                }
            }.toString()
        }

        ro("searchTracks", "在本地音乐库中按名称搜索歌曲（返回结构化列表；无结果显示，可再用 server_search 在线搜索）。", """{"properties":{"q":{"type":"string"},"limit":{"type":"integer"}},"required":["q"],"type":"object"}""") { args ->
            val q = args.string("q") ?: ""
            val limit = args.int("limit")?.coerceIn(1, 50) ?: 20
            val results = graph.catalogRepository.search(activeServerId(), q, limit.coerceAtLeast(20))
            buildJsonObject {
                put("ok", true)
                put("kind", "searchTracks")
                put("query", q)
                put("tracks", trackSummaries(results.songs, limit))
                if (results.songs.isEmpty()) put("hint", "本地目录无匹配；可调用 server_search 到服务器在线搜索")
            }.toString()
        }

        ro("searchAlbums", "在本地音乐库中按名称搜索专辑（返回结构化列表）。", """{"properties":{"q":{"type":"string"},"limit":{"type":"integer"}},"required":["q"],"type":"object"}""") { args ->
            val q = args.string("q") ?: ""
            val limit = args.int("limit")?.coerceIn(1, 30) ?: 15
            val results = graph.catalogRepository.search(activeServerId(), q, limit.coerceAtLeast(20))
            buildJsonObject {
                put("ok", true)
                put("kind", "searchAlbums")
                put("query", q)
                put("albums", albumSummaries(results.albums, limit))
            }.toString()
        }

        ro("searchArtists", "在本地音乐库中按名称搜索艺人（返回结构化列表）。", """{"properties":{"q":{"type":"string"},"limit":{"type":"integer"}},"required":["q"],"type":"object"}""") { args ->
            val q = args.string("q") ?: ""
            val limit = args.int("limit")?.coerceIn(1, 30) ?: 15
            val results = graph.catalogRepository.search(activeServerId(), q, limit.coerceAtLeast(20))
            buildJsonObject {
                put("ok", true)
                put("kind", "searchArtists")
                put("query", q)
                put("artists", artistSummaries(results.artists, limit))
            }.toString()
        }

        ro("getTrack", "按全局 ID 查询单首歌曲的完整元数据。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""", category = AiPrivacyCategory.FavoritesAndRatings) { args ->
            val gid = args.globalId()
            val t = graph.catalogRepository.track(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该歌曲（可能未同步该服务器）")
            buildJsonObject {
                put("ok", true)
                put("track", trackSummaries(listOf(t), 1)["items"]?.jsonArray?.first()?.jsonObject
                    ?: buildJsonObject { })
                put("isFavorite", t.isFavorite)
                put("rating", t.rating ?: 0)
            }.toString()
        }

        ro("getAlbum", "按全局 ID 查询专辑与曲目。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""") { args ->
            val gid = args.globalId()
            val album = graph.catalogRepository.album(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该专辑")
            val tracks = graph.catalogRepository.albumTracks(album.globalId)
            buildJsonObject {
                put("ok", true)
                put("title", album.title)
                put("artist", album.artistName)
                put("albumTracks", trackSummaries(tracks, 200))
            }.toString()
        }

        ro("getArtist", "按全局 ID 查询艺人及其主要专辑。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""") { args ->
            val gid = args.globalId()
            val artist = graph.catalogRepository.artist(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该艺人")
            val albums = graph.catalogRepository.artistAlbums(artist.globalId)
            val tracks = graph.catalogRepository.artistTracks(artist.globalId)
            buildJsonObject {
                put("ok", true)
                put("name", artist.name)
                put("albums", albumSummaries(albums, 50))
                put("topTracks", trackSummaries(tracks, 20))
            }.toString()
        }

        ro("listPlaylists", "列出所有歌单。", emptyParams()) {
            val serverId = activeServerId()
            val all = graph.catalogRepository.observePlaylists(serverId).first()
            buildJsonObject {
                put("ok", true)
                put("playlists", playlistSummaries(all, 100))
            }.toString()
        }

        ro("getPlaylist", "按全局 ID 查询歌单详情与曲目。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""") { args ->
            val gid = args.globalId()
            val playlist = graph.catalogRepository.playlist(gid)
                ?: throw IllegalArgumentException("找不到该歌单")
            val tracks = graph.catalogRepository.playlistTracks(playlist.globalId)
            buildJsonObject {
                put("ok", true)
                put("name", playlist.name)
                put("playlistTracks", trackSummaries(tracks, 300))
            }.toString()
        }

        ro("getFavorites", "列出收藏的歌曲。", """{"properties":{"limit":{"type":"integer"}},"type":"object"}""", category = AiPrivacyCategory.FavoritesAndRatings) { args ->
            val limit = args.int("limit")?.coerceIn(1, 100) ?: 50
            val tracks = graph.catalogRepository.favoriteTracks(activeServerId())
            buildJsonObject {
                put("ok", true)
                put("tracks", trackSummaries(tracks, limit))
            }.toString()
        }

        ro("getCurrentTrack", "返回当前正在播放的歌曲。", emptyParams()) {
            val snapshot = LocalPlaybackHost.controller().playback.value
            if (snapshot.track == null) {
                buildJsonObject { put("ok", false); put("message", "当前没有播放内容") }.toString()
            } else {
                buildJsonObject {
                    put("ok", true)
                    put("currentTrack", trackSummaries(listOf(snapshot.track!!), 1)["items"]!!.jsonArray.first().jsonObject)
                    put("positionSeconds", snapshot.positionMs / 1000)
                    put("isPlaying", snapshot.state is com.auralis.core.domain.PlaybackState.Playing)
                }.toString()
            }
        }

        ro("getCurrentQueue", "返回当前播放队列（entryID 用于 queue_remove）。", emptyParams(), category = AiPrivacyCategory.PlaybackHistory) {
            val queue = LocalPlaybackHost.controller().queue.value
            buildJsonObject {
                put("ok", true)
                put("count", queue.entries.size)
                put("totalCount", queue.totalCount)
                putJsonArray("entries") {
                    queue.entries.forEach { e ->
                        addJsonObject {
                            put("entryID", e.id.value)
                            put("title", e.track.title)
                            put("artist", e.track.artistName)
                            putJsonObject("globalID") {
                                put("serverID", e.track.serverId.value)
                                put("remoteID", e.track.id.value)
                            }
                        }
                    }
                }
            }.toString()
        }

        // ---- R4：「由此继续播放」链路（对齐 Swift AgentToolkit 同名工具）----

        ro("library_get_similar_songs", "以指定歌曲为种子，从服务器查找相似歌曲（OpenSubsonic getSimilarSongs2），去重并排除不喜欢的曲目，供生成相似队列。", """{"properties":{"globalID":{"type":"object","description":"种子歌曲"},"count":{"type":"integer","description":"期望返回数量，默认 20"}},"required":["globalID"],"type":"object"}""", executionProfile = ToolExecutionProfile.NetworkRead) { args ->
            val gid = args.globalId()
            val seed = graph.catalogRepository.track(gid)
                ?: throw IllegalArgumentException("本地目录中找不到种子歌曲（可能未同步该服务器）")
            val target = args.int("count")?.coerceIn(1, 60) ?: 20
            val disliked = graph.catalogRepository.dislikedIds(gid.serverId)
            val similar = graph.similarSongs(gid.serverId, gid.remoteId, count = 60)
                .filter { it.globalId != gid && it.globalId !in disliked }
                .distinctBy { it.id.value }
                .take(target)
            buildJsonObject {
                put("ok", true)
                put("seed", "${seed.title} — ${seed.artistName}")
                put("requested", target)
                put("returned", similar.size)
                put("tracks", trackSummaries(similar, target))
                if (similar.isEmpty()) put("hint", "服务器没有返回相似歌曲；可改用 searchTracks/playAlbum 兜底")
            }.toString()
        }

        operation("queue_replace", "用给定歌曲列表替换当前播放队列并开始播放（只调用一次即完成整个替换；列表顺序即播放顺序）。", """{"properties":{"globalIDs":{"type":"array","items":{"type":"object"},"description":"目标队列歌曲 globalID（顺序即播放顺序）"},"startIndex":{"type":"integer","description":"从第几首开始播放，默认 0"}},"required":["globalIDs"],"type":"object"}""") { args ->
            val gids = args.globalIdList("globalIDs")
            if (gids.isEmpty()) throw IllegalArgumentException("globalIDs 不能为空")
            val tracks = gids.map { gid ->
                graph.catalogRepository.track(gid)
                    ?: throw IllegalArgumentException("本地目录中找不到 ${gid.serialized}（可能未同步该服务器）")
            }
            val start = (args.int("startIndex") ?: 0).coerceIn(0, tracks.lastIndex)
            playTracks(tracks, start, verifyQueue = true, summary = "已替换队列并开始播放（${tracks.size} 首）")
        }

        operation(
            "recommendation_create_playlist",
            "将本地 Recommendation Index 的一个固定分类按置信度排序生成远端歌单。",
            """{"properties":{"name":{"type":"string"},"dimension":{"type":"string"},"tagID":{"type":"string"},"limit":{"type":"integer"}},"required":["name","dimension","tagID"],"type":"object"}""",
            executionProfile = ToolExecutionProfile.Workflow,
        ) { args ->
            val serverId = activeServerId() ?: throw IllegalArgumentException("没有已连接的服务器")
            val name = args.string("name")?.trim().orEmpty()
            val dimension = args.string("dimension")?.trim().orEmpty()
            val tagId = args.string("tagID")?.trim().orEmpty()
            if (name.isBlank() || dimension.isBlank() || tagId.isBlank()) {
                throw IllegalArgumentException("name、dimension 和 tagID 不能为空")
            }
            val limit = args.int("limit")?.coerceIn(1, 200) ?: 50
            val tracks = graph.recommendationIndex.tracksForCategory(serverId, dimension, tagId, limit)
            if (tracks.isEmpty()) throw IllegalArgumentException("该推荐分类没有可用歌曲")
            createVerifiedPlaylist(name, serverId, tracks.map { it.id.value }) { playlist ->
                buildJsonObject {
                    put("ok", true)
                    put("name", playlist.name)
                    put("trackCount", tracks.size)
                    putJsonObject("globalID") {
                        put("serverID", playlist.serverId.value)
                        put("remoteID", playlist.id.value)
                    }
                }.toString()
            }
        }

        ro("server_list", "列出已连接的服务器。", emptyParams()) {
            val servers = graph.catalogRepository.servers()
            val activeId = activeServerId()?.value
            buildJsonObject {
                put("ok", true)
                putJsonArray("servers") {
                    servers.forEach { s ->
                        addJsonObject {
                            put("name", s.displayName)
                            put("serverID", s.id.value)
                            put("active", s.id.value == activeId)
                        }
                    }
                }
            }.toString()
        }

        ro("server_search", "在服务器在线搜索歌曲（OpenSubsonic search3，仅返回歌曲；本地无结果时作为兜底）。", """{"properties":{"q":{"type":"string"},"serverID":{"type":"string"},"limit":{"type":"integer"}},"required":["q"],"type":"object"}""", executionProfile = ToolExecutionProfile.NetworkRead) { args ->
            val q = args.string("q") ?: throw IllegalArgumentException("缺少 q")
            val serverId = args.string("serverID")?.let { ServerId(it) } ?: activeServerId()
                ?: throw IllegalArgumentException("没有已连接的服务器")
            val limit = args.int("limit")?.coerceIn(1, 50) ?: 15
            val tracks = graph.serverSearch(serverId, q, limit)
            buildJsonObject {
                put("ok", true)
                put("kind", "server_search")
                put("query", q)
                put("tracks", trackSummaries(tracks, limit))
            }.toString()
        }

        ro("lyrics_get", "获取某首歌曲的歌词。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""", category = AiPrivacyCategory.Lyrics, executionProfile = ToolExecutionProfile.NetworkRead) { args ->
            val gid = args.globalId()
            val track = graph.catalogRepository.track(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该歌曲")
            val doc = graph.lyricsService.lyricsFor(track)
            if (doc == null || doc.lines.isEmpty()) {
                buildJsonObject { put("ok", false); put("message", "没有可用歌词") }.toString()
            } else {
                buildJsonObject {
                    put("ok", true)
                    put("synced", doc.isSynced)
                    put("language", doc.language ?: "")
                    put("lineCount", doc.lines.size)
                    putJsonArray("preview") {
                        doc.lines.take(6).forEach { l -> addJsonObject { put("text", l.text) } }
                    }
                }.toString()
            }
        }

        ro("library_get_summary", "返回本地音乐库概况（歌曲/专辑/艺人/歌单数量）。", emptyParams()) {
            val serverId = activeServerId()
            val stats = serverId?.let { runCatching { graph.catalogRepository.stats(it) }.getOrNull() }
            buildJsonObject {
                put("ok", true)
                put("serverConnected", serverId != null)
                if (stats != null) {
                    put("trackCount", stats.trackCount)
                    put("albumCount", stats.albumCount)
                    put("artistCount", stats.artistCount)
                    put("playlistCount", stats.playlistCount)
                }
            }.toString()
        }

        // ================= Write（reversible；授权由 consent 门控制） =================

        operation("playTrack", "立即播放指定歌曲。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""", executionProfile = ToolExecutionProfile.NetworkRead) { args ->
            val gid = args.globalId()
            val track = graph.catalogRepository.track(gid)
                ?: graph.registry.client(gid.serverId)?.song(gid.remoteId)
                ?: return@operation AgentOperationReceipt.failed("本地和目标服务器都未找到可播放的歌曲")
            playTracks(listOf(track), summary = "已开始播放《${track.title}》")
        }

        operation("playAlbum", "按顺序播放整个专辑。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""") { args ->
            val gid = args.globalId()
            val album = graph.catalogRepository.album(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该专辑")
            val tracks = graph.catalogRepository.albumTracks(album.globalId)
            if (tracks.isEmpty()) throw IllegalArgumentException("专辑没有可播放的曲目")
            playTracks(tracks, summary = "已开始播放专辑《${album.title}》（${tracks.size} 首）")
        }

        operation("playPlaylist", "播放整个歌单。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""") { args ->
            val gid = args.globalId()
            val playlist = graph.catalogRepository.playlist(gid)
                ?: throw IllegalArgumentException("找不到该歌单")
            val tracks = graph.catalogRepository.playlistTracks(playlist.globalId)
            if (tracks.isEmpty()) throw IllegalArgumentException("歌单没有可播放的曲目")
            playTracks(tracks, summary = "已开始播放歌单「${playlist.name}」（${tracks.size} 首）")
        }

        operation("addToQueue", "把歌曲追加到播放队列末尾（不打断当前播放）。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""") { args ->
            val gid = args.globalId()
            val track = graph.catalogRepository.track(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该歌曲")
            queueMutation { controller, expected ->
                val entry = QueueEntry.of(track)
                expected.add(entry)
                controller.appendToQueue(listOf(entry))
                "已把《${track.title}》加入队列"
            }
        }

        operation("playNext", "把歌曲插到当前播放之后（下一首播放）。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""") { args ->
            val gid = args.globalId()
            val track = graph.catalogRepository.track(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该歌曲")
            queueMutation { controller, expected ->
                val entry = QueueEntry.of(track)
                val index = ((controller.queue.value.currentLogicalIndex ?: -1) + 1).coerceIn(0, expected.size)
                expected.add(index, entry)
                controller.insertNext(listOf(entry))
                "已把《${track.title}》插入待播队列"
            }
        }

        operation("pause", "暂停当前播放。", emptyParams()) {
            withContext(Dispatchers.Main.immediate) {
                val controller = requireEngine()
                val snapshot = controller.playback.value
                val entry = snapshot.entry?.takeIf { it.id == snapshot.activeMediaEntryId }
                    ?: return@withContext AgentOperationReceipt.failed("当前没有可暂停的播放")
                if (snapshot.state == PlaybackState.Paused) return@withContext AgentOperationReceipt.confirmed("当前已暂停")
                submitted("暂停操作已提交，正在核验播放器状态。")
                controller.pause()
                awaitPlayback(controller, entry, "已暂停", PlaybackState.Paused)
            }
        }

        operation("resume", "继续播放。", emptyParams()) {
            withContext(Dispatchers.Main.immediate) {
                val controller = requireEngine()
                val snapshot = controller.playback.value
                val entry = snapshot.entry ?: return@withContext AgentOperationReceipt.failed("当前没有可继续播放的歌曲")
                if (snapshot.state == PlaybackState.Playing && snapshot.activeMediaEntryId == entry.id) {
                    return@withContext AgentOperationReceipt.confirmed("当前已在播放")
                }
                submitted("继续播放的操作已提交，正在核验播放器状态。")
                if (snapshot.state is PlaybackState.Failed || snapshot.activeMediaEntryId == null) controller.playOccurrence(entry.id)
                else controller.resume()
                awaitPlayback(controller, entry, "已继续播放")
            }
        }

        operation("seek", "跳转到指定秒数。", """{"properties":{"positionSeconds":{"type":"number"}},"required":["positionSeconds"],"type":"object"}""") { args ->
            val seconds = args.double("positionSeconds") ?: throw IllegalArgumentException("缺少 positionSeconds")
            withContext(Dispatchers.Main.immediate) {
                val controller = requireEngine()
                val snapshot = controller.playback.value
                val entry = snapshot.entry?.takeIf { it.id == snapshot.activeMediaEntryId }
                    ?: return@withContext AgentOperationReceipt.failed("当前没有可定位的播放")
                val end = snapshot.durationMs.takeIf { it > 0 } ?: Long.MAX_VALUE
                val target = (seconds * 1000).toLong().coerceIn(0, end)
                submitted("定位操作已提交，正在核验播放位置。")
                controller.seekTo(target)
                awaitPlayback(controller, entry, "已定位到 ${target / 1000} 秒", null, target)
            }
        }

        operation("next", "播放下一首。", emptyParams()) { navigate(forward = true) }
        operation("previous", "播放上一首。", emptyParams()) { navigate(forward = false) }

        write("likeTrack", "收藏指定歌曲。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""", category = AiPrivacyCategory.FavoritesAndRatings, executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val gid = args.globalId()
            val track = graph.catalogRepository.track(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该歌曲")
            val already = graph.catalogRepository.isFavorite(track.globalId, FavoriteKind.Track)
            if (already) "《${track.title}》已在收藏中" else {
                graph.libraryActions.setTrackFavorite(track, true)
                "已收藏《${track.title}》"
            }
        }

        write("unlikeTrack", "取消收藏指定歌曲。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""", category = AiPrivacyCategory.FavoritesAndRatings, executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val gid = args.globalId()
            val track = graph.catalogRepository.track(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该歌曲")
            val already = graph.catalogRepository.isFavorite(track.globalId, FavoriteKind.Track)
            if (!already) "《${track.title}》本就不在收藏中" else {
                graph.libraryActions.setTrackFavorite(track, false)
                "已取消收藏《${track.title}》"
            }
        }

        write("favoriteAlbum", "收藏指定专辑。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""", executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val gid = args.globalId()
            val album = graph.catalogRepository.album(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该专辑")
            val already = graph.catalogRepository.isFavorite(album.globalId, FavoriteKind.Album)
            if (already) "专辑《${album.title}》已在收藏中" else {
                val ok = graph.libraryActions.toggleAlbumFavorite(album)
                if (!ok) throw IllegalArgumentException("服务器操作失败，请稍后重试")
                "已收藏专辑《${album.title}》"
            }
        }

        write("unfavoriteAlbum", "取消收藏指定专辑。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""", executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val gid = args.globalId()
            val album = graph.catalogRepository.album(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该专辑")
            val already = graph.catalogRepository.isFavorite(album.globalId, FavoriteKind.Album)
            if (!already) "专辑《${album.title}》本就不在收藏中" else {
                val ok = graph.libraryActions.toggleAlbumFavorite(album)
                if (!ok) throw IllegalArgumentException("服务器操作失败，请稍后重试")
                "已取消收藏专辑《${album.title}》"
            }
        }

        write("setRating", "给歌曲评分（1-5 星）。", """{"properties":{"globalID":{"type":"object"},"rating":{"type":"integer"}},"required":["globalID","rating"],"type":"object"}""", category = AiPrivacyCategory.FavoritesAndRatings, executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val gid = args.globalId()
            val rating = args.int("rating") ?: throw IllegalArgumentException("缺少 rating")
            if (rating !in 1..5) throw IllegalArgumentException("rating 必须在 1-5")
            val track = graph.catalogRepository.track(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该歌曲")
            graph.libraryActions.setRating(track, rating)
            "已把《${track.title}》评为 $rating 星"
        }

        write("clearRating", "清除歌曲评分。", """{"properties":{"globalID":{"type":"object"}},"required":["globalID"],"type":"object"}""", category = AiPrivacyCategory.FavoritesAndRatings, executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val gid = args.globalId()
            val track = graph.catalogRepository.track(gid)
                ?: throw IllegalArgumentException("本地目录中找不到该歌曲")
            graph.libraryActions.setRating(track, null)
            "已清除《${track.title}》的评分"
        }

        operation("createPlaylist", "新建歌单。", """{"properties":{"name":{"type":"string"},"serverID":{"type":"string"}},"required":["name"],"type":"object"}""", executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val name = args.string("name") ?: throw IllegalArgumentException("缺少 name")
            val serverId = args.string("serverID")?.let { ServerId(it) } ?: activeServerId()
                ?: throw IllegalArgumentException("没有已连接的服务器，无法创建歌单")
            createVerifiedPlaylist(name.trim(), serverId)
        }

        operation("renamePlaylist", "重命名歌单。", """{"properties":{"playlistGID":{"type":"object"},"name":{"type":"string"}},"required":["playlistGID","name"],"type":"object"}""", executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val gid = args.globalId("playlistGID")
            val name = args.string("name")?.trim().orEmpty()
            require(name.isNotEmpty()) { "歌单名称不能为空" }
            val playlist = editablePlaylist(gid)
            val client = requirePlaylistClient(playlist.serverId)
            val before = readPlaylist(client, gid)?.takeUnless { it.isReadOnly }
                ?: return@operation AgentOperationReceipt.failed("无法读取服务器上的可编辑歌单，操作未提交。")
            if (before.name == name) return@operation AgentOperationReceipt.confirmed("歌单当前名称已是「$name」")
            mutatePlaylist(
                write = { graph.playlistActions.rename(before, name) },
                verify = { readPlaylist(client, gid)?.name == name },
                summary = "已重命名为「$name」",
            )
        }

        operation("addTracksToPlaylist", "把歌曲加入歌单。", """{"properties":{"playlistGID":{"type":"object"},"trackGIDs":{"type":"array","items":{"type":"object"}}},"required":["playlistGID","trackGIDs"],"type":"object"}""", executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val gid = args.globalId("playlistGID")
            val trackGids = args.globalIdList("trackGIDs")
            if (trackGids.isEmpty()) throw IllegalArgumentException("trackGIDs 为空")
            val playlist = editablePlaylist(gid)
            val tracks = trackGids.map { t ->
                val track = graph.catalogRepository.track(t)
                    ?: throw IllegalArgumentException("找不到歌曲 ${t.serialized}（未同步？）")
                if (track.serverId.value != playlist.serverId.value) {
                    throw IllegalArgumentException("歌曲与歌单不在同一服务器，已拒绝执行")
                }
                track
            }
            val client = requirePlaylistClient(playlist.serverId)
            val before = readPlaylist(client, gid)?.takeUnless { it.isReadOnly }
                ?: return@operation AgentOperationReceipt.failed("无法读取服务器上的可编辑歌单，操作未提交。")
            val expected = before.trackIds + tracks.map { it.id }
            mutatePlaylist(
                write = { graph.playlistActions.addTracks(before, tracks) },
                verify = { readPlaylist(client, gid)?.trackIds == expected },
                summary = "已把 ${tracks.size} 首歌曲加入歌单「${before.name}」",
            )
        }

        operation("removeTracksFromPlaylist", "从歌单移除指定下标的歌曲（indices 从 0 开始）。", """{"properties":{"playlistGID":{"type":"object"},"indices":{"type":"array","items":{"type":"integer"}}},"required":["playlistGID","indices"],"type":"object"}""", executionProfile = ToolExecutionProfile.NetworkWrite) { args ->
            val gid = args.globalId("playlistGID")
            val indices = intList("indices", args).toSet()
            if (indices.isEmpty()) throw IllegalArgumentException("indices 为空")
            val playlist = editablePlaylist(gid)
            val client = requirePlaylistClient(playlist.serverId)
            val before = readPlaylist(client, gid)?.takeUnless { it.isReadOnly }
                ?: return@operation AgentOperationReceipt.failed("无法读取服务器上的可编辑歌单，操作未提交。")
            if (before.trackIds != playlist.trackIds || indices.any { it !in before.trackIds.indices }) {
                return@operation AgentOperationReceipt.failed("歌单下标无效或本地曲目顺序已过期，请刷新歌单后重试。")
            }
            val expected = before.trackIds.filterIndexed { index, _ -> index !in indices }
            mutatePlaylist(
                write = { graph.playlistActions.removeAt(before, indices.sorted()) },
                verify = { readPlaylist(client, gid)?.trackIds == expected },
                summary = "已从歌单移除 ${indices.size} 首歌曲",
            )
        }

        operation("queue_remove", "从播放队列移除指定条目（entryID 见 getCurrentQueue）。", """{"properties":{"entryID":{"type":"string"}},"required":["entryID"],"type":"object"}""") { args ->
            val entryId = args.string("entryID") ?: throw IllegalArgumentException("缺少 entryID")
            queueMutation { controller, expected ->
                val id = QueueEntryId(entryId)
                require(expected.removeAll { it.id == id }) { "播放队列中找不到指定条目，未移除" }
                controller.removeOccurrence(id)
                "已从队列移除该条目"
            }
        }

        operation("queue_save_as_playlist", "把当前播放队列存为歌单。", """{"properties":{"name":{"type":"string"}},"required":["name"],"type":"object"}""", executionProfile = ToolExecutionProfile.Workflow) { args ->
            val name = args.string("name") ?: throw IllegalArgumentException("缺少 name")
            val serverId = activeServerId() ?: throw IllegalArgumentException("没有已连接的服务器")
            val tracks = requireEngine().logicalQueueSnapshot().map { it.track }
            if (tracks.isEmpty()) throw IllegalArgumentException("播放队列为空")
            if (tracks.any { it.serverId.value != serverId.value }) {
                throw IllegalArgumentException("队列混有多个服务器内容，无法整单保存，已拒绝执行")
            }
            createVerifiedPlaylist(name.trim(), serverId, tracks.map { it.id.value })
        }

        // ================= Destructive（逐次确认，绑定 runID） =================

        operation(
            "deletePlaylist", "永久删除歌单（不可恢复）。",
            """{"properties":{"playlistGID":{"type":"object"}},"required":["playlistGID"],"type":"object"}""",
            executionProfile = ToolExecutionProfile.NetworkWrite,
            confirmation = ToolConfirmationPolicy.Destructive,
        ) { args ->
            val gid = args.globalId("playlistGID")
            val playlist = editablePlaylist(gid)
            val client = requirePlaylistClient(playlist.serverId)
            mutatePlaylist(
                write = { graph.playlistActions.delete(playlist) },
                verify = { !client.hasPlaylist(gid.remoteId) },
                summary = "已删除歌单「${playlist.name}」",
            )
        }
    }

    // ------------------------------------------------------------------

    fun registry(): AgentToolRegistry = registry

    /** 操作日志「撤销」：执行逆向工具（仅当该记录可逆；写操作由用户点击触发，视为授权）。 */
    suspend fun undo(record: AssistantActionRecord): String {
        val inverse = INVERSE_TOOL[record.operation]
            ?: throw IllegalArgumentException("该操作不支持撤销")
        val args = kotlinx.serialization.json.Json.parseToJsonElement(record.argumentsJson).jsonObject
        val authorization = SideEffectAuthorizationContext(setOf(inverse))
        return registry.execute(inverse, args, authorization) { true }
    }

    companion object {
        /** 可逆映射：撤销 = 以相同参数执行逆向工具。 */
        val INVERSE_TOOL: Map<String, String> = mapOf(
            "likeTrack" to "unlikeTrack",
            "unlikeTrack" to "likeTrack",
            "favoriteAlbum" to "unfavoriteAlbum",
            "unfavoriteAlbum" to "favoriteAlbum",
        )

        /** 工具显示名（UI 工具行标签 / 操作日志摘要）；未知工具返回 null（调用方回退工具原名）。 */
        @StringRes
        fun toolLabelRes(name: String): Int? = when (name) {
            "playTrack" -> R.string.assistant_tool_play_track
            "playAlbum" -> R.string.assistant_tool_play_album
            "playPlaylist" -> R.string.assistant_tool_play_playlist
            "addToQueue" -> R.string.assistant_tool_add_to_queue
            "playNext" -> R.string.assistant_tool_play_next
            "pause" -> R.string.assistant_tool_pause
            "resume" -> R.string.assistant_tool_resume
            "seek" -> R.string.assistant_tool_seek
            "next" -> R.string.assistant_tool_next
            "previous" -> R.string.assistant_tool_previous
            "likeTrack" -> R.string.assistant_tool_like_track
            "unlikeTrack" -> R.string.assistant_tool_unlike_track
            "favoriteAlbum" -> R.string.assistant_tool_favorite_album
            "unfavoriteAlbum" -> R.string.assistant_tool_unfavorite_album
            "setRating" -> R.string.assistant_tool_set_rating
            "clearRating" -> R.string.assistant_tool_clear_rating
            "createPlaylist" -> R.string.assistant_tool_create_playlist
            "renamePlaylist" -> R.string.assistant_tool_rename_playlist
            "addTracksToPlaylist" -> R.string.assistant_tool_add_to_playlist
            "removeTracksFromPlaylist" -> R.string.assistant_tool_remove_from_playlist
            "deletePlaylist" -> R.string.assistant_tool_delete_playlist
            "queue_remove" -> R.string.assistant_tool_remove_queue_item
            "queue_save_as_playlist" -> R.string.assistant_tool_save_queue_as_playlist
            "library_get_similar_songs" -> R.string.assistant_tool_find_similar
            "recommendation_ground_candidates" -> R.string.assistant_tool_recommendation_category
            "recommend_by_tags", "recommendation_taxonomy_search" -> R.string.assistant_tool_recommendation_category
            "recommendation_category_tracks" -> R.string.assistant_tool_recommendation_category
            "recommendation_create_playlist" -> R.string.assistant_tool_recommendation_playlist
            "queue_replace" -> R.string.assistant_tool_replace_queue
            "server_search" -> R.string.assistant_tool_online_search
            "searchTracks" -> R.string.assistant_tool_search_tracks
            "searchAlbums" -> R.string.assistant_tool_search_albums
            "searchArtists" -> R.string.assistant_tool_search_artists
            "lyrics_get" -> R.string.assistant_tool_get_lyrics
            "getCurrentQueue" -> R.string.assistant_tool_view_queue
            else -> null
        }
    }

    // ------------------------------------------------------------ 注册辅助

    private fun emptyParams(): String? = """{"type":"object","properties":{}}"""

    private fun ro(
        name: String,
        description: String,
        parametersJson: String?,
        category: AiPrivacyCategory? = null,
        executionProfile: ToolExecutionProfile = ToolExecutionProfile.LocalRead,
        executor: suspend (Map<String, JsonElement>) -> String,
    ) {
        registry.register(
            AgentToolDescriptor(name, description, parametersJson, ToolSideEffect.ReadOnly,
                disclosureCategory = category, executionProfile = executionProfile),
            executor,
        )
    }

    private fun write(
        name: String,
        description: String,
        parametersJson: String?,
        category: AiPrivacyCategory? = null,
        executionProfile: ToolExecutionProfile = ToolExecutionProfile.LocalOperation,
        executor: suspend (Map<String, JsonElement>) -> String,
    ) {
        registry.register(
            AgentToolDescriptor(name, description, parametersJson, ToolSideEffect.Write, ToolConfirmationPolicy.None,
                disclosureCategory = category, executionProfile = executionProfile),
            executor,
        )
    }

    private fun operation(
        name: String,
        description: String,
        parametersJson: String?,
        executionProfile: ToolExecutionProfile = ToolExecutionProfile.LocalOperation,
        confirmation: ToolConfirmationPolicy = ToolConfirmationPolicy.None,
        executor: suspend AgentOperationContext.(Map<String, JsonElement>) -> AgentOperationReceipt,
    ) {
        registry.registerOperation(
            AgentToolDescriptor(name, description, parametersJson, ToolSideEffect.Write, confirmation, executionProfile = executionProfile),
            executor,
        )
    }
}
