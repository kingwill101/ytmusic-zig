# ytmusic (Zig)

A mechanical Zig port of the Rust `ytmusic` crate — a YouTube Music
client for the InnerTube API. Same file layout and behavior as the
Rust original (`src/<name>.rs` → `src/<name>.zig`), with dependencies
replaced by Zig 0.16 stdlib equivalents and the vendored bellard
QuickJS C engine (the same engine rquickjs embeds) for player
deobfuscation. See [PORTING.md](PORTING.md) for the file-by-file
mapping, design decisions, and known deviations.

## Features

- Search (songs, albums, playlists, videos), browse, radio, history,
  library, and playlist mutation APIs
- Anonymous and cookie-based signed-in clients (SAPISID hashing,
  cookie persistence)
- Player deobfuscation: solver thread running preprocessed player
  scripts in vendored QuickJS, with on-disk bundle caching
- Proof-of-origin (PO) token minting via a pluggable minter vtable
- Audio format selection and parallel-range streaming downloads

## Build and test

Requires Zig 0.16.

```sh
zig build test   # unit tests (offline; set YTMUSIC_LIVE=1 for live tests)
zig build        # library + probe example
```

The probe is a small CLI (port of `examples/probe.rs`):

```sh
./zig-out/bin/probe search "daft punk"
./zig-out/bin/probe stream ytmusic           # download a track
./zig-out/bin/probe open <videoId>           # stream-playback info
```

## Platforms

- **Linux/macOS (native):** primary target; tested.
- **Android:** `zig build -Dtarget=aarch64-linux-android -Dndk=<ndk-path>`
  produces `libytmusic.a`.
- **iOS:** `-Dios-sysroot=<sdk-path>` option wired; needs macOS + Xcode.
- **Web:** `zig build web` builds `web/ytmusic.wasm`; see
  [web/README.md](web/README.md) for the browser demo (the dev server
  proxies requests, since Google sends no CORS headers).

TLS roots: the OS certificate store when readable, otherwise the
vendored bundle in `assets/ca-certificates.pem`.

## Dart package

The `dart/` directory is a Dart package wrapping the Zig library
through the C ABI in `src/capi.zig`. Its build hook
(`dart/hook/build.dart`) uses `native_prebuilt` with
`bundledDirectory: 'binary'`: prebuilt libraries for nine targets
live in `dart/binary/<target>/` (regenerate with
`dart run native_prebuilt bundle` from `dart/`), and targets
without a bundle (e.g. iOS) build from source via the recipe in
`dart/native_prebuilt.yaml`. `dart/zig/` is a thin wrapper project
whose `build.zig.zon` depends on this repo's ytmusic package by
path and whose `build.zig` forwards the target/linkage/SDK options
to it. `dart/lib/ytmusic.dart` is the typed Dart API
(`YtMusic.anonymous()` / `YtMusic.withCookies(...)`, `searchSongs`,
`searchAlbums`, `searchPlaylists`, `bestAudio`, and
`renewedAudio(videoId, itag, fromClient)`). Keep the same client open between
audio resolution and renewal so its cookies and selected client strategy are
preserved. Renewals that require a minted proof-of-origin token still need a
host minter; the Dart binding does not configure one yet.

```sh
cd dart
dart test
dart run example/search.dart "daft punk"
```

Verified: Linux desktop (live search) and Android — the hook builds
`libytmusic.so` for armeabi-v7a, arm64-v8a, and x86_64 inside a
Flutter debug APK build (all `ytm_*` exports present). Windows and
macOS toolchains are wired the same way. iOS needs a Mac with Xcode
(the hook autodetects the SDK sysroot); not yet verified. See
[PORTING.md](PORTING.md) for details.

## Layout

- `src/` — the library (one module per original Rust file, plus
  `qjs.zig` QuickJS glue)
- `vendor/quickjs/` — vendored QuickJS C sources (see its `LICENSE`)
- `assets/js/` — solver/prelude JS, embedded at compile time via
  symlinks in `src/`
- `examples/probe.zig`, `examples/web/` — CLI and browser entry points
- `web/` — browser demo (`npm start`)
- `dart/` — Dart package (pubspec, hook, FFI bindings); `dart/zig/`
  is a wrapper zig project depending on this package via `zig.zon`

## License

GPL-3.0 — see [COPYING](COPYING). Vendored QuickJS is under its own
license in `vendor/quickjs/LICENSE`.
