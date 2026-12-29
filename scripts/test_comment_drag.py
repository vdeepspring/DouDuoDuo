#!/usr/bin/env python3
"""评论区跟手：面板和画面读同一个进度，拖动时不重排整页。"""
from pathlib import Path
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
assert 'DYCommentPanGesture(pan: commentPan, onClose: onClose)' in panel
assert 'DYPanelDismissGesture' not in duo + panel, '旧的松手才判断的手势不能留着抢手指'
assert 'disablesAnimations = true' in drag, '拖到底撤面板时不能再播一遍关闭动画'
print('PASS comment drag')
