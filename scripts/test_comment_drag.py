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
assert '!hidden && !(comments && !drag.leaving)' in bar, '决定关掉的那一刻标签栏就要放出来'
assert 'max(0, full - now)' in bar and '.transaction { $0.animation = nil }' in bar, '藏着时给标签栏留位置，按实际差多少补多少'
assert '.animation(nil' not in '\n'.join(l for l in bar.splitlines() if not l.strip().startswith('//')), '挂在整页上会把面板滑走的动画一起关掉'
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
