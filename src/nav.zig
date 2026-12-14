//! Mechanical port of `src/nav.rs`: path navigation over `serde_json::Value`
//! became free functions over `std.json.Value`, plus the small builders the
//! Rust `json!` macro covered at call sites.

const std = @import("std");

pub const Value = std.json.Value;
pub const ObjectMap = std.json.ObjectMap;
pub const Array = std.json.Array;
pub const Allocator = std.mem.Allocator;

/// One step: numeric segments index arrays, others are object keys.
/// Port of `Nav::at`.
pub fn at(root: *const Value, path: []const []const u8) ?*const Value {
    var node = root;
    for (path) |key| {
        if (std.fmt.parseInt(usize, key, 10)) |index| {
            if (node.* != .array) return null;
            if (index >= node.array.items.len) return null;
            node = &node.array.items[index];
        } else |_| {
            if (node.* != .object) return null;
            node = node.object.getPtr(key) orelse return null;
        }
    }
    return node;
}

/// Port of `Nav::str_at`.
pub fn strAt(root: *const Value, path: []const []const u8) ?[]const u8 {
    const node = at(root, path) orelse return null;
    return asStr(node);
}

/// Port of `Nav::items`: the array at `path`, or an empty slice.
pub fn items(root: *const Value, path: []const []const u8) []const Value {
    const node = at(root, path) orelse return &.{};
    if (node.* != .array) return &.{};
    return node.array.items;
}

/// Port of `Nav::run_text`: plain string, `simpleText`, or concatenated
/// `runs[].text`. Returned text is allocated when built from runs (and
/// duplicated when plain, so callers own it uniformly).
pub fn runText(alloc: Allocator, root: *const Value, path: []const []const u8) ?[]u8 {
    const node = at(root, path) orelse return null;
    if (asStr(node)) |text| return alloc.dupe(u8, text) catch return null;
    if (objGet(node, "simpleText")) |simple| {
        if (asStr(simple)) |text| return alloc.dupe(u8, text) catch return null;
    }
    const held_runs = runsOf(node) orelse return null;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (held_runs) |*run| {
        if (strField(run, "text")) |part| text.appendSlice(alloc, part) catch return null;
    }
    if (text.items.len == 0) return null;
    return text.toOwnedSlice(alloc) catch return null;
}

/// Port of `Nav::runs`: the `runs` array of the node at `path`, or empty.
pub fn runs(root: *const Value, path: []const []const u8) []const Value {
    const node = at(root, path) orelse return &.{};
    return runsOf(node) orelse &.{};
}

fn runsOf(node: *const Value) ?[]const Value {
    const held = objGet(node, "runs") orelse return null;
    if (held.* != .array) return null;
    return held.array.items;
}

/// Port of `nav::find_all`. Note the Rust semantics: a matched key's value
/// is pushed and *not* recursed into; non-matching values are recursed.
pub fn findAll(alloc: Allocator, node: *const Value, key: []const u8, out: *std.ArrayList(*const Value)) Allocator.Error!void {
    switch (node.*) {
        .object => {
            var it = node.object.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, key)) {
                    try out.append(alloc, entry.value_ptr);
                } else {
                    try findAll(alloc, entry.value_ptr, key, out);
                }
            }
        },
        .array => {
            for (node.array.items) |*item| try findAll(alloc, item, key, out);
        },
        else => {},
    }
}

/// Port of `serde_json::Value::pointer` for `/a/b/0` paths.
pub fn pointer(root: *const Value, ptr: []const u8) ?*const Value {
    if (ptr.len == 0) return root;
    if (ptr[0] != '/') return null;
    var node = root;
    var parts = std.mem.splitScalar(u8, ptr[1..], '/');
    while (parts.next()) |part| {
        const decoded = part; // callers use plain keys; ~0/~1 handled by callers if needed
        if (std.fmt.parseInt(usize, decoded, 10)) |index| {
            if (node.* != .array or index >= node.array.items.len) return null;
            node = &node.array.items[index];
        } else |_| {
            if (node.* != .object) return null;
            node = node.object.getPtr(decoded) orelse return null;
        }
    }
    return node;
}

// --- field helpers (the `value.get("k").and_then(Value::as_str)` idiom) ---

pub fn asStr(value: *const Value) ?[]const u8 {
    return if (value.* == .string) value.string else null;
}

pub fn asU64(value: *const Value) ?u64 {
    return switch (value.*) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .float => |f| if (f >= 0) @intFromFloat(f) else null,
        else => null,
    };
}

pub fn asF64(value: *const Value) ?f64 {
    return switch (value.*) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

pub fn asBool(value: *const Value) ?bool {
    return if (value.* == .bool) value.bool else null;
}

pub fn objGet(value: *const Value, key: []const u8) ?*const Value {
    if (value.* != .object) return null;
    return value.object.getPtr(key);
}

pub fn strField(value: *const Value, key: []const u8) ?[]const u8 {
    const held = objGet(value, key) orelse return null;
    return asStr(held);
}

pub fn u64Field(value: *const Value, key: []const u8) ?u64 {
    const held = objGet(value, key) orelse return null;
    return asU64(held);
}

pub fn f64Field(value: *const Value, key: []const u8) ?f64 {
    const held = objGet(value, key) orelse return null;
    return asF64(held);
}

pub fn boolField(value: *const Value, key: []const u8) ?bool {
    const held = objGet(value, key) orelse return null;
    return asBool(held);
}

// --- builders (the `json!` macro idiom) ---

pub fn makeObj(alloc: Allocator) Allocator.Error!ObjectMap {
    return ObjectMap.init(alloc, &.{}, &.{});
}

pub fn makeArr(alloc: Allocator) Array {
    return Array.init(alloc);
}

pub fn makeValueObj(alloc: Allocator) Allocator.Error!Value {
    return .{ .object = try makeObj(alloc) };
}

pub fn strValue(s: []const u8) Value {
    return .{ .string = s };
}

pub fn optStrValue(alloc: Allocator, s: ?[]const u8) Allocator.Error!Value {
    _ = alloc;
    return if (s) |v| .{ .string = v } else .null;
}

pub fn intValue(v: i64) Value {
    return .{ .integer = v };
}

pub fn set(alloc: Allocator, obj: *ObjectMap, key: []const u8, value: Value) Allocator.Error!void {
    try obj.put(alloc, key, value);
}

pub fn setStr(alloc: Allocator, obj: *ObjectMap, key: []const u8, s: []const u8) Allocator.Error!void {
    try obj.put(alloc, key, .{ .string = s });
}

pub fn setOptStr(alloc: Allocator, obj: *ObjectMap, key: []const u8, s: ?[]const u8) Allocator.Error!void {
    try obj.put(alloc, key, if (s) |v| Value{ .string = v } else Value.null);
}

pub fn setU64(alloc: Allocator, obj: *ObjectMap, key: []const u8, n: u64) Allocator.Error!void {
    try obj.put(alloc, key, .{ .integer = @intCast(n) });
}

pub fn setOptU64(alloc: Allocator, obj: *ObjectMap, key: []const u8, n: ?u64) Allocator.Error!void {
    try obj.put(alloc, key, if (n) |v| Value{ .integer = @intCast(v) } else Value.null);
}

pub fn setBool(alloc: Allocator, obj: *ObjectMap, key: []const u8, b: bool) Allocator.Error!void {
    try obj.put(alloc, key, .{ .bool = b });
}

pub fn arrPush(arr: *Array, value: Value) Allocator.Error!void {
    try arr.append(value);
}

/// Deep-duplicate a JSON value into `alloc` (shallow for scalars).
pub fn cloneValue(alloc: Allocator, value: *const Value) Allocator.Error!Value {
    return switch (value.*) {
        .string => |s| .{ .string = try alloc.dupe(u8, s) },
        .array => |arr| {
            var out = makeArr(alloc);
            errdefer out.deinit();
            for (arr.items) |*item| try out.append(try cloneValue(alloc, item));
            return .{ .array = out };
        },
        .object => |obj| {
            var out = try makeObj(alloc);
            errdefer out.deinit(alloc);
            var it = obj.iterator();
            while (it.next()) |entry| {
                try out.put(alloc, try alloc.dupe(u8, entry.key_ptr.*), try cloneValue(alloc, entry.value_ptr));
            }
            return .{ .object = out };
        },
        else => value.*,
    };
}

test "at strAt items runs runText" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a, "{\"x\":{\"y\":[{\"text\":\"a\"},{\"text\":\"b\"}]},\"t\":{\"runs\":[{\"text\":\"a\"},{\"text\":\"b\"}]},\"s\":\"hi\",\"n\":[1,2]}", .{});
    try std.testing.expectEqualStrings("hi", strAt(&doc.value, &.{"s"}).?);
    try std.testing.expectEqual(@as(usize, 2), items(&doc.value, &.{"x", "y"}).len);
    const joined = runText(a, &doc.value, &.{"t"}).?;
    try std.testing.expectEqualStrings("ab", joined);
    try std.testing.expectEqual(@as(usize, 2), runs(&doc.value, &.{"t"}).len);
    try std.testing.expectEqual(@as(i64, 2), at(&doc.value, &.{"n", "1"}).?.integer);
    try std.testing.expect(at(&doc.value, &.{"n", "5"}) == null);
    try std.testing.expect(pointer(&doc.value, "/x/y/0") != null);
}

test "findAll does not recurse into a match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a, "{\"k\":{\"k\":1},\"l\":[{\"k\":2}]}", .{});
    var out: std.ArrayList(*const Value) = .empty;
    defer out.deinit(std.testing.allocator);
    try findAll(std.testing.allocator, &doc.value, "k", &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
}
