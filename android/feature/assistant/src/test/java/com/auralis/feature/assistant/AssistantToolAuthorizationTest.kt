// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.feature.assistant

import com.auralis.core.ai.ToolSideEffect
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AssistantToolAuthorizationTest {
    @Test fun ordinaryChatAndQuestionsGrantNoWrites() {
        for (request in listOf("晚上好", "怎么删除歌单", "我的收藏有哪些", "不要删除歌单", "昨天我替换了队列")) {
            assertTrue(request, AssistantToolAuthorization.forRequest(request).operations.isEmpty())
        }
    }

    @Test fun playbackDoesNotGrantPlaylistOrFavoriteWrites() {
        val plan = AssistantToolAuthorization.forRequest("请帮我播放《新歌》")
        assertEquals(ToolSideEffect.Write, plan.expectedSideEffect)
        assertEquals(setOf("playTrack", "playAlbum", "playPlaylist"), plan.operations)
        assertEquals(plan.operations, plan.completingTools)
        assertEquals(setOf("pause"), AssistantToolAuthorization.forRequest("暂停播放").operations)
        assertEquals(setOf("queue_replace"), AssistantToolAuthorization.forRequest("播放十首摇滚").operations)
    }

    @Test fun combinedRequestGrantsOnlyTheRequestedActions() {
        val plan = AssistantToolAuthorization.forRequest("播放《新歌》然后收藏这首歌")
        assertEquals(setOf("playTrack", "playAlbum", "playPlaylist", "likeTrack", "favoriteAlbum"), plan.operations)
        assertTrue(plan.completingTools.isEmpty())
        val negative = AssistantToolAuthorization.forRequest("播放《新歌》，别删除歌单")
        assertEquals(setOf("playTrack", "playAlbum", "playPlaylist"), negative.operations)
    }
}
