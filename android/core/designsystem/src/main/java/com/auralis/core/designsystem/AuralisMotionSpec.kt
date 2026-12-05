// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
package com.auralis.core.designsystem

import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.tween

/**
 * 统一的 Android 动效 spec 工厂，对齐 Swift `AuralisMotion.swift` 的四档语义。
 *
 * 之前各页面散落 `tween(110)` / `tween(1800)` / `tween(420)` 等魔法数字，既不一致也难审计。
 * 业务页应优先使用 [AuralisMotionSpec] 的四档 + crossFade，而非自行写时长；特殊到无法归入
 * 四档的（如 artwork 呼吸的 ambient 慢速循环）才允许在调用点注明原因。
 */
object AuralisMotionSpec {
    /** SwiftUI `.snappy` 的无回弹三次贝塞尔近似。 */
    private val AppleSnappy = CubicBezierEasing(0.34f, 1.0f, 0.48f, 1.0f)

    /** SwiftUI `.easeInOut` 标准近似（与 AuralisTheme 主题渐变一致）。 */
    private val AppleEaseInOut = CubicBezierEasing(0.42f, 0f, 0.58f, 1f)

    private fun <T> spec(reduceMotion: Boolean, durationMs: Int, easing: CubicBezierEasing): FiniteAnimationSpec<T> =
        if (reduceMotion) snap() else tween(durationMillis = durationMs, easing = easing)

    /** 微小状态切换：图标替换、开关、选中态缩放。 */
    fun <T> micro(reduceMotion: Boolean): FiniteAnimationSpec<T> =
        spec(reduceMotion, AuralisMotion.MICRO_MS, AppleSnappy)

    /** 局部强调：按钮按压、卡片选中。 */
    fun <T> quick(reduceMotion: Boolean): FiniteAnimationSpec<T> =
        spec(reduceMotion, AuralisMotion.QUICK_MS, AppleSnappy)

    /** 常规布局/颜色过渡。 */
    fun <T> standard(reduceMotion: Boolean): FiniteAnimationSpec<T> =
        spec(reduceMotion, AuralisMotion.STANDARD_MS, AppleEaseInOut)

    /** 显著的结构性变化。 */
    fun <T> emphasized(reduceMotion: Boolean): FiniteAnimationSpec<T> =
        spec(reduceMotion, AuralisMotion.EMPHASIZED_MS, AppleEaseInOut)

    /** 内容切换交叉淡化；reduce-motion 下保留极短 fade 避免闪烁。 */
    fun <T> crossFade(reduceMotion: Boolean): FiniteAnimationSpec<T> =
        tween(durationMillis = if (reduceMotion) AuralisMotion.CROSSFADE_REDUCED_MS else AuralisMotion.CROSSFADE_MS, easing = AppleEaseInOut)
}
