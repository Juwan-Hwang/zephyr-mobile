// 由 apps/android/scripts/gen_unlock_logos.py 生成，勿手改。来源 contract/unlock-logos/services.json（copy-3.0 §24）。
package com.zephyr.app.ui.nodes

import com.zephyr.app.R

/** 服务 id → Logo。fit 为 [UnlockLogoFit.MARK] 时没有矢量（PNG 不入库，或 SVG 转不成 VectorDrawable），只出字母图标。 */
val UNLOCK_LOGOS: Map<String, UnlockLogo> = mapOf(
    "chatgpt" to UnlockLogo("G", 160, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_chatgpt_light, R.drawable.unlock_logo_chatgpt_dark),
    "chatgpt_ios" to UnlockLogo("G", 160, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_chatgpt_light, R.drawable.unlock_logo_chatgpt_dark),
    "openai_api" to UnlockLogo("O", 160, UnlockLogoFit.PADDED, R.drawable.unlock_logo_openai_light, R.drawable.unlock_logo_openai_dark),
    "claude" to UnlockLogo("C", 22, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_claude, R.drawable.unlock_logo_claude),
    "anthropic_api" to UnlockLogo("A", 22, UnlockLogoFit.WIDE, R.drawable.unlock_logo_anthropic_light, R.drawable.unlock_logo_anthropic_dark),
    "gemini" to UnlockLogo("G", 220, UnlockLogoFit.MARK, 0, 0), // 字母回退：SVG 含 <image>，VectorDrawable 不能原样表达
    "gemini_api" to UnlockLogo("G", 220, UnlockLogoFit.MARK, 0, 0), // 字母回退：PNG 不入库
    "copilot" to UnlockLogo("M", 200, UnlockLogoFit.MARK, 0, 0), // 字母回退：PNG 不入库
    "grok" to UnlockLogo("X", 250, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_grok_light, R.drawable.unlock_logo_grok_dark),
    "codex" to UnlockLogo("Cx", 160, UnlockLogoFit.PADDED, R.drawable.unlock_logo_openai_light, R.drawable.unlock_logo_openai_dark),
    "claude_code" to UnlockLogo("CC", 22, UnlockLogoFit.MARK, 0, 0), // 字母回退：PNG 不入库
    "antigravity" to UnlockLogo("Ag", 220, UnlockLogoFit.MARK, 0, 0), // 字母回退：SVG 含 <mask>，VectorDrawable 不能原样表达
    "github_copilot" to UnlockLogo("GH", 270, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_github_light, R.drawable.unlock_logo_github_dark),
    "windsurf" to UnlockLogo("W", 185, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_windsurf_light, R.drawable.unlock_logo_windsurf_dark),
    "cursor" to UnlockLogo("Cu", 0, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_cursor_light, R.drawable.unlock_logo_cursor_dark),
    "netflix" to UnlockLogo("N", 355, UnlockLogoFit.MARK, 0, 0), // 字母回退：SVG 含 gradient/pattern fill，VectorDrawable 不能原样表达
    "disney" to UnlockLogo("D+", 230, UnlockLogoFit.MARK, 0, 0), // 字母回退：PNG 不入库
    "youtube_premium" to UnlockLogo("YT", 0, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_youtube, R.drawable.unlock_logo_youtube),
    "prime_video" to UnlockLogo("PV", 200, UnlockLogoFit.MARK, 0, 0), // 字母回退：PNG 不入库
    "tiktok" to UnlockLogo("Tk", 330, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_tiktok_light, R.drawable.unlock_logo_tiktok_dark),
    "bbc_iplayer" to UnlockLogo("BBC", 320, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_bbc_iplayer, R.drawable.unlock_logo_bbc_iplayer),
    "abema" to UnlockLogo("Ab", 140, UnlockLogoFit.WIDE, R.drawable.unlock_logo_abema_light, R.drawable.unlock_logo_abema_dark),
    "bilibili_hmt" to UnlockLogo("B", 195, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_bilibili, R.drawable.unlock_logo_bilibili),
    "bilibili_tw" to UnlockLogo("B", 195, UnlockLogoFit.GLYPH, R.drawable.unlock_logo_bilibili, R.drawable.unlock_logo_bilibili),
    "bahamut" to UnlockLogo("巴", 205, UnlockLogoFit.MARK, 0, 0), // 字母回退：PNG 不入库
    "viu" to UnlockLogo("V", 45, UnlockLogoFit.MARK, 0, 0), // 字母回退：PNG 不入库
)
