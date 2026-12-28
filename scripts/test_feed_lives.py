#!/usr/bin/env python3
"""推荐里的直播：两个之间至少隔 8 条、等太久丢掉、慢线路先换、真断货才顶上；下一条是直播就提前连好。"""
from source_files import read_source
from pathlib import Path
import subprocess, sys, tempfile

ROOT = Path(__file__).resolve().parents[1] / "DouDuo"
FEED = read_source(ROOT / "DouyinFeedView.swift")
WARM = (ROOT / "DYFeedLiveWarm.swift").read_text()
PAGE = (ROOT / "DYFeedLivePage.swift").read_text()
HOST = (ROOT / "DYRecommendFeedHost.swift").read_text()
LIFE = (ROOT / "DYFeedLifecycle.swift").read_text()

# --- 接线 ---
update = WARM[WARM.index("func update(current:"):WARM.index("private var armed")]
assert update.index('release(reason: "moved")') < update.index("connectAhead(after:"), "先断旧的再排新的，反过来刚排上的会被取消"
allowed = WARM[WARM.index("private static var aheadAllowed"):WARM.index("private func connectAhead")]
for need in ("cellular", "DYStream.saving", "releaseBacklog", "thermalState", "coverHold", "liveEnabled"):
    assert need in allowed, f"提前连缺条件: {need}"
release = WARM[WARM.index("func release(reason: String)"):]
assert release.index('["background", "offline", "threads"].contains(reason)') < release.index("guard let h = warm"), "没连上时退后台也要取消排队"
assert "warmIsAhead, left > 0" in WARM, "流量下划动才连的那一路，弹回就断"
assert LIFE.index("DYFeedLiveUpgrade.install()") < LIFE.index("restoreForLaunch()"), "拉推荐前就要装好换线路"
assert "displayedPictures" in PAGE and "DDFEEDLIVE shown" in PAGE, "记真正显示第一帧的时间"
assert HOST.count("feed.placeSpareLive()") == 2 and "feed.dropStaleLives(after: i)" in HOST, "断货顶上、过期清理都接上"

PAGER = (ROOT / "DYPagingSpeed.swift").read_text()
assert PAGER.count("DYFeedLiveWarm.shared.intent(to:") == 2, "划动中连一次，甩得快时松手补一次"
assert "soon.first { $0.id == id }" in WARM and "upcoming: feed.items.dropFirst(i + 1)" in HOST, "连着快划也知道下一条是直播"

assert HOST.count("warmLive(at: i)") == 2, "换条和列表变长都要更新提前连的名单"

# --- 运行真实代码 ---
model = FEED[FEED.index("struct DYAweme:"):FEED.index("/// 点赞/收藏的结果")]
feed = FEED[FEED.index("@MainActor\nfinal class DYFeedModel"):FEED.index("private struct DYFeedHostFrameKey")]
harness = r"""
@MainActor final class DouyinBridge {
    var pages: [[DYAweme]] = []
    func fetchFeed() async throws -> (items: [DYAweme], hasMore: Bool) { await Task.yield(); return (pages.isEmpty ? [] : pages.removeFirst(), true) }
}
enum DYLiveModel { static func log(_ text: String) {} }
@main struct Verify {
    @MainActor static func main() async {
        var bad = 0
        func check(_ ok: Bool, _ s: String) { print((ok ? "PASS " : "FAIL ") + s); if !ok { bad += 1 } }
        func item(_ id: String, live: Bool = false, fast: Bool = true, seconds: Double = 30) -> DYAweme {
            DYAweme(id: id, desc: "", width: 1080, height: 1920, duration: live ? 0 : seconds, play: live ? nil : "https://example.com/" + id,
                cover: nil, images: [], author: .init(name: "测试", avatar: nil, secUid: nil, uid: nil),
                stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "", userDigged: nil, isCollect: nil, hashtagNames: nil,
                live: live ? .init(roomID: id, webRid: id, title: "", owner: "", hls: ["HD1": "h"], flv: fast ? ["HD1": "f"] : [:]) : nil)
        }
        func lives(_ m: DYFeedModel) -> [Int] { m.items.indices.filter { m.items[$0].live != nil } }
        let name = "DouDuoFeedLives." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }

        // 每页四个直播两条视频
        let b = DouyinBridge(), m = DYFeedModel(defaults: defaults)
        b.pages = (0..<60).map { p in (0..<4).map { item("L\(p)-\($0)", live: true) } + (0..<2).map { item("v\(p)-\($0)") } }
        for _ in 0..<12 { _ = await m.loadMore(b) }
        let at = lives(m), gaps = zip(at.dropFirst(), at).map { $0 - $1 - 1 }
        check(at.count > 3 && (gaps.min() ?? 0) >= 8, "直播再多，两个之间也隔 8 条以上 \(gaps)")
        check((at.first ?? 0) >= 4, "一上来不先放直播")
        check(m.pool.filter { $0.live != nil }.count <= 3, "候选里最多存 3 个直播")

        // 筛得严：视频大多被筛掉，直播也不能扎堆
        defaults.set(60, forKey: "douyin_short_only_v1")
        let s = DYFeedModel(defaults: defaults)
        b.pages = (0..<80).map { p in [item("SL\(p)", live: true), item("long\(p)", seconds: 300), item("ok\(p)")] }
        for _ in 0..<10 { _ = await s.loadMore(b) }
        let sat = lives(s)
        check(sat.count > 1 && zip(sat.dropFirst(), sat).allSatisfy { $0 - $1 > 8 }, "只刷短视频时直播也隔得开 \(sat)")
        defaults.set(0, forKey: "douyin_short_only_v1")

        // 等太久
        let t = Date(timeIntervalSince1970: 1000), o = DYFeedModel(defaults: defaults)
        let old = item("old", live: true), new = item("new", live: true)
        o.noteLives([old], now: t); o.noteLives([new], now: t.addingTimeInterval(500))
        o.items = (0..<9).map { item("i\($0)") } + [old] + (0..<9).map { item("j\($0)") } + [new]
        o.dropStaleLives(after: 8, now: t.addingTimeInterval(700))
        check(o.items.contains { $0.id == "old" }, "紧接着的下一条不动，免得划到一半变掉")
        o.dropStaleLives(after: 7, now: t.addingTimeInterval(700))
        check(!o.items.contains { $0.id == "old" } && o.items.contains { $0.id == "new" }, "排队超过 10 分钟的拿掉，没到的留着")
        o.pool = [item("ghost", live: true)]
        o.fill(1, now: t)
        check(o.pool.isEmpty, "上次会话留下的直播不知道多旧，不用")

        // 慢线路
        DYFeedModel.upgradeLive = { a in
            guard a.id != "dead" else { return nil }
            var x = a; x.live?.flv = ["HD1": "f"]; return x
        }
        let u = DYFeedModel(defaults: defaults)
        u.items = (0..<9).map { item("u\($0)") }
        let slow = item("slow", live: true, fast: false), dead = item("dead", live: true, fast: false)
        u.pool = [slow, dead]
        u.fill(2)
        check(lives(u).isEmpty && u.pool.isEmpty, "没登记过的不排")
        u.noteLives([slow, dead]); u.pool = [slow, dead]
        u.fill(2)
        check(lives(u).isEmpty && u.pool.count == 2, "慢线路没换好前不排进列表")
        for _ in 0..<20 { await Task.yield() }
        check(u.pool.map(\.id) == ["slow"] && DYFeedModel.liveIsFast(u.pool[0]), "换到快线路留下，换不到的丢掉")
        u.fill(1)
        check(u.items.last?.id == "slow", "换好就能排")

        // 断货
        let e = DYFeedModel(defaults: defaults), a1 = item("a1", live: true), a2 = item("a2", live: true)
        e.items = [item("only")]; e.noteLives([a1, a2]); e.pool = [a1, a2]
        check(e.fill(2) == 0 && e.placeSpareLive() && e.items.last?.id == "a1", "后面真没视频了才拿直播顶上")
        check(!e.placeSpareLive(), "上一条已经是直播就不再顶")
        let only = DYFeedModel(defaults: defaults); b.pages = [[item("z", live: true)]]
        _ = await only.loadMore(b)
        check(only.items.map(\.id) == ["z"], "第一屏只有直播时也不留空白")
        exit(bad == 0 ? 0 : 1)
    }
}
"""
with tempfile.TemporaryDirectory(prefix="feed-lives-") as t:
    src, out = Path(t) / "Verify.swift", Path(t) / "test"
    src.write_text("import Foundation\nimport SwiftUI\nimport Combine\n" + model + feed + harness)
    r = subprocess.run(["swiftc", "-parse-as-library", "-module-cache-path", str(Path(t) / "m"), *[str(ROOT / f) for f in ("DYVideoFit.swift", "DYHashtag.swift", "DYHashtagFilter.swift")],
                        str(src), "-o", str(out)], capture_output=True, text=True)
    if r.returncode:
        print(r.stderr[:3000]); sys.exit(1)
    sys.exit(subprocess.run([str(out)]).returncode)
