#!/usr/bin/env python3
"""环境光：省电和接缝的几条底线，改坏了画面上不容易马上看出来。"""
from pathlib import Path
import sys

root = Path(__file__).resolve().parent.parent
a = (root / "DouDuo/DYVideoAmbient.swift").read_text()
p = (root / "DouDuo/ShortVideoPlayer.swift").read_text()
fails = 0


def check(ok, name):
    global fails
    print(("ok   " if ok else "FAIL ") + name)
    fails += 0 if ok else 1


check("sourceWidth = 96" in a and "kCVPixelBufferWidthKey" in a, "只向播放器要小图")
check("420YpCbCr8BiPlanarVideoRange" in a and "BiPlanarFullRange" not in a and "32BGRA," not in a, "要视频原生格式，不让系统整张转一遍")
check("kvImageDoNotTile" in a, "模糊单线程算，不为一张小图叫醒几个线程")
check("gap / stride" in a, "降速后的间隔不当成帧长，画面一动能回到 30 次")
check("cut ? 1 : pace[i]" in a, "切镜头当场换色")
check("func prime()" in a and "guard !primeWaiting, !wanted, !hasFrame" in a, "还没划到的先拿首帧算好留边")
check("ease > 0 ? ease" in a, "首帧没备好时从封面柔和过去，不硬切")
check("isLowPowerModeEnabled" in a and "thermalState" in a and "powerChanged" in a, "低电量 / 发热停取帧，恢复后叫醒")
check("static let band: CGFloat = 3" in a, "只盖进画面几个点，不挡视频")
check("- 1 / k) / Self.band" in a, "渐变从画面里面开始，边界外不透出暗线")
check("hasNewPixelBuffer" in a and "peak > 1" in a, "画面没变就不换图")
check("isActive && isPlaying" in p, "只有当前页在播才取帧")
# 每个播放器都要在起播前挂好：起播中再挂会让画面和声音顿一下
check(p.count("ambient.attach(") == 5, "五处新建播放器都提前挂好取帧")
check(p.count("ambient.detach()") == 3, "离开、重建、还给预热池都摘掉")
check("watching: Bool { commentsOpen && !touchpadEngaged }" in p and "lightsOff: Bool { watching && !(commentDrag?.leaving ?? false) }" in p
      and "let off = watching && !(drag?.leaving ?? false)" in p and ".opacity(off || dimmed ? 0 : 1)" in p
      and "restrictsPlaybackToPane ? 1 : 0) && !lightsOff" in p and ".opacity(visible ? 1 : 0)" in p and "isActive && isPlaying && visible," in p, "看评论时两层光都关掉，也不再取帧")
g = (root / "DouDuo/DYGalleryMusic.swift").read_text()
check("DYAmbientLight" not in g and "DYCoverBackdrop" not in g, "图文看评论时四周也是纯黑")
i, d, l = p.index("DYAmbientStage("), p.index("DYDanmakuLayer("), p.index("DYCoverBackdrop(url: posterURL)")
check(l < i < d, "层次：封面底、画面、环境光、弹幕")
sys.exit(1 if fails else 0)
