//! Reads the values a CHECK constraint allows, from the text of `pg_get_constraintdef`. Postgres
//! stores `status in ('a', 'b')` as `status = ANY (ARRAY['a'::text, 'b'::text])`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The values in order when the whole constraint is a list of constants for its one column, with
/// or without a branch for NULL. Null for any other constraint, or one Postgres does not enforce.
pub fn allowedValues(arena: Allocator, definition: []const u8) Allocator.Error!?[]const []const u8 {
    var body = definition;
    for ([_][]const u8{ " NOT VALID", " NO INHERIT" }) |suffix| {
        if (std.mem.endsWith(u8, body, suffix)) body = body[0 .. body.len - suffix.len];
    }
    if (!std.mem.startsWith(u8, body, "CHECK (") or !std.mem.endsWith(u8, body, ")")) return null;

    var s: Scanner = .{ .src = body["CHECK (".len .. body.len - 1] };
    if (s.nullBranch()) if (!s.take("OR")) return null;
    if (!s.name()) return null;
    s.cast();
    if (!s.take("=")) return null;

    var out: std.ArrayList([]const u8) = .empty;
    if (s.take("ANY")) {
        if (!s.take("ARRAY") or !s.take("[")) return null;
        while (true) {
            try out.append(arena, try s.constant(arena) orelse return null);
            if (s.take("]")) break;
            if (!s.take(",")) return null;
        }
        s.cast();
    } else {
        try out.append(arena, try s.constant(arena) orelse return null);
    }
    if (s.take("OR")) if (!s.nullBranch()) return null;
    return if (s.peek() == null) out.items else null;
}

/// Splits an expression into tokens and leaves the parentheses out: Postgres adds them freely, and
/// none of the forms read here changes its meaning without them.
const Scanner = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(s: *Scanner) ?[]const u8 {
        while (s.pos < s.src.len and std.mem.indexOfScalar(u8, " \t\r\n()", s.src[s.pos]) != null) s.pos += 1;
        if (s.pos >= s.src.len) return null;
        const start = s.pos;
        const ch = s.src[start];
        s.pos += 1;
        if (ch == '\'' or ch == '"') {
            while (s.pos < s.src.len) : (s.pos += 1) {
                if (s.src[s.pos] != ch) continue;
                s.pos += 1;
                // A doubled quote is an escaped one.
                if (s.pos >= s.src.len or s.src[s.pos] != ch) break;
            }
        } else if (isWordChar(ch)) {
            while (s.pos < s.src.len and isWordChar(s.src[s.pos])) s.pos += 1;
        } else if (std.mem.startsWith(u8, s.src[start..], "::")) {
            s.pos += 1;
        }
        return s.src[start..s.pos];
    }

    fn peek(s: *Scanner) ?[]const u8 {
        const saved = s.pos;
        defer s.pos = saved;
        return s.next();
    }

    fn take(s: *Scanner, token: []const u8) bool {
        const t = s.peek() orelse return false;
        if (!std.mem.eql(u8, t, token)) return false;
        _ = s.next();
        return true;
    }

    fn name(s: *Scanner) bool {
        const t = s.peek() orelse return false;
        if (t[0] != '"' and (!isWordChar(t[0]) or std.ascii.isDigit(t[0]))) return false;
        _ = s.next();
        return true;
    }

    /// `column IS NULL`, which allows nothing a CHECK does not already.
    fn nullBranch(s: *Scanner) bool {
        const saved = s.pos;
        if (s.name() and s.take("IS") and s.take("NULL")) return true;
        s.pos = saved;
        return false;
    }

    /// Moves past any `::type`, such as `::character varying(8)[]`.
    fn cast(s: *Scanner) void {
        while (s.take("::")) {
            _ = s.name();
            if (s.take(".")) _ = s.name();
            const more = [_][]const u8{ "varying", "precision", "with", "without", "time", "zone" };
            outer: while (true) {
                for (more) |word| if (s.take(word)) continue :outer;
                break;
            }
            if (s.peek()) |t| if (std.ascii.isDigit(t[0])) {
                _ = s.next();
            };
            const saved = s.pos;
            if (s.take("[") and !s.take("]")) s.pos = saved;
        }
    }

    /// A string or a number, unquoted. An `E''` string and NULL are neither.
    fn constant(s: *Scanner, arena: Allocator) Allocator.Error!?[]const u8 {
        const saved = s.pos;
        const minus = s.take("-");
        const t = s.next() orelse return null;
        const value = if (t[0] == '\'' and t.len >= 2 and !minus)
            try std.mem.replaceOwned(u8, arena, t[1 .. t.len - 1], "''", "'")
        else if (isNumber(t))
            if (minus) try std.mem.concat(arena, u8, &.{ "-", t }) else t
        else {
            s.pos = saved;
            return null;
        };
        s.cast();
        return value;
    }
};

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$' or ch >= 0x80;
}

fn isNumber(t: []const u8) bool {
    for (t) |ch| if (!std.ascii.isDigit(ch)) return false;
    return t.len > 0;
}

const testing = std.testing;

fn expectValues(expected: ?[]const []const u8, definition: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const actual = try allowedValues(arena_state.allocator(), definition);
    const want = expected orelse return testing.expect(actual == null);
    try testing.expect(actual != null);
    try testing.expectEqual(want.len, actual.?.len);
    for (want, actual.?) |w, a| try testing.expectEqualStrings(w, a);
}

test "a list of constants comes back unquoted and in order" {
    try expectValues(&.{ "a", "it's (b), c" }, "CHECK (status = ANY (ARRAY['a'::text, 'it''s (b), c'::text]))");
    try expectValues(&.{ "a", "b" }, "CHECK ((\"St\"\"at\")::text = ANY (ARRAY['a'::character varying, 'b'::character varying(8)]::text[]))");
    try expectValues(&.{ "0", "1", "-1", "-2" }, "CHECK (n = ANY (ARRAY[0, 1, '-1'::integer, -2]))");
    try expectValues(&.{"only"}, "CHECK (status = 'only'::text)");
    try expectValues(&.{ "x", "y" }, "CHECK (m = ANY (ARRAY['x'::app.\"Mood\", 'y'::app.\"Mood\"])) NOT VALID");
}

test "a branch for NULL does not hide the list" {
    try expectValues(&.{ "a", "b" }, "CHECK (s IS NULL OR (s = ANY (ARRAY['a'::text, 'b'::text])))");
    try expectValues(&.{"a"}, "CHECK (s = 'a'::text OR s IS NULL)");
}

test "a constraint that is more than a list has no values" {
    try expectValues(null, "CHECK (qty >= 0)");
    try expectValues(null, "CHECK (lower(s) = ANY (ARRAY['a'::text, 'b'::text]))");
    try expectValues(null, "CHECK (s = 'a'::text OR s IS NOT NULL)");
    try expectValues(null, "CHECK ((s = ANY (ARRAY['a'::text, 'b'::text])) OR s ~~ 'y%'::text)");
    try expectValues(null, "CHECK (s = ANY (ARRAY['a'::text, NULL::text]))");
    try expectValues(null, "CHECK (s <> ALL (ARRAY['a'::text, 'b'::text]))");
    try expectValues(null, "CHECK (s = E'a\\\\b'::text)");
    try expectValues(null, "CHECK (s = ANY (ARRAY['a'::text, 'b'::text])) NOT ENFORCED");
}
