//! Minimal Zig glue over the vendored bellard QuickJS C sources
//! (`vendor/quickjs`, the engine rquickjs embeds), shaped after the
//! zig-quickjs-ng bindings deobf.zig was written against.
//!
//! Why not zig-quickjs-ng: its QuickJS-ng engine took >600s (timed out)
//! preprocessing the current player script where upstream QuickJS under
//! rquickjs takes ~43s in a debug build. See PORTING.md.

const std = @import("std");
const c = @cImport(@cInclude("quickjs.h"));

pub const JSError = error{JSError};

pub const Runtime = struct {
    ptr: *c.JSRuntime,

    pub fn init() error{OutOfMemory}!Runtime {
        const rt = c.JS_NewRuntime() orelse return error.OutOfMemory;
        return .{ .ptr = rt };
    }

    pub fn deinit(self: Runtime) void {
        c.JS_FreeRuntime(self.ptr);
    }

    pub fn setMaxStackSize(self: Runtime, size: usize) void {
        c.JS_SetMaxStackSize(self.ptr, size);
    }

    pub fn setMemoryLimit(self: Runtime, limit: usize) void {
        c.JS_SetMemoryLimit(self.ptr, limit);
    }

    pub fn runGC(self: Runtime) void {
        c.JS_RunGC(self.ptr);
    }
};

pub const Context = struct {
    ptr: *c.JSContext,

    pub fn init(rt: Runtime) error{OutOfMemory}!Context {
        const ctx = c.JS_NewContext(rt.ptr) orelse return error.OutOfMemory;
        return .{ .ptr = ctx };
    }

    pub fn deinit(self: Context) void {
        c.JS_FreeContext(self.ptr);
    }

    pub fn eval(self: Context, source: []const u8, filename: [:0]const u8, flags: EvalFlags) Value {
        _ = flags;
        const val = c.JS_Eval(self.ptr, source.ptr, source.len, filename.ptr, 0);
        return .{ .v = val };
    }

    pub fn getException(self: Context) Value {
        return .{ .v = c.JS_GetException(self.ptr) };
    }

    pub fn getGlobalObject(self: Context) Value {
        return .{ .v = c.JS_GetGlobalObject(self.ptr) };
    }

    pub fn freeCString(self: Context, ptr: [*:0]const u8) void {
        c.JS_FreeCString(self.ptr, ptr);
    }
};

pub const EvalFlags = packed struct {
    global: bool = true,
    _pad: u31 = 0,
};

pub const Value = struct {
    v: c.JSValue,

    pub fn initStringLen(ctx: Context, text: []const u8) Value {
        return .{ .v = c.JS_NewStringLen(ctx.ptr, text.ptr, text.len) };
    }

    pub fn nullValue(ctx: Context) Value {
        return ctx.eval("null", "<null>", .{});
    }

    pub fn deinit(self: Value, ctx: Context) void {
        c.JS_FreeValue(ctx.ptr, self.v);
    }

    pub fn isException(self: Value) bool {
        return c.JS_IsException(self.v) != 0;
    }

    pub fn isString(self: Value) bool {
        return c.JS_VALUE_GET_TAG(self.v) == c.JS_TAG_STRING;
    }

    pub fn getPropertyStr(self: Value, ctx: Context, name: [*:0]const u8) Value {
        return .{ .v = c.JS_GetPropertyStr(ctx.ptr, self.v, name) };
    }

    /// Takes ownership of `val` (consumed by JS_SetPropertyStr).
    pub fn setPropertyStr(self: Value, ctx: Context, name: [*:0]const u8, val: Value) JSError!void {
        const ret = c.JS_SetPropertyStr(ctx.ptr, self.v, name, val.v);
        if (ret < 0) return error.JSError;
    }

    pub const CStringLen = struct {
        ptr: [*:0]const u8,
        len: usize,
    };

    pub fn toCStringLen(self: Value, ctx: Context) ?CStringLen {
        var len: usize = 0;
        const ptr = c.JS_ToCStringLen(ctx.ptr, &len, self.v) orelse return null;
        return .{ .ptr = ptr, .len = len };
    }
};
