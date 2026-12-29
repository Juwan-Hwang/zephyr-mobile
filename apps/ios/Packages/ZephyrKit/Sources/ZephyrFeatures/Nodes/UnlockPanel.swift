// UnlockPanel — 节点详情里的「解锁检测」（契约 §24）：各 AI / 流媒体服务对该节点出口的**自己的判定**。
// - verdict 用状态文字 + 颜色（不只靠颜色，§18）；basis 为 officialList / inferred 时标「推断」；ruleStale 弱化并提示规则可能过期；
//   reason / 说明 / evidence 放在点开后的详情里（evidence 是公开服务的地址与状态码，不脱敏，§24.d）。
// - iOS 第一期：隧道未连接时不提供检测（按钮禁用并提示「连接后可检测」，§24.d / §14.w）。
// - 目录为空（引擎不支持）时整块不显示。
// 文案按定稿 contract/i18n/copy-3.0.md §24（键与 Android strings_unlock.xml 的对应关系见 App/Localizable.xcstrings 的 comment）。

import SwiftUI
import ZephyrDesign
import ZephyrKit
#if DEBUG
import ZephyrMock
#endif

@MainActor
@Observable
public final class UnlockPanelModel {
    let engine: any ZephyrEngine
    let nodeId: NodeId
    private(set) var catalog: [UnlockSpec] = []
    private(set) var results: [UnlockResult] = []
    private(set) var connected = false
    private(set) var running = false
    private(set) var failure: ZephyrError?
    var expanded: Set<String> = []
    private var task: Task<Void, Never>?

    public init(engine: any ZephyrEngine, nodeId: NodeId) {
        self.engine = engine
        self.nodeId = nodeId
    }

    func load() async {
        catalog = await engine.unlockCatalog()
        guard !catalog.isEmpty else { return }
        results = await engine.unlockResults(nodeId: nodeId)
    }

    func watchConnection() async {
        for await s in engine.connectionState() {
            connected = s.status == .connected
        }
    }

    var phase: UnlockPhase { UnlockPhase(connected: connected, running: running, hasResults: !results.isEmpty) }

    func start() {
        guard !running, connected else { return }
        running = true
        failure = nil
        task = Task { [engine, nodeId] in
            do {
                let got = try await engine.runUnlockCheck(nodeId: nodeId, ids: [])
                self.results = got
            } catch let e as ZephyrError {
                if e.code != .cancelled { self.failure = e }
            } catch {}
            self.running = false
        }
    }

    func stop() { task?.cancel() }

    func toggle(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }
}

/// 面板的按钮状态（纯逻辑，可单测）。
enum UnlockPhase: Equatable {
    /// 隧道未连接：按钮禁用，提示连接后可检测。
    case needsConnection
    case idle
    case running
    case done

    init(connected: Bool, running: Bool, hasResults: Bool) {
        if running { self = .running } else if !connected { self = .needsConnection } else { self = hasResults ? .done : .idle }
    }
}

/// 解锁检测的文案与色调（copy-3.0 §24，键为中文原文；`noteKey` 用桌面 i18n `unlockNote_<key>` 的中文为键）。
enum UnlockText {
    static func verdict(_ v: UnlockVerdict) -> String {
        switch v {
        case .available: ZL.tr("可用", context: "解锁")
        case .restricted: ZL.tr("官方拒绝")
        case .partial: ZL.tr("有限制")
        case .undetermined: ZL.tr("待定", context: "解锁")
        }
    }

    static func group(_ c: UnlockCategory) -> String {
        switch c {
        case .ai: ZL.tr("AI 对话")
        case .streaming: ZL.tr("流媒体")
        }
    }

    /// 常见原因的短标签（与 Android `unlockReasonRes` 同一规则）；nil = 原文只放在详情里。
    /// 官方拒绝的原因是服务自己的代码，保持原文。
    static func reason(_ r: UnlockResult) -> String? {
        guard let why = r.reason?.lowercased() else { return nil }
        if why == "originals_only" { return ZL.tr("仅自制剧") }
        guard r.verdict == .undetermined else { return nil }
        if why.contains("timeout") || why.contains("timed out") { return ZL.tr("超时", context: "解锁") }
        if ["cf_challenge", "google_sorry", "waf"].contains(why) || why.contains("challenge") { return ZL.tr("人机验证拦截") }
        if why.hasPrefix("connect") || why.contains("connection") || why.contains("dns") { return ZL.tr("连接失败", context: "解锁") }
        return nil
    }

    static func tone(_ v: UnlockVerdict) -> Color {
        switch v {
        case .available: ZTokens.Colors.colorSuccess
        case .restricted: ZTokens.Colors.textDanger
        case .partial: ZTokens.Colors.textWarning
        case .undetermined: ZColor.t3
        }
    }

    /// 行副标题：地区 · 原因短标签 · 推断 · 检测规则可能已过时。
    static func subtitle(_ r: UnlockResult) -> String? {
        var parts: [String] = []
        if let region = r.region, !region.isEmpty { parts.append(region) }
        if let reason = reason(r) { parts.append(reason) }
        if r.basis.isInferred { parts.append(ZL.tr("推断", context: "解锁")) }
        if r.ruleStale { parts.append(ZL.tr("检测规则可能已过时")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 桌面 i18n `unlockNote_<key>` 的中文（作查表键）；未知键不显示（不带英文原文，§24.a）。
    static let notes: [String: String] = [
        "codex_inherits_api": "读的是 OpenAI API 这条路（Codex 用 API 密钥时）；用 ChatGPT 账号登录时 Codex 走 chatgpt.com，请看 ChatGPT 那一行。",
        "ios_datacenter": "该接口把这个出口归为机房地址（type=dc）；App 是否因此拒绝尚未核实。",
        "api_outside_list_ban": "API 放行了请求，但边缘节点报告的国家不在官方名单内；名单一旦执行，账号可能被封禁。",
        "api_outside_list": "API 放行了请求，但边缘节点报告的国家不在官方名单内。",
        "claude_code_install": "安装地址会跳转到 Claude 的下载站点；实际使用以 Claude API 的结论为准。",
        "gemini_google_country": "地区是 Google 在 Gemini 页面上自己判定的国家；账号所属国家另行判定。",
        "gemini_api_no_key": "不带密钥时 API 不返回地区，已用 Google 判定的国家对照 API 名单。用你自己的密钥调用一次 generateContent 才能得到最终结论。",
        "antigravity_account": "Antigravity 同时检查 Google 账号所属国家（policies.google.com/terms）和网络位置；这里只检测网络位置。",
        "github_trade": "GitHub 依据 IP 和账单记录判定；匿名只能对照贸易管制名单，克里米亚等地区无法按国家代码区分。",
        "xai_refusal": "xAI 接口返回了它的地区拒绝文案。",
        "grok_inferred": "grok.com 没有给出回应，结论依据是 xAI 接口没有拒绝；该接口的拒绝分支（403 文案）尚未在被拒地区见到，香港、澳门出口同样返回 401（未核实）。",
        "cursor_vendors": "Cursor 会按各模型厂商的名单隐藏模型；准确结论需要登录后查看模型列表。",
        "tiktok_store": "store_region 是 TikTok 的商店地区；未登录时可能与地址所在地不同。",
    ]

    static func note(_ key: String?) -> String? {
        guard let key, let zh = notes[key] else { return nil }
        return ZL.tr(zh)
    }
}

public struct UnlockPanel: View {
    @State private var model: UnlockPanelModel

    public init(engine: any ZephyrEngine, nodeId: NodeId) {
        _model = State(initialValue: UnlockPanelModel(engine: engine, nodeId: nodeId))
    }

    public var body: some View {
        // 容器必须始终有子视图：目录为空时若 Group 里什么都没有，下面的 .task 不会触发，目录永远读不到、面板永远不出现。
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 0).accessibilityHidden(true)
            if !model.catalog.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ZSectionHeader(LocalizedStringKey(ZL.tr("解锁检测")))
                    ZCard(padding: 0, cornerRadius: ZTokens.Radius.md + ZTokens.Space.n1 / 2) {
                        VStack(spacing: 0) {
                            actionRow
                            ForEach([UnlockCategory.ai, .streaming], id: \.self) { cat in
                                let rows = model.results.filter { $0.category == cat }
                                if !rows.isEmpty {
                                    ZDivider()
                                    groupHeader(cat)
                                    ForEach(rows) { r in
                                        ZDivider()
                                        resultRow(r)
                                    }
                                }
                            }
                        }
                    }
                    if let failure = model.failure {
                        // 还没有结果时副标题已写「检测失败」，脚注只给原因。
                        footer(model.results.isEmpty ? failure.userMessage : ZL.tr("检测失败") + " · " + failure.userMessage,
                               color: ZTokens.Colors.textDanger)
                    } else if model.results.contains(where: { $0.verdict == .undetermined }) {
                        footer(ZL.tr("人机验证、WAF 拦截、限流和网络错误都不说明地区。稍后再试，或换个节点检测。"), color: ZColor.t3)
                    }
                }
            }
        }
        .task { await model.load() }
        .task { await model.watchConnection() }
        .onDisappear { model.stop() }
    }

    private var actionRow: some View {
        let phase = model.phase
        let subtitle: String = switch phase {
        case .needsConnection: ZL.tr("连接后可检测")
        case .running: ZL.tr("检测中", context: "解锁")
        case .idle: model.failure != nil ? ZL.tr("检测失败") : ZL.tr("还没有检测")
        case .done: ZL.f("%lld 项服务", Int64(model.catalog.count))
        }
        return ZSettingsRow(verbatim: ZL.tr("检测 AI 与流媒体解锁"), subtitle: subtitle, trailingIsInteractive: true) {
            switch phase {
            case .running:
                Button { model.stop() } label: { Text(verbatim: ZL.tr("停止")).zType(.body) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(ZAccentStyle())
            case .needsConnection, .idle, .done:
                Button { model.start() } label: {
                    Text(verbatim: phase == .done ? ZL.tr("重新检测", context: "解锁") : ZL.tr("检测", context: "解锁")).zType(.body)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(phase == .needsConnection ? AnyShapeStyle(ZColor.t3) : AnyShapeStyle(ZAccentStyle()))
                .disabled(phase == .needsConnection)
            }
        }
    }

    @ViewBuilder
    private func resultRow(_ r: UnlockResult) -> some View {
        let open = model.expanded.contains(r.id)
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.snappy) { model.toggle(r.id) } } label: {
                // 官方 Logo（copy-3.0 §24，ZServiceMark：bare 不加底板，加载失败回退字母图标）；行自带左内边距，收窄到 n3 间距。
                HStack(spacing: 0) {
                    ZServiceMark(serviceId: r.id, name: r.name)
                        .padding(.leading, Self.rowInset)
                    ZSettingsRow(verbatim: r.name, subtitle: UnlockText.subtitle(r)) {
                        HStack(spacing: ZTokens.Space.n2) {
                            Text(verbatim: UnlockText.verdict(r.verdict))
                                .zType(.body)
                                .foregroundStyle(UnlockText.tone(r.verdict))
                            Image(systemName: "chevron.down")
                                .imageScale(.small)
                                .foregroundStyle(ZTokens.Colors.screenT4)
                                .rotationEffect(.degrees(open ? 180 : 0))
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.leading, ZTokens.Space.n3 - Self.rowInset)
                }
                .opacity(r.ruleStale ? 0.6 : 1)
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text(verbatim: open ? ZL.tr("收起详情") : ZL.tr("显示详情")))
            if open { details(r) }
        }
    }

    /// ZSettingsRow 的左右内边距。
    private static let rowInset = ZTokens.Space.n5 - ZTokens.Space.n1 / 2

    private func details(_ r: UnlockResult) -> some View {
        VStack(alignment: .leading, spacing: ZTokens.Space.n2) {
            if let reason = r.reason, !reason.isEmpty, UnlockText.reason(r) == nil {
                detailLine(ZL.tr("原因", context: "解锁"), reason, mono: true)
            }
            if let note = UnlockText.note(r.noteKey) {
                detailLine(ZL.tr("说明", context: "解锁"), note, mono: false)
            }
            if !r.evidence.isEmpty {
                Text(verbatim: ZL.tr("证据"))
                    .zType(.caption)
                    .foregroundStyle(ZColor.t3)
                ForEach(Array(r.evidence.enumerated()), id: \.offset) { _, ev in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: ev.request).zMono(.micro).foregroundStyle(ZTokens.Colors.screenT2)
                        Text(verbatim: ev.observed).zMono(.micro).foregroundStyle(ZColor.t3)
                    }
                    .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, ZTokens.Space.n5 - ZTokens.Space.n1 / 2)
        .padding(.bottom, ZTokens.Space.n4)
    }

    private func groupHeader(_ c: UnlockCategory) -> some View {
        Text(verbatim: UnlockText.group(c))
            .zType(.caption)
            .foregroundStyle(ZColor.t3)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, ZTokens.Space.n5 - ZTokens.Space.n1 / 2)
            .padding(.vertical, ZTokens.Space.n2)
    }

    private func detailLine(_ label: String, _ value: String, mono: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label).zType(.caption).foregroundStyle(ZColor.t3)
            if mono {
                Text(verbatim: value).zMono(.micro).foregroundStyle(ZTokens.Colors.screenT2)
            } else {
                Text(verbatim: value).zType(.caption).foregroundStyle(ZTokens.Colors.screenT2)
            }
        }
    }

    private func footer(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .zType(.caption)
            .foregroundStyle(color)
            .padding(.horizontal, ZTokens.Space.n4)
            .padding(.top, ZTokens.Space.n2)
    }
}

#if DEBUG
#Preview {
    ScrollView {
        UnlockPanel(engine: MockEngine(seed: 0, clock: .frozen941), nodeId: 100_000_000).padding()
    }
    .zPageBackground()
}
#endif
