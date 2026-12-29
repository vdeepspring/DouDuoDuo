#!/usr/bin/env python3
"""聊天记录和私信图片在后台读写：刚存完马上重开要拿到新的，连存几次以最后一次为准，删账号后不能又写回来。"""
import re, subprocess, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
chat = (ROOT / 'DouDuo/DYNativeChatView.swift').read_text()
store = chat[chat.index('@MainActor\nenum DYNativeChatStore {'):]
store = store[:store.index('\n}\n') + 3]
decrypt = chat[chat.index('    static func decrypt(_ data: Data, hexKey: String)'):]
decrypt = decrypt[:decrypt.index('\n    }\n') + 7]

harness = '''import Foundation
import CryptoKit
struct DYIMMessage: Equatable {
    let serverID: UInt64; let type: Int; let sender: UInt64; let createdMS: UInt64; let content: String
    var secSender = ""; var index: UInt64 = 0; var clientID = ""
}
@MainActor final class DYMessageCache { static let shared = DYMessageCache(); var accountScope = "ddtest-" + UUID().uuidString }
enum DYMessageFixture { static let enabled = false; static func messages(_ id: String) -> [DYIMMessage] { [] } }
__STORE__
enum Crypt {
__DECRYPT__
}
func msgs(_ n: Int, _ tag: String) -> [DYIMMessage] {
    (1...n).map { DYIMMessage(serverID: UInt64($0), type: 7, sender: 1, createdMS: UInt64($0), content: tag) }
}
func check(_ ok: Bool, _ name: String) { if !ok { print("FAIL " + name); exit(1) }; print("PASS " + name) }
@main struct Verify {
    @MainActor static func main() async throws {
        let scope = DYMessageCache.shared.accountScope
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("native-chat")
        func mine() -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix(scope.replacingOccurrences(of: "-", with: "_")) }
        }
        defer { mine().forEach { try? FileManager.default.removeItem(at: $0) } }
        DYNativeChatStore.save("a", msgs(60, "old"))
        check(DYNativeChatStore.load("a") == msgs(60, "old"), "刚存完马上读，拿到的就是刚存的")
        for i in 0..<30 { DYNativeChatStore.save("a", msgs(60, "v\\(i)")) }
        check(DYNativeChatStore.load("a").first?.content == "v29", "连存多次，没写完时读到最后一次")
        DYNativeChatStore.drain()
        try await Task.sleep(for: .milliseconds(100))
        check(DYNativeChatStore.load("a") == msgs(60, "v29"), "写完后从盘上读，还是最后一次")
        check(DYNativeChatStore.load("b").isEmpty, "别的会话不串")
        DYNativeChatStore.save("a", msgs(60, "late"))
        DYNativeChatStore.drain()
        mine().forEach { try? FileManager.default.removeItem(at: $0) }
        try await Task.sleep(for: .milliseconds(200))
        check(mine().isEmpty && DYNativeChatStore.load("a").isEmpty, "等写完再删，不会又写回来")

        let key = SymmetricKey(size: .bits256)
        let hex = key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        let plain = Data((0..<5000).map { UInt8($0 % 251) })
        let sealed = try AES.GCM.seal(plain, using: key).combined!
        let out = await Task.detached { Crypt.decrypt(sealed, hexKey: hex) }.value
        check(out == plain, "图片在后台解密，内容一致")
    }
}
'''.replace('__STORE__', store).replace('__DECRYPT__', decrypt)

with tempfile.TemporaryDirectory(prefix='douduo-chat-store-') as tmp:
    tmp = Path(tmp)
    (tmp / 'Verify.swift').write_text(harness)
    subprocess.run(['swiftc', '-D', 'DEBUG', '-parse-as-library', '-module-cache-path', str(tmp / 'modules'), str(tmp / 'Verify.swift'), '-o', str(tmp / 'verify')], check=True)
    subprocess.run([str(tmp / 'verify')], check=True, timeout=30)

purge = (ROOT / 'DouDuo/DYMessageCache.swift').read_text()
purge = purge[purge.index('static func purge(scope: String)'):]
assert purge.index('DYNativeChatStore.drain()') < purge.index('removeItem'), '删之前要先等写完'
image = chat[chat.index('struct DYEncryptedImage: View'):chat.index('enum DYEncryptedImageCache')]
for step in ('DYEncryptedImageCache.disk(url)', 'DYEncryptedImageCache.open(url, data'):
    after = image[image.index(step):]
    assert re.search(r'guard !Task\.isCancelled', after[:after.index('image = ')]), step + ' 之后要先看格子还是不是这张图'
print('PASS 删账号先等写完；换了图不贴旧的')
