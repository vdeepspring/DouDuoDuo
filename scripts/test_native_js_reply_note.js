// 原生脚本引擎：拼返回内容时顺手记下的状态和条数，要跟把整份解一遍得到的一样；签名和发请求不能跟着挪走。
const fs = require('fs'), path = require('path'), vm = require('vm'), assert = require('assert');
const src = fs.readFileSync(path.join(__dirname, '../DouDuo/DYNativeJS.swift'), 'utf8');
const note = src.match(/noteReplyJS = #"""\n([\s\S]*?)\n    """#/)[1];

function run(body) {
  const ctx = vm.createContext({});
  vm.runInContext(note, ctx);
  const text = vm.runInContext('(function(){' + body + '})()', ctx);
  const n = ctx.__ddReply;
  const same = n && n.text === text;
  return { text, status: same && typeof n.status === 'number' ? n.status : null, noItems: !!same && n.items === 0 };
}
function parsed(text) {
  let o; try { o = JSON.parse(text); } catch (e) { return { status: null, noItems: false }; }
  if (!o || typeof o !== 'object' || Array.isArray(o)) return { status: null, noItems: false };
  return { status: typeof o.status === 'number' ? o.status : null, noItems: Array.isArray(o.items) && o.items.length === 0 };
}
const cases = {
  '正常': "return JSON.stringify({ status: 200, items: [{ id: 'a' }], hasMore: true });",
  '空列表': "return JSON.stringify({ status: 200, items: [] });",
  '被拦': "return JSON.stringify({ status: 403, items: [] });",
  '没有 items': "return JSON.stringify({ status: 200, user: null });",
  '中途先拼过样本': "const mix = JSON.stringify({ status: 500, items: [] }).slice(0, 5); return JSON.stringify({ status: 200, items: [1], mix });",
  '拼完样本返回别的': "JSON.stringify({ status: 500, items: [] }); return 'plain';",
  '返回数组': "return JSON.stringify([1, 2]);",
  '带缩进参数': "return JSON.stringify({ status: 200, items: [] }, null, 2);",
};
for (const [name, body] of Object.entries(cases)) {
  const got = run(body), want = parsed(got.text);
  assert.deepStrictEqual({ status: got.status, noItems: got.noItems }, want, name);
  assert.strictEqual(got.text, vm.runInNewContext('(function(){' + body + '})()'), name + '：文本不能变');
  console.log('PASS ' + name);
}
const exec = src.slice(src.indexOf('private static func execute('), src.indexOf('nonisolated static let noteReplyJS'));
assert(!/DispatchQueue\.main/.test(exec), '脚本不能再回主线程跑');
assert(/private static let queue = ScriptThread\(\)/.test(src), '脚本要固定在一条线程上：换成 DispatchQueue 进直播会崩');
assert(!/sign\(|Cookie|URLRequest/.test(exec), '签名和发请求不在后台队列里');
assert(/Task \{ @MainActor in\s+let reply = Args\(value: await DYNativeJS\.perform\(/.test(exec), '请求仍由主线程的 perform 发');
console.log('PASS 边界');
