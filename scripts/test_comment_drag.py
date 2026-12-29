#!/usr/bin/env python3
"""评论区跟手：面板和画面读同一个进度，拖动时不重排整页。"""
from pathlib import Path
import re
root = Path(__file__).resolve().parents[1] / 'DouDuo'
drag, duo, stage, player, gallery, panel = ((root / n).read_text() for n in (
    'DYCommentDrag.swift', 'DouyinDuoLayout.swift', 'DYCommentStage.swift',
    'ShortVideoPlayer.swift', 'DYGalleryMusic.swift', 'DYCommentPanel.swift'))

for name, s in (('推荐页', stage), ('列表播放页', duo)):
    assert '.modifier(DYPaneFeedShift(drag: drag))' in s, f'{name}：侧栏开合时视频要跟着位移'
    assert 'layout.showsPane && layout.sideBySide && !commentPane)' in s, f'{name}：侧栏评论不能再改视频页宽度'
    assert '.environment(\\.dyCommentDrag, drag)' in s, f'{name}：进度要传给视频页'
assert 'DYDragShift(drag: drag, axis: .vertical, travel: height)' in duo
for name, s in (('视频', player), ('图文', gallery)):
    assert 'value: \\.pull)' in s and 'value: \\.side)' in s, f'{name}：两个方向都要跟手'
assert 'DYCommentPanGesture(pan: commentPan, onClose: composing ? nil : onClose)' in panel, '写评论时往下划只收输入卡片，不能把评论一起关掉'
assert 'DYPanelDismissGesture' not in duo + panel, '旧的松手才判断的手势不能留着抢手指'
assert 'disablesAnimations = true' in drag, '拖到底撤面板时不能再播一遍关闭动画'
# 收起那一下：光、按钮、文案、标签栏在松手时就位；时间、信号的排法开关评论都不换
feed, page, column = ((root / n).read_text() for n in ('DouyinFeedView.swift', 'DYVideoPage.swift', 'DYSideColumn.swift'))
assert re.search(r'withAnimation\(curve\) \{\s*leaving = close\s*set\(axis', drag), '「要关了」和进度必须一次改完，分两次画面会停在松手的位置'
assert feed.count('DYCommentReveal(hidden: commentChromeHidden, drag: commentDrag, clips: true)') == 3, '首页三组按钮画在面板上层，要按面板的边裁'
assert page.count('DYCommentReveal(hidden: commentsOpen, drag: commentDrag)') == 2 and page.count('DYPaneStay()') == 2
assert 'content.toolbarVerticalBehavior(hingeClosed ? .automatic : .disabled)' in duo, '排法只看合没合上'
for name, text in (('首页', feed), ('评论', duo), ('面板', stage), ('侧栏', column)):
    assert 'for: .statusBar' not in text and 'holdForComments' not in text, name + '：开关评论不能再换状态栏'
bar = drag[drag.index('struct DYFeedTabBar'):drag.index('private struct DYPanelClip')]
assert '.toolbarVisibility(hidden ? .hidden : .visible, for: .tabBar)' in bar, '开关评论不能用系统的显示 / 隐藏：每次都重排整页，正好卡在视频放大的头两帧'
assert 'DYTabBarFader(away: comments && !drag.leaving)' in bar and 'filter { !isDescendant(of: $0) }' in bar, '横的竖的标签栏都只调透明度'
assert 'delay: away ? 0 : DYCommentDrag.closeSeconds * 0.55' in bar, '等面板滑过再淡入，不盖在面板上'
assert not re.search(r'private var watching.*leaving', player) and 'DYCoverDim(watching: watching, drag: commentDrag' in player, '「要关了」不能在视频页 body 里读，点一下就整页重算'
assert 'close ? seconds + 0.02 : seconds' in drag, '停稳了再撤面板'
# 关掉的曲线：点一下从静止起步，手拖接着手指的速度，哪一帧都不能跳一大截
import subprocess, tempfile
curve = drag[drag.index('    /// 关掉要多久'):drag.index('    /// 弹回原位用三次缓出')]
with tempfile.TemporaryDirectory(prefix='douduo-close-curve-') as tmp:
    f = Path(tmp) / 'v.swift'
    f.write_text('import Foundation\nenum C {\n' + curve + """
    static func at(_ x: Double, _ c: (seconds: Double, x1: Double, y1: Double)) -> Double {
        var lo = 0.0, hi = 1.0
        for _ in 0..<40 { let t = (lo + hi) / 2, u = 1 - t; if 3*u*u*t*c.x1 + 3*u*t*t*0.3 + t*t*t < x { lo = t } else { hi = t } }
        let t = lo, u = 1 - t; return 3*u*u*t*c.y1 + 3*u*t*t + t*t*t
    }
}
for (left, v) in [(800.0, 0.0), (800, 300), (500, 1800), (500, 4000), (200, 6000), (30, 5000)] {
    let c = C.closeCurve(remaining: left, velocity: v), n = Int((c.seconds * 60).rounded(.up))
    var last = 0.0, steps: [Double] = []
    for i in 1...n { let y = C.at(min(1, Double(i) / 60 / c.seconds), c); steps.append((y - last) * left); last = y }
    precondition(steps.allSatisfy { $0 > -0.01 } && abs(last - 1) < 0.001, "不能回头，要停在终点")
    precondition(steps.max()! < max(left * 0.17, v / 60 * 1.25), "有一帧跳太多 \\(left) \\(v) \\(steps)")
    if v == 0 { precondition(steps[0] < left * 0.02, "点一下关的要从静止起步") }
    else if c.y1 < 1, c.seconds > 0.17 { precondition(abs(steps[0] - v / 60) < v / 60 * 0.5 + left * 0.02, "起步要接上手指的速度 \\(left) \\(v) \\(steps[0])") }
}
print("ok")
""")
    subprocess.run(['swiftc', '-module-cache-path', tmp + '/m', str(f), '-o', tmp + '/v'], check=True)
    subprocess.run([tmp + '/v'], check=True)
# 输入卡片：键盘不顶矮面板，点暗处收起
composer = (root / 'DYCommentComposer.swift').read_text()
assert 'DYComposerShade(drag: drag)' in stage and duo.count('DYComposerShade(drag:') == 3, '每种摆法都要压暗视频，点一下收起'
assert '.ignoresSafeArea(commentsOpen ? .keyboard : [], edges: .bottom)' in feed
assert panel.index('.contentShape(Rectangle())\n            .overlay(alignment: .bottom) { composer }') > 0, '点击范围要先定，否则卡片伸出面板的那截点不到'
assert 'douyin.comment.at' not in panel and 'dismissKeyboard' not in panel
# 展开手机途中评论不能换成全屏弹层：会打断系统转屏，画面停在错的方向上
assert 'DYDuoMetrics.isDuoHardware && (closed || compactWindow))' in duo
assert duo.count('stacksLandscapeComments) && !residentComments') == 1
print('PASS comment drag')
