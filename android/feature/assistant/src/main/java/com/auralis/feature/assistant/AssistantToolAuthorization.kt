// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.feature.assistant

import com.auralis.core.ai.ToolSideEffect

internal data class AssistantToolRequest(
    val expectedSideEffect: ToolSideEffect? = null,
    val operations: Set<String> = emptySet(),
    val completingTools: Set<String> = emptySet(),
)

internal object AssistantToolAuthorization {
    private val instructionalQuestion = Regex("怎么|如何|怎样|是什么|how to|how do|what does")
    private val clauseBoundary = Regex("然后|之后|接着|同时|以及|另外|并且|并(?=播放|加入|添加|收藏|保存|推荐|解释|说明|查询)|[,，。；;]|\\band\\b|\\bthen\\b|after that")
    private val compoundRequest = Regex("分别|、|两次|三次|twice")
    private val requestPrefix = Regex("^(?:(?:请|帮我|给我|替我|please|再)\\s*)+")
    private val readRequest = Regex(
        "正在播放什么|我的收藏|当前队列|播放队列|(?:列出|查看|查找|搜索|查询|推荐|有哪些).*(?:歌曲|专辑|歌单|曲库|音乐库|歌手|歌词)|" +
            "list (?:my )?(?:songs|tracks|playlists)|search (?:my library|for (?:a song|a track))|now playing",
    )

    private val writes = listOf(
        Regex("^(?:播放(?:[2-9]|[1-9][0-9]+|[两二三四五六七八九十百]+)首|放一组|放几首|play (?:[2-9]|[1-9][0-9]+) (?:songs|tracks))") to
            setOf("queue_replace"),
        Regex("^(?:播放(?!队列|列表|状态)|放一首|来一首|play (?!next\\b))") to setOf("playTrack", "playAlbum", "playPlaylist"),
        Regex("^(?:暂停(?:播放)?|pause\\b)") to setOf("pause"),
        Regex("^(?:继续播放|恢复播放|resume\\b)") to setOf("resume"),
        Regex("^(?:切到下一首|下一首|next(?: track)?$)") to setOf("next"),
        Regex("^(?:切到上一首|上一首|previous(?: track)?$)") to setOf("previous"),
        Regex("^(?:跳到|跳转到|seek\\b)") to setOf("seek"),
        Regex("^(?:(?:替换|覆盖).*队列|(?:把|将).*(?:替换|覆盖).*队列|replace .*queue)") to setOf("queue_replace"),
        Regex("^(?:加入.*队列|追加.*队列|(?:把|将).*(?:加入|追加到)(?:播放)?队列|add .*to .*queue)") to setOf("addToQueue"),
        Regex("^(?:设为下一首|插到下一首|(?:把|将).*(?:安排|设为|插入)下一首|play next\\b)") to setOf("playNext"),
        Regex("^(?:从.*队列(?:移除|删除)|移除.*队列|remove .*from .*queue)") to setOf("queue_remove"),
        Regex("^(?:保存.*队列.*歌单|队列.*存为歌单|save .*queue .*playlist)") to setOf("queue_save_as_playlist"),
        Regex("^(?:(?:新建|创建|生成).*歌单|create .*playlist)") to setOf("createPlaylist", "recommendation_create_playlist"),
        Regex("^(?:(?:重命名|改名).*歌单|歌单.*(?:重命名|改名)|rename .*playlist)") to setOf("renamePlaylist"),
        Regex("^(?:(?:删除|删掉).*歌单|delete .*playlist)") to setOf("deletePlaylist"),
        Regex("^(?:(?:添加|加入|放进|放到).*歌单|(?:把|将).*(?:添加到|加入|放进|放到).*歌单|add .*to .*playlist)") to
            setOf("addTracksToPlaylist"),
        Regex("^(?:移除.*歌单|从.*歌单移除|remove .*from .*playlist)") to setOf("removeTracksFromPlaylist"),
        Regex("^(?:收藏|favorite (?:this|the))") to setOf("likeTrack", "favoriteAlbum"),
        Regex("^(?:取消收藏|unfavorite (?:this|the))") to setOf("unlikeTrack", "unfavoriteAlbum"),
        Regex("^(?:给.*(?:评分|打分)|设置评分|rate (?:this|the))") to setOf("setRating"),
        Regex("^(?:清除评分|clear .*rating)") to setOf("clearRating"),
    )

    fun forRequest(text: String): AssistantToolRequest {
        val command = text.trim().lowercase()
        if (instructionalQuestion.containsMatchIn(command)) return AssistantToolRequest()
        val clauses = command.split(clauseBoundary).map(String::trim).filter(String::isNotEmpty)
        val operations = clauses.flatMap { clause ->
            val action = clause.replaceFirst(requestPrefix, "")
            if (action.startsWith("不要") || action.startsWith("别") || action.startsWith("不必") ||
                action.startsWith("do not") || action.startsWith("don't")
            ) {
                emptySet()
            } else {
                writes.firstOrNull { it.first.containsMatchIn(action) }?.second.orEmpty()
            }
        }.toSet()
        if (operations.isNotEmpty()) {
            val isSingleAction = clauses.size == 1 && !compoundRequest.containsMatchIn(command)
            return AssistantToolRequest(ToolSideEffect.Write, operations, operations.takeIf { isSingleAction }.orEmpty())
        }
        val expected = ToolSideEffect.ReadOnly.takeIf { readRequest.containsMatchIn(command) }
        return AssistantToolRequest(expected)
    }
}
