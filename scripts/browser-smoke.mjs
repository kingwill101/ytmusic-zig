// Headless-Chrome smoke for web/ via CDP: loads the page, waits for
// wasm init, submits a real search, and reports status + results.
//
// Usage: node scripts/browser-smoke.mjs [port] [query]
// (expects chromium already running with --remote-debugging-port)
const port = process.argv[2] || '9222';
const query = process.argv[3] || 'daft punk';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
const page = list.find((t) => t.type === 'page') || list[0];
if (!page) {
  console.error('FAIL: no page target');
  process.exit(1);
}
const ws = new WebSocket(page.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener('open', r, { once: true }));

let seq = 0;
const pending = new Map();
ws.addEventListener('message', (ev) => {
  const m = JSON.parse(ev.data);
  if (m.id && pending.has(m.id)) {
    pending.get(m.id)(m.result);
    pending.delete(m.id);
  }
});
function send(method, params = {}) {
  const id = ++seq;
  return new Promise((res) => {
    pending.set(id, res);
    ws.send(JSON.stringify({ id, method, params }));
  });
}
async function evalJs(expr) {
  const r = await send('Runtime.evaluate', { expression: expr, returnByValue: true });
  if (r.exceptionDetails) {
    throw new Error(`eval failed: ${JSON.stringify(r.exceptionDetails).slice(0, 400)}`);
  }
  return r.result.value;
}

await send('Page.enable');
await send('Runtime.enable');
ws.addEventListener('message', (ev) => {
  const m = JSON.parse(ev.data);
  if (m.method === 'Runtime.consoleAPICalled') {
    const args = (m.params.args || []).map((a) => a.value ?? a.description ?? '').join(' ');
    console.log('[page console]', m.params.type, args.slice(0, 300));
  }
  if (m.method === 'Runtime.exceptionThrown') {
    console.log('[page exception]', JSON.stringify(m.params.exceptionDetails).slice(0, 300));
  }
});
await send('Page.navigate', { url: `http://127.0.0.1:8080/${process.argv[4] || ''}` });

let ready = false;
for (let i = 0; i < 60; i++) {
  await sleep(500);
  const s = await evalJs(`document.getElementById('status')?.textContent ?? ''`);
  if (s && s.startsWith('Ready')) { ready = true; break; }
  if (s && s.startsWith('Failed')) break;
}
console.log('after load:', await evalJs(
  `document.getElementById('status').textContent + ' | version: ' + document.getElementById('version').textContent`,
));
if (!ready) {
  console.error('FAIL: page never became Ready');
  process.exit(1);
}

await evalJs(`{ const q = document.getElementById('query'); q.value = ${JSON.stringify(query)}; document.getElementById('search-form').requestSubmit(); }`);

let status = '';
let count = 0;
for (let i = 0; i < 120; i++) {
  await sleep(500);
  status = await evalJs(`document.getElementById('status').textContent`);
  count = await evalJs(`document.querySelectorAll('#results li').length`);
  if (count > 0 || /failed/i.test(status)) break;
}
console.log('final status:', status);
console.log('results:', count);
console.log('first:', await evalJs(`document.querySelector('#results li')?.textContent || ''`));
process.exit(count > 0 ? 0 : 1);
