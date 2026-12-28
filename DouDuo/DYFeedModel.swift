// 推荐流的数据（原来在 DouyinFeedView.swift 里）
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

// MARK: - 推荐流

@MainActor
final class DYFeedModel: ObservableObject {
    @Published var items: [DYAweme] = []
    @Published var error: String?
    @Published var loading = false
    @Published var offlinePlayback = false
    @Published var savedOfflineIDs: [String] = []
    @Published var automaticOfflineIDs: [String] = []
    var failedRecommendationIDs: Set<String> = []
    var finishedOfflineID: String?
    /// 在这一条上往下划、后面还没有：找到就自动划过去
    var awaitingAfter: String?
    /// 过了这个时候才找到就不自动划了：人多半已经在看这一条
    var awaitingUntil = Date.distantPast
    var onlineContinuationID: String?
    var onlineRecoveryTask: Task<Void, Never>?
    var recoveringOnlineEpoch: Int?
    var offlineEpoch = 0
    var pathIsOffline = false
    /// 空推荐重试进行中，避免前台恢复和路径回调叠在一起再锁回离线
    var recoveringEmpty = false
    @Published var liked: Set<String> = []
    @Published var collected: Set<String> = []
    @Published var toast: String?
    /// 是否已登录抖音（登录后推荐流才按账号个性化，点赞/收藏才能进账号）
    @Published var isLoggedIn = false
    let defaults: UserDefaults
    /// 切换界面模式会换一套根视图：当前条和各条进度记在模型上，
    /// 新根视图接着播同一条，不重新拉推荐（见 handoff()）。
    var handoffCurrentID: String?
    var handoffPositions: [String: Double] = [:]

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func allowedRecommendations(_ candidates: [DYAweme]) -> [DYAweme] {
        let filter = DYHashtagFilter(rawValue: defaults.string(forKey: DYHashtagFilter.storageKey) ?? "")
        return withoutDisabledLive(candidates.filter { !filter.blocks(description: $0.desc, knownNames: $0.hashtagNames ?? []) })
    }

    /// 看过的不再推荐（开关「不再推荐看过的视频」，App 启动时注入 DYSeenHistory；脚本测试里默认什么都没看过）
    nonisolated(unsafe) static var isSeen: (String) -> Bool = { _ in false }
    /// 新拉到的推荐：去掉看过的（只用于刚从接口拿回来的，不动已经排进列表 / 正在播的）
    func unseen(_ fresh: [DYAweme]) -> [DYAweme] {
        let kept = fresh.filter { !Self.isSeen($0.id) }
        if kept.count < fresh.count { DYLiveModel.log("DDSEEN skip=\(fresh.count - kept.count)/\(fresh.count)") }
        return kept
    }

    /// 设置里关了「推荐里插入直播间」/「推荐里显示广告」（默认都开）就把对应条目拿掉，与标签过滤同一入口生效
    func withoutDisabledLive(_ items: [DYAweme]) -> [DYAweme] {
        // 键名写死成字面量：标签过滤脚本测试单独编译这段，拿不到 DYFeedExtras
        let live = defaults.object(forKey: "douyin_feed_live_v1") as? Bool ?? true
        let ads = defaults.object(forKey: "douyin_feed_ads_v1") as? Bool ?? true
        // 「只刷短视频」（同 DYFeedExtras.shortOnlyKey）：0 = 关；否则只留时长不超过这么多秒的视频
        let shortMax = defaults.integer(forKey: "douyin_short_only_v1")
        return items.filter { !Self.isMiniGameCard($0) && (live || $0.live == nil) && (ads || $0.isAd != true) && (shortMax <= 0 || Self.isShortVideo($0, maxSeconds: shortMax)) }
    }
    /// 小游戏推广卡（多带 #抖音小站）：给的「播放地址」是静态资源站上的一段音频，当视频放只有一片糊的封面，还要白等几秒
    static func isMiniGameCard(_ a: DYAweme) -> Bool {
        a.live == nil && a.images.isEmpty && a.play.flatMap { URL(string: $0)?.host }?.hasSuffix("bytednsdoc.com") == true
    }
    /// 图文、直播间没有时长，照常保留
    static func isShortVideo(_ a: DYAweme, maxSeconds: Int) -> Bool {
        a.live != nil || !a.images.isEmpty || a.duration <= Double(maxSeconds)
    }

    /// Keep the active video when possible; otherwise prefer the next surviving recommendation.
    @discardableResult
    func applyHashtagFilter(currentID: String?) -> String? {
        let previous = items
        let index = currentID.flatMap { id in previous.firstIndex { $0.id == id } } ?? 0
        items = allowedRecommendations(items)
        pool = allowedRecommendations(pool)
        if let currentID, items.contains(where: { $0.id == currentID }) { return currentID }
        let survivingIDs = Set(items.map(\.id))
        let next = previous.dropFirst(index).first { survivingIDs.contains($0.id) }?.id
        if items.isEmpty { fill(6); return items.first?.id }
        return currentID == nil ? items.first?.id : (next ?? items.last?.id)
    }

    /// 视频比屏幕窄（左右黑边）时自动放大铺满宽度；菜单里可关
    @AppStorage(DYVideoFit.preferenceKey) var autoFit = true
    /// 当前播放区是不是横的（宽 > 高），由页面布局同步
    var screenWide = false
    /// 候选池：拉到了但横屏限定下暂时不放的（保持推荐原顺序），以及启动时本地已缓存没看过的
    var pool: [DYAweme] = []
    static let poolCap = 80

    static func isPortrait(_ a: DYAweme) -> Bool { !a.images.isEmpty || a.isTallFrame }
    /// 「只放竖屏」的口径：直播间没有画面宽高，看它自己标的方向
    static func fitsPortrait(_ a: DYAweme) -> Bool { a.live == nil ? isPortrait(a) : Self.liveIsPortrait(a) }
    /// 启动时注入（同 isSeen）；脚本测试里默认都算竖的
    nonisolated(unsafe) static var liveIsPortrait: (DYAweme) -> Bool = { _ in true }
    /// 只放竖屏时翻了很多页仍凑不到：由推荐页弹一句提示
    var onPortraitShortage: (() -> Void)?

    /// 开了「只刷短视频」时横着看只放横屏
    var landscapeOnlyActive: Bool { screenWide && defaults.integer(forKey: "douyin_short_only_v1") > 0 }
    /// 竖着看且开了「竖屏时只放竖屏视频」（键名同 DYFeedExtras.portraitOnlyKey）：任何补货路径都不放横屏
    var portraitOnlyActive: Bool { !screenWide && defaults.bool(forKey: "douyin_portrait_only_v1") }

    /// 图文的规矩，哪一路来的都一样：单张图、点赞太少的不要，两条图文之间至少隔 galleryGap 条别的。
    nonisolated static let galleryGap = 9
    nonisolated static let galleryMinImages = 2
    nonisolated static let galleryMinLikes = 100
    /// 候选池里最多存几条图文，多了丢最早的
    nonisolated static let galleryStockCap = 10
    nonisolated static func galleryWanted(_ a: DYAweme) -> Bool {
        a.images.count >= galleryMinImages && a.stats.digg >= galleryMinLikes
    }
    /// 列表末尾能不能接一条图文。还没有过图文时不用等满一轮
    var galleryDue: Bool {
        let since = items.reversed().prefix { $0.images.isEmpty }.count
        return since + (since == items.count ? Self.galleryGap / 2 : 0) >= Self.galleryGap
    }

    /// 直播的规矩：两个之间至少隔 liveGap 条别的。直播没有时长，筛短视频、筛竖屏都拦不住它，
    /// 不隔开的话筛得越严越扎堆（真机日志里一半以上是紧挨着的，最多连着 14 个）
    nonisolated static let liveGap = 8
    /// 排队超过这么久就不要了：多半已经下播
    nonisolated static let liveLife: TimeInterval = 600
    /// 候选池里最多存几个，多了丢最早的
    nonisolated static let liveStockCap = 3
    /// 每个直播什么时候拿到的
    private var liveArrived: [String: Date] = [:]
    /// 只有慢线路（H.265 的 HLS，起播 2–7 秒，有的一直不出画）的直播去换 H.264 FLV，换不到回 nil。启动时注入
    nonisolated(unsafe) static var upgradeLive: @Sendable (DYAweme) async -> DYAweme? = { _ in nil }

    /// 列表末尾能不能接一个直播。还没有过直播时不用等满一轮
    var liveDue: Bool {
        let since = items.reversed().prefix { $0.live == nil }.count
        return since + (since == items.count ? Self.liveGap / 2 : 0) >= Self.liveGap
    }
    nonisolated static func liveIsFast(_ a: DYAweme) -> Bool { a.live.map { !$0.flv.isEmpty } ?? true }
    private func liveExpired(_ a: DYAweme, _ now: Date) -> Bool {
        a.live != nil && now.timeIntervalSince(liveArrived[a.id] ?? .distantPast) > Self.liveLife
    }

    /// 新拿到的直播记下时间；线路慢的先去换，换到了才有资格排进列表
    func noteLives(_ fresh: [DYAweme], now: Date = Date()) {
        for a in fresh where a.live != nil {
            liveArrived[a.id] = now
            guard !Self.liveIsFast(a) else { continue }
            Task { [weak self] in
                let better = await Self.upgradeLive(a)
                guard let self, let i = self.pool.firstIndex(where: { $0.id == a.id }) else { return }
                if let better, Self.liveIsFast(better) { self.pool[i] = better } else { self.pool.remove(at: i) }
                DYLiveModel.log("DDLIVEQUEUE upgrade room=\(a.id.suffix(6)) ok=\(better != nil ? 1 : 0)")
            }
        }
    }

    /// 已经排进列表、但等太久的直播拿掉。正在看的和紧接着的那条不动
    func dropStaleLives(after index: Int, now: Date = Date()) {
        guard index + 2 < items.count, items[(index + 2)...].contains(where: { liveExpired($0, now) }) else { return }
        let before = items.count
        items = items.enumerated().filter { $0.offset < index + 2 || !liveExpired($0.element, now) }.map(\.element)
        DYLiveModel.log("DDLIVEQUEUE stale=\(before - items.count)")
    }

    /// 后面一条视频都没有了：放一个直播顶上，总比划不动好。上一条已经是直播就算了，不然又连成一串
    @discardableResult
    func placeSpareLive(now: Date = Date()) -> Bool {
        guard items.last?.live == nil,
              let i = pool.firstIndex(where: { $0.live != nil && Self.liveIsFast($0) && !liveExpired($0, now) && fits($0) }) else { return false }
        items.append(pool.remove(at: i))
        DYLiveModel.log("DDLIVEQUEUE spare")
        return true
    }

    /// 方向合不合适：只放竖屏 / 只放横屏时用，其余都行
    func fits(_ a: DYAweme) -> Bool {
        portraitOnlyActive ? Self.fitsPortrait(a) : landscapeOnlyActive ? !Self.isPortrait(a) : true
    }

    /// 从候选池往列表里排最多 maxN 条，保持推荐原顺序；没轮到的图文留在池里；只放竖屏 / 只放横屏时不合适的留在池里，
    /// 换个方向拿还能用
    @discardableResult
    func fill(_ maxN: Int, now: Date = Date()) -> Int {
        pool = allowedRecommendations(pool).filter { !liveExpired($0, now) }
        var n = 0
        while n < maxN {
            let due = galleryDue, live = liveDue
            guard let i = pool.firstIndex(where: {
                fits($0) && (due || $0.images.isEmpty) && ($0.live == nil || live && Self.liveIsFast($0))
            }) else { break }
            items.append(pool.remove(at: i)); n += 1
        }
        return n
    }

    /// 选片口径 / 方向变了：当前条之后的重新排（当前这条不动，不打断播放）
    func remix(after index: Int?) {
        let keep = (index ?? -1) + 1
        guard keep <= items.count else { return }
        let upcoming = Array(items[keep...])
        items.removeSubrange(keep...)
        pool = upcoming + pool
        fill(max(upcoming.count, 6))
        trimPool()
        resetTopUp()
    }

    // MARK: 存货

    /// 没看到的存货留到下次打开先用。只在筛得严时存：不筛的话现要一页就够
    struct Stock: Codable { var savedAt: Date, account: String, items: [DYAweme] }
    static let stockLife: TimeInterval = 24 * 3600

    /// 只留播放地址不会很快过期的：`/aweme/v1/play/` 放了四天还能播，直连 CDN 的几小时就 403，拿来起播会一直干等
    func stock(after index: Int, account: String, now: Date = Date()) -> Stock? {
        guard strict, !offlinePlayback else { return nil }
        let upcoming = Array(items.dropFirst(index + 1)) + pool
        let lasting = allowedRecommendations(upcoming).filter {
            $0.live == nil && $0.images.isEmpty && $0.isAd != true && $0.play?.contains("/aweme/v1/play/") == true
        }
        return Stock(savedAt: now, account: account, items: Array(lasting.prefix(Self.poolCap)))
    }

    /// 排在现有候选后面：启动仍先放已经下好的那几条
    @discardableResult
    func restock(_ stock: Stock, account: String, now: Date = Date()) -> Int {
        let age = now.timeIntervalSince(stock.savedAt)
        guard strict, stock.account == account, age >= 0, age < Self.stockLife else { return 0 }
        let have = Set(items.map(\.id)).union(pool.map(\.id))
        let usable = unseen(allowedRecommendations(stock.items)).filter { !have.contains($0.id) }
        pool += usable
        return usable.count
    }

    /// 启动时把本地已缓存、没看过、又不在列表里的放到候选池最前（秒开）
    func seedPool(_ cached: [DYAweme]) {
        let have = Set(items.map(\.id)).union(pool.map(\.id))
        pool = allowedRecommendations(cached).filter { !have.contains($0.id) } + pool
    }

    private func trimPool() {
        var extra = pool.filter { !$0.images.isEmpty }.count - Self.galleryStockCap
        pool.removeAll { a in
            guard extra > 0, !a.images.isEmpty else { return false }
            extra -= 1
            return true
        }
        var spare = pool.filter { $0.live != nil }.count - Self.liveStockCap
        pool.removeAll { a in
            guard spare > 0, a.live != nil else { return false }
            spare -= 1
            return true
        }
        // 超上限：先丢当前用得少的那一类里最早的（横屏限定丢竖屏；竖着看丢横屏，接口横屏本来就多）
        while pool.count > Self.poolCap {
            let dropPortrait = landscapeOnlyActive
            if let i = pool.firstIndex(where: { Self.isPortrait($0) == dropPortrait }) { pool.remove(at: i) }
            else { pool.removeFirst() }
        }
    }

    /// 筛得严：只刷短视频、只放竖屏 / 横屏。实测一页六条里常常只有零到一条能放（2026-12）
    var strict: Bool { portraitOnlyActive || defaults.integer(forKey: "douyin_short_only_v1") > 0 }
    /// 筛得严时补得慢：趁看视频时多囤，快划才不断货
    var upcomingTarget: Int { strict ? 30 : 10 }
    /// 出过错（安全验证、网络断）：这之前一次只要一页，不催
    private(set) var cautiousUntil = Date.distantPast
    private func pagesAtOnce(_ now: Date = Date()) -> Int { strict && now >= cautiousUntil ? 2 : 1 }

    /// 要一页，或者同时要两页。两页里有一页成了就用那一页；出错后十分钟内退回一次一页
    private func fetchPages(_ bridge: DouyinBridge, _ n: Int) async throws -> [[DYAweme]] {
        guard n > 1 else {
            do { return [try await bridge.fetchFeed().items] }
            catch { if !(error is CancellationError) { cautiousUntil = Date().addingTimeInterval(600) }; throw error }
        }
        @Sendable func one() async -> Result<[DYAweme], Error> {
            do { return .success(try await bridge.fetchFeed().items) } catch { return .failure(error) }
        }
        async let a = one()
        async let b = one()
        var pages: [[DYAweme]] = [], failure: Error?
        for r in [await a, await b] {
            switch r {
            case .success(let page): pages.append(page)
            case .failure(let error): failure = error
            }
        }
        if let failure {
            if !(failure is CancellationError) {
                cautiousUntil = Date().addingTimeInterval(600)
                DYLiveModel.log("DDSUPPLY 出错，十分钟内一次只要一页：\(failure.localizedDescription)")
            }
            if pages.isEmpty { throw failure }
        }
        return pages
    }
    /// 后台补货的刹车：连着没收获就越等越久（10、20、40、60 秒），有收获立刻恢复
    private var emptyTopUps = 0
    private(set) var nextTopUp = Date.distantPast
    /// 筛得严时一轮没收获很平常，等得短些（4、8、16、20 秒）；
    /// 后面已经有十条以上就不急，隔 8 秒再要一轮
    func noteTopUp(added: Int, left: Int = 0, now: Date = Date()) {
        emptyTopUps = added > 0 ? 0 : emptyTopUps + 1
        nextTopUp = added > 0 ? now.addingTimeInterval(left >= 10 ? 8 : 0) : now.addingTimeInterval(min(strict ? 20 : 60, (strict ? 4 : 10) * pow(2, Double(min(emptyTopUps, 4) - 1))))
    }

    // 划到末尾比后台补货更急。定时重试也要退避，避免空页或断网时不停请求。
    private var refillDelay: TimeInterval = 0
    private(set) var nextRefill = Date.distantPast
    func noteRefill(added: Int, now: Date = Date()) {
        refillDelay = added > 0 ? 0 : min(30, max(2, refillDelay * 2))
        nextRefill = now.addingTimeInterval(refillDelay)
    }

    func resetTopUp() {
        emptyTopUps = 0; nextTopUp = .distantPast
        refillDelay = 0; nextRefill = .distantPast
    }

    /// background = 停在一条上时的后台补货：每次最多翻 3 页（刷新要等它结束，不能占太久），凑不到也不弹提示
    @discardableResult
    func loadMore(_ bridge: DouyinBridge, background: Bool = false,
                  excluding previous: Set<String> = []) async -> Int {
        guard !offlinePlayback else { return 0 }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" {
            if ProcessInfo.processInfo.environment["DOUDUO_TEST_RECONNECT_AFTER"] != nil {
                let seen = Set(items.map(\.id))
                items += allowedRecommendations(Self.hashtagFixtures).filter { !seen.contains($0.id) }
            }
            error = items.isEmpty ? "暂时没有符合屏蔽关键词条件的推荐" : nil
            return 0
        }
        #endif
        guard !loading, !Task.isCancelled else { return 0 }
        loading = true
        let epoch = offlineEpoch
        let want = 6
        // 列表是空的（冷启动 / 下拉刷新）：先拿到能播的第一条就返回让它起播，剩下的由划动时的补拉接上；
        // 否则要凑满 6 条，只放竖屏时会白等好几页（每页约 2 秒）
        let firstScreen = items.isEmpty
        let enough = firstScreen ? 1 : want
        var added = fill(want)
        defer {
            if epoch == offlineEpoch {
                trimPool()
                if added > 0 { resetTopUp() }
            }
            loading = false
        }
        do {
            var pages = 0
            // 筛得严时多翻几页
            let atOnce = pagesAtOnce()
            let pageLimit = background ? 3 * atOnce : strict ? 16 : 8
            // 推荐流没有永久尾页。空页或 has_more=0 只影响本轮，定时器仍然可以续拉。
            var emptyPages = 0
            while added < enough && pages < pageLimit {
                try Task.checkCancellation()
                let batch = try await fetchPages(bridge, min(pagesAtOnce(), pageLimit - pages))
                guard !Task.isCancelled, !offlinePlayback, epoch == offlineEpoch else { return added }
                for page in batch {
                    pages += 1
                    var seen = Set(items.map(\.id)).union(pool.map(\.id)).union(previous)
                    let fresh = unseen(allowedRecommendations(page)).filter { a in
                        !a.id.isEmpty && (a.images.isEmpty ? a.play != nil || a.live != nil : Self.galleryWanted(a)) && seen.insert(a.id).inserted
                    }
                    // 筛得严时整页被筛掉很正常，不能当成「没内容了」就停手，真空页才算
                    emptyPages = page.isEmpty || (!strict && !items.isEmpty && fresh.isEmpty) ? emptyPages + 1 : 0
                    // 账号里已点赞/已收藏的，进页面就是选中态
                    for a in fresh {
                        if a.userDigged == 1 { liked.insert(a.id) }
                        if a.isCollect == 1 { collected.insert(a.id) }
                    }
                    noteLives(fresh)
                    pool.append(contentsOf: fresh)
                    added += fill(want - added)
                }
                if emptyPages >= 3 { break }
            }
            if items.isEmpty, placeSpareLive() { added = 1 }
            if added == 0, !background, portraitOnlyActive, !items.isEmpty { onPortraitShortage?() }
            DYLiveModel.log("DDMIX added=\(added) pages=\(pages) pool=\(pool.count) lives=\(pool.filter { $0.live != nil }.count) galleries=\(pool.filter { !$0.images.isEmpty }.count) landscapeOnly=\(landscapeOnlyActive) wide=\(screenWide) recent=\(items.suffix(20).filter(Self.isPortrait).count)/\(min(20, items.count))")
            error = (items.isEmpty && added == 0) ? (DYHashtagFilter(rawValue: defaults.string(forKey: DYHashtagFilter.storageKey) ?? "").tags.isEmpty
                ? (portraitOnlyActive ? "暂时没刷到竖屏视频，可稍后重试，或在设置里关掉「竖屏时只放竖屏视频」"
                    : defaults.integer(forKey: "douyin_short_only_v1") > 0 ? "这几页没有符合时长的短视频，可稍后重试或在设置里放宽时长"
                    : "暂时没刷到推荐，登录后或稍后再试") : "暂时没有符合屏蔽关键词条件的推荐，可调整屏蔽关键词或稍后重试") : nil
        } catch {
            if !offlinePlayback, epoch == offlineEpoch, items.isEmpty { self.error = error.localizedDescription }
        }
        return added
    }

    /// 点了「不感兴趣」：后面排好的和候选池里同一作者的也拿掉。返回拿掉的 id
    func dropUpcoming(sameAuthorAs item: DYAweme, after index: Int) -> [String] {
        func same(_ a: DYAweme) -> Bool {
            if let x = item.author.secUid, !x.isEmpty, x == a.author.secUid { return true }
            if let x = item.author.uid, !x.isEmpty, x != "0", x == a.author.uid { return true }
            return false
        }
        let queued = items.indices.contains(index + 1) ? items[(index + 1)...].filter(same) : []
        let gone = Set(queued.map(\.id)).union(pool.filter(same).map(\.id))
        guard !gone.isEmpty else { return [] }
        items = items.enumerated().filter { $0.offset <= index || !gone.contains($0.element.id) }.map(\.element)
        pool.removeAll { gone.contains($0.id) }
        return Array(gone)
    }

    func reset() { offlineEpoch += 1; handoffCurrentID = nil; items = []; error = nil; pool = []; liveArrived = [:]; resetTopUp() }
}
