#!/usr/bin/env python3
"""筛得严又快断货时用相似推荐补短视频：只补缺口、穿插着放、补来的不当起点、遇到验证就停。"""
from source_files import read_source
from pathlib import Path
import subprocess, tempfile

ROOT = Path(__file__).resolve().parents[1] / "DouDuo"
FEED = read_source(ROOT / "DouyinFeedView.swift")
HOST = (ROOT / "DYRecommendFeedHost.swift").read_text()
LIFE = (ROOT / "DYFeedLifecycle.swift").read_text()

# --- 接线 ---
assert "host.topUpRelated(); host.topUpGalleries()" in LIFE, "定时器补短视频"
top = HOST[HOST.index("func topUpRelated()"):HOST.index("func openSearch()")]
for need in ("appIsActive", "coverHold", "tab == .recommend", "!feed.offlinePlayback", "!refreshing", "feed.strict", "lastReadCaptcha"):
    assert need in top, f"补短视频缺条件: {need}"
grew = HOST[HOST.index("func feedGrew()"):HOST.index("func reachedEnd")]
assert grew.index("DYFeedRelated.shared.weave(") < grew.index("preloader.update"), "先补再预热"
assert "DYFeedRelated.shared.reset()" in HOST[HOST.index("func reloadRecommendationsAfterLogin()"):], "换账号清掉旧存货"
assert "DYFeedRelated.shared.drop(sameAuthorAs:" in HOST[HOST.index("func dislike("):HOST.index("func feedGrew()")], "不感兴趣的作者一起拿掉"

# --- 运行真实代码 ---
model = FEED[FEED.index("struct DYAweme:"):FEED.index("/// 点赞/收藏的结果")]
feed = FEED[FEED.index("@MainActor\nfinal class DYFeedModel"):FEED.index("private struct DYFeedHostFrameKey")]
harness = r"""
enum DYLiveModel { static func log(_ text: String) {} }
enum DYGalleryError: Error { case verify }
struct Boom: Error {}
@MainActor final class DouyinBridge {
    var asked: [String] = []
    var answer: (String) throws -> [DYAweme] = { _ in [] }
    func fetchFeed() async throws -> (items: [DYAweme], hasMore: Bool) { ([], true) }
    func relatedVideos(_ id: String) async throws -> [DYAweme] { asked.append(id); return try answer(id) }
    func relatedGalleries(_ id: String) async throws -> [DYAweme] { asked.append(id); return try answer(id) }
}
@main struct Verify {
    @MainActor static func main() async {
        var bad = 0
        func check(_ ok: Bool, _ s: String) { print((ok ? "PASS " : "FAIL ") + s); if !ok { bad += 1 } }
        func item(_ id: String, pics: Int = 0, digg: Int = 500, by: String? = nil, tags: [String]? = nil, ad: Bool? = nil, sec: Double = 30, wide: Bool = false) -> DYAweme {
            var a = DYAweme(id: id, desc: "", width: wide ? 1920 : 1080, height: wide ? 1080 : 1920, duration: sec,
                play: pics > 0 ? nil : "https://example.com/" + id, cover: nil, images: (0..<pics).map { "https://example.com/\(id)/\($0)" },
                author: .init(name: "测试", avatar: nil, secUid: by ?? "au-" + id, uid: nil),
                stats: .init(digg: digg, comment: 0, collect: 0, share: 0), music: "", userDigged: nil, isCollect: nil, hashtagNames: tags)
            a.isAd = ad
            return a
        }
        func videos(_ n: Int, _ p: String = "v") -> [DYAweme] { (0..<n).map { item("\(p)\($0)") } }
        let name = "DouDuoFeedRelated." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        func model(_ items: [DYAweme]) -> DYFeedModel { let m = DYFeedModel(defaults: defaults); m.items = items; return m }

        typealias R = DYFeedRelated
        let gal = DYFeedGallery()
        defaults.set(60, forKey: "douyin_short_only_v1")

        // 存货
        var g = R(), m = model(videos(3) + [item("dup")])
        let n = g.accept([item("long", sec: 61), item("pic", pics: 3), item("ad", ad: true), item("dup"), item("a", by: "x"), item("b", by: "x"),
                          item("c"), item("d"), item("e")], seed: m.items[0], feed: m)
        check(n == 3 && g.stock.map(\.id) == ["a", "c", "d"], "超时长、图文、广告、重复、同作者不要，最多三条 \(g.stock.map(\.id))")
        DYFeedModel.isSeen = { $0 == "seen" }
        g = R(); _ = g.accept([item("seen"), item("new")], seed: m.items[0], feed: m)
        check(g.stock.map(\.id) == ["new"], "看过的不要"); DYFeedModel.isSeen = { _ in false }
        defaults.set(true, forKey: "douyin_portrait_only_v1")
        g = R(); _ = g.accept([item("w", wide: true), item("t")], seed: m.items[0], feed: m)
        check(g.stock.map(\.id) == ["t"], "只放竖屏时横的不要")
        m.pool = [item("poolwide", wide: true)]; m.items = []
        check(R().pickSeeds(m, current: -1, finished: []).map(\.id) == ["poolwide"], "一条都没有时拿池里方向不合适的当起点")
        defaults.set(false, forKey: "douyin_portrait_only_v1")
        m = model(videos(2)); m.screenWide = true
        g = R(); _ = g.accept([item("w", wide: true), item("t")], seed: m.items[0], feed: m)
        check(g.stock.map(\.id) == ["w"], "横着看只放横屏时竖的不要")

        // 起点
        m = model(videos(6)); m.liked = ["v1"]
        g = R(); let seeds = g.pickSeeds(m, current: 2, finished: ["v0"], limit: 10).map(\.id)
        check(seeds == ["v1", "v2", "v0", "v3", "v4", "v5"], "看完/点赞的、当前和没刷到的轮着来 \(seeds)")
        check(R().pickSeeds(model(videos(1)), current: 0, finished: []).map(\.id) == ["v0"], "只有一条时拿它当起点")

        // 穿插
        func fill(_ g: R, _ k: Int, _ m: DYFeedModel) { for i in 0..<k { _ = g.accept([item("r\(i)")], seed: item("s\(i)"), feed: m) } }
        g = R(); m = model(videos(8)); fill(g, 9, m); _ = g.weave(into: m, current: 0)
        check(m.items.map(\.id) == ["v0", "v1", "v2", "r0", "v3", "r1", "v4", "r2", "v5", "v6", "v7"], "隔一条插一条，前两条不动，够十条就停 \(m.items.map(\.id))")
        check(!g.pickSeeds(m, current: 0, finished: ["r0"], limit: 20).contains { $0.id.hasPrefix("r") }, "补来的不当起点")
        check(g.weave(into: m, current: 0) == 0, "够了不再插")
        g = R(); m = model(videos(1)); fill(g, 9, m); _ = g.weave(into: m, current: 0)
        check(m.items.count == 6 && m.items[0].id == "v0", "快断货时接在末尾，补到五条 \(m.items.map(\.id))")
        g = R(); m = model([]); fill(g, 2, m); _ = g.weave(into: m, current: -1)
        check(m.items.map(\.id) == ["r0", "r1"], "一条都没有时也能补")
        g = R(); m = model(videos(12)); fill(g, 3, m); check(g.weave(into: m, current: 0) == 0, "后面够十条不插")
        g = R(); m = model(videos(3)); _ = g.accept([item("r", by: "au-v2")], seed: item("s"), feed: m)
        check(g.weave(into: m, current: 0) == 0 && g.stock.count == 1, "同作者刚出现过就先留着")
        g.drop(sameAuthorAs: m.items[2]); check(g.stock.isEmpty, "不感兴趣的作者从存货拿掉")
        g = R(); m = model(videos(3)); fill(g, 2, m); m.offlinePlayback = true
        check(g.weave(into: m, current: 0) == 0, "离线不插"); m.offlinePlayback = false
        defaults.set(0, forKey: "douyin_short_only_v1"); check(g.weave(into: m, current: 0) == 0, "不筛就不插")

        // 请求
        let b = DouyinBridge(); b.answer = { q in (0..<3).map { item("\(q)-\($0)") } }
        g = R(); m = model(videos(3))
        await g.topUp(b, feed: m, current: 0, gallery: gal); check(b.asked.isEmpty, "不筛就不请求")
        defaults.set(60, forKey: "douyin_short_only_v1")
        await g.topUp(b, feed: model(videos(12)), current: 0, gallery: gal); check(b.asked.isEmpty, "存货够不请求")
        m.loading = true
        await g.topUp(b, feed: m, current: 0, gallery: gal)
        check(b.asked.count == 3 && g.stock.count == 9, "推荐正在拉也去要，一轮最多三个起点 asked=\(b.asked.count)")
        g = R(); b.asked = []; b.answer = { _ in throw DYGalleryError.verify }
        await g.topUp(b, feed: m, current: 0, gallery: gal)
        check(b.asked.count == 1 && g.nextRound.timeIntervalSinceNow > 1700 && gal.nextRound.timeIntervalSinceNow > 1700, "遇到验证立刻停，图文那边一起停半小时")
        await g.topUp(b, feed: m, current: 0, gallery: gal); check(b.asked.count == 1, "停的时候不再发")
        g = R(); b.answer = { _ in throw Boom() }
        await g.topUp(b, feed: m, current: 0, gallery: gal); check((100...120).contains(g.nextRound.timeIntervalSinceNow), "其他错误停两分钟")
        g = R(); let t = Date(timeIntervalSince1970: 0); var w: [Double] = []
        for _ in 0..<5 { g.noteRound(added: 0, now: t); w.append(g.nextRound.timeIntervalSince(t)) }
        check(w == [15, 30, 60, 120, 120], "没收获逐次拉长 \(w)")
        g.reset(); check(g.nextRound == .distantPast && g.stock.isEmpty, "换账号重来")
        exit(bad == 0 ? 0 : 1)
    }
}
"""
with tempfile.TemporaryDirectory(prefix="douduo-feed-related-") as d:
    d = Path(d)
    gallery = (ROOT / "DYFeedGallery.swift").read_text().replace("enum DYGalleryError: Error { case verify }", "")
    related = (ROOT / "DYFeedRelated.swift").read_text()
    (d / "Verify.swift").write_text("import Foundation\nimport SwiftUI\nimport Combine\n" + model + feed + gallery + related + harness)
    subprocess.run(["swiftc", "-parse-as-library", "-module-cache-path", str(d / "m"), str(ROOT / "DYVideoFit.swift"),
                    str(ROOT / "DYHashtag.swift"), str(ROOT / "DYHashtagFilter.swift"), str(d / "Verify.swift"), "-o", str(d / "v")], check=True)
    subprocess.run([str(d / "v")], check=True)
print("PASS feed gallery")
