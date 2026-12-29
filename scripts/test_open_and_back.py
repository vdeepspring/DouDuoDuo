#!/usr/bin/env python3
"""点开和返回统一：格子点开放大，列表行点开从右滑入，都能左缘跟手返回；拖进度不带着整页重算。"""
import pathlib, re
R = pathlib.Path(__file__).resolve().parents[1] / "DouDuo"
fails = []


def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok:
        fails.append(msg)


def read(name):
    return (R / name).read_text()


for name in ("DYSearchScreen", "DYLibraryScreens", "DYNoticeScreens", "DouyinMessages", "DouyinRelations"):
    check(".fullScreenCover(" not in read(name + ".swift"), name + "：不再从底下弹上来")
check(".dySlideCover(item: $relations)" in read("DYMineScreen.swift"), "关注 / 粉丝从右滑入")
for name in ("DYSearchScreen", "DYLibraryScreens"):
    s = read(name + ".swift")
    check("zoom: DYSlideZoom(anchors: zoom) { open?.playback.currentID }" in s and "zoom: zoom)" in s, name + "：格子点开放大，返回缩回最后看的那格")
check("onDismiss: { state.presentsVideo = false }" in read("DYSearchScreen.swift"), "搜索：播放器关完才放开分栏切换")
# 滑入 / 放大的页要用外面给的关闭动作；播放器自己那条不跟手的左缘返回也靠它让位
for f in R.glob("*.swift"):
    for m in re.finditer(r"\.dySlideCover\(item: \$\w+.*?\{ \w+, (\w+) in\n(.*?)\n        \}", f.read_text(), re.S):
        check(m[1] in m[2], f"{f.name}：把关闭动作交给滑入的页")
style, grid = read("DYProfileStyle.swift"), read("DYGrid.swift")
check(grid.count("thumbnailMaxPixel: ImageCache.gridPixel") == 2, "作品格子和长按预览用缩略图")
check("ImageCache.shared.gridCover($0)" in style, "放大用的封面也认缩略图")

p = read("ShortVideoPlayer.swift")
check(not re.search(r"@State private var (seekPreview|seekDelta|previewImage)\b", p), "拖动位置不放在整页的状态里")
check(".onChange(of: seekPreview)" not in p, "整页不监听拖动位置")
hud = p[p.index("private var seekHUD"):p.index("private func progressBar")]
check("DDSeekReader(scrub: scrub)" in hud and not re.search(r"\b(seekPreview|seekDelta|previewImage)\b", hud), "预览气泡在自己那一层里读")
check(".task(id: isCurrent && danmakuOn)" in read("DYVideoPage.swift"), "弹幕关着不下载")
push, slide = read("DYPagePush.swift"), read("DYSlideCover.swift")
check("guard nav.transitionCoordinator == nil else { return retry() }" in push, "作者页：动画没走完时点返回要记着，走完再退，不能丢")
close = slide[slide.index("    func close() {"):slide.index("// MARK: 从格子放大")]
check(close.index("presentedViewController?.isBeingDismissed") < close.index("        closing = true"), "滑入的页：上面那页正在收时先等，不能先记成已经在关")
raise SystemExit(bool(fails))
