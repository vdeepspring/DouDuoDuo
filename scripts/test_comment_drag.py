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
# 收起那一下：光、按钮、文案在松手时就位，时间最后单独换
feed, page, column = ((root / n).read_text() for n in ('DouyinFeedView.swift', 'DYVideoPage.swift', 'DYSideColumn.swift'))
assert re.search(r'withAnimation\(curve\) \{\s*leaving = close\s*set\(axis', drag), '「要关了」和进度必须一次改完，分两次画面会停在松手的位置'
assert feed.count('DYCommentReveal(hidden: commentChromeHidden, drag: commentDrag, clips: true)') == 3, '首页三组按钮画在面板上层，要按面板的边裁'
assert page.count('DYCommentReveal(hidden: commentsOpen, drag: commentDrag)') == 2 and page.count('DYPaneStay()') == 2
assert 'restoreLater()' in duo and 'holdForComments(on)' in duo, '状态栏要等光和按钮都出来了再换，这期间按钮位置冻住'
assert 'if !held, barAtBottom != v' in column
# 输入卡片：键盘不顶矮面板，点暗处收起
composer = (root / 'DYCommentComposer.swift').read_text()
assert 'DYComposerShade(drag: drag)' in stage and duo.count('DYComposerShade(drag:') == 3, '每种摆法都要压暗视频，点一下收起'
assert '.ignoresSafeArea(commentsOpen ? .keyboard : [], edges: .bottom)' in feed
assert panel.index('.contentShape(Rectangle())\n            .overlay(alignment: .bottom) { composer }') > 0, '点击范围要先定，否则卡片伸出面板的那截点不到'
assert 'douyin.comment.at' not in panel and 'dismissKeyboard' not in panel
# 展开手机途中评论不能换成全屏弹层：会打断系统转屏，画面停在错的方向上
assert 'DYDuoMetrics.isDuoHardware && (closed || compactWindow))' in duo
assert feed.count('stacksLandscapeComments) && !residentComments') == 1 and duo.count('stacksLandscapeComments) && !residentComments') == 1
print('PASS comment drag')
