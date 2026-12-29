#!/usr/bin/env python3
"""直播 FLV 由系统网络取、喂给 VLC：内容一字节不差，停播能立刻叫醒，断流和被拒要报出来，放手后连接要断。"""
import http.server, subprocess, tempfile, threading, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
gone = threading.Event()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def do_GET(self):
        if self.path.startswith('/no'):
            self.send_response(403); self.end_headers(); self.wfile.write(b'denied'); return
        assert self.headers['Referer'] == 'https://live.douyin.com/'
        self.send_response(200); self.end_headers()
        if self.path.startswith('/short'):
            self.wfile.write(bytes(i % 251 for i in range(300_000))); return
        self.wfile.write(b'FLV' * 1000); self.wfile.flush()
        if self.path.startswith('/drip'):
            try:
                while True: self.wfile.write(b'x' * 4096); self.wfile.flush(); time.sleep(0.02)
            except OSError: gone.set()
        else: time.sleep(20)     # 给一点就不动了


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f'http://127.0.0.1:{server.server_port}'

harness = r'''
enum DYLiveModel { static func log(_ s: String) {} }
func check(_ ok: Bool, _ name: String) { if !ok { print("FAIL " + name); exit(1) }; print("PASS " + name) }
let base = CommandLine.arguments[1], h = ["Referer": "https://live.douyin.com/"]
func input(_ p: String) -> DYLiveInput { let i = DYLiveInput.make(URL(string: base + p)!, headers: h)!; i.open(); return i }
func readAll(_ i: DYLiveInput, _ limit: Int = .max) -> (Data, Int) {
    var d = Data(), buf = [UInt8](repeating: 0, count: 7000), n = 0
    repeat { n = i.read(&buf, maxLength: buf.count); if n > 0 { d.append(contentsOf: buf[0..<n]) } } while n > 0 && d.count < limit
    return (d, n)
}
@main struct Verify {
    static func main() {
        check(DYLiveInput.make(URL(string: "https://a.com/x.m3u8")!, headers: h) == nil, "HLS 仍由 VLC 自己连")
        check(DYLiveInput.make(URL(fileURLWithPath: "/a.flv"), headers: h) == nil, "本地文件不走这里")
        let (d, end) = readAll(input("/short.flv?a=1"))
        check(d == Data((0..<300_000).map { UInt8($0 % 251) }) && end == 0, "内容一字节不差，放完报结束")
        check(readAll(input("/no.flv")).1 == -1, "被拒绝要报错，外面才会换线路")
        let stuck = input("/stuck.flv")
        check(readAll(stuck, 3000).0.count == 3000, "先到的先给")
        let began = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { stuck.cancel() }
        check(readAll(stuck).1 == 0 && Date().timeIntervalSince(began) < 1, "停播时立刻从等数据里醒过来")
        check(stuck.received == 3000, "收了多少字节记得住")
        do { let live = input("/drip.flv"); _ = readAll(live, 20_000); live.close() }
        Thread.sleep(forTimeInterval: 0.6)
    }
}
'''
with tempfile.TemporaryDirectory(prefix='douduo-live-input-') as tmp:
    tmp = Path(tmp)
    (tmp / 'V.swift').write_text((ROOT / 'DouDuo/DYLiveInput.swift').read_text() + harness)
    subprocess.run(['swiftc', '-parse-as-library', '-module-cache-path', str(tmp / 'm'), str(tmp / 'V.swift'), '-o', str(tmp / 'v')], check=True)
    subprocess.run([str(tmp / 'v'), base], check=True, timeout=40)
assert gone.wait(3), '关掉后连接要断，不能在后台一直下'
print('PASS 关掉后连接断开')
bridge = (ROOT / 'DouDuo/VLCPlayerBridge.swift').read_text()
stop = bridge[bridge.index('private func beginStop()'):]
assert stop.index('liveInput = nil') < stop.index('mediaPlayer.stop()'), '先叫醒再停，不然停播卡在等数据'
print('PASS 停播先断数据')
