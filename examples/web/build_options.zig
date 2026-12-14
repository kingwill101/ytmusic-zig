//! Build options for the browser wasm build (see the `web` step in
//! build.zig, which passes this file as `-Mbuild_options=...`).
//! Native/library builds generate their own options module with
//! `web_fetch = false`; the browser module enables the host-fetch
//! transport in src/client.zig.
pub const web_fetch = true;
