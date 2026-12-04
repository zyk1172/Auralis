// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.core.designsystem

import androidx.compose.animation.Crossfade
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector

/**
 * 带符号替换过渡的图标，对齐 iOS `.contentTransition(.symbolEffect(.replace))`。
 *
 * 播放/暂停、收藏、播放模式等图标直接 `if (state) Icon(A) else Icon(B)` 会瞬间切换；
 * iOS 用 `symbolEffect(.replace)` 做平滑替换。Android 端用 [Crossfade] 对目标图标做
 * 交叉淡化 + 轻微缩放，让状态切换不再突兀。
 *
 * @param reduceMotion 为 true 时退化为瞬时切换（snap），保留 iOS reduce-motion 语义。
 */
@Composable
fun AnimatedIcon(
    imageVector: ImageVector,
    contentDescription: String?,
    modifier: Modifier = Modifier,
    tint: Color = Color.Unspecified,
    reduceMotion: Boolean = false,
) {
    val spec = AuralisMotionSpec.micro<Float>(reduceMotion)
    Crossfade(
        targetState = imageVector,
        animationSpec = spec,
        label = "auralis-icon-replace",
    ) { vector ->
        Icon(
            imageVector = vector,
            contentDescription = contentDescription,
            tint = tint,
            modifier = modifier,
        )
    }
}
