# ytmusic-web

Browser demo of the Zig `ytmusic` library compiled to wasm32-wasi
(`web/ytmusic.wasm`, built by `zig build web` from the repo root, or
`npm run build` here).

```sh
npm start          # builds the wasm, then serves http://127.0.0.1:8080/
```

Open the URL in a browser and search. The wasm module has no sockets:
HTTP goes through the `ytm_fetch` host import in `app.js`
(synchronous XHR — deprecated but functional; asyncify/JSPI is
future work). Google's endpoints send no CORS headers, so requests
route through the dev server's built-in proxy at `/proxy/?u=`
(default). Serving the page elsewhere without that server? Pass
your own proxy: `?proxy=https://your-proxy.example/?u=`.

Notes / limits:

- Only anonymous song search is wired up (`ytm_search` in
  `examples/web/main.zig`). Audio streaming is not (the stream layer
  still uses std.http sockets).
- `wasi-shim.js` provides stdio/clock/random only; no filesystem.
  The library's web path needs none (in-memory caches, no cookie
  file persistence).
- The wasm binary is built with a 128 MiB stack to match deobf.zig's
  raised wasm QuickJS stack cap; tune together.
