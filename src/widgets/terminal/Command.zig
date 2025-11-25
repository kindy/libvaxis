const Command = @This();

const std = @import("std");
const builtin = @import("builtin");
const Pty = @import("Pty.zig");
const Terminal = @import("Terminal.zig");

const posix = std.posix;

const log = std.log.scoped(.vt_cmd);

// from ghostty src/pty.zig
extern "c" fn setsid() std.c.pid_t;
// https://github.com/ziglang/zig/issues/13277
// Once above is fixed, use `c.TIOCSCTTY`
const TIOCSCTTY = if (builtin.os.tag == .macos) 536900705 else c.TIOCSCTTY;
const TIOCSWINSZ = if (builtin.os.tag == .macos) 2148037735 else c.TIOCSWINSZ;
const TIOCGWINSZ = if (builtin.os.tag == .macos) 1074295912 else c.TIOCGWINSZ;
const c = switch (builtin.os.tag) {
    .macos => @cImport({
        @cInclude("sys/ioctl.h"); // ioctl and constants
        @cInclude("util.h"); // openpty()
    }),
    .freebsd => @cImport({
        @cInclude("termios.h"); // ioctl and constants
        @cInclude("libutil.h"); // openpty()
    }),
    else => @cImport({
        @cInclude("sys/ioctl.h"); // ioctl and constants
        @cInclude("pty.h");
    }),
};

argv: []const []const u8,

working_directory: ?[]const u8,

// Set after spawn()
pid: ?std.posix.pid_t = null,

env_map: *const std.process.EnvMap,

pty: Pty,

pub fn spawn(self: *Command, allocator: std.mem.Allocator) !void {
    var arena_allocator = std.heap.ArenaAllocator.init(allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();

    const argv_buf = try arena.allocSentinel(?[*:0]const u8, self.argv.len, null);
    for (self.argv, 0..) |arg, i| {
        log.info("spawn.arg: {s}\n", .{arg});
        argv_buf[i] = (try arena.dupeZ(u8, arg)).ptr;
    }

    const envp = try createEnvironFromMap(arena, self.env_map);

    const pid = try std.posix.fork();
    log.info("after fork pid:{d}", .{std.c.getpid()});
    if (pid == 0) {
        // we are the child
        log.info("child", .{});

        if (setsid() < 0) return error.ProcessGroupFailed;

        // set controlling terminal
        switch (posix.errno(c.ioctl(self.pty.tty.handle, TIOCSCTTY, @as(c_ulong, 0)))) {
            .SUCCESS => {},
            else => |err| {
                log.err("error setting controlling terminal errno={}", .{err});
                return error.SetControllingTerminalFailed;
            },
        }

        // set up io
        try posix.dup2(self.pty.tty.handle, std.posix.STDIN_FILENO);
        try posix.dup2(self.pty.tty.handle, std.posix.STDOUT_FILENO);
        try posix.dup2(self.pty.tty.handle, std.posix.STDERR_FILENO);

        self.pty.tty.close();
        if (self.pty.pty.handle > 2) self.pty.pty.close();

        if (self.working_directory) |wd| {
            try std.posix.chdir(wd);
        }

        // exec
        const err = std.posix.execvpeZ(argv_buf.ptr[0].?, argv_buf.ptr, envp);
        _ = err catch {};
        return;
    }

    log.info("parent got pid {d}", .{pid});
    // we are the parent
    self.pid = @intCast(pid);

    if (!Terminal.global_sigchild_installed) {
        Terminal.global_sigchild_installed = true;
        var act = posix.Sigaction{
            .handler = .{ .handler = handleSigChild },
            .mask = switch (builtin.os.tag) {
                .macos => 0,
                .linux => posix.sigemptyset(),
                else => @compileError("os not supported"),
            },
            .flags = 0,
        };
        posix.sigaction(posix.SIG.CHLD, &act, null);
    }

    return;
}

fn handleSigChild(_: c_int) callconv(.c) void {
    const result = std.posix.waitpid(-1, 0);

    std.log.info("cmd pid {d} exit code {d}", .{ result.pid, result.status });

    Terminal.global_vt_mutex.lock();
    defer Terminal.global_vt_mutex.unlock();
    if (Terminal.global_vts) |vts| {
        var vt = vts.get(result.pid) orelse return;
        vt.event_queue.push(.exited);
    }
}

pub fn kill(self: *Command) void {
    if (self.pid) |pid| {
        std.posix.kill(pid, std.posix.SIG.TERM) catch {};
        self.pid = null;
    }
}

/// Creates a null-deliminated environment variable block in the format expected by POSIX, from a
/// hash map plus options.
fn createEnvironFromMap(
    arena: std.mem.Allocator,
    map: *const std.process.EnvMap,
) ![:null]?[*:0]u8 {
    const envp_count: usize = map.count();

    const envp_buf = try arena.allocSentinel(?[*:0]u8, envp_count, null);
    var i: usize = 0;

    {
        var it = map.iterator();
        while (it.next()) |pair| {
            envp_buf[i] = try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ pair.key_ptr.*, pair.value_ptr.* }, 0);
            i += 1;
        }
    }

    std.debug.assert(i == envp_count);
    return envp_buf;
}
