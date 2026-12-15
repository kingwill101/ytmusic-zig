# Porting ytmusic from Rust to Zig — mechanical, file by file

Target: Zig 0.16.0 (`zig version` = `0.16.0`). One `src/<name>.rs` becomes one
`src/<name>.zig`, in dependency order (leaves first). Each file lands with its
Rust tests mirrored in Zig `test` blocks before the next file starts.
Rust baseline: `cargo test` = 37 passed, 2 ignored (live-network tests in
`deobf`), 0 doc-tests. Zig must reach the same 37 + its own additions.

Run Zig tests:

```
export ZIG_GLOBAL_CACHE_DIR=$PWD/.zig-cache/global ZIG_LOCAL_CACHE_DIR=$PWD/.zig-cache/local
zig build test --summary all
```

(`.zig-cache/` is gitignored. Zig 0.16.0's DWARF writer crashes on this
codebase, so build.zig strips debug symbols by default (`-Dstrip=false`
re-enables).)

## File inventory and order

Rust total: 5,664 lines in `src/` (17 files) + 535-line `examples/probe.rs`.

| # | Rust file | Lines | Zig file | Depends on (Rust) | External deps in file | Rust tests |
|---|-----------|-------|----------|-------------------|------------------------|------------|
| 1 | `src/util.rs` | 44 | `src/util.zig` | — | — | 4 |
| 2 | `src/models.rs` | 162 | `src/models.zig` | — | serde derives | 0 |
| 3 | `src/nav.rs` | 77 | `src/nav.zig` | — | serde_json::Value | 0 |
| 4 | `src/context.rs` | 184 | `src/context.zig` | — | rand, serde_json | 2 |
| 5 | `src/dedup.rs` | 263 | `src/dedup.zig` | models | tokio RwLock, serde_json | 6 |
| 6 | `src/parse.rs` | 637 | `src/parse.zig` | models, nav, util | serde_json | 4 |
| 7 | `src/potoken.rs` | 153 | `src/potoken.zig` | — | base64, rand, tokio, async-trait | 0 |
| 8 | `src/deobf.rs` | 675 | `src/deobf.zig` | — | rquickjs, regex-lite, sha1, tokio mpsc, serde | 14 (12 run + 2 ignored live) |
| 9 | `src/client.rs` | 925 | `src/client.zig` | context, dedup, potoken, deobf | reqwest, cookie_store, tokio, sha1, tempfile, regex-lite | 4 |
| 10 | `src/stream.rs` | 327 | `src/stream.zig` | client, context, models | reqwest, bytes, anyhow | 0 |
| 11 | `src/player.rs` | 1057 | `src/player.zig` | client, context, models, stream | serde_json, reqwest Url, regex-lite | 3 |
| 12 | `src/browse.rs` | 412 | `src/browse.zig` | client, context, models, nav, parse, util | serde_json | 0 |
| 13 | `src/search.rs` | 128 | `src/search.zig` | client, context, models, nav, parse | tokio join/timeout | 0 |
| 14 | `src/radio.rs` | 34 | `src/radio.zig` | client, context, models, nav, parse | serde_json | 0 |
| 15 | `src/history.rs` | 78 | `src/history.zig` | client, context | reqwest Url | 2 |
| 16 | `src/mutate.rs` | 183 | `src/mutate.zig` | client, context | serde_json | 0 |
| 17 | `src/library.rs` | 301 | `src/library.zig` | browse, client, context, dedup, models, nav, parse | tokio Semaphore/JoinSet | 0 |
| 18 | `src/lib.rs` | 24 | `src/lib.zig` | all | re-exports | 0 |
| 19 | `examples/probe.rs` | 535 | `examples/probe.zig` | ytmusic | tokio main, env_logger | manual |
| — | `assets/js/{prelude,meriyah,astring,solver}.js` | 790 | unchanged | deobf embeds via include_str | `@embedFile` | exercised by deobf tests |

`impl YtMusic` blocks spread across browse/client/history/library/mutate/
player/radio/search become sibling modules exposing free functions taking
`*YtMusic`; `client.zig`'s `YtMusic` struct gets one-line delegating methods
for the public surface, so callers keep the same shape (`api.album(id)`).

## Dependency replacements (checked against Zig 0.16 stdlib)

| Cargo dep | Used in | Zig replacement | Notes |
|-----------|---------|-----------------|-------|
| anyhow | all | error unions + `error.NetworkBlocked` / `SignInRequired` / `Unreadable` / `Refused` sentinel errors; context strings via helper | Rust `Error::new(T).context(..)` chains become returned message buffers where a caller prints them |
| async-trait | potoken, client | vtable struct `Minter { ptr, mintFn }` | `mint` is sync in Zig; host impls must not block (same contract as Rust doc) |
| base64 | potoken | `std.base64.url_safe` | Rust `URL_SAFE` is padded; match padding |
| bytes | stream | `[]u8` slices | `chunk()` returns owned bytes caller frees |
| log | client, player, deobf | `std.log` | same messages |
| rand | context, potoken | secure bytes via `std.c.getrandom` (posix) / seeded `DefaultPrng` fallback; alphabet is 64 chars so `byte & 63` is unbiased | used for cpn, visitor nonce, cold-start key |
| reqwest (+hyper-util) | client, stream, player, deobf | `std.http.Client` (Zig 0.16: Io-based, built-in TLS 1.3 via `std.crypto.tls`, system CA rescan, gzip/deflate decompression in `fetch`) | client carries `allocator` + `io: std.Io`; `fetch` is threadsafe, one `Client` shared like reqwest's. SOCKS proxy feature: dropped unless needed (note in client.zig) |
| reqwest_cookie_store + cookie_store | client | hand-rolled cookie store in `client.zig`: seed from `Cookie` header, ingest `Set-Cookie`, request values by domain match, JSON save/load (own v1 format; Rust cookie_store JSON is *not* byte-compatible — documented break), private temp-file write | tests: seed, SAPISID fallback, round-trip, sid_hash |
| serde + serde_json | models, nav, parse, everywhere | `std.json.Value` (`ObjectMap` = `array_hash_map.String`, managed: `init(alloc,&.{},&.{})`, `put(alloc,k,v)`); hand-written `toValue`/`fromValue` per model struct in models.zig; arena allocation per response | Rust `json!` macro → small builder helpers in nav.zig (`obj`, `set`) |
| sha1 | client, deobf | `std.crypto.hash.Sha1` | sid_hash + solver bundle hash |
| tempfile | client | hand-rolled `writePrivate`: unique temp in same dir, fsync file, rename, fsync dir | same semantics as Rust `write_private` |
| tokio | client, dedup, potoken, deobf, library, search, stream, player | synchronous blocking calls + `std.Thread` for concurrency (solver thread already a thread in Rust; search_songs parallel pair, resolve semaphore-6, download parallel-4 become thread pools/spawns with mutex+condition); `std.Io` threaded impl supplied by the application | no async/await anywhere; timeouts via HTTP deadlines are *not* available in std.http.Client — see risk below |
| regex-lite | client (3 patterns), deobf (2), player (1) | hand-rolled scanners in a `scan.zig` helper section of util.zig — each pattern is a simple anchored scan | patterns listed below |
| rquickjs | deobf | vendored bellard QuickJS C (`vendor/quickjs`, 2025-04-26 — the same engine lineage rquickjs embeds) compiled by build.zig + thin Zig glue in `src/qjs.zig` shaped after the bindings. mitchellh/zig-quickjs-ng was tried first (3-line 0.16 build patch, its 150 tests pass) and dropped on evidence: its QuickJS-ng engine needed >600s to preprocess the current player script where upstream QuickJS takes ~43s in a debug build; both live deobf tests pass on bellard QuickJS. Zig safety checks trap on QuickJS's benign UB, so the build maps Debug/ReleaseSafe to ReleaseFast (as cc-rs does) |
| env_logger (dev) | probe | `std.log` with env filter read in probe main | — |

### Regex patterns to hand-roll (one scanner each, unit-tested)

1. client `fetch_visitor`: `"(Cg[A-Za-z0-9%_+=-]{20,})"` — quoted token.
2. client `fetch_data_sync_id`: `"DATASYNC_ID"\s*:\s*"([^"]+)"`.
3. client `content_bound`: `"serializedExperimentFlags"\s*:\s*"((?:[^"\\]|\\.)*)"`, then JSON-unescape, split `&`, last `html5_generate_content_po_token=` wins.
4. deobf `player_id`: `player\?/([0-9a-fA-F]{8})\?/` on iframe_api body.
5. deobf `signature_timestamp`: `signatureTimestamp:(\d+)`.
6. player `embed_page` `read(field)`: `"<field>"\s*:\s*"([^"]+)"` (same shape as 2).

### Zig 0.16 API facts established by probing

- `std.json.Value` union; numbers: `.integer i64` / `.float f64` / `.number_string`.
- Serialize: `std.json.fmt(value, .{})` with `{f}`; `ArrayList(u8).print(alloc, …)` replaces old `writer()`.
- `std.crypto.hash.Sha1.hash(bytes, out, .{})`; hex via `"{x}"` on `&digest`.
- `std.base64.url_safe.Encoder.encode(buf, src)`.
- Time: no `std.time.Instant`; use `std.Io.Clock.real.now(io).raw.toSeconds()` (unix) and `.awake` for monotonic; sleep via `io.sleep(.{ .duration = … })`.
- HTTP: `std.http.Client{ .allocator = gpa, .io = io }`; `client.fetch(.{ .location = .{ .url = … }, .method = .POST, .payload = …, .extra_headers = …, .response_writer = &writer, .decompress_buffer = … })`.

## Concurrency mapping (tokio → threads)

| Rust | Zig |
|------|-----|
| `spawn_blocking(Solver::start)` + solver worker thread + tokio mpsc/oneshot | `std.Thread` worker + `std.Thread.Queue`-style mutex/condition channels in deobf.zig |
| `tokio::join!` songs+videos (5s timeout) | two threads; video thread joined with timed wait, detached on timeout |
| `Semaphore(6)` + `JoinSet` resolve | thread pool of 6 / spawned threads writing indexed results |
| `Semaphore(4)` + `JoinSet` parallel download | 4 worker threads over range indexes |
| `tokio::time::timeout(SOLVER_WAIT, solver())` | solver-start thread + timed condition wait |
| `RwLock` caches (visitor, flags, data_sync, resolve, potokens) | `std.Thread.RwLock` (exists in 0.16 std) or `Mutex` |
| `Stream::chunk()` with `timeout(STALL)` | http fetch per range; stall deadline approximated by per-request read — risk noted below |

## Known risks / decisions

1. **No per-request timeout in std.http.Client.** Rust relies on
   `timeout(STALL)` around reads and `timeout(PATIENCE)` around mint.
   Zig mitigation: none in stdlib for a blocking fetch. Documented deviation:
   stall-retry in stream.zig works at range granularity (a hung range hangs
   until the TCP/TLS layer errors). Revisit if a deadline API appears.
2. **Cookie file format break.** Rust persists via cookie_store's serde JSON;
   Zig writes its own JSON v1. Existing Rust cookie files must be re-pasted
   once. Seed/sapisid semantics identical and tested.
3. **SOCKS proxy dropped.** reqwest `socks` feature unused by this crate's
   API (no proxy config anywhere in `src/`). If hosts need it, add later.
4. **`Duration` → milliseconds.** Models store `duration_ms: ?u64` instead
   of `std.time.Duration`; JSON number of milliseconds under key `duration`.
   Second-granularity preserved for clock strings; `approxDurationMs` keeps
   its millisecond precision (Rust truncated it the same way up to ms).
5. **Allocator ownership.** Responses parse into a per-call arena owned by the
   returned `Value`/models; callers free with one `arena.deinit()`. Mirrors
   Rust ownership closely enough for a library + probe.
6. **QuickJS `Context::full`** in rquickjs also registers `qjs` std extensions
   (os/std modules). solver.js/prelude only need core JS + `Function` — verified
   unnecessary: the full fake-player pipeline (preprocess + sig/n solve) and
   both live-player tests pass on plain `JS_NewContext` via zig-quickjs-ng.
7. **JS assets** live in `assets/js/` (outside the `src/` package root, where
   `@embedFile` is confined). `src/{prelude,meriyah,astring,solver}.js` are
   symlinks to `../assets/js/…` so the embed follows the Rust `include_str!`
   single source. Anonymous imports were tried first; they did not resolve
   from a non-root file in the same module on 0.16.
8. **HTTP decompress buffer** must be at least the flate window (32KiB);
   std.http.Client asserts otherwise. The port uses 66,000-byte buffers.

## Status

- [x] 1 util — [x] 2 models — [x] 3 nav — [x] 4 context — [x] 5 dedup (21/21 tests pass)
- [x] 6 parse (25/25) — [x] 7 potoken (29/29) — [x] 8 deobf + vendored QuickJS (live tests green)
- [x] 9 client — [x] 10 stream — [x] 11 player — [x] 12 browse — [x] 13 search
- [x] 14 radio — [x] 15 history — [x] 16 mutate — [x] 17 library
- [x] 18 lib — [x] 19 probe (live: search, stream download, open streaming verified)
- Final: native `zig build test` = 73 pass, 2 skip (75 total; incl. CA-bundle and persistCookies-path tests added for mobile). Same suite passes under wasm32-wasi/wasmer. Rust baseline was 37 pass + 2 ignored-live.

## Platform targets (web / Android / iOS)

Decision (2026-12-14): web transport will be browser `fetch` (plus
storage/entropy) via JS imports, with wasm32-wasi as the interim
compile/test target. WASI-preview2 host HTTP was rejected for now
(browser support is still experimental). Android/iOS link the
library natively; build.zig gained `-Dndk=...` (Android, pre-existing)
and `-Dios-sysroot=...` (iOS/macOS SDK) options, skips `-lm` on
Android/musl/Apple targets (libm is part of libc there), and only
installs the probe executable for desktop targets (Zig provides crt
objects solely there).

- **Android (aarch64-linux-android): builds and codegens clean.**
  `zig build -Dtarget=aarch64-linux-android -Dndk=$HOME/Android/Sdk/ndk/28.2.13676358`
  exits 0. Zig's library archive alone had an essentially empty zcu
  (no exported symbols); the C-ABI shim now supplies them
  (`src/capi.zig`, `-Dlinkage=dynamic`): zig compiles a PIC static
  archive against the NDK headers and NDK clang links the bionic
  `.so` with `--whole-archive` (zig 0.16 cannot provide Android's
  libc). Verified end-to-end through the Dart hook inside a Flutter
  build (below).
  CA roots: `util.installCaBundle` tries the OS store first
  (Android: `/system/etc/security/cacerts` via rescanLinux) and
  falls back to the embedded bundle (below). File paths have no
  home-dir defaults: apps pass sandbox paths via `persistCookies`,
  `cachePlayer`, `cacheResolutions`.
- **iOS: option wired, unverifiable from this Linux host.**
  `zig build -Dtarget=aarch64-ios -Dios-sysroot=/path/to/iPhoneOS.sdk`
  needs macOS + Xcode (missing SDK headers otherwise). The former
  `std.os.linux.getrandom/getpid` uses are gone
  (`io.randomSecure`; temp names use counter+thread id), removing
  the known Darwin compile blockers in our code.
- **Web (wasm32-wasi): compiles, links, and tests pass.**
  `zig build test -Dtarget=wasm32-wasi` produces test.wasm (zig
  build's run step then fails only for lack of a wasm runner);
  under wasmer: 72 passed, 2 skipped (live), 0 failed — including
  the inline-solver tests. Changes that got it there:
  vendor patches (`quickjs.c`: `malloc_usable_size` returns 0 on
  `__wasm__`, as for Emscripten; `dtoa.c`: defines
  `__wasm_exception_handling__` before `<setjmp.h>` because zig's
  build driver does not forward clang's `-mexception-handling`);
  build.zig adds `-mexception-handling -mllvm -wasm-enable-sjlj`
  for wasm C files and `stack_size = 128MiB` on the test binary;
  `util.supports_threads == false` on wasm/uefi switches solver
  start/worker, solver-start kickoff, resolve/download pools, and
  `searchSongs` to inline execution (Solver stores its prepared
  runtime and answers on the caller's thread); deobf's QuickJS
  logical stack cap rises 16MiB -> 64MiB single-threaded (wasm C
  frames are larger).
- **Web project (`web/`, `zig build web`): implemented and verified.**
  `zig build web` drives `zig build-exe --export=ytm_*` directly
  (wasi executables export only memory/_start by default and the
  build API cannot pass `--export`), producing `web/ytmusic.wasm`
  (gitignored). HTTP uses the host-fetch transport in client.zig
  (`build_options.web_fetch`, on only for this build): doRequest
  calls the `env.ytm_fetch` import; `web/app.js` implements it with
  synchronous XHR (deprecated but functional; asyncify/JSPI is
  future work), with an optional `?proxy=<prefix>` for CORS-blocked
  deployments. `web/wasi-shim.js` provides stdio/clock/random only
  (no filesystem, no sockets). `web/server.mjs` + `package.json`
  (`npm start` = build + serve on 127.0.0.1:8080) are the project
  runner. Verified: node harness (`scripts/wasm-smoke.mjs`,
  curl-backed fetch) does a live search (20 tracks); headless
  Chromium (`scripts/browser-smoke.mjs`) loads, instantiates, and
  searches successfully (20 results) — direct browser requests to
  youtube.com/youtubei always fail (no CORS headers; confirmed in a
  real browser), so `server.mjs` now ships a built-in `/proxy/?u=`
  CORS proxy that the page uses by default (`?proxy=` overrides).
  Audio streaming is
  not wired (stream layer still uses std.http sockets). Wasm
  consumers must set a real stack comparable to the raised logical
  cap — tuning item.
- **CA bundle.** `assets/ca-certificates.pem` (120 roots copied
  2026-12-14 from the build host's
  `/etc/ssl/certs/ca-certificates.crt`; refresh manually).
  `src/ca-certificates.pem` symlinks it into the package for
  `@embedFile`, like the JS assets. `util.installCaBundle` runs
  at `YtMusic` construction (both clients): OS store if readable,
  else embedded; it sets `client.now` so std.http.Client trusts
  the pre-populated bundle instead of rescanning (the bundle is
  then pinned for the client's lifetime, as after std's own first
  rescan).
- **Dart package (`dart/`): implemented and verified on
  Linux/Android.** `dart/pubspec.yaml` + `dart/hook/build.dart`
  use `native_toolchain_zig`'s `ZigBuilder` with `zigDir: 'zig'`
  (`-Dlinkage=dynamic`, ReleaseFast); the hook computes and passes
  `-Dndk=` / `-Dios-sysroot=` by autodetecting the same SDKs
  build.zig looks for. `dart/zig/` is a thin wrapper zig project:
  its `build.zig.zon` takes this repo as a path dependency
  (`.ytmusic = .{ .path = "../.." }`) and its `build.zig` forwards
  target/optimize/linkage/SDK options to the ytmusic build,
  installing the library into the hook's prefix — via
  `dep.artifact("ytmusic")` where one is registered, or, on
  Android dynamic (where ytmusic links the .so itself and
  registers no artifact), by running the dependency's install
  step and copying the .so across. The hook also registers the
  ytmusic sources (`src/`, `assets/`, `vendor/quickjs/`,
  `build.zig*`) as hook dependencies, since ZigBuilder only
  tracks the wrapper's own zon `paths`. `src/capi.zig` is the C ABI: `ytm_version`,
  `ytm_alloc`/`ytm_free`/`ytm_free_str`, `ytm_anonymous_create`,
  `ytm_with_cookies_create`, `ytm_destroy`, `ytm_last_error`, and
  the three `ytm_search_*` returning NUL-terminated JSON (models
  `toValue`); `src/lib.zig` force-references the exports so the
  linker keeps them. `dart/lib/ytmusic_ffi.dart` is hand-written
  (native_toolchain_zig's bindings generator dumps symbols with
  `std.process.argsAlloc`, removed in Zig 0.16 — regenerate later);
  `dart/lib/ytmusic.dart` wraps it (`YtMusic.anonymous()` /
  `withCookies`, `searchSongs/Albums/Playlists`, `Track`/`Album`/
  `Playlist`/`Artist`, `YtMusicException`, a `NativeFinalizer`
  detached with `detach: this`). Verified: `dart test` 2/2 (incl.
  live search), `dart analyze` clean, `dart run
  example/search.dart "daft punk"` returns 40 tracks on Linux;
  cross dynamic builds checked for windows-x64 (.dll),
  macos-arm64 (.dylib), linux-arm64, and Android; a Flutter debug
  build produced `libytmusic.so` for armeabi-v7a (the
  `.androideabi` ABI — build.zig's ABI checks cover both `.android`
  and `.androideabi`), arm64-v8a, and x86_64 with all `ytm_*`
  exports (the final APK zip failed only on a full `/tmp` on the
  build host). After the move into `dart/`, the wrapper was
  verified directly: `zig build install -Dlinkage=dynamic` in
  `dart/zig/` produces `libytmusic.so` natively and for
  `aarch64-linux-android` and `arm-linux-androideabi` (with `-Dndk`),
  and `dart test` / the example pass on Linux through the hook.
  iOS remains unverified from this Linux host: the
  hook's sysroot autodetect needs macOS + Xcode.
