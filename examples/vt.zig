const std = @import("std");
const vaxis = @import("vaxis");
const Cell = vaxis.Cell;

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
};

const GlobalState = struct {
    log_file: ?*std.fs.File = null,
};

var globalState: GlobalState = .{};

fn log(
    comptime message_level: std.log.Level,
    comptime scope: @Type(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    if (globalState.log_file) |f| {
        const level_txt = comptime message_level.asText();
        const prefix2 = if (scope == .default) ": " else "(" ++ @tagName(scope) ++ "): ";

        nosuspend {
            var buf: [8192]u8 = undefined; // 可根据需要调整大小
            var fbs = std.io.fixedBufferStream(&buf);
            const writer = fbs.writer();

            defer {
                if (fbs.pos > 0) {
                    var pos = fbs.pos;
                    if (pos >= buf.len) {
                        pos = buf.len - 1;
                    }
                    buf[pos] = '\n';

                    f.writeAll(buf[0 .. pos + 1]) catch {};
                }
            }

            writer.writeAll(level_txt ++ prefix2) catch return;
            writer.print(format, args) catch return;
        }
    }
}

pub const std_options: std.Options = .{
    .logFn = log,
};
pub const panic = vaxis.panic_handler;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer {
        const deinit_status = gpa.deinit();
        //fail test; can't try in defer as defer is executed after we return
        if (deinit_status == .leak) {
            std.log.err("memory leak", .{});
        }
    }
    const alloc = gpa.allocator();

    // const logfile = try std.fs.cwd().openFile("vt.log", .{ .mode = .write_only,  });
    var logfile = try std.fs.cwd().createFile("vt2.log", .{
        .truncate = false,
        .exclusive = false,
    });
    defer logfile.close();
    try logfile.seekFromEnd(0);
    globalState.log_file = &logfile;

    std.log.info("\n\n---\nvt[{d}] start {}\n", .{ std.c.getpid(), std.time.milliTimestamp() });

    var buffer: [1024]u8 = undefined;
    std.log.info("tty-", .{});
    var tty = try vaxis.Tty.init(&buffer);
    std.log.info("tty+", .{});
    const writer = tty.writer();
    var vx = try vaxis.init(alloc, .{});
    defer vx.deinit(alloc, writer);

    var loop: vaxis.Loop(Event) = .{ .tty = &tty, .vaxis = &vx };
    try loop.init();

    try loop.start();
    defer loop.stop();
    std.log.info("loop+", .{});

    try vx.enterAltScreen(writer);
    try vx.queryTerminal(writer, 1 * std.time.ns_per_s);
    var env = try std.process.getEnvMap(alloc);
    defer env.deinit();

    // std.log.info("queryTerminal+", .{});

    const vt_opts: vaxis.widgets.Terminal.Options = .{
        .winsize = .{
            .rows = 24,
            .cols = 100,
            .x_pixel = 0,
            .y_pixel = 0,
        },
        .scrollback_size = 0,
        .initial_working_directory = env.get("HOME") orelse @panic("no $HOME"),
    };
    // const shell = env.get("SHELL") orelse "bash";
    // const cmd = "date";
    const cmd = "bash";
    const argv = [_][]const u8{cmd};
    var write_buf: [4096]u8 = undefined;
    var vt = try vaxis.widgets.Terminal.init(
        alloc,
        &argv,
        &env,
        vt_opts,
        &write_buf,
    );
    defer vt.deinit();
    try vt.spawn();

    std.log.info("vt.spawn+", .{});

    var exited = false;

    var redraw: bool = false;
    while (true) {
        std.Thread.sleep(8 * std.time.ns_per_ms);
        // try vt events first
        if (!exited) {
            while (vt.tryEvent()) |event| {
                redraw = true;
                switch (event) {
                    .bell => {},
                    .title_change => {},
                    .exited => {
                        std.log.info("vt.tryEvent() -> .exited +", .{});
                        exited = true;
                        // return;
                    },
                    .redraw => {},
                    .pwd_change => {},
                }
            }
        }

        // std.log.info("vt.ev+", .{});

        while (loop.tryEvent()) |event| {
            redraw = true;
            switch (event) {
                .key_press => |key| {
                    if (key.matches('c', .{ .ctrl = true })) return;
                    try vt.update(.{ .key_press = key });
                },
                .winsize => |ws| try vx.resize(alloc, writer, ws),
            }
        }

        // std.log.info("loop.ev+", .{});

        if (!redraw) continue;
        redraw = false;

        const win = vx.window();
        win.hideCursor();
        win.clear();
        const child = win.child(.{
            .x_off = 4,
            .y_off = 2,
            .width = 120,
            .height = 40,
            .border = .{
                .where = .all,
            },
        });

        try vt.resize(.{
            .rows = child.height,
            .cols = child.width,
            .x_pixel = 0,
            .y_pixel = 0,
        });
        try vt.draw(alloc, child);

        try vx.render(writer);
    }
}
