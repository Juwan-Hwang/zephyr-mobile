package com.zephyr.app.ui.nodes

import androidx.annotation.DrawableRes
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.rememberVectorPainter
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.vectorResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.zephyr.design.components.ZText
import com.zephyr.design.theme.ZTheme
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * contract/unlock-logos/services.json 的 `fit`（copy-3.0 §24）：GLYPH 中性底板、PADDED 自带圆盘画大些、WIDE 宽标、
 * TILE 应用图标铺满、BARE 不加底板（Netflix 不得放进容器）；MARK = 没有可用矢量，只出 mark 字母 + hue 底色。
 */
enum class UnlockLogoFit { GLYPH, PADDED, WIDE, TILE, BARE, MARK }

/** 一个服务的 Logo（[UNLOCK_LOGOS] 由 apps/android/scripts/gen_unlock_logos.py 生成）。MARK 时 [light] / [dark] 为 0。 */
data class UnlockLogo(
    val mark: String,
    val hue: Int,
    val fit: UnlockLogoFit,
    val light: Int,
    val dark: Int,
) {
    /** 当前主题要画的矢量；0 = 走字母回退。浅色用深色图形的版本，深色反之（服务的 -light / -dark 文件）。 */
    @DrawableRes fun drawable(dark: Boolean): Int = if (fit == UnlockLogoFit.MARK) 0 else if (dark) this.dark else light
}

/** 目录里的服务 → Logo；不认识的 id（较新的 core）返回 null，行里不出图标。 */
fun unlockLogoFor(id: String): UnlockLogo? = UNLOCK_LOGOS[id]

/**
 * 字母回退的底色：hue（0–360）→ 固定饱和度 0.55 的 HSL，底上是白字。黄绿青（30–200°）亮度高，明度压到 0.28，
 * 其余 0.38，全色相与白字对比度 ≥ 4.5（单测逐度检查）；深色模式同色，不抬明度。
 */
fun unlockLogoFallbackColor(hue: Int): Color {
    val h = ((hue % 360) + 360) % 360
    val sat = 0.55f
    val light = if (h in 30 until 200) 0.28f else 0.38f
    val c = (1 - abs(2 * light - 1)) * sat
    val x = c * (1 - abs((h / 60f) % 2 - 1))
    val m = light - c / 2
    val (r, g, b) = when {
        h < 60 -> Triple(c, x, 0f)
        h < 120 -> Triple(x, c, 0f)
        h < 180 -> Triple(0f, c, x)
        h < 240 -> Triple(0f, x, c)
        h < 300 -> Triple(x, 0f, c)
        else -> Triple(c, 0f, x)
    }
    fun ch(v: Float) = ((v + m) * 255).roundToInt().coerceIn(0, 255)
    return Color(ch(r), ch(g), ch(b))
}

private val LogoShape = RoundedCornerShape(7.dp)

/**
 * 解锁行的服务 Logo。装饰性（名称就在旁边），不进无障碍树。矢量加载失败（资源缺失 / 解析异常）同样回退字母。
 */
@Composable
fun UnlockLogoIcon(logo: UnlockLogo, modifier: Modifier = Modifier) {
    val dark = ZTheme.colors.isDark
    val res = LocalResources.current
    val id = logo.drawable(dark)
    val vector: ImageVector? = remember(id, res) {
        if (id == 0) null else runCatching { ImageVector.vectorResource(theme = null, res = res, resId = id) }.getOrNull()
    }
    if (vector == null) {
        Box(modifier.size(28.dp).clip(LogoShape).background(unlockLogoFallbackColor(logo.hue)), contentAlignment = Alignment.Center) {
            ZText(
                logo.mark,
                style = ZTheme.type.caption.copy(fontSize = if (logo.mark.length > 2) 9.sp else 12.sp, fontWeight = FontWeight.Medium, textAlign = TextAlign.Center),
                color = Color.White, maxLines = 1,
            )
        }
        return
    }
    val pad = when (logo.fit) {
        UnlockLogoFit.PADDED -> 4.dp
        UnlockLogoFit.BARE, UnlockLogoFit.TILE -> 0.dp
        else -> 2.dp
    }
    val box = if (logo.fit == UnlockLogoFit.WIDE) modifier.size(width = 40.dp, height = 28.dp) else modifier.size(28.dp)
    val plate = if (logo.fit == UnlockLogoFit.BARE) box else box.clip(LogoShape).background(ZTheme.colors.surface3)
    Image(
        rememberVectorPainter(vector), contentDescription = null,
        modifier = plate.padding(pad), contentScale = ContentScale.Fit,
    )
}
