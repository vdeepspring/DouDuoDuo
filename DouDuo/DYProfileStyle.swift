// 个人主页和作者主页共用的外观：磨砂背景、栏目条、作品列数、点开放大用的锚点
import CoreImage
import SwiftUI
import UIKit

// MARK: - 背景图

/// 主页背景用的图，后台算好存着，滚动时只搬位置、不再算模糊
struct DYProfileArt {
    /// 顶上那张：只蒙很薄一层磨砂，一眼看得出拍的是什么（用户嫌再糊就看不清）
    let banner: UIImage
    /// 铺满整页的底色：同一张图糊到只剩颜色
    let tint: UIImage
    /// 图偏暗或中等亮度：上面的字用白色
    let dark: Bool
    /// 没有封面、拿头像的颜色铺的：再淡一点
    let fromAvatar: Bool
}

@MainActor
enum DYProfileArtStore {
    private final class Box { let art: DYProfileArt; init(_ art: DYProfileArt) { self.art = art } }
    private static let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.countLimit = 12
        return c
    }()

    /// 有封面用封面，没有就用头像
    static func source(_ user: DYUser?) -> (url: URL, avatar: Bool)? {
        guard let user else { return nil }
        if let u = web(user.cover) { return (u, false) }
        return web(user.avatar).map { ($0, true) }
    }

    private static func web(_ s: String?) -> URL? {
        guard let s, !s.isEmpty, let url = URL(string: s), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }
        return url
    }

    static func cached(_ user: DYUser?) -> DYProfileArt? {
        source(user).flatMap { cache.object(forKey: $0.url.absoluteString as NSString)?.art }
    }

    static func load(_ user: DYUser?) async -> DYProfileArt? {
        if let hit = cached(user) { return hit }
        guard let source = source(user) else { return nil }
        if let art = await make(source.url, avatar: source.avatar) {
            cache.setObject(Box(art), forKey: source.url.absoluteString as NSString)
            return art
        }
        // 封面拉不到就退回头像，别整页没颜色
        guard !source.avatar, let avatar = web(user?.avatar) else { return nil }
        return await make(avatar, avatar: true)
    }

    private static func make(_ url: URL, avatar: Bool) async -> DYProfileArt? {
        guard let image = await ImageCache.shared.loadThumb(url, maxPixel: avatar ? 240 : 900)?.cgImage else { return nil }
        return await Task.detached(priority: .userInitiated) { DYProfileArtRenderer.render(image, avatar: avatar) }.value
    }
}

private enum DYProfileArtRenderer {
    static let context = CIContext(options: [.cacheIntermediates: false])

    static func render(_ image: CGImage, avatar: Bool) -> DYProfileArt? {
        // 磨砂的粗细按图片宽度算：图大图小，铺到屏幕上看着一样
        let width = CGFloat(image.width)
        guard let banner = blurred(image, radius: width * (avatar ? 0.16 : 0.0012)),
              let tint = blurred(small(image) ?? image, radius: 12) else { return nil }
        return DYProfileArt(banner: UIImage(cgImage: banner), tint: UIImage(cgImage: tint),
                            dark: brightness(image) < 0.6, fromAvatar: avatar)
    }

    private static func blurred(_ image: CGImage, radius: CGFloat) -> CGImage? {
        let input = CIImage(cgImage: image)
        return context.createCGImage(input.clampedToExtent().applyingGaussianBlur(sigma: radius), from: input.extent)
    }

    private static func small(_ image: CGImage) -> CGImage? {
        draw(image, width: 96, height: max(1, 96 * image.height / max(image.width, 1)))?.makeImage()
    }

    private static func draw(_ image: CGImage, width: Int, height: Int) -> CGContext? {
        guard let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.interpolationQuality = .medium
        c.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return c
    }

    /// 平均亮度，0 黑 1 白
    private static func brightness(_ image: CGImage) -> Double {
        let n = 16
        guard let c = draw(image, width: n, height: n), let data = c.data else { return 1 }
        let px = data.bindMemory(to: UInt8.self, capacity: n * n * 4)
        var sum = 0.0
        for i in 0..<(n * n) {
            sum += 0.2126 * Double(px[i * 4]) + 0.7152 * Double(px[i * 4 + 1]) + 0.0722 * Double(px[i * 4 + 2])
        }
        return sum / Double(n * n) / 255
    }
}

/// 整页背景：底下一片从封面取的颜色不动，上面的磨砂封面跟着页面走、往下化进这片颜色，右侧系统栏底下也铺满
struct DYProfileBackdrop: View {
    let art: DYProfileArt?
    let scroll: DYMineScroll
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let height = scroll.bannerHeight + 100 + max(0, -scroll.offset)
            ZStack(alignment: .top) {
                Color.ddBackground
                if let art {
                    Image(uiImage: art.tint).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                        .saturation(0.8)
                        .overlay(Color.ddBackground.opacity(0.86))
                    Image(uiImage: art.banner).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: height).clipped()
                        .overlay((scheme == .dark || art.dark ? Color.black : .white).opacity(art.fromAvatar ? 0.35 : 0.1))
                        .mask {
                            LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.65),
                                                   .init(color: .black.opacity(0.45), location: 0.84), .init(color: .clear, location: 1)],
                                           startPoint: .top, endPoint: .bottom)
                        }
                        .offset(y: -max(0, scroll.offset))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transaction { $0.animation = nil }
    }
}

/// 背景图基本不糊了，字压在树枝、人脸这种花的地方会看不清：字的四周垫一圈跟字色相反的柔光，不用再把图压暗
struct DYProfileHalo: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let glow: Color = scheme == .dark ? .black : .white
        content
            .shadow(color: glow.opacity(0.9), radius: 1.5)
            .shadow(color: glow.opacity(0.7), radius: 5)
    }
}

extension View {
    /// 资料区的字色跟着背景图的明暗走，不跟系统深浅色死绑
    @ViewBuilder func dyProfileInk(_ art: DYProfileArt?) -> some View {
        if art?.dark == true { environment(\.colorScheme, .dark) } else { self }
    }

    /// 背景图：先用缓存里的，没有就后台算好再淡入
    func dyProfileArt(_ user: DYUser?, into art: Binding<DYProfileArt?>) -> some View {
        task(id: DYProfileArtStore.source(user)?.url) {
            if let hit = DYProfileArtStore.cached(user) { art.wrappedValue = hit; return }
            let made = await DYProfileArtStore.load(user)
            guard !Task.isCancelled, user != nil else { return }
            withAnimation(.easeOut(duration: 0.25)) { art.wrappedValue = made }
        }
    }
}

// MARK: - 尺寸和列数

enum DYProfileMetrics {
    static let inset: CGFloat = 16
    static let spacing: CGFloat = 8
    static let corner: CGFloat = 12

    /// 资料区离屏幕顶多远。Duo 的状态栏和按钮在右侧竖栏，顶上没有东西要躲；在顶上的机型让开它们
    @MainActor static func top(safeTop: CGFloat) -> CGFloat {
        DYDuoMetrics.windowRightInset > 0 || DYDuoMetrics.windowLeftInset > 0 ? 24 : safeTop + 8
    }
}

/// 作品排几列：外屏和窄栏 3 列，内屏 4 列；半折叠时左右各两列，中间让开折痕
struct DYProfileColumns: Equatable {
    var count = 3
    /// 半折叠：左半边每格宽、折痕处的空当、右半边每格宽
    var fold: [CGFloat]?
    /// 半折叠时左右两边每格宽窄不同，同一行统一用这个高度，不然参差不齐；平时按 3:4 走
    var cellHeight: CGFloat? { fold.map { ($0[0] + $0[2]) / 2 * 4 / 3 } }

    @MainActor static func fit(_ geo: GeometryProxy) -> DYProfileColumns {
        let width = geo.size.width
        guard width > 600 else { return DYProfileColumns() }
        guard let hinge = DYDuoMetrics.hingeSplit(geo), hinge.book else { return DYProfileColumns(count: 4) }
        let left = min(hinge.video.maxX, hinge.panel.maxX), right = max(hinge.video.minX, hinge.panel.minX)
        let gap = right - left + DYProfileMetrics.inset
        let l = (left - DYProfileMetrics.inset - DYProfileMetrics.spacing * 2) / 2
        let r = (width - DYProfileMetrics.inset - right - DYProfileMetrics.spacing * 2) / 2
        guard l > 80, r > 80 else { return DYProfileColumns(count: 4) }
        return DYProfileColumns(count: 4, fold: [l, gap, r])
    }

    var items: [GridItem] {
        guard let fold else { return Array(repeating: GridItem(.flexible(), spacing: DYProfileMetrics.spacing), count: count) }
        return [GridItem(.fixed(fold[0]), spacing: DYProfileMetrics.spacing), GridItem(.fixed(fold[0]), spacing: fold[1]),
                GridItem(.fixed(fold[2]), spacing: DYProfileMetrics.spacing), GridItem(.fixed(fold[2]))]
    }
}

extension View {
    func dyProfileColumns(_ columns: Binding<DYProfileColumns>) -> some View {
        background {
            GeometryReader { geo in
                Color.clear.onChange(of: DYProfileColumns.fit(geo), initial: true) { _, now in columns.wrappedValue = now }
            }
        }
    }
}

// MARK: - 从格子放大

/// 点开作品时从那一格放大、返回时缩回最后看的那一格。记着每条作品的格子此刻在哪
@MainActor
final class DYZoomAnchors {
    private final class Weak { weak var view: DYZoomAnchorView?; init(_ v: DYZoomAnchorView) { view = v } }
    private var views: [String: Weak] = [:]
    private weak var lit: DYZoomAnchorView?

    fileprivate func add(_ view: DYZoomAnchorView) { views[view.id] = Weak(view) }
    fileprivate func remove(_ view: DYZoomAnchorView) { if views[view.id]?.view === view { views[view.id] = nil } }

    /// 系统转场随时会来问。格子不在屏上就回 nil，系统从中间缩
    func view(_ id: String?) -> UIView? {
        guard let id, let v = views[id]?.view, v.window != nil || v.superview != nil else { return nil }
        if lit !== v { lit?.image = nil }
        v.image = v.cover.flatMap { ImageCache.shared.memoryCached($0) }
        lit = v
        return v
    }

    /// 转场完：把垫上去的封面收掉，露出原来的格子
    func settle() { lit?.image = nil; lit = nil }
}

final class DYZoomAnchorView: UIImageView {
    fileprivate(set) var id = ""
    fileprivate(set) var cover: URL?
}

struct DYZoomAnchor: UIViewRepresentable {
    let id: String
    let cover: URL?
    let corner: CGFloat
    let anchors: DYZoomAnchors

    func makeCoordinator() -> DYZoomAnchors { anchors }
    func makeUIView(context: Context) -> DYZoomAnchorView {
        let v = DYZoomAnchorView()
        v.contentMode = .scaleAspectFill
        v.clipsToBounds = true
        v.layer.cornerCurve = .continuous
        v.isUserInteractionEnabled = false
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return v
    }
    func updateUIView(_ v: DYZoomAnchorView, context: Context) {
        if v.id != id { anchors.remove(v); v.id = id }
        v.cover = cover
        v.layer.cornerRadius = corner
        anchors.add(v)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DYZoomAnchorView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    static func dismantleUIView(_ v: DYZoomAnchorView, coordinator: DYZoomAnchors) { coordinator.remove(v) }
}
