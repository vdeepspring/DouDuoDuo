import SwiftUI
import UIKit

/// 评论区跟手：手指拖到哪，面板和视频画面就停在哪。
///
/// 只有 DYDragLift / DYDragShift 这几个小视图读这里的进度，拖动时评论列表、按钮、整页视频都不重算。
/// - 外屏（面板在下）：pull 0 = 面板在原位，1 = 完全拉下去
/// - 内屏（面板在右）：side 0 = 关着，1 = 开着。视频页始终按整宽排版，开合只做位移和缩放
@MainActor @Observable
final class DYCommentDrag {
    enum Axis { case vertical, horizontal }

    fileprivate(set) var pull: CGFloat = 0
    fileprivate(set) var side: CGFloat = 0
    /// 侧栏占掉的视频宽度
    private(set) var paneWidth: CGFloat = 0
    /// 侧栏开着时视频页左右各有这么宽在画面外：贴边的进度条、弹幕要让进来
    private(set) var edgeInset: CGFloat = 0
    /// 手指拖着，或松手后还没停稳
    private(set) var moving = false
    /// 已经决定关掉，面板正在滑走：环境光、按钮、文案这时就位，被面板盖着的部分随它滑走露出来
    private(set) var leaving = false
    private(set) var axis = Axis.vertical
    /// 正在写评论：视频和评论都压暗，点暗处收起输入卡片
    var composing = false
    @ObservationIgnored var closeComposer: (() -> Void)?
    /// 面板停在原位时的外框（全局坐标），露出按钮时按它裁
    @ObservationIgnored fileprivate var panelFrame = CGRect.zero
    @ObservationIgnored fileprivate var panelTravel: CGFloat = 0

    /// 屏幕上这一帧实际画到的进度。动画中途按住时从这里接着拖，不跳
    @ObservationIgnored fileprivate var shownPull: CGFloat = 0
    @ObservationIgnored fileprivate var shownSide: CGFloat = 0
    @ObservationIgnored private var base: CGFloat = 0
    /// 最近一次变化用的曲线，手指拖着时没有。图集的每一页是独立容器，外面的动画传不进去，要自己带上
    @ObservationIgnored fileprivate var curve: Animation?
    @ObservationIgnored private var token = 0
    /// 最近一次拖到底关掉的时刻：面板已经不在屏幕上，按钮列不用再等它
    private static var lastCommit = Date.distantPast
    static var justCommitted: Bool { Date().timeIntervalSince(lastCommit) < 0.1 }

    func paneChanged(open: Bool, width: CGFloat, animated: Bool) {
        if open { paneWidth = width }
        let inset = open ? width / 2 : 0
        if edgeInset != inset { edgeInset = inset }
        let target: CGFloat = open ? 1 : 0
        guard side != target else { return }
        token += 1
        let mine = token
        if leaving { leaving = false }
        curve = animated ? DYMotion.panel : nil
        moving = animated
        withAnimation(curve) { side = target }
        guard animated else { return }
        // 到位后通知一次：挂在窗口上的关闭按钮、标题栏高度要按最后的位置和状态栏重摆
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(DYMotion.panelSeconds + 0.2))
            guard let self, self.token == mine else { return }
            self.moving = false
        }
    }

    /// 从下面弹出的评论重新打开：上次拉到底的进度清掉
    /// 下面那块面板带滑入动画，量出来的是滑到半路的位置，直接用排版算好的
    func panelPlaced(top: CGFloat, travel: CGFloat) {
        panelFrame = CGRect(x: 0, y: top, width: 0, height: travel)
        panelTravel = travel
    }

    func reopened() {
        if leaving { leaving = false }
        guard pull != 0 else { return }
        token += 1
        moving = false
        curve = nil
        pull = 0
    }

    func begin(_ axis: Axis) {
        token += 1
        if !moving { moving = true }
        if leaving { leaving = false }
        curve = nil
        base = axis == .vertical ? shownPull : 1 - shownSide
        set(axis, base)
    }

    /// distance：从按住的位置起，往关闭方向拖了多少
    func move(_ axis: Axis, distance: CGFloat, travel: CGFloat) {
        guard travel > 0 else { return }
        set(axis, min(1, max(0, base + distance / travel)))
    }

    /// 松手：按位置加速度决定关还是弹回
    func release(_ axis: Axis, velocity: CGFloat, travel: CGFloat, commit: @escaping () -> Void) {
        let now = closed(axis)
        settle(axis, close: Self.shouldClose(closed: now, velocity: velocity, travel: travel),
               velocity: velocity, travel: travel, commit: commit)
    }

    nonisolated static func shouldClose(closed: CGFloat, velocity: CGFloat, travel: CGFloat) -> Bool {
        closed * travel + velocity * 0.15 > travel * 0.35
    }

    /// 关掉要多久
    nonisolated static let closeSeconds = 0.36

    /// 关掉的曲线：点一下关的从静止慢慢起步，手拖的接着手指的速度走。
    /// 起步就最快的曲线不行：开头只要丢一帧，视频就跳一大截（用户手机上一帧跳过全程三分之一）
    nonisolated static func closeCurve(remaining: CGFloat, velocity: CGFloat) -> (seconds: Double, x1: Double, y1: Double) {
        let x1 = 0.35, top = 2.6   // top：起步最多比匀速快这么多倍，再快就缩短时间
        guard velocity > 1, remaining > 1 else { return (closeSeconds, x1, 0) }
        let v = Double(velocity / remaining)
        let seconds = min(closeSeconds, max(0.16, top / v))
        return (seconds, x1, min(1, v * seconds * x1))
    }

    /// 弹回原位用三次缓出，起步速度接上手指的速度；曲线准时停在终点，最后一帧不会再跳一下
    nonisolated static func settleSeconds(remaining: CGFloat, velocity: CGFloat) -> Double {
        guard velocity > 1 else { return 0.25 }
        return min(0.25, max(0.14, Double(3 * remaining / velocity)))
    }

    func settle(_ axis: Axis, close: Bool, velocity: CGFloat = 0, travel: CGFloat, commit: @escaping () -> Void) {
        token += 1
        let mine = token
        if !moving { moving = true }
        if self.axis != axis { self.axis = axis }
        let now = closed(axis)
        let remaining = (close ? 1 - now : now) * travel
        let shape = Self.closeCurve(remaining: remaining, velocity: velocity)
        let seconds = close ? shape.seconds : Self.settleSeconds(remaining: remaining, velocity: -velocity)
        let curve: Animation? = UIAccessibility.isReduceMotionEnabled || remaining < 0.5 ? nil
            : close ? .timingCurve(shape.x1, shape.y1, 0.3, 1, duration: seconds)
            : .timingCurve(1.0 / 3, 1, 2.0 / 3, 1, duration: seconds)
        if close, curve != nil { DYCommentCloseProbe.begin(velocity == 0 ? "tap" : "drag") }
        self.curve = curve
        guard let curve else {
            leaving = close
            set(axis, close ? 1 : 0)
            finish(mine, close: close, commit: commit)
            return
        }
        // 两样必须一次改完：分两次的话，后改的进度会漏掉，画面停在松手的位置
        withAnimation(curve) {
            leaving = close
            set(axis, close ? 1 : 0)
        }
        // 撤面板要重算整页，占两三帧：等画面停稳了再撤，看不出来
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(close ? seconds + 0.02 : seconds))
            self?.finish(mine, close: close, commit: commit)
            if close { try? await Task.sleep(for: .milliseconds(120)); DYCommentCloseProbe.end() }
        }
    }

    private func finish(_ mine: Int, close: Bool, commit: () -> Void) {
        guard token == mine else { return }
        moving = false
        guard close else { return }
        Self.lastCommit = Date()
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) { commit() }
        // 外层「评论已关」晚一帧传到时，按钮不能先灭一下
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, self.token == mine else { return }
            self.leaving = false
        }
        // pull 先留在 1：外层状态晚一帧传到视频页时，画面不会弹回评论上方
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, self.token == mine else { return }
            self.curve = nil
            self.pull = 0
        }
    }

    private func closed(_ axis: Axis) -> CGFloat { axis == .vertical ? pull : 1 - side }
    private func set(_ axis: Axis, _ closed: CGFloat) {
        if axis == .vertical { pull = closed } else { side = 1 - closed }
    }
}

/// 面板怎么拖：方向、总行程、关掉时做什么
struct DYCommentPan {
    let drag: DYCommentDrag
    let axis: DYCommentDrag.Axis
    let travel: CGFloat
    let commit: () -> Void

    /// 点按钮关：同一段动画走完再撤面板
    @MainActor func close() { drag.settle(axis, close: true, travel: travel, commit: commit) }
}

extension EnvironmentValues {
    @Entry var dyCommentDrag: DYCommentDrag? = nil
    @Entry var dyCommentPan: DYCommentPan? = nil
}

/// 把拖动进度逐帧交给内容，松手后的动画也逐帧给
struct DYDragLift<Content: View>: View {
    let drag: DYCommentDrag?
    let value: KeyPath<DYCommentDrag, CGFloat>
    @ViewBuilder let content: (CGFloat) -> Content
    var body: some View {
        let progress: CGFloat = drag?[keyPath: value] ?? 0
        DYCommentLift(progress: progress, content: content)
            .animation(drag?.curve, value: progress)
    }
}

private struct DYRecordedOffset: ViewModifier, Animatable {
    var progress: CGFloat
    let offset: (CGFloat) -> CGSize
    let record: (CGFloat) -> Void
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func body(content: Content) -> some View {
        let _ = record(progress)
        content.offset(offset(progress))
    }
}

/// 面板本身跟着手指走
struct DYDragShift: ViewModifier {
    let drag: DYCommentDrag
    let axis: DYCommentDrag.Axis
    let travel: CGFloat
    /// 作者页、半折叠常驻评论也用同一块面板，但不跟手
    var on = true
    func body(content: Content) -> some View {
        if axis == .vertical {
            content.modifier(DYRecordedOffset(progress: drag.pull, offset: { CGSize(width: 0, height: on ? travel * $0 : 0) },
                                              record: { drag.shownPull = $0 }))
        } else {
            content.modifier(DYRecordedOffset(progress: drag.side, offset: { CGSize(width: on ? travel * (1 - $0) : 0, height: 0) },
                                              record: { drag.shownSide = $0 }))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { if on { drag.panelFrame = $0; drag.panelTravel = travel } }
        }
    }
}

/// 侧栏评论占了右边：整页视频往左让一半，画面正好落在剩下那块的正中
struct DYPaneFeedShift: ViewModifier {
    let drag: DYCommentDrag
    func body(content: Content) -> some View {
        content.offset(x: -drag.paneWidth / 2 * drag.side)
    }
}

/// 视频页往左让的那一半，按钮和文案不跟着让：一直待在关掉评论后的位置
struct DYPaneStay: ViewModifier {
    @Environment(\.dyCommentDrag) private var drag
    func body(content: Content) -> some View {
        let side = drag?.side ?? 0
        let half = (drag?.paneWidth ?? 0) / 2
        content
            .modifier(DYRecordedOffset(progress: side, offset: { CGSize(width: half * $0, height: 0) }, record: { _ in }))
            .animation(drag?.curve, value: side)
    }
}

/// 评论开着时藏起来（只藏不拆）。决定关掉后马上就位：画在面板下面的自然被盖着，
/// 画在面板上面的（首页按钮列、频道栏）按面板的边裁掉，看着也是随面板滑走露出来
struct DYCommentReveal: ViewModifier {
    let hidden: Bool
    let drag: DYCommentDrag?
    var clips = false
    @State private var origin = CGPoint.zero

    func body(content: Content) -> some View {
        let leaving = drag?.leaving ?? false
        let shown = !hidden || leaving
        content
            .opacity(shown ? 1 : 0)
            // 画在面板下面的当场就位（反正被盖着）；画在上面的淡入一下，不突然冒出来
            .animation(clips && shown ? .easeOut(duration: 0.18) : nil, value: shown)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
            .modifier(DYPanelClip(drag: clips ? drag : nil, tracks: hidden, on: hidden && leaving, origin: origin))
            .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { origin = $0 }
    }
}

/// 首页的标签栏。评论开关时只调透明度，不用系统的 toolbarVisibility：
/// 那个每次都要把整页重排一遍（模拟器里 50 毫秒，正好堵在视频放大的头两帧），安全区也跟着跳。
/// 位置一直留着，所以文案、按钮、面板都不用动。单独一层读 leaving，免得开关评论时整个首页重算
struct DYFeedTabBar: ViewModifier {
    let hidden: Bool
    let comments: Bool
    let drag: DYCommentDrag
    func body(content: Content) -> some View {
        content
            .toolbarVisibility(hidden ? .hidden : .visible, for: .tabBar)
            .background(DYTabBarFader(away: comments && !drag.leaving).allowsHitTesting(false).accessibilityHidden(true))
    }
}

private struct DYTabBarFader: UIViewRepresentable {
    let away: Bool
    func makeUIView(context: Context) -> Finder { Finder() }
    func updateUIView(_ view: Finder, context: Context) { view.set(away) }

    final class Finder: UIView {
        private var away = false
        private weak var tabs: UITabBarController?

        func set(_ on: Bool) {
            guard on != away else { return }
            away = on
            apply(animated: true)
        }
        /// 折叠、转屏后系统可能换一条新的栏，进窗口时按现在的状态再设一次
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { DispatchQueue.main.async { [weak self] in self?.apply(animated: false) } }
        }
        private func apply(animated: Bool) {
            let bars = find()
            guard !bars.isEmpty else { return }
            for bar in bars { bar.accessibilityElementsHidden = away }
            let alpha: CGFloat = away ? 0 : 1
            guard animated else { for bar in bars { bar.alpha = alpha }; return }
            // 收起时等面板滑过它的位置再淡入，不盖在面板上
            UIView.animate(withDuration: away ? 0.1 : 0.16, delay: away ? 0 : DYCommentDrag.closeSeconds * 0.55,
                           options: [.beginFromCurrentState, .allowUserInteraction]) { for bar in bars { bar.alpha = alpha } }
        }
        /// 栏横在底部和竖在边上时，系统用的不是同一个视图，竖的那个也不是 tabBar。
        /// 不认系统内部的类名：标签页控制器里不装内容的那几层就是栏
        private func find() -> [UIView] {
            if tabs?.viewIfLoaded?.window == nil {
                var next: UIResponder? = self
                while let r = next, tabs?.viewIfLoaded?.window == nil {
                    if let vc = r as? UIViewController { tabs = vc as? UITabBarController ?? vc.tabBarController }
                    next = r.next
                }
            }
            guard let root = tabs?.viewIfLoaded else { DYLiveModel.log("DDTABBAR 没找到标签栏"); return [] }
            return root.subviews.filter { !isDescendant(of: $0) }
        }
    }
}

private struct DYPanelClip: ViewModifier {
    let drag: DYCommentDrag?
    let tracks: Bool
    let on: Bool
    let origin: CGPoint
    func body(content: Content) -> some View {
        // 藏着的时候也跟着走，松手那一刻才能从手指的位置接上
        let closed: CGFloat = tracks ? drag.map { $0.axis == .vertical ? $0.pull : 1 - $0.side } ?? 1 : 1
        content
            .clipShape(DYPanelEdge(closed: closed, on: on && drag != nil, vertical: drag?.axis != .horizontal,
                                   frame: (drag?.panelFrame ?? .zero).offsetBy(dx: -origin.x, dy: -origin.y),
                                   travel: drag?.panelTravel ?? 0))
            .animation(drag?.curve, value: closed)
    }
}

/// 面板没盖住的那一块
private struct DYPanelEdge: Shape {
    var closed: CGFloat
    let on: Bool
    let vertical: Bool
    let frame: CGRect
    let travel: CGFloat
    var animatableData: CGFloat {
        get { closed }
        set { closed = newValue }
    }
    func path(in rect: CGRect) -> Path {
        var area = rect.insetBy(dx: -200, dy: -200)
        guard on else { return Path(area) }
        let left = travel * (1 - closed)
        if vertical { area.size.height = max(0, frame.maxY - left - area.minY) }
        else { area.size.width = max(0, frame.maxX - left - area.minX) }
        return Path(area)
    }
}

/// 评论面板上的拖动。用 UIKit 手势：能判断列表在不在顶，并且拖面板时列表不跟着回弹
struct DYCommentPanGesture: UIGestureRecognizerRepresentable {
    let pan: DYCommentPan?
    let onClose: (() -> Void)?

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let g = UIPanGestureRecognizer()
        g.maximumNumberOfTouches = 1
        g.delegate = context.coordinator
        update(g, context.coordinator)
        return g
    }

    func updateUIGestureRecognizer(_ g: UIPanGestureRecognizer, context: Context) { update(g, context.coordinator) }

    private func update(_ g: UIPanGestureRecognizer, _ c: Coordinator) {
        c.pan = pan
        c.onClose = onClose
        if g.isEnabled != (onClose != nil) { g.isEnabled = onClose != nil }
    }

    func handleUIGestureRecognizerAction(_ g: UIPanGestureRecognizer, context: Context) { context.coordinator.handle(g) }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var pan: DYCommentPan?
        var onClose: (() -> Void)?
        private weak var touched: UIView?
        private var direction = DYCommentDrag.Axis.vertical

        /// 手指方向跟面板的开合方向一致才逐帧跟；外屏右划关闭没有对应的位移，松手再关
        private var follows: Bool { pan?.axis == direction }

        func handle(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: g.view?.window), v = g.velocity(in: g.view?.window)
            let distance = direction == .vertical ? t.y : t.x
            let speed = direction == .vertical ? v.y : v.x
            switch g.state {
            case .began:
                g.view?.window?.endEditing(true)
                g.setTranslation(.zero, in: g.view?.window)
                if follows { pan?.drag.begin(direction) }
            case .changed:
                if follows, let pan { pan.drag.move(direction, distance: distance, travel: pan.travel) }
            case .ended:
                if follows, let pan {
                    pan.drag.release(direction, velocity: speed, travel: pan.travel, commit: pan.commit)
                } else if distance > 60 || distance + speed * 0.15 > 130 {
                    if let pan { pan.close() } else { onClose?() }
                }
            case .cancelled, .failed:
                if follows, let pan { pan.drag.settle(direction, close: false, travel: pan.travel, commit: pan.commit) }
            default: break
            }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touched = touch.view
            return true
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let g = g as? UIPanGestureRecognizer else { return true }
            let v = g.velocity(in: g.view?.window)
            // 还在收尾就又按住：往哪边拖都接管
            if let pan, pan.drag.moving, (abs(v.x) > abs(v.y)) == (pan.axis == .horizontal) {
                direction = pan.axis
                return true
            }
            if v.x > abs(v.y) * 1.2 {
                direction = .horizontal
                return !scrolled(\.x)
            }
            guard pan?.axis == .vertical, v.y > abs(v.x) else { return false }
            direction = .vertical
            return !scrolled(\.y)
        }

        /// 手指底下有列表已经滚开了：先让列表滚
        private func scrolled(_ axis: KeyPath<CGPoint, CGFloat>) -> Bool {
            var view = touched
            while let v = view {
                if let s = v as? UIScrollView {
                    let inset = axis == \.y ? s.adjustedContentInset.top : s.adjustedContentInset.left
                    if s.contentOffset[keyPath: axis] + inset > 1 { return true }
                }
                view = v.superview
            }
            return false
        }

        /// 列表等这边先判断方向；方向不对这边立刻放手
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard other is UIPanGestureRecognizer, let list = other.view as? UIScrollView, let own = g.view else { return false }
            return list.isDescendant(of: own)
        }
    }
}
