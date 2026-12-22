//! Reads the few facts SQLite keeps only inside its stored CREATE statements:
//! trigger timing and event, partial-index predicates, expression keys and the lists in CHECKs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../types.zig");

const Token = struct {
    kind: Kind,
    start: usize,
    end: usize,

    const Kind = enum { word, quoted, punct };
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    /// Reads parentheses as space.
    skip_parens: bool = false,

    fn next(l: *Lexer) ?Token {
        l.skipSpace();
        if (l.pos >= l.src.len) return null;
        const start = l.pos;
        const ch = l.src[start];
        switch (ch) {
            '"', '`', '\'' => {
                l.pos += 1;
                while (l.pos < l.src.len) : (l.pos += 1) {
                    if (l.src[l.pos] != ch) continue;
                    // A doubled quote is an escaped one.
                    if (l.pos + 1 < l.src.len and l.src[l.pos + 1] == ch) {
                        l.pos += 1;
                        continue;
                    }
                    break;
                }
                l.pos = @min(l.pos + 1, l.src.len);
                return .{ .kind = .quoted, .start = start, .end = l.pos };
            },
            '[' => {
                l.pos = if (std.mem.indexOfScalarPos(u8, l.src, start, ']')) |e| e + 1 else l.src.len;
                return .{ .kind = .quoted, .start = start, .end = l.pos };
            },
            else => {
                if (!isWordChar(ch)) {
                    l.pos += 1;
                    return .{ .kind = .punct, .start = start, .end = l.pos };
                }
                while (l.pos < l.src.len and isWordChar(l.src[l.pos])) l.pos += 1;
                return .{ .kind = .word, .start = start, .end = l.pos };
            },
        }
    }

    fn skipSpace(l: *Lexer) void {
        while (l.pos < l.src.len) {
            const rest = l.src[l.pos..];
            if (std.ascii.isWhitespace(rest[0]) or (l.skip_parens and (rest[0] == '(' or rest[0] == ')'))) {
                l.pos += 1;
            } else if (std.mem.startsWith(u8, rest, "--")) {
                l.pos = if (std.mem.indexOfScalarPos(u8, l.src, l.pos, '\n')) |e| e + 1 else l.src.len;
            } else if (std.mem.startsWith(u8, rest, "/*")) {
                l.pos = if (std.mem.indexOfPos(u8, l.src, l.pos + 2, "*/")) |e| e + 2 else l.src.len;
            } else break;
        }
    }

    /// Consumes the next token when it is the keyword `kw`, ignoring case.
    fn keyword(l: *Lexer, kw: []const u8) bool {
        const saved = l.pos;
        if (l.next()) |t| {
            if (t.kind == .word and std.ascii.eqlIgnoreCase(l.src[t.start..t.end], kw)) return true;
        }
        l.pos = saved;
        return false;
    }

    fn punct(l: *Lexer, ch: u8) bool {
        const saved = l.pos;
        if (l.next()) |t| {
            if (t.kind == .punct and l.src[t.start] == ch) return true;
        }
        l.pos = saved;
        return false;
    }

    /// Consumes the next token when it is the identifier `ident`, quoted or not, ignoring case.
    fn name(l: *Lexer, ident: []const u8) bool {
        const saved = l.pos;
        if (l.next()) |t| {
            const text = l.src[t.start..t.end];
            if (t.kind == .word and std.ascii.eqlIgnoreCase(text, ident)) return true;
            if (t.kind == .quoted and text[0] != '\'' and text.len >= 2 and sameQuoted(text, ident)) return true;
        }
        l.pos = saved;
        return false;
    }

    /// `column IS NULL`, which allows nothing a CHECK does not already.
    fn nullBranch(l: *Lexer, column: []const u8) bool {
        const saved = l.pos;
        if (l.name(column) and l.keyword("IS") and l.keyword("NULL")) return true;
        l.pos = saved;
        return false;
    }

    /// Moves past the `)` that closes a parenthesis already opened, and returns where it is.
    fn closeParen(l: *Lexer) ?usize {
        var depth: usize = 1;
        while (l.next()) |t| {
            if (t.kind != .punct) continue;
            switch (l.src[t.start]) {
                '(' => depth += 1,
                ')' => {
                    depth -= 1;
                    if (depth == 0) return t.start;
                },
                else => {},
            }
        }
        return null;
    }

    /// Moves past the first `(` and returns where the text inside it starts.
    fn openParen(l: *Lexer) ?usize {
        while (l.next()) |t| {
            if (t.kind == .punct and l.src[t.start] == '(') return t.end;
        }
        return null;
    }
};

/// Whether a quoted identifier names `ident`, reading each doubled quote inside it as one.
fn sameQuoted(quoted: []const u8, ident: []const u8) bool {
    const inner = quoted[1 .. quoted.len - 1];
    var i: usize = 0;
    for (ident) |ch| {
        if (i >= inner.len or std.ascii.toLower(inner[i]) != std.ascii.toLower(ch)) return false;
        i += if (quoted[0] != '[' and inner[i] == quoted[0]) 2 else 1;
    }
    return i == inner.len;
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$' or ch >= 0x80;
}

pub const TriggerHead = struct {
    timing: types.TriggerTiming,
    event: types.TriggerEvent,
};

/// Null when `sql` is not a CREATE TRIGGER statement this parser understands.
/// SQLite triggers have exactly one event, and BEFORE is the default timing.
pub fn triggerHead(sql: []const u8) ?TriggerHead {
    var l: Lexer = .{ .src = sql };
    if (!l.keyword("CREATE")) return null;
    _ = l.keyword("TEMP") or l.keyword("TEMPORARY");
    if (!l.keyword("TRIGGER")) return null;
    if (l.keyword("IF") and !(l.keyword("NOT") and l.keyword("EXISTS"))) return null;
    _ = l.next() orelse return null;
    if (l.punct('.')) _ = l.next() orelse return null;

    var timing: types.TriggerTiming = .before;
    if (l.keyword("BEFORE")) {
        timing = .before;
    } else if (l.keyword("AFTER")) {
        timing = .after;
    } else if (l.keyword("INSTEAD")) {
        if (!l.keyword("OF")) return null;
        timing = .instead_of;
    }
    const event: types.TriggerEvent = if (l.keyword("INSERT"))
        .insert
    else if (l.keyword("UPDATE"))
        .update
    else if (l.keyword("DELETE"))
        .delete
    else
        return null;
    return .{ .timing = timing, .event = event };
}

/// The condition after WHERE in a CREATE INDEX statement, as written.
pub fn indexPredicate(sql: []const u8) ?[]const u8 {
    var l: Lexer = .{ .src = sql };
    _ = l.openParen() orelse return null;
    var depth: usize = 1;
    while (depth > 0) {
        const t = l.next() orelse return null;
        if (t.kind != .punct) continue;
        switch (sql[t.start]) {
            '(' => depth += 1,
            ')' => depth -= 1,
            else => {},
        }
    }
    if (!l.keyword("WHERE")) return null;
    const rest = std.mem.trim(u8, sql[l.pos..], " \t\r\n;");
    return if (rest.len > 0) rest else null;
}

/// Key `n` (from 0) of a CREATE INDEX statement as written, for keys that are expressions.
pub fn indexKey(sql: []const u8, n: usize) ?[]const u8 {
    var l: Lexer = .{ .src = sql };
    var start = l.openParen() orelse return null;
    var depth: usize = 1;
    var k: usize = 0;
    while (l.next()) |t| {
        if (t.kind != .punct) continue;
        switch (sql[t.start]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth > 0) continue;
                return if (k == n) std.mem.trim(u8, sql[start..t.start], " \t\r\n") else null;
            },
            ',' => {
                if (depth != 1) continue;
                if (k == n) return std.mem.trim(u8, sql[start..t.start], " \t\r\n");
                k += 1;
                start = t.end;
            },
            else => {},
        }
    }
    return null;
}

/// The values a CHECK in a CREATE TABLE statement allows for `column`, in order, when the whole
/// CHECK is `column IN (constants)`, with or without a branch for NULL; several such CHECKs leave
/// the values they share. Null when there is none. A column with no type converts nothing, so
/// there `1` and `'1'` differ; numbers written as strings give no list, for the text to say which.
pub fn allowedValues(arena: Allocator, sql: []const u8, column: []const u8, typed: bool) Allocator.Error!?[]const []const u8 {
    var l: Lexer = .{ .src = sql };
    var found: ?[]const []const u8 = null;
    while (l.next()) |t| {
        if (t.kind != .word or !std.ascii.eqlIgnoreCase(sql[t.start..t.end], "CHECK")) continue;
        if (!l.punct('(')) continue;
        const start = l.pos;
        const end = l.closeParen() orelse break;
        const values = try listValues(arena, sql[start..end], column, typed) orelse continue;
        found = try types.sharedValues(arena, found, values);
    }
    return found;
}

fn isDigits(text: []const u8) bool {
    return text.len > 0 and std.mem.indexOfNone(u8, text, "0123456789") == null;
}

fn listValues(arena: Allocator, body: []const u8, column: []const u8, typed: bool) Allocator.Error!?[]const []const u8 {
    // None of the forms read here changes its meaning without its parentheses.
    var l: Lexer = .{ .src = body, .skip_parens = true };
    if (l.nullBranch(column) and !l.keyword("OR")) return null;
    if (!l.name(column) or !l.keyword("IN")) return null;
    var out: std.ArrayList([]const u8) = .empty;
    while (true) {
        const minus = l.punct('-');
        const t = l.next() orelse return null;
        const text = body[t.start..t.end];
        if (t.kind == .quoted and text[0] == '\'' and !minus) {
            const inner = text[1 .. text.len - 1];
            if (!typed and isDigits(std.mem.trimStart(u8, inner, "-"))) return null;
            try out.append(arena, try std.mem.replaceOwned(u8, arena, inner, "''", "'"));
        } else if (t.kind == .word and isDigits(text)) {
            try out.append(arena, if (minus) try std.mem.concat(arena, u8, &.{ "-", text }) else text);
        } else return null;
        if (!l.punct(',')) break;
    }
    if (l.keyword("OR") and !l.nullBranch(column)) return null;
    return if (l.next() == null) out.items else null;
}

const testing = std.testing;

test "trigger timing and event are read case-insensitively" {
    const h = triggerHead("create trigger t_touch after update of qty on t for each row begin select 1; end").?;
    try testing.expectEqual(types.TriggerTiming.after, h.timing);
    try testing.expectEqual(types.TriggerEvent.update, h.event);

    const v = triggerHead("CREATE TEMP TRIGGER IF NOT EXISTS main.\"Instead\" INSTEAD OF DELETE ON v BEGIN SELECT 1; END").?;
    try testing.expectEqual(types.TriggerTiming.instead_of, v.timing);
    try testing.expectEqual(types.TriggerEvent.delete, v.event);
}

test "a trigger without a timing is BEFORE" {
    const h = triggerHead("CREATE TRIGGER [before] /* x */ INSERT ON t BEGIN SELECT 1; END").?;
    try testing.expectEqual(types.TriggerTiming.before, h.timing);
    try testing.expectEqual(types.TriggerEvent.insert, h.event);
}

test "a statement that is not a trigger has no head" {
    try testing.expect(triggerHead("CREATE TABLE t (x)") == null);
}

test "a partial index predicate is the text after WHERE" {
    try testing.expectEqualStrings("qty < 10", indexPredicate("CREATE INDEX i ON t (qty, lower(x)) WHERE qty < 10").?);
    try testing.expectEqualStrings("a = '(;'", indexPredicate("create index \"i(\" on t(a) where a = '(;';").?);
    try testing.expect(indexPredicate("CREATE INDEX i ON t (qty)") == null);
}

test "expression keys come back as written" {
    const sql = "CREATE INDEX i ON t (a, lower(b, 'x,y') DESC, c)";
    try testing.expectEqualStrings("a", indexKey(sql, 0).?);
    try testing.expectEqualStrings("lower(b, 'x,y') DESC", indexKey(sql, 1).?);
    try testing.expectEqualStrings("c", indexKey(sql, 2).?);
    try testing.expect(indexKey(sql, 3) == null);
}

fn expectAllowed(expected: ?[]const []const u8, sql: []const u8, column: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const actual = try allowedValues(arena_state.allocator(), sql, column, true);
    const want = expected orelse return testing.expect(actual == null);
    try testing.expect(actual != null);
    try testing.expectEqual(want.len, actual.?.len);
    for (want, actual.?) |w, a| try testing.expectEqualStrings(w, a);
}

test "a CHECK list gives its column the values it allows" {
    const sql =
        \\create table t (
        \\  status text not null check (status in ('new', 'it''s (open), now', 'done')), -- check (qty in (9))
        \\  qty integer check (qty >= 0),
        \\  "od""d" int,
        \\  [flag] int CHECK ((Flag IS NULL) OR (flag IN (0, 1, -1))),
        \\  constraint c check ("od""d" in (1) or "od""d" is null)
        \\)
    ;
    try expectAllowed(&.{ "new", "it's (open), now", "done" }, sql, "status");
    try expectAllowed(null, sql, "qty");
    try expectAllowed(&.{ "0", "1", "-1" }, sql, "flag");
    try expectAllowed(&.{"1"}, sql, "od\"d");
}

test "a CHECK that is more than a list gives no values" {
    for ([_][]const u8{
        "create table t (a text check (a not in ('x', 'y')))",
        "create table t (a text check (a in ('x') or a like 'y%'))",
        "create table t (a text check (a in ('x') or a is not null))",
        "create table t (a text check (lower(a) in ('x', 'y')))",
        "create table t (a text check (a in ('x', null)))",
        "create table t (a text check (a in (select b from u)))",
        "create table t (a real check (a in (1.5, 2)))",
        "create table t (a blob check (a in (x'00')))",
        "create table t (a text default 'check (a in (''x''))')",
        "create table t (a text check (a in ('x'",
    }) |sql| try expectAllowed(null, sql, "a");
}

test "two CHECK lists on a column leave what they share" {
    try expectAllowed(&.{ "b", "c" }, "create table t (a text check (a in ('a', 'b', 'c')) check (a in ('c', 'b', 'd')))", "a");
}

test "a column with no type keeps a list only when its numbers are not strings" {
    const arena = testing.failing_allocator;
    try testing.expect(try allowedValues(arena, "create table t (a check (a in ('0', '1')))", "a", false) == null);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const values = try allowedValues(arena_state.allocator(), "create table t (a check (a in (0, 'x')))", "a", false);
    try testing.expectEqual(2, values.?.len);
}
