//! Postgres over the native wire protocol, behind a small connection pool.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Adapter = @import("../Adapter.zig");
const Diagnostic = @import("../Diagnostic.zig");
const types = @import("../types.zig");
const Pool = @import("../pool.zig").Pool;
const Conn = @import("Conn.zig");
const conninfo = @import("conninfo.zig");
const settings_mod = @import("settings.zig");
const sql = @import("sql.zig");
const check = @import("check.zig");
const row = @import("../row.zig");
const builder = @import("../builder.zig");
const statement = @import("../statement.zig");
const dialect = @import("dialect.zig").dialect;

const Postgres = @This();

gpa: Allocator,
arena_state: std.heap.ArenaAllocator,
settings: settings_mod.Settings,
roots: Conn.Roots = .{},
pool: Pool(PooledConn),
read_only: bool,

/// The pool hands out values; a Conn is already a pointer to its heap state.
const PooledConn = struct {
    conn: Conn,

    pub const Config = Conn.Config;

    pub fn connect(config: Config, diag: *Diagnostic) types.Error!PooledConn {
        return .{ .conn = try Conn.connect(config, diag) };
    }

    pub fn close(self: *PooledConn) void {
        self.conn.close();
    }

    pub fn healthy(self: *PooledConn) bool {
        return self.conn.healthy();
    }

    pub fn alive(self: *PooledConn) bool {
        return self.conn.alive();
    }
};

/// Connects once up front so a bad DSN fails at startup, not on first use.
pub fn open(gpa: Allocator, io: Io, text: []const u8, options: types.OpenOptions, diag: *Diagnostic) types.Error!*Postgres {
    const self = try gpa.create(Postgres);
    errdefer gpa.destroy(self);
    self.* = .{
        .gpa = gpa,
        .arena_state = .init(gpa),
        .settings = undefined,
        .pool = undefined,
        .read_only = options.read_only,
    };
    errdefer self.arena_state.deinit();
    const arena = self.arena_state.allocator();

    var parse_err: conninfo.ErrorText = .{};
    const cfg = conninfo.parse(arena, text, &parse_err) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConnInfo => {
            diag.set(parse_err.message());
            return error.ConnectFailed;
        },
    };
    self.settings = settings_mod.resolve(arena, io, cfg, options.env, options.read_only, diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSettings => return error.ConnectFailed,
    };

    self.pool = try .init(gpa, io, .{ .gpa = gpa, .io = io, .settings = &self.settings, .roots = &self.roots }, @max(options.pool_size, 1));
    errdefer self.pool.deinit(gpa);
    errdefer self.roots.deinit(gpa);

    const lease = try self.pool.acquire(diag);
    lease.release();
    return self;
}

pub fn adapter(self: *Postgres) Adapter {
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

fn from(ptr: *anyopaque) *Postgres {
    return @ptrCast(@alignCast(ptr));
}

fn deinit(ptr: *anyopaque) void {
    const self = from(ptr);
    const gpa = self.gpa;
    self.pool.deinit(gpa);
    self.roots.deinit(gpa);
    self.arena_state.deinit();
    gpa.destroy(self);
}

fn info(ptr: *anyopaque) Adapter.Info {
    const self = from(ptr);
    return .{
        .name = .postgres,
        .database = self.settings.dbname,
        .read_only = self.read_only,
        .capabilities = .{ .schemas = true, .approx_rows = true },
        .dialect = &dialect,
    };
}

/// Runs one catalog query and reads its rows as `T`.
fn read(self: *Postgres, comptime T: type, arena: Allocator, text: []const u8, params: ?[]const Conn.Param, diag: *Diagnostic) types.Error![]T {
    const lease = try self.pool.acquire(diag);
    defer lease.release();
    return readOn(&lease.conn.conn, T, arena, text, params, diag);
}

/// As `read`, on a connection already leased.
fn readOn(conn: *Conn, comptime T: type, arena: Allocator, text: []const u8, params: ?[]const Conn.Param, diag: *Diagnostic) types.Error![]T {
    return row.read(T, arena, try conn.run(arena, text, params, std.math.maxInt(usize), diag), diag);
}

/// How `runBudgeted` sends the text.
const How = union(enum) {
    /// As `Conn.runLimited`.
    params: ?[]const Conn.Param,
    /// As `Conn.query`.
    query: struct { one_statement: bool },
};

/// Browse, count and query: applies their budget and limits. Each request stands alone, so what
/// its SQL left open is rolled back, and after caller SQL, which can hold a SET of any kind, the
/// whole session is put back. In read-only mode that also keeps default_transaction_read_only on.
fn runBudgeted(self: *Postgres, arena: Allocator, text: []const u8, how: How, limits: types.Limits, budget_ms: ?u32, caller_sql: bool, diag: *Diagnostic) types.Error!types.ResultSet {
    const lease = try self.pool.acquire(diag);
    defer lease.release();
    const conn = &lease.conn.conn;
    defer {
        conn.endTransaction(arena);
        if (caller_sql) conn.resetSession(arena);
    }
    try conn.statementTimeout(arena, budget_ms, diag);
    const res = switch (how) {
        .params => |p| conn.runLimited(arena, text, p, limits, diag),
        .query => |q| conn.query(arena, text, limits, q.one_statement, diag),
    };
    return res catch |err| {
        // A broken connection means the server went silent, and the diagnostic already says so.
        if (err == error.Timeout and conn.healthy()) if (budget_ms) |ms| diag.print("the statement ran past its {d} ms budget", .{ms});
        return err;
    };
}

fn count(ptr: *anyopaque, arena: Allocator, req: types.CountRequest, diag: *Diagnostic) types.Error!u64 {
    const self = from(ptr);
    const exists = try self.read(struct {}, arena, sql.relation_exists, &.{ req.table.schema, req.table.table }, diag);
    if (exists.len == 0) return noTable(req.table, diag);

    const stmt = try builder.countStatement(arena, req, &dialect);
    // The extended protocol takes exactly one statement, so the filter cannot smuggle in another.
    const how: How = .{ .params = try bindParams(arena, stmt.params) };
    // statement_timeout = 0 would mean no limit at all.
    return builder.countFrom(try self.runBudgeted(arena, stmt.text, how, .{ .max_rows = 1 }, @max(req.budget_ms, 1), nonEmpty(req.filter), diag), diag);
}

fn noTable(table: types.TableRef, diag: *Diagnostic) types.Error {
    diag.print("no table named {s}.{s}", .{ table.schema, table.table });
    return error.NotFound;
}

fn catalog(ptr: *anyopaque, arena: Allocator, diag: *Diagnostic) types.Error!types.Catalog {
    const self = from(ptr);
    var schemas: std.ArrayList(types.Schema) = .empty;
    var tables: std.ArrayList(types.Table) = .empty;
    var current: ?[]const u8 = null;
    for (try self.read(sql.CatalogTable, arena, sql.catalog, null, diag)) |t| {
        if (current == null or !std.mem.eql(u8, current.?, t.schema)) {
            if (current) |name| try schemas.append(arena, .{ .name = name, .tables = try tables.toOwnedSlice(arena) });
            current = t.schema;
        }
        try tables.append(arena, .{ .name = t.name orelse continue, .kind = tableKind(t.kind orelse continue), .approx_rows = t.approx_rows });
    }
    if (current) |name| try schemas.append(arena, .{ .name = name, .tables = try tables.toOwnedSlice(arena) });
    const out = try schemas.toOwnedSlice(arena);

    // Both queries sort by schema name, so each schema's functions are the next run of rows.
    const all = try self.read(sql.CatalogFunction, arena, sql.catalog_functions, null, diag);
    var next: usize = 0;
    for (out) |*schema| {
        const first = next;
        while (next < all.len and std.mem.eql(u8, all[next].schema, schema.name)) next += 1;
        const functions = try arena.alloc(types.Function, next - first);
        for (functions, all[first..next]) |*f, r| {
            f.* = .{ .name = r.name, .kind = functionKind(r.kind), .arguments = r.arguments, .returns = r.returns };
        }
        schema.functions = functions;
    }
    return .{ .schemas = out };
}

fn tableKind(relkind: u8) types.TableKind {
    return switch (relkind) {
        'v' => .view,
        'm' => .materialized_view,
        'f' => .foreign_table,
        else => .table,
    };
}

fn functionKind(prokind: u8) types.FunctionKind {
    return switch (prokind) {
        'p' => .procedure,
        'a' => .aggregate,
        'w' => .window,
        else => .function,
    };
}

fn listFunctions(ptr: *anyopaque, arena: Allocator, diag: *Diagnostic) types.Error![]const types.Function {
    const rows = try from(ptr).read(sql.CallableFunction, arena, sql.callable_functions, null, diag);
    const out = try arena.alloc(types.Function, rows.len);
    for (out, rows) |*f, r| f.* = .{ .name = r.name, .kind = functionKind(r.kind), .arguments = r.arguments, .returns = r.returns };
    return out;
}

fn function(ptr: *anyopaque, arena: Allocator, ref: types.FunctionRef, diag: *Diagnostic) types.Error!types.FunctionDetail {
    const rows = try from(ptr).read(sql.FunctionDetail, arena, sql.function_detail, &.{ ref.schema, ref.name, ref.arguments }, diag);
    if (rows.len == 0) {
        diag.print("no function named {s}.{s}({s})", .{ ref.schema, ref.name, ref.arguments });
        return error.NotFound;
    }
    const f = rows[0];
    return .{
        .schema = f.schema,
        .name = f.name,
        .kind = functionKind(f.kind),
        .arguments = f.arguments,
        .signature = f.signature,
        .returns = f.returns,
        .language = f.language,
        .volatility = switch (f.volatility) {
            'i' => .immutable,
            's' => .stable,
            else => .@"volatile",
        },
        .strict = f.strict,
        .security_definer = f.security_definer,
        .owner = f.owner,
        .comment = f.comment,
        .definition = f.definition,
        .call = f.call,
    };
}

fn columns(ptr: *anyopaque, arena: Allocator, table: types.TableRef, diag: *Diagnostic) types.Error![]const types.Column {
    const rows = try from(ptr).read(sql.Column, arena, sql.columns, &.{ table.schema, table.table }, diag);
    if (rows.len == 0) return noTable(table, diag);
    return columnsFrom(arena, rows);
}

fn columnsFrom(arena: Allocator, rows: []const sql.Column) Allocator.Error![]types.Column {
    const out = try arena.alloc(types.Column, rows.len);
    for (out, rows) |*col, r| {
        col.* = .{
            .name = r.name,
            .type_name = r.type_name,
            .nullable = r.nullable,
            .primary_key = r.primary_key,
            .default = r.default_value,
            .comment = r.comment,
            .generated = computed(r.identity, r.generated),
            .allowed_values = r.enum_labels,
        };
    }
    return out;
}

/// From `attidentity` and `attgenerated`: a generated column, or an identity that is always filled in.
fn computed(identity: ?u8, generated: ?u8) bool {
    return generated != null or identity == 'a';
}

fn detail(ptr: *anyopaque, arena: Allocator, table: types.TableRef, diag: *Diagnostic) types.Error!types.TableDetail {
    const self = from(ptr);
    const lease = try self.pool.acquire(diag);
    defer lease.release();
    const conn = &lease.conn.conn;
    const params: []const Conn.Param = &.{ table.schema, table.table };

    const heads = try readOn(conn, sql.DetailTable, arena, sql.detail_table, params, diag);
    if (heads.len == 0) return noTable(table, diag);
    const head = heads[0];
    const column_rows = try readOn(conn, sql.Column, arena, sql.columns, params, diag);
    const constraint_rows = try readOn(conn, sql.Constraint, arena, sql.detail_constraints, params, diag);
    const index_rows = try readOn(conn, sql.Index, arena, sql.detail_indexes, params, diag);
    const foreign_keys = try readOn(conn, sql.Reference, arena, sql.detail_foreign_keys, params, diag);
    const referenced_by = try readOn(conn, sql.Reference, arena, sql.detail_referenced_by, params, diag);
    const trigger_rows = try readOn(conn, sql.Trigger, arena, sql.detail_triggers, params, diag);

    const cols = try columnsFrom(arena, column_rows);
    const constraints = try constraintsFrom(arena, constraint_rows);
    try applyChecks(arena, cols, constraints);
    const triggers = try triggersFrom(arena, trigger_rows);

    return .{
        .schema = head.schema,
        .name = head.name,
        .kind = tableKind(head.kind),
        .approx_rows = head.approx_rows,
        .size_bytes = if (head.total_bytes) |total| .{
            .total = total,
            .table = head.table_bytes orelse 0,
            .indexes = head.index_bytes orelse 0,
        } else null,
        .comment = head.comment,
        .columns = cols,
        .constraints = constraints,
        .indexes = try indexesFrom(arena, index_rows),
        .foreign_keys = try foreignKeysFrom(arena, foreign_keys),
        .referenced_by = try referencesFrom(arena, referenced_by),
        .triggers = triggers,
        .ddl = try ddl(arena, .{
            .head = head,
            .columns = column_rows,
            .constraints = constraint_rows,
            .indexes = index_rows,
            .triggers = triggers,
        }),
    };
}

fn constraintsFrom(arena: Allocator, rows: []const sql.Constraint) Allocator.Error![]types.Constraint {
    const out = try arena.alloc(types.Constraint, rows.len);
    for (out, rows) |*con, r| con.* = .{ .name = r.name, .kind = constraintKind(r.kind), .definition = r.definition, .columns = r.columns };
    return out;
}

/// Narrows each column's allowed values to those its CHECK constraints list.
fn applyChecks(arena: Allocator, cols: []types.Column, constraints: []const types.Constraint) Allocator.Error!void {
    for (constraints) |con| {
        if (con.kind != .check or con.columns.len != 1) continue;
        const values = try check.allowedValues(arena, con.definition, con.columns[0]) orelse continue;
        for (cols) |*col| {
            if (!std.mem.eql(u8, col.name, con.columns[0])) continue;
            // Every CHECK applies, on top of the enum's own labels.
            col.allowed_values = try types.sharedValues(arena, col.allowed_values, values);
        }
    }
}

fn foreignKeysFrom(arena: Allocator, rows: []const sql.Reference) Allocator.Error![]types.ForeignKey {
    const out = try arena.alloc(types.ForeignKey, rows.len);
    for (out, rows) |*fk, r| {
        fk.* = .{
            .name = r.name,
            .columns = r.columns,
            .ref_schema = r.schema,
            .ref_table = r.table_name,
            .ref_columns = r.ref_columns,
            .on_update = fkAction(r.on_update),
            .on_delete = fkAction(r.on_delete),
        };
    }
    return out;
}

fn referencesFrom(arena: Allocator, rows: []const sql.Reference) Allocator.Error![]types.Reference {
    const out = try arena.alloc(types.Reference, rows.len);
    for (out, rows) |*ref, r| {
        ref.* = .{
            .name = r.name,
            .schema = r.schema,
            .table = r.table_name,
            .columns = r.columns,
            .ref_columns = r.ref_columns,
            .on_update = fkAction(r.on_update),
            .on_delete = fkAction(r.on_delete),
        };
    }
    return out;
}

fn indexesFrom(arena: Allocator, rows: []const sql.Index) Allocator.Error![]types.Index {
    const out = try arena.alloc(types.Index, rows.len);
    for (out, rows) |*idx, r| {
        idx.* = .{
            .name = r.name,
            .columns = r.columns,
            .unique = r.is_unique,
            .primary = r.is_primary,
            .method = r.method,
            .predicate = r.predicate,
            .definition = r.definition,
            .size_bytes = r.size_bytes,
            .scans = r.scans,
        };
    }
    return out;
}

/// Decodes `pg_trigger.tgtype`, whose bits hold the timing, the events and the level.
fn triggersFrom(arena: Allocator, rows: []const sql.Trigger) Allocator.Error![]types.Trigger {
    const out = try arena.alloc(types.Trigger, rows.len);
    for (out, rows) |*trigger, r| {
        const bits = r.type_bits;
        trigger.* = .{
            .name = r.name,
            .timing = if (bits & 2 != 0) .before else if (bits & 64 != 0) .instead_of else .after,
            .events = try triggerEvents(arena, bits),
            .level = if (bits & 1 != 0) .row else .statement,
            .function = r.function,
            .definition = r.definition,
            .enabled = r.enabled,
        };
    }
    return out;
}

fn constraintKind(contype: u8) types.ConstraintKind {
    return switch (contype) {
        'p' => .primary_key,
        'u' => .unique,
        'f' => .foreign_key,
        'x' => .exclusion,
        else => .check,
    };
}

fn fkAction(code: u8) types.FkAction {
    return switch (code) {
        'r' => .restrict,
        'c' => .cascade,
        'n' => .set_null,
        'd' => .set_default,
        else => .no_action,
    };
}

/// Decodes the event bits of `pg_trigger.tgtype`.
fn triggerEvents(arena: Allocator, tgtype: u16) Allocator.Error![]const types.TriggerEvent {
    const bits = [_]struct { u16, types.TriggerEvent }{ .{ 4, .insert }, .{ 16, .update }, .{ 8, .delete }, .{ 32, .truncate } };
    var out: std.ArrayList(types.TriggerEvent) = .empty;
    for (bits) |b| if (tgtype & b[0] != 0) try out.append(arena, b[1]);
    return out.items;
}

const DdlInput = struct {
    head: sql.DetailTable,
    columns: []const sql.Column,
    constraints: []const sql.Constraint,
    indexes: []const sql.Index,
    triggers: []const types.Trigger,
};

fn ddl(arena: Allocator, in: DdlInput) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeDdl(&out.writer, in) catch return error.OutOfMemory;
    return out.written();
}

fn writeDdl(w: *std.Io.Writer, in: DdlInput) std.Io.Writer.Error!void {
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
fn startStatement(w: *std.Io.Writer, first: *bool) std.Io.Writer.Error!void {
    try w.writeAll(if (first.*) "\n\n" else "\n");
    first.* = false;
}

fn writeView(w: *std.Io.Writer, head: sql.DetailTable) std.Io.Writer.Error!void {
    const definition = std.mem.trim(u8, head.view_definition orelse "", " \t\r\n;");
    try w.print("CREATE {s}VIEW {s} AS\n{s};", .{ if (head.kind == 'm') "MATERIALIZED " else "", head.qualified_name, definition });
}

fn writeTable(w: *std.Io.Writer, in: DdlInput) std.Io.Writer.Error!void {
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

fn writeComments(w: *std.Io.Writer, in: DdlInput) std.Io.Writer.Error!void {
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

fn browse(ptr: *anyopaque, arena: Allocator, req: types.BrowseRequest, diag: *Diagnostic) types.Error!types.ResultSet {
    const self = from(ptr);
    const stmt = try builder.browseStatement(arena, req, &dialect);
    const caller_sql = nonEmpty(req.filter) or nonEmpty(req.order);
    // With a builder the statement goes through the extended protocol, which binds the values.
    // In read-only mode a raw filter goes that way too, so it cannot hold a second statement.
    const extended = req.builder != null or (self.read_only and caller_sql);
    const how: How = .{ .params = if (extended) try bindParams(arena, stmt.params) else null };
    const limits: types.Limits = .{ .max_rows = req.limit, .max_bytes = req.max_bytes };
    return self.runBudgeted(arena, stmt.text, how, limits, req.budget_ms, caller_sql, diag);
}

fn nonEmpty(s: ?[]const u8) bool {
    return if (s) |text| text.len > 0 else false;
}

/// Builder values as untyped text parameters, so Postgres infers each from its column.
fn bindParams(arena: Allocator, values: []const []const u8) Allocator.Error![]const Conn.Param {
    const out = try arena.alloc(Conn.Param, values.len);
    for (out, values) |*p, v| p.* = v;
    return out;
}

fn query(ptr: *anyopaque, arena: Allocator, text: []const u8, options: types.QueryOptions, diag: *Diagnostic) types.Error!types.ResultSet {
    const self = from(ptr);
    if (self.read_only and controlsTransactions(text)) {
        diag.set("read-only mode refuses DO and CALL, which can commit and go on writing");
        return error.ReadOnly;
    }
    const how: How = .{ .query = .{ .one_statement = self.read_only } };
    return self.runBudgeted(arena, text, how, options.limits(), options.budget_ms, true, diag);
}

/// DO and CALL can COMMIT and carry on in a new transaction, which reads
/// default_transaction_read_only again after the statement may have turned it off.
fn controlsTransactions(text: []const u8) bool {
    const word = statement.leadingWord(text, .postgres);
    return std.ascii.eqlIgnoreCase(word, "do") or std.ascii.eqlIgnoreCase(word, "call");
}

test "only a column the database always fills in counts as generated" {
    try std.testing.expect(computed(null, 's'));
    try std.testing.expect(computed(null, 'v'));
    try std.testing.expect(computed('a', null));
    try std.testing.expect(!computed('d', null));
    try std.testing.expect(!computed(null, null));
}

test "trigger type bits decode into events in a fixed order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    // ROW | BEFORE | INSERT | UPDATE
    const events = try triggerEvents(arena_state.allocator(), 1 | 2 | 4 | 16);
    try std.testing.expectEqualSlices(types.TriggerEvent, &.{ .insert, .update }, events);
}

test "DO and CALL are found past comments and empty statements" {
    try std.testing.expect(controlsTransactions("do $$ begin commit; end $$"));
    try std.testing.expect(controlsTransactions("  ;\n-- note\n/* a /* nested */ comment */ CALL p()"));
    try std.testing.expect(!controlsTransactions("select 'do'"));
    try std.testing.expect(!controlsTransactions("do_things()"));
    try std.testing.expect(!controlsTransactions("-- do"));
    try std.testing.expect(controlsTransactions("--\rdo $$ begin commit; end $$"));
    try std.testing.expect(controlsTransactions("-- note\r\ncall p()"));
    try std.testing.expect(!controlsTransactions(""));
}
