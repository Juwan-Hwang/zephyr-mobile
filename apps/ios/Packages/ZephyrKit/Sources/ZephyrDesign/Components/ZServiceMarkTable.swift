// 由 apps/ios/scripts/gen-unlock-logos.py 生成，勿手改。来源 contract/unlock-logos/services.json（Zephyr apps/desktop/src/ui/unlock/model.js @ 44e89020）。
// light / dark 是 Resources/UnlockLogos.xcassets 里的 imageset 名（= unlock- + 文件名去扩展名）。

extension ZServiceMark {
    static let table: [String: Spec] = [
        "chatgpt": .init(mark: "G", hue: 160, fit: .glyph, light: "unlock-chatgpt-light", dark: "unlock-chatgpt-dark"),
        "chatgpt_ios": .init(mark: "G", hue: 160, fit: .glyph, light: "unlock-chatgpt-light", dark: "unlock-chatgpt-dark"),
        "openai_api": .init(mark: "O", hue: 160, fit: .padded, light: "unlock-openai-light", dark: "unlock-openai-dark"),
        "claude": .init(mark: "C", hue: 22, fit: .glyph, light: "unlock-claude", dark: "unlock-claude"),
        "anthropic_api": .init(mark: "A", hue: 22, fit: .wide, light: "unlock-anthropic-light", dark: "unlock-anthropic-dark"),
        "gemini": .init(mark: "G", hue: 220, fit: .glyph, light: "unlock-gemini", dark: "unlock-gemini"),
        "gemini_api": .init(mark: "G", hue: 220, fit: .glyph, light: "unlock-ai-studio", dark: "unlock-ai-studio"),
        "copilot": .init(mark: "M", hue: 200, fit: .padded, light: "unlock-copilot", dark: "unlock-copilot"),
        "grok": .init(mark: "X", hue: 250, fit: .glyph, light: "unlock-grok-light", dark: "unlock-grok-dark"),
        "codex": .init(mark: "Cx", hue: 160, fit: .padded, light: "unlock-openai-light", dark: "unlock-openai-dark"),
        "claude_code": .init(mark: "CC", hue: 22, fit: .tile, light: "unlock-claude-code", dark: "unlock-claude-code"),
        "antigravity": .init(mark: "Ag", hue: 220, fit: .padded, light: "unlock-antigravity-light", dark: "unlock-antigravity-dark"),
        "github_copilot": .init(mark: "GH", hue: 270, fit: .glyph, light: "unlock-github-light", dark: "unlock-github-dark"),
        "windsurf": .init(mark: "W", hue: 185, fit: .glyph, light: "unlock-windsurf-light", dark: "unlock-windsurf-dark"),
        "cursor": .init(mark: "Cu", hue: 0, fit: .glyph, light: "unlock-cursor-light", dark: "unlock-cursor-dark"),
        "netflix": .init(mark: "N", hue: 355, fit: .bare, light: "unlock-netflix", dark: "unlock-netflix"),
        "disney": .init(mark: "D+", hue: 230, fit: .tile, light: "unlock-disney-plus", dark: "unlock-disney-plus"),
        "youtube_premium": .init(mark: "YT", hue: 0, fit: .glyph, light: "unlock-youtube", dark: "unlock-youtube"),
        "prime_video": .init(mark: "PV", hue: 200, fit: .tile, light: "unlock-prime-video", dark: "unlock-prime-video"),
        "tiktok": .init(mark: "Tk", hue: 330, fit: .glyph, light: "unlock-tiktok-light", dark: "unlock-tiktok-dark"),
        "bbc_iplayer": .init(mark: "BBC", hue: 320, fit: .glyph, light: "unlock-bbc-iplayer", dark: "unlock-bbc-iplayer"),
        "abema": .init(mark: "Ab", hue: 140, fit: .wide, light: "unlock-abema-light", dark: "unlock-abema-dark"),
        "bilibili_hmt": .init(mark: "B", hue: 195, fit: .glyph, light: "unlock-bilibili", dark: "unlock-bilibili"),
        "bilibili_tw": .init(mark: "B", hue: 195, fit: .glyph, light: "unlock-bilibili", dark: "unlock-bilibili"),
        "bahamut": .init(mark: "巴", hue: 205, fit: .tile, light: "unlock-bahamut", dark: "unlock-bahamut"),
        "viu": .init(mark: "V", hue: 45, fit: .glyph, light: "unlock-viu", dark: "unlock-viu"),
    ]
}
