//! YouTube Music InnerTube client (Zig port of the Rust `ytmusic` crate).
//! See PORTING.md for the file-by-file mapping.

const std = @import("std");

pub const util = @import("util.zig");
pub const models = @import("models.zig");
pub const nav = @import("nav.zig");
pub const context = @import("context.zig");
pub const dedup = @import("dedup.zig");
pub const parse = @import("parse.zig");
pub const potoken = @import("potoken.zig");
pub const deobf = @import("deobf.zig");
pub const client = @import("client.zig");
pub const stream = @import("stream.zig");
pub const player = @import("player.zig");
pub const browse = @import("browse.zig");
pub const search = @import("search.zig");
pub const radio = @import("radio.zig");
pub const history = @import("history.zig");
pub const mutate = @import("mutate.zig");
pub const library = @import("library.zig");

test {
    std.testing.refAllDecls(@This());
    _ = util;
    _ = models;
    _ = nav;
    _ = context;
    _ = dedup;
    _ = parse;
    _ = potoken;
    _ = deobf;
    _ = client;
    _ = stream;
    _ = player;
    _ = browse;
    _ = search;
    _ = radio;
    _ = history;
    _ = mutate;
    _ = library;
}
