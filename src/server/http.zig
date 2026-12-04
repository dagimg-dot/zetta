//! Request parsing and response helpers on top of std.http.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Request = std.http.Server.Request;
const render = @import("render");

pub const max_body = 1 << 20;

pub const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
};

pub fn respondJson(req: *Request, status: std.http.Status, body: []const u8) !void {
    try req.respond(body, .{ .status = status, .extra_headers = &json_headers });
}

pub fn respondError(req: *Request, status: std.http.Status, code: []const u8, message: []const u8) !void {
    var buf: [16 * 1024]u8 = undefined;
    try req.respond(errorBody(&buf, code, message), .{
        .status = status,
        .keep_alive = bodyDone(req),
        .extra_headers = &json_headers,
    });
}

/// Whether the connection can take another request: only when this one's body was read to the
/// end or it never had one. Otherwise the rest of the body would be read as the next request, or
/// discarded at whatever length the client claimed before the answer goes out.
pub fn bodyDone(req: *const Request) bool {
    return switch (req.server.reader.state) {
        .ready => true,
        .received_head => !req.head.method.requestHasBody(),
        else => false,
    };
}

/// Why the request cannot be read safely, or null. std.http asserts on a body with no length and
/// on an unknown expectation, and either would stop the whole server.
pub fn framingProblem(req: *const Request) ?struct { status: std.http.Status, code: []const u8, message: []const u8 } {
    if (req.head.expect) |expect| {
        if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) {
            return .{ .status = .expectation_failed, .code = "bad_request", .message = "the only Expect zetta knows is 100-continue" };
        }
    }
    if (req.head.method.requestHasBody() and req.head.content_length == null and req.head.transfer_encoding == .none) {
        return .{ .status = .length_required, .code = "bad_request", .message = "send the body with a Content-Length" };
    }
    return null;
}

/// The JSON for an error. Escaping can grow a message several times over, so one that does not
/// fit `buf` is cut shorter until it does.
fn errorBody(buf: []u8, code: []const u8, message: []const u8) []const u8 {
    var keep = @min(message.len, 4096);
    while (true) {
        var w: std.Io.Writer = .fixed(buf);
        render.json.err(&w, code, message[0..keep]) catch {
            keep /= 2;
            continue;
        };
        return w.buffered();
    }
}

pub const Target = struct {
    path: []const u8,
    query: []const u8,

    pub fn parse(target: []const u8) Target {
        const q = mem.indexOfScalar(u8, target, '?');
        return .{
            .path = target[0 .. q orelse target.len],
            .query = if (q) |i| target[i + 1 ..] else "",
        };
    }
};

/// The percent-decoded value of the first `key=value` pair, or null.
pub fn queryParam(arena: Allocator, query: []const u8, key: []const u8) Allocator.Error!?[]u8 {
    var pairs = mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const eq = mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (mem.eql(u8, pair[0..eq], key)) return try percentDecode(arena, pair[eq + 1 ..]);
    }
    return null;
}

pub fn percentDecode(arena: Allocator, s: []const u8) Allocator.Error![]u8 {
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '+') {
            out[n] = ' ';
        } else if (s[i] == '%' and i + 2 < s.len + 0 and isHex(s[i + 1]) and isHex(s[i + 2])) {
            out[n] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch unreachable;
            i += 2;
        } else {
            out[n] = s[i];
        }
        n += 1;
    }
    return out[0..n];
}

fn isHex(ch: u8) bool {
    return std.ascii.isHex(ch);
}

pub fn cookie(req: *const Request, name: []const u8) ?[]const u8 {
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "cookie")) continue;
        var parts = mem.splitScalar(u8, h.value, ';');
        while (parts.next()) |part| {
            const p = mem.trim(u8, part, " ");
            if (p.len > name.len and mem.startsWith(u8, p, name) and p[name.len] == '=') return p[name.len + 1 ..];
        }
    }
    return null;
}

/// Whether a proxy in front says the browser came in over HTTPS. A client that lies about it
/// only gets a cookie its browser will not send back over plain HTTP.
pub fn forwardedHttps(req: *const Request) bool {
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "x-forwarded-proto")) continue;
        const first = mem.trim(u8, h.value[0 .. mem.indexOfScalar(u8, h.value, ',') orelse h.value.len], " ");
        return std.ascii.eqlIgnoreCase(first, "https");
    }
    return false;
}

/// True when `Accept-Encoding` lists gzip without `q=0`.
pub fn acceptsGzip(req: *const Request) bool {
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) continue;
        if (gzipListed(h.value)) return true;
    }
    return false;
}

fn gzipListed(value: []const u8) bool {
    var codings = mem.splitScalar(u8, value, ',');
    while (codings.next()) |raw| {
        var parts = mem.splitScalar(u8, mem.trim(u8, raw, " "), ';');
        const name = mem.trim(u8, parts.first(), " ");
        if (!std.ascii.eqlIgnoreCase(name, "gzip") and !mem.eql(u8, name, "*")) continue;
        const q = mem.trim(u8, parts.rest(), " ");
        if (mem.eql(u8, q, "q=0") or mem.eql(u8, q, "q=0.0") or mem.eql(u8, q, "q=0.000")) continue;
        return true;
    }
    return false;
}

const testing = std.testing;

test "an error message that escapes past the buffer is cut, not lost" {
    var buf: [256]u8 = undefined;
    const body = errorBody(&buf, "db_error", "\"" ** 300);
    try std.testing.expect(std.mem.startsWith(u8, body, "{\"error\":\"db_error\""));
    try std.testing.expect(std.mem.endsWith(u8, body, "\"}"));
}

test "a long error message keeps its caret line" {
    var buf: [16 * 1024]u8 = undefined;
    const message = "syntax error\nLINE 1: " ++ "x" ** 2000 ++ "\n" ++ " " ** 2008 ++ "^";
    try std.testing.expect(std.mem.indexOf(u8, errorBody(&buf, "db_error", message), "^") != null);
}

test "gzip is accepted unless refused with q=0" {
    try testing.expect(gzipListed("gzip, deflate, br, zstd"));
    try testing.expect(gzipListed("br;q=1.0, GZIP;q=0.5"));
    try testing.expect(gzipListed("*"));
    try testing.expect(!gzipListed("gzip;q=0, br"));
    try testing.expect(!gzipListed("identity"));
    try testing.expect(!gzipListed(""));
}

test "query params are percent-decoded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const q = "schema=public&filter=id%20%3E%201+and+x&empty=";
    try testing.expectEqualStrings("id > 1 and x", (try queryParam(arena_state.allocator(), q, "filter")).?);
    try testing.expectEqualStrings("", (try queryParam(arena_state.allocator(), q, "empty")).?);
    try testing.expectEqual(null, try queryParam(arena_state.allocator(), q, "missing"));
}

test "a stray percent sign is kept as is" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("100%", try percentDecode(arena_state.allocator(), "100%"));
    try testing.expectEqualStrings("%zz", try percentDecode(arena_state.allocator(), "%zz"));
}

test "target splits path and query" {
    const t = Target.parse("/api/browse?schema=a");
    try testing.expectEqualStrings("/api/browse", t.path);
    try testing.expectEqualStrings("schema=a", t.query);
}
