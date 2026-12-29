import Accelerate
import AVFoundation
import SwiftUI
import UIKit

// 环境光：画面没铺满时，留边里放画面的镜像，糊开、往外渐暗，跟着画面变色。
// 省电和跟手靠这几条，改的时候别丢：
// 1. 向播放器直接要约 96px 宽的小图，用视频原生的 420v：要别的格式，系统会先把原尺寸整张转一遍；
// 2. 跟着视频的帧走：按下一帧的上屏时刻提前几毫秒算好，跟画面同一次合成，不慢半拍也不多合成一遍；
// 3. 每秒最多 30 次，画面变化小降到 15 次，一有大变化马上回来。平滑在这里做，不用系统动画（动画会让整屏一直重合成）；
// 4. 镜像、压暗、接缝渐变算进同一张小图，模糊只算留边那几条；屏幕上只有那几条图层，不挂遮罩；
// 5. 还没划到的那条，首帧一解码好就先算好留边（只算这一帧），划进来时画面和光是同一帧，不从封面跳过去；
// 6. 暂停、滑走、画面铺满、画面没变时不算；微热减半，发热或低电量模式停掉，退回封面。

/// 整页小图里每个像素从画面哪一点取色、压多暗、透多少。只跟尺寸有关，尺寸不变就不重算
struct DYAmbientMap {
    /// 盖进画面里多宽。只够藏住小图的锯齿，不拿它遮接缝：
    /// 接缝靠“贴边不糊、越远越糊”接上，宽了就挡画面，还会看出一条带子
    static let band: CGFloat = 3
    /// 整页小图的长边
    static let longSide: CGFloat = 160
    /// 三档模糊（pt），每个像素按离画面多远在相邻两档之间取
    static let blurs: [CGFloat] = [3.5, 10, 28]
    /// 最外沿的亮度
    static let edgeGain: Float = 0.6

    let width: Int, height: Int
    let sourceWidth: Int, sourceHeight: Int
    let index: [Int32]
    let gain: [Float]
    let alpha: [Float]
    /// 用哪两档模糊：0…2，整数部分是低的那档
    let blur: [Float]
    /// 每 1/12 秒往新画面走多少：贴边几乎当场到，远处稍微缓一缓防闪
    let follow: [Float]
    /// 三档模糊的核（奇数）
    let kernels: [UInt32]
    /// 看得见的像素（alpha > 0），算图只算这些
    let live: [Int32]
    /// 要做模糊的几块（小图坐标 x、y、宽、高），盖住全部 live
    let patches: [(x: Int, y: Int, w: Int, h: Int)]
    /// 每个像素的抖动（±0.5 级）：暗部渐变不出一圈圈色带
    let dither: [Float]
    /// 屏幕上要贴图的几条（页面坐标），互不重叠。
    /// 只有盖进画面的窄边要透明，留边都不透明：整条带透明的话，视频每出一帧都要重新混合一大片
    struct Strip: Equatable { let rect: CGRect, solid: Bool }
    let strips: [Strip]

    static func gaps(page: CGSize, video: CGRect) -> UIEdgeInsets {
        func gap(_ v: CGFloat) -> CGFloat { v > 2 ? v : 0 }
        return UIEdgeInsets(top: gap(video.minY), left: gap(video.minX),
                            bottom: gap(page.height - video.maxY), right: gap(page.width - video.maxX))
    }

    init?(page: CGSize, video: CGRect, sourceWidth: Int, sourceHeight: Int) {
        guard page.width > 1, page.height > 1, video.width > 1, video.height > 1, sourceWidth > 1, sourceHeight > 1 else { return nil }
        let gap = Self.gaps(page: page, video: video)
        guard gap != .zero else { return nil }
        let k = Self.longSide / max(page.width, page.height)
        let w = max(2, Int((page.width * k).rounded())), h = max(2, Int((page.height * k).rounded()))
        width = w; height = h
        self.sourceWidth = sourceWidth; self.sourceHeight = sourceHeight
        kernels = Self.blurs.map { UInt32(max(3, Int($0 * k * 4.9))) | 1 }

        /// 一个方向上：取色位置、离画面多远（占留边的比例）、离要化开的边多近
        func axis(_ n: Int, _ length: CGFloat, _ lo: CGFloat, _ size: CGFloat, _ source: Int, _ before: CGFloat, _ after: CGFloat)
            -> [(at: Int, out: CGFloat, far: CGFloat, depth: CGFloat)] {
            (0..<n).map { i in
                let p = (CGFloat(i) + 0.5) * length / CGFloat(n)
                var t = ((p - lo) / size).truncatingRemainder(dividingBy: 2)
                if t < 0 { t += 2 }
                if t > 1 { t = 2 - t }
                let out = p < lo ? (lo - p) / max(before, 1) : p > lo + size ? (p - lo - size) / max(after, 1) : 0
                let depth = min(before > 0 ? p - lo : .infinity, after > 0 ? lo + size - p : .infinity)
                return (min(source - 1, Int(t * CGFloat(source))), min(1, out), max(0, lo - p, p - lo - size), depth)
            }
        }
        let xs = axis(w, page.width, video.minX, video.width, sourceWidth, gap.left, gap.right)
        let ys = axis(h, page.height, video.minY, video.height, sourceHeight, gap.top, gap.bottom)
        func smooth(_ v: CGFloat) -> CGFloat { let c = min(1, max(0, v)); return c * c * (3 - 2 * c) }
        var index = [Int32](), gain = [Float](), alpha = [Float](), blur = [Float](), follow = [Float]()
        index.reserveCapacity(w * h); gain.reserveCapacity(w * h); alpha.reserveCapacity(w * h)
        for y in ys {
            for x in xs {
                index.append(Int32(y.at * sourceWidth + x.at))
                gain.append(1 - (1 - Self.edgeGain) * Float(smooth(max(x.out, y.out))))
                // 画面里头一格还是不透明的：渐变要是从边界上开始，插值会让边界外透出一道暗线
                alpha.append(Float(smooth(1 - (min(x.depth, y.depth) - 1 / k) / Self.band)))
                // 离画面越远越糊：60pt 开外到头
                let want = Self.blurs[0] + max(x.far, y.far) * 0.42
                let level = want < Self.blurs[1] ? (want - Self.blurs[0]) / (Self.blurs[1] - Self.blurs[0])
                    : 1 + min(1, (want - Self.blurs[1]) / (Self.blurs[2] - Self.blurs[1]))
                blur.append(Float(level))
                follow.append(0.98 - 0.13 * Float(level / 2))
            }
        }
        self.index = index; self.gain = gain; self.alpha = alpha; self.blur = blur; self.follow = follow
        live = alpha.indices.filter { alpha[$0] > 0 }.map(Int32.init)

        let b = Self.band + 2 / k   // 多留一格，渐变走完才到图层边
        let top = gap.top > 0 ? video.minY + b : 0, bottom = gap.bottom > 0 ? video.maxY - b : page.height
        let left = gap.left > 0 ? video.minX + b : 0, right = gap.right > 0 ? video.maxX - b : page.width
        let inTop = gap.top > 0 ? video.minY : 0, inBottom = gap.bottom > 0 ? video.maxY : page.height
        let inLeft = gap.left > 0 ? video.minX : 0, inRight = gap.right > 0 ? video.maxX : page.width
        func ring(_ outer: CGRect, _ inner: CGRect, solid: Bool) -> [Strip] {
            [CGRect(x: outer.minX, y: outer.minY, width: outer.width, height: inner.minY - outer.minY),
             CGRect(x: outer.minX, y: inner.maxY, width: outer.width, height: outer.maxY - inner.maxY),
             CGRect(x: outer.minX, y: inner.minY, width: inner.minX - outer.minX, height: inner.height),
             CGRect(x: inner.maxX, y: inner.minY, width: outer.maxX - inner.maxX, height: inner.height)]
                .filter { $0.width > 0.5 && $0.height > 0.5 }.map { Strip(rect: $0, solid: solid) }
        }
        let edge = CGRect(x: inLeft, y: inTop, width: inRight - inLeft, height: inBottom - inTop)
        strips = ring(CGRect(origin: .zero, size: page), edge, solid: true)
            + ring(edge, CGRect(x: left, y: top, width: right - left, height: bottom - top), solid: false)
        patches = [CGRect(x: 0, y: 0, width: page.width, height: top),
                   CGRect(x: 0, y: bottom, width: page.width, height: page.height - bottom),
                   CGRect(x: 0, y: top, width: left, height: bottom - top),
                   CGRect(x: right, y: top, width: page.width - right, height: bottom - top)]
            .filter { $0.width > 0.5 && $0.height > 0.5 }.map { r in
            let x0 = max(0, Int(r.minX * k) - 1), y0 = max(0, Int(r.minY * k) - 1)
            return (x0, y0, min(w, Int((r.maxX * k).rounded(.up)) + 1) - x0, min(h, Int((r.maxY * k).rounded(.up)) + 1) - y0)
        }
        // 交错梯度噪声：相邻像素错得开，没有颗粒团
        dither = (0..<w * h).map { i in
            let v = 0.06711056 * Double(i % w) + 0.00583715 * Double(i / w)
            let n = 52.9829189 * (v - v.rounded(.down))
            return Float(n - n.rounded(.down)) - 0.5
        }
    }
}

/// 取帧、算图都在自己的后台队列，主线程只换图。每个播放页一个
final class DYAmbientEngine: @unchecked Sendable {
    static let rate: Double = 30
    /// 微热，或者画面变化小
    static let warmRate: Double = 15
    private static let sourceWidth = 96

    private let queue = DispatchQueue(label: "douduo.ambient", qos: .utility)
    // 下面这些只在 queue 上读写
    private var output: AVPlayerItemVideoOutput?
    private var map: DYAmbientMap?
    private var page = CGSize.zero, video = CGRect.zero
    private var cover: CGImage?
    private var target: [Float] = []
    private var shown: [Float] = []
    private var settled = true
    private var hasFrame = false
    private var wanted = false
    private var timer: DispatchSourceTimer?
    /// 正在一拍一拍地走
    private var ticking = false
    private var lastStep: CFTimeInterval = 0
    /// 上一帧在片子里的时刻、帧长（秒）；连着几次没等到新帧
    private var lastPTS = -1.0
    private var frameLength = 1.0 / 30
    private var misses = 0
    /// 这一次隔了几帧才去取
    private var stride = 1.0
    /// 算一次图要多久：提前这么久动手，正好赶上那一帧上屏
    private var cost = 0.002
    /// 从封面换到真实画面：到这个时刻之前慢慢过去，不硬切
    private var easeUntil: CFTimeInterval = 0
    /// 屏幕外等首帧的批次号，换了播放器或开播就作废
    private var priming = 0
    private var primeWaiting = false
    /// 画面连着多少次变化都很小
    private var calm = 0
    /// map.follow 换算成这一步该走多少，步长（毫秒）变了才重算
    private var pace: [Float] = []
    private var paceKey = 0
    /// 喂图的（直播）：两张图隔一两秒，过渡放慢一点，看着是连着变的
    private var drifts = false
    /// 取来的小图转成 RGB
    private var small: [UInt32] = []
    private var smallSize = (0, 0)
    /// 每个像素在取来的小图里的字节位置
    private var offsets: [Int32] = []
    private var offsetShape: [Int] = []
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private var colorSpace = DYAmbientEngine.sRGB
    /// 主线程上换图；只在主线程设
    @MainActor var onImage: ((_ clear: CGImage, _ solid: CGImage, [DYAmbientMap.Strip], CGSize, CGRect) -> Void)?

    // 每个 item 挂一个输出，只在主线程读写
    @MainActor private var outputs = NSMapTable<AVPlayerItem, AVPlayerItemVideoOutput>.weakToStrongObjects()

    @MainActor private weak var using: AVPlayerItemVideoOutput?

    deinit { timer?.cancel() }

    // MARK: 主线程入口

    /// 必须在播放器还停着时挂：起播中给 item 加输出会让播放管线重建，画面和声音一起顿一下
    @MainActor func attach(_ item: AVPlayerItem?, aspect: Double) {
        guard let item, outputs.object(forKey: item) == nil, !DDPerfExperiment.off("AMBIENT") else { return }
        let w = Self.sourceWidth, h = aspect > 0 ? max(16, min(256, Int(Double(w) / aspect / 2) * 2)) : 128
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            // 视频原生就是这个格式：要 BGRA 或 FullRange，系统得先把原尺寸整张转一遍再缩，占用高一截
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        item.add(out)
        outputs.setObject(out, forKey: item)
    }

    /// 换播放器 / 换 item 后指到现在这一个
    @MainActor func use(_ item: AVPlayerItem?) {
        let out = item.flatMap { outputs.object(forKey: $0) }
        guard out !== using else { return }
        using = out
        queue.async { [self] in
            output = out; lastPTS = -1; frameLength = 1.0 / 30; stride = 1; calm = 0
            priming += 1; primeWaiting = false
            retime()
        }
    }

    /// 播放器要还给预热池或拆掉
    @MainActor func detach() {
        for case let item as AVPlayerItem in outputs.keyEnumerator().allObjects {
            if let out = outputs.object(forKey: item) { item.remove(out) }
        }
        outputs.removeAllObjects()
        using = nil
        queue.async { [self] in output = nil; hasFrame = false; priming += 1; primeWaiting = false }
    }

    @MainActor func place(page: CGSize, video: CGRect) {
        queue.async { [self] in
            guard page != self.page || video != self.video else { return }
            self.page = page; self.video = video
            map = nil
            rebuild()
        }
    }

    @MainActor func setCover(_ image: CGImage?) {
        queue.async { [self] in
            cover = image
            if !hasFrame { showCover(jump: true) }
        }
    }

    /// 直播：VLC 不给像素，只能隔一会儿截一张小图喂进来。两张之间慢慢过渡，看着是连着变的
    /// 返回跟上一张比变没变，没怎么变就可以隔久一点再截
    @discardableResult
    @MainActor func follow(_ image: CGImage) async -> Bool {
        await withCheckedContinuation { done in
            queue.async { [self] in
                guard !hasFrame else { return done.resume(returning: true) }
                if !drifts { drifts = true; paceKey = 0 }
                cover = Self.shrunk(image)
                let before = target
                showCover(jump: shown.isEmpty)
                var sum: Float = 0
                if before.count == target.count, let map { for at in map.live { sum += abs(before[Int(at) * 3 + 1] - target[Int(at) * 3 + 1]) } }
                retime()
                done.resume(returning: before.count != target.count || sum / Float(max(1, map?.live.count ?? 1)) > 4)
            }
        }
    }

    /// 缩到 16 格宽：小图比画面晚一两秒，贴边留着清楚的倒影会跟画面对不上，只要色块
    private static func shrunk(_ image: CGImage) -> CGImage {
        let w = 16, h = max(4, 16 * image.height / max(1, image.width))
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return image }
        c.interpolationQuality = .high
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage() ?? image
    }

    /// 当前页且正在播才取帧
    @MainActor func run(_ on: Bool) {
        queue.async { [self] in
            wanted = on
            retime()
        }
    }

    // MARK: 后台队列

    private func rebuild() {
        let rows = video.height > 0 && video.width > 0 ? max(16, min(256, Int(CGFloat(Self.sourceWidth) * video.height / video.width))) : 0
        map = DYAmbientMap(page: page, video: video, sourceWidth: Self.sourceWidth, sourceHeight: rows)
        shown = []; target = []; paceKey = 0; offsets = []
        let (w, h) = smallSize
        if hasFrame, let map, w > 0, small.count == w * h {
            // 只是换了位置（开合评论、转屏）：拿最近一帧重算，先退回封面会闪一下
            small.withUnsafeBytes { aim($0.baseAddress!, width: w, height: h, rowBytes: w * 4, map: map) }
            shown = target; settled = true
            publish(map)
        } else {
            hasFrame = false
            showCover(jump: true)
        }
        retime()
    }

    private func showCover(jump: Bool) {
        guard let map, let cover else { return }
        colorSpace = Self.sRGB
        let w = map.sourceWidth, h = map.sourceHeight
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        raw.withUnsafeMutableBytes { p in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: Self.sRGB, bitmapInfo: info) else { return }
            c.interpolationQuality = .medium
            let k = max(CGFloat(w) / CGFloat(cover.width), CGFloat(h) / CGFloat(cover.height))
            let s = CGSize(width: CGFloat(cover.width) * k, height: CGFloat(cover.height) * k)
            c.draw(cover, in: CGRect(x: (CGFloat(w) - s.width) / 2, y: (CGFloat(h) - s.height) / 2, width: s.width, height: s.height))
        }
        raw.withUnsafeBytes { aim($0.baseAddress!, width: w, height: h, rowBytes: w * 4, map: map) }
        if jump { shown = target; settled = true; publish(map) } else { settled = false }
    }

    private var powerAllows: Bool {
        let info = ProcessInfo.processInfo
        return !info.isLowPowerModeEnabled && info.thermalState.rawValue <= ProcessInfo.ThermalState.fair.rawValue
    }

    /// 还没划到的这条：等它停着的那一帧解码好，取来算好留边。
    /// 取到以后再看一小会儿：续播的会先出片头、再跳到上次的位置
    private func prime() {
        guard !primeWaiting, !wanted, !hasFrame, output != nil, map != nil, powerAllows else { return }
        priming += 1; primeWaiting = true
        peek(priming, tries: 0, found: 0)
    }

    private func peek(_ token: Int, tries: Int, found: Int) {
        guard token == priming else { return }
        guard !wanted, let output, let map, tries < 60, found < 8 else { primeWaiting = false; return }
        let t = output.itemTime(forHostTime: CACurrentMediaTime())
        var got = found > 0 ? found + 1 : 0
        if t.isNumeric, output.hasNewPixelBuffer(forItemTime: t), let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
            take(pb, map: map)
            shown = target; settled = true
            publish(map)
            got = max(1, got)
        }
        // 前一秒勤一点，之后放慢；数据一直没到就不等了，划到时从封面柔和过去
        queue.asyncAfter(deadline: .now() + (tries < 25 ? 0.04 : 0.25)) { [weak self] in self?.peek(token, tries: tries + 1, found: got) }
    }

    private var allowedRate: Double {
        let info = ProcessInfo.processInfo
        guard wanted, map != nil, output != nil, !info.isLowPowerModeEnabled else { return 0 }
        switch info.thermalState {
        case .nominal: return Self.rate
        case .fair: return Self.warmRate
        default: return 0
        }
    }

    private func retime() {
        prime()
        // 不再取帧了，但上一次还没过渡完：走完再停
        let on = map != nil && (allowedRate > 0 || !settled)
        guard on != ticking else { return }
        ticking = on
        timer?.cancel(); timer = nil
        if on { misses = 0; lastStep = 0; wake(after: 0) }
    }

    /// 只定下一次，不用固定间隔的定时器：间隔跟着视频的帧走
    private func wake(after wait: Double) {
        let t = timer ?? {
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.schedule(deadline: .distantFuture)
            t.resume()
            return t
        }()
        t.schedule(deadline: .now() + wait, leeway: .milliseconds(1))
    }

    private func tick() {
        guard ticking, let map else { retime(); return }
        var wait = 1 / Self.warmRate
        let limit = allowedRate
        if limit > 0, let output {
            let now = CACurrentMediaTime(), lead = min(0.012, cost * 1.2) + Self.handoff
            let t = output.itemTime(forHostTime: now + lead)
            var at = CMTime.invalid
            if output.hasNewPixelBuffer(forItemTime: t), let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: &at) {
                take(pb, map: map)
                step(map, now: now)
                cost += (min(0.01, CACurrentMediaTime() - now) - cost) * 0.2
                misses = 0
                let pts = at.isNumeric ? at.seconds : t.seconds, gap = pts - lastPTS
                if lastPTS >= 0, gap > 0.005, gap < 0.12 * stride { frameLength = max(0.008, gap / stride) }
                lastPTS = pts
            } else {
                misses += 1
                if !settled, now - lastStep > 0.03 { step(map, now: now) }
            }
            wait = nextWait(output, limit: limit, lead: lead)
        } else {
            if wanted, hasFrame, limit == 0 {
                // 发热或低电量：退回封面，不停在某一帧的颜色上
                hasFrame = false
                showCover(jump: false)
            }
            if !settled { step(map, now: CACurrentMediaTime()) }
        }
        retime()
        if ticking { wake(after: wait) }
    }

    /// 图交给系统到真正上屏还要差不多一帧，提前算进去，光才不比画面晚
    private static let handoff = 0.016
    /// 连着这么多次变化都小才降速
    private static let calmAfter = 5

    /// 离下一帧该动手还有多久
    private func nextWait(_ output: AVPlayerItemVideoOutput, limit: Double, lead: Double) -> Double {
        // 该来的帧还没来：紧着问几次；一直没有（卡住、放完）就慢慢问
        guard misses == 0, lastPTS >= 0 else { return misses < 8 ? 0.005 : 0.05 }
        let now = CACurrentMediaTime()
        let here = output.itemTime(forHostTime: now).seconds, speed = output.itemTime(forHostTime: now + 1).seconds - here
        guard here.isFinite, speed > 0.05 else { return 0.05 }
        let rate = calm >= Self.calmAfter ? min(limit, Self.warmRate) : limit
        let frames = max(1, ((speed / rate - 0.002) / frameLength).rounded(.up))
        stride = frames
        return min(0.1, max(0.002, (lastPTS + frames * frameLength - here) / speed - lead))
    }

    private func take(_ pb: CVPixelBuffer, map: DYAmbientMap) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        #if DEBUG
        if !hasFrame { DYLiveModel.log("DDAMBIENT frame \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) map=\(map.width)x\(map.height)") }
        #endif
        guard CVPixelBufferGetPlaneCount(pb) == 2, let luma = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return }
        let tags = CVBufferCopyAttachments(pb, .shouldPropagate)
        // 普通视频播放器是按 sRGB 数值直接上屏的，照 709 曲线换算会比画面亮一截；广色域 / HDR 才用自带的标记
        let primaries = (tags as? [String: Any])?[kCVImageBufferColorPrimariesKey as String] as? String
        if primaries == kCVImageBufferColorPrimaries_P3_D65 as String || primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String,
           let tags, let space = CVImageBufferCreateColorSpaceFromAttachments(tags)?.takeRetainedValue(), space.model == .rgb {
            colorSpace = space
        } else {
            colorSpace = Self.sRGB
        }
        let matrix = (tags as? [String: Any])?[kCVImageBufferYCbCrMatrixKey as String] as? String
        let (kr, kb): (Float, Float) = matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String ? (0.299, 0.114)
            : matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String ? (0.2627, 0.0593) : (0.2126, 0.0722)
        let kg = 1 - kr - kb
        let rv = 2 * (1 - kr), bu = 2 * (1 - kb), gu = -bu * kb / kg, gv = -rv * kr / kg
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let ly = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), lc = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let ys = luma.assumingMemoryBound(to: UInt8.self), cs = chroma.assumingMemoryBound(to: UInt8.self)
        if small.count != w * h { small = [UInt32](repeating: 0, count: w * h) }
        smallSize = (w, h)
        small.withUnsafeMutableBufferPointer { out in
            func byte(_ v: Float) -> UInt32 { UInt32(max(0, min(255, v + 0.5))) }
            // 420v：亮度 16…235，色度 16…240
            let lk: Float = 255 / 219, ck: Float = 255 / 224
            for y in 0..<h {
                for x in 0..<w {
                    let l = (Float(ys[y * ly + x]) - 16) * lk, c = y / 2 * lc + x / 2 * 2
                    let u = (Float(cs[c]) - 128) * ck, v = (Float(cs[c + 1]) - 128) * ck
                    out[y * w + x] = 255 << 24 | byte(l + rv * v) << 16 | byte(l + gu * u + gv * v) << 8 | byte(l + bu * u)
                }
            }
        }
        small.withUnsafeBytes { aim($0.baseAddress!, width: w, height: h, rowBytes: w * 4, map: map) }
        if !hasFrame, !shown.isEmpty { easeUntil = CACurrentMediaTime() + 0.25 }
        hasFrame = true
        settled = false
    }

    /// 按表取色拼出整页，再糊开，写进 target
    private func aim(_ src: UnsafeRawPointer, width sw: Int, height sh: Int, rowBytes: Int, map: DYAmbientMap) {
        let n = map.width * map.height
        var page = [UInt32](repeating: 0, count: n)
        let shape = [sw, sh, rowBytes]
        if offsets.count != n || offsetShape != shape {
            offsetShape = shape
            offsets = map.index.map { at in
                let x = (Int(at) % map.sourceWidth) * sw / map.sourceWidth, y = (Int(at) / map.sourceWidth) * sh / map.sourceHeight
                return Int32(y * rowBytes + x * 4)
            }
        }
        page.withUnsafeMutableBufferPointer { page in offsets.withUnsafeBufferPointer { offsets in
            for i in 0..<n { page[i] = src.load(fromByteOffset: Int(offsets[i]), as: UInt32.self) }
        } }
        let soft = map.kernels.map { kernel -> [UInt32] in
            var out = [UInt32](repeating: 0, count: n)
            page.withUnsafeMutableBytes { a in
                out.withUnsafeMutableBytes { b in
                    var from = vImage_Buffer(data: a.baseAddress, height: vImagePixelCount(map.height), width: vImagePixelCount(map.width), rowBytes: map.width * 4)
                    // DoNotTile：图太小，拆给几个线程算，叫醒它们比算图还费电
                    for r in map.patches where r.w > 0 && r.h > 0 {
                        var to = vImage_Buffer(data: b.baseAddress! + (r.y * map.width + r.x) * 4, height: vImagePixelCount(r.h),
                                               width: vImagePixelCount(r.w), rowBytes: map.width * 4)
                        vImageTentConvolve_ARGB8888(&from, &to, nil, vImagePixelCount(r.x), vImagePixelCount(r.y), kernel, kernel, nil,
                                                    vImage_Flags(kvImageEdgeExtend | kvImageDoNotTile))
                    }
                }
            }
            return out
        }
        if target.count != n * 3 { target = [Float](repeating: 0, count: n * 3) }
        // 每秒几十次、每次两万多像素：用指针，省掉数组的逐次检查
        target.withUnsafeMutableBufferPointer { out in
            soft[0].withUnsafeBufferPointer { s0 in soft[1].withUnsafeBufferPointer { s1 in soft[2].withUnsafeBufferPointer { s2 in
                map.blur.withUnsafeBufferPointer { blur in map.gain.withUnsafeBufferPointer { gain in map.live.withUnsafeBufferPointer { live in
                    for at in live {
                        let i = Int(at), level = blur[i], g = gain[i]
                        let near = level < 1
                        let p = near ? s0[i] : s1[i], q = near ? s1[i] : s2[i]
                        let f = (near ? level : level - 1) * g, e = g - f
                        out[i * 3] = Float(p & 255) * e + Float(q & 255) * f
                        out[i * 3 + 1] = Float(p >> 8 & 255) * e + Float(q >> 8 & 255) * f
                        out[i * 3 + 2] = Float(p >> 16 & 255) * e + Float(q >> 16 & 255) * f
                    }
                } } }
            } } }
        }
    }

    /// 往目标走一步。切镜头当场换过去，平时留一点过渡防闪
    private func step(_ map: DYAmbientMap, now time: CFTimeInterval) {
        let past = lastStep > 0 ? min(0.15, max(1 / 60, time - lastStep)) : 1 / Self.rate
        lastStep = time
        guard shown.count == target.count else { shown = target; settled = true; publish(map); return }
        let key = Int((past * 200).rounded())   // 5 毫秒一档
        if key != paceKey || pace.count != map.follow.count {
            paceKey = key
            let e = Float(key) / 200 * 12 * (drifts ? 0.2 : 1)
            pace = map.follow.map { 1 - pow(1 - $0, e) }
        }
        var sum: Float = 0, peak: Float = 0
        map.live.withUnsafeBufferPointer { live in target.withUnsafeBufferPointer { to in shown.withUnsafeMutableBufferPointer { now in
            for at in live {
                for c in Int(at) * 3..<Int(at) * 3 + 3 { let d = abs(to[c] - now[c]); sum += d; peak = max(peak, d) }
            }
            // 看不出差别就不换图，屏幕不用重画
            guard peak > 1 else { return }
            // 剩多少时间就走掉相应的一份，到点正好走完
            let left = easeUntil - time, ease = left > 0 ? Float(min(1, past / max(past, left))) : 0
            let cut = !drifts && sum / Float(max(1, live.count * 3)) > 24
            pace.withUnsafeBufferPointer { pace in
                for at in live {
                    let i = Int(at), k = ease > 0 ? ease : cut ? 1 : pace[i]
                    for c in i * 3..<i * 3 + 3 { now[c] += (to[c] - now[c]) * k }
                }
            }
        } } }
        // 平均差不到 4 级、最大不到 40 级算变化小：糊过的色块这点差别，15 次和 30 次看不出来
        calm = sum / Float(max(1, map.live.count * 3)) < 4 && peak < 40 ? calm + 1 : 0
        guard peak > 1 else { settled = true; return }
        publish(map)
    }

    private func publish(_ map: DYAmbientMap) {
        let n = map.width * map.height
        guard shown.count == n * 3 else { return }
        var data = Data(count: n * 4)
        data.withUnsafeMutableBytes { raw in
            let px = raw.bindMemory(to: UInt32.self)
            map.live.withUnsafeBufferPointer { live in map.alpha.withUnsafeBufferPointer { alpha in map.dither.withUnsafeBufferPointer { dither in shown.withUnsafeBufferPointer { now in
                for at in live {
                    let i = Int(at), a = alpha[i], n = dither[i] + 0.5, full = a * 255
                    func byte(_ v: Float) -> UInt32 { UInt32(max(0, min(full, v * a + n))) }
                    px[i] = UInt32(full + 0.5) << 24 | byte(now[i * 3 + 2]) << 16 | byte(now[i * 3 + 1]) << 8 | byte(now[i * 3])
                }
            } } } }
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return }
        func image(_ alpha: CGImageAlphaInfo) -> CGImage? {
            CGImage(width: map.width, height: map.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: map.width * 4,
                    space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        // 同一份像素，留边那几条当不透明的用
        guard let clear = image(.premultipliedFirst), let solid = image(.noneSkipFirst) else { return }
        let strips = map.strips, page = page, video = video
        DispatchQueue.main.async { [weak self] in self?.onImage?(clear, solid, strips, page, video) }
    }
}

/// 播放页里放这一个：算画面位置，管封面
struct DYAmbientStage: View {
    let engine: DYAmbientEngine
    let item: AVPlayerItem?
    let cover: URL?
    let videoAspect: Double
    let fills: Bool
    let running: Bool
    /// 收评论途中画面还没回到原位：光跟着画面一起放大。lift 是评论在下面时的进度，side 是评论在右边时的
    var lift: CGFloat = 0
    var side: CGFloat = 0
    var target: CGRect? = nil
    var paneWidth: CGFloat = 0
    @Environment(\.dyHingeClosed) private var closed

    var body: some View {
        GeometryReader { g in
            let rest = Self.videoRect(g.size, aspect: videoAspect, closed: closed, fills: fills)
            DYAmbientLight(engine: engine, item: item, video: rest, running: running,
                           current: moving(rest, page: g))
                // 只有淡入淡出走动画；位置由外面逐帧给
                .transaction { $0.animation = nil }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: cover) {
            // 已经备好的当场用，划过来就有
            if let hit = DYCoverArt.cached(cover) { engine.setCover(hit.bright); return }
            let art = await DYCoverArt.load(cover)
            if !Task.isCancelled { engine.setCover(art?.bright) }
        }
    }

    /// 这一帧画面实际在哪；停在原位时为 nil
    private func moving(_ rest: CGRect, page: GeometryProxy) -> CGRect? {
        let size = page.size
        let center: CGPoint, shown: CGSize
        if lift > 0, let target {
            let fitted = DYVideoFit.contentSize(container: size, videoAspect: videoAspect, fillWidth: false)
            let l = DYVideoFit.commentLift(viewport: page.frame(in: .global), fitted: fitted, rest: rest, target: target, progress: lift)
            center = CGPoint(x: size.width / 2 + l.offset.width, y: size.height / 2 + l.offset.height)
            shown = CGSize(width: fitted.width * l.scale, height: fitted.height * l.scale)
        } else if side > 0 {
            func scale(_ p: CGFloat) -> CGFloat {
                DYVideoFit.paneLift(height: size.height, rest: size.width, pane: size.width - paneWidth, videoAspect: videoAspect, fillWidth: fills, progress: p)
            }
            let k = scale(side) / max(0.01, scale(0))
            center = CGPoint(x: size.width / 2 + (rest.midX - size.width / 2) * k, y: size.height / 2 + (rest.midY - size.height / 2) * k)
            shown = CGSize(width: rest.width * k, height: rest.height * k)
        } else { return nil }
        return CGRect(x: center.x - shown.width / 2, y: center.y - shown.height / 2, width: shown.width, height: shown.height)
    }

    /// 画面在整页里的位置（跟 DYClosedPortraitAlignment 同一套几何）
    static func videoRect(_ size: CGSize, aspect: Double, closed: Bool, fills: Bool) -> CGRect {
        guard aspect > 0, size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: size) }
        let fitted = DYVideoFit.contentSize(container: size, videoAspect: aspect, fillWidth: fills)
        let place = closed && !fills ? DYSideColumn.placement(viewport: size, videoAspect: aspect, column: DYSideColumn.width) : (scale: 1, x: 0)
        let s = CGSize(width: fitted.width * place.scale, height: fitted.height * place.scale)
        let shift = closed ? .zero : DYSideColumn.openShift(viewport: size, videoAspect: aspect, fillWidth: fills)
        return CGRect(x: size.width / 2 + place.x + shift.width - s.width / 2, y: (size.height - s.height) / 2 + shift.height, width: s.width, height: s.height)
    }
}

/// 盖在画面上面、弹幕和按钮下面：只有留边和接缝那几条有图层
struct DYAmbientLight: UIViewRepresentable {
    let engine: DYAmbientEngine
    let item: AVPlayerItem?
    let video: CGRect
    let running: Bool
    var current: CGRect? = nil

    func makeUIView(context: Context) -> DYAmbientLightView { DYAmbientLightView(engine: engine) }
    func updateUIView(_ v: DYAmbientLightView, context: Context) {
        engine.use(item)
        v.video = video
        v.current = current
        v.running = running
    }
    static func dismantleUIView(_ v: DYAmbientLightView, coordinator: ()) { v.running = false }
}

final class DYAmbientLightView: UIView {
    private let engine: DYAmbientEngine
    private var layers: [CALayer] = []
    private var laidOut: [DYAmbientMap.Strip] = []
    private var laidPage = CGSize.zero
    private var laidVideo = CGRect.zero
    private var fadesIn = false
    private static func moved(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) > 24 || abs(a.minY - b.minY) > 24 || abs(a.maxX - b.maxX) > 24 || abs(a.maxY - b.maxY) > 24
    }
    private var background = false
    var video = CGRect.zero { didSet { if video != oldValue { setNeedsLayout() } } }
    /// 画面正在移动时的实际位置：光条的图不重算，只把边拉到画面边上
    var current: CGRect? { didSet { if current != oldValue { follow() } } }
    var running = false { didSet { if running != oldValue { sync() } } }

    init(engine: DYAmbientEngine) {
        self.engine = engine
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        engine.onImage = { [weak self] clear, solid, strips, page, video in
            // 画面已经挪走了，后台才算完的旧位置图不要
            guard let self, !Self.moved(video, self.video) else { return }
            self.show(clear, solid, strips, page)
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(left), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(back), name: UIApplication.willEnterForegroundNotification, object: nil)
        // 发热、低电量停下后，恢复正常要有人叫醒
        center.addObserver(self, selector: #selector(powerChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(powerChanged), name: .NSProcessInfoPowerStateDidChange, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func left() { background = true; sync() }
    @objc private func back() { background = false; sync() }
    @objc nonisolated private func powerChanged() { DispatchQueue.main.async { [weak self] in self?.sync() } }
    private func sync() { engine.run(running && !background && window != nil) }

    override func didMoveToWindow() { super.didMoveToWindow(); sync() }
    override func layoutSubviews() {
        super.layoutSubviews()
        // 开合评论时画面换了位置：旧图对不上，先撤掉，新的算好再淡入
        if Self.moved(video, laidVideo), layers.contains(where: { $0.contents != nil }) { show(nil, nil, [], bounds.size); fadesIn = true }
        laidVideo = video
        engine.place(page: bounds.size, video: video)
        if DYAmbientMap.gaps(page: bounds.size, video: video) == .zero { show(nil, nil, [], bounds.size) }
    }

    private func follow() {
        guard !layers.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (l, strip) in zip(layers, laidOut) { l.frame = placed(strip.rect) }
        CATransaction.commit()
    }

    /// 画面外侧那一段从页边拉到画面现在的边，画面内侧那一段（盖住接缝的）跟着画面缩放
    private func placed(_ r: CGRect) -> CGRect {
        guard let current else { return r }
        func map(_ v: CGFloat, _ a0: CGFloat, _ a1: CGFloat, _ b0: CGFloat, _ b1: CGFloat, _ end: CGFloat) -> CGFloat {
            if v <= a0 { return a0 > 0 ? v * b0 / a0 : b0 + v - a0 }
            if v < a1 { return b0 + (v - a0) * (b1 - b0) / (a1 - a0) }
            return end > a1 ? b1 + (v - a1) * (end - b1) / (end - a1) : b1 + v - a1
        }
        let x0 = map(r.minX, video.minX, video.maxX, current.minX, current.maxX, laidPage.width)
        let x1 = map(r.maxX, video.minX, video.maxX, current.minX, current.maxX, laidPage.width)
        let y0 = map(r.minY, video.minY, video.maxY, current.minY, current.maxY, laidPage.height)
        let y1 = map(r.maxY, video.minY, video.maxY, current.minY, current.maxY, laidPage.height)
        return CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    private func show(_ clear: CGImage?, _ solid: CGImage?, _ strips: [DYAmbientMap.Strip], _ page: CGSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if strips != laidOut || page != laidPage {
            laidOut = strips; laidPage = page
            layers.forEach { $0.removeFromSuperlayer() }
            layers = strips.map { strip in
                let l = CALayer(), r = strip.rect
                l.isOpaque = strip.solid
                l.frame = placed(r)
                l.contentsRect = CGRect(x: r.minX / page.width, y: r.minY / page.height, width: r.width / page.width, height: r.height / page.height)
                l.contentsGravity = .resize
                l.magnificationFilter = .linear
                layer.addSublayer(l)
                return l
            }
        }
        for (l, strip) in zip(layers, strips) { l.contents = strip.solid ? solid : clear }
        CATransaction.commit()
        if fadesIn, clear != nil {
            fadesIn = false
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0; fade.duration = 0.12
            layer.add(fade, forKey: "settle")
        }
    }
}

/// 直播间整页的留边。取色靠截 96px 宽的小图，画面在变每秒一次，没怎么变两秒一次；铺满、滑走、切后台、低电量、发热都不截
struct DYLiveStageLight: View {
    @ObservedObject var model: DYLiveModel
    let cover: URL?
    let video: CGRect
    let running: Bool
    @Environment(\.scenePhase) private var phase

    var body: some View {
        GeometryReader { g in
            let gaps = DYAmbientMap.gaps(page: g.size, video: video) != .zero
            DYAmbientLight(engine: model.ambient, item: nil, video: video, running: running)
                .transaction { $0.animation = nil }
                .task(id: running && gaps && phase == .active ? model.currentID : nil) {
                    guard running, gaps, phase == .active else { return }
                    while !Task.isCancelled {
                        let info = ProcessInfo.processInfo
                        var moving = true
                        if !info.isLowPowerModeEnabled, info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
                           let image = await model.ambientFrame(), !Task.isCancelled {
                            moving = await model.ambient.follow(image)
                        }
                        try? await Task.sleep(for: .milliseconds(moving ? 1000 : 2000))
                    }
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: cover) {
            if let hit = DYCoverArt.cached(cover) { model.ambient.setCover(hit.bright); return }
            let art = await DYCoverArt.load(cover)
            if !Task.isCancelled { model.ambient.setCover(art?.bright) }
        }
    }
}
