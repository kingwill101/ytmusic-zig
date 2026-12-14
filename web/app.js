// Page driver: instantiates web/ytmusic.wasm (wasi + the ytm.fetch
// host import) and renders search results from ytm_search.
//
// ytm.fetch is implemented with a synchronous XMLHttpRequest because
// the wasm side is single-threaded and blocks on the reply. Sync XHR
// is deprecated but still functional on the main thread in current
// browsers; the alternative (asyncify/JSPI) is future work.
//
// Requests go direct by default. If the YouTube Music endpoints
// reject the browser's origin (CORS), pass ?proxy=<prefix> to prepend
// a CORS proxy, e.g. ?proxy=https://your-proxy.example/?u=
import { createWasiShim } from './wasi-shim.js';

const statusEl = document.getElementById('status');
const resultsEl = document.getElementById('results');
const formEl = document.getElementById('search-form');
const queryEl = document.getElementById('query');
const versionEl = document.getElementById('version');
// Default: the dev server's built-in CORS proxy (Google sends no
// Access-Control-Allow-Origin, so direct browser requests fail).
// Override with ?proxy=<prefix> when serving the page elsewhere.
const proxyPrefix = new URLSearchParams(location.search).get('proxy') ?? '/proxy/?u=';

let wasm = null;

function setStatus(text) {
  statusEl.textContent = text;
}

function readText(ptr, len) {
  return new TextDecoder().decode(new Uint8Array(wasm.exports.memory.buffer, ptr, len));
}

function readCString(ptr) {
  const bytes = new Uint8Array(wasm.exports.memory.buffer);
  let end = ptr;
  while (bytes[end] !== 0) end++;
  return new TextDecoder().decode(bytes.subarray(ptr, end));
}

// ytm.fetch import: (method, url, headers, body) -> 1 ok / 0 failed.
// Response comes back through ytm_alloc + ytm_setResponse exports.
function ytmFetch(methodPtr, methodLen, urlPtr, urlLen, headersPtr, headersLen, bodyPtr, bodyLen) {
  try {
    const method = readText(methodPtr, methodLen);
    const url = proxyPrefix + readText(urlPtr, urlLen);
    const headersText = readText(headersPtr, headersLen);
    const body = bodyLen > 0 ? readText(bodyPtr, bodyLen) : null;
    const xhr = new XMLHttpRequest();
    xhr.open(method, url, false);
    for (const line of headersText.split('\n')) {
      const i = line.indexOf(':');
      if (i <= 0) continue;
      const name = line.slice(0, i).trim();
      // Forbidden headers are silently dropped (with a console
      // warning) by XHR; skip them so the console stays clean.
      if (['origin', 'host', 'cookie', 'content-length'].includes(name.toLowerCase())) continue;
      xhr.setRequestHeader(name, line.slice(i + 1).trim());
    }
    xhr.send(body);
    if (xhr.status === 0) return 0; // transport failure (DNS/offline/CORS)
    const enc = new TextEncoder();
    const bodyBytes = enc.encode(xhr.responseText || '');
    const headBytes = enc.encode(xhr.getAllResponseHeaders() || '');
    const bodyOut = wasm.exports.ytm_alloc(Math.max(1, bodyBytes.length));
    new Uint8Array(wasm.exports.memory.buffer, bodyOut, bodyBytes.length).set(bodyBytes);
    const headOut = wasm.exports.ytm_alloc(Math.max(1, headBytes.length));
    new Uint8Array(wasm.exports.memory.buffer, headOut, headBytes.length).set(headBytes);
    wasm.exports.ytm_setResponse(xhr.status, bodyOut, bodyBytes.length, headOut, headBytes.length);
    return 1;
  } catch (err) {
    console.error('ytm.fetch failed:', err);
    return 0;
  }
}

function fmtDuration(ms) {
  if (ms == null) return '';
  const s = Math.round(ms / 1000);
  const m = Math.floor(s / 60);
  const r = s % 60;
  return `${m}:${String(r).padStart(2, '0')}`;
}

function renderTracks(tracks) {
  resultsEl.textContent = '';
  for (const t of tracks) {
    const li = document.createElement('li');
    const thumb = (t.thumbnails && t.thumbnails[0] && t.thumbnails[0].url) || '';
    const artists = (t.artists || []).map((a) => a.name).filter(Boolean).join(', ');
    const album = t.album && t.album.name ? ` · ${t.album.name}` : '';
    const dur = fmtDuration(t.duration);
    li.textContent = `${t.title || '(untitled)'} — ${artists}${album}${dur ? ' · ' + dur : ''}`;
    if (thumb) li.dataset.thumb = thumb;
    li.title = t.video_id || '';
    resultsEl.appendChild(li);
  }
}

function doSearch(query) {
  setStatus(`Searching for “${query}”…`);
  // Let the status paint before the blocking sync request.
  requestAnimationFrame(() => {
    try {
      const qBytes = new TextEncoder().encode(query);
      const qPtr = wasm.exports.ytm_alloc(Math.max(1, qBytes.length));
      new Uint8Array(wasm.exports.memory.buffer, qPtr, qBytes.length).set(qBytes);
      const resultPtr = wasm.exports.ytm_search(qPtr, qBytes.length);
      wasm.exports.ytm_free(qPtr);
      if (!resultPtr) {
        setStatus('Search failed. The wasm module returned no result — check the console and that the proxy (default /proxy/) is reachable.');
        return;
      }
      const len = wasm.exports.ytm_result_len();
      const json = readText(resultPtr, len);
      wasm.exports.ytm_free(resultPtr);
      const tracks = JSON.parse(json);
      renderTracks(tracks);
      setStatus(tracks.length ? `${tracks.length} result(s) for “${query}”` : `No results for “${query}”.`);
    } catch (err) {
      console.error('search failed:', err);
      setStatus(`Search failed: ${err && err.message ? err.message : err}`);
    }
  });
}

formEl.addEventListener('submit', (ev) => {
  ev.preventDefault();
  const q = queryEl.value.trim();
  if (q) doSearch(q);
});

async function init() {
  try {
    const response = await fetch('ytmusic.wasm');
    if (!response.ok) throw new Error(`HTTP ${response.status} loading ytmusic.wasm`);
    const bytes = await response.arrayBuffer();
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
    versionEl.textContent = readCString(wasm.exports.ytm_version());
    setStatus(`Ready (requests via ${proxyPrefix}). Enter a search.`);
  } catch (err) {
    console.error('init failed:', err);
    setStatus(`Failed to start wasm module: ${err && err.message ? err.message : err}`);
  }
}

init();
