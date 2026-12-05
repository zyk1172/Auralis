// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.core.designsystem

import androidx.compose.animation.Crossfade
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/**
 * 带符号替换过渡的图标，对齐 iOS `.contentTransition(.symbolEffect(.replace))`。
 *
 * 播放/暂停、收藏、播放模式等图标直接 `if (state) Icon(A) else Icon(B)` 会瞬间切换；
 * Android 端用 [Crossfade] 对图标做交叉淡化，减少动态效果时直接显示新图标。
 */
@Composable
fun AnimatedIcon(
    imageVector: ImageVector,
    contentDescription: String?,
    modifier: Modifier = Modifier,
    tint: Color = Color.Unspecified,
    size: Dp = 24.dp,
) {
    if (LocalReduceMotion.current) {
        Icon(imageVector, contentDescription, modifier.size(size), tint)
        return
    }

    val labeledModifier = if (contentDescription == null) modifier else modifier.semantics {
        this.contentDescription = contentDescription
    }
    Crossfade(
        targetState = imageVector,
        modifier = labeledModifier,
        animationSpec = AuralisMotionSpec.micro(reduceMotion = false),
        label = "auralis-icon-replace",
    ) { vector ->
        Icon(imageVector = vector, contentDescription = null, modifier = Modifier.size(size), tint = tint)
    }
}
