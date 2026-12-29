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

    /// 收尾用三次缓出，起步速度接上手指的速度；曲线准时停在终点，最后一帧不会再跳一下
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
        let seconds = Self.settleSeconds(remaining: remaining, velocity: close ? velocity : -velocity)
        let curve: Animation? = UIAccessibility.isReduceMotionEnabled || remaining < 0.5 ? nil
            : .timingCurve(1.0 / 3, 1, 2.0 / 3, 1, duration: seconds)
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
        // 缓出的最后一小段只剩一两个点的位移，等它走完按钮就回来得慢：关掉时走到这里就撤面板
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(close ? seconds * 0.85 : seconds))
            self?.finish(mine, close: close, commit: commit)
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

/// 评论开着时藏起来（只藏不拆）。决定关掉后当场就位，不淡入：画在面板下面的自然被盖着，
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
            .animation(nil, value: shown)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
            .modifier(DYPanelClip(drag: clips ? drag : nil, tracks: hidden, on: hidden && leaving, origin: origin))
            .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { origin = $0 }
    }
}

/// 首页的标签栏：评论开着时藏起来，决定关掉的那一刻就放出来，跟面板一起走，不等面板收完再跳出来。
/// 单独一层读 leaving，免得开关评论时整个首页重算
struct DYFeedTabBar: ViewModifier {
    let hidden: Bool
    let comments: Bool
    let drag: DYCommentDrag
    /// 标签栏在底部时，底下一共空出多少（含指示条）
    @State private var full: CGFloat = 0
    /// 眼下系统真的空出了多少
    @State private var now: CGFloat = 0

    func body(content: Content) -> some View {
        let shown = !hidden && !(comments && !drag.leaving)
        content
            // 被评论藏起来的时候照样留着它的位置，放出来时文案、按钮、面板都不用动。
            // 按实际差多少补多少：系统的安全区比标签栏晚一帧到，照开关来补会先塌一下再顶回去
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear
                    .frame(height: !hidden && DYSideColumn.shared.barAtBottom ? max(0, full - now) : 0)
                    .allowsHitTesting(false)
                    // 只有这一块不带动画。写成 .animation(nil) 挂在 content 上，面板滑走的动画会一起没了
                    .transaction { $0.animation = nil }
            }
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { inset in
                now = inset
                let extra = inset - DYDuoMetrics.windowBottomInset
                if shown, extra > 1, extra <= 100 { full = inset }
            }
            .toolbarVisibility(shown ? .visible : .hidden, for: .tabBar)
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
