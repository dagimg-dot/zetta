//! Catalog rows as structs. Each field is filled from the column of the same name, so a query can
//! add or move columns without shifting the ones after them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostic = @import("Diagnostic.zig");
const types = @import("types.zig");

/// Reads every row of `res` as a `T`, whose fields may be:
///
/// - `[]const u8` for text
/// - `bool`, `u16` and `u64`
/// - `u8` for a one-letter catalog code, where an empty one is as good as null
/// - `[]const []const u8` for a JSON array of strings
/// - any of them as an optional, for a column that can be null
///
/// A column that is missing or does not fit fails with the reason in `diag`.
pub fn read(comptime T: type, arena: Allocator, res: types.ResultSet, diag: *Diagnostic) types.Error![]T {
    const fields = @typeInfo(T).@"struct".fields;
    var at: [fields.len]usize = undefined;
    inline for (fields, &at) |field, *k| {
        k.* = for (res.columns, 0..) |col, i| {
            if (std.mem.eql(u8, col.name, field.name)) break i;
        } else {
            diag.print("the catalog query has no column {s}", .{field.name});
            return error.QueryFailed;
        };
    }
    const out = try arena.alloc(T, res.rows.len);
    for (out, res.rows) |*item, row| {
        inline for (fields, at) |field, k| {
            @field(item, field.name) = value(field.type, arena, row[k]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unreadable => {
                    diag.print("unreadable {s} from the catalog: {s}", .{ field.name, row[k] orelse "null" });
                    return error.QueryFailed;
                },
            };
        }
    }
    return out;
}

fn value(comptime V: type, arena: Allocator, cell: ?[]const u8) error{ OutOfMemory, Unreadable }!V {
    if (@typeInfo(V) == .optional) {
        const Child = @typeInfo(V).optional.child;
        const text = cell orelse return null;
        if (Child == u8 and text.len == 0) return null;
        return try value(Child, arena, text);
    }
    const text = cell orelse return error.Unreadable;
    return switch (V) {
        []const u8 => text,
        // Postgres writes t and f, SQLite 1 and 0.
        bool => if (std.mem.eql(u8, text, "t") or std.mem.eql(u8, text, "1"))
            true
        else if (std.mem.eql(u8, text, "f") or std.mem.eql(u8, text, "0"))
            false
        else
            error.Unreadable,
        u8 => if (text.len > 0) text[0] else error.Unreadable,
        u16, u64 => std.fmt.parseInt(V, text, 10) catch error.Unreadable,
        []const []const u8 => std.json.parseFromSliceLeaky(V, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unreadable,
        },
        else => @compileError("no catalog column reads as " ++ @typeName(V)),
    };
}

const testing = std.testing;

fn resultOf(comptime names: []const []const u8, rows: []const types.Row) types.ResultSet {
    const columns = comptime blk: {
        var out: [names.len]types.ResultColumn = undefined;
        for (&out, names) |*col, name| col.* = .{ .name = name, .type_name = "text" };
        break :blk out;
    };
    return .{ .columns = &columns, .rows = rows, .row_count = rows.len, .truncated = false, .command = "" };
}

test "fields are filled by column name, whatever the order, and other columns are ignored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const T = struct { name: []const u8, comment: ?[]const u8, rows: ?u64, unique: bool, kind: u8, identity: ?u8, columns: []const []const u8 };
    const res = resultOf(&.{ "columns", "extra", "identity", "kind", "unique", "rows", "comment", "name" }, &.{
        &.{ "[\"a\", \"b\"]", null, "", "view", "t", "12", null, "first" },
        &.{ "[]", "x", "a", "r", "0", null, "", "second" },
    });
    var diag: Diagnostic = .{};
    const rows = try read(T, arena_state.allocator(), res, &diag);
    try testing.expectEqualDeep(&[_]T{
        .{ .name = "first", .comment = null, .rows = 12, .unique = true, .kind = 'v', .identity = null, .columns = &.{ "a", "b" } },
        .{ .name = "second", .comment = "", .rows = null, .unique = false, .kind = 'r', .identity = 'a', .columns = &.{} },
    }, rows);
}

test "a missing column or a value that does not fit is an error that names it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const row: types.Row = &.{ null, "many" };
    const res = resultOf(&.{ "name", "size" }, &.{row});
    try testing.expectError(error.QueryFailed, read(struct { owner: []const u8 }, arena, res, &diag));
    try testing.expectEqualStrings("the catalog query has no column owner", diag.message());
    try testing.expectError(error.QueryFailed, read(struct { name: []const u8 }, arena, res, &diag));
    try testing.expectEqualStrings("unreadable name from the catalog: null", diag.message());
    inline for (.{ u64, bool, []const []const u8 }) |V| {
        try testing.expectError(error.QueryFailed, read(struct { size: V }, arena, res, &diag));
        try testing.expectEqualStrings("unreadable size from the catalog: many", diag.message());
    }
}
