// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.feature.assistant

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.slideInVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp
import com.auralis.core.designsystem.AuralisMotionSpec
import com.auralis.core.designsystem.AuralisRadius
import com.auralis.core.designsystem.AuralisSpacing
import com.auralis.core.designsystem.LocalAuralisTheme
import com.auralis.core.designsystem.LocalReduceMotion
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 气泡/状态行的统一进入过渡，对齐 iOS `AssistantView` 的消息淡入。
 * 每个气泡实例用 [remember] 保证进入动画只播一次——流式半成品气泡虽然内容会
 * 增量变化，但组件实例不重建，因此不会反复闪烁。
 */
@Composable
internal fun BubbleEntrance(
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val reduceMotion = LocalReduceMotion.current
    var visible by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) { visible = true }
    AnimatedVisibility(
        visible = visible,
        modifier = modifier,
        enter =
            fadeIn(AuralisMotionSpec.crossFade(reduceMotion)) +
                slideInVertically(
                    animationSpec = AuralisMotionSpec.crossFade(reduceMotion),
                    initialOffsetY = { it / 6 },
                ),
    ) {
        content()
    }
}

/** 流式正文尾部的打字光标（▌）：仅在运行中显示，随 reduce-motion 静止。 */
@Composable
private fun StreamingCursor(tint: androidx.compose.ui.graphics.Color) {
    val reduceMotion = LocalReduceMotion.current
    val transition = rememberInfiniteTransition(label = "assistant-streaming-cursor")
    val alpha by transition.animateFloat(
        initialValue = 0.15f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = 700),
            repeatMode = RepeatMode.Reverse,
        ),
        label = "assistant-streaming-cursor-alpha",
    )
    Box(
        modifier =
            Modifier
                .padding(start = 2.dp)
                .width(2.dp)
                .height(16.dp)
                .alpha(if (reduceMotion) 1f else alpha)
                .background(tint),
    )
}

/** 用户气泡：accent 22% 底、右对齐（对齐 Swift AssistantView）。 */
@Composable
internal fun UserBubble(text: String, modifier: Modifier = Modifier) {
    val colors = LocalAuralisTheme.current.colors
    BubbleEntrance(modifier = modifier.fillMaxWidth()) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = AuralisSpacing.xSmall),
            contentAlignment = Alignment.CenterEnd,
        ) {
            Text(
                text = text,
                style = MaterialTheme.typography.bodyMedium,
                color = colors.primaryText,
                modifier = Modifier
                    .background(colors.accent.copy(alpha = 0.22f), RoundedCornerShape(AuralisRadius.medium))
                    .padding(horizontal = AuralisSpacing.medium, vertical = AuralisSpacing.small)
                    .widthIn(max = 520.dp),
            )
        }
    }
}

/** 助手气泡：elevated 底、左对齐 + 复制按钮（对齐 Swift AssistantView）。 */
@Composable
internal fun AssistantBubble(
    text: String,
    createdAtMillis: Long,
    modifier: Modifier = Modifier,
) {
    val colors = LocalAuralisTheme.current.colors
    val clipboard = LocalClipboardManager.current
    BubbleEntrance(modifier = modifier.fillMaxWidth()) {
        Column(modifier = Modifier.fillMaxWidth().padding(vertical = AuralisSpacing.xSmall)) {
            Row(verticalAlignment = Alignment.Bottom) {
                Text(
                    text = text,
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.primaryText,
                    modifier = Modifier
                        .background(colors.elevated, RoundedCornerShape(AuralisRadius.medium))
                        .padding(horizontal = AuralisSpacing.medium, vertical = AuralisSpacing.small)
                        .widthIn(max = 520.dp),
                )
                Spacer(Modifier.width(AuralisSpacing.small))
                Icon(
                    imageVector = Icons.Filled.ContentCopy,
                    contentDescription = stringResource(R.string.assistant_copy),
                    tint = colors.secondaryText,
                    modifier = Modifier
                        .size(18.dp)
                        .clickable { clipboard.setText(AnnotatedString(text)) }
                        .padding(2.dp),
                )
            }
            Spacer(Modifier.height(AuralisSpacing.xSmall))
            Text(
                text = timeLabel(createdAtMillis),
                style = MaterialTheme.typography.labelSmall,
                color = colors.secondaryText,
            )
        }
    }
}

/** 流式正文半成品气泡（AI-08；无时间戳与复制按钮，收敛后被定稿气泡替换，不落盘）。 */
@Composable
internal fun StreamingTextBubble(text: String, modifier: Modifier = Modifier) {
    val colors = LocalAuralisTheme.current.colors
    BubbleEntrance(modifier = modifier.fillMaxWidth()) {
        Row(
            verticalAlignment = Alignment.Bottom,
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = AuralisSpacing.xSmall),
        ) {
            Text(
                text = text,
                style = MaterialTheme.typography.bodyMedium,
                color = colors.primaryText,
                modifier = Modifier
                    .background(colors.elevated, RoundedCornerShape(AuralisRadius.medium))
                    .padding(horizontal = AuralisSpacing.medium, vertical = AuralisSpacing.small)
                    .widthIn(max = 520.dp),
            )
            StreamingCursor(tint = colors.accent)
        }
    }
}

/** 工具执行状态行（运行中瞬态；不写盘）。 */
@Composable
internal fun ToolStatusRow(item: AssistantLiveItem.ToolStatus, modifier: Modifier = Modifier) {
    val colors = LocalAuralisTheme.current.colors
    val iconColor = when (item.state) {
        AssistantLiveItem.ToolStatus.State.Running,
        AssistantLiveItem.ToolStatus.State.Submitted,
        AssistantLiveItem.ToolStatus.State.Unknown -> colors.secondaryText
        AssistantLiveItem.ToolStatus.State.Succeeded -> colors.success
        AssistantLiveItem.ToolStatus.State.Denied -> colors.error
    }
    val icon = when (item.state) {
        AssistantLiveItem.ToolStatus.State.Running,
        AssistantLiveItem.ToolStatus.State.Submitted,
        AssistantLiveItem.ToolStatus.State.Unknown -> Icons.Filled.Schedule
        AssistantLiveItem.ToolStatus.State.Succeeded -> Icons.Filled.Check
        AssistantLiveItem.ToolStatus.State.Denied -> Icons.Filled.Close
    }
    BubbleEntrance(modifier = modifier.fillMaxWidth()) {
        Column(modifier = Modifier.fillMaxWidth().padding(vertical = AuralisSpacing.xSmall)) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier
                    .background(colors.surface, RoundedCornerShape(AuralisRadius.small))
                    .padding(horizontal = AuralisSpacing.medium, vertical = AuralisSpacing.small),
            ) {
                Icon(imageVector = icon, contentDescription = null, tint = iconColor, modifier = Modifier.size(16.dp))
                Spacer(Modifier.width(AuralisSpacing.small))
                Text(
                    text = item.label,
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.primaryText,
                )
            }
            item.detail?.let { detail ->
                if (detail.isNotBlank()) {
                    Spacer(Modifier.height(AuralisSpacing.xSmall))
                    Text(
                        text = detail,
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.secondaryText,
                        modifier = Modifier.padding(horizontal = AuralisSpacing.medium),
                    )
                }
            }
        }
    }
}

/** 运行中阶段行（思考中/执行操作/正在回复 + ▌光标语义的静态提示）。 */
@Composable
internal fun RunningStatusRow(phase: AssistantRunPhase, detail: String? = null, modifier: Modifier = Modifier) {
    val colors = LocalAuralisTheme.current.colors
    BubbleEntrance(modifier = modifier.fillMaxWidth()) {
        Text(
            text = detail ?: stringResource(phase.labelRes),
            style = MaterialTheme.typography.bodyMedium,
            color = colors.secondaryText,
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = AuralisSpacing.small, vertical = AuralisSpacing.small),
        )
    }
}

/** 错误行（红字三角；AI 失败如实呈现，不伪装本地模式）。 */
@Composable
internal fun ErrorRow(text: String, modifier: Modifier = Modifier) {
    val colors = LocalAuralisTheme.current.colors
    BubbleEntrance(modifier = modifier.fillMaxWidth()) {
        Row(
            verticalAlignment = Alignment.Top,
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = AuralisSpacing.small),
            horizontalArrangement = Arrangement.spacedBy(AuralisSpacing.small),
        ) {
            Icon(
                imageVector = Icons.Filled.ErrorOutline,
                contentDescription = null,
                tint = colors.error,
                modifier = Modifier.size(16.dp),
            )
            Text(
                text = text,
                style = MaterialTheme.typography.bodySmall,
                color = colors.error,
                modifier = Modifier.weight(1f),
            )
        }
    }
}

private fun timeLabel(millis: Long): String =
    runCatching { SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(millis)) }.getOrDefault("")
