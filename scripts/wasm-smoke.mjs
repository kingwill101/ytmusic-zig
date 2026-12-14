// Node smoke harness for web/ytmusic.wasm: instantiates the module
// with the browser's wasi shim plus a curl-backed ytm.fetch stub,
// then runs a real search end to end (wasm -> host fetch -> Google).
//
// Usage: node scripts/wasm-smoke.mjs [query]
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { createWasiShim } from '../web/wasi-shim.js';

const query = process.argv[2] || 'daft punk';
let wasm;

function readText(ptr, len) {
  return new TextDecoder().decode(new Uint8Array(wasm.exports.memory.buffer, ptr, len));
}

function splitCurlOutput(out) {
  let blockStart = 0;
  let bodyStart = -1;
  let from = 0;
  for (;;) {
    const idx = out.indexOf('\r\n\r\n', from);
    if (idx < 0) break;
    if (out.startsWith('HTTP/', from)) {
      blockStart = from;
      bodyStart = idx + 4;
    }
    from = idx + 4;
  }
  if (bodyStart < 0) return null;
  const headBlock = out.slice(blockStart, bodyStart - 4);
  const lines = headBlock.split('\r\n');
  const status = Number.parseInt(lines[0].split(' ')[1], 10);
  return { status, headers: lines.slice(1).join('\n'), body: out.slice(bodyStart) };
}

function ytmFetch(methodPtr, methodLen, urlPtr, urlLen, headersPtr, headersLen, bodyPtr, bodyLen) {
  try {
    const method = readText(methodPtr, methodLen);
    const url = readText(urlPtr, urlLen);
    const headersText = readText(headersPtr, headersLen);
    const body = bodyLen > 0 ? readText(bodyPtr, bodyLen) : '';
    const args = ['-sS', '-L', '-i', '-X', method, url];
    for (const line of headersText.split('\n')) {
      if (line.trim()) args.push('-H', line.trim());
    }
    if (body) args.push('--data-binary', '@-');
    const out = execFileSync('curl', args, {
      input: body,
      encoding: 'utf8',
      maxBuffer: 64 * 1024 * 1024,
    });
    const parsed = splitCurlOutput(out);
    if (!parsed || !parsed.status) return 0;
    const enc = new TextEncoder();
    const bodyBytes = enc.encode(parsed.body);
    const headBytes = enc.encode(parsed.headers);
    const bodyOut = wasm.exports.ytm_alloc(Math.max(1, bodyBytes.length));
    new Uint8Array(wasm.exports.memory.buffer, bodyOut, bodyBytes.length).set(bodyBytes);
    const headOut = wasm.exports.ytm_alloc(Math.max(1, headBytes.length));
    new Uint8Array(wasm.exports.memory.buffer, headOut, headBytes.length).set(headBytes);
    wasm.exports.ytm_setResponse(parsed.status, bodyOut, bodyBytes.length, headOut, headBytes.length);
    return 1;
  } catch (err) {
    console.error('smoke fetch failed:', err.message);
    return 0;
  }
}

const bytes = readFileSync(new URL('../web/ytmusic.wasm', import.meta.url));
const shim = createWasiShim(() => wasm.exports);
const { instance } = await WebAssembly.instantiate(bytes, {
  wasi_snapshot_preview1: shim,
  env: { ytm_fetch: ytmFetch }, // Zig extern fns import from "env"
});
wasm = instance;
try {
  wasm.exports._start();
} catch (err) {
  if (err && typeof err.wasiExit === 'number' && err.wasiExit !== 0) throw err;
}

function readCString(ptr) {
  const arr = new Uint8Array(wasm.exports.memory.buffer);
  let end = ptr;
  while (arr[end] !== 0) end++;
  return new TextDecoder().decode(arr.subarray(ptr, end));
}

console.log('version:', readCString(wasm.exports.ytm_version()));

const qBytes = new TextEncoder().encode(query);
const qPtr = wasm.exports.ytm_alloc(Math.max(1, qBytes.length));
new Uint8Array(wasm.exports.memory.buffer, qPtr, qBytes.length).set(qBytes);
const resultPtr = wasm.exports.ytm_search(qPtr, qBytes.length);
wasm.exports.ytm_free(qPtr);
if (!resultPtr) {
  console.error('FAIL: ytm_search returned null');
  process.exit(1);
}
const len = wasm.exports.ytm_result_len();
const json = readText(resultPtr, len);
wasm.exports.ytm_free(resultPtr);
const tracks = JSON.parse(json);
if (!Array.isArray(tracks) || tracks.length === 0 || !tracks[0].title) {
  console.error('FAIL: expected non-empty track array, got:', json.slice(0, 200));
  process.exit(1);
}
console.log(`PASS: ${tracks.length} track(s) for "${query}"; first: ${tracks[0].title}`);
