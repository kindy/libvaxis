//! A PTY pair
const Pty = @This();

const std = @import("std");
const builtin = @import("builtin");
const Winsize = @import("../../main.zig").Winsize;

pub const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("sys/ioctl.h");
    @cInclude("unistd.h");
});

const posix = std.posix;

// master
pty: std.fs.File,
// slave
tty: std.fs.File,

/// opens a new tty/pty pair
pub fn init() !Pty {
    if (builtin.os.tag.isDarwin()) {
        return openPtyDarwin();
    }

    switch (builtin.os.tag) {
        .linux => return openPtyLinux(),
        else => @compileError("unsupported os"),
    }
}

/// closes the tty and pty
pub fn deinit(self: Pty) void {
    self.pty.close();
    self.tty.close();
}

/// sets the size of the pty
pub fn setSize(self: Pty, ws: Winsize) !void {
    const _ws: posix.winsize = .{
        .row = @truncate(ws.rows),
        .col = @truncate(ws.cols),
        .xpixel = @truncate(ws.x_pixel),
        .ypixel = @truncate(ws.y_pixel),
    };

    if (builtin.os.tag.isDarwin()) {
        if (c.ioctl(self.pty.handle, c.TIOCSWINSZ, @intFromPtr(&_ws)) != 0)
            return error.SetWinsizeError;
        return;
    } else {
        if (posix.system.ioctl(self.pty.handle, posix.T.IOCSWINSZ, @intFromPtr(&_ws)) != 0)
            return error.SetWinsizeError;
    }
}

fn openPtyLinux() !Pty {
    const p = try posix.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    errdefer posix.close(p);

    // unlockpt
    var n: c_uint = 0;
    if (posix.system.ioctl(p, posix.T.IOCSPTLCK, @intFromPtr(&n)) != 0) return error.IoctlError;

    // ptsname
    if (posix.system.ioctl(p, posix.T.IOCGPTN, @intFromPtr(&n)) != 0) return error.IoctlError;
    var buf: [16]u8 = undefined;
    const sname = try std.fmt.bufPrint(&buf, "/dev/pts/{d}", .{n});
    std.log.debug("pts: {s}", .{sname});

    const t = try posix.open(sname, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);

    return .{
        .pty = .{ .handle = p },
        .tty = .{ .handle = t },
    };
}

fn openPtyDarwin() !Pty {
    const p = try posix.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    errdefer posix.close(p);

    // unlockpt & grantpt
    var n: c_uint = 0;
    if (posix.system.ioctl(p, c.TIOCPTYUNLK, @intFromPtr(&n)) != 0) return error.IoctlError;
    if (posix.system.ioctl(p, c.TIOCPTYGRANT, @intFromPtr(&n)) != 0) return error.IoctlError;

    var buf: [300]u8 = undefined;
    if (posix.system.ioctl(p, c.TIOCPTYGNAME, &buf[0]) != 0) return error.IoctlError;
    const sname = std.mem.sliceTo(&buf, 0);

    std.log.debug("pty: {d} pts: {d} name: {s}", .{ p, 1, sname });

    const t = try posix.open(sname, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);

    return .{
        .pty = .{ .handle = p },
        .tty = .{ .handle = t },
    };
}
