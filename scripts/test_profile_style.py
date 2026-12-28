#!/usr/bin/env python3
"""两个主页的外观：背景图后台算好、安全区量在外面、点开从格子放大但不跟播放页的手势打架。"""
from pathlib import Path

R = Path(__file__).resolve().parents[1] / "DouDuo"
style = (R / "DYProfileStyle.swift").read_text()
slide = (R / "DYSlideCover.swift").read_text()
mine = (R / "DYMineScreen.swift").read_text()
author = (R / "DYAuthorScreen.swift").read_text()
grid = (R / "DYGrid.swift").read_text()
fails = []


def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok:
        fails.append(msg)


backdrop = style[style.index("struct DYProfileBackdrop"):style.index("extension View {")]
check(".blur(" not in backdrop and "Task.detached" in style, "磨砂在后台算成图，滚动时不现算模糊")
check("source.url.absoluteString as NSString" in style, "背景图按图片地址存，不会画到别人的主页上")
for name, page in (("我的", mine), ("作者页", author)):
    outer = page.index(".ignoresSafeArea(edges:")
    check(page.index("$0.safeAreaInsets.top") > outer, name + "：顶部安全区量在忽略安全区之后，内屏竖放不会被返回键压住")
    check("DYProfileBackdrop(art: art, scroll: scroll)" in page, name + "：用同一套背景")
    check("zoom: DYSlideZoom(anchors: zoom)" in page and "playback.currentID }" in page,
          name + "：从格子放大，返回缩回最后看的那格")
zoom = slide[slide.index("func useZoom"):slide.index("override func viewWillAppear")]
check("interactiveDismissShouldBegin" in zoom and "touch.location.x < DYEdgeBackStrip.stripWidth" in zoom,
      "只有左边缘能拖回去：上下滑留给换条，捏合留给画面大小")
check("modalPresentationStyle = .overFullScreen" in zoom, "放大时底下那页不摘掉：摘掉再装回来「我的」会整页空白")
check("button.contextMenu {\n                if selection == nil {" in grid,
      "多选和平时是同一套格子：分成两套时点「管理」勾选圈出不来")
check("return zoom == nil && !backBlocked" in slide, "放大打开的页不再挂滑入那套边缘手势")
check("CATransaction.flush()" in slide[slide.index("override func viewWillAppear"):], "放大也是先动起来再装播放页")
menu = grid[grid.index("struct DYGridPeek"):]
check("ShareLink(item: a.webURL)" in menu and "forward" not in menu.lower(), "长按分享只走系统面板，不代发")
raise SystemExit(bool(fails))
