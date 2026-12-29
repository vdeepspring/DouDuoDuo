import Foundation

/// 直播 FLV 由系统网络取，再一段段喂给 VLC。
/// VLC 自己连网只认系统的默认线路：Wi-Fi 信号差、系统已经把别的 App 换到蜂窝时，它还卡在 Wi-Fi 上，一直转圈。
/// 走 URLSession 就跟短视频一样，由系统挑能用的那条。
/// ⚠️ VLC 的线程会在 read 里等数据：停播、换台之前必须先 cancel，不然停播要等到下一段数据来才走得完
final class DYLiveInput: InputStream, @unchecked Sendable {
    /// 攒到这么多先别收，VLC 消化一半再接着收：暂停着的直播不能把内存吃满
    private static let high = 6 << 20, low = 3 << 20
    /// 一直等不到数据就当断了，交给外面换线路
    private static let patience: TimeInterval = 15

    private let url: URL
    private let headers: [String: String]
    private let lock = NSCondition()
    private var chunks: [Data] = []
    private var head = 0          // 第一块已经读走多少
    private var pending = 0
    private var total: Int64 = 0
    private var ended = false
    private var failed = false
    private var held = false
    private var status = Stream.Status.notOpen
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var startedAt: TimeInterval = 0
    private weak var eventDelegate: StreamDelegate?

    /// 不是 FLV 直播返回 nil，照旧让 VLC 自己连
    static func make(_ url: URL, headers: [String: String]) -> DYLiveInput? {
        guard url.scheme == "http" || url.scheme == "https", url.path.lowercased().hasSuffix(".flv") else { return nil }
        return DYLiveInput(url, headers)
    }

    private init(_ url: URL, _ headers: [String: String]) {
        self.url = url
        self.headers = headers
        super.init(data: Data())
    }

    /// 一共收到多少字节
    var received: Int64 { lock.withLock { total } }

    func cancel() {
        lock.lock()
        let running = session
        session = nil; task = nil
        ended = true
        chunks = []; head = 0; pending = 0
        lock.broadcast()
        lock.unlock()
        running?.invalidateAndCancel()
    }

    // MARK: VLC 在它自己的线程上调这些

    override func open() {
        lock.lock(); defer { lock.unlock() }
        guard status == .notOpen, !ended else { return }
        status = .open
        startedAt = ProcessInfo.processInfo.systemUptime
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = Self.patience
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        let s = URLSession(configuration: c, delegate: Receiver(self), delegateQueue: nil)
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let t = s.dataTask(with: req)
        session = s; task = t
        t.resume()
    }

    override func close() {
        cancel()
        lock.withLock { status = .closed }
    }

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(Self.patience)
        while pending == 0, !ended {
            if !lock.wait(until: deadline) { ended = true; failed = true }
        }
        guard pending > 0, len > 0 else { return failed ? -1 : 0 }
        var copied = 0
        while copied < len, let first = chunks.first {
            let n = min(len - copied, first.count - head)
            first.copyBytes(to: buffer + copied, from: first.startIndex + head ..< first.startIndex + head + n)
            copied += n; head += n
            if head == first.count { chunks.removeFirst(); head = 0 }
        }
        pending -= copied
        if held, pending < Self.low { held = false; task?.resume() }
        return copied
    }

    override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, length len: UnsafeMutablePointer<Int>) -> Bool { false }
    override var hasBytesAvailable: Bool { lock.withLock { pending > 0 || !ended } }
    override var streamStatus: Stream.Status { lock.withLock { status } }
    override var streamError: Error? { nil }
    override var delegate: StreamDelegate? { get { eventDelegate } set { eventDelegate = newValue } }
    override func schedule(in aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    override func remove(from aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    override func property(forKey key: Stream.PropertyKey) -> Any? { nil }
    override func setProperty(_ property: Any?, forKey key: Stream.PropertyKey) -> Bool { false }   // 直播不能跳

    // MARK: 收数据

    private func take(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard !ended, !data.isEmpty else { return }
        if total == 0 {
            DYLiveModel.log("DDLIVENET first bytes=\(data.count) ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)) host=\(url.host ?? "-")")
        }
        chunks.append(data)
        pending += data.count
        total += Int64(data.count)
        if !held, pending > Self.high { held = true; task?.suspend() }
        lock.signal()
    }

    private func finish(_ error: Error?, code: Int) {
        lock.lock()
        let bytes = total, stopped = ended
        ended = true
        // 自己停的，系统随后还会报一次「已取消」，不能算出错
        if !stopped { failed = error != nil || !(200..<300).contains(code) }
        lock.broadcast()
        lock.unlock()
        guard !stopped else { return }   // 自己停的不用记
        DYLiveModel.log("DDLIVENET end http=\(code) err=\((error as NSError?)?.code ?? 0) bytes=\(bytes / 1024)KB after=\(Int(ProcessInfo.processInfo.systemUptime - startedAt))s host=\(url.host ?? "-")")
    }

    /// URLSession 会一直抓着它的代理，单独拆一个弱引用的，VLC 放手后这条连接才会断
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        weak var input: DYLiveInput?
        init(_ input: DYLiveInput) { self.input = input }

        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler done: @escaping (URLSession.ResponseDisposition) -> Void) {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            done(input != nil && (200..<300).contains(code) ? .allow : .cancel)
        }
        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let input else { s.invalidateAndCancel(); return }
            input.take(data)
        }
        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            input?.finish(error, code: (task.response as? HTTPURLResponse)?.statusCode ?? 0)
            s.finishTasksAndInvalidate()
        }
        /// 走的是 Wi-Fi 还是蜂窝，下次再有人说直播转圈，一眼就能看出来
        func urlSession(_ s: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let m = metrics.transactionMetrics.last else { return }
            DYLiveModel.log("DDLIVENET path cellular=\(m.isCellular) expensive=\(m.isExpensive) proto=\(m.networkProtocolName ?? "-")")
        }
    }
}
