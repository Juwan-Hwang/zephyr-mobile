// ZServiceMark — 解锁检测里服务的官方 Logo（copy-3.0 §24，与桌面 ui/unlock/mark.js + styles.css `.ul-mark` 一致）。
// - 文件在 Resources/UnlockLogos.xcassets（apps/ios/scripts/gen-unlock-logos.py 从 contract/unlock-logos/ 拷入；SVG 保留矢量），
//   id → 浅 / 深文件、fit、mark、hue 见 ZServiceMarkTable.swift。浅 / 深按当前配色选文件。
// - fit：glyph 在中性底板上 20pt；padded（自带圆盘或留白）26pt；wide 23×20pt；tile 铺满底板；
//   bare 不加底板（Netflix 不得放进容器）22pt。底板 30pt、圆角 9pt，浅色白底、深色白 7%，带 1pt 描边。
// - 表里没有该 id、或图片加载失败：回退 mark 字母 + hue 着色的字母图标（不在表里时取名称首字母、hue 220，同桌面默认）。
// - 装饰性（服务名就在旁边），读屏跳过。

import SwiftUI
import UIKit

public struct ZServiceMark: View {
    public enum Fit: String, Sendable { case glyph, padded, wide, tile, bare }

    public struct Spec: Sendable, Equatable {
        public let mark: String
        public let hue: Double
        public let fit: Fit
        public let light: String
        public let dark: String
    }

    static let size: CGFloat = 30
    static let radius: CGFloat = 9

    private let serviceId: String
    private let name: String
    @Environment(\.colorScheme) private var colorScheme

    public init(serviceId: String, name: String) {
        self.serviceId = serviceId
        self.name = name
    }

    /// 该服务的定义（表里没有时为 nil）。
    public static func spec(for id: String) -> Spec? { table[id] }

    /// 当前配色下要画的 imageset 名；没有定义或资源缺失（加载失败）时为 nil，走字母回退。
    static func asset(for id: String, dark: Bool) -> String? {
        guard let s = table[id] else { return nil }
        let name = dark ? s.dark : s.light
        return UIImage(named: name, in: .module, compatibleWith: nil) == nil ? nil : name
    }

    public var body: some View {
        let dark = colorScheme == .dark
        Group {
            if let spec = Self.table[serviceId], let asset = Self.asset(for: serviceId, dark: dark) {
                logo(spec, asset: asset, dark: dark)
            } else {
                letter(mark: Self.table[serviceId]?.mark ?? String(name.prefix(1)).uppercased(),
                       hue: Self.table[serviceId]?.hue ?? 220, dark: dark)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func logo(_ spec: Spec, asset: String, dark: Bool) -> some View {
        let image = Image(asset, bundle: .module).resizable().interpolation(.high)
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        switch spec.fit {
        case .bare:
            image.aspectRatio(contentMode: .fit).frame(width: 22, height: 22)
        case .tile:
            image.aspectRatio(contentMode: .fill)
                .frame(width: Self.size, height: Self.size)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Self.plateStroke(dark: dark), lineWidth: 1))
        case .glyph, .padded, .wide:
            let w: CGFloat = spec.fit == .padded ? 26 : spec.fit == .wide ? 23 : 20
            let h: CGFloat = spec.fit == .padded ? 26 : 20
            image.aspectRatio(contentMode: .fit)
                .frame(width: w, height: h)
                .frame(width: Self.size, height: Self.size)
                .background(shape.fill(dark ? Color.white.opacity(0.07) : Color.white))
                .clipShape(shape)
                .overlay(shape.strokeBorder(Self.plateStroke(dark: dark), lineWidth: 1))
        }
    }

    private func letter(mark: String, hue: Double, dark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        return Text(verbatim: mark)
            .font(.system(size: mark.count > 2 ? 9 : 11, weight: .bold))
            .kerning(-0.2)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(dark ? Self.hsl(hue, 0.80, 0.78) : Self.hsl(hue, 0.55, 0.34))
            .frame(width: Self.size, height: Self.size)
            .background(shape.fill(dark ? Self.hsl(hue, 0.60, 0.60, 0.14) : Self.hsl(hue, 0.70, 0.50, 0.12)))
            .overlay(shape.strokeBorder(dark ? Self.hsl(hue, 0.60, 0.70, 0.16) : Self.hsl(hue, 0.60, 0.45, 0.18), lineWidth: 1))
    }

    static func plateStroke(dark: Bool) -> Color {
        dark ? Color.white.opacity(0.10) : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.10)
    }

    /// CSS hsl()：h 0–360，s / l / a 0–1。
    static func hsl(_ h: Double, _ s: Double, _ l: Double, _ a: Double = 1) -> Color {
        let c = (1 - abs(2 * l - 1)) * s
        let hp = (h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1))
        let (r, g, b): (Double, Double, Double) = switch hp {
        case ..<1: (c, x, 0)
        case ..<2: (x, c, 0)
        case ..<3: (0, c, x)
        case ..<4: (0, x, c)
        case ..<5: (x, 0, c)
        default: (c, 0, x)
        }
        let m = l - c / 2
        return Color(red: r + m, green: g + m, blue: b + m).opacity(a)
    }
}

#if DEBUG
#Preview("解锁 Logo") {
    ZPreviewCanvas {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(36)), count: 7), spacing: 10) {
            ForEach(ZServiceMark.table.keys.sorted(), id: \.self) { id in
                ZServiceMark(serviceId: id, name: id)
            }
            ZServiceMark(serviceId: "unknown", name: "zeta")
        }
    }
}
#endif
