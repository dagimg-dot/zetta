//! SQLite from the vendored amalgamation. Schemas are attached databases.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Adapter = @import("../Adapter.zig");
const Diagnostic = @import("../Diagnostic.zig");
const types = @import("../types.zig");
const Pool = @import("../pool.zig").Pool;
const Conn = @import("Conn.zig");
const parse = @import("parse.zig");
const builder = @import("../builder.zig");
const row = @import("../row.zig");
const dialect = @import("dialect.zig").dialect;

const Sqlite = @This();

gpa: Allocator,
io: Io,
path: [:0]u8,
pool: Pool(Conn),
database: []const u8,
read_only: bool,

const schemas_sql = "select name from pragma_database_list order by seq";
/// `table_xinfo` lists generated columns too (hidden 2 and 3); hidden 1 is a virtual table's own.
const columns_sql =
    \\select name, type as type_name, "notnull" as not_null, pk as key_position, dflt_value as default_value,
    \\       hidden in (2, 3) as generated
    \\from pragma_table_xinfo(?1, ?2) where hidden <> 1
;

const ColumnRow = struct {
    name: []const u8,
    type_name: ?[]const u8,
    not_null: bool,
    /// From 1 for a column of the primary key, 0 for any other.
    key_position: u64,
    default_value: ?[]const u8,
    generated: bool,
};

const NameRow = struct { name: []const u8 };

pub const Target = struct {
    path: []const u8,
    uri: bool,
};

/// Opens one connection up front so a missing file fails at startup.
pub fn open(gpa: Allocator, io: Io, target: Target, options: types.OpenOptions, diag: *Diagnostic) types.Error!*Sqlite {
    const self = try gpa.create(Sqlite);
    errdefer gpa.destroy(self);
    const owned = try gpa.dupeZ(u8, target.path);
    errdefer gpa.free(owned);
    const config: Conn.Config = .{ .path = owned, .uri = target.uri, .read_only = options.read_only };
    const size = if (Conn.isMemory(config)) 1 else @max(options.pool_size, 1);

    self.* = .{
        .gpa = gpa,
        .io = io,
        .path = owned,
        .pool = try .init(gpa, io, config, size),
        .database = displayName(owned, target.uri),
        .read_only = options.read_only,
    };
    errdefer self.pool.deinit(gpa);
    const lease = try self.pool.acquire(diag);
    lease.release();
    return self;
}

fn displayName(path: []const u8, uri: bool) []const u8 {
    var name = path;
    if (uri) {
        name = name["file:".len..];
        if (std.mem.indexOfScalar(u8, name, '?')) |q| name = name[0..q];
    }
    return std.fs.path.basename(name);
}

pub fn adapter(self: *Sqlite) Adapter {
    return .{ .ptr = self, .vtable = &vtable };
}

const vtable: Adapter.VTable = .{
    .info = info,
    .catalog = catalog,
    .columns = columns,
    .detail = detail,
    .function = function,
    .functions = listFunctions,
    .count = count,
    .browse = browse,
    .query = query,
    .deinit = deinit,
};

fn from(ptr: *anyopaque) *Sqlite {
    return @ptrCast(@alignCast(ptr));
}

fn deinit(ptr: *anyopaque) void {
    const self = from(ptr);
    const gpa = self.gpa;
    self.pool.deinit(gpa);
    gpa.free(self.path);
    gpa.destroy(self);
}

fn info(ptr: *anyopaque) Adapter.Info {
    const self = from(ptr);
    return .{
        .name = .sqlite,
        .database = self.database,
        .read_only = self.read_only,
        .capabilities = .{ .schemas = true, .approx_rows = false },
        .dialect = &dialect,
    };
}

/// Runs one catalog query and reads its rows as `T`.
fn read(conn: *Conn, comptime T: type, arena: Allocator, text: [:0]const u8, params: []const []const u8, diag: *Diagnostic) types.Error![]T {
    return row.read(T, arena, try conn.runBound(arena, text, params, diag), diag);
}

fn catalog(ptr: *anyopaque, arena: Allocator, diag: *Diagnostic) types.Error!types.Catalog {
    const self = from(ptr);
    const lease = try self.pool.acquire(diag);
    defer lease.release();

    const names = try read(lease.conn, NameRow, arena, schemas_sql, &.{}, diag);
    const schemas = try arena.alloc(types.Schema, names.len);
    for (schemas, names) |*schema, s| {
        const text = try withSchema(arena,
            \\select name, type from {s}.sqlite_schema
            \\where type in ('table', 'view') and name not like 'sqlite\_%' escape '\'
            \\order by name
        , try builder.doubleQuoted(arena, s.name));
        const rows = try read(lease.conn, struct { name: []const u8, type: []const u8 }, arena, text, &.{}, diag);
        const tables = try arena.alloc(types.Table, rows.len);
        for (tables, rows) |*table, t| table.* = .{ .name = t.name, .kind = tableKind(t.type), .approx_rows = null };
        schema.* = .{ .name = s.name, .tables = tables };
    }
    return .{ .schemas = schemas };
}

fn tableKind(name: []const u8) types.TableKind {
    return if (std.mem.eql(u8, name, "view")) .view else .table;
}

fn columns(ptr: *anyopaque, arena: Allocator, table: types.TableRef, diag: *Diagnostic) types.Error![]const types.Column {
    const self = from(ptr);
    const lease = try self.pool.acquire(diag);
    defer lease.release();

    const rows = try read(lease.conn, ColumnRow, arena, columns_sql, &.{ table.table, table.schema }, diag);
    if (rows.len == 0) return notFound(table, diag);
    return columnsFrom(arena, rows);
}

fn columnsFrom(arena: Allocator, rows: []const ColumnRow) Allocator.Error![]types.Column {
    const out = try arena.alloc(types.Column, rows.len);
    for (out, rows) |*col, r| {
        col.* = .{
            .name = r.name,
            .type_name = try std.ascii.allocLowerString(arena, r.type_name orelse ""),
            .nullable = !r.not_null,
            .primary_key = r.key_position > 0,
            .default = r.default_value,
            .generated = r.generated,
        };
    }
    return out;
}

/// SQL cannot define a function in SQLite; the only ones are built in or registered from C.
/// SQLite names no parameters, so each shows as a placeholder. Any negative narg means variable.
const functions_sql =
    \\select distinct name, type as kind,
    \\       case when narg < 0 then '...' else substr('?, ?, ?, ?, ?, ?, ?, ?', 1, max(narg * 3 - 2, 0)) end as arguments,
    \\       narg
    \\from pragma_function_list
    \\where name glob '[a-zA-Z_]*'
    \\order by name, case when narg < 0 then 127 else narg end
;

fn listFunctions(ptr: *anyopaque, arena: Allocator, diag: *Diagnostic) types.Error![]const types.Function {
    const self = from(ptr);
    const lease = try self.pool.acquire(diag);
    defer lease.release();
    const rows = try read(lease.conn, struct { name: []const u8, kind: u8, arguments: []const u8 }, arena, functions_sql, &.{}, diag);
    const out = try arena.alloc(types.Function, rows.len);
    for (out, rows) |*f, r| {
        const kind: types.FunctionKind = switch (r.kind) {
            'a' => .aggregate,
            'w' => .window,
            else => .function,
        };
        f.* = .{ .name = r.name, .kind = kind, .arguments = r.arguments, .returns = null };
    }
    return out;
}

fn function(_: *anyopaque, _: Allocator, ref: types.FunctionRef, diag: *Diagnostic) types.Error!types.FunctionDetail {
    diag.print("no function named {s}.{s}: SQLite does not store functions", .{ ref.schema, ref.name });
    return error.NotFound;
}

fn notFound(table: types.TableRef, diag: *Diagnostic) types.Error {
    diag.print("no table named {s}.{s}", .{ table.schema, table.table });
    return error.NotFound;
}

/// `fmt` with the quoted schema spliced in once.
fn withSchema(arena: Allocator, comptime fmt: []const u8, quoted_schema: []const u8) Allocator.Error![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, fmt, .{quoted_schema}, 0);
}

/// A table or view by its stored names, or NotFound.
const Found = struct {
    schema: []const u8,
    /// `schema`, quoted.
    q: []const u8,
    name: []const u8,
    kind: types.TableKind,
    sql: ?[]const u8,
};

fn lookup(conn: *Conn, arena: Allocator, table: types.TableRef, diag: *Diagnostic) types.Error!Found {
    // An unknown schema would make `schema.sqlite_schema` an error instead of an empty result.
    const known = try read(conn, NameRow, arena, "select name from pragma_database_list where name = ?1 collate nocase", &.{table.schema}, diag);
    if (known.len == 0) return notFound(table, diag);
    const schema = known[0].name;
    const q = try builder.doubleQuoted(arena, schema);

    const heads = try read(conn, struct { name: []const u8, type: []const u8, sql: ?[]const u8 }, arena, try withSchema(arena,
        \\select name, type, sql from {s}.sqlite_schema
        \\where type in ('table', 'view') and name = ?1 collate nocase
    , q), &.{table.table}, diag);
    if (heads.len == 0) return notFound(table, diag);
    return .{ .schema = schema, .q = q, .name = heads[0].name, .kind = tableKind(heads[0].type), .sql = heads[0].sql };
}

fn count(ptr: *anyopaque, arena: Allocator, req: types.CountRequest, diag: *Diagnostic) types.Error!u64 {
    const self = from(ptr);
    const lease = try self.pool.acquire(diag);
    defer lease.release();
    const conn = lease.conn;
    const found = try lookup(conn, arena, req.table, diag);

    var stored = req;
    stored.table = .{ .schema = found.schema, .table = found.name };
    const stmt = try builder.countStatement(arena, stored, &dialect);
    const dqs = if (req.builder != null) conn.strictIdentifiers() else null;
    defer if (dqs) |was| conn.restoreDoubleQuotedStrings(was);
    const deadline: Conn.Deadline = .after(self.io, req.budget_ms);
    const res = conn.runBoundUntil(arena, stmt.text, stmt.params, &deadline, diag) catch |err| {
        if (err == error.Timeout) diag.print("counting took longer than the {d} ms budget", .{req.budget_ms});
        return err;
    };
    return builder.countFrom(res, diag);
}

fn detail(ptr: *anyopaque, arena: Allocator, table: types.TableRef, diag: *Diagnostic) types.Error!types.TableDetail {
    const self = from(ptr);
    const lease = try self.pool.acquire(diag);
    defer lease.release();
    const conn = lease.conn;

    const found = try lookup(conn, arena, table, diag);
    const schema = found.schema;
    const q = found.q;
    const name = found.name;
    const kind = found.kind;

    const column_rows = try read(conn, ColumnRow, arena, columns_sql, &.{ name, schema }, diag);
    const cols = try columnsFrom(arena, column_rows);
    if (found.sql) |text| {
        for (cols) |*col| col.allowed_values = try parse.allowedValues(arena, text, col.name, col.type_name.len > 0);
    }
    const pk = try primaryKey(arena, column_rows);

    const indexes = try readIndexes(conn, arena, name, schema, q, diag);
    const fks = try readForeignKeys(conn, arena, name, schema, diag);
    const refs = try readReferences(conn, arena, name, schema, q, pk, diag);
    const triggers = try readTriggers(conn, arena, name, q, diag);

    var ddl: std.ArrayList(u8) = .empty;
    try ddl.appendSlice(arena, found.sql orelse "");
    try ddl.append(arena, ';');
    for (indexes) |idx| if (idx.definition) |def| try ddl.print(arena, "\n\n{s};", .{def});
    for (triggers) |t| try ddl.print(arena, "\n\n{s};", .{t.definition});

    return .{
        .schema = schema,
        .name = name,
        .kind = kind,
        .approx_rows = null,
        .size_bytes = null,
        .comment = null,
        .columns = cols,
        .constraints = try constraintsFrom(arena, name, pk, indexes, fks),
        .indexes = indexes,
        .foreign_keys = fks,
        .referenced_by = refs,
        .triggers = triggers,
        .ddl = ddl.items,
    };
}

fn readTriggers(conn: *Conn, arena: Allocator, table: []const u8, q: []const u8, diag: *Diagnostic) types.Error![]types.Trigger {
    const rows = try read(conn, struct { name: []const u8, sql: ?[]const u8 }, arena, try withSchema(arena,
        \\select name, sql from {s}.sqlite_schema
        \\where type = 'trigger' and tbl_name = ?1 collate nocase order by name
    , q), &.{table}, diag);
    const out = try arena.alloc(types.Trigger, rows.len);
    for (out, rows) |*t, r| {
        const sql = r.sql orelse "";
        // SQLite parsed this text when it stored it, so a miss means a form the parser
        // does not know yet; the trigger is still listed with its definition.
        const h = parse.triggerHead(sql);
        t.* = .{
            .name = r.name,
            .timing = if (h) |x| x.timing else .before,
            .events = if (h) |x| try arena.dupe(types.TriggerEvent, &.{x.event}) else &.{},
            .level = .row,
            .function = null,
            .definition = sql,
            .enabled = true,
        };
    }
    return out;
}

/// Primary-key columns in key order.
fn primaryKey(arena: Allocator, cols: []const ColumnRow) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (1..cols.len + 1) |position| {
        for (cols) |col| if (col.key_position == position) try out.append(arena, col.name);
    }
    return out.items;
}

const IndexRow = struct {
    name: []const u8,
    is_unique: bool,
    /// `pk` for the primary key's, `u` for a UNIQUE clause's, `c` for CREATE INDEX.
    origin: []const u8,
    partial: bool,
    /// Null for an index SQLite made itself.
    sql: ?[]const u8,
};

fn readIndexes(conn: *Conn, arena: Allocator, table: []const u8, schema: []const u8, q: []const u8, diag: *Diagnostic) types.Error![]types.Index {
    const rows = try read(conn, IndexRow, arena, try withSchema(arena,
        \\select il.name, il."unique" as is_unique, il.origin, il.partial, m.sql
        \\from pragma_index_list(?1, ?2) il
        \\left join {s}.sqlite_schema m on m.type = 'index' and m.name = il.name
        \\order by il.origin = 'pk' desc, il.name
    , q), &.{ table, schema }, diag);
    const out = try arena.alloc(types.Index, rows.len);
    for (out, rows) |*idx, r| {
        // An expression has no name here, only in the index's SQL.
        const keys = try read(conn, struct { name: ?[]const u8 }, arena, "select name from pragma_index_info(?1, ?2) order by seqno", &.{ r.name, schema }, diag);
        const names = try arena.alloc([]const u8, keys.len);
        for (names, keys, 0..) |*n, key, k| {
            n.* = key.name orelse if (r.sql) |s| parse.indexKey(s, k) orelse "?" else "?";
        }
        idx.* = .{
            .name = r.name,
            .columns = names,
            .unique = r.is_unique,
            .primary = std.mem.eql(u8, r.origin, "pk"),
            .method = "btree",
            .predicate = if (r.sql != null and r.partial) parse.indexPredicate(r.sql.?) else null,
            .definition = r.sql,
            .size_bytes = null,
            .scans = null,
        };
    }
    return out;
}

/// One column pair of a foreign key. Keys of several columns take that many rows, side by side.
const ReferenceRow = struct {
    id: u64,
    /// The table at the other end.
    table_name: []const u8,
    column_name: []const u8,
    /// Null when the reference names no columns, which means the primary key.
    ref_column: ?[]const u8,
    on_update: []const u8,
    on_delete: []const u8,

    /// How many rows at the start of `rows` belong to its first key.
    fn keyLen(rows: []const ReferenceRow) usize {
        for (rows, 0..) |r, k| {
            if (r.id != rows[0].id or !std.mem.eql(u8, r.table_name, rows[0].table_name)) return k;
        }
        return rows.len;
    }

    fn columnNames(arena: Allocator, rows: []const ReferenceRow) Allocator.Error![]const []const u8 {
        const out = try arena.alloc([]const u8, rows.len);
        for (out, rows) |*name, r| name.* = r.column_name;
        return out;
    }

    fn refColumns(arena: Allocator, rows: []const ReferenceRow) Allocator.Error!?[]const []const u8 {
        const out = try arena.alloc([]const u8, rows.len);
        for (out, rows) |*name, r| name.* = r.ref_column orelse return null;
        return out;
    }
};

fn action(text: []const u8) types.FkAction {
    // SQLite spells these exactly as the API does; anything else is its default.
    return types.FkAction.parse(text) orelse .no_action;
}

fn readForeignKeys(conn: *Conn, arena: Allocator, table: []const u8, schema: []const u8, diag: *Diagnostic) types.Error![]types.ForeignKey {
    var rest: []const ReferenceRow = try read(conn, ReferenceRow, arena,
        \\select id, "table" as table_name, "from" as column_name, "to" as ref_column, on_update, on_delete
        \\from pragma_foreign_key_list(?1, ?2) order by id desc, seq
    , &.{ table, schema }, diag);
    var out: std.ArrayList(types.ForeignKey) = .empty;
    while (rest.len > 0) {
        const rows = rest[0..ReferenceRow.keyLen(rest)];
        rest = rest[rows.len..];
        const cols = try ReferenceRow.columnNames(arena, rows);
        try out.append(arena, .{
            .name = try constraintName(arena, table, cols, "fkey"),
            .columns = cols,
            .ref_schema = schema,
            .ref_table = rows[0].table_name,
            .ref_columns = try ReferenceRow.refColumns(arena, rows) orelse
                try primaryKey(arena, try read(conn, ColumnRow, arena, columns_sql, &.{ rows[0].table_name, schema }, diag)),
            .on_update = action(rows[0].on_update),
            .on_delete = action(rows[0].on_delete),
        });
    }
    return out.items;
}

fn readReferences(conn: *Conn, arena: Allocator, table: []const u8, schema: []const u8, q: []const u8, pk: []const []const u8, diag: *Diagnostic) types.Error![]types.Reference {
    var rest: []const ReferenceRow = try read(conn, ReferenceRow, arena, try withSchema(arena,
        \\select f.id, m.name as table_name, f."from" as column_name, f."to" as ref_column, f.on_update, f.on_delete
        \\from {s}.sqlite_schema m join pragma_foreign_key_list(m.name, ?2) f
        \\where m.type = 'table' and f."table" = ?1 collate nocase
        \\order by m.name, f.id desc, f.seq
    , q), &.{ table, schema }, diag);
    var out: std.ArrayList(types.Reference) = .empty;
    while (rest.len > 0) {
        const rows = rest[0..ReferenceRow.keyLen(rest)];
        rest = rest[rows.len..];
        const cols = try ReferenceRow.columnNames(arena, rows);
        try out.append(arena, .{
            .name = try constraintName(arena, rows[0].table_name, cols, "fkey"),
            .schema = schema,
            .table = rows[0].table_name,
            .columns = cols,
            .ref_columns = try ReferenceRow.refColumns(arena, rows) orelse pk,
            .on_update = action(rows[0].on_update),
            .on_delete = action(rows[0].on_delete),
        });
    }
    return out.items;
}

/// Postgres's default names (`orders_pkey`, `orders_email_key`, `orders_customer_id_fkey`),
/// since SQLite keeps no names for these.
fn constraintName(arena: Allocator, table: []const u8, cols: []const []const u8, suffix: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, table);
    for (cols) |col| try out.print(arena, "_{s}", .{col});
    try out.print(arena, "_{s}", .{suffix});
    return out.items;
}

fn columnList(arena: Allocator, cols: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cols, 0..) |col, k| {
        if (k > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, try Conn.quoteIfNeeded(arena, col));
    }
    return out.items;
}

/// SQLite has no catalog of CHECK constraints, so these come from the key, unique indexes and references.
fn constraintsFrom(arena: Allocator, table: []const u8, pk: []const []const u8, indexes: []const types.Index, fks: []const types.ForeignKey) Allocator.Error![]types.Constraint {
    var out: std.ArrayList(types.Constraint) = .empty;
    if (pk.len > 0) try out.append(arena, .{
        .name = try constraintName(arena, table, &.{}, "pkey"),
        .kind = .primary_key,
        .columns = pk,
        .definition = try std.fmt.allocPrint(arena, "PRIMARY KEY ({s})", .{try columnList(arena, pk)}),
    });
    for (indexes) |idx| {
        // Origin `u`: SQLite made this index for a UNIQUE clause, so it has no SQL of its own.
        if (!idx.unique or idx.primary or idx.definition != null) continue;
        try out.append(arena, .{
            .name = try constraintName(arena, table, idx.columns, "key"),
            .kind = .unique,
            .columns = idx.columns,
            .definition = try std.fmt.allocPrint(arena, "UNIQUE ({s})", .{try columnList(arena, idx.columns)}),
        });
    }
    for (fks) |fk| {
        var def: std.ArrayList(u8) = .empty;
        try def.print(arena, "FOREIGN KEY ({s}) REFERENCES {s}({s})", .{
            try columnList(arena, fk.columns),
            try Conn.quoteIfNeeded(arena, fk.ref_table),
            try columnList(arena, fk.ref_columns),
        });
        if (fk.on_update != .no_action) try def.print(arena, " ON UPDATE {s}", .{fk.on_update.text()});
        if (fk.on_delete != .no_action) try def.print(arena, " ON DELETE {s}", .{fk.on_delete.text()});
        try out.append(arena, .{ .name = fk.name, .kind = .foreign_key, .columns = fk.columns, .definition = def.items });
    }
    return out.items;
}

fn browse(ptr: *anyopaque, arena: Allocator, req: types.BrowseRequest, diag: *Diagnostic) types.Error!types.ResultSet {
    const self = from(ptr);
    const lease = try self.pool.acquire(diag);
    defer lease.release();
    defer lease.conn.endTransaction();
    var deadline: Conn.Deadline = undefined;
    if (req.budget_ms) |ms| {
        deadline = .after(self.io, ms);
        lease.conn.setDeadline(&deadline);
    }
    defer lease.conn.clearDeadline();
    return browseRows(lease.conn, arena, req, diag) catch |err| budgetError(err, req.budget_ms, diag);
}

fn browseRows(conn: *Conn, arena: Allocator, req: types.BrowseRequest, diag: *Diagnostic) types.Error!types.ResultSet {
    const stmt = try builder.browseStatement(arena, req, &dialect);
    const limits: types.Limits = .{ .max_rows = req.limit, .max_bytes = req.max_bytes };
    // Bound values need one prepared statement; a raw filter keeps running every statement as before.
    if (req.builder == null) return conn.runAll(arena, stmt.text, limits, diag);
    // The builder quotes every column, and a misspelt one must fail rather than compare as a string.
    const dqs = conn.strictIdentifiers();
    defer conn.restoreDoubleQuotedStrings(dqs);
    return conn.runBoundLimited(arena, stmt.text, stmt.params, limits, diag);
}

fn query(ptr: *anyopaque, arena: Allocator, text: []const u8, options: types.QueryOptions, diag: *Diagnostic) types.Error!types.ResultSet {
    const self = from(ptr);
    const lease = try self.pool.acquire(diag);
    defer lease.release();
    defer lease.conn.endTransaction();
    var deadline: Conn.Deadline = undefined;
    if (options.budget_ms) |ms| {
        deadline = .after(self.io, ms);
        lease.conn.setDeadline(&deadline);
    }
    defer lease.conn.clearDeadline();
    return lease.conn.runAll(arena, text, options.limits(), diag) catch |err| budgetError(err, options.budget_ms, diag);
}

/// SQLite only says "interrupted", so a timeout gets the budget it ran past.
fn budgetError(err: types.Error, budget_ms: ?u32, diag: *Diagnostic) types.Error {
    if (err == error.Timeout) if (budget_ms) |ms| diag.print("the statement ran past its {d} ms budget", .{ms});
    return err;
}

test "every spelling of an in-memory database keeps to one connection" {
    for ([_]Target{
        .{ .path = ":memory:", .uri = false },
        .{ .path = "file::memory:", .uri = true },
        .{ .path = "file:x?mode=memory", .uri = true },
        .{ .path = "file:x?cache=private&mode=memory", .uri = true },
    }) |target| {
        var diag: Diagnostic = .{};
        const self = try open(std.testing.allocator, std.testing.io, target, .{ .pool_size = 4 }, &diag);
        defer self.adapter().deinit();
        try std.testing.expectEqual(1, self.pool.conns.len);
    }
}

test "display name drops the directory and URI parameters" {
    try std.testing.expectEqualStrings("app.db", displayName("/srv/data/app.db", false));
    try std.testing.expectEqualStrings("conf", displayName("file:conf?mode=memory&cache=shared", true));
}
