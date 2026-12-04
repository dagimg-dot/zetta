//! The startup token, exchanged for an HttpOnly session cookie through a link or the sign-in form.

const std = @import("std");
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// `zetta_1993`. Browsers keep one cookie per host whatever the port, so two zettas on one
/// machine would otherwise sign each other out.
pub fn cookieName(buf: *[cookie_name_max]u8, port: u16) []const u8 {
    return std.fmt.bufPrint(buf, "zetta_{d}", .{port}) catch unreachable; // "zetta_65535" fits.
}

pub const cookie_name_max = "zetta_65535".len;

/// 32 hex characters from the system CSPRNG.
pub fn randomToken(io: std.Io) [32]u8 {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

/// Constant-time compare, so the token cannot be guessed byte by byte.
pub fn matches(given: []const u8, token: []const u8) bool {
    if (given.len != token.len) return false;
    var diff: u8 = 0;
    for (given, token) |a, b| diff |= a ^ b;
    return diff == 0;
}

pub const token_min = 16;
pub const token_max = 64;

/// Why a token given at startup cannot be used, or null. It travels in a URL and a cookie, so it
/// keeps to the characters both carry unchanged, and it has to be long enough not to be guessed.
pub fn tokenProblem(token: []const u8) ?[]const u8 {
    if (token.len < token_min) return std.fmt.comptimePrint("is shorter than {d} characters", .{token_min});
    if (token.len > token_max) return std.fmt.comptimePrint("is longer than {d} characters", .{token_max});
    for (token) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "-._~", ch) == null) return "may only use letters, digits and - . _ ~";
    }
    return null;
}

pub const session_len = 2 * HmacSha256.mac_length;

/// The cookie's value. It is derived from the token rather than the token itself, so a cookie
/// that reaches another app on the same host gives away a session but not the token. The same
/// token gives the same session after a restart, and a new token signs every browser out.
pub fn sessionFor(token: []const u8) [session_len]u8 {
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, "zetta session", token);
    return std.fmt.bytesToHex(mac, .lower);
}

/// No Path, so the browser scopes the cookie to the folder the sign-in came from: `/db` behind a
/// proxy that serves zetta at `/db/`, and the whole host otherwise. Lax rather than Strict so a
/// link from chat or a wiki opens a signed-in page; the API still refuses other sites in `guard`.
/// Kept for 30 days, which costs nothing: changing the token still ends every session.
const cookie_attributes = "; Max-Age=2592000; HttpOnly; SameSite=Lax";
const secure_attribute = "; Secure";
pub const set_cookie_max = cookie_name_max + "=".len + @max(session_len, token_max) + cookie_attributes.len + secure_attribute.len;

/// `secure` when the browser reached zetta over HTTPS, through a proxy, so the cookie never goes
/// out over plain HTTP.
pub fn setCookie(buf: *[set_cookie_max]u8, port: u16, session: []const u8, secure: bool) []const u8 {
    var name_buf: [cookie_name_max]u8 = undefined;
    // Fits: the session is `sessionFor` a token, or a fixed short one in the wasm build.
    return std.fmt.bufPrint(buf, "{s}={s}" ++ cookie_attributes ++ "{s}", .{
        cookieName(&name_buf, port), session, if (secure) secure_attribute else "",
    }) catch unreachable;
}

/// Caps wrong tokens across all clients, since behind a proxy every guess comes from the proxy's
/// address. A flood of guesses keeps new sign-ins out until it stops; signed-in browsers carry on.
pub const Throttle = struct {
    /// The low 24 bits of the awake clock's second when the window opened, then the guesses
    /// spent in it. One 32-bit word, so it needs no lock on any target, wasm32 included. The
    /// second wraps every 194 days, which at worst makes one guess wait out a window early.
    state: std.atomic.Value(u32) = .init(0),

    pub const window_s = 60;
    pub const max_guesses = 10;

    /// Spends one guess and returns 0, or returns the seconds until one is free again.
    pub fn take(self: *Throttle, now_s: u32) u32 {
        const now: u24 = @truncate(now_s);
        var seen = self.state.load(.monotonic);
        while (true) {
            const start: u24 = @truncate(seen >> 8);
            const spent: u8 = @truncate(seen);
            const elapsed = now -% start;
            const next: u32 = if (elapsed >= window_s)
                @as(u32, now) << 8 | 1
            else if (spent < max_guesses)
                seen + 1
            else
                return window_s - @as(u32, elapsed);
            seen = self.state.cmpxchgWeak(seen, next, .monotonic, .monotonic) orelse return 0;
        }
    }

    /// Gives back the guess a right token spent, so signing in costs nothing.
    pub fn refund(self: *Throttle) void {
        var seen = self.state.load(.monotonic);
        while (@as(u8, @truncate(seen)) > 0) {
            seen = self.state.cmpxchgWeak(seen, seen - 1, .monotonic, .monotonic) orelse return;
        }
    }
};

pub fn isLoopback(host: []const u8) bool {
    const loopbacks = [_][]const u8{ "127.0.0.1", "::1", "localhost" };
    for (loopbacks) |l| if (std.mem.eql(u8, host, l)) return true;
    return std.mem.startsWith(u8, host, "127.");
}

const testing = std.testing;

test "tokens only match exactly" {
    try testing.expect(matches("abc", "abc"));
    try testing.expect(!matches("abd", "abc"));
    try testing.expect(!matches("ab", "abc"));
}

test "loopback hosts" {
    try testing.expect(isLoopback("127.0.0.1"));
    try testing.expect(isLoopback("127.1.2.3"));
    try testing.expect(isLoopback("::1"));
    try testing.expect(!isLoopback("0.0.0.0"));
    try testing.expect(!isLoopback("192.168.1.4"));
}

test "each port gets its own cookie, so two zettas on one host keep their sessions" {
    var a: [cookie_name_max]u8 = undefined;
    var b: [cookie_name_max]u8 = undefined;
    try std.testing.expectEqualStrings("zetta_1993", cookieName(&a, 1993));
    try std.testing.expectEqualStrings("zetta_65535", cookieName(&b, 65535));
    var buf: [set_cookie_max]u8 = undefined;
    try std.testing.expectEqualStrings("zetta_1994=abc; Max-Age=2592000; HttpOnly; SameSite=Lax", setCookie(&buf, 1994, "abc", false));
}

test "a cookie set over HTTPS is never sent over plain HTTP" {
    var buf: [set_cookie_max]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, setCookie(&buf, 1993, "abc", true), "; Secure"));
}

test "the session is stable for a token, differs between tokens and does not contain it" {
    const token = "0123456789abcdef";
    const a = sessionFor(token);
    try testing.expectEqualStrings(&a, &sessionFor(token));
    try testing.expect(!std.mem.eql(u8, &a, &sessionFor("0123456789abcdeF")));
    try testing.expect(std.mem.indexOf(u8, &a, token) == null);
}

test "ten guesses a minute, then a wait until the minute is up" {
    var t: Throttle = .{};
    for (0..Throttle.max_guesses) |_| try testing.expectEqual(0, t.take(1000));
    try testing.expectEqual(Throttle.window_s, t.take(1000));
    try testing.expectEqual(Throttle.window_s - 45, t.take(1045));
    try testing.expectEqual(0, t.take(1000 + Throttle.window_s));
}

test "a right token gives its guess back" {
    var t: Throttle = .{};
    for (0..Throttle.max_guesses) |_| {
        try testing.expectEqual(0, t.take(5));
        t.refund();
    }
    try testing.expectEqual(0, t.take(5));
}

test "the throttle works from the first second the clock reads" {
    var t: Throttle = .{};
    try testing.expectEqual(0, t.take(0));
    try testing.expectEqual(0, t.take(std.math.maxInt(u32)));
}

test "a given token must be 16 to 64 URL-safe characters" {
    try testing.expect(tokenProblem("") != null);
    try testing.expect(tokenProblem("change-me") != null);
    try testing.expect(tokenProblem("a" ** 65) != null);
    try testing.expect(tokenProblem("abcdefghijklmnop+") != null);
    try testing.expect(tokenProblem("abcdefghijklmnop;") != null);
    try testing.expectEqual(null, tokenProblem("0123456789abcdef"));
    try testing.expectEqual(null, tokenProblem("A-b.C_d~" ** 8));
}

test "the longest port and a secure session still fit the cookie" {
    var buf: [set_cookie_max]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, setCookie(&buf, 65535, &sessionFor("x" ** token_max), true), "; Secure"));
}

test "the random token passes the rules for a given one" {
    try testing.expectEqual(null, tokenProblem(&randomToken(testing.io)));
}
