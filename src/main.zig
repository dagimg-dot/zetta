//! Orchestration only: parse argv, then either print what the CLI layer
//! asked for or run a command, and turn the result into an exit code.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const cli = @import("cli");
const commands = @import("commands/root.zig");
const log = @import("log.zig");
const signals = @import("signals.zig");

const Cli = commands.Cli;
const File = std.Io.File;

/// Release builds carry no unwind tables, so a stack trace could not be printed anyway;
/// the simple handler prints the message and traps, and keeps the trace code out (about 40 KB).
pub const panic = if (builtin.mode == .Debug) std.debug.FullPanic(std.debug.defaultPanic) else std.debug.simple_panic;

pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = log.logFn,
};

const version = build_options.version;
const long_version = version ++ " (" ++ build_options.git_commit ++ ")";

pub fn main(init: std.process.Init) u8 {
    signals.exitOnStopAsInit();
    const io = init.io;
    const arena = init.arena.allocator();

    var stdout_buf: [16 * 1024]u8 = undefined;
    var stderr_buf: [4 * 1024]u8 = undefined;
    // Streaming, not positional: both may be redirected to the same file.
    var stdout_writer = File.stdout().writerStreaming(io, &stdout_buf);
    var stderr_writer = File.stderr().writerStreaming(io, &stderr_buf);
    const stderr = &stderr_writer.interface;

    const result = dispatch(init, arena, &stdout_writer.interface, stderr);
    return @intFromEnum(finish(result, &stdout_writer, stderr));
}

/// The exit code once everything is written. Output that got lost is a failure, except when its
/// reader closed the pipe because it had enough, as `head` does.
fn finish(result: anyerror!cli.ExitCode, stdout: *File.Writer, stderr: *std.Io.Writer) cli.ExitCode {
    defer stderr.flush() catch {}; // Nothing is left to report a failing stderr to.
    stdout.interface.flush() catch {}; // `stdout.err` has the cause, from this write or an earlier one.
    const lost = stdout.err orelse return result catch |err| failed(err, stderr);
    if (lost != error.BrokenPipe) {
        stderr.print("error: could not write the output: {t}\n", .{lost}) catch {}; // As above.
        return .failure;
    }
    // The command saw the closed pipe as a failed write, unless something else stopped it first.
    return result catch |err| if (err == error.WriteFailed) .success else failed(err, stderr);
}

fn failed(err: anyerror, stderr: *std.Io.Writer) cli.ExitCode {
    stderr.print("error: {t}\n", .{err}) catch {}; // As in `finish`.
    return .failure;
}

fn dispatch(init: std.process.Init, arena: std.mem.Allocator, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !cli.ExitCode {
    const io = init.io;
    const argv = try args(arena, init.minimal.args);
    const env = init.environ_map;

    switch (cli.parse(Cli, argv, env)) {
        .run => |parsed| {
            log.setLevel(parsed.verbose, parsed.quiet);
            var ctx: commands.Context = .{
                .gpa = init.gpa,
                .arena = arena,
                .io = io,
                .env = env,
                .stdout = stdout,
                .stderr = stderr,
                .color_stdout = useColor(io, env, parsed.color, File.stdout()),
                .version = version,
            };
            return commands.run(&ctx, parsed.command);
        },
        .help => |req| {
            try cli.renderHelp(Cli, req, stdout, .{ .color = useColor(io, env, .auto, File.stdout()) });
            return .success;
        },
        .version => {
            try stdout.print("zetta {s}\n", .{long_version});
            return .success;
        },
        .completion_script => |shell| {
            try cli.completionScript(Cli, shell, stdout);
            return .success;
        },
        .complete => |words| {
            try cli.completionCandidates(Cli, words, stdout);
            return .success;
        },
        .spec => {
            try cli.writeSpec(Cli, version, stdout);
            return .success;
        },
        .failure => |failure| {
            try cli.renderFailure(failure, stderr, .{ .color = useColor(io, env, .auto, File.stderr()) });
            return .usage;
        },
    }
}

/// argv without the program name.
fn args(arena: std.mem.Allocator, raw: std.process.Args) ![]const []const u8 {
    const all = try raw.toSlice(arena);
    const out = try arena.alloc([]const u8, all.len -| 1);
    for (out, all[1..]) |*dst, src| dst.* = src;
    return out;
}

fn useColor(io: std.Io, env: *const std.process.Environ.Map, when: commands.Color, file: File) bool {
    return switch (when) {
        .always => true,
        .never => false,
        .auto => env.get("NO_COLOR") == null and (file.isTty(io) catch false),
    };
}

/// What `finish` returns for a command that wrote one line to `file` and then gave `result`.
fn finishWriting(file: File, result: anyerror!cli.ExitCode, stderr: *std.Io.Writer) cli.ExitCode {
    var buf: [16]u8 = undefined;
    var stdout = file.writerStreaming(std.testing.io, &buf);
    stdout.interface.writeAll("a line\n") catch unreachable; // It fits the buffer, so it is written by `finish`.
    return finish(result, &stdout, stderr);
}

test "output that could not be written fails the command and says why" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const full = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/full", .{ .mode = .write_only });
    defer full.close(std.testing.io);
    var buf: [128]u8 = undefined;
    var stderr: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(.failure, finishWriting(full, .success, &stderr));
    try std.testing.expectEqualStrings("error: could not write the output: NoSpaceLeft\n", stderr.buffered());
}

test "a reader that closes the pipe early is not an error" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The test runner leaves SIGPIPE at its default, which would end it; zetta itself ignores it.
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &ignore, &before);
    defer std.posix.sigaction(.PIPE, &before, null);

    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(0, std.os.linux.pipe2(&fds, .{ .CLOEXEC = true }));
    _ = std.os.linux.close(fds[0]);
    const pipe: File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer pipe.close(std.testing.io);

    var buf: [128]u8 = undefined;
    var stderr: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(.success, finishWriting(pipe, .success, &stderr));
    try std.testing.expectEqual(.success, finishWriting(pipe, error.WriteFailed, &stderr));
    try std.testing.expectEqualStrings("", stderr.buffered());
    // A failure of the command's own is still one.
    try std.testing.expectEqual(.usage, finishWriting(pipe, .usage, &stderr));
    try std.testing.expectEqual(.failure, finishWriting(pipe, error.OutOfMemory, &stderr));
    try std.testing.expectEqualStrings("error: OutOfMemory\n", stderr.buffered());
}

test {
    _ = commands;
    _ = signals;
}
