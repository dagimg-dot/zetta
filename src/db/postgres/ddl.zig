//! Rebuilds the statements that create a table or view from its catalog rows, as docs/API.md
//! describes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const builder = @import("../builder.zig");
const types = @import("../types.zig");
const sql = @import("sql.zig");

pub const Input = struct {
    head: sql.DetailTable,
    columns: []const sql.Column,
    constraints: []const sql.Constraint,
    indexes: []const sql.Index,
    triggers: []const types.Trigger,
};

pub fn text(arena: Allocator, in: Input) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    write(&out.writer, in) catch return error.OutOfMemory;
    return out.written();
}

fn write(w: *Writer, in: Input) Writer.Error!void {
    switch (in.head.kind) {
        'v', 'm' => try writeView(w, in.head),
        else => try writeTable(w, in),
    }

    var gap = true;
    for (in.indexes) |idx| {
        // Its constraint, already in the table, creates it.
        if (idx.owned_by_constraint) continue;
        try startStatement(w, &gap);
        try w.print("{s};", .{idx.definition});
    }
    gap = true;
    for (in.triggers) |t| {
        try startStatement(w, &gap);
        try w.print("{s};", .{t.definition});
    }
    try writeComments(w, in);
}

/// A blank line before the first statement of a group, a line break before the others.
fn startStatement(w: *Writer, first: *bool) Writer.Error!void {
    try w.writeAll(if (first.*) "\n\n" else "\n");
    first.* = false;
}

fn writeView(w: *Writer, head: sql.DetailTable) Writer.Error!void {
    const query = std.mem.trim(u8, head.view_definition orelse "", " \t\r\n;");
    try w.print("CREATE {s}VIEW {s} AS\n{s};", .{ if (head.kind == 'm') "MATERIALIZED " else "", head.qualified_name, query });
}

fn writeTable(w: *Writer, in: Input) Writer.Error!void {
    try w.print("CREATE {s}TABLE {s} (", .{ if (in.head.kind == 'f') "FOREIGN " else "", in.head.qualified_name });
    var separator: []const u8 = "\n  ";
    for (in.columns) |col| {
        try w.print("{s}{s} {s}", .{ separator, col.quoted_name, col.type_name });
        separator = ",\n  ";
        if (col.generated != null and col.default_value != null) {
            try w.print(" GENERATED ALWAYS AS ({s}) {s}", .{ col.default_value.?, if (col.generated == 'v') "VIRTUAL" else "STORED" });
        } else if (col.identity) |identity| {
            try w.print(" GENERATED {s} AS IDENTITY", .{if (identity == 'a') "ALWAYS" else "BY DEFAULT"});
        } else if (col.default_value) |default| {
            try w.print(" DEFAULT {s}", .{default});
        }
        if (!col.nullable) try w.writeAll(" NOT NULL");
    }
    for (in.constraints) |con| {
        try w.print("{s}CONSTRAINT {s} {s}", .{ separator, con.quoted_name, con.definition });
        separator = ",\n  ";
    }
    try w.writeAll("\n)");
    if (in.head.partition_key) |key| try w.print(" PARTITION BY {s}", .{key});
    try w.writeByte(';');
}

fn writeComments(w: *Writer, in: Input) Writer.Error!void {
    var gap = true;
    if (in.head.comment) |comment| {
        try startStatement(w, &gap);
        const object = switch (in.head.kind) {
            'v' => "VIEW",
            'm' => "MATERIALIZED VIEW",
            'f' => "FOREIGN TABLE",
            else => "TABLE",
        };
        try w.print("COMMENT ON {s} {s} IS ", .{ object, in.head.qualified_name });
        try builder.writeSingleQuoted(w, comment);
        try w.writeByte(';');
    }
    for (in.columns) |col| {
        const comment = col.comment orelse continue;
        try startStatement(w, &gap);
        try w.print("COMMENT ON COLUMN {s}.{s} IS ", .{ in.head.qualified_name, col.quoted_name });
        try builder.writeSingleQuoted(w, comment);
        try w.writeByte(';');
    }
}

const testing = std.testing;

fn testHead(kind: u8) sql.DetailTable {
    return .{ .schema = "public", .name = "t", .kind = kind, .approx_rows = null, .total_bytes = null, .table_bytes = null, .index_bytes = null, .comment = null, .view_definition = null, .qualified_name = "public.t", .partition_key = null };
}

fn testColumn(name: []const u8, type_name: []const u8) sql.Column {
    return .{ .name = name, .type_name = type_name, .nullable = true, .primary_key = false, .default_value = null, .comment = null, .quoted_name = name, .identity = null, .generated = null, .enum_labels = null };
}

fn testIndex(definition: []const u8, owned: bool) sql.Index {
    return .{ .name = "i", .is_unique = false, .is_primary = false, .method = "btree", .predicate = null, .definition = definition, .size_bytes = null, .scans = null, .columns = &.{}, .owned_by_constraint = owned };
}

fn testTrigger(definition: []const u8) types.Trigger {
    return .{ .name = "g", .timing = .before, .events = &.{.insert}, .level = .row, .function = null, .definition = definition, .enabled = true };
}

fn expectDdl(want: []const u8, in: Input) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(want, try text(arena_state.allocator(), in));
}

test "a table lists every kind of column, then its constraints" {
    var id = testColumn("id", "bigint");
    id.identity = 'a';
    id.nullable = false;
    var seq = testColumn("seq", "integer");
    seq.identity = 'd';
    seq.nullable = false;
    var status = testColumn("status", "text");
    status.default_value = "'new'::text";
    status.nullable = false;
    var stored = testColumn("twice", "integer");
    stored.generated = 's';
    stored.default_value = "(seq * 2)";
    var virtual = testColumn("\"Thrice\"", "integer");
    virtual.generated = 'v';
    virtual.default_value = "(seq * 3)";
    try expectDdl(
        \\CREATE TABLE public.t (
        \\  id bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
        \\  seq integer GENERATED BY DEFAULT AS IDENTITY NOT NULL,
        \\  status text DEFAULT 'new'::text NOT NULL,
        \\  twice integer GENERATED ALWAYS AS ((seq * 2)) STORED,
        \\  "Thrice" integer GENERATED ALWAYS AS ((seq * 3)) VIRTUAL,
        \\  note text,
        \\  CONSTRAINT t_pkey PRIMARY KEY (id),
        \\  CONSTRAINT "Check" CHECK (seq > 0)
        \\);
    , .{
        .head = testHead('r'),
        .columns = &.{ id, seq, status, stored, virtual, testColumn("note", "text") },
        .constraints = &.{
            .{ .name = "t_pkey", .kind = 'p', .definition = "PRIMARY KEY (id)", .columns = &.{"id"}, .quoted_name = "t_pkey" },
            .{ .name = "Check", .kind = 'c', .definition = "CHECK (seq > 0)", .columns = &.{"seq"}, .quoted_name = "\"Check\"" },
        },
        .indexes = &.{},
        .triggers = &.{},
    });
}

test "a table without columns, a partitioned one and a foreign one" {
    try expectDdl("CREATE TABLE public.t (\n);", .{ .head = testHead('r'), .columns = &.{}, .constraints = &.{}, .indexes = &.{}, .triggers = &.{} });
    var head = testHead('p');
    head.partition_key = "RANGE (day)";
    try expectDdl("CREATE TABLE public.t (\n  day date\n) PARTITION BY RANGE (day);", .{ .head = head, .columns = &.{testColumn("day", "date")}, .constraints = &.{}, .indexes = &.{}, .triggers = &.{} });
    try expectDdl("CREATE FOREIGN TABLE public.t (\n  day date\n);", .{ .head = testHead('f'), .columns = &.{testColumn("day", "date")}, .constraints = &.{}, .indexes = &.{}, .triggers = &.{} });
}

test "indexes and triggers follow in groups, less the indexes a constraint creates" {
    try expectDdl(
        \\CREATE TABLE public.t (
        \\  a integer
        \\);
        \\
        \\CREATE INDEX one ON public.t (a);
        \\CREATE INDEX two ON public.t (a);
        \\
        \\CREATE TRIGGER g1;
        \\CREATE TRIGGER g2;
    , .{
        .head = testHead('r'),
        .columns = &.{testColumn("a", "integer")},
        .constraints = &.{},
        .indexes = &.{ testIndex("CREATE UNIQUE INDEX t_pkey ON public.t (a)", true), testIndex("CREATE INDEX one ON public.t (a)", false), testIndex("CREATE INDEX two ON public.t (a)", false) },
        .triggers = &.{ testTrigger("CREATE TRIGGER g1"), testTrigger("CREATE TRIGGER g2") },
    });
}

test "a view is its query, and comments double their quotes" {
    var head = testHead('v');
    head.view_definition = " SELECT 1 AS a;\n";
    head.comment = "it's a view";
    var a = testColumn("a", "integer");
    a.comment = "a \\ 'quoted' note";
    try expectDdl(
        \\CREATE VIEW public.t AS
        \\SELECT 1 AS a;
        \\
        \\COMMENT ON VIEW public.t IS 'it''s a view';
        \\COMMENT ON COLUMN public.t.a IS 'a \ ''quoted'' note';
    , .{ .head = head, .columns = &.{a}, .constraints = &.{}, .indexes = &.{}, .triggers = &.{} });

    head = testHead('m');
    head.view_definition = "SELECT 1 AS a;";
    try expectDdl(
        \\CREATE MATERIALIZED VIEW public.t AS
        \\SELECT 1 AS a;
        \\
        \\COMMENT ON COLUMN public.t.a IS 'a \ ''quoted'' note';
    , .{ .head = head, .columns = &.{a}, .constraints = &.{}, .indexes = &.{}, .triggers = &.{} });
}
