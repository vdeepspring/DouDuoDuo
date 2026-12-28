import Foundation

/// 筛得严（只刷短视频 / 只放竖屏）又快没存货时，用「相似推荐」补短视频。
/// 网页推荐大多是长视频，1 分钟内的只有 5%～15%（2026-12）；拿短视频去要相似的，约三成合适。
/// 只补缺口：不筛或存货够时不请求；和推荐穿插着放；补来的不再当起点，否则题材越走越窄。
@MainActor
final class DYFeedRelated {
    static let shared = DYFeedRelated()

    /// 后面少于这么多条才补
    nonisolated static let lowWater = 10
    /// 后面少于这么多条算快断货：这时允许连着放
    nonisolated static let dryLine = 5
    /// 插入点离当前条至少这么远：紧跟着的两条播放器已经备好
    nonisolated static let lead = 3
    nonisolated static let perSeed = 3
    nonisolated static let seedsPerRound = 3

    private(set) var stock: [DYAweme] = []
    /// 补来的都记着：穿插时认得出，也不拿来当起点
    private(set) var relatedIDs: Set<String> = []
    private var usedSeeds: Set<String> = []
    private var recentSeedAuthors: [String] = []
    private var emptyRounds = 0
    private(set) var nextRound = Date.distantPast
    private(set) var fetching = false
    private var epoch = 0

    /// 换账号 / 重新登录：旧账号要来的不留
    func reset() {
        epoch += 1
        stock = []; relatedIDs = []; usedSeeds = []; recentSeedAuthors = []
        emptyRounds = 0; nextRound = .distantPast
    }

    /// 点了「不感兴趣」：存货里同一作者的也拿掉，也不再拿这条当起点
    func drop(sameAuthorAs item: DYAweme) {
        usedSeeds.insert(item.id)
        let key = DYFeedGallery.authorKey(item)
        stock.removeAll { $0.id == item.id || (key != nil && DYFeedGallery.authorKey($0) == key) }
    }

    nonisolated static func wanted(_ a: DYAweme) -> Bool {
        !a.id.isEmpty && a.images.isEmpty && a.live == nil && a.isAd != true && a.play != nil && a.duration > 0
    }

    /// 选起点：看完 / 点赞过的、还没刷到的、候选池里方向不合适的，轮着来。同作者不重复
    func pickSeeds(_ feed: DYFeedModel, current: Int, finished: [String], limit: Int = DYFeedRelated.seedsPerRound) -> [DYAweme] {
        func usable(_ a: DYAweme) -> Bool { Self.wanted(a) && !usedSeeds.contains(a.id) && !relatedIDs.contains(a.id) }
        let enjoyed = feed.items.prefix(current + 1).reversed().filter { usable($0) && (finished.contains($0.id) || feed.liked.contains($0.id)) }
        // 当前这条也算：刚打开时可能只有它
        let ahead = feed.items.dropFirst(max(0, current)).filter { a in usable(a) && !enjoyed.contains { $0.id == a.id } }
        var lists = [Array(enjoyed), Array(ahead), feed.allowedRecommendations(feed.pool).filter(usable)]
        var authors = Set(recentSeedAuthors), out: [DYAweme] = [], turn = 0
        while out.count < limit, lists.contains(where: { !$0.isEmpty }) {
            defer { turn += 1 }
            guard !lists[turn % 3].isEmpty else { continue }
            let a = lists[turn % 3].removeFirst()
            if let k = DYFeedGallery.authorKey(a), !authors.insert(k).inserted { continue }
            out.append(a)
        }
        return out
    }

    /// 一个起点要回来的：筛完最多留三条，同作者只留一条。返回留下几条
    @discardableResult
    func accept(_ answer: [DYAweme], seed: DYAweme, feed: DYFeedModel) -> Int {
        usedSeeds.insert(seed.id)
        if let k = DYFeedGallery.authorKey(seed) {
            recentSeedAuthors.append(k)
            if recentSeedAuthors.count > 4 { recentSeedAuthors.removeFirst() }
        }
        var have = Set(feed.items.map(\.id)).union(feed.pool.map(\.id)).union(stock.map(\.id))
        var authors = Set(stock.compactMap(DYFeedGallery.authorKey))
        var n = 0
        for a in feed.unseen(feed.allowedRecommendations(answer.filter(Self.wanted))) where n < Self.perSeed && feed.fits(a) {
            guard have.insert(a.id).inserted else { continue }
            if let k = DYFeedGallery.authorKey(a), !authors.insert(k).inserted { continue }
            stock.append(a)
            n += 1
        }
        return n
    }

    /// 下一条补在哪（插在这个下标前面）。平时两条补来的不挨着；快断货时直接接在末尾
    func slot(in items: [DYAweme], current: Int) -> Int? {
        let ahead = items.count - current - 1
        guard ahead < Self.lowWater else { return nil }
        func related(_ i: Int) -> Bool { items.indices.contains(i) && relatedIDs.contains(items[i].id) }
        let first = max(0, current + Self.lead)
        if first <= items.count, let at = (first...items.count).first(where: { !related($0 - 1) && !related($0) }) { return at }
        return ahead < Self.dryLine ? items.count : nil
    }

    /// 把存货补进后面。当前条和紧跟着的两条不动
    @discardableResult
    func weave(into feed: DYFeedModel, current: Int) -> Int {
        guard feed.strict, !stock.isEmpty, !feed.offlinePlayback, current >= -1, current < feed.items.count else { return 0 }
        // 排队期间用户可能改了筛选、转了方向，或在别处看过了
        let have = Set(feed.items.map(\.id)).union(feed.pool.map(\.id))
        stock = feed.unseen(feed.allowedRecommendations(stock)).filter { !have.contains($0.id) }
        var items = feed.items, placed = 0
        while let at = slot(in: items, current: current) {
            let near = Set(items[max(0, at - 5)..<min(items.count, at + 5)].compactMap(DYFeedGallery.authorKey))
            guard let i = stock.firstIndex(where: { a in
                feed.fits(a) && DYFeedGallery.authorKey(a).map { !near.contains($0) } ?? true
            }) else { break }
            let a = stock.remove(at: i)
            relatedIDs.insert(a.id)
            if a.userDigged == 1 { feed.liked.insert(a.id) }
            if a.isCollect == 1 { feed.collected.insert(a.id) }
            items.insert(a, at: at)
            placed += 1
        }
        if placed > 0 {
            feed.items = items
            feed.error = nil
            DYLiveModel.log("DDRELATED placed=\(placed) stock=\(stock.count) n=\(items.count) at=\(current)")
        }
        return placed
    }

    /// 一轮下来的间隔：有收获 8 秒，没收获 15、30、60、120 秒
    func noteRound(added: Int, now: Date = Date()) {
        emptyRounds = added > 0 ? 0 : emptyRounds + 1
        nextRound = now.addingTimeInterval(added > 0 ? 8 : min(120, 15 * pow(2, Double(min(emptyRounds, 4) - 1))))
    }
    /// 遇到验证停半小时，其他错误停 2 分钟；推荐照常刷
    func noteTrouble(captcha: Bool, now: Date = Date()) {
        nextRound = now.addingTimeInterval(captcha ? 1800 : 120)
    }

    /// 后面不够了就去要一轮，一个一个问，够了就停。
    /// 推荐正在拉也照样去要：断货时它几乎一直在拉。图文那边在问就等它问完（同一个接口）
    func topUp(_ bridge: DouyinBridge, feed: DYFeedModel, current: Int, gallery: DYFeedGallery) async {
        func short() -> Bool { feed.items.count - current - 1 + stock.count < Self.lowWater }
        guard feed.strict, !fetching, !gallery.fetching, short(), Date() >= nextRound, !feed.offlinePlayback else { return }
        let seeds = pickSeeds(feed, current: current, finished: gallery.finished)
        guard !seeds.isEmpty else { return }
        fetching = true
        defer { fetching = false }
        let mine = epoch
        var added = 0
        for (i, seed) in seeds.enumerated() where short() {
            if i > 0 { try? await Task.sleep(for: .milliseconds(1200)) }
            guard !Task.isCancelled, mine == epoch, feed.strict, !feed.offlinePlayback else { return }
            do {
                let answer = try await bridge.relatedVideos(seed.id)
                guard mine == epoch, !feed.offlinePlayback else { return }
                let n = accept(answer, seed: seed, feed: feed)
                added += n
                DYLiveModel.log("DDRELATED seed=\(seed.id.suffix(6)) videos=\(answer.count) kept=\(n) stock=\(stock.count)")
            } catch {
                guard mine == epoch else { return }
                let captcha = if case DYGalleryError.verify = error { true } else { false }
                noteTrouble(captcha: captcha)
                if captcha { gallery.noteTrouble(captcha: true) }
                DYLiveModel.log("DDRELATED stop captcha=\(captcha) \(error.localizedDescription)")
                return
            }
        }
        noteRound(added: added)
    }
}
