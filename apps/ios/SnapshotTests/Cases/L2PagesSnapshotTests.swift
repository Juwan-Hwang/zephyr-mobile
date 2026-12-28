// 订阅（原型 24）、设置（25）、资料库（13）、引导（01–03）、节点详情解锁检测（§24）快照。

import SwiftUI
import XCTest
import ZephyrDesign
import ZephyrFeatures
import ZephyrKit
import ZephyrMock

@MainActor
final class L2PagesSnapshotTests: XCTestCase {

    private func pushed<Content: View>(_ content: Content) -> some View {
        NavigationStack { content }
    }

    func testSubscriptions() async {
        await zAssertSnapshots(named: "subscriptions", variants: ZSnapshotVariant.standardPlusAccent(.green) + ZSnapshotVariant.languages + ZSnapshotVariant.multilingual, settle: 0.8) { variant in
            let engine = await SnapshotFixtures.engine(accent: variant.accent)
            return pushed(SubscriptionsView(engine: engine, now: { MockClock.prototypeMillis }))
        }
    }

    func testSettings() async {
        await zAssertSnapshots(named: "settings", variants: ZSnapshotVariant.standardPlusAccent(.orange, light: true) + ZSnapshotVariant.languages + ZSnapshotVariant.multilingual, settle: 0.8) { variant in
            let engine = await SnapshotFixtures.engine(accent: variant.accent)
            return pushed(SettingsView(engine: engine))
        }
    }

    func testLibrarySheet() async {
        await zAssertSnapshots(named: "library", variants: ZSnapshotVariant.standardPlusAccent(.pink) + ZSnapshotVariant.multilingual, settle: 0.8) { variant in
            let engine = await SnapshotFixtures.engine(accent: variant.accent)
            return LibrarySheet(engine: engine, onOpen: { _ in })
        }
    }

    /// 契约 §24：节点详情里的解锁检测面板。已连接、已检测（Mock 固定样本 5 条：可用 / 官方拒绝 / 仅自制剧 / 推断且规则过期 / 待定）；
    /// 未连接时按钮禁用并提示连接后可检测。
    func testUnlockPanel() async {
        let node: NodeId = 100_000_000
        await zAssertSnapshots(named: "unlock", variants: [.dark, .light, .englishDark], layout: .fitWidthAfterSettle(393), settle: 0.8) { variant in
            let engine = await SnapshotFixtures.engine(accent: variant.accent)
            _ = try? await engine.runUnlockCheck(nodeId: node, ids: [])
            return UnlockPanel(engine: engine, nodeId: node)
                .padding(.horizontal, ZTokens.Layout.pageMargin)
                .padding(.bottom, ZTokens.Space.n5)
        }
        await zAssertSnapshots(named: "unlock-offline", variants: [.dark], layout: .fitWidthAfterSettle(393), settle: 0.8) { variant in
            let engine = await SnapshotFixtures.engine(connected: false, accent: variant.accent)
            return UnlockPanel(engine: engine, nodeId: node)
                .padding(.horizontal, ZTokens.Layout.pageMargin)
                .padding(.bottom, ZTokens.Space.n5)
        }
    }

    /// 引导从未连接、无订阅的引擎开始（原型 01 第一次打开）。
    func testOnboarding() async {
        await zAssertSnapshots(named: "onboarding", variants: ZSnapshotVariant.standardPlusAccent(.green, light: true) + ZSnapshotVariant.languages + ZSnapshotVariant.multilingual, settle: 0.8) { variant in
            let engine = await SnapshotFixtures.engine(connected: false, accent: variant.accent)
            return OnboardingView(engine: engine, onFinish: {})
        }
    }
}
