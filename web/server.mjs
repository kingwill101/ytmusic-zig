// Static server for the web demo (no dependencies).
// Serves this directory; .wasm gets application/wasm. Also provides
// a built-in CORS proxy at /proxy/?u=<absolute-url>: Google's
// endpoints send no Access-Control-Allow-Origin, so browser requests
// to them are always blocked; the page routes through this proxy by
// default (override with ?proxy=<prefix>).
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { extname, join, normalize } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('.', import.meta.url));
const port = Number(process.env.PORT || 8080);

const types = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.wasm': 'application/wasm',
  '.json': 'application/json',
};

async function handleProxy(req, res) {
  res.setHeader('access-control-allow-origin', '*');
  if (req.method === 'OPTIONS') {
    res.setHeader('access-control-allow-methods', '*');
    res.setHeader('access-control-allow-headers', '*');
    res.setHeader('access-control-max-age', '86400');
    res.writeHead(204).end();
    return;
  }
  const q = req.url.indexOf('?u=');
  if (q < 0) {
    res.writeHead(400).end('missing ?u=<absolute-url>');
    return;
  }
  const target = decodeURIComponent(req.url.slice(q + 3));
  const chunks = [];
  for await (const c of req) chunks.push(c);
  const body = Buffer.concat(chunks);
  const headers = {};
  for (const [k, v] of Object.entries(req.headers)) {
    if (['host', 'origin', 'referer', 'content-length'].includes(k)) continue;
    headers[k] = v;
  }
  try {
    const upstream = await fetch(target, {
      method: req.method,
      headers,
      body: body.length ? body : undefined,
      redirect: 'follow',
    });
    const respHeaders = {};
    for (const [k, v] of upstream.headers) {
      if (['content-encoding', 'content-length', 'transfer-encoding'].includes(k)) continue;
      respHeaders[k] = v;
    }
    respHeaders['access-control-allow-origin'] = '*';
    res.writeHead(upstream.status, respHeaders);
    res.end(Buffer.from(await upstream.arrayBuffer()));
  } catch (e) {
    res.writeHead(502).end(String(e));
  }
}

const server = createServer(async (req, res) => {
  try {
    if (req.url.startsWith('/proxy/')) {
      await handleProxy(req, res);
      return;
    }
    const url = new URL(req.url, 'http://127.0.0.1');
    let path = decodeURIComponent(url.pathname);
    if (path === '/') path = '/index.html';
    const filePath = normalize(join(root, path));
    if (!filePath.startsWith(root)) {
      res.writeHead(403).end('forbidden');
      return;
    }
    const data = await readFile(filePath);
    res.writeHead(200, { 'content-type': types[extname(filePath)] || 'application/octet-stream' });
    res.end(data);
  } catch {
    res.writeHead(404, { 'content-type': 'text/plain' }).end('not found');
  }
});

server.listen(port, '127.0.0.1', () => {
  console.log(`ytmusic-web serving on http://127.0.0.1:${port}/`);
});
