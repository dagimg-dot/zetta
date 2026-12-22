//! One native Postgres connection: TCP or Unix socket, TLS through std.crypto.tls,
//! startup, authentication and queries. Used by one thread at a time via the pool.

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const Io = std.Io;
const Allocator = mem.Allocator;
const tls = std.crypto.tls;
const Certificate = std.crypto.Certificate;
const Diagnostic = @import("../Diagnostic.zig");
const types = @import("../types.zig");
const Error = types.Error;
const wire = @import("wire.zig");
const auth = @import("auth.zig");
const sql = @import("sql.zig");
const Settings = @import("settings.zig").Settings;

const log = std.log.scoped(.postgres);

const Conn = @This();

state: *State,

/// Trusted roots, loaded once and shared by every connection of an adapter.
pub const Roots = struct {
    lock: Io.RwLock = .init,
    load: Io.Mutex = .init,
    bundle: Certificate.Bundle = .empty,
    loaded: bool = false,

    pub fn deinit(r: *Roots, gpa: Allocator) void {
        r.bundle.deinit(gpa);
    }

    fn ensure(r: *Roots, gpa: Allocator, io: Io, source: ?[]const u8, diag: *Diagnostic) Error!void {
        r.load.lockUncancelable(io);
        defer r.load.unlock(io);
        if (r.loaded) return;
        const now = Io.Clock.real.now(io);
        const path: ?[]const u8 = if (source) |s| (if (mem.eql(u8, s, "system")) null else s) else null;
        if (path) |p| {
            r.bundle.addCertsFromFilePath(gpa, io, now, .cwd(), p) catch |err| {
                diag.print("could not read root certificate file \"{s}\": {t}", .{ p, err });
                return error.ConnectFailed;
            };
        } else {
            r.bundle.rescan(gpa, io, now) catch |err| {
                diag.print("could not load the system certificate store: {t}", .{err});
                return error.ConnectFailed;
            };
        }
        r.loaded = true;
    }
};

pub const Config = struct {
    gpa: Allocator,
    io: Io,
    settings: *const Settings,
    roots: *Roots,
};

const buf_len = tls.Client.min_buffer_len;

/// Messages up to this size are read in place, and larger ones into `big`. The TLS reader decrypts
/// each record into the space after what it already holds, so a part-read message plus a whole
/// record must fit: its buffer is this much larger than the minimum TLS asks for.
const inline_max = 16 * 1024;

const State = struct {
    gpa: Allocator,
    io: Io,
    stream: Io.net.Stream,
    net_reader: Io.net.Stream.Reader,
    net_writer: Io.net.Stream.Writer,
    tls_client: tls.Client,
    use_tls: bool,
    broken: bool = false,
    /// From ReadyForQuery: 'I' idle, 'T' in a transaction, 'E' in a failed transaction.
    txn_status: u8 = 'I',
    out: wire.Out = .{},
    /// Messages bigger than `inline_max` land here.
    big: std.ArrayList(u8) = .empty,
    type_names: std.AutoHashMapUnmanaged(u32, []u8) = .empty,
    /// The session's statement_timeout, or null when zetta left it at the session's default.
    /// Remembered so an unchanged budget costs no round trip.
    statement_timeout: ?u32 = null,
    net_rbuf: [buf_len]u8,
    net_wbuf: [buf_len]u8,
    tls_rbuf: [buf_len + inline_max]u8,
    tls_wbuf: [buf_len]u8,

    fn reader(s: *State) *Io.Reader {
        return if (s.use_tls) &s.tls_client.reader else &s.net_reader.interface;
    }

    fn writer(s: *State) *Io.Writer {
        return if (s.use_tls) &s.tls_client.writer else &s.net_writer.interface;
    }

    fn send(s: *State) Io.Writer.Error!void {
        const w = s.writer();
        try w.writeAll(s.out.bytes());
        try w.flush();
        if (s.use_tls) try s.net_writer.interface.flush();
        s.out.reset();
    }

    const Message = struct { tag: u8, body: []const u8 };

    /// The body is valid until the next read.
    fn read(s: *State) Io.Reader.Error!Message {
        const r = s.reader();
        const tag = try r.takeByte();
        const len = try r.takeInt(u32, .big);
        if (len < 4) return error.ReadFailed;
        const n = len - 4;
        if (n <= inline_max) return .{ .tag = tag, .body = try r.take(n) };
        s.big.clearRetainingCapacity();
        s.big.ensureTotalCapacity(s.gpa, n) catch return error.ReadFailed;
        s.big.items.len = n;
        try r.readSliceAll(s.big.items);
        return .{ .tag = tag, .body = s.big.items };
    }

    fn destroy(s: *State) void {
        var it = s.type_names.valueIterator();
        while (it.next()) |v| s.gpa.free(v.*);
        s.type_names.deinit(s.gpa);
        s.out.deinit(s.gpa);
        s.big.deinit(s.gpa);
        s.stream.close(s.io);
        s.gpa.destroy(s);
    }
};

const Ssl = enum { off, if_offered, required };

const AttemptError = Error || error{TlsFailed};

pub fn connect(config: Config, diag: *Diagnostic) Error!Conn {
    const s = config.settings;
    if (s.host == null) return attempt(config, .off, diag) catch |e| narrow(e);
    return switch (s.sslmode) {
        .disable => attempt(config, .off, diag) catch |e| narrow(e),
        .allow => attempt(config, .off, diag) catch |first| switch (first) {
            // libpq retries with SSL when the server turns the plain connection away.
            error.ConnectFailed => attempt(config, .required, diag) catch |e| narrow(e),
            else => narrow(first),
        },
        .prefer => attempt(config, .if_offered, diag) catch |first| switch (first) {
            // A failed handshake falls back to a plain connection, as libpq does.
            error.TlsFailed => attempt(config, .off, diag) catch |e| narrow(e),
            else => narrow(first),
        },
        .require, .verify_ca, .verify_full => attempt(config, .required, diag) catch |e| narrow(e),
    };
}

fn narrow(err: AttemptError) Error {
    return switch (err) {
        error.TlsFailed => error.ConnectFailed,
        else => |e| e,
    };
}

fn attempt(config: Config, ssl: Ssl, diag: *Diagnostic) AttemptError!Conn {
    const gpa = config.gpa;
    const io = config.io;
    const s = config.settings;

    const stream = try openSocket(io, s, diag);
    if (s.host != null) noticeDeadPeers(stream);
    const st = gpa.create(State) catch {
        stream.close(io);
        return error.OutOfMemory;
    };
    st.* = .{
        .gpa = gpa,
        .io = io,
        .stream = stream,
        .net_reader = undefined,
        .net_writer = undefined,
        .tls_client = undefined,
        .use_tls = false,
        .net_rbuf = undefined,
        .net_wbuf = undefined,
        .tls_rbuf = undefined,
        .tls_wbuf = undefined,
    };
    st.net_reader = stream.reader(io, &st.net_rbuf);
    st.net_writer = stream.writer(io, &st.net_wbuf);
    var conn: Conn = .{ .state = st };
    errdefer {
        st.broken = true;
        conn.close();
    }

    if (ssl != .off) try negotiateTls(conn, config, ssl == .required, diag);
    startup(conn, s, diag) catch |err| {
        // sslmode=prefer: a server that turns the TLS connection away (a hostnossl
        // rule, say) gets a second, plain attempt, as libpq does.
        if (err == error.ConnectFailed and st.use_tls and ssl == .if_offered and !st.broken) return error.TlsFailed;
        return err;
    };
    return conn;
}

const Dial = union(enum) {
    stream: Error!Io.net.Stream,
    timer: Io.Cancelable!void,
};

/// Races the TCP connect against connect_timeout. std 0.16 panics when handed a connect
/// timeout, so the connect itself waits and is canceled when the timer wins.
fn openSocket(io: Io, s: *const Settings, diag: *Diagnostic) Error!Io.net.Stream {
    const host = s.host orelse return openUnixSocket(io, s, diag);
    const seconds = s.connect_timeout_s orelse return dial(io, s, host, diag);

    var buffer: [2]Dial = undefined;
    var race: Io.Select(Dial) = .init(io, &buffer);
    defer settle(io, &race);
    race.concurrent(.timer, Io.sleep, .{ io, .fromSeconds(seconds), .awake }) catch |err| {
        log.debug("connecting without a timeout: {t}", .{err});
        return dial(io, s, host, diag);
    };
    race.concurrent(.stream, dial, .{ io, s, host, diag }) catch |err| {
        log.debug("connecting without a timeout: {t}", .{err});
        settle(io, &race);
        return dial(io, s, host, diag);
    };
    const first = race.await() catch {
        diag.set("connecting was canceled");
        return error.ConnectFailed;
    };
    switch (first) {
        .stream => |result| return result,
        .timer => {
            // The canceled connect writes its own failure into diag, so it must end first.
            settle(io, &race);
            diag.print("connection to server at \"{s}\", port {d} failed: no answer within {d} s (set connect_timeout to wait longer)", .{ s.hostaddr orelse host, s.port, seconds });
            return error.ConnectFailed;
        },
    }
}

/// Cancels what is still running and closes a connection that arrived too late.
fn settle(io: Io, race: *Io.Select(Dial)) void {
    while (race.cancel()) |loser| switch (loser) {
        .stream => |result| if (result) |stream| stream.close(io) else |_| {},
        .timer => {},
    };
}

/// Without these, a server that vanishes, as behind a dropped VPN, holds a request that has no time
/// limit for a quarter of an hour. Its kernel answers the probes, so a slow query is left alone.
///
/// Not on Windows: std.Io drives sockets there through AFD, and keeps its socket option call private.
fn noticeDeadPeers(stream: Io.net.Stream) void {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return;
    const SO = std.posix.SO;
    const TCP = std.posix.TCP;
    const tcp = std.posix.IPPROTO.TCP;
    const options: []const struct { i32, u32, c_int } = switch (builtin.os.tag) {
        .linux => &.{
            .{ std.posix.SOL.SOCKET, SO.KEEPALIVE, 1 },
            .{ tcp, TCP.KEEPIDLE, 30 },
            .{ tcp, TCP.KEEPINTVL, 10 },
            .{ tcp, TCP.KEEPCNT, 3 },
            // Keepalive waits while sent data is unacknowledged; this bounds that wait, in ms.
            .{ tcp, TCP.USER_TIMEOUT, 60_000 },
        },
        .macos => &.{ .{ std.posix.SOL.SOCKET, SO.KEEPALIVE, 1 }, .{ tcp, TCP.KEEPALIVE, 30 } },
        else => comptime unreachable,
    };
    for (options) |option| {
        const level, const name, const value = option;
        // Called directly because std.posix treats EINVAL as impossible, and macOS returns it for
        // a connection the server has already closed.
        const rc = std.posix.system.setsockopt(stream.socket.handle, level, name, &value, @sizeOf(c_int));
        if (std.posix.errno(rc) != .SUCCESS) log.debug("could not set socket option {d}: {t}", .{ name, std.posix.errno(rc) });
    }
}

fn dial(io: Io, s: *const Settings, host: []const u8, diag: *Diagnostic) Error!Io.net.Stream {
    const options: Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
    if (s.hostaddr) |addr_text| {
        const addr = Io.net.IpAddress.parse(addr_text, s.port) catch {
            diag.print("could not parse network address \"{s}\"", .{addr_text});
            return error.ConnectFailed;
        };
        return addr.connect(io, options) catch |err| return connectFailed(diag, addr_text, s.port, err);
    }
    if (Io.net.IpAddress.parse(host, s.port)) |addr| {
        return addr.connect(io, options) catch |err| return connectFailed(diag, host, s.port, err);
    } else |_| {}
    const name = hostName(host) catch {
        diag.print("could not translate host name \"{s}\" to address: invalid host name", .{host});
        return error.ConnectFailed;
    };
    return name.connect(io, s.port, options) catch |err| switch (err) {
        error.UnknownHostName,
        error.NoAddressReturned,
        error.NameServerFailure,
        error.ResolvConfParseFailed,
        error.DetectingNetworkConfigurationFailed,
        => {
            diag.print("could not translate host name \"{s}\" to address: {t}", .{ host, err });
            return error.ConnectFailed;
        },
        else => return connectFailed(diag, host, s.port, err),
    };
}

fn openUnixSocket(io: Io, s: *const Settings, diag: *Diagnostic) Error!Io.net.Stream {
    var last_path: [256]u8 = undefined;
    var last_len: usize = 0;
    var last_err: anyerror = error.FileNotFound;
    for (s.socket_dirs) |dir| {
        var path_buf: [256]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/.s.PGSQL.{d}", .{ dir, s.port }) catch continue;
        @memcpy(last_path[0..path.len], path);
        last_len = path.len;
        const addr = Io.net.UnixAddress.init(path) catch continue;
        if (addr.connect(io)) |stream| return stream else |err| last_err = err;
    }
    diag.print("connection to server on socket \"{s}\" failed: {t}", .{ last_path[0..last_len], last_err });
    return error.ConnectFailed;
}

/// Like `Io.net.HostName.init`, but lets '_' through as getaddrinfo does: Docker and Compose
/// name containers `project_service`. The length limits stay, since the resolver relies on them.
fn hostName(host: []const u8) error{InvalidHostName}!Io.net.HostName {
    const name = if (mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
    if (name.len == 0 or name.len > 253) return error.InvalidHostName;
    var labels = mem.splitScalar(u8, name, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.InvalidHostName;
        for (label) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidHostName;
        }
    }
    return .{ .bytes = host };
}

fn connectFailed(diag: *Diagnostic, host: []const u8, port: u16, err: anyerror) Error {
    diag.print("connection to server at \"{s}\", port {d} failed: {t}", .{ host, port, err });
    return error.ConnectFailed;
}

fn negotiateTls(conn: Conn, config: Config, required: bool, diag: *Diagnostic) AttemptError!void {
    const st = conn.state;
    const s = config.settings;
    st.out.sslRequest(st.gpa) catch return error.OutOfMemory;
    st.send() catch return lost(st, diag);
    const answer = st.net_reader.interface.takeByte() catch return lost(st, diag);
    switch (answer) {
        'S' => {},
        'N' => {
            if (required) {
                diag.set("server does not support SSL, but SSL was required");
                return error.ConnectFailed;
            }
            return;
        },
        else => {
            diag.print("received invalid response to SSL negotiation: {c}", .{answer});
            return error.ConnectFailed;
        },
    }

    const verify_chain = s.sslmode == .verify_ca or s.sslmode == .verify_full or
        (s.sslmode == .require and s.sslrootcert != null);
    if (verify_chain) try config.roots.ensure(st.gpa, st.io, s.sslrootcert, diag);

    var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
    st.io.random(&entropy);
    st.tls_client = tls.Client.init(&st.net_reader.interface, &st.net_writer.interface, .{
        .host = if (s.sslmode == .verify_full) .{ .explicit = s.host.? } else .no_verification,
        .ca = if (verify_chain) .{ .bundle = .{
            .gpa = st.gpa,
            .io = st.io,
            .lock = &config.roots.lock,
            .bundle = &config.roots.bundle,
        } } else .no_verification,
        .read_buffer = &st.tls_rbuf,
        .write_buffer = &st.tls_wbuf,
        .entropy = &entropy,
        .realtime_now = Io.Clock.real.now(st.io),
    }) catch |err| {
        diag.print("SSL connection to \"{s}\" failed: {s}", .{ s.host.?, tlsReason(err) });
        return if (verify_chain or required) error.ConnectFailed else error.TlsFailed;
    };
    st.use_tls = true;
}

fn tlsReason(err: anyerror) []const u8 {
    return switch (err) {
        error.TlsCertificateNotVerified => "certificate verify failed",
        error.CertificateHostMismatch => "server certificate does not match the host name",
        error.CertificateExpired => "server certificate has expired",
        error.CertificateIssuerNotFound => "server certificate is not signed by a trusted root",
        else => @errorName(err),
    };
}

fn startup(conn: Conn, s: *const Settings, diag: *Diagnostic) Error!void {
    const st = conn.state;
    var params: [8][2][]const u8 = undefined;
    var n: usize = 0;
    params[n] = .{ "user", s.user };
    n += 1;
    params[n] = .{ "database", s.dbname };
    n += 1;
    params[n] = .{ "application_name", s.application_name };
    n += 1;
    params[n] = .{ "client_encoding", "UTF8" };
    n += 1;
    if (s.options) |o| {
        params[n] = .{ "options", o };
        n += 1;
    }
    if (s.read_only) {
        params[n] = .{ "default_transaction_read_only", "on" };
        n += 1;
    }
    st.out.startup(st.gpa, params[0..n]) catch return error.OutOfMemory;
    st.send() catch return lost(st, diag);

    try authenticate(st, s, diag);

    while (true) {
        const msg = st.read() catch return lost(st, diag);
        switch (msg.tag) {
            'Z' => return,
            'E' => return serverError(diag, msg.body, null, error.ConnectFailed),
            'S', 'K', 'N' => {},
            else => return protocolError(st, diag, msg.tag),
        }
    }
}

fn authenticate(st: *State, s: *const Settings, diag: *Diagnostic) Error!void {
    var scram: ?auth.Scram = null;
    while (true) {
        const msg = st.read() catch return lost(st, diag);
        switch (msg.tag) {
            'E' => return serverError(diag, msg.body, null, error.ConnectFailed),
            'v', 'N' => continue,
            'R' => {},
            else => return protocolError(st, diag, msg.tag),
        }
        var c: wire.Cursor = .{ .body = msg.body };
        const code = c.int32() catch return protocolError(st, diag, 'R');
        switch (code) {
            0 => {
                if (s.channel_binding_required) {
                    diag.set("channel binding required, but server authenticated client without channel binding");
                    return error.ConnectFailed;
                }
                return;
            },
            3 => {
                const pw = try needPassword(s, diag);
                st.out.password(st.gpa, pw) catch return error.OutOfMemory;
            },
            5 => {
                const pw = try needPassword(s, diag);
                const salt = (c.take(4) catch return protocolError(st, diag, 'R'))[0..4].*;
                st.out.password(st.gpa, &auth.md5Password(s.user, pw, salt)) catch return error.OutOfMemory;
            },
            10 => {
                var has_scram = false;
                while (c.cstr()) |mech| {
                    if (mech.len == 0) break;
                    if (mem.eql(u8, mech, "SCRAM-SHA-256")) has_scram = true;
                } else |_| return protocolError(st, diag, 'R');
                if (!has_scram) {
                    diag.set("none of the server's SASL authentication mechanisms are supported");
                    return error.ConnectFailed;
                }
                if (s.channel_binding_required) {
                    diag.set("channel binding is required, but zetta does not support it yet");
                    return error.ConnectFailed;
                }
                _ = try needPassword(s, diag);
                var random: [18]u8 = undefined;
                st.io.random(&random);
                scram = .init(&random);
                var buf: [128]u8 = undefined;
                const first = scram.?.clientFirst("", &buf) catch return error.OutOfMemory;
                st.out.saslInitial(st.gpa, "SCRAM-SHA-256", first) catch return error.OutOfMemory;
            },
            11 => {
                var sc = &(scram orelse return protocolError(st, diag, 'R'));
                var buf: [512]u8 = undefined;
                const final = sc.clientFinal(c.rest(), s.password.?, &buf) catch {
                    diag.set("malformed SCRAM message from the server");
                    return error.ConnectFailed;
                };
                st.out.saslResponse(st.gpa, final) catch return error.OutOfMemory;
            },
            12 => {
                const sc = scram orelse return protocolError(st, diag, 'R');
                sc.verifyServerFinal(c.rest()) catch {
                    diag.set("incorrect server signature: the server could not prove it knows the password");
                    return error.ConnectFailed;
                };
                continue;
            },
            else => {
                diag.print("authentication method {d} requested by the server is not supported", .{code});
                return error.ConnectFailed;
            },
        }
        st.send() catch return lost(st, diag);
    }
}

fn needPassword(s: *const Settings, diag: *Diagnostic) Error![]const u8 {
    return s.password orelse {
        diag.set("password authentication failed: no password supplied");
        return error.ConnectFailed;
    };
}

fn lost(st: *State, diag: *Diagnostic) Error {
    st.broken = true;
    diag.set("server closed the connection unexpectedly");
    return error.ConnectFailed;
}

fn protocolError(st: *State, diag: *Diagnostic, tag: u8) Error {
    st.broken = true;
    diag.print("unexpected message type \"{c}\" from the server", .{tag});
    return error.ConnectFailed;
}

fn serverError(diag: *Diagnostic, body: []const u8, query_text: ?[]const u8, fallback: Error) Error {
    const notice = wire.Notice.parse(body);
    var w: std.Io.Writer = .fixed(&diag.buf);
    notice.format(query_text, &w) catch {}; // A message longer than the buffer is shown cut short.
    diag.len = std.mem.trimEnd(u8, w.buffered(), "\n").len;
    if (mem.eql(u8, notice.code, "25006")) return error.ReadOnly;
    // query_canceled: zetta never cancels, so this is statement_timeout firing.
    if (mem.eql(u8, notice.code, "57014")) return error.Timeout;
    return fallback;
}

pub fn close(self: *Conn) void {
    const st = self.state;
    if (!st.broken) goodbye(st) catch |err| log.debug("closing without a goodbye: {t}", .{err});
    st.destroy();
}

/// Lets the server end the session cleanly instead of logging a lost connection.
fn goodbye(st: *State) !void {
    try st.out.terminate(st.gpa);
    try st.send();
    if (!st.use_tls) return;
    try st.tls_client.end();
    try st.net_writer.interface.flush();
}

pub fn healthy(self: *Conn) bool {
    return !self.state.broken;
}

/// Whether an idle connection is still good to use. A server says nothing on one until it closes
/// it, so anything to read means it is gone or about to be.
pub fn alive(self: *Conn) bool {
    // std.Io cannot ask this without waiting there, so a closed connection fails its next request.
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return true;
    var fds = [_]std.posix.pollfd{.{ .fd = self.state.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch |err| {
        log.debug("could not check an idle connection: {t}", .{err});
        return false;
    };
    return ready == 0;
}

pub const Param = ?[]const u8;

/// How long zetta's own statements may take: settings and rollbacks are immediate, while a catalog
/// read can be long in a huge database or wait behind a migration's locks.
const housekeeping_wait_ms = 10_000;
const catalog_wait_ms = 60_000;

/// Runs one of zetta's own statements: `text` through the simple protocol or, with `params`,
/// through the extended one.
pub fn run(self: *Conn, arena: Allocator, text: []const u8, params: ?[]const Param, max_rows: usize, diag: *Diagnostic) Error!types.ResultSet {
    return self.exec(catalog_wait_ms, .{ .arena = arena, .text = text, .params = params, .limits = .{ .max_rows = max_rows }, .script = .as_given, .diag = diag });
}

/// Runs `text` with the simple protocol (several statements allowed, the last result wins) or,
/// with `params`, as one statement with the extended protocol, keeping only what `limits` allow.
pub fn runLimited(self: *Conn, arena: Allocator, text: []const u8, params: ?[]const Param, limits: types.Limits, diag: *Diagnostic) Error!types.ResultSet {
    return self.exec(self.callerWait(text), .{ .arena = arena, .text = text, .params = params, .limits = limits, .script = .as_given, .diag = diag });
}

/// Caller SQL. One statement goes through the extended protocol, so without `exact_count` it
/// can stop one row past `max_rows`. Text that holds several runs as a script, or with
/// `one_statement` is refused.
pub fn query(self: *Conn, arena: Allocator, text: []const u8, limits: types.Limits, one_statement: bool, diag: *Diagnostic) Error!types.ResultSet {
    const wait = self.callerWait(text);
    if (one_statement) return self.exec(wait, .{ .arena = arena, .text = text, .params = &.{}, .limits = limits, .script = .refuse, .diag = diag });
    if (limits.exact_count) return self.exec(wait, .{ .arena = arena, .text = text, .params = null, .limits = limits, .script = .as_given, .diag = diag });
    return self.exec(wait, .{ .arena = arena, .text = text, .params = &.{}, .limits = limits, .script = .fall_back, .diag = diag });
}

fn housekeep(self: *Conn, arena: Allocator, text: []const u8, diag: *Diagnostic) Error!void {
    _ = try self.exec(housekeeping_wait_ms, .{ .arena = arena, .text = text, .params = null, .limits = .{ .max_rows = 0 }, .script = .as_given, .diag = diag });
}

/// How long to wait for caller SQL, or null for as long as it takes. Postgres stops a statement at
/// its statement_timeout, so silence well past that means the server is not answering at all.
fn callerWait(self: *Conn, text: []const u8) ?i64 {
    return waitFor(self.state.statement_timeout orelse return null, text);
}

const answer_grace_ms = 5_000;

/// Postgres times each statement of a script on its own and may answer only at the end, so the
/// wait allows for as many as the semicolons could separate. SQL that sets the limit itself is
/// not second-guessed.
fn waitFor(budget_ms: u32, text: []const u8) ?i64 {
    if (std.ascii.indexOfIgnoreCase(text, "statement_timeout") != null) return null;
    const statements = mem.count(u8, mem.trimEnd(u8, text, "; \t\r\n"), ";") + 1;
    return @as(i64, budget_ms) *| @as(i64, @intCast(statements)) +| answer_grace_ms;
}

const Answer = union(enum) {
    result: Error!types.ResultSet,
    timer: Io.Cancelable!void,
};

/// `exchange` with these arguments, given up after `wait_ms`. The abandoned connection is left
/// broken, since its answer may still arrive.
fn exec(self: *Conn, wait_ms: ?i64, args: Exchange) Error!types.ResultSet {
    const st = self.state;
    const ms = wait_ms orelse return exchange(self, args);
    var buffer: [2]Answer = undefined;
    var race: Io.Select(Answer) = .init(st.io, &buffer);
    race.concurrent(.timer, Io.sleep, .{ st.io, .fromMilliseconds(ms), .awake }) catch |err| {
        log.debug("waiting without a limit: {t}", .{err});
        return exchange(self, args);
    };
    race.concurrent(.result, exchange, .{ self, args }) catch |err| {
        log.debug("waiting without a limit: {t}", .{err});
        race.cancelDiscard();
        return exchange(self, args);
    };
    const first = race.await() catch null; // Canceled, which ends the exchange as the timer does.
    if (first) |answer| if (answer == .result) {
        race.cancelDiscard();
        return answer.result;
    };
    // The canceled exchange writes its own failure into the diagnostic, so it must end first.
    while (race.cancel()) |loser| {
        // It may have finished as the timer went off.
        if (loser == .result and !st.broken) return loser.result;
    }
    st.broken = true;
    if (first == null) args.diag.set("the request was canceled") else args.diag.print("the server did not answer within {d} s, so zetta closed the connection", .{@divTrunc(ms, 1000)});
    return error.Timeout;
}

/// What to do when Postgres will not prepare the text as one statement.
const Script = enum { as_given, fall_back, refuse };

const Exchange = struct {
    arena: Allocator,
    text: []const u8,
    params: ?[]const Param,
    limits: types.Limits,
    script: Script,
    diag: *Diagnostic,
};

/// Sends one request and reads its whole answer.
fn exchange(self: *Conn, args: Exchange) Error!types.ResultSet {
    return self.converse(args) catch |err| {
        // Whatever ran out of memory, part of the answer may be left unread.
        if (err == error.OutOfMemory) self.state.broken = true;
        return err;
    };
}

fn converse(self: *Conn, args: Exchange) Error!types.ResultSet {
    const arena, const text, const params = .{ args.arena, args.text, args.params };
    const limits, const script, const diag = .{ args.limits, args.script, args.diag };
    const st = self.state;
    defer trimBig(&st.big, st.gpa);
    if (mem.indexOfScalar(u8, text, 0) != null) {
        diag.set("the query contains a NUL byte");
        return error.QueryFailed;
    }
    if (params) |p| {
        const stop_at: u32 = if (!limits.exact_count and limits.max_rows < std.math.maxInt(u32)) @intCast(limits.max_rows + 1) else 0;
        st.out.extendedQuery(st.gpa, text, p, stop_at) catch return error.OutOfMemory;
    } else {
        st.out.query(st.gpa, text) catch return error.OutOfMemory;
    }
    st.send() catch return lost(st, diag);

    var last: types.ResultSet = .empty;
    var last_oids: []const u32 = &.{};
    var fields: ?[]wire.Field = null;
    var rows: std.ArrayList(types.Row) = .empty;
    var total: u64 = 0;
    // Counted across every result of the request, since earlier ones stay in the arena too.
    var bytes: usize = 0;
    var cut_by_bytes = false;
    var failure: ?Error = null;
    var as_script = false;
    var copy_refused = false;

    while (true) {
        const msg = st.read() catch return lost(st, diag);
        switch (msg.tag) {
            'T' => {
                fields = wire.rowDescription(arena, msg.body) catch return protocolError(st, diag, 'T');
                rows = .empty;
                total = 0;
                cut_by_bytes = false;
            },
            'D' => {
                const f = fields orelse return protocolError(st, diag, 'D');
                total += 1;
                if (rows.items.len >= limits.max_rows) continue;
                if (bytes >= limits.max_bytes) {
                    cut_by_bytes = true;
                    continue;
                }
                const cells = wire.dataRow(arena, msg.body, f.len) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return protocolError(st, diag, 'D'),
                };
                try rows.append(arena, cells);
                bytes +|= msg.body.len;
            },
            'C', 's' => {
                // PortalSuspended: Execute stopped at its row limit, so the count is a lower bound.
                const suspended = msg.tag == 's';
                const tag = if (suspended) "" else blk: {
                    var c: wire.Cursor = .{ .body = msg.body };
                    break :blk c.cstr() catch return protocolError(st, diag, 'C');
                };
                const done = try finishResult(arena, fields, rows.items, total, tag, cut_by_bytes, !suspended);
                last = done.set;
                last_oids = done.oids;
                fields = null;
                rows = .empty;
                total = 0;
                cut_by_bytes = false;
            },
            'I' => {
                last = .empty;
                last_oids = &.{};
            },
            'E' => {
                const multiple = wire.Notice.parse(msg.body).multipleCommands();
                if (copy_refused) {
                    // Postgres reports the refusal below as a cancelled query, which reads as a timeout.
                    copy_refused = false;
                    diag.set("COPY FROM STDIN needs data from the client, which zetta has no way to send; use INSERT, or COPY FROM a file on the server");
                    failure = error.QueryFailed;
                } else if (multiple and script == .fall_back) {
                    as_script = true;
                } else if (multiple and script == .refuse) {
                    diag.set("read-only mode runs one statement at a time");
                    failure = error.QueryFailed;
                } else {
                    failure = serverError(diag, msg.body, text, error.QueryFailed);
                }
            },
            'G' => {
                st.out.copyFail(st.gpa, "COPY FROM STDIN is not supported by zetta") catch return error.OutOfMemory;
                // Postgres ignores a Sync that arrives while it waits for data, as the one sent with
                // the query did, and after the failure it waits for another before it answers.
                if (params != null) st.out.sync(st.gpa) catch return error.OutOfMemory;
                st.send() catch return lost(st, diag);
                copy_refused = true;
            },
            'H', 'd', 'c' => {},
            'W' => return protocolError(st, diag, 'W'),
            'S', 'N', 'A', 'K', '1', '2', '3', 'n', 't' => {},
            'Z' => {
                st.txn_status = if (msg.body.len > 0) msg.body[0] else 'I';
                break;
            },
            else => return protocolError(st, diag, msg.tag),
        }
    }
    if (failure) |err| return err;
    // Parse refused the text before anything ran, so sending it again as a script is safe.
    if (as_script) return self.exchange(.{ .arena = arena, .text = text, .params = null, .limits = limits, .script = .as_given, .diag = diag });

    for (@constCast(last.columns), last_oids) |*col, oid| {
        if (col.type_name.len == 0) col.type_name = try self.typeName(arena, oid, diag);
    }
    return last;
}

/// Most messages fit the read buffer; one that did not can be any size, so its memory is
/// kept for the next request only while it is small.
fn trimBig(big: *std.ArrayList(u8), gpa: Allocator) void {
    if (big.capacity > keep_big) big.clearAndFree(gpa);
}

const keep_big = 1024 * 1024;

const Finished = struct { set: types.ResultSet, oids: []const u32 };

/// Built-in type names are filled in here; the rest wait for `typeName` once the server is idle.
fn finishResult(arena: Allocator, fields: ?[]wire.Field, rows: []const types.Row, total: u64, tag: []const u8, cut_by_bytes: bool, exact: bool) Allocator.Error!Finished {
    const command = try arena.dupe(u8, tag);
    const f = fields orelse return .{ .set = .{
        .columns = &.{},
        .rows = &.{},
        .row_count = wire.tagRows(tag),
        .truncated = false,
        .command = command,
    }, .oids = &.{} };
    const cols = try arena.alloc(types.ResultColumn, f.len);
    const oids = try arena.alloc(u32, f.len);
    for (cols, oids, f) |*col, *oid, field| {
        col.* = .{ .name = field.name, .type_name = sql.builtinTypeName(field.type_oid) orelse "" };
        oid.* = field.type_oid;
    }
    return .{ .set = .{
        .columns = cols,
        .rows = rows,
        .row_count = total,
        .truncated = total > rows.len,
        .truncated_by = if (cut_by_bytes) .bytes else .rows,
        .row_count_exact = exact,
        .command = command,
    }, .oids = oids };
}

/// Limits each statement that follows to `ms`, or with null puts back the session's default.
pub fn statementTimeout(self: *Conn, arena: Allocator, ms: ?u32, diag: *Diagnostic) Error!void {
    if (self.state.statement_timeout == ms) return;
    try self.housekeep(arena, if (ms) |v| try std.fmt.allocPrint(arena, "set statement_timeout = {d}", .{v}) else "reset statement_timeout", diag);
    self.state.statement_timeout = ms;
}

/// Rolls back a transaction the request left open, whose locks and unsaved rows would otherwise
/// carry over to whoever uses this connection next.
pub fn endTransaction(self: *Conn, arena: Allocator) void {
    if (!self.healthy() or self.state.txn_status == 'I') return;
    self.cleanUp(arena, "rollback");
}

/// Puts the session back as it was at connect: settings, role, temporary tables, prepared
/// statements and advisory locks.
pub fn resetSession(self: *Conn, arena: Allocator) void {
    if (!self.healthy()) return;
    self.cleanUp(arena, "discard all");
    self.state.statement_timeout = null;
}

/// A failure breaks the connection, so the pool replaces it rather than lend it out as it is.
fn cleanUp(self: *Conn, arena: Allocator, text: []const u8) void {
    var diag: Diagnostic = .{};
    self.housekeep(arena, text, &diag) catch |err| {
        log.warn("{s} failed, closing the connection: {t}: {s}", .{ text, err, diag.message() });
        self.state.broken = true;
    };
}

/// Names for types outside the built-in table (enums, domains, extensions), cached per connection.
fn typeName(self: *Conn, arena: Allocator, oid: u32, diag: *Diagnostic) Error![]const u8 {
    const st = self.state;
    // Results only point into the caller's arena, never at connection memory.
    if (st.type_names.get(oid)) |name| return arena.dupe(u8, name);
    var oid_buf: [16]u8 = undefined;
    const oid_text = std.fmt.bufPrint(&oid_buf, "{d}", .{oid}) catch unreachable;
    const res = try self.exchange(.{ .arena = arena, .text = sql.type_name_lookup, .params = &.{oid_text}, .limits = .{ .max_rows = 1 }, .script = .as_given, .diag = diag });
    const name = if (res.rows.len == 1) res.rows[0][0] orelse "unknown" else "unknown";
    const owned = try st.gpa.dupe(u8, name);
    st.type_names.put(st.gpa, oid, owned) catch {
        st.gpa.free(owned);
        return error.OutOfMemory;
    };
    return arena.dupe(u8, owned);
}

test "a large message's buffer is freed after the request, a small one's is kept" {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(std.testing.allocator);
    try big.ensureTotalCapacity(std.testing.allocator, 64 * 1024);
    trimBig(&big, std.testing.allocator);
    try std.testing.expect(big.capacity >= 64 * 1024);
    try big.ensureTotalCapacity(std.testing.allocator, 2 * keep_big);
    trimBig(&big, std.testing.allocator);
    try std.testing.expectEqual(0, big.capacity);
}

test "container names with underscores are looked up, as libpq does" {
    for ([_][]const u8{ "klik_postgres", "project_db_1", "db", "my_app.internal.", "a-b.example.com" }) |host|
        try std.testing.expectEqualStrings(host, (try hostName(host)).bytes);
    for ([_][]const u8{ "", ".", "a..b", ".db", "has space", "semi;colon", "a" ** 64, ("a" ** 63 ++ ".") ** 4 }) |host|
        try std.testing.expectError(error.InvalidHostName, hostName(host));
}

fn testSettings(port: u16) Settings {
    return .{
        .host = "127.0.0.1",
        .hostaddr = null,
        .socket_dirs = &.{},
        .port = port,
        .user = "u",
        .password = null,
        .dbname = "d",
        .sslmode = .disable,
        .sslrootcert = null,
        .channel_binding_required = false,
        .application_name = "zetta",
        .options = null,
        .connect_timeout_s = 1,
        .read_only = false,
    };
}

/// Lets one client in, then says nothing more until the client hangs up.
fn serveSilence(io: Io, server: *Io.net.Server) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &buf);
    // AuthenticationOk, then ReadyForQuery.
    try writer.interface.writeAll("R\x00\x00\x00\x08\x00\x00\x00\x00Z\x00\x00\x00\x05I");
    try writer.interface.flush();
    var rbuf: [1024]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    _ = try reader.interface.discardRemaining();
}

test "a server that goes silent fails the request past its limit and gives up the connection" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const local = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try local.listen(io, .{});
    defer server.deinit(io);
    var silence = try io.concurrent(serveSilence, .{ io, &server });
    defer silence.cancel(io) catch {}; // Only the client's side is under test.

    const settings = testSettings(server.socket.address.getPort());
    var roots: Roots = .{};
    defer roots.deinit(gpa);
    var diag: Diagnostic = .{};
    var conn = try connect(.{ .gpa = gpa, .io = io, .settings = &settings, .roots = &roots }, &diag);
    defer conn.close();
    try std.testing.expect(conn.alive());

    const started = Io.Clock.awake.now(io);
    const args: Exchange = .{ .arena = arena_state.allocator(), .text = "select 1", .params = null, .limits = .{}, .script = .as_given, .diag = &diag };
    try std.testing.expectError(error.Timeout, conn.exec(1000, args));
    try std.testing.expect(started.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
    try std.testing.expectEqualStrings("the server did not answer within 1 s, so zetta closed the connection", diag.message());
    try std.testing.expect(!conn.healthy());
}

test "the wait for caller SQL leaves room for every statement's own limit" {
    try std.testing.expectEqual(3000 + answer_grace_ms, waitFor(3000, "select 1;\n"));
    try std.testing.expectEqual(3 * 3000 + answer_grace_ms, waitFor(3000, "select 1; select 2; select 3"));
    try std.testing.expectEqual(null, waitFor(3000, "SET Statement_Timeout = 0; select pg_sleep(60)"));
}

test "a TCP connection notices a server that vanished" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const local = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try local.listen(io, .{});
    defer server.deinit(io);
    const stream = try server.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    noticeDeadPeers(stream);
    for ([_]struct { i32, u32, c_int }{
        .{ std.posix.SOL.SOCKET, std.posix.SO.KEEPALIVE, 1 },
        .{ std.posix.IPPROTO.TCP, std.posix.TCP.KEEPIDLE, 30 },
        .{ std.posix.IPPROTO.TCP, std.posix.TCP.USER_TIMEOUT, 60_000 },
    }) |option| {
        var value: c_int = 0;
        var len: std.posix.socklen_t = @sizeOf(c_int);
        try std.testing.expectEqual(0, std.posix.system.getsockopt(stream.socket.handle, option[0], option[1], @ptrCast(&value), &len));
        try std.testing.expectEqual(option[2], value);
    }
}

test "a root certificate file may be named relative to the working directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "roots.pem", .data = "" });
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/roots.pem", .{tmp.sub_path});

    var diag: Diagnostic = .{};
    var roots: Roots = .{};
    defer roots.deinit(gpa);
    try std.testing.expectError(error.ConnectFailed, roots.ensure(gpa, io, "no-such-roots.pem", &diag));
    try std.testing.expectEqualStrings("could not read root certificate file \"no-such-roots.pem\": FileNotFound", diag.message());
    try roots.ensure(gpa, io, path, &diag);
    try std.testing.expect(roots.loaded);
}

test "a host that never answers fails after connect_timeout instead of hanging" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // Linux drops a SYN when the accept queue is full, as a firewall that drops packets does.
    const local = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try local.listen(io, .{ .kernel_backlog = 0 });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    var queued: [2]?Io.net.Stream = .{ null, null };
    defer for (queued) |q| if (q) |stream| stream.close(io);
    queued[0] = try server.socket.address.connect(io, .{ .mode = .stream });

    const settings = testSettings(port);
    var diag: Diagnostic = .{};
    const started = Io.Clock.awake.now(io);
    if (openSocket(io, &settings, &diag)) |stream| {
        queued[1] = stream;
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.ConnectFailed, err);
    try std.testing.expect(started.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
    try std.testing.expectStringEndsWith(diag.message(), "no answer within 1 s (set connect_timeout to wait longer)");
}
