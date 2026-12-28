import Foundation

extension DouyinBridge {
    private struct GalleryPage: Decodable { let status: Int; let code: Int?; let raw: Int; let items: [DYAweme] }

    /// 相似推荐：拿一条作品要相似的，只留图文
    func relatedGalleries(_ id: String) async throws -> [DYAweme] { try await related(id, kind: "gallery") }
    /// 同一个接口，只留视频（见 DYFeedRelated）
    func relatedVideos(_ id: String) async throws -> [DYAweme] { try await related(id, kind: "video") }

    /// 有的作品没有相似推荐（status_code 4），当作空的
    private func related(_ id: String, kind: String) async throws -> [DYAweme] {
        let started = Date()
        let d = try await call(Self.relatedJS, args: ["id": id, "kind": kind], attempts: 1)
        if let c = DYNative.lastReadCaptcha, c.at >= started, c.path.contains("/related/recommend/") { throw DYGalleryError.verify }
        let p = try JSONDecoder().decode(GalleryPage.self, from: d)
        DYLiveModel.log("\(kind == "video" ? "DDRELATED" : "DDGALLERYMIX") http=\(p.status) code=\(p.code ?? -1) raw=\(p.raw) \(kind)=\(p.items.count)")
        guard p.status == 200, let code = p.code else { throw DYError.blocked("HTTP \(p.status)") }
        guard code == 0 || code == 4 else { throw DYError.bad("相似推荐返回 \(code)") }
        return p.items
    }

    private static let relatedJS = #"""
    const r = await req('GET', '/aweme/v1/web/related/recommend/?' + q({ related_aweme_id: id, related_rt: '1' }));
    const d = parse(r.t) || {};
    const raw = d.aweme_list || [];
    const items = raw.filter(a => a && !!(a.images && a.images.length) === (kind === 'gallery') && !a.cell_room && !a.is_ads && !a.raw_ad_data).map(mapA);
    return JSON.stringify({ status: r.s, code: d.status_code ?? null, raw: raw.length, items });
    """#
}
