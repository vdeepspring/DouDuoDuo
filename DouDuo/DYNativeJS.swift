// 原生请求引擎：在 App 进程内的 JavaScriptCore 里执行现有的「请求 + 裁剪」脚本，
// 但脚本里的 req() 由 Swift 实现——Swift 自己算 a_bogus、带共享登录 cookie 直连抖音，不需要隐藏网页。
// 只跑「读」脚本（GET）；写操作仍走网页安全 SDK（登录票据只有网页能正确续签）。
import Foundation
import JavaScriptCore

@MainActor
final class DYNativeJS {
    static let shared = DYNativeJS()

    /// 与签名页网页同一个 UA；脚本里的公共参数（browser_name=Safari / os_name=Mac OS）就是按它声明的
    /// 跟 DYNative 同口径：原生登录会话用登录时的 Windows Chrome，网页登录会话用 Mac Safari
    static var userAgent: String { DYNative.userAgent }

    /// 判定一段脚本能否在原生引擎里跑：不发 POST、不碰页面（DOM / 安全 SDK / window 全局）。
    /// 返回用于日志的短名（脚本首行的接口路径），nil = 必须走网页。结果按脚本文本缓存。
    private static var nameCache: [Int: String?] = [:]
    static func isPageOnly(_ body: String) -> Bool {
        ["/web/search/item/", "/web/general/search/", "/web/discover/search/", "/web/live/search/",
         "/web/aweme/detail/", "/web/user/profile/other/"].contains(where: { body.contains($0) })
    }

    /// 形式上是 POST、实际只读数据的接口（原生开关「POST 形式的读接口」打开时按读接口走原生）
    static let postReadPaths = ["/aweme/v1/web/im/user/info/", "/aweme/v1/web/aweme/listcollection/", "/aweme/v1/web/comment/translate/"]

    static func isWrite(_ body: String) -> Bool {
        guard body.contains("'POST'") || body.contains("\"POST\"") else { return false }
        if DYNativeSwitch.postRead.on, isPostRead(body) { return false }
        return true
    }

    static func isPostRead(_ body: String) -> Bool { postReadPaths.contains { body.contains($0) } }

    static func path(of body: String) -> String? {
        body.range(of: #"/(aweme|webcast|web)/v\d/[a-zA-Z0-9_/]+"#, options: .regularExpression).map { String(body[$0]) }
    }

    static func name(of body: String) -> String? {
        let key = body.hashValue
        // 写脚本能不能原生跑取决于当前是哪种登录（网页登录不许原生写），切换登录后要立刻生效：先判、不进缓存
        if isWrite(body), !DYNative.writeEnabled { return nil }
        if let c = nameCache[key] { return c }
        let banned = ["document.", "window.", "location.", "localStorage", "navigator.",
                      "MutationObserver", "XMLHttpRequest", "fetch(", "byted_acrawler", "webpackChunk"]
        var result: String?
        // 搜索类接口（search/item、general/search、discover/search、live/search）抖音额外校验浏览器页面环境，
        // 原生直连会被 verify_check / bdturing 拦下；一律留在网页里跑。联想词 search/sug 不受影响，仍走原生。
        if isPageOnly(body) {
            nameCache[key] = .some(nil)
            return nil
        }
        if !banned.contains(where: { body.contains($0) }), body.contains("req(") {
            result = path(of: body) ?? "script"
        }
        nameCache[key] = result
        return result
    }

    /// 一次脚本跑完的结果。text 为 nil = 没跑成
    private struct Outcome: @unchecked Sendable {
        var text: String?
        /// 返回内容顶层的 HTTP 状态；内容不是对象时为 nil
        var status: Int?
        var noItems = false
    }

    /// 跑一段脚本：prelude（req 等辅助）+ body。返回脚本 return 的字符串。
    /// nil = 原生这次跑不了（脚本异常 / 超时 / 不是字符串），调用方回落网页。
    func run(prelude: String, body: String, args: [String: Any], name: String) async -> String? {
        let boxed = Args(value: args)
        let out = await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
            Self.queue.async { Self.execute(prelude: prelude, body: body, args: boxed.value, name: name) { cont.resume(returning: $0) } }
        }
        guard let text = out.text else { return nil }
        // 只走原生模式，或原生票据写请求：绝不回落到 Safari 网页环境（避免双端 UA 混用触发风控 / 掉登录）
        if DYNative.nativeOnly || (Self.isWrite(body) && DYNativeTicket.hasTicket) { return text }
        // 原生拿到的是「被拦 / 空列表」时不当成功：交给网页再取一次（网页有完整的安全 SDK 环境）
        if let s = out.status, s != 200 {
            DYLiveModel.log("DDNATIVEJS \(name) fallback status=\(s)")
            return nil
        }
        if out.noItems, name.contains("/tab/feed/") || name.contains("/search/") {
            DYLiveModel.log("DDNATIVEJS \(name) fallback empty")
            return nil
        }
        return text
    }

    private struct Args: @unchecked Sendable { let value: [String: Any] }

    /// 脚本只在这条线程上跑：接口原文动辄几百 KB，JSON.parse、裁剪、再拼回字符串都在里面，放主线程会顶掉换条那一帧。
    /// ⚠️ 只有脚本在这里。拼参数、签名、带 cookie、发请求仍在主线程的 perform 里，一步没变
    /// ⚠️ 必须是一条固定不换的线程，不能用 DispatchQueue：队列每次借到的线程不一样，
    /// 模拟器里进直播 9 次崩 4 次（KERN_PROTECTION_FAILURE，跳进 JIT 代码时没有执行权限）
    nonisolated private static let queue = ScriptThread()

    private final class ScriptThread: @unchecked Sendable {
        private let loop: CFRunLoop
        init() {
            let ready = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var made: CFRunLoop!
            let t = Thread {
                made = CFRunLoopGetCurrent()
                RunLoop.current.add(NSMachPort(), forMode: .default)   // 没有活也不退出
                ready.signal()
                while true { autoreleasepool { _ = RunLoop.current.run(mode: .default, before: .distantFuture) } }
            }
            t.name = "douduo.native-js"
            t.qualityOfService = .userInitiated
            t.stackSize = 4 << 20
            t.start()
            ready.wait()
            loop = made
        }
        /// 按调用先后一个个跑
        func async(_ work: @escaping () -> Void) {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { autoreleasepool(invoking: work) }
            CFRunLoopWakeUp(loop)
        }
        func async(after seconds: Double, _ work: @escaping () -> Void) {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { self.async(work) }
        }
    }
    /// 只在 queue 上用
    nonisolated(unsafe) private static let vm = JSVirtualMachine()!

    /// 在 queue 上调用；done 只回调一次，也在 queue 上
    nonisolated private static func execute(prelude: String, body: String, args: [String: Any], name: String,
                                            done finish: @escaping (Outcome) -> Void) {
        let ctx = JSContext(virtualMachine: vm)!
        var jsError: String?
        ctx.exceptionHandler = { _, e in jsError = e?.toString() }

        // req(method, path, body, headers) → Promise<{s,t,u,h}>
        let req: @convention(block) (String, String, JSValue?, JSValue?) -> JSValue = { method, path, body, headers in
            let promise = JSValue(newPromiseIn: JSContext.current()) { resolve, _ in
                let bodyStr = (body?.isString == true) ? body?.toString() : nil
                let hdr = (headers?.isObject == true ? headers?.toDictionary() as? [String: Any] : nil) ?? [:]
                Task { @MainActor in
                    let reply = Args(value: await DYNativeJS.perform(method: method, path: path, body: bodyStr, headers: hdr))
                    queue.async {
                        var r = reply.value
                        if let raw = r["t"] as? Data { r["t"] = String(decoding: raw, as: UTF8.self) }
                        resolve?.call(withArguments: [r])
                    }
                }
            }
            return promise!
        }
        ctx.setObject(req, forKeyedSubscript: "__ddNativeReq" as NSString)
        // setTimeout：脚本里只用来做超时兜底，用 GCD 实现
        let setTimeout: @convention(block) (JSValue, Double) -> Void = { fn, ms in
            queue.async(after: max(0, ms) / 1000) { fn.call(withArguments: []) }
        }
        ctx.setObject(setTimeout, forKeyedSubscript: "setTimeout" as NSString)
        ctx.evaluateScript("var clearTimeout = function(){}; var console = { log: function(){}, warn: function(){}, error: function(){} };")
        ctx.evaluateScript(Self.urlSearchParamsPolyfill)
        // 脚本最后都是 return JSON.stringify({status, items, …})：拼字符串时顺手记下状态和条数，不用为了看这两个值再把整份解一遍
        ctx.evaluateScript(Self.noteReplyJS)

        // 现有 prelude 里的 req 是 XHR 版；用原生版覆盖它（同名 const 不能重声明，所以把 prelude 里的 req 改名）
        let patched = prelude.replacingOccurrences(of: "const req = (method, path, body, headers = {}) => new Promise(",
                                                   with: "const __ddWebReq = (method, path, body, headers = {}) => new Promise(")
        guard patched != prelude else {
            DYLiveModel.log("DDNATIVEJS \(name) prelude-mismatch")
            return finish(Outcome())
        }
        let argNames = args.keys.sorted()
        // 原生引擎里没有安全 SDK：写接口签名由 Swift 补，脚本里的 sdkReady() 直接视为就绪
        let nativePrelude = patched.replacingOccurrences(of: "const sdkReady = async (ms) => {",
                                                         with: "const sdkReady = async () => true; const __ddWebSdkReady = async (ms) => {")
        let fn = "(async function(\(argNames.joined(separator: ","))) {\nconst req = (m, p, b, h) => __ddNativeReq(m, p, b === undefined ? null : b, h || {});\n\(nativePrelude)\n\(body)\n})"
        guard let f = ctx.evaluateScript(fn), !f.isUndefined, jsError == nil else {
            DYLiveModel.log("DDNATIVEJS \(name) compile-error \(String((jsError ?? "?").prefix(120)))")
            return finish(Outcome())
        }
        let argv: [Any] = argNames.map { args[$0] ?? NSNull() }
        guard let p = f.call(withArguments: argv), jsError == nil else {
            DYLiveModel.log("DDNATIVEJS \(name) call-error \(String((jsError ?? "?").prefix(120)))")
            return finish(Outcome())
        }
        let t0 = Date()
        var done = false
        func end(_ out: Outcome) {
            guard !done else { return }; done = true
            DYLiveModel.log("DDNATIVEJS \(name) \(out.text != nil ? "ok" : "fail \(String((jsError ?? "nil").prefix(100)))") ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            finish(out)
        }
        let ok: @convention(block) (JSValue) -> Void = { v in
            guard v.isString, let text = v.toString() else { return end(Outcome()) }
            var out = Outcome(text: text)
            // 记下的那份就是返回的这份才算数
            if let note = v.context.objectForKeyedSubscript("__ddReply"), note.objectForKeyedSubscript("text")?.isEqual(to: v) == true {
                if let s = note.objectForKeyedSubscript("status"), s.isNumber { out.status = Int(s.toInt32()) }
                out.noItems = note.objectForKeyedSubscript("items")?.toInt32() == 0
            }
            end(out)
        }
        let fail: @convention(block) (JSValue) -> Void = { e in
            if !done { jsError = e.toString() }
            end(Outcome())
        }
        p.invokeMethod("then", withArguments: [unsafeBitCast(ok, to: AnyObject.self), unsafeBitCast(fail, to: AnyObject.self)])
        queue.async(after: 20) {
            if !done { jsError = "timeout" }
            end(Outcome())
        }
    }

    /// items 不是数组时记 -1
    nonisolated static let noteReplyJS = #"""
    (function(g){
      const raw = JSON.stringify;
      JSON.stringify = function (v) {
        const text = raw.apply(JSON, arguments);
        if (v && typeof v === 'object' && !Array.isArray(v)) g.__ddReply = { text: text, status: v.status, items: Array.isArray(v.items) ? v.items.length : -1 };
        return text;
      };
    })(this);
    """#

    /// 真正发请求：GET 签 a_bogus；POST 不允许（只读引擎）
    /// 脚本里的公共参数写死的是 Mac Safari。原生扫码登录的会话要换成登录时的 Windows Chrome 环境，
    /// 否则同一个登录在抖音眼里一会儿是 Chrome 一会儿是 Safari，几条写请求后就要求身份验证、再作废登录。
    static func alignEnvironment(_ qs: String) -> String {
        DYNative.applyClientParams(alignBrowser(qs))
    }

    private static func alignBrowser(_ qs: String) -> String {
        guard DYNativeTicket.hasTicket, !qs.isEmpty else { return qs }
        let env = Dictionary(DYNative.chromeParams, uniquingKeysWith: { a, _ in a })
        let drop: Set<String> = ["pc_libra_divert", "update_version_code"]
        var parts: [String] = []
        for item in qs.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let k = String(kv[0])
            if drop.contains(k) { continue }
            if let v = env[k] { parts.append("\(k)=\(DYNative.enc(v))") } else { parts.append(String(item)) }
        }
        return parts.joined(separator: "&")
    }

    static func perform(method: String, path: String, body: String?, headers: [String: Any]) async -> [String: Any] {
        let isPost = method.uppercased() == "POST"
        guard isPost || method.uppercased() == "GET" else { return ["s": -9, "t": ""] }
        let ck = await DYNativeCookies.load()
        let full = path.hasPrefix("http") ? path : DYNative.host + path
        guard var comps = URLComponents(string: full), let host = comps.host,
              host == "www.douyin.com" || host == "live.douyin.com" || host.hasSuffix(".douyin.com") else {
            return ["s": -8, "t": ""]
        }
        // 网页里 SDK 会自动补的身份参数：msToken / verifyFp / fp / uifid / webid
        var qs = Self.alignEnvironment(comps.percentEncodedQuery ?? "")
        func add(_ k: String, _ v: String?) {
            guard let v, !v.isEmpty, !qs.contains("\(k)=") else { return }
            qs += (qs.isEmpty ? "" : "&") + "\(k)=\(DYNative.enc(v))"
        }
        add("msToken", ck.map["msToken"])
        add("verifyFp", ck.map["s_v_web_id"])
        add("fp", ck.map["s_v_web_id"])
        add("uifid", ck.map["UIFID"] ?? ck.map["UIFID_TEMP"])
        add("webid", ck.map["webid"])
        comps.percentEncodedQuery = qs + "&a_bogus=" + DYNative.enc(DYABogus.sign(query: qs, form: isPost ? (body ?? "") : "", userAgent: userAgent))
        guard let url = comps.url else { return ["s": -7, "t": ""] }
        var r = URLRequest(url: url)
        if isPost {
            // 写接口：必须带登录票据签名；读不到票据就不发（缺票据会被服务端当异常设备、作废登录）
            guard let tg = await DYSigning.headers(path: comps.path, web: DouyinBridge.primary?.web) else {
                DYLiveModel.log("DDNATIVEJS post-blocked no-ticket path=\(comps.path)")
                return ["s": -10, "t": ""]
            }
            for (k, v) in tg { r.setValue(v, forHTTPHeaderField: k) }
            r.httpMethod = "POST"
            r.httpBody = Data((body ?? "").utf8)
            r.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            r.setValue("DOWNGRADE", forHTTPHeaderField: "x-secsdk-csrf-token")
        }
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        r.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
        r.setValue("https://\(host)", forHTTPHeaderField: "Origin")
        if let u = ck.map["UIFID"] ?? ck.map["UIFID_TEMP"], !u.isEmpty { r.setValue(u, forHTTPHeaderField: "uifid") }
        // 网页安全 SDK 接管后每个请求都会带这两个头；作品列表/详情等受保护接口缺了会 403（Signature Not Found）
        r.setValue("1", forHTTPHeaderField: "x-tt-argus")
        let dt = DYDtrait.session
        if !dt.isEmpty { r.setValue(dt, forHTTPHeaderField: "x-tt-session-dtrait") }
        for (k, v) in headers where k.lowercased() != "cookie" { r.setValue(String(describing: v), forHTTPHeaderField: k) }
        if !ck.header.isEmpty { r.setValue(ck.header, forHTTPHeaderField: "Cookie") }
        do {
            let (d, resp) = try await DYNative.session.data(for: r)
            let h = resp as? HTTPURLResponse
            let hs = (h?.allHeaderFields ?? [:]).map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
            if isPost {
                let why = String(String(decoding: d.prefix(60), as: UTF8.self).filter { $0.isASCII && !$0.isNewline })
                DYLiveModel.log("DDNATIVEJS post path=\(comps.path) http=\(h?.statusCode ?? -1) bytes=\(d.count) tg=\(h?.value(forHTTPHeaderField: "Bd-Ticket-Guard-Result") ?? "-") bdt=\(h?.value(forHTTPHeaderField: "X-Vc-Bdturing-Parameters") != nil ? 1 : 0) head=\(why)")
            }
            #if DEBUG
            // 空结果诊断：只记长度、顶层键和业务码，不记内容
            if !isPost, d.count < 40 {
                let hk = (h?.allHeaderFields.keys.map { "\($0)".lowercased() } ?? []).filter { $0.hasPrefix("x-") || $0.contains("verify") || $0.contains("bdturing") }.sorted().prefix(12).joined(separator: ",")
                DYLiveModel.log("DDNATIVEJS tiny path=\(comps.path) http=\(h?.statusCode ?? -1) bytes=\(d.count) hk=\(hk)")
            }
            if !isPost, d.count < 4000, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                let keys = o.keys.sorted().prefix(14).joined(separator: ",")
                let code = o["status_code"].map { "\($0)" } ?? "-"
                let nil_ = (o["search_nil_info"] as? [String: Any]).map { "\($0["search_nil_type"] ?? "")/\($0["search_nil_item"] ?? "")" } ?? "-"
                DYLiveModel.log("DDNATIVEJS small path=\(comps.path) bytes=\(d.count) code=\(code) nil=\(nil_) keys=\(keys)")
            }
            #endif
            if !isPost, d.isEmpty, h?.value(forHTTPHeaderField: "X-Vc-Bdturing-Parameters") != nil {
                DYNative.lastReadCaptcha = (comps.path, Date())
                DYLiveModel.log("DDNATIVEJS captcha path=\(comps.path) kind=bdturing")
            } else if !isPost, d.isEmpty, h?.statusCode == 200 {
                DYNative.lastReadCaptcha = (comps.path, Date())
                DYLiveModel.log("DDNATIVEJS captcha path=\(comps.path) kind=empty")
            }
            // 搜索的另一种拦法：200 正常包，但 search_nil_info.search_nil_type = verify_check（要求先做安全验证）
            if !isPost, comps.path.contains("/search/"), d.count < 20000,
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let nilInfo = o["search_nil_info"] as? [String: Any],
               "\(nilInfo["search_nil_type"] ?? "")" == "verify_check" {
                DYNative.lastReadCaptcha = (comps.path, Date())
                DYLiveModel.log("DDNATIVEJS captcha path=\(comps.path) kind=verify_check")
            }
            if let code = h?.statusCode, code != 200 {
                let why = String(String(decoding: d.prefix(80), as: UTF8.self).filter { $0.isASCII && !$0.isNewline })
                DYLiveModel.log("DDNATIVEJS http=\(code) path=\(comps.path) why=\(why)")
            }
            return ["s": h?.statusCode ?? -1, "t": d, "u": url.absoluteString, "h": "\n" + hs]
        } catch {
            return ["s": (error as? URLError)?.code == .timedOut ? -2 : -1, "t": ""]
        }
    }

    /// JavaScriptCore 没有 URLSearchParams，脚本里大量用它拼参数
    nonisolated static let urlSearchParamsPolyfill = #"""
    (function(g){
      if (g.URLSearchParams) return;
      function enc(s){ return encodeURIComponent(s).replace(/[!'()~]/g, function(c){ return '%' + c.charCodeAt(0).toString(16).toUpperCase(); }).replace(/%20/g, '+'); }
      function dec(s){ return decodeURIComponent(String(s).replace(/\+/g, ' ')); }
      function P(init){
        this._l = [];
        if (init == null) return;
        if (typeof init === 'string') {
          init.replace(/^\?/, '').split('&').forEach(function(kv){ if (!kv) return; var i = kv.indexOf('='); this._l.push(i < 0 ? [dec(kv), ''] : [dec(kv.slice(0, i)), dec(kv.slice(i + 1))]); }, this);
        } else if (Array.isArray(init)) { init.forEach(function(p){ this._l.push([String(p[0]), String(p[1])]); }, this); }
        else { Object.keys(init).forEach(function(k){ var v = init[k]; if (v !== undefined) this._l.push([k, String(v)]); }, this); }
      }
      P.prototype.append = function(k, v){ this._l.push([String(k), String(v)]); };
      P.prototype.set = function(k, v){ k = String(k); var f = false; this._l = this._l.filter(function(p){ if (p[0] !== k) return true; if (f) return false; f = true; p[1] = String(v); return true; }); if (!f) this._l.push([k, String(v)]); };
      P.prototype.get = function(k){ for (var i = 0; i < this._l.length; i++) if (this._l[i][0] === k) return this._l[i][1]; return null; };
      P.prototype.getAll = function(k){ return this._l.filter(function(p){ return p[0] === k; }).map(function(p){ return p[1]; }); };
      P.prototype.has = function(k){ return this._l.some(function(p){ return p[0] === k; }); };
      P.prototype['delete'] = function(k){ this._l = this._l.filter(function(p){ return p[0] !== k; }); };
      P.prototype.forEach = function(cb, t){ this._l.forEach(function(p){ cb.call(t, p[1], p[0], this); }, this); };
      P.prototype.keys = function(){ return this._l.map(function(p){ return p[0]; })[Symbol.iterator](); };
      P.prototype.entries = function(){ return this._l.map(function(p){ return [p[0], p[1]]; })[Symbol.iterator](); };
      P.prototype[Symbol.iterator] = P.prototype.entries;
      P.prototype.toString = function(){ return this._l.map(function(p){ return enc(p[0]) + '=' + enc(p[1]); }).join('&'); };
      g.URLSearchParams = P;
    })(this);
    """#
}
