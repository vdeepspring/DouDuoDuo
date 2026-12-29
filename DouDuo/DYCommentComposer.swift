import SwiftUI
import UIKit

/// 评论输入栏的三种样子：收着一条、键盘弹着、表情面板占着键盘的位置
enum DYComposerMode { case closed, keyboard, emoji }

enum DYComposerMotion {
    /// 系统键盘自己用的那条弹簧，卡片跟键盘贴在一起走
    static let curve = Animation.interpolatingSpring(mass: 3, stiffness: 1000, damping: 500)
    static let shade = 0.35
}

/// 键盘上沿在窗口里的位置。评论区不再让系统把整个面板顶矮，只有输入卡片自己跟着键盘走
@MainActor @Observable
final class DYKeyboardFrame {
    static let shared = DYKeyboardFrame()
    /// 没弹出来时为 nil
    private(set) var top: CGFloat?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillChangeFrameNotification,
                     UIResponder.keyboardWillHideNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                let screen = note.object as? UIScreen
                let hides = note.name == UIResponder.keyboardWillHideNotification
                MainActor.assumeIsolated { DYKeyboardFrame.shared.apply(hides ? nil : end, screen: screen) }
            })
        }
    }

    private func apply(_ end: CGRect?, screen: UIScreen?) {
        var next: CGFloat?
        if let end, end.height > 0,
           let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first {
            let space: UICoordinateSpace = screen?.coordinateSpace ?? window.screen.coordinateSpace
            let y = window.convert(end, from: space).minY
            if y < window.bounds.maxY - 1 { next = y }
        }
        guard next != top else { return }
        withAnimation(DYComposerMotion.curve) { top = next }
    }
}

/// 最近用过的表情，只记名字
enum DYRecentEmoji {
    private static let key = "douyin_comment_recent_emoji_v1"
    static let limit = 8
    static func names() -> [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func use(_ name: String) {
        UserDefaults.standard.set(Array(([name] + names().filter { $0 != name }).prefix(limit)), forKey: key)
    }
    /// 不够一排时用官方排在最前面的补齐
    static func row(from all: [DYEmoji]) -> [DYEmoji] {
        let used = names().compactMap { name in all.first { $0.displayName == name } }
        return Array((used + all.filter { e in !used.contains(e) }).prefix(limit))
    }
}

enum DYComposerText {
    /// 删一格：末尾是 [微笑] 这种表情就整个删掉
    static func deletingLast(_ text: String, emojis: Set<String>) -> String {
        if text.hasSuffix("]"), let open = text.lastIndex(of: "["), emojis.contains(String(text[open...])) {
            return String(text[..<open])
        }
        return String(text.dropLast())
    }
}

/// 打字时压在视频上的那层暗色。面板里面那一半由评论面板自己压，两边同一个深浅，看着是一整片
struct DYComposerShade: View {
    let drag: DYCommentDrag?
    /// 没在打字时点这里做什么；nil = 不接触摸
    var onTap: (() -> Void)? = nil
    var body: some View {
        let on = drag?.composing ?? false
        Color.black.opacity(on ? DYComposerMotion.shade : 0)
            .contentShape(Rectangle())
            .onTapGesture { if on { drag?.closeComposer?() } else { onTap?() } }
            .allowsHitTesting(on || onTap != nil)
            .animation(DYComposerMotion.curve, value: on)
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

/// 上次键盘多高，按窗口宽度分开记（外屏、内屏不一样）。0 = 没有软键盘
@MainActor enum DYKeyboardHeightMemory {
    private static var key: String {
        let w = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.bounds.width ?? 0
        return "douyin_comment_keyboard_height_v1_\(Int(w))"
    }
    static func load() -> CGFloat { CGFloat(UserDefaults.standard.double(forKey: key)) }
    static func save(_ h: CGFloat) { UserDefaults.standard.set(Double(h), forKey: key) }
}

/// 按住输入卡片往下划 = 收起。用 UIKit 手势：文字框会吃掉触摸，SwiftUI 的拖动在它上面收不到
struct DYComposerPullGesture: UIGestureRecognizerRepresentable {
    let on: Bool
    let onPull: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let g = UIPanGestureRecognizer()
        g.maximumNumberOfTouches = 1
        g.cancelsTouchesInView = false
        g.delegate = context.coordinator
        g.isEnabled = on
        return g
    }
    func updateUIGestureRecognizer(_ g: UIPanGestureRecognizer, context: Context) {
        if g.isEnabled != on { g.isEnabled = on }
    }
    func handleUIGestureRecognizerAction(_ g: UIPanGestureRecognizer, context: Context) {
        guard g.state == .changed, g.translation(in: g.view?.window).y > 24 else { return }
        g.state = .ended   // 一划只收一次
        onPull()
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var touched: UIView?
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touched = touch.view
            return true
        }
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: g.view?.window)
            guard v.y > abs(v.x) else { return false }
            // 字多到能滚：先滚回开头
            var view = touched
            while let now = view {
                if let s = now as? UIScrollView, s.isScrollEnabled, s.contentSize.height > s.bounds.height + 1,
                   s.contentOffset.y + s.adjustedContentInset.top > 1 { return false }
                if now === g.view { break }
                view = now.superview
            }
            return true
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
