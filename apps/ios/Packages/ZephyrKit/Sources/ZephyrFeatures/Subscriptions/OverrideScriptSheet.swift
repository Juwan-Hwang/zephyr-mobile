// OverrideScriptSheet — 订阅的「覆写脚本」编辑器（契约 v0.13 §26）。
// - 等宽编辑器；首次启用提示"脚本可修改节点与规则"。
// - 「试运行」= testOverrideScript（不落盘），展示 成功 / 失败类别、节点数、耗时、节点 / 规则增减、被恢复的键、脚本日志。
// - 「保存」= 先试运行，成功才 setOverrideScript（隧道运行中引擎随后重写配置并热重载，重载失败已由引擎撤销并抛 core_crashed）；
//   试运行失败则留在编辑器里显示结果，不保存。「清除脚本」= setOverrideScript(nil)。
// - 失败文案按 OverrideScriptErrorKind 本地化，引擎原文（message）只放在折叠的详情里。
// 文案按定稿 contract/i18n/copy-3.0.md §26（键与 Android subs_script_* 的对应关系见 App/Localizable.xcstrings 的 comment）。

import SwiftUI
import ZephyrDesign
import ZephyrKit
#if DEBUG
import ZephyrMock
#endif

/// 覆写脚本相关文案（copy-3.0 §26，键为中文原文）。
enum OverrideScriptText {
    static func error(_ k: OverrideScriptErrorKind) -> String {
        switch k {
        case .syntax: ZL.tr("语法错误")
        case .runtime: ZL.tr("运行时出错")
        case .timeout: ZL.tr("运行时间超过 3 秒")
        case .memory: ZL.tr("内存用量超过 32 MB")
        case .badReturn: ZL.tr("main 未返回配置对象")
        case .rejected: ZL.tr("使用了不允许的函数")
        case .tooLarge: ZL.tr("脚本或配置过大")
        case .invalidOutput: ZL.tr("结果中没有可用的节点")
        case .unsupported: ZL.tr("此版本不支持脚本")
        }
    }

    /// 订阅行的标红状态（§26.b：最近一次更新时脚本失败、已跳过，订阅照常用原始正文）。
    static var skipped: String { ZL.tr("上次应用失败") }
    /// 读屏用的完整说明。
    static var skippedDetail: String { ZL.tr("上次应用失败，已使用订阅原始内容。") }
    /// 没有错误类别时的通用失败。
    static var failed: String { ZL.tr("脚本执行失败") }
}

@MainActor
@Observable
final class OverrideScriptModel {
    @ObservationIgnored let engine: any ZephyrEngine
    let subscription: Subscription
    var source = ""
    private(set) var original: String?
    private(set) var loaded = false
    private(set) var busy = false
    private(set) var lastRun: OverrideScriptRun?
    /// 引擎抛的错（拿不到样本、订阅不存在、保存后重载失败等），用户可读文案。
    private(set) var failure: String?
    /// 保存 / 清除成功（sheet 据此关闭并吐司）。
    private(set) var saved: Bool?

    init(engine: any ZephyrEngine, subscription: Subscription) {
        self.engine = engine
        self.subscription = subscription
    }

    /// 首次启用（还没有脚本）时显示提示。
    var isFirstEnable: Bool { loaded && original == nil }
    /// 与打开时的内容比（还没有脚本时编辑器里是模板，原样不算改动）。
    var hasChanges: Bool { source != (original ?? Self.template) }
    var canSave: Bool { loaded && !busy && hasChanges && !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    static let template = """
    // main(config) 返回改过的配置对象；可用 utils、patch、log
    function main(config) {
      return config
    }
    """

    func load() async {
        original = try? await engine.overrideScript(subscriptionId: subscription.id)
        source = original ?? Self.template
        lastRun = await engine.overrideScriptStatus(subscriptionId: subscription.id)
        loaded = true
    }

    /// 试运行；返回是否成功。
    @discardableResult
    func test() async -> Bool {
        busy = true
        defer { busy = false }
        failure = nil
        do {
            let r = try await engine.testOverrideScript(subscriptionId: subscription.id, source: source)
            lastRun = r
            return r.ok
        } catch {
            failure = Self.message(error)
            return false
        }
    }

    /// 保存前先试运行（契约 §26.b），成功才 setOverrideScript。
    func save() async {
        guard canSave, await test() else { return }
        busy = true
        defer { busy = false }
        do {
            if let r = try await engine.setOverrideScript(subscriptionId: subscription.id, source: source) { lastRun = r }
            original = source
            saved = true
        } catch {
            failure = Self.message(error)
        }
    }

    func clear() async {
        busy = true
        defer { busy = false }
        failure = nil
        do {
            _ = try await engine.setOverrideScript(subscriptionId: subscription.id, source: nil)
            original = nil
            saved = false
        } catch {
            failure = Self.message(error)
        }
    }

    static func message(_ error: Error) -> String {
        (error as? ZephyrError)?.userMessage ?? ZL.tr("操作失败")
    }
}

struct OverrideScriptSheet: View {
    @State var model: OverrideScriptModel
    var onFinish: (_ saved: Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showsDetail = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ZTokens.Space.n4) {
                    if model.isFirstEnable {
                        Text(verbatim: ZL.tr("脚本可以修改此订阅的节点和规则。"))
                            .zType(.footnote)
                            .foregroundStyle(ZTokens.Colors.textWarning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    editor
                    HStack(spacing: ZTokens.Space.n3) {
                        Button { Task { await model.test() } } label: { Text(verbatim: ZL.tr("试运行")) }
                            .buttonStyle(.bordered)
                            .disabled(!model.loaded || model.busy)
                        if model.original != nil {
                            Button(role: .destructive) { Task { await model.clear() } } label: { Text(verbatim: ZL.tr("移除脚本")) }
                                .buttonStyle(.bordered)
                                .disabled(model.busy)
                        }
                        Spacer(minLength: 0)
                        if model.busy { ProgressView() }
                    }
                    if let f = model.failure {
                        Text(verbatim: f).zType(.footnote).foregroundStyle(ZTokens.Colors.textDanger)
                    }
                    if let run = model.lastRun { result(run) }
                }
                .padding(.horizontal, PageMetrics.margin)
                .padding(.vertical, ZTokens.Space.n4)
            }
            .zPageBackground()
            .navigationTitle(Text(verbatim: ZL.tr("覆写脚本")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("取消") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { Task { await model.save() } } label: { Text(verbatim: ZL.tr("保存", context: "脚本")) }
                        .fontWeight(.semibold)
                        .disabled(!model.canSave)
                }
            }
        }
        .task { await model.load() }
        .onChange(of: model.saved) { _, saved in
            guard let saved else { return }
            onFinish(saved)
            dismiss()
        }
    }

    private var editor: some View {
        TextEditor(text: $model.source)
            .font(.system(.footnote, design: .monospaced))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 220)
            .padding(ZTokens.Space.n3)
            .background(RoundedRectangle(cornerRadius: ZTokens.Radius.md, style: .continuous).fill(ZCardFill()))
            .accessibilityLabel(Text(verbatim: ZL.tr("覆写脚本")))
    }

    @ViewBuilder
    private func result(_ run: OverrideScriptRun) -> some View {
        ZCard {
            VStack(alignment: .leading, spacing: ZTokens.Space.n3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: run.ok ? ZL.tr("试运行成功") : ZL.s("试运行失败：%1$@", run.error.map(OverrideScriptText.error) ?? OverrideScriptText.failed))
                        .zType(.body)
                        .foregroundStyle(run.ok ? ZTokens.Colors.colorSuccess : ZTokens.Colors.textDanger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: ZL.s("耗时 %1$@ ms", String(run.durationMs))).zMono(.small).foregroundStyle(ZColor.t3)
                }
                if run.ok {
                    Text(verbatim: OverrideScriptSheet.summary(run)).zType(.footnote).foregroundStyle(ZTokens.Colors.screenT2)
                }
                if !run.ignoredKeys.isEmpty {
                    Text(verbatim: ZL.s("以下设置未应用：%1$@", run.ignoredKeys.joined(separator: ", ")))
                        .zType(.footnote)
                        .foregroundStyle(ZTokens.Colors.textWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !run.logs.isEmpty {
                    ZDivider()
                    Text(verbatim: ZL.tr("脚本日志")).zType(.caption).foregroundStyle(ZColor.t3)
                    ForEach(Array(run.logs.enumerated()), id: \.offset) { _, l in
                        Text(verbatim: "[\(l.level)] \(l.message)")
                            .zMono(.micro)
                            .foregroundStyle(l.level == "error" ? ZTokens.Colors.textDanger : l.level == "warn" ? ZTokens.Colors.textWarning : ZTokens.Colors.screenT2)
                            .textSelection(.enabled)
                    }
                }
                if let m = run.message, !run.ok {
                    DisclosureGroup(isExpanded: $showsDetail) {
                        Text(verbatim: m).zMono(.micro).foregroundStyle(ZColor.t3).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        Text("错误详情").zType(.footnote).foregroundStyle(ZColor.t3)
                    }
                }
            }
        }
    }

    /// "8,204 个节点 · 节点 +12 −3 · 规则变更 2"
    static func summary(_ run: OverrideScriptRun) -> String {
        var parts = [ZL.s("%@ 个节点", ZFormat.count(run.nodeCount))]
        if let d = run.diff {
            parts.append(ZL.s("节点 +%1$@ −%2$@ · 规则变更 %3$@",
                              ZFormat.count(d.addedNodes), ZFormat.count(d.removedNodes), ZFormat.count(d.ruleChanges)))
        }
        return parts.joined(separator: " · ")
    }
}

#if DEBUG
#Preview {
    let engine = MockEngine(seed: 0, clock: .frozen941)
    return OverrideScriptSheet(model: OverrideScriptModel(
        engine: engine,
        subscription: Subscription(id: "nebula", name: "Nebula Cloud", nodeCount: 8204, autoUpdateHours: 24)), onFinish: { _ in })
        .preferredColorScheme(.dark)
}
#endif
