// 根视图：NavigationStack（首页 + L 的页面）+ 浮层 sheet + 全屏指令层 + 错误提示。
// App target 只需：`RootView(model: AppModel(engine: …))`，并在 `beforeConnect` 里启动 NE。
//
// body 只读导航相关属性（path / sheet / isCommandPresented / settings / lastError），不读流量。

import SwiftUI
import UIKit
import ZephyrDesign
import ZephyrKit

@MainActor
public struct RootView: View {
    @State private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 首启引导是否已完成（原型 01–03）。老用户（已有订阅）首帧即视为完成。
    @AppStorage("onboarding.done") private var onboardingDone = false

    public init(model: AppModel) {
        _model = State(initialValue: model)
    }

    /// `model.sheet` 拆成两路呈现：`.today` 走 fullScreenCover，其余走 sheet。
    private var sheetRoute: Binding<SheetRoute?> {
        Binding(get: { model.sheet == .today ? nil : model.sheet },
                set: { if model.sheet != .today { model.sheet = $0 } })
    }

    private var coverRoute: Binding<SheetRoute?> {
        Binding(get: { model.sheet == .today ? .today : nil },
                set: { if model.sheet == .today { model.sheet = $0 } })
    }

    public var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.path) {
            HomeView()
                // 首页隐藏了导航栏，但标题决定下一页返回按钮的文字：从资料库进入时显示“资料库”。
                .navigationTitle(model.returnsToLibrary ? "资料库" : "Zephyr")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: Route.self) { RouteDestination(route: $0) }
        }
        .sheet(item: sheetRoute, onDismiss: { model.presentPendingSheet() }) { route in
            SheetHost(route: route, accent: accent)
        }
        // 今日卡片是全屏纯黑页 + 右上 ✕，没有抓手与 sheet 底（原型 14 / today.png，REVIEW H-P2-11）。
        .fullScreenCover(item: coverRoute, onDismiss: { model.presentPendingSheet() }) { route in
            SheetHost(route: route, accent: accent)
        }
        .overlay {
            if model.isCommandPresented {
                CommandView(prefill: model.commandPrefill)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .overlay(alignment: .top) { if model.sheet == nil { ErrorBanner() } }
        .fullScreenCover(isPresented: needsOnboarding) {
            OnboardingView(engine: model.engine, onFinishChoosing: { choice in
                onboardingDone = true
                // “简单 / 优选”写入所有场景的节点来源（#207 U3，对齐 Android）。
                Task { await model.applyOnboardingChoice(choice) }
            })
                .zAccent(accent)
        }
        .onChange(of: model.subscriptions.isEmpty) { _, empty in
            // 已有订阅的用户（升级安装、在别处导入）不再看引导。
            if !empty { onboardingDone = true }
        }
        .onChange(of: model.path.isEmpty) { _, empty in if empty { model.pathDidChange() } }
        // 指令层滑入属于位移动画，Reduce Motion 时关闭。
        .animation(ZMotion.motion(ZMotion.slow, reduceMotion: reduceMotion), value: model.isCommandPresented)
        .environment(model)
        .zAccent(accent)
        .preferredColorScheme(colorScheme)
        .task { model.start() }
        .onChange(of: scenePhase, initial: true) { _, phase in model.scenePhaseChanged(phase) }
        .onOpenURL { model.handle(url: $0) }
        .alert(
            Text(verbatim: model.pendingLink?.prompt.title ?? ""),
            isPresented: Binding(get: { model.pendingLink != nil }, set: { if !$0 { model.pendingLink = nil } }),
            presenting: model.pendingLink
        ) { pending in
            Button(role: pending.prompt.destructive ? .destructive : nil) {
                model.confirmPendingLink()
            } label: { Text(verbatim: pending.prompt.confirm) }
            Button("取消", role: .cancel) {}
        } message: { pending in
            Text(verbatim: pending.prompt.message)
        }
    }

    /// 订阅流首帧到达且为空、且从未完成引导时呈现引导（REVIEW P0-1）。VPN 授权留到首次点开关时再请求。
    private var needsOnboarding: Binding<Bool> {
        Binding(
            get: { !onboardingDone && model.subscriptionsLoaded && model.subscriptions.isEmpty },
            set: { presented in if !presented { onboardingDone = true } }
        )
    }

    private var accent: ZTokens.Accent {
        ZTokens.Accent(rawValue: model.settings?.accent.rawValue ?? "blue") ?? .blue
    }

    private var colorScheme: ColorScheme? {
        switch model.settings?.appearance {
        case .dark: .dark
        case .light: .light
        default: nil
        }
    }
}

/// 把 SheetRoute 换成具体浮层。H 的浮层自己画 D 的 ZSheet（抓手 + 标题 + 完成），这里用 `.zSheetPresentation`
/// 隐藏系统抓手；资料库（L）沿用系统抓手 + 中/大两档。sheet 内容重新注入强调色（sheet 不一定继承自定义环境值）。
@MainActor
struct SheetHost: View {
    let route: SheetRoute
    /// RootView 按设置算出的强调色（sheet 内不依赖继承）。
    let accent: ZTokens.Accent
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        content
            .zAccent(accent)
            // 撤销吐司与错误横幅在 sheet 之上也要可见（REVIEW H-P1-1）；首页那份在有 sheet 时不显示。
            .zToast($model.toast, bottomInset: ZTokens.Space.n6)
            .overlay(alignment: .top) { ErrorBanner() }
    }

    @ViewBuilder
    private var content: some View {
        switch route {
        case .library:
            LibraryDestination()
                .zSheetPresentation(detents: [.medium, .large])
        case .scene(let id):
            SceneSheet(sceneId: id)
                .zSheetPresentation()
        case .connections(let host):
            ActivitySheet(initialHost: host)
                .zSheetPresentation()
        case .today:
            TodayCardView()
                .background(ZTokens.Colors.screenBg.ignoresSafeArea())
        }
    }
}

/// 引擎错误：顶部横幅，与资料库类页面共用 PageErrorBanner（REVIEW L-P2-11：错误一律走横幅，成功 / 撤销走吐司）。
/// 把 AppModel.lastError 桥成 PageError，3 秒后收起。
@MainActor
private struct ErrorBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Color.clear
            .frame(height: 0)
            .frame(maxWidth: .infinity)
            .pageErrorBanner(binding)
    }

    private var binding: Binding<PageError?> {
        Binding(
            get: { model.lastError.map { bannerError(for: $0) } },
            set: { if $0 == nil { model.lastError = nil } }
        )
    }

    /// 同一个 ZephyrError 每次 get 都要得到同一个 PageError.id，否则横幅每帧重建、计时器反复重启。
    private static var cache: (ZephyrError, PageError)?
    private static func pageError(for e: ZephyrError) -> PageError {
        if let c = cache, c.0 == e { return c.1 }
        let p = PageError(e.userMessage)
        cache = (e, p)
        return p
    }

    /// §27.e ②：kernel_unsupported 带「改用 mihomo 连接」（用户点了才改设置并连接，不自动回落）。
    private func bannerError(for e: ZephyrError) -> PageError {
        guard e.code == .kernelUnsupported else { return Self.pageError(for: e) }
        if let c = Self.cache, c.0 == e { return c.1 }
        let model = self.model
        let p = PageError(e.userMessage, retryTitle: ZL.tr("改用 mihomo 连接")) { Task { await model.switchToMihomoAndConnect() } }
        Self.cache = (e, p)
        return p
    }
}

#if DEBUG
#Preview("Root") {
    RootView(model: .preview())
}
#endif
