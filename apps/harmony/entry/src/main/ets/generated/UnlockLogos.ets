// 由 scripts/gen-unlock-logos.mjs 生成，勿手改。来源 contract/unlock-logos/services.json。
// fit：glyph / padded / wide / tile / bare 按 SVG 绘制（bare 不加底板）；mark = 无 SVG（PNG 不进鸿蒙提交），只出字母图标。

export interface UnlockLogo {
  mark: string;
  hue: number;
  fit: string;
  light: string;
  dark: string;
}

export const UNLOCK_LOGOS: Map<string, UnlockLogo> = new Map<string, UnlockLogo>([
  ['chatgpt', { mark: 'G', hue: 160, fit: 'glyph', light: 'chatgpt-light.svg', dark: 'chatgpt-dark.svg' }],
  ['chatgpt_ios', { mark: 'G', hue: 160, fit: 'glyph', light: 'chatgpt-light.svg', dark: 'chatgpt-dark.svg' }],
  ['openai_api', { mark: 'O', hue: 160, fit: 'padded', light: 'openai-light.svg', dark: 'openai-dark.svg' }],
  ['claude', { mark: 'C', hue: 22, fit: 'glyph', light: 'claude.svg', dark: 'claude.svg' }],
  ['anthropic_api', { mark: 'A', hue: 22, fit: 'wide', light: 'anthropic-light.svg', dark: 'anthropic-dark.svg' }],
  ['gemini', { mark: 'G', hue: 220, fit: 'glyph', light: 'gemini.svg', dark: 'gemini.svg' }],
  ['gemini_api', { mark: 'G', hue: 220, fit: 'mark', light: '', dark: '' }],
  ['copilot', { mark: 'M', hue: 200, fit: 'mark', light: '', dark: '' }],
  ['grok', { mark: 'X', hue: 250, fit: 'glyph', light: 'grok-light.svg', dark: 'grok-dark.svg' }],
  ['codex', { mark: 'Cx', hue: 160, fit: 'padded', light: 'openai-light.svg', dark: 'openai-dark.svg' }],
  ['claude_code', { mark: 'CC', hue: 22, fit: 'mark', light: '', dark: '' }],
  ['antigravity', { mark: 'Ag', hue: 220, fit: 'padded', light: 'antigravity-light.svg', dark: 'antigravity-dark.svg' }],
  ['github_copilot', { mark: 'GH', hue: 270, fit: 'glyph', light: 'github-light.svg', dark: 'github-dark.svg' }],
  ['windsurf', { mark: 'W', hue: 185, fit: 'glyph', light: 'windsurf-light.svg', dark: 'windsurf-dark.svg' }],
  ['cursor', { mark: 'Cu', hue: 0, fit: 'glyph', light: 'cursor-light.svg', dark: 'cursor-dark.svg' }],
  ['netflix', { mark: 'N', hue: 355, fit: 'bare', light: 'netflix.svg', dark: 'netflix.svg' }],
  ['disney', { mark: 'D+', hue: 230, fit: 'mark', light: '', dark: '' }],
  ['youtube_premium', { mark: 'YT', hue: 0, fit: 'glyph', light: 'youtube.svg', dark: 'youtube.svg' }],
  ['prime_video', { mark: 'PV', hue: 200, fit: 'mark', light: '', dark: '' }],
  ['tiktok', { mark: 'Tk', hue: 330, fit: 'glyph', light: 'tiktok-light.svg', dark: 'tiktok-dark.svg' }],
  ['bbc_iplayer', { mark: 'BBC', hue: 320, fit: 'glyph', light: 'bbc-iplayer.svg', dark: 'bbc-iplayer.svg' }],
  ['abema', { mark: 'Ab', hue: 140, fit: 'wide', light: 'abema-light.svg', dark: 'abema-dark.svg' }],
  ['bilibili_hmt', { mark: 'B', hue: 195, fit: 'glyph', light: 'bilibili.svg', dark: 'bilibili.svg' }],
  ['bilibili_tw', { mark: 'B', hue: 195, fit: 'glyph', light: 'bilibili.svg', dark: 'bilibili.svg' }],
  ['bahamut', { mark: '巴', hue: 205, fit: 'mark', light: '', dark: '' }],
  ['viu', { mark: 'V', hue: 45, fit: 'mark', light: '', dark: '' }],
]);
