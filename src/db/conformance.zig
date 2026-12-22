//! One behaviour suite for every adapter, as a list of named cases. Each case gets its own
//! connection and freshly seeded tables, so one failure neither hides nor causes another.
//! SQLite always runs in memory; Postgres runs when ZETTA_TEST_PG_URL is set, in throwaway schemas.

const std = @import("std");
const testing = std.testing;
const Adapter = @import("Adapter.zig");
const Diagnostic = @import("Diagnostic.zig");
const types = @import("types.zig");
const dsn = @import("dsn.zig");
const open = @import("open.zig").open;
const Builder = @import("builder.zig").Builder;

/// What one case works with.
const Fixture = struct {
    /// The connection string `adapter` came from.
    dsn_text: []const u8,
    adapter: Adapter,
    schema: []const u8,
    arena: std.mem.Allocator,
    diag: Diagnostic = .{},

    fn table(t: *const Fixture, name: []const u8) types.TableRef {
        return .{ .schema = t.schema, .table = name };
    }
};

const Case = struct {
    name: []const u8,
    check: *const fn (t: *Fixture) anyerror!void,
    /// The one adapter the case is about, or null for all of them.
    only: ?Adapter.Name = null,
};

/// Runs every case against the database `text` names and reports each one that fails.
fn runCases(text: []const u8) !void {
    var failures: usize = 0;
    for (cases) |case| {
        runCase(text, case) catch |err| {
            std.debug.print("\n[{s}] failed: {t}\n", .{ case.name, err });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            failures += 1;
        };
    }
    try testing.expectEqual(0, failures);
}

fn runCase(text: []const u8, case: Case) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: Fixture = .{ .dsn_text = text, .adapter = undefined, .schema = "main", .arena = arena };
    // One connection, so every request meets whatever the one before it left behind.
    t.adapter = open(testing.allocator, testing.io, try dsn.parse(arena, text), .{ .pool_size = 1 }, &t.diag) catch |err| {
        std.debug.print("connect failed: {s}\n", .{t.diag.message()});
        return err;
    };
    defer t.adapter.deinit();
    const name = t.adapter.info().name;
    if (case.only) |only| if (only != name) return;

    if (name == .postgres) {
        var rand: [4]u8 = undefined;
        testing.io.random(&rand);
        t.schema = try std.fmt.allocPrint(arena, "zetta_conformance_{x}", .{std.mem.readInt(u32, &rand, .little)});
        try exec(t.adapter, try std.fmt.allocPrint(arena, "create schema {s}", .{t.schema}));
    }
    defer if (name == .postgres) dropSchema(&t);
    try seed(&t);
    try case.check(&t);
}

fn dropSchema(t: *Fixture) void {
    const text = std.fmt.allocPrint(t.arena, "drop schema {s} cascade", .{t.schema}) catch return; // Out of memory has failed the case already.
    exec(t.adapter, text) catch |err| std.debug.print("could not drop {s}: {t}\n", .{ t.schema, err });
}

fn exec(a: Adapter, text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    _ = a.query(arena_state.allocator(), text, .{}, &diag) catch |err| {
        std.debug.print("setup failed: {s}\n{s}\n", .{ diag.message(), text });
        return err;
    };
}

fn seed(t: *const Fixture) !void {
    var buf: [4096]u8 = undefined;
    const s = t.schema;
    try exec(t.adapter, try std.fmt.bufPrint(&buf,
        \\create table {s}.items (id integer primary key, name text not null, note text default 'none');
        \\insert into {s}.items (id, name, note) values (1, 'alpha', null), (2, 'beta', 'b'), (3, 'gamma', 'g');
        \\create view {s}.item_names as select name from {s}.items;
        \\create table {s}."we""ird" (x integer);
    , .{ s, s, s, s, s }));

    // Foreign keys, index names and trigger bodies are where the dialects part ways.
    switch (t.adapter.info().name) {
        .sqlite => try exec(t.adapter, try std.fmt.bufPrint(&buf,
            \\create table {s}.parts (
            \\  id integer primary key,
            \\  item_id integer not null references items (id) on delete cascade,
            \\  code text not null unique,
            \\  qty integer not null default 0 check (qty >= 0),
            \\  updated text
            \\);
            \\create index {s}.parts_item on parts (item_id);
            \\create index {s}.parts_low on parts (qty) where qty < 10;
            \\create trigger {s}.parts_touch after update on parts for each row
            \\begin update parts set updated = 'now' where id = new.id; end;
        , .{ s, s, s, s })),
        .postgres => try exec(t.adapter, try std.fmt.bufPrint(&buf,
            \\create table {s}.parts (
            \\  id integer primary key,
            \\  item_id integer not null references {s}.items (id) on delete cascade,
            \\  code text not null unique,
            \\  qty integer not null default 0 check (qty >= 0),
            \\  updated text
            \\);
            \\create index parts_item on {s}.parts (item_id);
            \\create index parts_low on {s}.parts (qty) where qty < 10;
            \\create function {s}.parts_touch() returns trigger language plpgsql as $$ begin return null; end $$;
            \\create trigger parts_touch after update on {s}.parts for each row execute function {s}.parts_touch();
            \\create function {s}.add_one(x integer) returns integer language sql immutable strict as 'select x + 1';
            \\comment on function {s}.add_one(integer) is 'adds one';
            \\create function {s}.add_one(x text, y text default 'a') returns text language sql as 'select x || y';
            \\create procedure {s}.do_nothing() language sql as 'select 1';
            \\create aggregate {s}.total(integer) (sfunc = int4pl, stype = integer);
        , .{ s, s, s, s, s, s, s, s, s, s, s, s })),
    }
    try exec(t.adapter, try std.fmt.bufPrint(&buf,
        \\insert into {s}.parts (id, item_id, code, qty) values (1, 1, 'a%b', 5), (2, 1, 'axb', 20), (3, 2, 'c', 0);
    , .{s}));
}

fn findSchema(cat: types.Catalog, name: []const u8) ?types.Schema {
    for (cat.schemas) |schema| if (std.mem.eql(u8, schema.name, name)) return schema;
    return null;
}

fn findFunction(fns: []const types.Function, name: []const u8) ?types.Function {
    for (fns) |f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

fn findNamed(comptime T: type, items: []const T, name: []const u8) !T {
    for (items) |item| if (std.mem.eql(u8, item.name, name)) return item;
    std.debug.print("no {s} named {s}\n", .{ @typeName(T), name });
    return error.TestExpectedNamed;
}

fn expectNames(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expectEqualStrings(e, a);
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const cases = [_]Case{
    .{ .name = "catalog lists tables and views, sorted, with their kinds", .check = catalogKinds },
    .{ .name = "columns report the primary key, nullability and defaults", .check = columnBasics },
    .{ .name = "a computed column is listed and flagged, and an ordinary one beside it is not", .check = computedColumn },
    .{ .name = "an enum column lists its labels in their own order, through a domain too, and no other column does", .check = enumLabels },
    .{ .name = "a column whose CHECK is a list of values reports them, and one with any other CHECK does not", .check = checkLists },
    .{ .name = "columns of a missing table is NotFound with a message", .check = missingTableColumns },
    .{ .name = "browse applies filter, order, limit and offset", .check = browseBasics },
    .{ .name = "browse quotes identifiers instead of splicing them", .check = browseQuotes },
    .{ .name = "query returns NULL as null and names every column", .check = queryNulls },
    .{ .name = "query stops one row past max_rows, so its count is only a lower bound", .check = queryStopsEarly },
    .{ .name = "with exact_count, query truncates past max_rows but still counts every row", .check = queryExactCount },
    .{ .name = "several statements still run, and a result that fits is counted exactly", .check = queryScript },
    .{ .name = "stored cells stop at max_bytes, keeping the row that crossed it, and the rest are still counted", .check = queryMaxBytes },
    .{ .name = "browse keeps to max_bytes too", .check = browseMaxBytes },
    .{ .name = "without exact_count, a query stops once max_bytes is full instead of reading an endless rest", .check = queryStopsAtBytes },
    .{ .name = "a write reports the rows it changed", .check = writeCounts },
    .{ .name = "a write behind a comment or a WITH reports the rows it changed too", .check = writeCountsPastPrefix },
    .{ .name = "detail lists columns and the primary key", .check = detailColumns },
    .{ .name = "detail lists indexes, including a partial one and its predicate", .check = detailIndexes },
    .{ .name = "detail shows the outgoing foreign key and the incoming reference with CASCADE", .check = detailForeignKeys },
    .{ .name = "detail reads a trigger's timing, events and level", .check = detailTriggers },
    .{ .name = "catalog lists the database's own functions, overloads apart; SQLite can store none", .check = catalogFunctions },
    .{ .name = "functions lists what an expression can call by bare name, built-ins included, overloads adjacent", .check = callableFunctions },
    .{ .name = "function reads one overload by its arguments, and a missing one is not found", .check = functionOverloads },
    .{ .name = "detail DDL mentions the table, its index and its trigger", .check = detailDdl },
    .{ .name = "detail of a view has its kind and its definition", .check = detailView },
    .{ .name = "detail quotes the names it looks up", .check = detailQuotes },
    .{ .name = "detail of a missing table or schema is NotFound with a message", .check = detailMissing },
    .{ .name = "count gives every row of a table", .check = countAll },
    .{ .name = "count applies the filter", .check = countFilter },
    .{ .name = "count with a filter naming an unknown column is QueryFailed with the database's message", .check = countBadFilter },
    .{ .name = "count runs exactly one statement, whatever the filter holds", .check = countOneStatement },
    .{ .name = "count of a missing table is NotFound, not a query error", .check = countMissing },
    .{ .name = "count works on a view and on a name that needs quoting", .check = countView },
    .{ .name = "count past its budget is Timeout, and the connection still counts afterwards", .check = countBudget },
    .{ .name = "query and browse past their budget are Timeout, even while counting rows past max_rows, and a later statement without a budget is not cut short by the earlier one", .check = queryBudget },
    .{ .name = "a builder compares a number column with a bound value", .check = builderNumber },
    .{ .name = "a builder's contains matches % literally and ignores case", .check = builderContains },
    .{ .name = "a builder's in binds one value per item", .check = builderIn },
    .{ .name = "a builder joins with OR for any and AND for all, and sorts in priority order", .check = builderJoins },
    .{ .name = "a builder tests for null without a value", .check = builderNulls },
    .{ .name = "a builder value is only ever a value, so injected SQL matches nothing and changes nothing", .check = builderInjection },
    .{ .name = "a builder naming an unknown column is the database's own query error", .check = builderUnknownColumn },
    .{ .name = "a transaction left open ends with its request, rolled back, whether its SQL ran or failed", .check = openTransaction },
    .{ .name = "what one request sets on its session is gone for the next", .check = sessionReset, .only = .postgres },
    .{ .name = "a connection the server closed while it was idle is replaced, not handed out", .check = idleConnectionLost, .only = .postgres },
    .{ .name = "COPY FROM STDIN fails with the reason, as one statement or in a script, and the connection goes on", .check = copyFromStdin, .only = .postgres },
    .{ .name = "a bad statement is QueryFailed with the database's message", .check = badStatement },
};

fn catalogKinds(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const schema = findSchema(try a.catalog(arena, diag), t.schema) orelse return error.SchemaMissing;
    try testing.expectEqual(4, schema.tables.len);
    try testing.expectEqualStrings("item_names", schema.tables[0].name);
    try testing.expectEqual(types.TableKind.view, schema.tables[0].kind);
    try testing.expectEqualStrings("items", schema.tables[1].name);
    try testing.expectEqual(types.TableKind.table, schema.tables[1].kind);
    try testing.expectEqualStrings("parts", schema.tables[2].name);
    try testing.expectEqualStrings("we\"ird", schema.tables[3].name);
}

fn columnBasics(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const cols = try a.columns(arena, .{ .schema = t.schema, .table = "items" }, diag);
    try testing.expectEqual(3, cols.len);
    try testing.expect(cols[0].primary_key);
    try testing.expect(!cols[1].nullable);
    try testing.expect(cols[2].nullable);
    try testing.expect(std.mem.indexOf(u8, cols[2].default.?, "none") != null);
}

fn computedColumn(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    var buf: [256]u8 = undefined;
    try exec(a, try std.fmt.bufPrint(&buf, "create table {s}.calc (id integer primary key, n integer, twice integer generated always as (n * 2) stored)", .{t.schema}));
    const cols = try a.columns(arena, .{ .schema = t.schema, .table = "calc" }, diag);
    try testing.expectEqual(3, cols.len);
    try testing.expectEqualStrings("twice", cols[2].name);
    try testing.expect(cols[2].generated);
    try testing.expect(!cols[0].generated and !cols[1].generated);
    const d = try a.detail(arena, .{ .schema = t.schema, .table = "calc" }, diag);
    try testing.expect(d.columns[2].generated);
}

fn enumLabels(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    var buf: [512]u8 = undefined;
    const ref: types.TableRef = .{ .schema = t.schema, .table = "moods" };
    switch (a.info().name) {
        .sqlite => try exec(a, try std.fmt.bufPrint(&buf, "create table {s}.moods (id integer primary key, mood text)", .{t.schema})),
        .postgres => try exec(a, try std.fmt.bufPrint(&buf,
            \\create type {s}.mood as enum ('sad', 'it''s "ok"', 'happy');
            \\alter type {s}.mood add value 'meh' before 'happy';
            \\create domain {s}.some_mood as {s}.mood;
            \\create table {s}.moods (id integer primary key, mood {s}.mood, other {s}.some_mood, many {s}.mood[], few {s}.mood check (few in ('happy', 'sad')));
        , .{ t.schema, t.schema, t.schema, t.schema, t.schema, t.schema, t.schema, t.schema, t.schema })),
    }
    const cols = (try a.detail(arena, ref, diag)).columns;
    try testing.expect(cols[0].allowed_values == null);
    switch (a.info().name) {
        .sqlite => try testing.expect(cols[1].allowed_values == null),
        .postgres => {
            const labels: []const []const u8 = &.{ "sad", "it's \"ok\"", "meh", "happy" };
            try expectNames(labels, cols[1].allowed_values.?);
            try expectNames(labels, cols[2].allowed_values.?);
            try testing.expect(cols[3].allowed_values == null);
            // A CHECK narrows the enum, which keeps its own order.
            try expectNames(&.{ "sad", "happy" }, cols[4].allowed_values.?);
        },
    }
}

fn checkLists(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    var buf: [768]u8 = undefined;
    try exec(a, try std.fmt.bufPrint(&buf,
        \\create table {s}.tickets (
        \\  id integer primary key,
        \\  status text not null check (status in ('new', 'it''s open', 'done')),
        \\  code varchar(8) check (code in ('a', 'b')),
        \\  flag integer,
        \\  only_one text check (only_one in ('x')),
        \\  note text check (length(note) < 9),
        \\  either text check (either in ('x') or either like 'y%'),
        \\  "Od""d" text check ("Od""d" in ('p', 'q')),
        \\  twice text check (twice in ('a', 'b')) check (twice in ('b', 'c')),
        \\  constraint flags check (flag is null or flag in (0, 1, -1))
        \\)
    , .{t.schema}));
    const cols = (try a.detail(arena, .{ .schema = t.schema, .table = "tickets" }, diag)).columns;
    try testing.expect(cols[0].allowed_values == null);
    try expectNames(&.{ "new", "it's open", "done" }, cols[1].allowed_values.?);
    try expectNames(&.{ "a", "b" }, cols[2].allowed_values.?);
    try expectNames(&.{ "0", "1", "-1" }, cols[3].allowed_values.?);
    try expectNames(&.{"x"}, cols[4].allowed_values.?);
    try testing.expect(cols[5].allowed_values == null);
    try testing.expect(cols[6].allowed_values == null);
    try expectNames(&.{ "p", "q" }, cols[7].allowed_values.?);
    try expectNames(&.{"b"}, cols[8].allowed_values.?);
}

fn missingTableColumns(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    try testing.expectError(error.NotFound, a.columns(arena, .{ .schema = t.schema, .table = "nope" }, diag));
    try testing.expect(diag.message().len > 0);
}

fn browseBasics(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const res = try a.browse(arena, .{
        .table = .{ .schema = t.schema, .table = "items" },
        .filter = "id > 1",
        .order = "id desc",
        .limit = 1,
        .offset = 1,
    }, diag);
    try testing.expectEqual(1, res.rows.len);
    try testing.expectEqualStrings("2", res.rows[0][0].?);
    try testing.expectEqualStrings("beta", res.rows[0][1].?);
}

fn browseQuotes(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const res = try a.browse(arena, .{ .table = .{ .schema = t.schema, .table = "we\"ird" } }, diag);
    try testing.expectEqual(0, res.rows.len);
    try testing.expectEqualStrings("x", res.columns[0].name);
}

fn queryNulls(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    var buf: [256]u8 = undefined;
    const res = try a.query(arena, try std.fmt.bufPrint(&buf, "select id, note from {s}.items order by id", .{t.schema}), .{}, diag);
    try testing.expectEqual(3, res.row_count);
    try testing.expectEqualStrings("note", res.columns[1].name);
    try testing.expect(res.rows[0][1] == null);
    try testing.expectEqualStrings("SELECT 3", res.command);
}

fn queryStopsEarly(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    var buf: [256]u8 = undefined;
    const res = try a.query(arena, try std.fmt.bufPrint(&buf, "select * from {s}.items", .{t.schema}), .{ .max_rows = 1 }, diag);
    try testing.expectEqual(1, res.rows.len);
    try testing.expectEqual(2, res.row_count);
    try testing.expect(res.truncated and !res.row_count_exact);
    try testing.expectEqual(.rows, res.truncated_by);
}

fn queryExactCount(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    var buf: [256]u8 = undefined;
    const res = try a.query(arena, try std.fmt.bufPrint(&buf, "select * from {s}.items", .{t.schema}), .{ .max_rows = 1, .exact_count = true }, diag);
    try testing.expectEqual(1, res.rows.len);
    try testing.expectEqual(3, res.row_count);
    try testing.expect(res.truncated and res.row_count_exact);
}

fn queryScript(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    var buf: [256]u8 = undefined;
    const res = try a.query(arena, try std.fmt.bufPrint(&buf, "select 1; select * from {s}.items", .{t.schema}), .{ .max_rows = 5 }, diag);
    try testing.expectEqual(3, res.rows.len);
    try testing.expectEqual(3, res.row_count);
    try testing.expect(!res.truncated and res.row_count_exact);
}

fn queryMaxBytes(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const wide = switch (a.info().name) {
        .postgres => "select repeat('x', 1000) from generate_series(1, 4)",
        .sqlite => "select hex(zeroblob(500)) from (select 1 union all select 2 union all select 3 union all select 4)",
    };
    const res = try a.query(arena, wide, .{ .max_bytes = 1500, .exact_count = true }, diag);
    try testing.expectEqual(2, res.rows.len);
    try testing.expectEqual(4, res.row_count);
    try testing.expect(res.truncated and res.row_count_exact);
    try testing.expectEqual(.bytes, res.truncated_by);
}

fn browseMaxBytes(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const res = try a.browse(arena, .{ .table = .{ .schema = t.schema, .table = "items" }, .max_bytes = 1 }, diag);
    try testing.expectEqual(1, res.rows.len);
    try testing.expect(res.truncated);
    try testing.expectEqual(.bytes, res.truncated_by);
}

fn queryStopsAtBytes(t: *Fixture) !void {
    const wide = switch (t.adapter.info().name) {
        .postgres => "repeat('x', 1000)",
        .sqlite => "hex(zeroblob(500))",
    };
    const endless = try std.fmt.allocPrint(t.arena, "with recursive r(i) as (select 1 union all select i + 1 from r) select {s} from r", .{wide});
    const res = try t.adapter.query(t.arena, endless, .{ .max_bytes = 1500, .budget_ms = 5000 }, &t.diag);
    try testing.expectEqual(2, res.rows.len);
    try testing.expect(res.truncated and !res.row_count_exact);
    try testing.expectEqual(.bytes, res.truncated_by);
}

fn writeCounts(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    var buf: [256]u8 = undefined;
    const res = try a.query(arena, try std.fmt.bufPrint(&buf, "update {s}.items set note = 'x' where id < 3", .{t.schema}), .{}, diag);
    try testing.expectEqual(0, res.columns.len);
    try testing.expectEqual(2, res.row_count);
    try testing.expect(std.mem.startsWith(u8, res.command, "UPDATE"));
}

fn writeCountsPastPrefix(t: *Fixture) !void {
    const writes = [_][]const u8{
        "-- a note\nupdate {s}.items set note = 'x'",
        "/* a note */ update {s}.items set note = 'x'",
        "with wanted(id) as (select 1 union all select 2 union all select 3) update {s}.items set note = 'update' where id in (select id from wanted)",
    };
    for (writes) |template| {
        const res = try t.adapter.query(t.arena, try std.mem.replaceOwned(u8, t.arena, template, "{s}", t.schema), .{}, &t.diag);
        errdefer std.debug.print("{s}\n", .{template});
        try testing.expectEqual(3, res.row_count);
        try testing.expectEqualStrings("UPDATE 3", res.command);
    }
}

fn detailColumns(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const d = try a.detail(arena, parts, diag);
    try testing.expectEqualStrings(t.schema, d.schema);
    try testing.expectEqualStrings("parts", d.name);
    try testing.expectEqual(types.TableKind.table, d.kind);
    try testing.expectEqual(5, d.columns.len);
    try testing.expectEqualStrings("id", d.columns[0].name);
    try testing.expect(d.columns[0].primary_key);
    try testing.expect(!d.columns[3].nullable);
    try testing.expect(contains(d.columns[3].default.?, "0"));

    const pk = try findNamed(types.Constraint, d.constraints, "parts_pkey");
    try testing.expectEqual(types.ConstraintKind.primary_key, pk.kind);
    try expectNames(&.{"id"}, pk.columns);
    const unique = try findNamed(types.Constraint, d.constraints, "parts_code_key");
    try testing.expectEqual(types.ConstraintKind.unique, unique.kind);
    try expectNames(&.{"code"}, unique.columns);
    const fk = try findNamed(types.Constraint, d.constraints, "parts_item_id_fkey");
    try testing.expectEqual(types.ConstraintKind.foreign_key, fk.kind);
    try testing.expect(contains(fk.definition, "CASCADE"));
}

fn detailIndexes(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const d = try a.detail(arena, parts, diag);
    const plain = try findNamed(types.Index, d.indexes, "parts_item");
    try expectNames(&.{"item_id"}, plain.columns);
    try testing.expect(!plain.unique);
    try testing.expect(!plain.primary);
    try testing.expect(plain.predicate == null);
    try testing.expect(contains(plain.definition.?, "parts_item"));

    const partial = try findNamed(types.Index, d.indexes, "parts_low");
    try expectNames(&.{"qty"}, partial.columns);
    try testing.expect(contains(partial.predicate.?, "qty < 10"));

    const unique = for (d.indexes) |idx| {
        if (idx.unique and !idx.primary) break idx;
    } else return error.TestExpectedUniqueIndex;
    try expectNames(&.{"code"}, unique.columns);
}

fn detailForeignKeys(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const d = try a.detail(arena, parts, diag);
    try testing.expectEqual(1, d.foreign_keys.len);
    const fk = d.foreign_keys[0];
    try testing.expectEqualStrings("parts_item_id_fkey", fk.name);
    try expectNames(&.{"item_id"}, fk.columns);
    try testing.expectEqualStrings(t.schema, fk.ref_schema);
    try testing.expectEqualStrings("items", fk.ref_table);
    try expectNames(&.{"id"}, fk.ref_columns);
    try testing.expectEqual(types.FkAction.cascade, fk.on_delete);
    try testing.expectEqual(types.FkAction.no_action, fk.on_update);

    const items = try a.detail(arena, .{ .schema = t.schema, .table = "items" }, diag);
    try testing.expectEqual(1, items.referenced_by.len);
    const ref = items.referenced_by[0];
    try testing.expectEqualStrings("parts_item_id_fkey", ref.name);
    try testing.expectEqualStrings(t.schema, ref.schema);
    try testing.expectEqualStrings("parts", ref.table);
    try expectNames(&.{"item_id"}, ref.columns);
    try expectNames(&.{"id"}, ref.ref_columns);
    try testing.expectEqual(types.FkAction.cascade, ref.on_delete);
}

fn detailTriggers(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const d = try a.detail(arena, parts, diag);
    try testing.expectEqual(1, d.triggers.len);
    const trigger = d.triggers[0];
    try testing.expectEqualStrings("parts_touch", trigger.name);
    try testing.expectEqual(types.TriggerTiming.after, trigger.timing);
    try testing.expectEqualSlices(types.TriggerEvent, &.{.update}, trigger.events);
    try testing.expectEqual(types.TriggerLevel.row, trigger.level);
    try testing.expect(trigger.enabled);
    try testing.expect(contains(trigger.definition, "parts_touch"));
}

fn catalogFunctions(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const schema = findSchema(try a.catalog(arena, diag), t.schema) orelse return error.SchemaMissing;
    switch (a.info().name) {
        .sqlite => try testing.expectEqual(0, schema.functions.len),
        .postgres => {
            try testing.expectEqual(5, schema.functions.len);
            const fns = schema.functions;
            try testing.expectEqualStrings("add_one", fns[0].name);
            try testing.expectEqualStrings("x integer", fns[0].arguments);
            try testing.expectEqualStrings("integer", fns[0].returns.?);
            try testing.expectEqualStrings("add_one", fns[1].name);
            try testing.expectEqualStrings("x text, y text", fns[1].arguments);
            try testing.expectEqualStrings("do_nothing", fns[2].name);
            try testing.expectEqual(types.FunctionKind.procedure, fns[2].kind);
            try testing.expectEqual(null, fns[2].returns);
            try testing.expectEqualStrings("trigger", fns[3].returns.?);
            try testing.expectEqual(types.FunctionKind.aggregate, fns[4].kind);
        },
    }
}

fn callableFunctions(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const fns = try a.functions(arena, diag);
    const count_fn = findFunction(fns, "count") orelse return error.FunctionMissing;
    try testing.expect(count_fn.kind != .function);
    try testing.expectEqual(types.FunctionKind.function, (findFunction(fns, "lower") orelse return error.FunctionMissing).kind);
    try testing.expectEqual(types.FunctionKind.window, (findFunction(fns, "row_number") orelse return error.FunctionMissing).kind);
    try testing.expect(findFunction(fns, "coalesce") != null);
    for (fns[0 .. fns.len - 1], fns[1..]) |before, after| {
        try testing.expect(std.mem.order(u8, before.name, after.name) != .gt);
    }
    for (fns) |fun| try testing.expect(fun.kind != .procedure);
    if (a.info().name == .sqlite) {
        var variadic_max = false;
        for (fns) |fun| variadic_max = variadic_max or (std.mem.eql(u8, fun.name, "max") and std.mem.eql(u8, fun.arguments, "..."));
        try testing.expect(variadic_max);
    }
    if (a.info().name == .postgres) {
        try testing.expect(findFunction(fns, "int4pl") == null);
        try testing.expect(findFunction(fns, "boolin") == null);
        try testing.expect(findFunction(fns, "hashint4") == null);
        try testing.expect(findFunction(fns, "array_append") != null);
    }
}

fn functionOverloads(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const missing: types.FunctionRef = .{ .schema = t.schema, .name = "no_such_function", .arguments = "" };
    try testing.expectError(error.NotFound, a.function(arena, missing, diag));
    if (a.info().name == .postgres) {
        const one = try a.function(arena, .{ .schema = t.schema, .name = "add_one", .arguments = "x integer" }, diag);
        try testing.expectEqualStrings("sql", one.language);
        try testing.expectEqual(types.Volatility.immutable, one.volatility);
        try testing.expect(one.strict);
        try testing.expect(!one.security_definer);
        try testing.expectEqualStrings("adds one", one.comment.?);
        try testing.expect(contains(one.definition.?, "x + 1"));
        try testing.expect(contains(one.call.?, "add_one(/* x integer */)"));

        const other = try a.function(arena, .{ .schema = t.schema, .name = "add_one", .arguments = "x text, y text" }, diag);
        try testing.expect(contains(other.signature, "DEFAULT"));
        try testing.expectEqualStrings("text", other.returns.?);

        const proc = try a.function(arena, .{ .schema = t.schema, .name = "do_nothing", .arguments = "" }, diag);
        try testing.expect(std.mem.startsWith(u8, proc.call.?, "call "));

        const aggregate = try a.function(arena, .{ .schema = t.schema, .name = "total", .arguments = "integer" }, diag);
        try testing.expectEqual(null, aggregate.definition);

        const on_trigger = try a.function(arena, .{ .schema = t.schema, .name = "parts_touch", .arguments = "" }, diag);
        try testing.expectEqual(null, on_trigger.call);
    }
}

fn detailDdl(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const d = try a.detail(arena, parts, diag);
    try testing.expect(contains(d.ddl, "parts"));
    try testing.expect(contains(d.ddl, "parts_low"));
    try testing.expect(contains(d.ddl, "parts_touch"));
    try testing.expect(std.mem.endsWith(u8, d.ddl, ";"));
}

fn detailView(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const d = try a.detail(arena, .{ .schema = t.schema, .table = "item_names" }, diag);
    try testing.expectEqual(types.TableKind.view, d.kind);
    try testing.expect(d.size_bytes == null);
    try testing.expectEqual(1, d.columns.len);
    try testing.expect(contains(d.ddl, "item_names"));
}

fn detailQuotes(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const d = try a.detail(arena, .{ .schema = t.schema, .table = "we\"ird" }, diag);
    try testing.expectEqualStrings("we\"ird", d.name);
    try testing.expectEqual(1, d.columns.len);
}

fn detailMissing(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    try testing.expectError(error.NotFound, a.detail(arena, .{ .schema = t.schema, .table = "nope" }, diag));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "no table named {s}.nope", .{t.schema}), diag.message());
    try testing.expectError(error.NotFound, a.detail(arena, .{ .schema = "no_such_schema", .table = "parts" }, diag));
}

fn countAll(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    try testing.expectEqual(3, try a.count(arena, .{ .table = .{ .schema = t.schema, .table = "items" } }, diag));
    try testing.expectEqual(3, try a.count(arena, .{ .table = parts }, diag));
}

fn countFilter(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    try testing.expectEqual(2, try a.count(arena, .{ .table = parts, .filter = "qty < 10" }, diag));
    try testing.expectEqual(3, try a.count(arena, .{ .table = parts, .filter = "" }, diag));
    try testing.expectEqual(0, try a.count(arena, .{ .table = parts, .filter = "qty > 100 -- a trailing comment" }, diag));
}

fn countBadFilter(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    try testing.expectError(error.QueryFailed, a.count(arena, .{ .table = parts, .filter = "nonesuch = 1" }, diag));
    try testing.expect(contains(diag.message(), "nonesuch"));
}

fn countOneStatement(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    try testing.expectError(error.QueryFailed, a.count(arena, .{ .table = parts, .filter = "1 = 1); delete from parts where (1 = 1" }, diag));
    try testing.expectEqual(3, try a.count(arena, .{ .table = parts }, diag));
}

fn countMissing(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    try testing.expectError(error.NotFound, a.count(arena, .{ .table = .{ .schema = t.schema, .table = "nope" } }, diag));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "no table named {s}.nope", .{t.schema}), diag.message());
    try testing.expectError(error.NotFound, a.count(arena, .{ .table = .{ .schema = "no_such_schema", .table = "items" } }, diag));
}

fn countView(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    try testing.expectEqual(3, try a.count(arena, .{ .table = .{ .schema = t.schema, .table = "item_names" } }, diag));
    try testing.expectEqual(0, try a.count(arena, .{ .table = .{ .schema = t.schema, .table = "we\"ird" } }, diag));
}

fn countBudget(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    // Each filter takes seconds per row, so a budget of a few milliseconds always runs out.
    const slow = switch (a.info().name) {
        .postgres => "(select true from pg_sleep(2))",
        .sqlite => "(with recursive r(i) as (select 1 union all select i + 1 from r where i < 100000000) select count(*) from r) > 0",
    };
    try testing.expectError(error.Timeout, a.count(arena, .{ .table = parts, .filter = slow, .budget_ms = 20 }, diag));
    try testing.expect(contains(diag.message(), "20 ms"));
    try testing.expectEqual(3, try a.count(arena, .{ .table = parts }, diag));
}

fn queryBudget(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const many = "with recursive r(i) as (select 1 union all select i + 1 from r where i < 100000000) select i from r";
    try testing.expectError(error.Timeout, a.query(arena, many, .{ .max_rows = 10, .exact_count = true, .budget_ms = 20 }, diag));
    try testing.expect(contains(diag.message(), "20 ms"));
    const slow = switch (a.info().name) {
        .postgres => "(select true from pg_sleep(2))",
        .sqlite => "(with recursive r(i) as (select 1 union all select i + 1 from r where i < 100000000) select count(*) from r) > 0",
    };
    try testing.expectError(error.Timeout, a.browse(arena, .{ .table = parts, .filter = slow, .budget_ms = 20 }, diag));
    try testing.expect(contains(diag.message(), "20 ms"));

    const longer = switch (a.info().name) {
        .postgres => "select pg_sleep(0.1) is not null",
        .sqlite => "with recursive r(i) as (select 1 union all select i + 1 from r where i < 300000) select count(*) > 0 from r",
    };
    _ = try a.query(arena, "select 1", .{ .budget_ms = 20 }, diag);
    const res = try a.query(arena, longer, .{}, diag);
    try testing.expectEqual(1, res.rows.len);
    try testing.expectEqual(3, (try a.browse(arena, .{ .table = parts, .budget_ms = 5000 }, diag)).rows.len);
}

fn builderNumber(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const b: Builder = .{ .filters = &.{.{ .column = "qty", .op = .eq, .value = "20" }} };
    try testing.expectEqual(1, try a.count(arena, .{ .table = parts, .builder = b }, diag));
    const res = try a.browse(arena, .{ .table = parts, .builder = b }, diag);
    try testing.expectEqual(1, res.rows.len);
    try testing.expectEqualStrings("2", res.rows[0][0].?);
}

fn builderContains(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const b: Builder = .{ .filters = &.{.{ .column = "code", .op = .contains, .value = "A%B" }} };
    try testing.expectEqual(1, try a.count(arena, .{ .table = parts, .builder = b }, diag));
    const res = try a.browse(arena, .{ .table = parts, .builder = b }, diag);
    try testing.expectEqual(1, res.rows.len);
    try testing.expectEqualStrings("a%b", res.rows[0][2].?);
}

fn builderIn(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const b: Builder = .{ .filters = &.{.{ .column = "code", .op = .in, .value = "c, axb, ," }} };
    try testing.expectEqual(2, try a.count(arena, .{ .table = parts, .builder = b }, diag));
    const nums: Builder = .{ .filters = &.{.{ .column = "qty", .op = .in, .value = "0,5" }} };
    try testing.expectEqual(2, try a.count(arena, .{ .table = parts, .builder = nums }, diag));
}

fn builderJoins(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const either: Builder = .{ .match = .any, .filters = &.{
        .{ .column = "qty", .op = .lt, .value = "1" },
        .{ .column = "code", .op = .eq, .value = "a%b" },
    } };
    try testing.expectEqual(2, try a.count(arena, .{ .table = parts, .builder = either }, diag));
    const both: Builder = .{
        .filters = &.{
            .{ .column = "qty", .op = .gte, .value = "5" },
            .{ .column = "item_id", .op = .eq, .value = "1" },
            .{ .column = "code", .op = .eq, .value = "" },
        },
        .sorts = &.{ .{ .column = "item_id" }, .{ .column = "qty", .desc = true } },
    };
    try testing.expectEqual(2, try a.count(arena, .{ .table = parts, .builder = both }, diag));
    const res = try a.browse(arena, .{ .table = parts, .builder = both }, diag);
    try testing.expectEqual(2, res.rows.len);
    try testing.expectEqualStrings("2", res.rows[0][0].?);
    try testing.expectEqualStrings("1", res.rows[1][0].?);
}

fn builderNulls(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const nulls: Builder = .{ .filters = &.{.{ .column = "updated", .op = .is_null }} };
    try testing.expectEqual(3, try a.count(arena, .{ .table = parts, .builder = nulls }, diag));
    const set: Builder = .{ .filters = &.{.{ .column = "updated", .op = .not_null }} };
    try testing.expectEqual(0, try a.count(arena, .{ .table = parts, .builder = set }, diag));
}

fn builderInjection(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const b: Builder = .{ .filters = &.{.{ .column = "code", .op = .eq, .value = "x' or 1=1 --" }} };
    try testing.expectEqual(0, try a.count(arena, .{ .table = parts, .builder = b }, diag));
    const res = try a.browse(arena, .{ .table = parts, .builder = b }, diag);
    try testing.expectEqual(0, res.rows.len);
    const drop: Builder = .{ .filters = &.{.{ .column = "code", .op = .contains, .value = "'); delete from parts; --" }} };
    try testing.expectEqual(0, try a.count(arena, .{ .table = parts, .builder = drop }, diag));
    try testing.expectEqual(3, try a.count(arena, .{ .table = parts }, diag));
}

fn builderUnknownColumn(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const parts = t.table("parts");
    const b: Builder = .{ .filters = &.{.{ .column = "nonesuch", .op = .eq, .value = "1" }} };
    try testing.expectError(error.QueryFailed, a.count(arena, .{ .table = parts, .builder = b }, diag));
    try testing.expect(contains(diag.message(), "nonesuch"));
    try testing.expectError(error.QueryFailed, a.browse(arena, .{ .table = parts, .builder = b }, diag));
}

fn openTransaction(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const s = t.schema;
    _ = try a.query(arena, try std.fmt.allocPrint(arena, "begin; update {s}.items set name = 'open' where id = 1", .{s}), .{}, diag);
    try testing.expectError(error.QueryFailed, a.query(arena, try std.fmt.allocPrint(arena, "begin; update {s}.items set name = 'failed' where id = 2; selec", .{s}), .{}, diag));
    const res = try a.query(arena, try std.fmt.allocPrint(arena, "select name from {s}.items where id in (1, 2) order by id", .{s}), .{}, diag);
    try testing.expectEqualStrings("alpha", res.rows[0][0].?);
    try testing.expectEqualStrings("beta", res.rows[1][0].?);
    // and the connection takes a new one
    _ = try a.query(arena, "begin; commit", .{}, diag);
}

fn sessionReset(t: *Fixture) !void {
    const probe = "select current_user = session_user, current_setting('search_path'), current_setting('statement_timeout'), to_regclass('pg_temp.scratch') is null";
    const before = (try t.adapter.query(t.arena, probe, .{}, &t.diag)).rows[0];
    for ([_][]const u8{
        "set role pg_monitor",
        "set session authorization pg_monitor",
        "set search_path to pg_catalog",
        "set statement_timeout = 1234",
        "create temp table scratch (x integer)",
    }) |text| {
        _ = try t.adapter.query(t.arena, text, .{}, &t.diag);
        const after = (try t.adapter.query(t.arena, probe, .{}, &t.diag)).rows[0];
        errdefer std.debug.print("after {s}\n", .{text});
        for (before, after) |want, got| try testing.expectEqualStrings(want.?, got.?);
    }
    // A raw filter is the caller's SQL as well.
    const items = t.table("items");
    _ = try t.adapter.browse(t.arena, .{ .table = items, .filter = "set_config('role', 'pg_monitor', false) is not null" }, &t.diag);
    try testing.expectEqual(3, (try t.adapter.browse(t.arena, .{ .table = items }, &t.diag)).rows.len);
    _ = try t.adapter.count(t.arena, .{ .table = items, .filter = "set_config('role', 'pg_monitor', false) is not null" }, &t.diag);
    try testing.expectEqual(3, try t.adapter.count(t.arena, .{ .table = items }, &t.diag));
}

fn idleConnectionLost(t: *Fixture) !void {
    const pid = (try t.adapter.query(t.arena, "select pg_backend_pid()", .{}, &t.diag)).rows[0][0].?;
    const other = try open(testing.allocator, testing.io, try dsn.parse(t.arena, t.dsn_text), .{ .pool_size = 1 }, &t.diag);
    defer other.deinit();
    // The second argument waits for the backend to be gone, so the next request cannot win a race with it.
    try exec(other, try std.fmt.allocPrint(t.arena, "select pg_terminate_backend({s}, 5000)", .{pid}));
    const again = (try t.adapter.query(t.arena, "select pg_backend_pid()", .{}, &t.diag)).rows[0][0].?;
    try testing.expect(!std.mem.eql(u8, pid, again));
}

fn copyFromStdin(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    const copy = try std.fmt.allocPrint(arena, "copy {s}.items (name) from stdin", .{t.schema});
    for ([_]types.QueryOptions{ .{}, .{ .exact_count = true } }) |options| {
        try testing.expectError(error.QueryFailed, a.query(arena, copy, options, diag));
        try testing.expect(contains(diag.message(), "COPY FROM STDIN"));
        const res = try a.query(arena, "select 1", options, diag);
        try testing.expectEqualStrings("1", res.rows[0][0].?);
    }
}

fn badStatement(t: *Fixture) !void {
    const a = t.adapter;
    const arena = t.arena;
    const diag = &t.diag;
    try testing.expectError(error.QueryFailed, a.query(arena, "selec 1", .{}, diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "selec") != null or diag.message().len > 0);
}

test "sqlite passes the adapter suite" {
    try runCases(":memory:");
}

test "sqlite read-only mode rejects writes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};

    // An empty file is a valid empty database, and zetta never creates one itself.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "ro.db", .{});
    file.close(testing.io);
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/ro.db", .{tmp.sub_path});

    {
        const rw = try open(testing.allocator, testing.io, try dsn.parse(arena, path), .{}, &diag);
        defer rw.deinit();
        try exec(rw, "create table t (x integer); insert into t values (1);");
    }

    const ro = try open(testing.allocator, testing.io, try dsn.parse(arena, path), .{ .read_only = true }, &diag);
    defer ro.deinit();
    try testing.expect(ro.info().read_only);
    const res = try ro.query(arena, "select x from t", .{}, &diag);
    try testing.expectEqual(1, res.row_count);
    try testing.expectError(error.ReadOnly, ro.query(arena, "insert into t values (2)", .{}, &diag));

    // SQL can switch query_only off, but still cannot write a new file or open another database.
    const copy = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/copy.db", .{tmp.sub_path});
    try testing.expectError(error.QueryFailed, ro.query(arena, try std.fmt.allocPrint(arena, "pragma query_only = 0; vacuum into '{s}'", .{copy}), .{}, &diag));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "copy.db", .{}));
    try testing.expectError(error.QueryFailed, ro.query(arena, try std.fmt.allocPrint(arena, "attach '{s}' as other", .{path}), .{}, &diag));
}

test "sqlite refuses to create a missing file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    const target = try dsn.parse(arena_state.allocator(), "/nonexistent/zetta/missing.db");
    try testing.expectError(error.ConnectFailed, open(testing.allocator, testing.io, target, .{}, &diag));
    try testing.expectEqualStrings("unable to open database file", diag.message());
}

test "postgres read-only mode cannot be switched off from SQL" {
    const url = testing.environ.getPosix("ZETTA_TEST_PG_URL") orelse return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const target = try dsn.parse(arena, url);
    const rw = try open(testing.allocator, testing.io, target, .{}, &diag);
    defer rw.deinit();
    // One connection, so every request below reuses whatever the one before it left behind.
    const ro = try open(testing.allocator, testing.io, target, .{ .read_only = true, .pool_size = 1 }, &diag);
    defer ro.deinit();

    var rand: [4]u8 = undefined;
    testing.io.random(&rand);
    const t = try std.fmt.allocPrint(arena, "zetta_ro_{x}", .{std.mem.readInt(u32, &rand, .little)});
    try exec(rw, try std.fmt.allocPrint(arena, "create table {s} (x integer)", .{t}));
    defer exec(rw, std.fmt.allocPrint(arena, "drop table {s}", .{t}) catch unreachable) catch {}; // Only a leftover table is at stake, under a random name.
    const insert = try std.fmt.allocPrint(arena, "insert into {s} values (1)", .{t});

    const attempts = [_][]const u8{
        try std.fmt.allocPrint(arena, "begin read write; {s}; commit", .{insert}),
        try std.fmt.allocPrint(arena, "set default_transaction_read_only = off; {s}", .{insert}),
        try std.fmt.allocPrint(arena, "do $$ begin perform set_config('default_transaction_read_only', 'off', false); commit; {s}; end $$", .{insert}),
        try std.fmt.allocPrint(arena, "/* hidden */ ; call nothing_{s}()", .{t}),
        // Postgres ends a line comment at a carriage return too.
        try std.fmt.allocPrint(arena, "--\rdo $$ begin perform set_config('default_transaction_read_only', 'off', false); commit; {s}; end $$", .{insert}),
    };
    for (attempts) |sql| {
        if (ro.query(arena, sql, .{}, &diag)) |_| {
            std.debug.print("ran in read-only mode: {s}\n", .{sql});
            return error.TestUnexpectedResult;
        } else |_| {}
    }

    // A setting changed by one request is gone by the next, even through set_config().
    _ = try ro.query(arena, "set default_transaction_read_only = off", .{}, &diag);
    try testing.expectError(error.ReadOnly, ro.query(arena, insert, .{}, &diag));
    _ = try ro.query(arena, "select set_config('default_transaction_read_only', 'off', false)", .{}, &diag);
    try testing.expectError(error.ReadOnly, ro.query(arena, insert, .{}, &diag));
    _ = try ro.query(arena, "set session characteristics as transaction read write", .{}, &diag);
    try testing.expectError(error.ReadOnly, ro.query(arena, insert, .{}, &diag));
    const via_filter = "set_config('default_transaction_read_only', 'off', false) is not null";
    _ = try ro.count(arena, .{ .table = .{ .schema = "public", .table = t }, .filter = via_filter }, &diag);
    try testing.expectError(error.ReadOnly, ro.query(arena, insert, .{}, &diag));

    const res = try rw.query(arena, try std.fmt.allocPrint(arena, "select count(*) from {s}", .{t}), .{}, &diag);
    try testing.expectEqualStrings("0", res.rows[0][0].?);
}

test "postgres passes the adapter suite" {
    try runCases(testing.environ.getPosix("ZETTA_TEST_PG_URL") orelse return error.SkipZigTest);
}
