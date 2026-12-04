//! One function per route in docs/API.md. Each gets a fresh arena; nothing
//! here knows which database is behind the adapter.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Request = std.http.Server.Request;
const db = @import("db");
const render = @import("render");
const http = @import("http.zig");
const auth = @import("auth.zig");
const guard = @import("guard.zig");
const qparam = @import("q.zig");

/// The UI page, gzipped at build time. Every browser accepts gzip, so it is never inflated here.
const ui_index_gz = @embedFile("ui_index");
/// The policy for that exact page, which allows its inline code by hash. Built alongside it.
const ui_csp = @embedFile("ui_csp");
/// The sign-in page, served to a browser without a session. Not gzipped, since most of it is the
/// font, which is compressed already, and the server writes a notice into it.
const signin_page = @embedFile("ui_signin");
const signin_csp = @embedFile("ui_signin_csp");

const log = std.log.scoped(.auth);

pub const Context = struct {
    io: std.Io,
    adapter: db.Adapter,
    token: []const u8,
    /// The session cookie's value, `auth.sessionFor(token)`.
    session: []const u8,
    /// Limits wrong tokens. Null means no limit, for a host where nobody else can guess.
    throttle: ?*auth.Throttle = null,
    /// Host names to answer to beyond IP addresses and localhost, separated by commas.
    allowed_hosts: []const u8 = "",
    /// Names the session cookie, since browsers share cookies across the ports of one host.
    port: u16 = 0,
    statement_timeout_ms: ?u32 = null,
    name: []const u8,
    version: []const u8,
};

/// Answers the bytes of one whole HTTP/1.1 request, writing the whole response to `out`. It is
/// `handle` without a socket, for a host that has none, such as a browser running the wasm build.
pub fn serveBytes(ctx: *const Context, arena: Allocator, raw: []const u8, out: *std.Io.Writer) !std.http.Status {
    var in: std.Io.Reader = .fixed(raw);
    var server: std.http.Server = .init(&in, out);
    var req = try server.receiveHead();
    const status = try handle(ctx, arena, &req);
    try out.flush();
    return status;
}

const Route = enum { index, sign_in, meta, catalog, functions, columns, table, function, count, compile, browse, query, not_found };

fn route(method: std.http.Method, path: []const u8) Route {
    const eql = std.mem.eql;
    const page = eql(u8, path, "/") or eql(u8, path, "/index.html");
    if (method == .GET and page) return .index;
    // The form posts back to the page's own address, which keeps working under a proxy's path.
    if (method == .POST and page) return .sign_in;
    if (method == .GET and eql(u8, path, "/api/meta")) return .meta;
    if (method == .GET and eql(u8, path, "/api/catalog")) return .catalog;
    if (method == .GET and eql(u8, path, "/api/functions")) return .functions;
    if (method == .GET and eql(u8, path, "/api/columns")) return .columns;
    if (method == .GET and eql(u8, path, "/api/table")) return .table;
    if (method == .GET and eql(u8, path, "/api/function")) return .function;
    if (method == .GET and eql(u8, path, "/api/count")) return .count;
    if (method == .GET and eql(u8, path, "/api/compile")) return .compile;
    if (method == .GET and eql(u8, path, "/api/browse")) return .browse;
    if (method == .POST and eql(u8, path, "/api/query")) return .query;
    return .not_found;
}

/// Returns the status sent, for the access log.
pub fn handle(ctx: *const Context, arena: Allocator, req: *Request) !std.http.Status {
    if (http.framingProblem(req)) |no| {
        // Answered without reading the body, which closes the connection; std.http would
        // otherwise refuse to write anything while an expectation it does not know is pending.
        req.head.expect = null;
        return fail(req, no.status, no.code, no.message);
    }
    const target = http.Target.parse(req.head.target);
    if (guard.refusal(req, ctx.allowed_hosts, target.path)) |no| return fail(req, .forbidden, no.code, no.message);
    const r = route(req.head.method, target.path);
    var name_buf: [auth.cookie_name_max]u8 = undefined;
    const authed = if (http.cookie(req, auth.cookieName(&name_buf, ctx.port))) |c| auth.matches(c, ctx.session) else false;

    if (r == .index) return index(ctx, arena, req, target, authed);
    if (r == .sign_in) return signIn(ctx, arena, req, target);
    if (!authed) {
        if (r == .not_found) return fail(req, .not_found, "not_found", "no such route");
        return fail(req, .unauthorized, "unauthorized", "open the URL zetta printed at startup; it carries the access token");
    }

    return switch (r) {
        .index, .sign_in => unreachable,
        .meta => meta(ctx, arena, req),
        .catalog => catalog(ctx, arena, req),
        .functions => functions(ctx, arena, req),
        .columns => columns(ctx, arena, req, target.query),
        .table => tableDetail(ctx, arena, req, target.query),
        .function => functionDetail(ctx, arena, req, target.query),
        .count => count(ctx, arena, req, target.query),
        .compile => compile(ctx, arena, req, target.query),
        .browse => browse(ctx, arena, req, target.query),
        .query => query(ctx, arena, req, target.query),
        .not_found => fail(req, .not_found, "not_found", "no such route"),
    };
}

fn index(ctx: *const Context, arena: Allocator, req: *Request, target: http.Target, authed: bool) !std.http.Status {
    if (try http.queryParam(arena, target.query, "token")) |given| return checkToken(ctx, arena, req, .{
        .view_query = target.query,
        .secure = http.forwardedHttps(req),
    }, given);
    if (!authed) return signInPage(arena, req, .unauthorized, "", 0);
    if (!http.acceptsGzip(req)) {
        try req.respond("zetta's UI needs a client that accepts gzip, such as any web browser.\n", .{
            .status = .not_acceptable,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        });
        return .not_acceptable;
    }
    try req.respond(ui_index_gz, .{ .extra_headers = &.{
        .{ .name = "content-type", .value = "text/html; charset=utf-8" },
        .{ .name = "content-security-policy", .value = ui_csp },
        .{ .name = "content-encoding", .value = "gzip" },
        .{ .name = "vary", .value = "accept-encoding" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "referrer-policy", .value = "no-referrer" },
    } });
    return .ok;
}

/// A sign-in sends one short field; anything longer is not a token.
const max_sign_in_body = 1024;

fn signIn(ctx: *const Context, arena: Allocator, req: *Request, target: http.Target) !std.http.Status {
    // Read before the body, which can reuse the buffer the head was parsed from.
    const from: SignInFrom = .{ .view_query = try arena.dupe(u8, target.query), .secure = http.forwardedHttps(req) };
    if (req.head.content_length) |len| {
        if (len > max_sign_in_body) return fail(req, .payload_too_large, "too_large", "a sign-in is a single token");
    }
    var body_buf: [max_sign_in_body]u8 = undefined;
    const reader = try req.readerExpectContinue(&body_buf);
    const body = reader.allocRemaining(arena, .limited(max_sign_in_body)) catch |err| switch (err) {
        error.StreamTooLong => return fail(req, .payload_too_large, "too_large", "a sign-in is a single token"),
        else => return fail(req, .bad_request, "bad_request", "could not read the sign-in"),
    };
    const given = try http.queryParam(arena, body, "token") orelse "";
    return checkToken(ctx, arena, req, from, given);
}

/// What a sign-in needs from the request head.
const SignInFrom = struct {
    /// The page's query, which the browser goes back to less its token.
    view_query: []const u8,
    /// Whether a proxy says the browser came in over HTTPS.
    secure: bool,
};

/// Trades a right token for the session cookie and sends the browser back to the page, keeping
/// the rest of its query so a shared link still opens the table it named.
fn checkToken(ctx: *const Context, arena: Allocator, req: *Request, from: SignInFrom, given: []const u8) !std.http.Status {
    if (ctx.throttle) |t| {
        const wait = t.take(nowSeconds(ctx.io));
        if (wait > 0) {
            log.warn("refused a sign-in: {d} tokens were tried in the last minute", .{auth.Throttle.max_guesses});
            const notice = try std.fmt.allocPrint(arena, "<p class=\"notice\" role=\"alert\">Too many tokens were tried. Wait {d} seconds, then try again.</p>", .{wait});
            return signInPage(arena, req, .too_many_requests, notice, wait);
        }
    }
    if (!auth.matches(given, ctx.token)) {
        log.warn("a sign-in gave the wrong token", .{});
        return signInPage(arena, req, .unauthorized, "<p class=\"notice\" role=\"alert\">That token isn't the one zetta was started with.</p>", 0);
    }
    if (ctx.throttle) |t| t.refund();
    var buf: [auth.set_cookie_max]u8 = undefined;
    try req.respond("", .{ .status = .see_other, .extra_headers = &.{
        .{ .name = "location", .value = try returnTo(arena, from.view_query) },
        .{ .name = "set-cookie", .value = auth.setCookie(&buf, ctx.port, ctx.session, from.secure) },
        .{ .name = "cache-control", .value = "no-store" },
    } });
    return .see_other;
}

/// The same page with `view_query` less its token. A reference that is only a query keeps the path
/// the browser used, whatever path a proxy serves zetta under.
fn returnTo(arena: Allocator, view_query: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '?');
    var pairs = std.mem.splitScalar(u8, view_query, '&');
    while (pairs.next()) |pair| {
        const key = pair[0 .. std.mem.indexOfScalar(u8, pair, '=') orelse pair.len];
        if (pair.len == 0 or std.mem.eql(u8, key, "token")) continue;
        if (out.items.len > 1) try out.append(arena, '&');
        try out.appendSlice(arena, pair);
    }
    return out.items;
}

fn nowSeconds(io: std.Io) u32 {
    // Wraps after 136 years of uptime, which `Throttle` handles anyway.
    return @truncate(@as(u96, @bitCast(std.Io.Timestamp.now(io, .awake).toNanoseconds())) / std.time.ns_per_s);
}

/// Where the server writes a notice into the sign-in page.
const notice_slot = "<!--notice-->";

/// `notice` is HTML written here, never text from the request. `retry_after_s` is sent when not 0.
fn signInPage(arena: Allocator, req: *Request, status: std.http.Status, notice: []const u8, retry_after_s: u32) !std.http.Status {
    // Found here rather than at compile time, which a 70 kB search would slow. web/scripts/signin.ts
    // fails the build without exactly one slot, and a test below checks the embedded page.
    const at = std.mem.indexOf(u8, signin_page, notice_slot).?;
    const page = try std.mem.concat(arena, u8, &.{ signin_page[0..at], notice, signin_page[at + notice_slot.len ..] });
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "text/html; charset=utf-8" },
        .{ .name = "content-security-policy", .value = signin_csp },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        // Not no-referrer, under which a browser posts the form with `Origin: null`, which the
        // guard must refuse. same-origin still keeps a mistyped ?token= from leaving zetta.
        .{ .name = "referrer-policy", .value = "same-origin" },
        .{ .name = "retry-after", .value = try std.fmt.allocPrint(arena, "{d}", .{retry_after_s}) },
    };
    try req.respond(page, .{
        .status = status,
        .keep_alive = http.bodyDone(req),
        .extra_headers = headers[0..if (retry_after_s > 0) headers.len else headers.len - 1],
    });
    return status;
}

fn meta(ctx: *const Context, arena: Allocator, req: *Request) !std.http.Status {
    var out: std.Io.Writer.Allocating = .init(arena);
    try render.json.meta(&out.writer, .{ .name = ctx.name, .version = ctx.version, .info = ctx.adapter.info() });
    try http.respondJson(req, .ok, out.written());
    return .ok;
}

fn catalog(ctx: *const Context, arena: Allocator, req: *Request) !std.http.Status {
    var diag: db.Diagnostic = .{};
    const cat = ctx.adapter.catalog(arena, &diag) catch |err| return dbFail(req, err, &diag);
    var out: std.Io.Writer.Allocating = .init(arena);
    try render.json.catalog(&out.writer, cat);
    try http.respondJson(req, .ok, out.written());
    return .ok;
}

fn functions(ctx: *const Context, arena: Allocator, req: *Request) !std.http.Status {
    var diag: db.Diagnostic = .{};
    const fns = ctx.adapter.functions(arena, &diag) catch |err| return dbFail(req, err, &diag);
    var out: std.Io.Writer.Allocating = .init(arena);
    try render.json.functions(&out.writer, fns);
    try http.respondJson(req, .ok, out.written());
    return .ok;
}

fn columns(ctx: *const Context, arena: Allocator, req: *Request, query_string: []const u8) !std.http.Status {
    const table = try tableRef(arena, query_string) orelse return fail(req, .bad_request, "bad_request", "schema and table are required");
    var diag: db.Diagnostic = .{};
    const cols = ctx.adapter.columns(arena, table, &diag) catch |err| return dbFail(req, err, &diag);
    var out: std.Io.Writer.Allocating = .init(arena);
    try render.json.columns(&out.writer, cols);
    try http.respondJson(req, .ok, out.written());
    return .ok;
}

fn tableDetail(ctx: *const Context, arena: Allocator, req: *Request, query_string: []const u8) !std.http.Status {
    const ref = try tableRef(arena, query_string) orelse return fail(req, .bad_request, "bad_request", "schema and table are required");
    var diag: db.Diagnostic = .{};
    const d = ctx.adapter.detail(arena, ref, &diag) catch |err| return dbFail(req, err, &diag);
    var out: std.Io.Writer.Allocating = .init(arena);
    try render.json.tableDetail(&out.writer, d);
    try http.respondJson(req, .ok, out.written());
    return .ok;
}

fn functionDetail(ctx: *const Context, arena: Allocator, req: *Request, q: []const u8) !std.http.Status {
    const schema = try http.queryParam(arena, q, "schema") orelse "";
    const name = try http.queryParam(arena, q, "name") orelse "";
    if (schema.len == 0 or name.len == 0) return fail(req, .bad_request, "bad_request", "schema and name are required");
    const arguments = try http.queryParam(arena, q, "args") orelse "";
    var diag: db.Diagnostic = .{};
    const d = ctx.adapter.function(arena, .{ .schema = schema, .name = name, .arguments = arguments }, &diag) catch |err| return dbFail(req, err, &diag);
    var out: std.Io.Writer.Allocating = .init(arena);
    try render.json.functionDetail(&out.writer, d);
    try http.respondJson(req, .ok, out.written());
    return .ok;
}

fn count(ctx: *const Context, arena: Allocator, req: *Request, q: []const u8) !std.http.Status {
    const table = try tableRef(arena, q) orelse return fail(req, .bad_request, "bad_request", "schema and table are required");
    const src = switch (try rowSource(arena, q)) {
        .ok => |s| s,
        .bad => |message| return fail(req, .bad_request, "bad_request", message),
    };
    const started = std.Io.Timestamp.now(ctx.io, .awake);
    var diag: db.Diagnostic = .{};
    const n = ctx.adapter.count(arena, .{
        .table = table,
        .filter = src.filter,
        .builder = src.builder,
    }, &diag) catch |err| return dbFail(req, err, &diag);
    const elapsed: u64 = @intCast(@max(0, started.untilNow(ctx.io, .awake).toNanoseconds()));
    var out: std.Io.Writer.Allocating = .init(arena);
    try render.json.count(&out.writer, n, elapsed);
    try http.respondJson(req, .ok, out.written());
    return .ok;
}

fn browse(ctx: *const Context, arena: Allocator, req: *Request, q: []const u8) !std.http.Status {
    const table = try tableRef(arena, q) orelse return fail(req, .bad_request, "bad_request", "schema and table are required");
    const limit = if (try http.queryParam(arena, q, "limit")) |s| std.fmt.parseInt(u32, s, 10) catch
        return fail(req, .bad_request, "bad_request", "limit must be a whole number") else 100;
    const offset = if (try http.queryParam(arena, q, "offset")) |s| std.fmt.parseInt(u64, s, 10) catch
        return fail(req, .bad_request, "bad_request", "offset must be a whole number") else 0;
    const src = switch (try rowSource(arena, q)) {
        .ok => |s| s,
        .bad => |message| return fail(req, .bad_request, "bad_request", message),
    };

    const started = std.Io.Timestamp.now(ctx.io, .awake);
    var diag: db.Diagnostic = .{};
    const rs = ctx.adapter.browse(arena, .{
        .table = table,
        .filter = src.filter,
        .order = src.order,
        .builder = src.builder,
        .limit = std.math.clamp(limit, 1, 1000),
        .offset = offset,
        .budget_ms = ctx.statement_timeout_ms,
    }, &diag) catch |err| return dbFail(req, err, &diag);
    return respondResult(ctx, req, rs, started);
}

/// Which rows browse and count look at: the raw `filter` and `order`, or the builder in `q`.
const RowSource = struct {
    filter: ?[]const u8 = null,
    order: ?[]const u8 = null,
    builder: ?db.builder.Builder = null,
};

fn rowSource(arena: Allocator, q: []const u8) !union(enum) { ok: RowSource, bad: []const u8 } {
    const filter: ?[]const u8 = try http.queryParam(arena, q, "filter");
    const order: ?[]const u8 = try http.queryParam(arena, q, "order");
    const text: []const u8 = try http.queryParam(arena, q, "q") orelse "";
    if (text.len == 0) return .{ .ok = .{ .filter = filter, .order = order } };
    if (nonEmpty(filter) or nonEmpty(order)) return .{ .bad = "send either q or filter and order, not both" };
    return switch (try qparam.parse(arena, text)) {
        .ok => |b| .{ .ok = .{ .builder = b } },
        .bad => |message| .{ .bad = message },
    };
}

fn nonEmpty(s: ?[]const u8) bool {
    return if (s) |text| text.len > 0 else false;
}

fn compile(ctx: *const Context, arena: Allocator, req: *Request, q: []const u8) !std.http.Status {
    const text: []const u8 = try http.queryParam(arena, q, "q") orelse "";
    if (text.len == 0) return fail(req, .bad_request, "bad_request", "q is required");
    const b = switch (try qparam.parse(arena, text)) {
        .ok => |b| b,
        .bad => |message| return fail(req, .bad_request, "bad_request", message),
    };
    const compiled = try db.builder.compile(arena, b, ctx.adapter.info().dialect, .display);
    var out: std.Io.Writer.Allocating = .init(arena);
    try render.json.compiled(&out.writer, compiled.where, compiled.order);
    try http.respondJson(req, .ok, out.written());
    return .ok;
}

fn query(ctx: *const Context, arena: Allocator, req: *Request, q: []const u8) !std.http.Status {
    // Read before the body, which can reuse the buffer the head was parsed from.
    const count_param = try http.queryParam(arena, q, "count");
    const exact = if (count_param) |v| std.mem.eql(u8, v, "exact") else false;
    const budget_param = try http.queryParam(arena, q, "budget");
    const extended = if (budget_param) |v| std.mem.eql(u8, v, "extended") else false;
    if (req.head.content_length) |len| {
        if (len > http.max_body) return fail(req, .payload_too_large, "too_large", "the SQL is over 1 MiB");
    }
    var body_buf: [4096]u8 = undefined;
    // curl sends `Expect: 100-continue` on its own for larger bodies and waits for the go-ahead.
    const reader = try req.readerExpectContinue(&body_buf);
    const sql = reader.allocRemaining(arena, .limited(http.max_body)) catch |err| switch (err) {
        error.StreamTooLong => return fail(req, .payload_too_large, "too_large", "the SQL is over 1 MiB"),
        else => return fail(req, .bad_request, "bad_request", "could not read the request body"),
    };
    if (std.mem.trim(u8, sql, " \t\r\n").len == 0) return fail(req, .bad_request, "bad_request", "the SQL is empty");

    const started = std.Io.Timestamp.now(ctx.io, .awake);
    var diag: db.Diagnostic = .{};
    const budget = if (extended) extendedBudget(ctx.statement_timeout_ms) else ctx.statement_timeout_ms;
    const options: db.QueryOptions = .{ .exact_count = exact, .budget_ms = budget };
    const rs = ctx.adapter.query(arena, sql, options, &diag) catch |err| return dbFail(req, err, &diag);
    return respondResult(ctx, req, rs, started);
}

/// What a query may use when asked to run again after timing out: ten times the limit, up to ten
/// minutes, because nothing can stop a statement that is already running. Never below the limit.
fn extendedBudget(limit: ?u32) ?u32 {
    const ms = limit orelse return null;
    return @max(ms, @min(ms *| 10, 600_000));
}

/// Writes the JSON straight to the socket in chunks, so a large result is never also held as one
/// string. The rows are already in memory, so once the status line is out only a write can fail.
fn respondResult(ctx: *const Context, req: *Request, rs: db.ResultSet, started: std.Io.Timestamp) !std.http.Status {
    const elapsed: u64 = @intCast(@max(0, started.untilNow(ctx.io, .awake).toNanoseconds()));
    var buf: [16 * 1024]u8 = undefined;
    var body = try req.respondStreaming(&buf, .{ .respond_options = .{ .extra_headers = &http.json_headers } });
    try render.json.resultSet(&body.writer, rs, elapsed);
    try body.end();
    return .ok;
}

fn tableRef(arena: Allocator, q: []const u8) !?db.TableRef {
    const schema = try http.queryParam(arena, q, "schema") orelse return null;
    const table = try http.queryParam(arena, q, "table") orelse return null;
    if (schema.len == 0 or table.len == 0) return null;
    return .{ .schema = schema, .table = table };
}

fn fail(req: *Request, status: std.http.Status, code: []const u8, message: []const u8) !std.http.Status {
    try http.respondError(req, status, code, message);
    return status;
}

fn dbFail(req: *Request, err: db.Error, diag: *const db.Diagnostic) !std.http.Status {
    const status: std.http.Status, const code: []const u8 = switch (err) {
        error.ConnectFailed => .{ .bad_gateway, "connect_failed" },
        error.QueryFailed => .{ .bad_request, "db_error" },
        error.ReadOnly => .{ .forbidden, "read_only" },
        error.NotFound => .{ .not_found, "not_found" },
        error.Timeout => .{ .gateway_timeout, "timeout" },
        error.OutOfMemory => .{ .internal_server_error, "internal" },
    };
    return fail(req, status, code, if (diag.message().len > 0) diag.message() else @errorName(err));
}

test "routes" {
    try std.testing.expectEqual(Route.index, route(.GET, "/"));
    try std.testing.expectEqual(Route.query, route(.POST, "/api/query"));
    try std.testing.expectEqual(Route.table, route(.GET, "/api/table"));
    try std.testing.expectEqual(Route.functions, route(.GET, "/api/functions"));
    try std.testing.expectEqual(Route.function, route(.GET, "/api/function"));
    try std.testing.expectEqual(Route.count, route(.GET, "/api/count"));
    try std.testing.expectEqual(Route.compile, route(.GET, "/api/compile"));
    try std.testing.expectEqual(Route.not_found, route(.GET, "/api/query"));
    try std.testing.expectEqual(Route.not_found, route(.DELETE, "/api/catalog"));
}

const testing = std.testing;

const Response = struct {
    status: std.http.Status,
    head: []const u8,
    body: []const u8,

    fn header(res: Response, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, res.head, "\r\n");
        _ = lines.first();
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }
};

/// Runs one GET through `handle` over in-memory streams, signed in.
fn testGet(ctx: *const Context, arena: Allocator, target: []const u8) !Response {
    return testRequest(ctx, arena, "GET", target, "");
}

fn testRequest(ctx: *const Context, arena: Allocator, method: []const u8, target: []const u8, body: []const u8) !Response {
    var name_buf: [auth.cookie_name_max]u8 = undefined;
    return testSend(ctx, arena, try std.fmt.allocPrint(arena, "{s} {s} HTTP/1.1\r\nhost: 127.0.0.1\r\ncookie: {s}={s}\r\ncontent-length: {d}\r\n\r\n{s}", .{
        method, target, auth.cookieName(&name_buf, ctx.port), ctx.session, body.len, body,
    }));
}

fn testSend(ctx: *const Context, arena: Allocator, raw: []const u8) !Response {
    var out: std.Io.Writer.Allocating = .init(arena);
    const status = try serveBytes(ctx, arena, raw, &out.writer);
    const interim = "HTTP/1.1 100 Continue\r\n\r\n";
    const all = out.written();
    const written = if (std.mem.startsWith(u8, all, interim)) all[interim.len..] else all;
    const split = std.mem.indexOf(u8, written, "\r\n\r\n") orelse return error.TestNoBody;
    const head = written[0..split];
    const payload = written[split + 4 ..];
    const chunked = std.ascii.indexOfIgnoreCase(head, "transfer-encoding: chunked") != null;
    return .{ .status = status, .head = head, .body = if (chunked) try dechunk(arena, payload) else payload };
}

fn dechunk(arena: Allocator, body: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = body;
    while (true) {
        const eol = std.mem.indexOf(u8, rest, "\r\n") orelse return error.TestBadChunk;
        const len = try std.fmt.parseInt(usize, rest[0..eol], 16);
        if (len == 0) return out.items;
        rest = rest[eol + 2 ..];
        try out.appendSlice(arena, rest[0..len]);
        rest = rest[len + 2 ..];
    }
}

/// Percent-encodes everything outside the unreserved set.
fn encode(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~", ch) != null) {
            try out.append(arena, ch);
        } else try out.print(arena, "%{X:0>2}", .{ch});
    }
    return out.items;
}

const TestApp = struct {
    arena_state: std.heap.ArenaAllocator,
    ctx: Context,

    fn init(app: *TestApp) !void {
        app.arena_state = .init(testing.allocator);
        errdefer app.arena_state.deinit();
        var diag: db.Diagnostic = .{};
        const target = try db.dsn.parse(app.arena_state.allocator(), ":memory:");
        const adapter = try db.open(testing.allocator, testing.io, target, .{}, &diag);
        app.ctx = .{ .io = testing.io, .adapter = adapter, .token = "t", .session = "s", .name = "zetta", .version = "test" };
    }

    fn deinit(app: *TestApp) void {
        app.ctx.adapter.deinit();
        app.arena_state.deinit();
    }

    fn get(app: *TestApp, path: []const u8, q: ?[]const u8) !Response {
        const arena = app.arena_state.allocator();
        const target = if (q) |text| try std.fmt.allocPrint(arena, "{s}{s}q={s}", .{
            path, if (std.mem.indexOfScalar(u8, path, '?') == null) "?" else "&", try encode(arena, text),
        }) else path;
        return testGet(&app.ctx, arena, target);
    }

    fn post(app: *TestApp, target: []const u8, body: []const u8) !Response {
        return testRequest(&app.ctx, app.arena_state.allocator(), "POST", target, body);
    }

    /// A signed-in request with these header lines in place of the usual Host.
    fn send(app: *TestApp, method: []const u8, target: []const u8, headers: []const u8, body: []const u8) !Response {
        const arena = app.arena_state.allocator();
        var name_buf: [auth.cookie_name_max]u8 = undefined;
        return testSend(&app.ctx, arena, try std.fmt.allocPrint(arena, "{s} {s} HTTP/1.1\r\n{s}cookie: {s}={s}\r\ncontent-length: {d}\r\n\r\n{s}", .{
            method, target, headers, auth.cookieName(&name_buf, app.ctx.port), app.ctx.session, body.len, body,
        }));
    }
};

test "the editor can ask which functions an expression may call" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.get("/api/functions", null);
    try testing.expectEqual(std.http.Status.ok, res.status);
    const Shape = struct { functions: []const struct { name: []const u8, kind: []const u8, arguments: []const u8, returns: ?[]const u8 } };
    const parsed = try std.json.parseFromSliceLeaky(Shape, app.arena_state.allocator(), res.body, .{});
    var saw_lower = false;
    for (parsed.functions) |f| saw_lower = saw_lower or std.mem.eql(u8, f.name, "lower");
    try testing.expect(saw_lower);
}

test "a retry after a timeout gets ten times the limit, up to ten minutes" {
    try testing.expectEqual(300_000, extendedBudget(30_000));
    try testing.expectEqual(600_000, extendedBudget(120_000));
}

test "a retry never gets less than the limit already set" {
    try testing.expectEqual(1_200_000, extendedBudget(1_200_000));
    try testing.expectEqual(std.math.maxInt(u32), extendedBudget(std.math.maxInt(u32)));
}

test "with no limit configured a retry has none either" {
    try testing.expectEqual(null, extendedBudget(null));
}

test "a query stops past the row limit unless asked for an exact count" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const many = "with recursive r(n) as (select 1 union all select n + 1 from r where n < 6000) select n from r";
    const Shape = struct { rows: []const [1][]const u8, rowCount: u64, rowCountExact: bool, truncated: bool };

    const quick = try app.post("/api/query", many);
    try testing.expectEqual(std.http.Status.ok, quick.status);
    const a = try std.json.parseFromSliceLeaky(Shape, app.arena_state.allocator(), quick.body, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(5000, a.rows.len);
    try testing.expectEqual(5001, a.rowCount);
    try testing.expect(!a.rowCountExact and a.truncated);

    const exact = try app.post("/api/query?count=exact", many);
    const b = try std.json.parseFromSliceLeaky(Shape, app.arena_state.allocator(), exact.body, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(5000, b.rows.len);
    try testing.expectEqual(6000, b.rowCount);
    try testing.expect(b.rowCountExact and b.truncated);
}

test "compile shows the builder as SQL with literals and touches no table" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.get("/api/compile",
        \\{"match":"any","filters":[{"c":"status","op":"contains","v":"it's 50%"},{"c":"id","op":"in","v":"1, 2"}],"sorts":[{"c":"id","d":"desc"}]}
    );
    try testing.expectEqual(std.http.Status.ok, res.status);
    try testing.expectEqualStrings(
        \\{"where":"(\"status\" LIKE '%it''s 50\\%%' ESCAPE '\\') OR (\"id\" IN ('1', '2'))","order":"\"id\" desc"}
    , res.body);
}

test "compile of an empty builder gives empty strings" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.get("/api/compile", "{\"filters\":[{\"c\":\"a\",\"op\":\"eq\",\"v\":\"\"}]}");
    try testing.expectEqual(std.http.Status.ok, res.status);
    try testing.expectEqualStrings("{\"where\":\"\",\"order\":\"\"}", res.body);
}

test "compile without q, or with a bad q, is a bad request" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const missing = try app.get("/api/compile", null);
    try testing.expectEqual(std.http.Status.bad_request, missing.status);
    try testing.expect(std.mem.indexOf(u8, missing.body, "\"bad_request\"") != null);
    const unknown = try app.get("/api/compile", "{\"filters\":[{\"c\":\"a\",\"op\":\"regex\",\"v\":\"x\"}]}");
    try testing.expectEqual(std.http.Status.bad_request, unknown.status);
    try testing.expect(std.mem.indexOf(u8, unknown.body, "regex") != null);
    const junk = try app.get("/api/compile", "{not json");
    try testing.expectEqual(std.http.Status.bad_request, junk.status);
}

test "q together with a raw filter or order is a bad request" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const b = "{\"filters\":[{\"c\":\"x\",\"op\":\"eq\",\"v\":\"1\"}]}";
    for ([_][]const u8{
        "/api/browse?schema=main&table=t&filter=x%3D1",
        "/api/browse?schema=main&table=t&order=x",
        "/api/count?schema=main&table=t&filter=x%3D1",
    }) |path| {
        const res = try app.get(path, b);
        try testing.expectEqual(std.http.Status.bad_request, res.status);
        try testing.expect(std.mem.indexOf(u8, res.body, "not both") != null);
    }
}

test "browse and count take q and bind its values" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    var diag: db.Diagnostic = .{};
    _ = try app.ctx.adapter.query(app.arena_state.allocator(), "create table t (x integer, s text); insert into t values (1, 'a'), (2, 'b'), (3, 'c')", .{}, &diag);

    const b = "{\"filters\":[{\"c\":\"x\",\"op\":\"gte\",\"v\":\"2\"},{\"c\":\"s\",\"op\":\"neq\",\"v\":\"' or 1=1 --\"}],\"sorts\":[{\"c\":\"x\",\"d\":\"desc\"}]}";
    const counted = try app.get("/api/count?schema=main&table=t", b);
    try testing.expectEqual(std.http.Status.ok, counted.status);
    try testing.expect(std.mem.startsWith(u8, counted.body, "{\"count\":2,"));

    const browsed = try app.get("/api/browse?schema=main&table=t", b);
    try testing.expectEqual(std.http.Status.ok, browsed.status);
    try testing.expect(std.mem.indexOf(u8, browsed.body, "\"rows\":[[\"3\",\"c\"],[\"2\",\"b\"]]") != null);

    const unknown = try app.get("/api/count?schema=main&table=t", "{\"filters\":[{\"c\":\"nope\",\"op\":\"eq\",\"v\":\"1\"}]}");
    try testing.expectEqual(std.http.Status.bad_request, unknown.status);
    try testing.expect(std.mem.indexOf(u8, unknown.body, "\"db_error\"") != null);
}

test "a result larger than one chunk arrives whole and in order" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    var diag: db.Diagnostic = .{};
    _ = try app.ctx.adapter.query(app.arena_state.allocator(),
        \\create table big (n integer, pad text);
        \\insert into big with recursive r(n) as (select 1 union all select n + 1 from r where n < 1000)
        \\select n, printf('%080d', n) from r;
    , .{}, &diag);

    const res = try app.get("/api/browse?schema=main&table=big&limit=1000", null);
    try testing.expectEqual(std.http.Status.ok, res.status);
    try testing.expect(res.body.len > 64 * 1024);
    const parsed = try std.json.parseFromSliceLeaky(struct { rows: []const [2][]const u8 }, app.arena_state.allocator(), res.body, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(1000, parsed.rows.len);
    for (parsed.rows, 1..) |row, n| try testing.expectEqual(n, try std.fmt.parseInt(usize, row[0], 10));
}

test "a browse past the statement timeout is a 504 that names the budget" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    app.ctx.statement_timeout_ms = 20;
    var diag: db.Diagnostic = .{};
    _ = try app.ctx.adapter.query(app.arena_state.allocator(), "create table t (x integer); insert into t values (1)", .{}, &diag);

    const slow = try encode(app.arena_state.allocator(), "(with recursive r(i) as (select 1 union all select i + 1 from r where i < 100000000) select count(*) from r) > 0");
    const res = try app.get(try std.fmt.allocPrint(app.arena_state.allocator(), "/api/browse?schema=main&table=t&filter={s}", .{slow}), null);
    try testing.expectEqual(std.http.Status.gateway_timeout, res.status);
    try testing.expect(std.mem.indexOf(u8, res.body, "\"timeout\"") != null);
    try testing.expect(std.mem.indexOf(u8, res.body, "20 ms") != null);
}

test "a POST with no length is refused and closed, signed in or not" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const arena = app.arena_state.allocator();
    for ([_][]const u8{ "", "cookie: zetta_0=s\r\n" }) |cookie| {
        const res = try testSend(&app.ctx, arena, try std.fmt.allocPrint(arena, "POST /api/query HTTP/1.1\r\nhost: 127.0.0.1\r\n{s}\r\n", .{cookie}));
        try testing.expectEqual(.length_required, res.status);
        try testing.expectEqualStrings("close", res.header("connection").?);
    }
}

test "a query sent with Expect: 100-continue runs" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.send("POST", "/api/query", "host: 127.0.0.1\r\nexpect: 100-continue\r\n", "select 41 + 1");
    try testing.expectEqual(.ok, res.status);
    try testing.expect(std.mem.indexOf(u8, res.body, "\"42\"") != null);
}

test "an unknown expectation is a 417, not a dropped connection" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.send("POST", "/api/query", "host: 127.0.0.1\r\nexpect: something-else\r\n", "select 1");
    try testing.expectEqual(.expectation_failed, res.status);
}

test "a request refused before its body is read closes the connection" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const arena = app.arena_state.allocator();
    const res = try testSend(&app.ctx, arena, "POST /api/query HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-length: 8\r\n\r\nselect 1");
    try testing.expectEqual(.unauthorized, res.status);
    try testing.expectEqualStrings("close", res.header("connection").?);
}

test "a chunked body over the limit closes the connection rather than reading its tail as a request" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const arena = app.arena_state.allocator();
    const size = http.max_body + 1;
    const body = try arena.alloc(u8, size);
    @memset(body, ' ');
    const res = try testSend(&app.ctx, arena, try std.fmt.allocPrint(arena, "POST /api/query HTTP/1.1\r\nhost: 127.0.0.1\r\ncookie: zetta_0=s\r\ntransfer-encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ size, body }));
    try testing.expectEqual(.payload_too_large, res.status);
    try testing.expectEqualStrings("close", res.header("connection").?);
}

test "a signed-in error after the body was read keeps the connection" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.post("/api/query", "selec 1");
    try testing.expectEqual(.bad_request, res.status);
    try testing.expectEqual(null, res.header("connection"));
}

test "a name repointed at this machine gets nothing, even with the right token" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.send("GET", "/?token=t", "host: evil.example:1993\r\n", "");
    try testing.expectEqual(.forbidden, res.status);
    try testing.expect(std.mem.indexOf(u8, res.body, "\"host_not_allowed\"") != null);
    try testing.expectEqual(null, res.header("set-cookie"));
}

test "a signed-in session cannot be used through a repointed name" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    try testing.expectEqual(.forbidden, (try app.send("GET", "/api/meta", "host: evil.example\r\n", "")).status);
    try testing.expectEqual(.forbidden, (try app.send("POST", "/api/query", "host: evil.example\r\n", "select 1")).status);
    try testing.expectEqual(.forbidden, (try app.send("GET", "/", "host: evil.example\r\naccept-encoding: gzip\r\n", "")).status);
}

test "a request with no Host, or with two, is refused" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    try testing.expectEqual(.forbidden, (try app.send("GET", "/api/meta", "", "")).status);
    try testing.expectEqual(.forbidden, (try app.send("GET", "/api/meta", "host: 127.0.0.1\r\nhost: evil.example\r\n", "")).status);
}

test "a listed host name is answered" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    app.ctx.allowed_hosts = "db.internal";
    try testing.expectEqual(.ok, (try app.send("GET", "/api/meta", "host: db.internal:1993\r\n", "")).status);
    try testing.expectEqual(.forbidden, (try app.send("GET", "/api/meta", "host: other.internal\r\n", "")).status);
}

test "a page on another port cannot run SQL with the session cookie" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    try testing.expectEqual(.ok, (try app.post("/api/query", "create table kept (a)")).status);

    const res = try app.send("POST", "/api/query", "host: 127.0.0.1:1993\r\norigin: http://127.0.0.1:3000\r\n", "drop table kept");
    try testing.expectEqual(.forbidden, res.status);
    try testing.expect(std.mem.indexOf(u8, res.body, "\"origin_not_allowed\"") != null);
    try testing.expectEqual(.ok, (try app.post("/api/query", "select * from kept")).status);
}

test "a same-site GET cannot reach the API, because a filter is SQL" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.send("GET", "/api/meta", "host: 127.0.0.1:1993\r\nsec-fetch-site: same-site\r\n", "");
    try testing.expectEqual(.forbidden, res.status);
}

test "the page's own calls and a typed API URL go through" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const own = "host: 127.0.0.1:1993\r\norigin: http://127.0.0.1:1993\r\nsec-fetch-site: same-origin\r\n";
    try testing.expectEqual(.ok, (try app.send("POST", "/api/query", own, "select 1")).status);
    try testing.expectEqual(.ok, (try app.send("GET", "/api/meta", "host: localhost:1993\r\nsec-fetch-site: none\r\n", "")).status);
}

test "a link from another site still reaches the page, which the cookie then signs in or not" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const arena = app.arena_state.allocator();
    const res = try testSend(&app.ctx, arena, "GET / HTTP/1.1\r\nhost: 127.0.0.1:1993\r\nsec-fetch-site: cross-site\r\n\r\n");
    try testing.expectEqual(.unauthorized, res.status);
}

test "the page carries its policy and cannot be framed" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.send("GET", "/", "host: 127.0.0.1:1993\r\naccept-encoding: gzip\r\n", "");
    try testing.expectEqual(.ok, res.status);
    const csp = res.header("content-security-policy").?;
    try testing.expectEqualStrings(ui_csp, csp);
    try testing.expect(std.mem.indexOf(u8, csp, "frame-ancestors 'none'") != null);
    try testing.expect(std.mem.indexOf(u8, csp, "script-src 'sha256-") != null);
    try testing.expect(std.mem.indexOf(u8, csp, "unsafe-eval") == null);
}

test "the signed-out page allows no script and cannot be framed" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try testSend(&app.ctx, app.arena_state.allocator(), "GET / HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n");
    try testing.expectEqual(.unauthorized, res.status);
    const csp = res.header("content-security-policy").?;
    try testing.expect(std.mem.startsWith(u8, csp, "default-src 'none'"));
    try testing.expect(std.mem.indexOf(u8, csp, "script-src") == null);
    try testing.expect(std.mem.indexOf(u8, csp, "form-action 'self'") != null);
    try testing.expect(std.mem.indexOf(u8, csp, "frame-ancestors 'none'") != null);
    try testing.expect(std.mem.indexOf(u8, res.body, "<script") == null);
    try testing.expect(std.mem.indexOf(u8, res.body, notice_slot) == null);
    try testing.expect(std.mem.indexOf(u8, res.body, "class=\"notice\"") == null);
    try testing.expectEqualStrings("same-origin", res.header("referrer-policy").?);
}

test "a form posted with Origin: null is refused, so the page must not cause one" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try testSend(&app.ctx, app.arena_state.allocator(), "POST / HTTP/1.1\r\nhost: 127.0.0.1:1993\r\norigin: null\r\ncontent-length: 7\r\n\r\ntoken=t");
    try testing.expectEqual(.forbidden, res.status);
}

/// A sign-in posted from zetta's own page, with these extra header lines.
fn postSignIn(app: *TestApp, target: []const u8, headers: []const u8, token: []const u8) !Response {
    const arena = app.arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "token={s}", .{try encode(arena, token)});
    return testSend(&app.ctx, arena, try std.fmt.allocPrint(arena, "POST {s} HTTP/1.1\r\nhost: 127.0.0.1:1993\r\norigin: http://127.0.0.1:1993\r\n{s}content-type: application/x-www-form-urlencoded\r\ncontent-length: {d}\r\n\r\n{s}", .{ target, headers, body.len, body }));
}

test "the embedded sign-in page has exactly one place for a notice" {
    const at = std.mem.indexOf(u8, signin_page, notice_slot).?;
    try testing.expectEqual(null, std.mem.indexOfPos(u8, signin_page, at + 1, notice_slot));
}

test "the right token from the form signs in and returns to the view the link named" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try postSignIn(&app, "/?table=users&tab=sql", "", "t");
    try testing.expectEqual(.see_other, res.status);
    try testing.expectEqualStrings("?table=users&tab=sql", res.header("location").?);
    try testing.expectEqualStrings("zetta_0=s; Max-Age=2592000; HttpOnly; SameSite=Lax", res.header("set-cookie").?);
}

test "a wrong token shows the form again with a notice and no cookie" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try postSignIn(&app, "/", "", "nope");
    try testing.expectEqual(.unauthorized, res.status);
    try testing.expectEqual(null, res.header("set-cookie"));
    try testing.expect(std.mem.startsWith(u8, res.header("content-type").?, "text/html"));
    try testing.expect(std.mem.indexOf(u8, res.body, "class=\"notice\"") != null);
}

test "the token leaves the address, and the rest of the link stays" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const arena = app.arena_state.allocator();
    const res = try testSend(&app.ctx, arena, "GET /?tab=sql&token=t&table=users HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n");
    try testing.expectEqual(.see_other, res.status);
    try testing.expectEqualStrings("?tab=sql&table=users", res.header("location").?);
    const bare = try testSend(&app.ctx, arena, "GET /?token=t HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n");
    try testing.expectEqualStrings("?", bare.header("location").?);
}

test "the cookie carries the session, never the token" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const token = "0123456789abcdef";
    const session = auth.sessionFor(token);
    app.ctx.token = token;
    app.ctx.session = &session;
    const res = try postSignIn(&app, "/", "", token);
    const cookie = res.header("set-cookie").?;
    try testing.expect(std.mem.indexOf(u8, cookie, &session) != null);
    try testing.expect(std.mem.indexOf(u8, cookie, token) == null);
    const raw = try testSend(&app.ctx, app.arena_state.allocator(), "GET /api/meta HTTP/1.1\r\nhost: 127.0.0.1\r\ncookie: zetta_0=0123456789abcdef\r\n\r\n");
    try testing.expectEqual(.unauthorized, raw.status);
}

test "after ten wrong tokens even the right one waits, and is told how long" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    var throttle: auth.Throttle = .{};
    app.ctx.throttle = &throttle;
    try testing.expectEqual(.see_other, (try postSignIn(&app, "/", "", "t")).status);
    for (0..auth.Throttle.max_guesses) |_| try testing.expectEqual(.unauthorized, (try postSignIn(&app, "/", "", "nope")).status);
    const res = try postSignIn(&app, "/", "", "t");
    try testing.expectEqual(.too_many_requests, res.status);
    try testing.expect(res.header("retry-after") != null);
    try testing.expectEqual(null, res.header("set-cookie"));
    try testing.expectEqual(.ok, (try app.get("/api/meta", null)).status);
}

test "a sign-in posted from another site is refused" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const arena = app.arena_state.allocator();
    const res = try testSend(&app.ctx, arena, "POST / HTTP/1.1\r\nhost: 127.0.0.1:1993\r\norigin: https://evil.example\r\ncontent-length: 7\r\n\r\ntoken=t");
    try testing.expectEqual(.forbidden, res.status);
    try testing.expectEqual(null, res.header("set-cookie"));
}

test "behind an HTTPS proxy the cookie is never sent over plain HTTP" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try postSignIn(&app, "/", "x-forwarded-proto: https\r\n", "t");
    try testing.expect(std.mem.endsWith(u8, res.header("set-cookie").?, "; Secure"));
}

test "a sign-in body over the limit is refused unread" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try postSignIn(&app, "/", "", "x" ** (max_sign_in_body + 1));
    try testing.expectEqual(.payload_too_large, res.status);
}

test "API answers tell a browser not to guess their type" {
    var app: TestApp = undefined;
    try app.init();
    defer app.deinit();
    const res = try app.get("/api/meta", null);
    try testing.expectEqualStrings("nosniff", res.header("x-content-type-options").?);
}

test "every inline script and style in the embedded page is in the embedded policy" {
    const arena_alloc = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(arena_alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var in: std.Io.Reader = .fixed(ui_index_gz);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&in, .gzip, &window);
    const html = try inflate.reader.allocRemaining(arena, .unlimited);

    var found: usize = 0;
    var at: usize = 0;
    while (nextInline(html, at)) |block| : (at = block.end) {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(block.body, &digest, .{});
        var encoded: [std.base64.standard.Encoder.calcSize(digest.len)]u8 = undefined;
        const source = try std.fmt.allocPrint(arena, "'sha256-{s}'", .{std.base64.standard.Encoder.encode(&encoded, &digest)});
        try testing.expect(std.mem.indexOf(u8, ui_csp, source) != null);
        found += 1;
    }
    try testing.expect(found >= 2);
}

/// The next inline script or style at or past `from`, skipping comments as an HTML parser would.
fn nextInline(html: []const u8, from: usize) ?struct { body: []const u8, end: usize } {
    var at = from;
    while (std.mem.indexOfScalarPos(u8, html, at, '<')) |open| {
        const rest = html[open..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            const close = std.mem.indexOfPos(u8, html, open, "-->") orelse return null;
            at = close + "-->".len;
            continue;
        }
        const closer: []const u8 = if (std.mem.startsWith(u8, rest, "<script")) "</script>" else if (std.mem.startsWith(u8, rest, "<style")) "</style>" else {
            at = open + 1;
            continue;
        };
        const body = (std.mem.indexOfScalarPos(u8, html, open, '>') orelse return null) + 1;
        const end = std.mem.indexOfPos(u8, html, body, closer) orelse return null;
        return .{ .body = html[body..end], .end = end + closer.len };
    }
    return null;
}
